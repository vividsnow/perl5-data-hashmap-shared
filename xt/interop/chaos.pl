#!/usr/bin/env perl
# Perl (any installed DHS, e.g. 0.23) and Rust over the C API on one set of
# maps at once, under SIGKILL of every kind of process.
#   perl xt/interop/chaos.pl --dhs DIR --crate DIR [--lib2 DIR] [--secs 70] [--kills 48]
# Run with the perl and PERL5LIB whose DHS the Perl processes should use; with
# --lib2, a built DHS tree, every second Perl process runs that one instead.
use strict;
use warnings;
use Getopt::Long;
use POSIX qw(WNOHANG);
use Time::HiRes qw(time sleep);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Cwd qw(abs_path);
use Data::HashMap::Shared::II;
use Data::HashMap::Shared::SI;
use Data::HashMap::Shared::SS;

use constant {
    CNT_KEYS => 256, IDS_KEYS => 256, KV_KEYS => 128,
    L_ACK_CNT => 1_000_000, L_ACK_IDS => 2_000_000, L_INFLIGHT => -1, L_RECOVERING => -2,
    L_OPS => 10, L_TIMEOUTS => 11, L_GAVE_UP => 12,
    L_READS => 20, L_TORN => 21, L_REGRESS => 22, L_STALE => 23, L_READ_TIMEOUT => 24, L_READ_OTHER => 25, L_READ_RESIZED => 26,
    L_REPAIRED => 30, L_DEAD_SEEN => 31, L_BAD_LIVE => 32, L_BAD_DEAD => 33, L_RECYCLED => 34,
    L_VERSION => 40, PREFILL => 1_600_000,
};

sub fnv {
    my $h = 0x811c9dc5;
    $h = (($h ^ $_) * 16777619) & 0xffffffff for unpack 'C*', $_[0];
    return $h;
}

sub make_value {
    my ($tag, $seq) = @_;
    my $v = "$tag|$seq|" x (1 + $seq % 40);
    return $v . sprintf('#%08x', fnv($v));
}

sub valid_value {
    my ($v) = @_;
    return 0 unless defined $v && $v =~ /\A(([^|]+)\|(\d+)\|.*)#([0-9a-f]{8})\z/s;
    return 0 unless fnv($1) == hex $4;
    return make_value($2, $3) eq $v;
}

sub attach {
    my ($dir) = @_;
    return (
        Data::HashMap::Shared::SI->new_sharded("$dir/cnt", 16, 1024, 1024),
        Data::HashMap::Shared::II->new_sharded("$dir/ids", 4, 1 << 20),
        Data::HashMap::Shared::SS->new("$dir/kv", 4096, 0, 300),
    );
}

sub perl_writer {
    my ($dir, $ledger_path, $tag) = @_;
    my ($cnt, $ids, $kv) = attach($dir);
    my $L = Data::HashMap::Shared::II->new($ledger_path, 2048);
    $L->put(L_VERSION, int($Data::HashMap::Shared::II::VERSION * 100 + 0.5));
    my $seq = 0;
    until (-e "$dir/stop") {
        my $r = int rand 100;
        my $key = int rand 1 << 30;
        if ($r < 45) {
            my $k = $key % CNT_KEYS;
            $L->put(L_INFLIGHT, 1 + $k);
            $cnt->incr_by("c$k", 1);
            $L->incr_by(L_ACK_CNT + $k, 1);
        } elsif ($r < 80) {
            my $k = $key % IDS_KEYS;
            $L->put(L_INFLIGHT, 1001 + $k);
            $ids->incr_by($k, 1);
            $L->incr_by(L_ACK_IDS + $k, 1);
        } else {
            my $k = $key % KV_KEYS;
            $L->put(L_INFLIGHT, 2001 + $k);
            $kv->put("s$k", make_value($tag, ++$seq));
        }
        $L->put(L_INFLIGHT, 0);
        $L->incr_by(L_OPS, 1);
    }
}

sub perl_reader {
    my ($dir, $ledger_path) = @_;
    my ($cnt, $ids, $kv) = attach($dir);
    my $L = Data::HashMap::Shared::II->new($ledger_path, 2048);
    $L->put(L_VERSION, int($Data::HashMap::Shared::II::VERSION * 100 + 0.5));
    my (@last_cnt, @last_ids);
    my ($reads, $bad) = (0, 0);
    until (-e "$dir/stop") {
        my $r = int rand 3;
        my $key = int rand 1 << 30;
        if ($r == 0) {
            my $k = $key % CNT_KEYS;
            my $v = $cnt->get("c$k") // 0;
            $L->incr_by(L_REGRESS, 1) if $v < ($last_cnt[$k] // 0);
            $last_cnt[$k] = $v;
        } elsif ($r == 1) {
            my $k = $key % IDS_KEYS;
            my $v = $ids->get($k) // 0;
            $L->incr_by(L_REGRESS, 1) if $v < ($last_ids[$k] // 0);
            $last_ids[$k] = $v;
        } else {
            my $name = 's' . $key % KV_KEYS;
            my $v = $kv->get($name);
            if (defined $v && !valid_value($v)) {
                $L->incr_by(L_TORN, 1);
                warn "torn $name: $v\n" if $bad++ < 3;
            }
        }
        $L->incr_by(L_READS, 1024) unless ++$reads % 1024;
    }
}

if (@ARGV && $ARGV[0] eq 'perl-writer') { perl_writer(@ARGV[1 .. 3]); exit 0 }
if (@ARGV && $ARGV[0] eq 'perl-reader') { perl_reader(@ARGV[1 .. 2]); exit 0 }
if (@ARGV && $ARGV[0] eq 'value') { print make_value(@ARGV[1, 2]), "\n"; exit 0 }

my ($dhs, $crate, $work, $lib2);
GetOptions(
    'dhs=s'   => \$dhs,
    'lib2=s'  => \$lib2,
    'crate=s' => \$crate,
    'secs=i'  => \(my $secs = 70),
    'kills=i' => \(my $kill_target = 48),
    'work=s'  => \$work,
    'seed=i'  => \(my $seed = time),
) && $dhs && $crate or die "usage: $0 --dhs DIR --crate DIR [--lib2 DIR] [--secs N] [--kills N] [--work DIR]\n";
$lib2 &&= abs_path($lib2);
my @sides = ('perl', 'rust', $lib2 ? 'perl2' : ());
srand $seed;
$work //= tempdir('dhs-chaos-XXXXXX', TMPDIR => 1, CLEANUP => 0);
make_path("$work/build/src", "$work/ledgers");
$dhs = abs_path($dhs);
$crate = abs_path($crate);
my $self = abs_path($0);
(my $rs = $self) =~ s/\.pl\z/.rs/;

sub run { system(@_) == 0 or die "failed: @_\n" }

# The Rust worker, built against the chosen C tree.
{
    open my $fh, '>', "$work/build/Cargo.toml" or die $!;
    print $fh qq{[package]\nname = "chaos"\nversion = "0.1.0"\nedition = "2021"\n\n},
        qq{[dependencies]\ndhs = { path = "$crate" }\n\n[profile.release]\ndebug = true\n};
    close $fh;
    run('cp', $rs, "$work/build/src/main.rs");
    local $ENV{DHS_C_DIR} = $dhs;
    run("cd $work/build && (cargo build --release --offline -q 2>/dev/null || cargo build --release -q)");
}
my $rust = "$work/build/target/release/chaos";
die "value encodings differ\n" unless `$rust value x7 123` eq make_value('x7', 123) . "\n";

my ($wlock_off, $recov_off) = do {
    open my $fh, '>', "$work/off.c" or die $!;
    print $fh qq{#include "shm_api.c"\nint main(void) { printf("%zu %zu\\n", offsetof(ShmHeader, wlock), offsetof(ShmHeader, stat_recoveries)); return 0; }\n};
    close $fh;
    run("cc -std=gnu99 -pthread -I$dhs -o $work/off $work/off.c");
    `$work/off` =~ /(\d+) (\d+)/;
};

my $dir = "$work/maps";
make_path($dir);
my ($cnt, $ids, $kv) = attach($dir);
$ids->put($_, 7) for 1000 .. 999 + PREFILL;
my @lock_files = ((map "$dir/cnt.$_", 0 .. 15), (map "$dir/ids.$_", 0 .. 3), "$dir/kv");
my %lock_fh = map { open my $fh, '<:raw', $_ or die "$_: $!"; ($_ => $fh) } @lock_files;

sub lock_words {
    my %w;
    for my $f (@lock_files) {
        sysseek $lock_fh{$f}, $wlock_off, 0 or die $!;
        sysread $lock_fh{$f}, my $b, 4;
        $w{$f} = unpack 'L', $b;
    }
    return \%w;
}

my (%proc, @all_ledgers, %stats);
my $ledger_seq = 0;

sub new_ledger {
    my $path = "$work/ledgers/l" . ++$ledger_seq;
    Data::HashMap::Shared::II->new($path, 2048);
    return $path;
}

sub spawn {
    my ($kind, $slot) = @_;
    my ($lang, @cmd, @ledgers);
    if ($kind eq 'perl-writer' || $kind eq 'perl-reader') {
        $lang = $lib2 && $slot % 2 ? 'perl2' : 'perl';
        my $l = new_ledger();
        @ledgers = ($l);
        @cmd = ($^X, $self, $kind, $dir, $l, ($kind eq 'perl-writer' ? "p$slot" . "i$ledger_seq" : ()));
    } elsif ($kind eq 'rust-writer') {
        $lang = 'rust';
        my $base = "$work/ledgers/r" . ++$ledger_seq;
        @ledgers = map { Data::HashMap::Shared::II->new("$base.$_", 2048); "$base.$_" } 0, 1;
        @cmd = ($rust, 'writer', $dir, $base, "r$slot" . "i$ledger_seq", 2, 2);
    } else {
        $lang = 'rust';
        my $l = new_ledger();
        @ledgers = ($l);
        my $role = { 'rust-reader' => 'reader', observer => 'observer', recoverer => 'recoverer' }->{$kind};
        @cmd = ($rust, $role, $dir, $l, ($role eq 'recoverer' ? ($wlock_off, $recov_off) : ()));
    }
    my $pid = fork // die "fork: $!";
    unless ($pid) {
        open STDERR, '>>', "$work/stderr.log";
        $ENV{PERL5LIB} = join ':', "$lib2/blib/lib", "$lib2/blib/arch", $ENV{PERL5LIB} // () if $lang eq 'perl2';
        exec @cmd or die "exec @cmd: $!";
    }
    push @all_ledgers, map { { path => $_, kind => $kind, lang => $lang, pid => $pid } } @ledgers;
    $proc{$pid} = { kind => $kind, slot => $slot, lang => $lang, ledgers => \@ledgers,
                    progress => -1, since => time };
    return $pid;
}

my %ledger_handle;
sub ledger_get {
    my ($path, $key) = @_;
    return ($ledger_handle{$path} //= Data::HashMap::Shared::II->new($path, 2048))->get($key) // 0;
}

sub kill_proc {
    my ($pid) = @_;
    kill 'KILL', $pid;
    waitpid $pid, 0;
    my $p = delete $proc{$pid};
    $_->{killed} = 1 for grep $_->{pid} == $pid, @all_ledgers;
    return $p;
}

my @layout = ((map ['perl-writer', $_], 0, 1), (map ['rust-writer', $_], 0, 1),
              (map ['perl-reader', $_], 0 .. ($lib2 ? 1 : 0)), ['rust-reader', 0], ['observer', 0], ['recoverer', 0]);
spawn(@$_) for @layout;
my %victim_weight = ('perl-writer' => 30, 'rust-writer' => 30, recoverer => 16,
                     'perl-reader' => 8, 'rust-reader' => 8, observer => 8);

sub pick_victim {
    my $total = 0;
    $total += $_ for values %victim_weight;
    my $r = rand $total;
    for my $kind (sort keys %victim_weight) {
        next if ($r -= $victim_weight{$kind}) >= 0;
        my @pids = grep $proc{$_}{kind} eq $kind, keys %proc;
        return $pids[rand @pids];
    }
}

my %stopped;
# Stop every side but the one that is to recover.
sub stop_side {
    my ($keep, $except) = @_;
    for my $try (1 .. 20) {
        my @pids = grep { $proc{$_}{lang} ne $keep && $_ != $except } keys %proc;
        kill 'STOP', @pids;
        sleep 0.02;
        my %held = map { (($_ & 0x7fffffff) => 1) } grep $_ & 0x80000000, values %{ lock_words() };
        return \@pids unless grep $held{$_}, @pids;
        kill 'CONT', @pids;
        sleep 0.01 * $try;
    }
    return;
}

sub cont_side {
    my ($pids) = @_;
    kill 'CONT', @$pids;
    $proc{$_} and $proc{$_}{since} = time for @$pids;
}

sub wait_stopped {
    my ($pid) = @_;
    for (1 .. 2000) {
        open my $fh, '<', "/proc/$pid/stat" or return 0;
        my $stat = <$fh>;
        return 1 if $stat =~ /\)\s+[Tt]\s/;
        sleep 0.0001;
    }
    return 0;
}

sub holds_lock {
    my ($pid) = @_;
    my $words = lock_words();
    return grep { $words->{$_} & 0x80000000 && ($words->{$_} & 0x7fffffff) == $pid } keys %$words;
}

# Stop the process until it is caught holding shared locks; they are returned
# with the process still stopped.
sub catch_holding {
    my ($pid) = @_;
    for (1 .. 400) {
        kill 'STOP', $pid;
        wait_stopped($pid);
        my @held = holds_lock($pid);
        return @held if @held;
        kill 'CONT', $pid;
        sleep rand 0.0005;
    }
    return;
}

# A dead writer's locks must clear while only one other side runs. When Rust
# recovers, the recoverer is sometimes left alone and killed while it holds the
# lock it is repairing.
sub mixed_round {
    my ($victim, $dead, $paused, $recovering_lang) = @_;
    my $pair = "${recovering_lang}_from_$victim->{lang}";
    my %waiting = %$dead;
    my ($rec) = grep $proc{$_}{kind} eq 'recoverer', keys %proc;
    if ($recovering_lang eq 'rust' && $rec && grep m{/(?:cnt|ids)\.}, keys %waiting) {
        my @others = grep { $proc{$_}{lang} eq 'rust' && $_ != $rec && $proc{$_}{kind} ne 'observer' } keys %proc;
        kill 'STOP', @others;
        $stats{snipe_rounds}++;
        my $deadline = time + 5;
        while (%waiting && time < $deadline) {
            kill 'STOP', $rec;
            wait_stopped($rec);
            my $words = lock_words();
            if (grep { ($words->{$_} & 0x7fffffff) == $rec && $words->{$_} & 0x80000000 } keys %waiting) {
                kill_proc($rec);
                $stats{kills}++;
                $stats{kills_by}{recoverer}++;
                $stats{recoverer_killed_mid_recovery}++;
                $waiting{$_} = $words->{$_} for grep { ($words->{$_} & 0x7fffffff) == $rec } keys %waiting;
                spawn('recoverer', 0);
                last;
            }
            $words->{$_} != $waiting{$_} and delete $waiting{$_} for keys %waiting;
            kill 'CONT', $rec;
            sleep rand 0.0003;
        }
        cont_side(\@others);
    }
    my $deadline = time + 10;
    while (%waiting && time < $deadline) {
        my $now = lock_words();
        $now->{$_} != $waiting{$_} and delete $waiting{$_} for keys %waiting;
        sleep 0.0005;
    }
    if (%waiting) {
        $stats{unrecovered}{$pair}++;
        warn "not recovered by $recovering_lang within 10 s: @{[ sort keys %waiting ]}\n";
    } else {
        $stats{recovered}{$pair}++;
    }
    cont_side($paused);
}

my $t0 = time;
my $next_kill = $t0 + 1.5;
my $last_check = $t0;
my @stalls;
while (time - $t0 < $secs || ($stats{kills} // 0) < $kill_target) {
    sleep 0.05;
    for my $pid (keys %proc) {
        next unless waitpid($pid, WNOHANG) == $pid;
        warn "$proc{$pid}{kind} $pid exited on its own: status $?\n";
        $stats{unexpected_exit}++;
        my $p = delete $proc{$pid};
        spawn($p->{kind}, $p->{slot});
    }
    if (time - $last_check > 2) {
        $last_check = time;
        for my $pid (keys %proc) {
            my $p = $proc{$pid};
            next if $p->{kind} eq 'recoverer';
            my $key = $p->{kind} =~ /writer/ ? L_OPS : L_READS;
            my $now = 0;
            $now += ledger_get($_, $key) for @{ $p->{ledgers} };
            if ($now != $p->{progress}) { @$p{qw(progress since)} = ($now, time); next }
            next if time - $p->{since} < 15;
            push @stalls, "$p->{kind} $pid: no progress for 15 s at $now";
            $p->{since} = time;
        }
    }
    next if time < $next_kill;
    my $pid = pick_victim() or next;
    my ($kind, $lang) = @{ $proc{$pid} }{qw(kind lang)};
    my (@held, $paused);
    my @others = grep $_ ne $lang, @sides;
    my $recovering = $others[rand @others];
    if ($kind =~ /writer/ && rand() < 0.8) {
        @held = catch_holding($pid);
        if (@held) {
            $stats{kills_aimed_mid_write}++;
            $paused = stop_side($recovering, $pid) or $stats{mixed_inconclusive}++;
        }
    }
    my $victim = kill_proc($pid);
    $stats{kills}++;
    $stats{kills_by}{$kind}++;
    my %dead = map { ($_ => (0x80000000 | $pid)) } @held;
    if (%dead) {
        $stats{kills_holding_lock}++;
        $stats{kills_holding_lock_by}{$kind}++;
        mixed_round($victim, \%dead, $paused, $recovering) if $paused;
    }
    spawn($victim->{kind}, $victim->{slot});
    $next_kill = time + 0.6 + rand 1.2;
}

open my $stop, '>', "$dir/stop" or die $!;
close $stop;
my $end = time + 30;
while (%proc && time < $end) {
    for my $pid (keys %proc) {
        next unless waitpid($pid, WNOHANG) == $pid;
        warn "$proc{$pid}{kind} $pid exit status $?\n" if $?;
        $stats{bad_exit}++ if $?;
        delete $proc{$pid};
    }
    sleep 0.05;
}
for my $pid (keys %proc) {
    push @stalls, "$proc{$pid}{kind} $pid did not stop within 30 s";
    kill 'KILL', $pid;
    waitpid $pid, 0;
}

my (%acked, %amb, %amb_kv, %sum);
for my $l (@all_ledgers) {
    my $L = Data::HashMap::Shared::II->new($l->{path}, 2048);
    if ($l->{kind} =~ /writer/) {
        for my $k (0 .. CNT_KEYS - 1) { $acked{"c$k"} += $L->get(L_ACK_CNT + $k) // 0 }
        for my $k (0 .. IDS_KEYS - 1) { $acked{"i$k"} += $L->get(L_ACK_IDS + $k) // 0 }
        my $in = $L->get(L_INFLIGHT) // 0;
        if ($l->{killed} && $in) {
            if ($in <= 1000) { $amb{ 'c' . ($in - 1) }++ }
            elsif ($in <= 2000) { $amb{ 'i' . ($in - 1001) }++ }
            else { $amb_kv{ 's' . ($in - 2001) }++ }
        }
    }
    $sum{"$l->{lang}:$l->{kind}:" . L_OPS} += $L->get(L_OPS) // 0;
    my $v = $L->get(L_VERSION);
    $sum{"versions:$l->{lang}"}{$v / 100} = 1 if $v;
    $sum{"$l->{kind}:$_"} += $L->get($_) // 0
        for L_OPS, L_TIMEOUTS, L_GAVE_UP, L_READS, L_TORN, L_REGRESS, L_STALE, L_READ_TIMEOUT,
            L_READ_OTHER, L_READ_RESIZED, L_REPAIRED, L_DEAD_SEEN, L_BAD_LIVE, L_BAD_DEAD, L_RECYCLED;
}

my ($acked_total, $final_total, $amb_total, @count_errors) = (0, 0, 0);
for my $name (sort keys %{ { %acked, %amb } }) {
    my $final = $name =~ /^c(\d+)/ ? $cnt->get($name) // 0 : $ids->get(substr $name, 1) // 0;
    my ($lo, $hi) = ($acked{$name} // 0, ($acked{$name} // 0) + ($amb{$name} // 0));
    $acked_total += $lo;
    $final_total += $final;
    $amb_total += $amb{$name} // 0;
    push @count_errors, "$name final $final not in [$lo, $hi]" if $final < $lo || $final > $hi;
}
my ($kv_partial, @kv_torn) = (0);
for my $k (0 .. KV_KEYS - 1) {
    my $v = $kv->get("s$k");
    next if !defined $v || valid_value($v);
    if ($amb_kv{"s$k"}) { $kv_partial++ } else { push @kv_torn, "s$k" }
}
my $prefill_bad = grep { ($ids->get($_) // -1) != 7 } 1000 .. 999 + PREFILL;
my $recoveries = 0;
$recoveries += $_->stats->{recoveries} // 0 for $cnt, $ids, $kv;

my %w = %{ lock_words() };
my @held = grep $w{$_}, sort keys %w;

printf "DHS C tree: %s\nseconds: %.0f  seed: %d  work: %s\n", $dhs, time - $t0, $seed, $work;
printf "kills: %d  %s\n", $stats{kills}, join ' ', map "$_=$stats{kills_by}{$_}", sort keys %{ $stats{kills_by} };
printf "kills holding a lock: %d  %s\n", $stats{kills_holding_lock} // 0,
    join ' ', map "$_=$stats{kills_holding_lock_by}{$_}", sort keys %{ $stats{kills_holding_lock_by} || {} };
printf "DHS loaded: %s\n", join ' ', map { "$_=" . join(',', sort keys %{ $sum{"versions:$_"} || {} }) } grep /perl/, @sides;
printf "mixed recovery (recoverer_from_victim): %s; inconclusive %d; unrecovered: %s\n",
    join(' ', map "$_=$stats{recovered}{$_}", sort keys %{ $stats{recovered} || {} }) || 'none',
    $stats{mixed_inconclusive} // 0,
    join(' ', map "$_=$stats{unrecovered}{$_}", sort keys %{ $stats{unrecovered} || {} }) || 'none';
printf "recoverer killed mid-recovery: %d\n", $stats{recoverer_killed_mid_recovery} // 0;
printf "writer ops: %s; rust timeouts retried %d, gave up (unacknowledged) %d\n",
    join(' ', map { "$_ " . ($sum{"$_:" . ($_ eq 'rust' ? 'rust' : 'perl') . "-writer:" . L_OPS} // 0) } @sides),
    $sum{'rust-writer:' . L_TIMEOUTS},
    $sum{'rust-writer:' . L_GAVE_UP};
printf "counters: acked %d, final %d, in flight at a kill %d (applied %d); out of range: %d\n",
    $acked_total, $final_total, $amb_total, $final_total - $acked_total, scalar @count_errors;
print "  $_\n" for @count_errors[0 .. ($#count_errors < 9 ? $#count_errors : 9)];
printf "kv: torn %d, partial after a killed write %d (documented)\n", scalar @kv_torn, $kv_partial;
for my $r ('perl-reader', 'rust-reader', 'observer') {
    printf "%s: reads %d torn %d regress %d stale %d timeout %d resized-during-copy %d other %d\n", $r,
        map $sum{"$r:$_"}, L_READS, L_TORN, L_REGRESS, L_STALE, L_READ_TIMEOUT, L_READ_RESIZED, L_READ_OTHER;
}
printf "recoverer: dead seen %d, repaired %d; verdicts live-for-dead %d dead-for-live %d recycled %d\n",
    map $sum{"recoverer:$_"}, L_DEAD_SEEN, L_REPAIRED, L_BAD_LIVE, L_BAD_DEAD, L_RECYCLED;
printf "map stat_recoveries: %d\n", $recoveries;
printf "prefilled ids keys changed or lost: %d of %d\n", $prefill_bad, PREFILL;
printf "kills aimed mid-write: %d, snipe rounds: %d\n", $stats{kills_aimed_mid_write} // 0, $stats{snipe_rounds} // 0;
printf "locks held at the end: %s\n", @held ? join(' ', map sprintf('%s=%#x', $_, $w{$_}), @held) : 'none';
printf "stalls: %s\n", @stalls ? join('; ', @stalls) : 'none';
printf "unexpected exits: %d, bad exits: %d\n", $stats{unexpected_exit} // 0, $stats{bad_exit} // 0;
my $torn = @kv_torn + $sum{'perl-reader:' . L_TORN} + $sum{'rust-reader:' . L_TORN} + $sum{'observer:' . L_TORN};
my $regress = $sum{'perl-reader:' . L_REGRESS} + $sum{'rust-reader:' . L_REGRESS} + $sum{'observer:' . L_REGRESS};
my $other = $sum{"perl-reader:" . L_READ_OTHER} + $sum{"rust-reader:" . L_READ_OTHER} + $sum{"observer:" . L_READ_OTHER};
my $fail = @count_errors || $torn || $regress || $other || $prefill_bad || @stalls || @held || $stats{unexpected_exit} || $stats{bad_exit}
    || $sum{'recoverer:' . L_BAD_LIVE} || $sum{'recoverer:' . L_BAD_DEAD}
    || %{ $stats{unrecovered} || {} };
print $fail ? "RESULT: FAIL\n" : "RESULT: PASS\n";
exit($fail ? 1 : 0);
