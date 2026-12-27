#!/usr/bin/env perl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/../../perl-xCAT";
use lib "$FindBin::Bin/../../xCAT-server/lib/perl";
use lib "$FindBin::Bin/../../xCAT-server/share/xcat/netboot/imgutils";
use File::Path qw(make_path);
use File::Slurper qw(read_binary write_binary);
use File::Temp qw(tempdir);
use Test::More;
use XCAT::Test::File qw(slurp_repo_file);
use imgutils;

my $root = tempdir(CLEANUP => 1);
my $image = "$root/image";
make_path("$image/usr/lib/systemd/system");
write_binary("$image/usr/lib/systemd/system/kdump.service", "[Service]\n");
my $dropin = "$image/etc/systemd/system/kdump.service.d/xcat-dump-memory.conf";
my $first = "$root/first.conf";
my $second = "$root/second.conf";
my $first_policy = "[Unit]\nConditionKernelCommandLine=|crashkernel\n";
my $second_policy = "[Unit]\nConditionKernelCommandLine=|fadump\n\n";
write_binary($first, $first_policy);
write_binary($second, $second_policy);

imgutils::skip_kdump_without_dump_memory($image, $first);
is(scalar read_binary($dropin), $first_policy, 'creates the drop-in from the supplied policy');
chmod oct('0640'), $dropin or die "chmod: $!";
my @metadata = (stat($dropin))[2, 4, 5];
for my $case ([$second, $second_policy], [$first, $first_policy], [$first, $first_policy]) {
    my ($path, $policy) = @$case;
    imgutils::skip_kdump_without_dump_memory($image, $path);
    is(scalar read_binary($dropin), $policy, 'each call uses the supplied policy without changing its bytes');
    is_deeply([(stat($dropin))[2, 4, 5]], \@metadata, 'preserves the destination metadata');
}

my $default = slurp_repo_file('xCAT-server/share/xcat/netboot/imgutils/xcat-dump-memory.conf');
imgutils::skip_kdump_without_dump_memory($image, undef);
is(scalar read_binary($dropin), $default, 'an undefined path uses the module policy after an override');
imgutils::skip_kdump_without_dump_memory($image, $second);
imgutils::skip_kdump_without_dump_memory($image);
is(scalar read_binary($dropin), $default, 'an omitted path uses the module policy after an override');

my $missing = "$root/missing.conf";
my $succeeded = eval { imgutils::skip_kdump_without_dump_memory($image, $missing); 1 };
my $error = $@;
ok(!$succeeded, 'a missing policy raises an error');
like($error, qr/Cannot read \Q$missing\E:/, 'identifies the requested missing policy');
is(scalar read_binary($dropin), $default, 'a missing policy does not truncate the existing drop-in');
is_deeply([(stat($dropin))[2, 4, 5]], \@metadata, 'a missing policy leaves destination metadata unchanged');

SKIP: {
    skip 'permission denial requires an unprivileged user', 4 unless $>;
    chmod 0, $first or die "chmod: $!";
    $succeeded = eval { imgutils::skip_kdump_without_dump_memory($image, $first); 1 };
    $error = $@;
    chmod oct('0600'), $first or die "chmod: $!";
    ok(!$succeeded, 'an unreadable policy raises an error');
    like($error, qr/Cannot read \Q$first\E:/, 'identifies the requested unreadable policy');
    is(scalar read_binary($dropin), $default, 'an unreadable policy does not truncate the existing drop-in');
    is_deeply([(stat($dropin))[2, 4, 5]], \@metadata, 'an unreadable policy leaves destination metadata unchanged');
}

my $without_kdump = "$root/without-kdump";
make_path($without_kdump);
$succeeded = eval { imgutils::skip_kdump_without_dump_memory($without_kdump, $missing); 1 };
$error = $@;
ok($succeeded, 'an image without kdump does not need the supplied policy') or diag($error);
ok(!-e "$without_kdump/etc/systemd/system/kdump.service.d", 'an image without kdump gets no drop-in');

done_testing();
