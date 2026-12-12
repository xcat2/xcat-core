#!/usr/bin/env perl
#
# The resolver arguments mknetboot in debian.pm gives an IPv6-only diskless node.
#
# mknetboot called xCAT::NetworkUtils->ipv6_nameservers_for_node, which did not exist, so boot
# setup died before it wrote the kernel arguments. ipv6_only_resolver_args is the code mknetboot
# runs; only the table lookups are stubbed here.
use strict;
use warnings;

use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;

# xCAT modules put $::XCATROOT/lib/perl ahead of @INC as they compile. Point it at this
# checkout, so a host with xCAT installed does not supply the modules under test.
BEGIN {
    my $root = tempdir(CLEANUP => 1);
    make_path("$root/lib");
    symlink("$FindBin::Bin/../../perl-xCAT", "$root/lib/perl") or die "symlink: $!";
    $ENV{XCATROOT} = $root;
}

use lib "$FindBin::Bin/../../perl-xCAT";
use lib "$FindBin::Bin/../../xCAT-server/lib/perl";
require "$FindBin::Bin/../../xCAT-server/lib/xcat/plugins/debian.pm";

# $nameservers is site.nameservers or networks.nameservers; %server maps what
# ipv6_server_for_node resolves for the node.
sub resolver_args_for {
    my (%arg) = @_;
    no warnings qw(once redefine);
    local *xCAT::NetworkUtils::getNodeNameservers = sub { return { cn1 => $arg{nameservers} } };
    local *xCAT::NetworkUtils::ipv6_server_for_node = sub { return $arg{server}{ $_[2] } };
    local *xCAT::NetworkUtils::getNodeDomains = sub { return { cn1 => $arg{domain} } };
    return xCAT_plugin::debian::ipv6_only_resolver_args('cn1');
}

is(resolver_args_for(
        nameservers => '<xcatmaster>',
        server      => { '<xcatmaster>' => '2001:db8:147::1' },
        domain      => 'cluster.example'),
    'nameserver=2001:db8:147::1 XCATDOMAIN=cluster.example',
    'the management node is the name server, with the domain of the node');

is(resolver_args_for(
        nameservers => '10.0.0.1,2001:db8:147::53',
        server      => { '10.0.0.1' => '10.0.0.1', '2001:db8:147::53' => '2001:db8:147::53' },
        domain      => 'cluster.example'),
    'nameserver=2001:db8:147::53 XCATDOMAIN=cluster.example',
    'an IPv4 name server is dropped, since an IPv6-only node cannot reach it');

is(resolver_args_for(
        nameservers => '10.0.0.1',
        server      => { '10.0.0.1' => '10.0.0.1', '<xcatmaster>' => '2001:db8:147::1' },
        domain      => ''),
    'nameserver=2001:db8:147::1',
    'with no IPv6 name server configured, the management node stands in');

is(resolver_args_for(
        nameservers => '',
        server      => {},
        domain      => 'cluster.example'),
    '',
    'a node whose management node has no IPv6 address gets no argument');

done_testing();
