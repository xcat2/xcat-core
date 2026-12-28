#!/usr/bin/env perl
# xCAT writes /etc/dhcp/dhcpd6.conf only for an IPv6 network. On a cluster with no IPv6
# network the file stays absent, which makedhcp reads as a configuration to replace, so a
# restart of dhcpd6 must not follow from that alone: the daemon has no subnet to serve.
use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../../perl-xCAT";

use Test::More;
use xCAT::DHCP::Backend::ISC;
use xCAT::Utils;
use File::Temp qw(tempdir);

sub needed { return xCAT::DHCP::Backend::ISC->dhcp6_restart_needed(@_) }

ok( !needed( changed => 1, ipv6 => 0 ),
    'an absent dhcpd6 configuration does not restart dhcpd6 when no network is IPv6' );
ok( needed( changed => 1, ipv6 => 1 ),
    'a replaced dhcpd6 configuration restarts dhcpd6 when a network is IPv6' );
ok( !needed( changed => 0, ipv6 => 1 ),
    'an unchanged dhcpd6 configuration restarts nothing' );
ok( !needed( changed => 0, ipv6 => 0 ), 'neither condition restarts nothing' );

sub stop_needed { return xCAT::DHCP::Backend::ISC->dhcp6_stop_needed(@_) }

# Debian and Ubuntu start dhcpd6 from the package postinst, before xCAT configures it.
ok( stop_needed( debian => 1, ipv6 => 0 ),
    'Debian with no IPv6 network stops the dhcpd6 that the package started' );
ok( !stop_needed( debian => 1, ipv6 => 1 ), 'Debian with an IPv6 network keeps dhcpd6' );
ok( !stop_needed( debian => 0, ipv6 => 0 ),
    'EL with no IPv6 network leaves dhcpd6 alone: its package does not start it' );

# Debian and Ubuntu name the DHCPv6 unit isc-dhcp-server6, and makedhcp restarts it by
# the service name dhcp6.
{
    my $dir = tempdir( CLEANUP => 1 );
    open( my $fh, '>', "$dir/isc-dhcp-server6.service" ) or die "cannot write the unit: $!";
    close($fh);
    is( xCAT::Utils->servicemap( 'dhcp6', { searches => [ { paths => [$dir], suffix => '.service' } ] } ),
        'isc-dhcp-server6', 'the dhcp6 service resolves to the Debian unit isc-dhcp-server6' );
}

# The MN starts dhcpd at xcatd start only once makedhcp -n declared a subnet.
ok( !xCAT::DHCP::Backend::ISC->config_declares_subnet(undef), 'an absent dhcpd.conf declares no subnet' );
ok( !xCAT::DHCP::Backend::ISC->config_declares_subnet("# dhcpd.conf\n#subnet 10.0.0.0 netmask 255.0.0.0 {\n"),
    'the commented example of the packaged dhcpd.conf declares no subnet' );
ok( xCAT::DHCP::Backend::ISC->config_declares_subnet("shared-network eth1 {\n  subnet 192.168.1.0 netmask 255.255.255.0 {\n"),
    'a makedhcp -n configuration declares a subnet' );
ok( xCAT::DHCP::Backend::ISC->config_declares_subnet("subnet6 2001:db8::/64 {\n"), 'a subnet6 declaration counts' );

# AAsn::setup_DHCP and makedhcp read the same dhcpd.conf, which is in a different place per distro.
use File::Path qw(make_path);

sub root_with {
    my (%files) = @_;
    my $root = tempdir( CLEANUP => 1 );
    for my $path ( sort keys %files ) {
        if ( $path =~ m{/$} ) {
            make_path("$root$path");
            next;
        }
        ( my $dir = $path ) =~ s{/[^/]+$}{};
        make_path("$root$dir");
        open( my $fh, '>', "$root$path" ) or die "cannot write $root$path: $!";
        print $fh $files{$path};
        close($fh);
    }
    return $root;
}

my $subnet  = "subnet 192.168.1.0 netmask 255.255.255.0 {\n}\n";
my $example = "# dhcpd.conf\n#subnet 10.0.0.0 netmask 255.0.0.0 {\n";

sub isc { my $method = shift; return xCAT::DHCP::Backend::ISC->$method(@_) }

{
    # openSUSE ships /etc/dhcpd.conf, and an unrelated package can create /etc/dhcp.
    my $root = root_with( '/etc/dhcpd.conf' => $subnet, '/etc/dhcp/' => undef );
    my %suse = ( os => 'linux', distro => 'sles15.6', root => $root );
    is( isc( 'conf_file', %suse ), '/etc/dhcpd.conf', 'openSUSE uses /etc/dhcpd.conf' );
    ok( isc( 'conf_file_declares_subnet', %suse ),
        'a subnet in the openSUSE /etc/dhcpd.conf counts, so the MN starts dhcpd' );
}
{
    my $root = root_with( '/etc/dhcp/dhcpd.conf' => $example );
    my %ubuntu = ( os => 'linux', distro => 'ubuntu24.04', root => $root );
    is( isc( 'conf_file', %ubuntu ), '/etc/dhcp/dhcpd.conf', 'Ubuntu uses /etc/dhcp/dhcpd.conf' );
    ok( !isc( 'conf_file_declares_subnet', %ubuntu ),
        'the packaged Ubuntu dhcpd.conf declares no subnet, so the MN does not start dhcpd' );
}
{
    my $root = root_with( '/etc/dhcp/dhcpd.conf' => $subnet );
    my %el = ( os => 'linux', distro => 'rhels9.6', root => $root );
    is( isc( 'conf_file', %el ), '/etc/dhcp/dhcpd.conf', 'EL uses /etc/dhcp/dhcpd.conf' );
    ok( isc( 'conf_file_declares_subnet', %el ), 'a subnet in the EL dhcpd.conf counts' );
}
{
    my $root = root_with();
    is( isc( 'conf_file', os => 'linux', distro => 'ubuntu10.04', root => $root ),
        '/etc/dhcp3/dhcpd.conf', 'Ubuntu without /etc/dhcp uses /etc/dhcp3/dhcpd.conf' );
    ok( !isc( 'conf_file_declares_subnet', os => 'linux', distro => 'rhels9.6', root => $root ),
        'an absent dhcpd.conf declares no subnet' );
    is( isc( 'conf_file', os => 'aix', root => $root ), '/etc/dhcpsd.cnf', 'AIX uses /etc/dhcpsd.cnf' );
}

done_testing();
