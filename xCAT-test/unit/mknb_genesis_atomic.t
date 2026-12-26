#!/usr/bin/env perl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/../../perl-xCAT";
use lib "$FindBin::Bin/../../xCAT-server/lib/perl";
use Digest::SHA qw(sha256_hex);
use English qw(-no_match_vars);
use Errno qw(EACCES EPERM);
use File::Path qw(make_path);
use File::Slurper qw(read_text write_text);
use File::Temp qw(tempdir);
use Test::More;
use XCAT::Test::File qw(repo_path);

our ($fail_rename, $rename_calls, $denied_mode, $denied_group);
BEGIN {
    *CORE::GLOBAL::chown = sub {
        if (defined($denied_group) && $_[1] == $denied_group) {
            $! = EPERM;
            return 0;
        }
        return CORE::chown($_[0], $_[1], @_[2 .. $#_]);
    };
    *CORE::GLOBAL::chmod = sub {
        if (defined($denied_mode) && $_[0] == $denied_mode) {
            $! = EACCES;
            return 0;
        }
        return CORE::chmod($_[0], @_[1 .. $#_]);
    };
    *CORE::GLOBAL::rename = sub ($$) {
        if ($fail_rename && ++$rename_calls == $fail_rename) {
            $! = EACCES;
            return 0;
        }
        return CORE::rename($_[0], $_[1]);
    };
}

my %temp_options = (CLEANUP => 1);
$temp_options{DIR} = $ARGV[0] if @ARGV;
my $root = tempdir(%temp_options);
$ENV{XCATROOT} = repo_path('xCAT-server');
$ENV{XCATCFG} = "$root/config";
make_path($ENV{XCATCFG});
require(repo_path('xCAT-server/lib/xcat/plugins/mknb.pm'));
my @sources = qw(kernel initramfs.cpio.gz xcat-genesis.manifest);
my @destinations = qw(genesis.kernel.x86_64 genesis.fs.x86_64.gz genesis.exact-arch.x86_64);
my @old_modes = (oct('604'), oct('600'), oct('644'));
my @contents = ('new kernel', 'new initrd', "format=xcat-genesis\nversion=1\narchitecture=x86_64\n");

sub fixture {
    my ($name, $existing) = @_;
    my $dir = "$root/$name";
    make_path("$dir/export", "$dir/tftp/xcat");
    my @sums;
    for my $index (0..2) {
        write_text("$dir/export/$sources[$index]", $contents[$index]);
        push @sums, sha256_hex($contents[$index]) . "  $sources[$index]\n";
        if ($existing) {
            write_text("$dir/tftp/xcat/$destinations[$index]", "old $index");
            chmod $old_modes[$index], "$dir/tftp/xcat/$destinations[$index]" or die $!;
        }
    }
    write_text("$dir/export/SHA256SUMS", join('', @sums));
    return $dir;
}

sub entries {
    my ($directory) = @_;
    opendir(my $handle, $directory) or die $!;
    my @names = sort grep { $_ ne '.' && $_ ne '..' } readdir($handle);
    closedir($handle) or die $!;
    return \@names;
}

my $old_umask = umask oct('027');
for my $existing (0, 1) {
    for my $failure (0..3) {
        subtest "existing=$existing rename failure=$failure" => sub {
            my $dir = fixture("rename-$existing-$failure", $existing);
            local $fail_rename = $failure;
            local $rename_calls = 0;
            my ($result, $error) = xCAT_plugin::mknb::_install_prebuilt_genesis("$dir/export", "$dir/tftp", 'x86_64');
            if ($failure) {
                is($result, undef, 'failed publication returns no initrd');
                like($error, qr/^Unable to install Genesis artifact:/, 'publication failure is reported');
            } else {
                is($error, undef, 'publication succeeds');
                is($result, "$dir/tftp/xcat/genesis.fs.x86_64.gz", 'published initrd path is returned');
            }
            my $present = $existing || !$failure;
            is_deeply(entries("$dir/tftp/xcat"), $present ? [sort @destinations] : [],
                'only complete published artifacts remain');
            if ($present) {
                for my $index (0..2) {
                    my $path = "$dir/tftp/xcat/$destinations[$index]";
                    is(read_text($path), $failure ? "old $index" : $contents[$index],
                        'artifact content is installed or rolled back');
                    my $mode = $failure ? $old_modes[$index] : oct('644');
                    is((stat($path))[2] & oct('777'), $mode,
                        'publication sets permissions and rollback preserves prior permissions');
                }
            }
        };
    }
}

sub change_kernel_group {
    my ($path) = @_;
    my $current = (stat($path))[5];
    my @groups = split ' ', $EGID;
    push @groups, 1 if $EUID == 0;
    for my $group (@groups) {
        return $group if $group != $current && chown(-1, $group, $path);
    }
    plan skip_all => 'requires a second group';
}

subtest 'rollback restores the kernel group and initrd owner' => sub {
    my $dir = fixture('ownership', 1);
    my ($kernel, $initrd) = map { "$dir/tftp/xcat/$_" } @destinations[0, 1];
    my $group = change_kernel_group($kernel);
    if ($EUID == 0) {
        chown(1, -1, $initrd) or die $!;
    }
    my @owner = (stat($initrd))[4, 5];
    chmod oct('640'), $kernel or die $!;
    local $fail_rename = 3;
    local $rename_calls = 0;
    my (undef, $error) = xCAT_plugin::mknb::_install_prebuilt_genesis("$dir/export", "$dir/tftp", 'x86_64');
    like($error, qr/^Unable to install Genesis artifact:/, 'publication failed after replacing both files');
    is((stat($kernel))[5], $group, 'kernel keeps its group');
    is((stat($kernel))[2] & oct('777'), oct('640'), 'the group can read the kernel');
    is_deeply([(stat($initrd))[4, 5]], \@owner, 'initrd keeps its owner and group');
};

for my $op (qw(chmod chown)) {
    subtest "backup $op denied" => sub {
        my $dir = fixture("$op-failure", 1);
        my $kernel = "$dir/tftp/xcat/$destinations[0]";
        local $denied_mode = $op eq 'chmod' ? $old_modes[0] : undef;
        local $denied_group = $op eq 'chown' ? change_kernel_group($kernel) : undef;
        my ($result, $error) = xCAT_plugin::mknb::_install_prebuilt_genesis("$dir/export", "$dir/tftp", 'x86_64');
        is($result, undef, 'no initrd is published');
        local $! = $op eq 'chmod' ? EACCES : EPERM;
        is($error, "Unable to preserve Genesis artifact: $kernel: $!", 'backup failure is reported');
        is_deeply(entries("$dir/tftp/xcat"), [sort @destinations], 'no staging files remain');
        for my $index (0..2) {
            my $path = "$dir/tftp/xcat/$destinations[$index]";
            is(read_text($path), "old $index", "$destinations[$index] keeps its content");
            is((stat($path))[2] & oct('777'), $old_modes[$index], "$destinations[$index] keeps its permissions");
        }
    };
}

my $copy = \&xCAT_plugin::mknb::copy;
for my $failure (1..6) {
    subtest "copy failure=$failure" => sub {
        my $dir = fixture("copy-$failure", 1);
        my $copies = 0;
        no warnings 'redefine';
        local *xCAT_plugin::mknb::copy = sub {
            return 0 if ++$copies == $failure;
            return $copy->(@_);
        };
        my ($result, $error) = xCAT_plugin::mknb::_install_prebuilt_genesis("$dir/export", "$dir/tftp", 'x86_64');
        is($result, undef, 'copy failure returns no initrd');
        like($error, qr/^Unable to (?:stage|preserve) Genesis artifact:/, 'copy failure is reported');
        is_deeply(entries("$dir/tftp/xcat"), [sort @destinations], 'copy failure leaves no staging entries');
        for my $index (0..2) {
            is(read_text("$dir/tftp/xcat/$destinations[$index]"), "old $index", 'copy failure preserves published content');
        }
    };
}

SKIP: {
    skip 'root can write mode-500 directories', 5 if $< == 0;
    my $dir = fixture('unwritable-destination', 1);
    chmod oct('500'), "$dir/tftp/xcat" or die $!;
    my ($result, $error) = xCAT_plugin::mknb::_install_prebuilt_genesis("$dir/export", "$dir/tftp", 'x86_64');
    chmod oct('700'), "$dir/tftp/xcat" or die $!;
    is($result, undef, 'an unwritable destination returns no initrd');
    like($error, qr/^Unable to stage Genesis artifact:/, 'staging allocation failure is reported');
    is_deeply(entries("$dir/tftp/xcat"), [sort @destinations], 'staging allocation failure leaves no partial files');
    for my $defect ('symlink', 'checksum') {
        my $invalid = fixture("invalid-$defect", 1);
        my $expected;
        if ($defect eq 'symlink') {
            rename("$invalid/export/kernel", "$invalid/linked-kernel") or die $!;
            symlink('../linked-kernel', "$invalid/export/kernel") or die $!;
            $expected = "Missing Genesis artifact: $invalid/export/kernel";
        } else {
            write_text("$invalid/export/SHA256SUMS", join('',
                map { sha256_hex($contents[$_]) . "  $sources[$_]\n" } (1, 2)));
            $expected = 'Missing Genesis checksum entry: kernel';
        }
        chmod oct('500'), "$invalid/tftp/xcat" or die $!;
        my (undef, $invalid_error) = xCAT_plugin::mknb::_install_prebuilt_genesis("$invalid/export", "$invalid/tftp", 'x86_64');
        chmod oct('700'), "$invalid/tftp/xcat" or die $!;
        is($invalid_error, $expected, 'artifact validation still precedes staging allocation');
    }
}
umask $old_umask;

done_testing();
