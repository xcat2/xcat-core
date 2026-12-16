#!/usr/bin/env perl
use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Temp qw(tempdir);
use Test::More;
use XCAT::Test::File qw(repo_path);

my $dir = tempdir(CLEANUP => 1);
$ENV{XCATROOT} = repo_path('xCAT-server');
$ENV{XCATCFG} = "$dir/config";
mkdir $ENV{XCATCFG} or die "mkdir $ENV{XCATCFG}: $!";
require lib;
lib->import(repo_path('perl-xCAT'), repo_path('xCAT-server/lib/perl'));
require xCAT::Postage;

my $keys = "-----BEGIN PGP PUBLIC KEY BLOCK-----\n\nmQENBGhdmn0BCADtrusted\n-----END PGP PUBLIC KEY BLOCK-----\n";
my $reads = 0;
my $reader = sub { $reads++; return $keys };
my $url = 'https://repos.openhpc.example.invalid/OpenHPC/4/updates/openEuler_24.03';

sub export_for {
    my ($os, $otherpkgdir, $read) = @_;
    $reads = 0;
    return xCAT::Postage::otherpkgs_trusted_keys_export($os, $otherpkgdir, $read // $reader);
}

is(export_for('openeuler24.03sp4', "$url,https://repo.openeuler.example.invalid/update/x86_64"),
    "XCAT_RPM_TRUSTED_KEYS='$keys'\nexport XCAT_RPM_TRUSTED_KEYS\n",
    'an openEuler node with URL otherpkgdir repositories receives the keys the MN trusts');
is($reads, 1, 'the keys are read once for the node');

is(export_for('openeuler24.03sp4', "/install/custom/other,$url"),
    "XCAT_RPM_TRUSTED_KEYS='$keys'\nexport XCAT_RPM_TRUSTED_KEYS\n",
    'a local directory beside a URL repository does not remove the keys');

is(export_for('openeuler24.03sp4', '/install/custom/other'), '',
    'an otherpkgdir without a URL repository exports no keys');
is($reads, 0, 'the keys are not read when no URL repository needs them');

is(export_for('openeuler24.03sp4', undef), '', 'an osimage without otherpkgdir exports no keys');
is(export_for('rhels9.6', $url), '', 'a non-openEuler node exports no keys');
is($reads, 0, 'the keys are not read for a non-openEuler node');

is(export_for('openeuler24.03sp4', $url, sub { '' }), '',
    'an MN without trusted keys exports nothing');
is(export_for('openeuler24.03sp4', $url, sub { "key'quote" }), '',
    'a key text that cannot be single-quoted in mypostscript is not exported');

done_testing();
