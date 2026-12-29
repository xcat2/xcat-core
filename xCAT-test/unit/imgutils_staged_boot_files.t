#!/usr/bin/env perl
use strict;
use warnings;
## no critic (TestingAndDebugging::ProhibitNoWarnings, Variables::RequireLocalizedPunctuationVars)
use Errno qw(EACCES EIO);
use FindBin;
use File::Basename qw(basename);
use File::Slurper qw(read_text write_text);
use File::Temp qw(tempdir);
use lib "$FindBin::Bin/../../perl-xCAT";
use lib "$FindBin::Bin/../../xCAT-server/lib/perl";
use lib "$FindBin::Bin/../../xCAT-server/share/xcat/netboot/imgutils";
use Test::More;

BEGIN {
    *CORE::GLOBAL::rename = sub { return CORE::rename($_[0], $_[1]); };
    *CORE::GLOBAL::link   = sub { return CORE::link($_[0], $_[1]); };
}
use imgutils;

my @modes = qw(statelite stateless);
my @names = ('kernel', map { "initrd-$_.gz" } @modes);

# Publishes a staged kernel and two ramdisks over an older set, with the faults that %case names.
sub publish_case {
    my (%case) = @_;
    my %signals = %{ $case{signals} || {} };
    my $dir     = tempdir(CLEANUP => 1);
    my $staging = File::Temp->newdir('.genimage-boot.XXXXXX', DIR => $dir, CLEANUP => 1);
    write_text("$staging/$_", "new $_\n") for @names;
    if ($case{old}) {
        write_text("$dir/$_", "old $_\n") for @names;
    }
    my ($ok, $error);
    {
        no warnings 'redefine';
        local $SIG{INT} = local $SIG{TERM} = sub { die "Interrupted\n" };
        local *CORE::GLOBAL::link = sub {
            if (defined $case{link} && $_[0] eq "$dir/$case{link}") {
                $! = EACCES;
                return 0;
            }
            return CORE::link($_[0], $_[1]);
        };
        local *CORE::GLOBAL::rename = sub {
            if (defined $case{applied} && $_[0] eq "$staging/$case{applied}") {
                CORE::rename($_[0], $_[1]);
                $! = EIO;
                return 0;
            }
            if ((defined $case{rename} && $_[0] eq "$staging/$case{rename}")
                || (defined $case{rollback} && $_[0] eq "$staging/previous-$case{rollback}")) {
                unlink("$staging/previous-$case{lost}") if defined $case{lost};
                $! = EACCES;
                return 0;
            }
            my $moved = CORE::rename($_[0], $_[1]);
            if ($moved && %signals) {
                if (my $signal = delete $signals{basename($_[0])}) {
                    kill($signal, $$) or die "Cannot send $signal: $!";
                }
            }
            return $moved;
        };
        $ok    = eval { imgutils::publish_staged_boot_files($staging, $dir, @modes) };
        $error = $@;
    }
    is_deeply(\%signals, {}, 'sent all requested signals') if $case{signals};
    undef $staging;
    my %state = map { $_ => (-e "$dir/$_" ? read_text("$dir/$_") : undef) } @names;
    return ($ok, $error, $dir, \%state);
}

sub set_of {
    my ($age) = @_;
    return { map { $_ => "$age $_\n" } @names };
}

for my $old (1, 0) {
    my $label = $old ? 'over an older set' : 'on a first build';
    my ($ok, $error, $dir, $state) = publish_case(old => $old);
    ok($ok, "publication $label completes") or diag($error);
    is_deeply($state, set_of('new'), "publication $label puts the new kernel and both ramdisks in place");
    is_deeply([ glob("$dir/.genimage*") ], [], "publication $label removes the staging directory");
}

for my $name (@names) {
    my $signal = $name eq 'kernel' ? 'INT' : 'TERM';
    my $label = "SIG$signal after publishing $name";
    my ($ok, $error, $dir, $state) = publish_case(old => 1, signals => { $name => $signal });
    ok(!$ok, "$label stops publication");
    like($error, qr/Interrupted while publishing boot files/, "$label reports the interruption");
    is_deeply($state, set_of('old'), "$label restores the previous set");
    is_deeply([ glob("$dir/.genimage*") ], [], "$label removes the staging directory");
}

{
    my ($ok, $error, $dir, $state) = publish_case(signals => { 'initrd-statelite.gz' => 'INT' });
    ok(!$ok, 'an interrupted first build fails');
    is_deeply($state, { map { $_ => undef } @names }, 'an interrupted first build leaves no partial set');
}

{
    my ($ok, $error, $dir, $state) = publish_case(old => 1,
        signals => { 'initrd-statelite.gz' => 'TERM', 'previous-initrd-statelite.gz' => 'INT' });
    ok(!$ok, 'a second signal during rollback does not turn failure into success');
    is_deeply($state, set_of('old'), 'rollback finishes despite a second signal');
}

{
    my ($ok, $error, $dir, $state) = publish_case(old => 1, rename => 'initrd-stateless.gz',
        signals => { 'previous-initrd-statelite.gz' => 'TERM' });
    like($error, qr/failed to publish the initial ramdisk for stateless/, 'a signal during rollback preserves the rename error');
    is_deeply($state, set_of('old'), 'rollback after a failed rename finishes despite a signal');
}

{
    my ($ok, $error, $dir, $state) = publish_case(old => 1, rollback => 'kernel', signals => { kernel => 'INT' });
    like($error, qr/Interrupted.*kernel rollback failed/, 'an interrupted build reports a failed rollback');
    my ($kept) = glob("$dir/.genimage-boot.*/previous-kernel");
    is(defined $kept ? read_text($kept) : undef, "old kernel\n", 'the previous kernel is kept for recovery');
}

for my $name (@names) {
    my ($ok, $error, $dir, $state) = publish_case(old => 1, link => $name);
    ok(!$ok, "a failed backup of $name stops the publication");
    like($error, qr/^Error: failed to preserve the previous (?:kernel|initial ramdisk for \w+): /, "the error names the $name backup");
    is_deeply($state, set_of('old'), "a failed backup of $name keeps the older set");
}

for my $name (@names) {
    my ($ok, $error, $dir, $state) = publish_case(old => 1, rename => $name);
    ok(!$ok, "a failed rename of $name stops the publication");
    like($error, qr/^Error: failed to publish the (?:kernel|initial ramdisk for \w+): /, "the error names the $name rename");
    is_deeply($state, set_of('old'), "a failed rename of $name puts the older set back");
    is_deeply([ glob("$dir/.genimage*") ], [], "a failed rename of $name removes the staging directory");
}

for my $name (@names) {
    my ($ok, $error, $dir, $state) = publish_case(old => 1, applied => $name);
    ok(!$ok, "a rename of $name that reports a failure after it moved the file stops the publication");
    is_deeply($state, set_of('old'), "a rename of $name that reports a failure after it moved the file puts the older set back");
    is_deeply([ glob("$dir/.genimage*") ], [], "a rename of $name that reports a failure after it moved the file removes the staging directory");
}

{
    my ($ok, $error, $dir, $state) = publish_case(old => 0, applied => 'initrd-stateless.gz');
    ok(!$ok, 'a rename that reports a failure after it moved the file on a first build stops the publication');
    is_deeply($state, { map { $_ => undef } @names }, 'a rename that reports a failure after it moved the file on a first build leaves no kernel or ramdisk');
}

{
    my ($ok, $error, $dir, $state) = publish_case(old => 0, rename => 'initrd-stateless.gz');
    ok(!$ok, 'a failed rename on a first build stops the publication');
    is_deeply($state, { map { $_ => undef } @names }, 'a failed rename on a first build leaves no kernel or ramdisk');
}

SKIP: {
    skip 'link() of a symbolic link is checked on Linux', 2 unless $^O eq 'linux';
    my $dir     = tempdir(CLEANUP => 1);
    my $staging = File::Temp->newdir('.genimage-boot.XXXXXX', DIR => $dir, CLEANUP => 1);
    write_text("$staging/$_", "new $_\n") for @names;
    symlink('missing-kernel', "$dir/kernel") or die "symlink: $!";
    write_text("$dir/$_", "old $_\n") for grep { $_ ne 'kernel' } @names;
    my $ok;
    {
        no warnings 'redefine';
        local *CORE::GLOBAL::rename = sub {
            if ($_[0] eq "$staging/initrd-stateless.gz") {
                $! = EACCES;
                return 0;
            }
            return CORE::rename($_[0], $_[1]);
        };
        $ok = eval { imgutils::publish_staged_boot_files($staging, $dir, @modes) };
    }
    ok(!$ok, 'a failed rename over a dangling kernel link stops the publication');
    is(readlink("$dir/kernel"), 'missing-kernel', 'a dangling kernel link is put back instead of removed');
}

{
    my ($ok, $error, $dir, $state) = publish_case(old => 1, rename => 'initrd-stateless.gz', rollback => 'initrd-statelite.gz');
    ok(!$ok, 'a failed rollback stops the publication');
    like($error, qr/initial ramdisk for statelite rollback failed: .*Boot files retained in \Q$dir\E\/\.genimage-boot\./,
        'the error names the file that could not be put back and the directory that keeps it');
    is($state->{kernel}, "old kernel\n", 'the kernel is still put back after a failed rollback of a ramdisk');
    my ($kept) = glob("$dir/.genimage-boot.*/previous-initrd-statelite.gz");
    ok(defined $kept, 'the staging directory keeps the previous ramdisk that could not be put back');
    is(defined $kept ? read_text($kept) : undef, "old initrd-statelite.gz\n", 'the kept file is the previous ramdisk');
}

{
    my ($ok, $error, $dir, $state) = publish_case(old => 1, rename => 'initrd-stateless.gz', lost => 'kernel');
    ok(!$ok, 'a rollback whose backup is gone stops the publication');
    like($error, qr/kernel rollback failed: .*Boot files retained in \Q$dir\E\/\.genimage-boot\./,
        'the error names the kernel whose backup is gone');
    is($state->{kernel}, "new kernel\n", 'the published kernel is not removed when its backup is gone');
    is($state->{'initrd-statelite.gz'}, "old initrd-statelite.gz\n", 'the ramdisk with a backup is still put back');
    ok(scalar(glob("$dir/.genimage-boot.*")), 'the staging directory is kept when a backup is gone');
}

done_testing();
