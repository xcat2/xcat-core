#!/usr/bin/env perl
use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/../../perl-xCAT";
use lib "$FindBin::Bin/../../xCAT-server/lib/perl";
use File::Path qw(make_path);
use File::Slurper qw(write_text);
use File::Temp qw(tempdir);
use Test::More;
use XCAT::Test::File qw(repo_path);

my $root = tempdir(CLEANUP => 1);
make_path("$root/db");
local $ENV{XCATROOT} = $root;
local $ENV{XCATCFG} = "SQLite:$root/db";
our %XCATSITEVALS;
local %XCATSITEVALS = (disablecredfilecheck => 1, nodestatus => 0, tftpdir => "$root/site");
symlink(repo_path('xCAT-server/lib/xcat/plugins'), "$root/xCAT_plugin") or die $!;
symlink(repo_path('xCAT-server/lib/xcat/monitoring'), "$root/xCAT_monitoring") or die $!;
unshift @INC, $root;
require xCAT_plugin::destiny;

my %table = map { $_ => xCAT::Table->new($_, -create => 1) } qw(nodelist nodehm nodetype noderes chain);

sub add_node {
    my ($node, $arch, $directory) = @_;
    my $res = { xcatmaster => '192.0.2.1' };
    $res->{tftpdir} = "$root/$directory" if defined $directory;
    $table{nodelist}->setAttribs({ node => $node }, { groups => 'compute' });
    $table{nodetype}->setAttribs({ node => $node }, { arch => $arch });
    $table{noderes}->setAttribs({ node => $node }, $res);
}

sub boot_files {
    my ($directory, @files) = @_;
    make_path("$root/$directory/xcat");
    write_text("$root/$directory/xcat/$_", "$_\n") for @files;
}

sub set_destiny {
    my ($state, @nodes) = @_;
    my $params = {};
    my @replies;
    xCAT_plugin::destiny::process_request(
        { command => ['setdestiny'], arg => [$state], node => \@nodes, bootparams => $params },
        sub { push @replies, shift }, sub { die 'unexpected subrequest' });
    return ($params, \@replies);
}

boot_files('site', qw(genesis.kernel.x86_64 genesis.fs.x86_64.lzma));
boot_files('custom', qw(genesis.kernel.x86_64 genesis.fs.x86_64.gz
                        genesis.kernel.ppc64le genesis.fs.ppc64le.gz));
boot_files('legacy', qw(nbk.x86_64 nkfs.x86_64.gz));
add_node('cn1', 'x86_64', 'custom');
add_node('cn2', 'x86_64');
add_node('cn3', 'ppc64el', 'custom');
add_node('cn4', 'x86_64', 'legacy');

my ($params, $replies) = set_destiny('shell', qw(cn1 cn2 cn3 cn4));
is($params->{cn1}[0]{initrd}, 'xcat/genesis.fs.x86_64.gz', 'the node directory overrides the site');
is($params->{cn2}[0]{initrd}, 'xcat/genesis.fs.x86_64.lzma', 'the next node uses the site directory');
is($params->{cn3}[0]{kernel}, 'xcat/genesis.kernel.ppc64le', 'the node directory has the exact POWER kernel');
is($params->{cn3}[0]{initrd}, 'xcat/genesis.fs.ppc64le.gz', 'the initrd matches the POWER kernel');
is($params->{cn4}[0]{kernel}, 'xcat/nbk.x86_64', 'the node has only a legacy kernel');
is($params->{cn4}[0]{initrd}, 'xcat/nkfs.x86_64.gz', 'the legacy initrd stays in the node directory');
is($params->{cn4}[0]{kcmdline}, 'quiet xcatd=192.0.2.1:3001', 'legacy boot omits destiny');
my @warnings = map { @{ $_->{warning} || [] } } @$replies;
like(join("\n", @warnings), qr/legacy nbk\.x86_64/, 'warn about legacy boot');

done_testing();
