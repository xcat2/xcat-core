#!/usr/bin/env perl
# openEuler 22.03 and 24.03 ship pam_systemd.so in systemd-pam, not in systemd. Without it, sshd
# opens no logind session, so a command that updatenode runs over ssh stays in sshd.service. The
# remoteshell postscript restarts sshd, and systemd then logs "Found left-over process" for every
# process of that command. openEuler 20.03 has no systemd-pam: pam_systemd.so is in systemd there.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/../../perl-xCAT";
use lib "$FindBin::Bin/../../xCAT-server/lib/perl";
use lib "$FindBin::Bin/../../xCAT-server/share/xcat/netboot/imgutils";
use Test::More;
use XCAT::Test::File qw(repo_path);
use xCAT::SvrUtils;
use imgutils;

# The service list includes the compute list through ${XCATROOT}.
$ENV{XCATROOT} = repo_path('xCAT-server');

sub packages {
    my ($dir, $profile, $os, $arch) = @_;
    my $file = xCAT::SvrUtils::get_pkglist_file_name(repo_path($dir), $profile, $os, $arch);
    return (undef, {}) unless $file;
    my %p = imgutils::get_package_names($file);
    my (%names, @bad);
    for my $pass (values %p) {
        push @bad, @{ $pass->{INCLUDEBAD} // [] };
        $names{$_} = 1 for map { @{ $pass->{$_} } } grep { !/^(?:INCLUDEBAD|ENVLIST)$/ } keys %$pass;
    }
    $names{"INCLUDEBAD $_"} = 1 for @bad;
    return ($file, \%names);
}

for my $c (
    [ 'xCAT-server/share/xcat/install/openeuler', 'compute' ],
    [ 'xCAT-server/share/xcat/install/openeuler', 'service' ],
    [ 'xCAT-server/share/xcat/netboot/openeuler', 'compute' ],
) {
    my ($dir, $profile) = @$c;
    for my $os (qw(openeuler22.03sp4 openeuler24.03sp4 openeuler24.03)) {
        for my $arch (qw(x86_64 ppc64le)) {
            my ($file, $names) = packages($dir, $profile, $os, $arch);
            ok($names->{'openssh-server'}, "$dir $profile $os $arch: the list is read and installs openssh-server");
            ok($names->{'systemd-pam'}, "$dir $profile $os $arch: the list installs systemd-pam");
            ok(!(grep { /^INCLUDEBAD/ } keys %$names), "$dir $profile $os $arch: every include resolves");
        }
    }
    my ($file, $names) = packages($dir, $profile, 'openeuler20.03sp4', 'x86_64');
    ok($names->{'openssh-server'}, "$dir $profile openeuler20.03sp4: the list is read");
    ok(!$names->{'systemd-pam'}, "$dir $profile openeuler20.03sp4: the list names no systemd-pam, which 20.03 does not ship");
}

done_testing();
