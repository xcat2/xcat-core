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

sub node_errors {
    my ($replies) = @_;
    my @nodes = map { @{ $_->{node} || [] } } @$replies;
    return grep { $_->{errorcode} && $_->{errorcode}[0] } @nodes;
}

sub chain {
    my ($node) = @_;
    return $table{chain}->getNodeAttribs($node, [qw(currstate currchain)]);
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

boot_files('partial', qw(genesis.kernel.x86_64 nbk.x86_64 nkfs.x86_64.gz));
add_node('cn5', 'x86_64', 'partial');
my $previous = { currstate => 'boot', currchain => 'install' };
$table{chain}->setAttribs({ node => 'cn5' }, $previous);
($params, $replies) = set_destiny('standby,boot', qw(cn1 cn5 cn2));
my @errors = node_errors($replies);
is_deeply([map { $_->{name}[0] } @errors], ['cn5'], 'only the node without an initrd fails');
like($errors[0]{error}[0], qr{initrd.*x86_64.*\Q$root/partial/xcat\E}, 'the error identifies the missing image');
ok(!exists $params->{cn5}, 'a Genesis kernel without an initrd does not select legacy files');
is_deeply(chain('cn5'), $previous, 'the failed node keeps its state and chain');
for my $node (qw(cn1 cn2)) {
    is_deeply(chain($node), { currstate => 'standby', currchain => 'boot' },
        "$node advances despite the incomplete image");
    is($params->{$node}[0]{kcmdline}, 'quiet xcatd=192.0.2.1:3001 destiny=standby', "$node boots standby");
}

boot_files('partial', 'genesis.fs.x86_64.gz');
($params, $replies) = set_destiny('shell,boot', 'cn5');
is_deeply([node_errors($replies)], [], 'a retry clears the error');
is($params->{cn5}[0]{initrd}, 'xcat/genesis.fs.x86_64.gz', 'a retry picks up the restored initrd');
is_deeply(chain('cn5'), { currstate => 'shell', currchain => 'boot' }, 'the retry updates the chain');

add_node('cn6', 'x86_64', 'empty');
($params, $replies) = set_destiny('standby', qw(cn6 cn5));
is_deeply([map { $_->{name}[0] } node_errors($replies)], ['cn6'], 'no kernel is a per-node error');
ok(!exists $params->{cn6}, 'an empty node directory does not fall back to the site files');
is(chain('cn5')->{currstate}, 'standby', 'a missing kernel does not stop the next node');

$table{chain}->setAttribs({ node => 'cn6' }, { currstate => 'discover', currchain => 'runcmd=bmcsetup,boot' });
my (@responses, @requests);
xCAT_plugin::destiny::process_request(
    { command => ['nextdestiny'], node => ['cn6'] },
    sub { push @responses, shift }, sub { push @requests, shift });
is_deeply([node_errors(\@responses)], [], 'a running node does not need a local boot image');
is($responses[0]{node}[0]{destiny}[0], 'runcmd=bmcsetup', 'the node gets its next command immediately');
is_deeply(chain('cn6'), { currstate => 'runcmd=bmcsetup', currchain => 'boot' }, 'the chain advances once');
is($requests[0]{command}[0], 'nodeset', 'the loader still gets a request');
is($requests[0]{arg}[0], 'enact', 'the loader applies the saved state');
($params, $replies) = set_destiny('enact', 'cn6');
is_deeply([map { $_->{name}[0] } node_errors($replies)], ['cn6'], 'enact still requires the boot files');
ok(!exists $params->{cn6}, 'enact returns no boot files for the empty directory');

{
    no warnings qw(once redefine);
    local *xCAT::BootUtils::vsmp_tftpdir = sub { return "$root/vsmp"; };
    make_path("$root/vsmp");
    symlink("$root/custom/xcat", "$root/vsmp/xcat") or die $!;
    add_node('cn7', 'x86_64', 'empty');
    add_node('cn8', 'x86_64');
    $table{noderes}->setNodesAttribs([qw(cn7 cn8)], { netboot => 'vsmppxe' });
    ($params, $replies) = set_destiny('shell', qw(cn7 cn8 cn2));
    is_deeply([node_errors($replies)], [], 'the vSMP directory has both boot files');
    is($params->{cn7}[0]{initrd}, 'xcat/genesis.fs.x86_64.gz', 'vSMP ignores the empty node directory');
    is($params->{cn8}[0]{initrd}, 'xcat/genesis.fs.x86_64.gz', 'vSMP ignores the site directory');
    is($params->{cn2}[0]{initrd}, 'xcat/genesis.fs.x86_64.lzma', 'other nodes still use the site directory');
}

done_testing();
