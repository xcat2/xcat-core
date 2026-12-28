package xCAT::DHCP::Backend::ISC;

use strict;
use warnings;

sub new {
    my ( $class, %args ) = @_;
    return bless \%args, $class;
}

sub name {
    return 'isc';
}

# The backend auto-selection preferred, and undef when it did not fall back. #7710
sub fallback_from {
    my $self = shift;
    return ref($self) ? $self->{selection}{fallback_from} : undef;
}

sub implemented {
    return 1;
}

#-------------------------------------------------------------------------------

=head3 dhcp6_restart_needed

    Descriptions:
        Says whether makedhcp has to restart dhcpd6.

    Arguments:
        $class
        %args - changed: the configuration of dhcpd6 was replaced.
                ipv6:    the run serves an IPv6 network.

    Returns:
        1 when dhcpd6 has to be restarted, 0 otherwise.

=cut

#-------------------------------------------------------------------------------
sub dhcp6_restart_needed {
    my ( $class, %args ) = @_;

    # xCAT writes the dhcpd6 configuration only for an IPv6 network. Without one the file
    # stays absent, which the caller reads as a configuration to replace, and dhcpd6 has no
    # subnet to serve.
    return ( $args{changed} and $args{ipv6} ) ? 1 : 0;
}

#-------------------------------------------------------------------------------

=head3 dhcp6_stop_needed

    Descriptions:
        Says whether makedhcp has to stop dhcpd6 because no network is IPv6.
        Only Debian and Ubuntu start dhcpd6 when the package is installed.

    Arguments:
        $class
        %args - ipv6:   the run serves an IPv6 network.
                debian: the management node is Debian or Ubuntu.

    Returns:
        1 when dhcpd6 has to be stopped, 0 otherwise.

=cut

#-------------------------------------------------------------------------------
sub dhcp6_stop_needed {
    my ( $class, %args ) = @_;

    return ( $args{debian} and !$args{ipv6} ) ? 1 : 0;
}

#-------------------------------------------------------------------------------

=head3 config_declares_subnet

    Descriptions:
        Says whether a dhcpd.conf text declares a subnet. dhcpd exits at start
        with "Not configured to listen on any interfaces" when it declares none,
        which is the state before makedhcp -n runs.

    Arguments:
        $class
        $text - the content of dhcpd.conf, or undef when the file is absent.

    Returns:
        1 when the text declares a subnet, 0 otherwise.

=cut

#-------------------------------------------------------------------------------
sub config_declares_subnet {
    my ( $class, $text ) = @_;

    return 0 unless defined $text;
    return $text =~ /^\s*subnet6?\s+\S/m ? 1 : 0;
}

#-------------------------------------------------------------------------------

=head3 conf_file

    Descriptions:
        The dhcpd.conf that makedhcp writes and dhcpd reads on this system.
        AIX uses /etc/dhcpsd.cnf. openSUSE keeps /etc/dhcpd.conf, dhcp 4.x
        uses /etc/dhcp/dhcpd.conf, and old Ubuntu uses /etc/dhcp3/dhcpd.conf.

    Arguments:
        $class
        %args - os:     the operating system, as in $^O.
                distro: the distribution, as xCAT::Utils->osver() gives it.
                root:   a prefix for the existence checks. Default: none.

    Returns:
        The path of the configuration file, without the root prefix.

=cut

#-------------------------------------------------------------------------------
sub conf_file {
    my ( $class, %args ) = @_;
    my $root = defined $args{root} ? $args{root} : '';

    return '/etc/dhcpsd.cnf' if ( $args{os} || '' ) eq 'aix';
    if ( ( $args{distro} || '' ) =~ /ubuntu/ ) {
        return -e "$root/etc/dhcp/" ? '/etc/dhcp/dhcpd.conf' : '/etc/dhcp3/dhcpd.conf';
    }
    if ( !-e "$root/etc/dhcpd.conf" and -d "$root/etc/dhcp" ) {
        return '/etc/dhcp/dhcpd.conf';
    }
    return '/etc/dhcpd.conf';
}

#-------------------------------------------------------------------------------

=head3 conf_file_declares_subnet

    Descriptions:
        Says whether the dhcpd.conf that conf_file selects declares a subnet.

    Arguments:
        $class
        %args - the arguments of conf_file.

    Returns:
        1 when the file declares a subnet, 0 when it declares none or is absent.

=cut

#-------------------------------------------------------------------------------
sub conf_file_declares_subnet {
    my ( $class, %args ) = @_;
    my $root = defined $args{root} ? $args{root} : '';
    my $path = $root . $class->conf_file(%args);

    open( my $fh, '<', $path ) or return 0;
    my $text = do { local $/; <$fh> };
    close($fh);
    return $class->config_declares_subnet($text);
}

1;
