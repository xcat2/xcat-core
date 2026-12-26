#!/usr/bin/env perl
use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/../../perl-xCAT";
use lib "$FindBin::Bin/../../xCAT-server/lib/perl";
use Cwd qw(getcwd);
use File::Path qw(make_path);
use File::Slurper qw(read_text write_text);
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

sub nodeset {
    my ($loader, $state, @nodes) = @_;
    return dispatch_nodeset($loader, { command => ['nodeset'], arg => [$state], node => \@nodes });
}

sub dispatch_nodeset {
    my ($loader, $request) = @_;
    my (@responses, %calls);
    my $cwd = getcwd();
    $loader->($request,
        sub { push @responses, shift },
        sub {
            my ($request, $callback) = @_;
            my $command = $request->{command}[0];
            if ($command eq 'setdestiny') {
                xCAT_plugin::destiny::process_request($request, $callback, sub { die 'unexpected subrequest' });
            } else {
                die "unexpected $command" unless $command =~ /^(?:runbeginpre|runendpre|makedhcp|rsetboot)$/;
                push @{ $calls{$command} }, @{ $request->{node} };
                push @{ $calls{end_actions} }, $request->{arg}[0] if $command eq 'runendpre';
            }
        });
    chdir($cwd) or die $!;
    return (\@responses, \%calls);
}

sub loader_case {
    my ($method, $loader, $dir, $config, $bad_arch, $good_arch) = @_;
    my ($bad, $good) = qw(192.0.2.11 192.0.2.12);
    for my $node ($bad, $good) {
        my $cpu = $node eq $bad ? $bad_arch : $good_arch;
        boot_files($dir, "genesis.kernel.$cpu", "genesis.fs.$cpu.gz");
        add_node($node, $cpu, $method eq 'vsmppxe' ? 'empty' : $dir);
        $table{noderes}->setAttribs({ node => $node }, { netboot => $method });
        $table{nodetype}->setAttribs({ node => $node },
            { os => 'fedora', provmethod => 'netboot', profile => 'compute' });
        $table{osimage}->setAttribs({ imagename => "fedora-$cpu-netboot-compute" }, { osvers => 'fedora30' });
    }

    my $path = "$root/$dir/$config";
    my ($responses, $calls) = nodeset($loader, 'shell', $bad, $good);
    like(read_text("$path/$good"), qr/destiny=shell/, 'initial boot file requests a shell');
    my $original = read_text("$path/$bad");
    ($responses, $calls) = nodeset($loader, 'enact', $bad, $good);
    is_deeply($calls->{end_actions}, ['enact'], 'a saved shell state does not select shell prescripts');

    if ($method eq 'pxe' || $method eq 'yaboot') {
        $table{chain}->setAttribs({ node => $bad }, { currstate => 'offline' });
        ($responses, $calls) = nodeset($loader, 'enact', $bad);
        ok(!exists $calls->{makedhcp}, 'an offline node does not trigger DHCP');
        is_deeply($calls->{end_actions}, ['enact'], 'the offline state does not replace the end action');
        ($responses, $calls) = nodeset($loader, 'enact', $bad, $good);
        is_deeply($calls->{makedhcp}, [$good], 'only the online peer reaches DHCP during enact');
        nodeset($loader, 'shell', $bad);
    }

    unlink "$root/$dir/xcat/genesis.fs.$bad_arch.gz" or die $!;
    ($responses, $calls) = nodeset($loader, 'standby', $bad, $good);
    is_deeply([map { $_->{name}[0] } node_errors($responses)], [$bad], 'reports only the failed node');
    is(read_text("$path/$bad"), $original, 'the failed node keeps its boot file');
    is(chain($bad)->{currstate}, 'shell', 'the failed node keeps its state');
    is(chain($good)->{currstate}, 'standby', 'the healthy node advances');
    like(read_text("$path/$good"), qr/destiny=standby/, 'its boot file advances too');
    is_deeply($calls->{makedhcp}, [$good], 'only the healthy node reaches DHCP');
    is_deeply($calls->{runendpre}, [$good], 'only the healthy node runs end prescripts');

    ($responses, $calls) = nodeset($loader, 'enact', $bad, $good);
    is_deeply($calls->{runendpre}, [$good], 'enact runs end prescripts only for the healthy node');
    is_deeply($calls->{end_actions}, ['enact'], 'neither saved state replaces the requested action');

    ($responses, $calls) = nodeset($loader, 'standby', $bad);
    ok(!exists $calls->{makedhcp} && !exists $calls->{runendpre}, 'no work follows an all-failed request');

    my $pending = { currstate => 'discover', currchain => 'runcmd=bmcsetup,boot' };
    my $advanced = { currstate => 'runcmd=bmcsetup', currchain => 'boot' };
    $table{chain}->setNodesAttribs([$bad, $good], $pending);
    ($responses, $calls) = nodeset($loader, 'next', $bad, $good);
    is_deeply([map { $_->{name}[0] } node_errors($responses)], [$bad], 'nodeset next checks the boot files');
    is(read_text("$path/$bad"), $original, 'nodeset next keeps the boot file when the initrd is missing');
    is_deeply(chain($bad), $pending, 'a failed next leaves the pending command in the chain');
    is_deeply($calls->{runendpre}, [$good], 'next can still advance the healthy node');
    is_deeply(chain($good), $advanced, 'next advances once');

    boot_files($dir, "genesis.fs.$bad_arch.gz");
    ($responses, $calls) = nodeset($loader, 'next', $bad);
    is_deeply([node_errors($responses)], [], 'next succeeds after restoring the initrd');
    is_deeply(chain($bad), $advanced, 'retrying next does not skip the pending command');
    nodeset($loader, 'standby', $bad, $good);
    like(read_text("$path/$bad"), qr/destiny=standby/, 'a retry updates the recovered node');
    ($responses, $calls) = nodeset($loader, 'runimage', $bad, $good);
    ok((grep { $_->{errorcode} && $_->{errorcode}[0] } @$responses), 'an invalid runimage request fails');
    ok(!exists $calls->{makedhcp} && !exists $calls->{runendpre}, 'a global error stops the request');
    like(read_text("$path/$good"), qr/destiny=standby/, 'a global error leaves the boot file alone');

    my $local_boot = $method eq 'yaboot' ? qr/^bye$/m : qr/^LOCALBOOT 0$/m;
    for my $file ("genesis.fs.$bad_arch.gz", "genesis.kernel.$bad_arch") {
        unlink "$root/$dir/xcat/$file" or die $!;
        $table{chain}->setNodesAttribs([$bad, $good],
            { currstate => 'install fedora-compute', currchain => 'runcmd=bmcsetup,boot' });
        write_text("$path/$_", "KERNEL previous-installer\n") for ($bad, $good);
        ($responses, $calls) = nodeset($loader, 'next', $bad, $good);
        is_deeply([node_errors($responses)], [], "a missing $file does not block a completed install");
        my @warnings = map { @{ $_->{warning} || [] } } @$responses;
        is(scalar @warnings, 1, 'only the incomplete image needs a warning');
        like($warnings[0], qr/\Q$bad\E.*Genesis.*local disk/i, 'the warning identifies the affected node');
        for my $node ($bad, $good) {
            is_deeply(chain($node), $advanced, "$node advances once after installation");
            my $entry = read_text("$path/$node");
            like($entry, $local_boot, "$node boots from local disk");
            unlike($entry, qr/previous-installer/, "$node no longer boots the installer");
        }
    }

    $table{chain}->setAttribs({ node => $bad }, { currstate => 'sysclone fedora-compute', currchain => 'shell,boot' });
    write_text("$path/$bad", "KERNEL previous-clone\n");
    ($responses, $calls) = nodeset($loader, 'next', $bad);
    like(read_text("$path/$bad"), $local_boot, 'a completed clone does not start cloning again');

    my $image = 'runimage=http://image.example.test/missing.tgz';
    my $waiting = { currstate => 'discover', currchain => "$image,boot" };
    $table{chain}->setAttribs({ node => $bad }, $waiting);
    $table{chain}->setAttribs({ node => $good }, { currstate => 'install', currchain => "$image,boot" });
    write_text("$path/$good", "KERNEL previous-installer\n");
    {
        no warnings qw(once redefine);
        local *xCAT::Utils::runcmd = sub { return ('404 Not Found') };
        ($responses, $calls) = nodeset($loader, 'next', $good, $bad);
    }
    is_deeply([map { $_->{name}[0] } node_errors($responses)], [$bad], 'only discovery fails on an unavailable image');
    is_deeply(chain($bad), $waiting, 'the failed image step is retryable');
    is_deeply(chain($good), { currstate => $image, currchain => 'boot' }, 'the completed install advances');
    like(read_text("$path/$good"), $local_boot, 'the unavailable image does not leave the installer active');

    my $installed = { currstate => 'install esxi-compute', currchain => 'shell,boot' };
    $table{chain}->setNodesAttribs([$bad, $good], $installed);
    write_text("$path/$_", "KERNEL previous-installer\n") for ($bad, $good);
    my (@commands, @enact);
    xCAT_plugin::destiny::process_request(
        { command => ['nextdestiny'], node => [$bad, $good] },
        sub { push @commands, shift }, sub { push @enact, shift });
    is_deeply([map { $_->{destiny}[0] } map { @{ $_->{node} || [] } } @commands],
        [qw(shell shell)], 'both installers get the next command before the loader runs');
    is_deeply($enact[0]{arg}, ['enact'], 'nextdestiny applies the saved state');
    ($responses, $calls) = dispatch_nodeset($loader, $enact[0]);
    is_deeply([node_errors($responses)], [], 'enact can replace both installer entries');
    like(read_text("$path/$bad"), $local_boot, 'nextdestiny falls back to disk for an incomplete image');
    like(read_text("$path/$good"), qr/destiny=shell/, 'nextdestiny uses a complete Genesis image');

    ($responses, $calls) = nodeset($loader, 'enact', $bad);
    is_deeply([map { $_->{name}[0] } node_errors($responses)], [$bad], 'a later enact still checks the image');

    unlink "$root/$dir/xcat/genesis.fs.$good_arch.gz" or die $!;
    $table{chain}->setAttribs({ node => $bad }, $installed);
    $table{chain}->setAttribs({ node => $good }, { currstate => 'discover', currchain => 'shell,boot' });
    xCAT_plugin::destiny::process_request(
        { command => ['nextdestiny'], node => [$good, $bad] },
        sub { push @commands, shift }, sub { push @enact, shift });
    ($responses, $calls) = dispatch_nodeset($loader, $enact[-1]);
    is_deeply([map { $_->{name}[0] } node_errors($responses)], [$good],
        'only the completed installation can fall back to disk in the same enact');
}

$table{$_} = xCAT::Table->new($_, -create => 1) for qw(mac osimage);
make_path("$root/power/yb/node");
write_text("$root/$_/pxelinux.0", "loader\n") for qw(site vsmp);
require xCAT_plugin::pxe;
require xCAT_plugin::yaboot;
subtest 'PXE' => sub {
    loader_case('pxe', \&xCAT_plugin::pxe::process_request, 'pxe', 'pxelinux.cfg', 'x86', 'x86_64');
};
subtest 'yaboot' => sub {
    loader_case('yaboot', \&xCAT_plugin::yaboot::process_request, 'power', 'etc', 'ppc64', 'ppc64le');
};
subtest 'vSMP' => sub {
    xCAT::BootUtils->can('vsmp_tftpdir') or die 'cannot isolate the vSMP directory';
    no warnings 'redefine';
    local *xCAT::BootUtils::vsmp_tftpdir = sub { return "$root/vsmp"; };
    require xCAT_plugin::vsmppxe;
    loader_case('vsmppxe', \&xCAT_plugin::vsmppxe::process_request, 'vsmp', 'pxelinux.cfg', 'x86', 'x86_64');
};

subtest 'Petitboot' => sub {
    require xCAT_plugin::petitboot;
    my $node = '192.0.2.14';
    add_node($node, 'ppc64le', 'petit');
    $table{noderes}->setAttribs({ node => $node }, { netboot => 'petitboot' });
    my $loader = \&xCAT_plugin::petitboot::process_request;
    my $entry = "$root/petit/petitboot/$node";
    boot_files('petit', qw(genesis.kernel.ppc64le genesis.fs.ppc64le.gz));
    nodeset($loader, 'shell', $node);
    like(read_text($entry), qr{^\s*kernel\s+http://\S+/xcat/genesis\.kernel\.ppc64le$}m,
        'a selected kernel has a network URL');

    unlink "$root/petit/xcat/genesis.fs.ppc64le.gz" or die $!;
    write_text($entry, "kernel previous-installer\n");
    $table{chain}->setAttribs({ node => $node }, { currstate => 'install', currchain => 'shell,boot' });
    my $pending = '192.0.2.15';
    add_node($pending, 'ppc64le', 'petit');
    $table{noderes}->setAttribs({ node => $pending }, { netboot => 'petitboot' });
    $table{chain}->setAttribs({ node => $pending }, { currstate => 'discover', currchain => 'shell,boot' });
    my ($responses, $calls) = nodeset($loader, 'next', $node, $pending);
    is_deeply([map { $_->{name}[0] } node_errors($responses)], [$pending], 'only the pending step fails');
    is_deeply($calls->{rsetboot}, [$node], 'only the completed install resets the boot device');
    unlike(read_text($entry), qr/^\s*(?:kernel|initrd)\s/m, 'local boot leaves no network image directives');

    ($responses, $calls) = nodeset($loader, 'next', $pending);
    ok(!exists $calls->{rsetboot}, 'no reset is requested when all nodes fail');
};

subtest 'GRUB2' => sub {
    require xCAT_plugin::grub2;
    my $node = '192.0.2.16';
    add_node($node, 'aarch64', 'grub');
    $table{noderes}->setAttribs({ node => $node }, { netboot => 'grub2' });
    $table{nodetype}->setAttribs({ node => $node }, { os => 'rhels10', provmethod => 'netboot' });
    my $loader = \&xCAT_plugin::grub2::process_request;
    my $dir = "$root/grub/boot/grub2";
    make_path($dir);
    write_text("$dir/grub2.aarch64", "firmware\n");
    boot_files('grub', qw(genesis.kernel.aarch64 genesis.fs.aarch64.gz));

    nodeset($loader, 'shell', $node);
    like(read_text("$dir/$node"), qr/genesis\.kernel\.aarch64/, 'the menu loads the selected kernel');
    my @links = ("$dir/grub2-$node", "$dir/grub2-$node.efi");
    ok(-l $_ && -e $_, "network boot has a loader at $_") for @links;

    unlink "$root/grub/xcat/genesis.fs.aarch64.gz" or die $!;
    $table{chain}->setAttribs({ node => $node }, { currstate => 'install', currchain => 'shell,boot' });
    my ($responses) = nodeset($loader, 'next', $node);
    is_deeply([node_errors($responses)], [], 'the completed install can boot locally');
    unlike(read_text("$dir/$node"), qr/menuentry/, 'no network entry remains');
    ok(!-e $_ && !-l $_, "local boot removes the loader at $_") for @links;

    boot_files('grub', 'genesis.fs.aarch64.gz');
    $table{nodetype}->setAttribs({ node => $node }, { os => 'sles12' });
    nodeset($loader, 'standby', $node);
    like(read_text("$dir/$node"), qr/genesis\.kernel\.aarch64/, 'standby has a usable Genesis image again');
    ok(-l $_ && -e $_, "SLES 12 standby restores $_") for @links;

    $table{nodetype}->setAttribs({ node => $node }, { os => 'sles15sp6' });
    nodeset($loader, 'standby', $node);
    ok(!-e $_ && !-l $_, "SLES 15 standby still bypasses $_") for @links;
};

done_testing();
