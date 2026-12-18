#!/usr/bin/env perl
use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Temp qw(tempdir);
use MIME::Base64 qw(decode_base64 encode_base64);
use Test::More;
use XCAT::Test::File qw(repo_path);

my $dir = tempdir(CLEANUP => 1);
$ENV{XCATROOT} = repo_path('xCAT-server');
$ENV{XCATCFG} = "$dir/config";
mkdir $ENV{XCATCFG} or die "mkdir $ENV{XCATCFG}: $!";
require lib;
lib->import(repo_path('perl-xCAT'), repo_path('xCAT-server/lib/perl'));
require xCAT::Postage;

# rpm writes a Version header and a blank line before each key body. gpg needs the blank line.
my $keys = join('', map {
        "-----BEGIN PGP PUBLIC KEY BLOCK-----\nVersion: rpm-4.18.2\n\nmQENBGhdmn0BCAD$_\n=abcd\n-----END PGP PUBLIC KEY BLOCK-----\n\n"
    } qw(first second));
my $export = "XCAT_RPM_TRUSTED_KEYS_BASE64='" . encode_base64($keys, '') . "'\nexport XCAT_RPM_TRUSTED_KEYS_BASE64\n";
my $reads = 0;
my $reader = sub { $reads++; return $keys };
my $url = 'https://repos.openhpc.example.invalid/OpenHPC/4/updates/openEuler_24.03';

sub export_for {
    my ($os, $otherpkgdir, $read) = @_;
    $reads = 0;
    return xCAT::Postage::otherpkgs_trusted_keys_export($os, $otherpkgdir, $read // $reader);
}

is(export_for('openeuler24.03sp4', "$url,https://repo.openeuler.example.invalid/update/x86_64"),
    $export,
    'an openEuler node with URL otherpkgdir repositories receives the keys the MN trusts');
is($reads, 1, 'the keys are read once for the node');

# getpostscript delivers mypostscript through egrep -v '^ *$' | sed -e 's/^ *//' on the node.
my @lines = split(/\n/, export_for('openeuler24.03sp4', $url));
is_deeply([grep { /^\s*$/ || /^\s/ } @lines], [],
    'no exported line is blank or starts with a space, so the node filter keeps every line');
my ($encoded) = map { /^XCAT_RPM_TRUSTED_KEYS_BASE64='([^']*)'$/ ? $1 : () } @lines;
is(defined($encoded) ? decode_base64($encoded) : undef, $keys,
    'the exported value decodes to the keys the MN trusts, blank lines included');

is(export_for('openeuler24.03sp4', "/install/custom/other,$url"),
    $export,
    'a local directory beside a URL repository does not remove the keys');

is(export_for('openeuler24.03sp4', '/install/custom/other'), '',
    'an otherpkgdir without a URL repository exports no keys');
is($reads, 0, 'the keys are not read when no URL repository needs them');

is(export_for('openeuler24.03sp4', undef), '', 'an osimage without otherpkgdir exports no keys');
is(export_for('rhels9.6', $url), '', 'a non-openEuler node exports no keys');
is($reads, 0, 'the keys are not read for a non-openEuler node');

is(export_for('openeuler24.03sp4', $url, sub { '' }), '',
    'an MN without trusted keys exports nothing');
like(export_for('openeuler24.03sp4', $url, sub { "key'quote" }), qr/^XCAT_RPM_TRUSTED_KEYS_BASE64='[A-Za-z0-9+\/=]+'$/m,
    'a key text with a quote is exported in base64');

done_testing();
