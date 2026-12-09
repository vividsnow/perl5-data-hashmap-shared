// Rust side of xt/interop/chaos.pl: writers, readers and a lock recoverer on
// maps Perl created, over the dhs crate. Every count goes to a private II
// ledger map the supervisor reads after SIGKILL.
use dhs::{AttachOptions, Key, Lane, Mapping, Status, Table, Variant, Writer};
use std::os::unix::fs::FileExt;
use std::path::Path;
use std::time::{Duration, Instant};

const CNT_KEYS: u64 = 256;
const IDS_KEYS: u64 = 256;
const KV_KEYS: u64 = 128;
const RETRIES: u32 = 200;

// Ledger keys, shared with chaos.pl.
const L_ACK_CNT: i64 = 1_000_000;
const L_ACK_IDS: i64 = 2_000_000;
const L_INFLIGHT: i64 = -1;
const L_RECOVERING: i64 = -2;
const L_OPS: i64 = 10;
const L_TIMEOUTS: i64 = 11;
const L_GAVE_UP: i64 = 12;
const L_READS: i64 = 20;
const L_TORN: i64 = 21;
const L_REGRESS: i64 = 22;
const L_STALE: i64 = 23;
const L_READ_TIMEOUT: i64 = 24;
const L_READ_OTHER: i64 = 25;
const L_READ_RESIZED: i64 = 26;
const L_REPAIRED: i64 = 30;
const L_DEAD_SEEN: i64 = 31;
const L_BAD_LIVE: i64 = 32;
const L_BAD_DEAD: i64 = 33;
const L_RECYCLED: i64 = 34;

struct Rng(u64);
impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }
}

fn fnv(bytes: &[u8]) -> u32 {
    bytes.iter().fold(0x811c9dc5u32, |h, &b| (h ^ b as u32).wrapping_mul(16777619))
}

pub fn make_value(tag: &str, seq: u64) -> Vec<u8> {
    let unit = format!("{tag}|{seq}|");
    let mut v = unit.repeat(1 + (seq % 40) as usize).into_bytes();
    let sum = fnv(&v);
    v.extend_from_slice(format!("#{sum:08x}").as_bytes());
    v
}

fn valid_value(v: &[u8]) -> bool {
    if v.len() < 10 || v[v.len() - 9] != b'#' {
        return false;
    }
    let (body, sum) = v.split_at(v.len() - 9);
    let Ok(sum) = std::str::from_utf8(&sum[1..]) else { return false };
    let Ok(sum) = u32::from_str_radix(sum, 16) else { return false };
    if fnv(body) != sum {
        return false;
    }
    let Ok(body) = std::str::from_utf8(body) else { return false };
    let mut parts = body.splitn(3, '|');
    let (Some(tag), Some(seq)) = (parts.next(), parts.next()) else { return false };
    let Ok(seq) = seq.parse::<u64>() else { return false };
    make_value(tag, seq) == v
}

struct Ledger {
    map: Mapping,
    lane: Lane,
}
impl Ledger {
    fn open(path: &str) -> Ledger {
        let map = unsafe { Mapping::attach(path, Variant::II, AttachOptions::new()) }.expect("ledger");
        Ledger { map, lane: Lane::with_default_timeout().unwrap() }
    }
    fn add(&mut self, key: i64, n: i64) {
        self.lane.incr_by(&self.map, key, n).expect("ledger incr");
    }
    fn set(&mut self, key: i64, v: i64) {
        self.lane.put(&self.map, key, v).expect("ledger put");
    }
}

fn stop(dir: &str) -> bool {
    Path::new(&format!("{dir}/stop")).exists()
}

fn attach_tables(dir: &str, observe: bool) -> (Table, Table, Mapping) {
    let o = AttachOptions::new().observe(observe);
    unsafe {
        (
            Table::attach_sharded(format!("{dir}/cnt"), Variant::SI, o).expect("cnt"),
            Table::attach_sharded(format!("{dir}/ids"), Variant::II, o).expect("ids"),
            Mapping::attach(format!("{dir}/kv"), Variant::SS, o).expect("kv"),
        )
    }
}

fn retry<T>(ledger: &mut Ledger, mut op: impl FnMut() -> Result<T, Status>) -> Option<T> {
    for _ in 0..RETRIES {
        match op() {
            Ok(v) => return Some(v),
            Err(Status::Timeout) => ledger.add(L_TIMEOUTS, 1),
            Err(e) => panic!("write failed: {e:?}"),
        }
    }
    ledger.add(L_GAVE_UP, 1);
    None
}

fn writer(dir: &str, ledger_path: &str, tag: &str, seed: u64, timeout_ms: u32) {
    let (cnt, ids, kv) = attach_tables(dir, false);
    let mut ledger = Ledger::open(ledger_path);
    let mut lane = Lane::new(timeout_ms).unwrap();
    let mut rng = Rng(seed | 1);
    let mut seq = 0u64;
    while !stop(dir) {
        let r = rng.next();
        let kind = r % 100;
        let key = (r >> 8) as i64;
        if kind < 45 {
            let k = key % CNT_KEYS as i64;
            let name = format!("c{k}");
            ledger.set(L_INFLIGHT, 1 + k);
            let map = cnt.route_ref(Key::from(name.as_str())).unwrap();
            if retry(&mut ledger, || lane.incr_by(map, name.as_str(), 1)).is_some() {
                ledger.add(L_ACK_CNT + k, 1);
            }
        } else if kind < 80 {
            let k = key % IDS_KEYS as i64;
            ledger.set(L_INFLIGHT, 1001 + k);
            let map = ids.route_ref(Key::from(k)).unwrap();
            if retry(&mut ledger, || lane.incr_by(map, k, 1)).is_some() {
                ledger.add(L_ACK_IDS + k, 1);
            }
        } else {
            let k = key % KV_KEYS as i64;
            seq += 1;
            let value = make_value(tag, seq);
            let name = format!("s{k}");
            ledger.set(L_INFLIGHT, 2001 + k);
            retry(&mut ledger, || lane.put(&kv, name.as_str(), value.as_slice()));
        }
        ledger.set(L_INFLIGHT, 0);
        ledger.add(L_OPS, 1);
    }
}

fn reader(dir: &str, ledger_path: &str, observe: bool, seed: u64) {
    let (cnt, ids, kv) = attach_tables(dir, observe);
    let mut ledger = Ledger::open(ledger_path);
    let mut lane = Lane::new(50).unwrap();
    let mut rng = Rng(seed | 1);
    let mut last_cnt = vec![0i64; CNT_KEYS as usize];
    let mut last_ids = vec![0i64; IDS_KEYS as usize];
    let (mut reads, mut bad) = (0i64, 0i64);
    while !stop(dir) {
        let r = rng.next();
        let key = (r >> 8) as i64;
        let result = match r % 3 {
            0 => {
                let k = (key % CNT_KEYS as i64) as usize;
                let name = format!("c{k}");
                let map = cnt.route_ref(Key::from(name.as_str())).unwrap();
                lane.get_i64(map, name.as_str()).map(|v| {
                    if v < last_cnt[k] { ledger.add(L_REGRESS, 1) }
                    last_cnt[k] = v;
                })
            }
            1 => {
                let k = key % IDS_KEYS as i64;
                let map = ids.route_ref(Key::from(k)).unwrap();
                lane.get_i64(map, k).map(|v| {
                    if v < last_ids[k as usize] { ledger.add(L_REGRESS, 1) }
                    last_ids[k as usize] = v;
                })
            }
            _ => {
                let name = format!("s{}", key % KV_KEYS as i64);
                lane.get_bytes(&kv, name.as_str()).map(|v| {
                    if !valid_value(v.as_slice()) {
                        ledger.add(L_TORN, 1);
                        if bad < 3 {
                            eprintln!("torn {name}: {}", String::from_utf8_lossy(v.as_slice()));
                        }
                        bad += 1;
                    }
                })
            }
        };
        match result {
            Ok(()) | Err(Status::Miss) => {}
            Err(Status::Stale) => ledger.add(L_STALE, 1),
            Err(Status::Timeout) => ledger.add(L_READ_TIMEOUT, 1),
            // get_bytes: the value grew between its size probe and its copy.
            Err(Status::TooLarge) => ledger.add(L_READ_RESIZED, 1),
            Err(e) => {
                ledger.add(L_READ_OTHER, 1);
                eprintln!("read error {e:?}");
            }
        }
        reads += 1;
        if reads % 1024 == 0 {
            ledger.add(L_READS, 1024);
        }
    }
}

#[derive(PartialEq)]
enum Proc { Alive, Dying, Gone }

// As DHS judges it: a zombie leader whose other threads still run is not dead yet.
fn proc_state(pid: u32) -> Proc {
    let Ok(s) = std::fs::read_to_string(format!("/proc/{pid}/stat")) else { return Proc::Gone };
    let Some(rest) = s.rsplit(')').next() else { return Proc::Gone };
    let fields: Vec<&str> = rest.split_whitespace().collect();
    match (fields.first(), fields.get(17).and_then(|t| t.parse::<u32>().ok())) {
        (Some(&"Z"), Some(threads)) if threads > 1 => Proc::Dying,
        (Some(&"Z"), _) | (Some(&"X"), _) => Proc::Gone,
        _ => Proc::Alive,
    }
}

fn recoverer(dir: &str, ledger_path: &str, wlock_off: u64, recov_off: u64) {
    let (cnt, ids, _kv) = attach_tables(dir, false);
    let mut ledger = Ledger::open(ledger_path);
    let mut lane = Lane::new(2).unwrap();
    let tables = [(&cnt, "cnt"), (&ids, "ids")];
    let files: Vec<Vec<std::fs::File>> = tables
        .iter()
        .map(|(t, name)| {
            (0..t.shards())
                .map(|i| std::fs::File::open(format!("{dir}/{name}.{i}")).unwrap())
                .collect()
        })
        .collect();
    let read_u32 = |f: &std::fs::File, off: u64| {
        let mut b = [0u8; 4];
        f.read_at(&mut b, off).unwrap();
        u32::from_ne_bytes(b)
    };
    let word = |f: &std::fs::File| read_u32(f, wlock_off);
    while !stop(dir) {
        for (t, (table, _)) in tables.iter().enumerate() {
            for i in 0..table.shards() {
                let f = &files[t][i as usize];
                let w1 = word(f);
                if w1 & 0x8000_0000 == 0 {
                    continue;
                }
                let recov = read_u32(f, recov_off);
                let pid = w1 & 0x7fff_ffff;
                let raw_before = std::fs::read_to_string(format!("/proc/{pid}/stat"));
                let before = proc_state(pid);
                let state = table.shard_writer(i).unwrap();
                let after = proc_state(pid);
                let raw_after = std::fs::read_to_string(format!("/proc/{pid}/stat"));
                if word(f) == w1 && read_u32(f, recov_off) == recov {
                    let bad = match state {
                        Writer::Live if before == Proc::Gone => Some(L_BAD_LIVE),
                        Writer::Dead if after == Proc::Alive => Some(L_BAD_DEAD),
                        _ => None,
                    };
                    if let Some(key) = bad {
                        ledger.add(key, 1);
                        eprintln!("verdict {state:?} for pid {pid}: /proc before {raw_before:?}, after {raw_after:?}");
                    }
                    if state == Writer::Recycled {
                        ledger.add(L_RECYCLED, 1);
                    }
                }
                if matches!(state, Writer::Dead | Writer::Recycled) {
                    ledger.add(L_DEAD_SEEN, 1);
                    ledger.set(L_RECOVERING, 1 + (t as i64) * 100 + i as i64);
                    if lane.recover_shard(table, i).expect("recover") {
                        ledger.add(L_REPAIRED, 1);
                    }
                    ledger.set(L_RECOVERING, 0);
                }
            }
        }
        std::thread::sleep(Duration::from_micros(200));
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let arg = |i: usize| args[i].as_str();
    let started = Instant::now();
    match arg(1) {
        "writer" => {
            let threads: u64 = arg(5).parse().unwrap();
            let timeout: u32 = arg(6).parse().unwrap();
            std::thread::scope(|s| {
                for t in 0..threads {
                    let (dir, base, tag) = (arg(2).to_string(), arg(3).to_string(), arg(4).to_string());
                    s.spawn(move || {
                        let ledger = format!("{base}.{t}");
                        let seed = (std::process::id() as u64) << 20 ^ t ^ started.elapsed().as_nanos() as u64;
                        writer(&dir, &ledger, &format!("{tag}t{t}"), seed, timeout)
                    });
                }
            });
        }
        "reader" => reader(arg(2), arg(3), false, std::process::id() as u64),
        "observer" => reader(arg(2), arg(3), true, std::process::id() as u64),
        "recoverer" => recoverer(arg(2), arg(3), arg(4).parse().unwrap(), arg(5).parse().unwrap()),
        "value" => println!("{}", String::from_utf8(make_value(arg(2), arg(3).parse().unwrap())).unwrap()),
        other => panic!("unknown role {other}"),
    }
}
