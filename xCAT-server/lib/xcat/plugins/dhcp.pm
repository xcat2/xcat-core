# IBM(c) 2010 EPL license http://www.eclipse.org/legal/epl-v10.html
package xCAT_plugin::dhcp;

BEGIN
{
    $::XCATROOT = $ENV{'XCATROOT'} ? $ENV{'XCATROOT'} : '/opt/xcat';
}
use lib "$::XCATROOT/lib/perl";

use strict;
use IPC::Open2;
use IPC::Open3;
use IO::Select;
use Symbol qw/gensym/;
use POSIX qw/WNOHANG/;
use Time::HiRes qw(sleep);
use xCAT::Table;

#use Data::Dumper;
use MIME::Base64;
use JSON ();
use Getopt::Long;
Getopt::Long::Configure("bundling");
Getopt::Long::Configure("pass_through");
use Socket;
use xCAT::CommandUtils;
my $candoipv6 = eval {
    require Socket6;
    1;
};
use Sys::Syslog;
use IPC::Open2;
use xCAT::Utils;
use xCAT::HTTPUtils qw(httpport_suffix);
use xCAT::SvrUtils;
use xCAT::DHCP::BootPolicy;
use xCAT::DHCP::Backend;
use xCAT::DHCP::Backend::ISC;
use xCAT::DHCP::OmapiPolicy;
use xCAT::DHCP::OmapiRunner;
use xCAT::DHCP::Range;
use xCAT::TableUtils;
use xCAT::NetworkUtils qw/getipaddr/;
use xCAT::ServiceNodeUtils;
use xCAT::NodeRange;
use Fcntl ':flock';

my @aixcfg;       # hold AIX entries created by NIM
my @dhcpconf;     #Hold DHCP config file contents to be written back.
my @dhcp6conf;    #ipv6 equivalent
my @nrn;   # To hold output of networks table to be consulted throughout process
my @nrn6; #holds ip -6 route output on Linux, yeah, name doesn't make much sense now..
my $site_domain;
my @alldomains;
my $omshell;
my $omshell6;      #separate session to DHCPv6 instance of dhcp
my $omshellpid;
my $omshell6pid;
my $statements;    #Hold custom statements to be slipped into host declarations
my $localonly;     # flag for running only on local server - needs to be global
# Package-scoped rather than file-lexical so a test can put its own collector in
# place of the caller's response handler.
our $callback;
our $kea_ddns_key_path = '/etc/xcat/ddns.key';
our $radvdconffile = '/etc/radvd.conf';
my $restartdhcp;
my $restartdhcp6;
my $sitenameservers;
my $sitentpservers;
my $sitelogservers;
my $nrhash;
my $machash;
my $dhcp6duids;
my $dhcp6httpport;
# The missing-loader warnings already reported in this makedhcp, keyed on the sentence, so a node
# with several IPv6 NICs is named once.
my %dhcp6_loader_warned;
my $iscsients;
my $nodetypeents;
my $chainents;
my $ipoib_external_hosts;
my $ipoib_isc_index;
my $ipoib_mac_addresses;
my $ipoib_nodes;
my $tftpdir = xCAT::TableUtils->getTftpDir();
my $kea_disjoint_reservations = 0;
my $kea_local_dynamic_dhcp_owner = 0;
my %kea_effective_service_owners;
my %kea_local_server_cache;
our $dhcpconffile = $^O eq 'aix' ? '/etc/dhcpsd.cnf' : '/etc/dhcpd.conf';
my %dynamicranges; #track dynamic ranges defined to see if a host that resolves is actually a dynamic address
our %netcfgs;
our $distro = xCAT::Utils->osver();
my $checkdomain=0;

# dhcp 4.x will use /etc/dhcp/dhcpd.conf as the config file
our $dhcp6conffile;
if ($^O ne 'aix' and not -e $dhcpconffile and -d "/etc/dhcp") {
    $dhcpconffile = '/etc/dhcp/dhcpd.conf';
}
my $usingipv6;

# define usage statement
my $usage = "Usage: makedhcp -n\n\tmakedhcp -a\n\tmakedhcp -a -d\n\tmakedhcp -d noderange\n\tmakedhcp <noderange> [-s statements]\n\tmakedhcp -q\n\tmakedhcp [-h|--help]";


# is this ubuntu ?
if ($distro =~ /ubuntu.*/) {
    if (-e '/etc/dhcp/') {
        $dhcpconffile = '/etc/dhcp/dhcpd.conf';
    }
    else {
        $dhcpconffile = '/etc/dhcp3/dhcpd.conf';
    }
}

#-------------------------------------------------------

=head3 dhcp6_conf_file_for

    Descriptions: The DHCPv6 configuration file that belongs beside a DHCPv4 one.
                  ISC serves the two families from two files in the same directory,
                  and the directory differs per distro: openSUSE keeps
                  /etc/dhcpd.conf, dhcp 4.x uses /etc/dhcp/dhcpd.conf.
    Arguments: the DHCPv4 configuration file
    Returns: the DHCPv6 configuration file, or undef where there is no ISC v6 file
=cut

#-------------------------------------------------------
sub dhcp6_conf_file_for
{
    my ($conffile) = @_;
    return undef unless defined $conffile;
    return undef unless $conffile =~ /dhcpd\.conf$/;
    $conffile =~ s/dhcpd\.conf$/dhcpd6.conf/;
    return $conffile;
}

# Derived from the v4 file, which every branch above may have changed. Deriving it inside one
# of those branches left it undef on openSUSE, where /etc/dhcpd.conf already exists, so
# makedhcp wrote no IPv6 configuration at all and dhcpd6 had no subnet6 to serve.
$dhcp6conffile = dhcp6_conf_file_for($dhcpconffile);

sub check_uefi_support {
    my $ntent     = shift;
    my %blacklist = (
        "win2k3.*"  => 1,
        "winxp.*"   => 1,
        "SL5.*"     => 1,
        "rhels5.*"  => 1,
        "centos5.*" => 1,
        "sl5.*"     => 1,
        "sles10.*"  => 1,
        "esxi4.*"   => 1);
    if ($ntent and $ntent->{os}) {
        foreach (keys %blacklist) {
            if ($ntent->{os} =~ /$_/) {
                return 0;
            }
        }
    }
    if ($ntent->{os} =~ /^win/ or $ntent->{os} =~ /^hyperv/) { #UEFI support is a tad different, need to punt..
        return 2;
    }
    return 1;
}

# check whether the proxydhcp has been enabled.
sub proxydhcp {
    my $nrent = shift;

    if ($nrent && defined $nrent->{'proxydhcp'} && $nrent->{'proxydhcp'} =~ /0|no|n/i) {
        return 0;
    }
    my @output = xCAT::Utils->runcmd("ps -C proxydhcp-xcat", -1);
    if (@output) {
        if (grep /proxydhcp-xcat/, @output) {
            return 1;
        }
    }

    return 0;
}

sub ipIsDynamic {

    #meant to be v4/v6 agnostic.  DHCPv6 however takes some care to allow a dynamic range to overlap static reservations
    #xCAT will for now continue to advise people to keep their nodes out of the dynamic range
    my $ip = shift;
    my $number = getipaddr($ip, GetNumber => 1);
    unless ($number) { # shouldn't be possible, but pessimistically presume it dynamically if so
        return 1;
    }
    foreach (values %dynamicranges) {
        if ($_->[0] <= $number and $_->[1] >= $number) {
            return 1;
        }
    }
    return 0;          #it isn't in any of the dynamic ranges we are aware of
}

sub _reject_dynamic_node_ip
{
    my ( $node, $ip, $family, $cb ) = @_;

    return 0 unless ipIsDynamic($ip);

    my $address = $family eq 'IPv6' ? 'IPv6 address' : 'IP';
    $cb->(
        {
            error => [
                "Node $node has $address $ip which is inside the DHCP dynamic range. Move the node IP outside the dynamic range or adjust the range in the networks table."
              ],
            errorcode => [1]
        }
    );
    return 1;
}

sub handled_commands
{
    return { makedhcp => "dhcp", };
}

sub _omapi_settings
{
    my $cb = shift || $callback;

    my $settings = xCAT::DHCP::OmapiPolicy->settings();
    if ($settings->{error}) {
        $cb->({ error => [ $settings->{error} ], errorcode => [1] }) if $cb;
        syslog("local4|err", $settings->{error});
        return;
    }

    return $settings;
}

sub _omapi_passwd_entry
{
    my $settings = shift;

    my $passtab = xCAT::Table->new('passwd', -create => 1);
    return unless $passtab;
    return $passtab->getAttribs({ key => 'omapi', username => $settings->{key_name} }, qw(username password));
}

sub _ubuntu_isc_omapi_limited
{
    # Ubuntu's ISC DHCP 4.4 omshell can hang or crash on failed host opens
    # and on next-server host statements. Use static local host blocks there.
    return $distro =~ /^ubuntu(20|20\.04|22|22\.04)/;
}

sub _omapi_ip_lookup_supported
{
    return !_ubuntu_isc_omapi_limited();
}

sub _omapi_pre_create_cleanup_supported
{
    return !_ubuntu_isc_omapi_limited();
}

sub _omapi_next_server_statement
{
    my $server = shift;

    return '' if _ubuntu_isc_omapi_limited();
    return 'next-server ' . $server . ';';
}

# dhcpd must load the iPXE feature options of an upgraded configuration before it gets a subnet or
# an OMAPI host statement that tests them. The marker outlives a run that stops before dhcpd loads
# them, so the next run restarts dhcpd before it changes a host.
sub _isc_declare_ipxe_features
{
    my ($conf, $path) = @_;

    my $pending = "$path.ipxe-restart";
    my ($added, $why) = xCAT::DHCP::BootPolicy->isc_declare_ipxe_features($conf);
    return "Unable to add the iPXE feature options to $path: $why. Run makedhcp -n." if $why;
    if ($added) {
        my $fh;
        unless (open($fh, '>', $pending) and close($fh)) {
            return "Unable to add the iPXE feature options to $path: cannot create $pending: $!";
        }
        unless (open($fh, '>', $path) and print($fh @$conf) and close($fh)) {
            return "Unable to add the iPXE feature options to $path: $!";
        }
    }
    return unless -e $pending;
    return "Unable to restart the DHCP server after adding the iPXE feature options to $path"
      if xCAT::Utils->restartservice("dhcp");
    unlink($pending);
    return;
}

# An external dhcpd keeps a configuration that makedhcp does not write, and OMAPI removes a host before
# it adds it again. The netboot=ipxe nodes stay unchanged unless that dhcpd keeps a host that tests the
# iPXE feature options: a second omshell reads it back, as only the dhcpd can return its address.
sub _isc_external_ipxe_check
{
    my ($nodes, $nrhash, $settings, $secret) = @_;

    my $server = $::XCATSITEVALS{externaldhcpservers};
    return ({}) unless $server;
    my @ipxe = grep { ((($nrhash->{$_} || [])->[0] || {})->{netboot} // '') eq 'ipxe' } @$nodes;
    return ({}) unless @ipxe;

    # A host of its own for each run, as other xCAT servers can check the same dhcpd at the same time.
    # No cleanup open before the create: the omshell of Ubuntu 20.04 and 22.04 can hang on a failed open.
    my $id = sprintf('%04x%06x', $$ & 0xffff, int(rand(0x1000000)));
    my $name = "xcat-ipxe-check-$id";
    my $mac = join ':', '02', unpack('(A2)5', substr($id, 0, 10));
    my $test = join ' and ', map { /^option (\S+) code / ? "exists $1" : () }
      @{ xCAT::DHCP::BootPolicy->isc_ipxe_feature_option_lines() };
    my $connect = xCAT::DHCP::OmapiPolicy->omshell_preamble($settings, secret => $secret, server => $server) . "connect\n";
    my @created = _run_omshell(
        $connect . "new host\nset name = \"$name\"\nset hardware-address = $mac\nset hardware-type = 1\n"
          . "set statements = \"if $test { filename = \\\"\\\"; }\"\ncreate\nclose\n",
        $settings);
    my @kept = _run_omshell($connect . "new host\nset name = \"$name\"\nopen\nremove\nclose\n", $settings);
    return ({}) if grep { /^hardware-address = \Q$mac\E$/ } @kept;

    my $why = (grep { /parse error/i } @created)
      ? "does not declare the iPXE feature options that the host statements of netboot=ipxe nodes test"
      : "did not confirm a check of the iPXE feature options";
    return ({ map { $_ => 1 } @ipxe },
        "The DHCP server $server $why, so makedhcp leaves the reservations of these nodes unchanged: @ipxe. "
          . "Declare the gpxe options of a makedhcp -n configuration on that server.");
}

sub _isc_static_host_fallback
{
    return _ubuntu_isc_omapi_limited() && !$::XCATSITEVALS{externaldhcpservers};
}

# Match the whole marker _add_isc_static_host writes: a looser /\Q$node\E\b/ ends at a
# hyphen, so node "compute" would match "compute-01" and act on the wrong block. An older
# xCAT wrote the end marker on the closing-brace line, so that brace stays optional.
sub _isc_host_start_re
{
    my ($node, $hostname) = @_;

    return defined($hostname)
      ? qr/^#xCAT host declaration for \Q$node\E aka host \Q$hostname\E start$/
      : qr/^#xCAT host declaration for \Q$node\E aka host .* start$/;
}

sub _isc_host_end_re
{
    my ($node, $hostname) = @_;

    return defined($hostname)
      ? qr/^(?:\}\s*)?#xCAT host declaration for \Q$node\E aka host \Q$hostname\E end$/
      : qr/^(?:\}\s*)?#xCAT host declaration for \Q$node\E aka host .* end$/;
}

sub _delete_isc_static_host
{
    my ($node, $config, $hostname) = @_;
    $config ||= \@dhcpconf;

    my $start_marker = _isc_host_start_re($node, $hostname);
    my $end_marker   = _isc_host_end_re($node, $hostname);

    my @updated;
    my $skip = 0;
    foreach my $line (@{$config}) {
        if ($line =~ $start_marker) {
            _isc_ipoib_index_set($node, []) if $config == \@dhcpconf && $ipoib_isc_index &&
                $line =~ /^#xCAT host declaration for \Q$node\E aka host \Q$node\E-xcat-ipoib start\s*$/;
            $skip = 1;
            next;
        }
        if ($skip && $line =~ $end_marker) {
            $skip = 0;
            next;
        }
        push @updated, $line unless $skip;
    }
    @{$config} = @updated;
}

sub _begin_isc_static_host_update
{
    my ($node, $enabled, $config) = @_;

    return 0 unless $enabled;
    $config ||= \@dhcpconf;
    my $line_count = scalar(@{$config});
    _delete_isc_static_host($node, $config);
    return scalar(@{$config}) != $line_count;
}

sub _static_host_statements
{
    my $statements = shift || '';

    $statements =~ s/ddns-hostname \\"([^"]+)\\";/ddns-hostname "$1";/g;
    $statements =~ s/send host-name \\"([^"]+)\\";/option host-name "$1";/g;
    $statements =~ s/\\"/"/g;

    return $statements;
}

sub _node_host_statements
{
    my ($node, $statements) = @_;

    # "option host-name", not "send host-name": `send` is what a dhcpd *client*
    # config uses and never reaches option 12 on a server. Genesis and the
    # installers read option 12, and the Kea side has always sent it.
    return 'ddns-hostname \"' . $node . '\"; option host-name \"'
      . $node . '\";' . ($statements || '');
}

sub _noip_hostname
{
    my ($node, $mac) = @_;
    my $hostname = $node . '-noip' . $mac;
    $hostname =~ s/://g;
    return $hostname;
}

sub _add_isc_static_host
{
    my ($node, $hostname, $mac, $hardwaretype, $mgtifname, $ip, $statements,
        $has_infiniband_identity, $config, $update_started) = @_;
    $config ||= \@dhcpconf;

    return unless $ip && $ip ne 'DENIED';

    if ($update_started && !${$update_started}) {
        $restartdhcp = 1 if _begin_isc_static_host_update($node, 1, $config);
        ${$update_started} = 1;
    }

    $mac = normalize_mac($mac) || $mac;
    _delete_isc_static_host($node, $config, $hostname);

    my $host_statements = _static_host_statements($statements);
    my $hardware_kind = $hardwaretype == 32 ? 'infiniband' : 'ethernet';
    push @{$config}, "#xCAT host declaration for $node aka host $hostname start\n";
    push @{$config}, "host $hostname {\n";
    push @{$config}, "    hardware $hardware_kind $mac;\n";
    push @{$config}, "    fixed-address $ip;\n";
    push @{$config}, "    $host_statements\n" if $host_statements;
    push @{$config}, "}\n";
    push @{$config}, _infiniband_twin_static_lines(
        $hostname, $mac, $hardwaretype, $mgtifname, $ip,
        $host_statements, $has_infiniband_identity
    );
    push @{$config}, "#xCAT host declaration for $node aka host $hostname end\n";

    $restartdhcp = 1;
}

# Read the ISC configuration file for a query. Returns the lines and an error message.
# A file the query cannot read is not the same answer as a node without a reservation.
sub _read_isc_conf_lines
{
    my $file = shift;

    return ([], 'the path of the DHCP configuration file is not set') unless $file;

    my $dhfh;
    unless (open($dhfh, '<', $file)) {
        return ([], "unable to read $file: $!");
    }
    my @lines = <$dhfh>;
    close($dhfh);

    return (\@lines, undef);
}

# Answer `makedhcp -q <node>` from dhcpd.conf rather than omshell, which on Ubuntu's ISC
# 4.4 can wedge at 100% CPU and never be reaped -- the same reason the write paths avoid it.
# Returns the shape _parse_omshell_host_output does, plus an error, so listnode prints it
# unchanged.
sub _query_isc_static_host
{
    my $node  = shift;
    my @lines = @_ ? @_ : @dhcpconf;

    # Only the reconfigure paths populate @dhcpconf, so a bare query reads the file itself.
    unless (@lines) {
        my ($read, $error) = _read_isc_conf_lines($dhcpconffile);
        return (undef, undef, undef, $error) if $error;
        @lines = @{$read};
    }
    _delete_isc_static_host($node, \@lines, "$node-xcat-ipoib");

    my $start_re = _isc_host_start_re($node);
    my $end_re   = _isc_host_end_re($node);

    my ($nname, $ipaddr, $hwaddr);
    my $skip = 0;
    foreach my $line (@lines) {
        if ($line =~ $start_re) {
            $skip  = 1;
            $nname = $node;
            next;
        }
        last if $skip && $line =~ $end_re;
        next unless $skip;

        # An InfiniBand node declares "hardware infiniband", and the InfiniBand twin of an
        # Ethernet node adds a second declaration between the same markers. The first
        # declaration is the one the node is named after, so keep it.
        if ($line =~ /^\s*hardware\s+\S+\s+(.+?)\s*;/) {
            $hwaddr = "hardware-address = $1" unless defined $hwaddr;
        } elsif ($line =~ /^\s*fixed-address\s+(.+?)\s*;/) {
            $ipaddr = "ip-address = $1" unless defined $ipaddr;
        }
    }

    return ($nname, $ipaddr, $hwaddr, undef);
}

sub _freebsd_ipoib_reservations
{
    my ($node, $ntent) = @_;
    return [] unless $ntent;
    my $os = $ntent->{os} || '';
    if (!$os && $ntent->{provmethod}) {
        my $tab = xCAT::Table->new('osimage', -create => 0);
        my $image = $tab ? $tab->getAttribs({ imagename => $ntent->{provmethod} }, 'osvers') : undef;
        $os = $image->{osvers} if $image;
    }
    return [] unless $os =~ /^freebsd/i;
    die "Invalid FreeBSD DHCP node name\n" unless $node =~ /\A[A-Za-z0-9_.-]{1,128}\z/ && $node !~ /\A\.{1,2}\z/;
    my $nictab = xCAT::Table->new('nics', -create => 0);
    my $nics = $nictab ? $nictab->getNodeAttribs($node,
        [qw(nictypes nicdevices nicips nicnetworks nicextraparams niccustomscripts)]) : undef;
    return [] unless $nics && $nics->{nictypes};
    return [] unless $nics->{nictypes} =~ /!(?:infiniband|bond-infiniband)(?:,|\z)/i;
    return [] unless ($nics->{nicextraparams} || '') =~ /\b(?:BOOTPROTO=dhcp|dhcp4=true)\b/i;
    require xCAT::Postage;
    $nics->{nicips} = xCAT::Postage::get_nics_nicips($node, $nics->{nicips});
    my $nettab = xCAT::Table->new('networks', -create => 0);
    die "Unable to read networks for FreeBSD DHCP\n" unless $nettab;
    my @networks = $nettab->getAllAttribs(qw(netname net mask gateway mtu disable));
    my $vpdtab = xCAT::Table->new('vpd', -create => 0);
    my $vpd = $vpdtab ? $vpdtab->getNodeAttribs($node, ['uuid']) : undef;
    require xCAT::FreeBSDNetwork;
    my $reservations = xCAT::FreeBSDNetwork::dhcp4_reservations($nics, \@networks,
        $vpd ? $vpd->{uuid} : undef,
        xCAT::TableUtils->getInstallDir() . '/postscripts/confignetwork-freebsd.awk');
    for my $entry (@$reservations) {
        die "Reserved IPoIB address is in a dynamic range\n" if
            _reject_dynamic_node_ip($node, $entry->{address}, 'IPv4', $callback);
        $entry->{hostname} = "$node-xcat-ipoib-$entry->{interface}";
    }
    _freebsd_ipoib_mac_conflicts($reservations);
    return $reservations;
}

sub _freebsd_ipoib_mac_conflicts
{
    my $reservations = shift;
    return unless @$reservations;
    unless (defined($ipoib_mac_addresses)) {
        my $table = xCAT::Table->new('mac', -create => 0);
        die "Unable to read MAC reservations for FreeBSD DHCP\n" unless $table;
        my %addresses;
        for my $row ($table->getAllNodeAttribs([qw(node mac)])) {
            die "Unable to read MAC reservations for FreeBSD DHCP\n" unless ref($row) eq 'HASH';
            for my $value (split(/\|/, $row->{mac} || '')) {
                my ($mac, $hostname) = split(/!/, $value);
                next unless $mac;
                $hostname ||= $row->{node};
                next if !$hostname || $hostname eq '*NOIP*';
                my $address = getipaddr($hostname, OnlyV4 => 1);
                $addresses{$address} = $hostname if $address;
            }
        }
        $ipoib_mac_addresses = \%addresses;
    }
    for my $entry (@$reservations) {
        my $hostname = $ipoib_mac_addresses->{$entry->{address}};
        die "IPoIB address $entry->{address} conflicts with MAC reservation $hostname\n" if $hostname;
    }
}

sub _freebsd_ipoib_reset
{
    $ipoib_external_hosts = undef;
    $ipoib_isc_index = undef;
    $ipoib_mac_addresses = undef;
    $ipoib_nodes = undef;
}

sub _isc_ipoib_index
{
    my $config = shift;
    return $ipoib_isc_index if $config == \@dhcpconf && $ipoib_isc_index;
    my ($owner, $host, %owners, %addresses);
    for my $line (@$config) {
        if ($line =~ /^#xCAT host declaration for (\S+) aka host \1-xcat-ipoib start\s*$/) {
            $owner = $1;
            $owners{$owner} = [];
            $host = undef;
            next;
        }
        next unless defined($owner);
        if ($line =~ /^#xCAT host declaration for \Q$owner\E aka host \Q$owner\E-xcat-ipoib end\s*$/) {
            $owner = undef;
            next;
        }
        if ($line =~ /^host (\S+) \{/) {
            $host = { hostname => $1 };
            push @{ $owners{$owner} }, $host;
        } elsif ($host && $line =~ /^\s*fixed-address ([0-9.]+);/) {
            $host->{address} = $1;
            $addresses{$1}{$host->{hostname}} = 1;
        } elsif ($host && $line =~ /^\s*host-identifier option dhcp-client-identifier ([0-9a-f:]+);/) {
            $host->{client_id} = $1;
        }
    }
    my $index = { owners => \%owners, addresses => \%addresses };
    $ipoib_isc_index = $index if $config == \@dhcpconf;
    return $index;
}

sub _isc_ipoib_index_set
{
    my ($node, $entries) = @_;
    for my $old (@{ $ipoib_isc_index->{owners}{$node} || [] }) {
        delete $ipoib_isc_index->{addresses}{$old->{address}}{$old->{hostname}};
        delete $ipoib_isc_index->{addresses}{$old->{address}} unless
            keys %{ $ipoib_isc_index->{addresses}{$old->{address}} };
    }
    delete $ipoib_isc_index->{owners}{$node};
    if (@$entries) {
        $ipoib_isc_index->{owners}{$node} = $entries;
        $ipoib_isc_index->{addresses}{$_->{address}}{$_->{hostname}} = 1 for @$entries;
    }
}

sub _isc_ipoib_hosts
{
    my ($node, $config) = @_;
    return _isc_ipoib_index($config)->{owners}{$node} || [];
}

sub _freebsd_ipoib_node_exists
{
    unless (defined($ipoib_nodes)) {
        my $table = xCAT::Table->new('nodelist', -create => 0);
        die "Unable to read IPoIB reservation owners\n" unless $table;
        my $rows = $table->getAllEntries(1);
        die "Unable to read IPoIB reservation owners\n" unless ref($rows) eq 'ARRAY';
        my %nodes;
        for my $row (@$rows) {
            die "Invalid IPoIB reservation owner inventory\n" unless ref($row) eq 'HASH' && $row->{node};
            $nodes{$row->{node}} = 1;
        }
        $ipoib_nodes = \%nodes;
    }
    return $ipoib_nodes->{$_[0]};
}

sub _isc_ipoib_owners
{
    my $config = shift;
    return map { /^#xCAT host declaration for (\S+) aka host \1-xcat-ipoib start\s*$/ ? $1 : () } @$config;
}

sub _isc_ipoib_prune
{
    my $config = shift;
    for my $owner (_isc_ipoib_owners($config)) {
        _isc_ipoib_update($owner, [], $config) unless _freebsd_ipoib_node_exists($owner);
    }
}

sub _isc_ipoib_restore
{
    my ($previous, $config) = @_;
    my $index = _isc_ipoib_index($previous);
    for my $owner (_isc_ipoib_owners($previous)) {
        next unless _freebsd_ipoib_node_exists($owner);
        my $entries = $index->{owners}{$owner};
        $_->{interface} = $_->{hostname} for @$entries;
        _isc_ipoib_update($owner, _isc_ipoib_validate($owner, $entries, $config), $config);
    }
}

sub _isc_ipoib_update
{
    my ($node, $reservations, $config) = @_;
    $config ||= \@dhcpconf;
    my $previous = _isc_ipoib_hosts($node, $config);
    my $json = JSON->new->canonical;
    my @desired = map { my $entry = $_; +{ map { $_ => $entry->{$_} } qw(hostname address client_id) } } @$reservations;
    return if $json->encode($previous) eq $json->encode(\@desired);
    my @before = @$config;
    _delete_isc_static_host($node, $config, "$node-xcat-ipoib");
    if (@$reservations) {
        push @$config, "#xCAT host declaration for $node aka host $node-xcat-ipoib start\n";
        for my $entry (@$reservations) {
            push @$config, "host $entry->{hostname} {\n",
                "    host-identifier option dhcp-client-identifier $entry->{client_id};\n",
                "    fixed-address $entry->{address};\n", "}\n";
        }
        push @$config, "#xCAT host declaration for $node aka host $node-xcat-ipoib end\n";
    }
    _isc_ipoib_index_set($node, \@desired) if $config == \@dhcpconf && $ipoib_isc_index;
    $restartdhcp = 1 if join('', @before) ne join('', @$config);
}

sub _isc_ipoib_validate
{
    my ($node, $reservations, $config) = @_;
    return [] unless @$reservations;
    $config ||= \@dhcpconf;
    my @other = @$config;
    _delete_isc_static_host($node, \@other, "$node-xcat-ipoib");
    my @served;
    for my $entry (@$reservations) {
        my $served = 0;
        for my $line (@other) {
            die "IPoIB reservation conflicts with another ISC host\n" if
                $line =~ /^\s*fixed-address\s+\Q$entry->{address}\E\s*;/ ||
                $line =~ /^\s*host-identifier option dhcp-client-identifier \Q$entry->{client_id}\E;/;
            if ($line =~ /^\s*subnet\s+([0-9.]+)\s+netmask\s+([0-9.]+)/) {
                $served = 1 if xCAT::NetworkUtils::isInSameSubnet($entry->{address}, $1, $2, 0);
            }
        }
        if ($served) { push @served, $entry; }
        elsif ($callback) { $callback->({ warning => ["No configured ISC subnet for $entry->{interface} ($entry->{address}); skipping IPoIB reservation"] }); }
    }
    return \@served;
}

sub _isc_ipoib_state_directory { return '/var/lib/xcat/dhcp'; }

sub _isc_ipoib_state_path
{
    my $node = shift;
    die "Invalid DHCP node name\n" unless $node =~ /\A[A-Za-z0-9_.-]{1,128}\z/ && $node !~ /\A\.{1,2}\z/;
    require Digest::SHA;
    my $server = Digest::SHA::sha256_hex($::XCATSITEVALS{externaldhcpservers});
    return _isc_ipoib_state_directory() . "/freebsd-ipoib-$server-$node.json";
}

sub _isc_ipoib_inventory
{
    my $node = shift;
    my $path = _isc_ipoib_state_path($node);
    return { names => [], hosts => [] } unless -e $path;
    die "Invalid IPoIB reservation inventory $path\n" if -l $path || !-f $path || -s $path > 1048576;
    open(my $fh, '<', $path) or die "Cannot read $path: $!\n";
    my $text = do { local $/; <$fh> };
    close($fh) or die "Cannot close $path: $!\n";
    my $state = JSON::decode_json($text);
    $state = { names => $state } if ref($state) eq 'ARRAY';
    die "Invalid IPoIB reservation inventory $path\n" unless ref($state) eq 'HASH';
    my $names = $state->{names};
    die "Invalid IPoIB reservation inventory $path\n" unless ref($names) eq 'ARRAY';
    for my $name (@$names) {
        die "Invalid IPoIB reservation name in $path\n" if ref($name) ||
            $name !~ /\A\Q$node\E-xcat-ipoib-[a-z][a-z0-9]{0,14}\z/;
    }
    if (exists($state->{hosts})) {
        die "Invalid IPoIB reservation inventory $path\n" unless ref($state->{hosts}) eq 'ARRAY';
        my %names = map { $_ => 1 } @$names;
        for my $host (@{ $state->{hosts} }) {
            die "Invalid IPoIB reservation host in $path\n" unless ref($host) eq 'HASH' &&
                $names{$host->{hostname} || ''} && xCAT::NetworkUtils->isIpv4addr($host->{address} || '') &&
                ($host->{client_id} || '') =~ /\Aff(?::[0-9a-f]{2}){22}\z/;
        }
    }
    return $state;
}

sub _isc_ipoib_external_names
{
    return _isc_ipoib_inventory($_[0])->{names};
}

sub _isc_ipoib_save_names
{
    my ($node, $names, $hosts) = @_;
    my $path = _isc_ipoib_state_path($node);
    unless (@$names) {
        unlink($path) or die "Cannot remove IPoIB reservation inventory: $!\n" if -e $path;
        return;
    }
    require File::Path;
    require File::Temp;
    my $directory = _isc_ipoib_state_directory();
    die "Invalid IPoIB reservation directory\n" if -l $directory;
    File::Path::make_path($directory, { mode => oct('700') }) unless -d $directory;
    my ($fh, $temporary) = File::Temp::tempfile('ipoib.XXXXXX', DIR => $directory, UNLINK => 0);
    my $ok = eval {
        my $state = { names => $names };
        my %seen;
        $state->{hosts} = [grep { !$seen{join('|', @{$_}{qw(hostname address client_id)})}++ } @$hosts]
            if defined($hosts);
        print {$fh} JSON::encode_json($state) or die "Cannot write IPoIB reservation inventory: $!\n";
        close($fh) or die "Cannot close IPoIB reservation inventory: $!\n";
        rename($temporary, $path) or die "Cannot save IPoIB reservation inventory: $!\n";
        1;
    };
    my $error = $@;
    unlink($temporary) if -e $temporary;
    die $error unless $ok;
}

sub _isc_ipoib_external_preamble
{
    my $settings = shift;
    my $password = _omapi_passwd_entry($settings);
    die "Missing OMAPI key for FreeBSD IPoIB reservations\n" unless $password && $password->{password};
    return xCAT::DHCP::OmapiPolicy->omshell_preamble($settings,
        secret => $password->{password}, server => $::XCATSITEVALS{externaldhcpservers}) . "connect\n";
}

sub _isc_ipoib_external_query
{
    my ($name, $settings, $preamble, $field) = @_;
    my $lookup = $field ? "set $field = $name" : "set name = \"$name\"";
    my @output = _run_omshell($preamble . "new host\n$lookup\nopen\nclose\n", $settings);
    return if grep { /can't open object: not found/ } @output;
    my (undef, $ip) = _parse_omshell_host_output($name, @output);
    my ($hostname) = map { /^\s*name = "([^"]+)"\s*$/ ? $1 : () } @output;
    my ($identifier) = map { /^\s*dhcp-client-identifier = ([0-9a-f:]+)\s*$/i ? lc($1) : () } @output;
    return { hostname => $hostname || $name, address => substr($ip, length('ip-address = ')), client_id => $identifier }
        if $ip && ($identifier || $field);
    die "Cannot verify external ISC reservation $name\n";
}

sub _isc_ipoib_external_update
{
    my ($node, $reservations) = @_;
    my $old = _isc_ipoib_external_names($node);
    return unless @$old || @$reservations;
    die "External ISC IPoIB reservation management is unsupported on $distro; use local ISC or Kea\n"
        if _ubuntu_isc_omapi_limited();
    my $settings = _omapi_settings($callback);
    die "Invalid OMAPI settings\n" unless $settings;
    my $preamble = _isc_ipoib_external_preamble($settings);
    my %desired = map { $_->{hostname} => $_ } @$reservations;
    my %names = map { $_ => 1 } (@$old, keys %desired);
    my $hosts = _isc_ipoib_external_hosts($settings, $preamble);
    for my $entry (@$reservations) {
        for my $host (@$hosts) {
            next if $names{$host->{hostname}};
            die "IPoIB reservation conflicts with another ISC host\n" if
                $host->{address} eq $entry->{address} || $host->{client_id} eq $entry->{client_id};
        }
        for my $field (['ip-address', 'address'], ['dhcp-client-identifier', 'client_id']) {
            my $host = _isc_ipoib_external_query($entry->{$field->[1]}, $settings, $preamble, $field->[0]);
            die "IPoIB reservation conflicts with another ISC host\n" if $host && !$names{$host->{hostname}};
        }
    }
    # Reserve old and new identities until readback confirms which hosts remain.
    _isc_ipoib_save_names($node, [sort keys %names],
        [(grep { $names{$_->{hostname}} } @$hosts), @$reservations]);
    my $commands = $preamble;
    for my $name (sort keys %names) {
        $commands .= "new host\nset name = \"$name\"\nopen\nremove\nclose\n";
    }
    for my $entry (@$reservations) {
        $commands .= "new host\nset name = \"$entry->{hostname}\"\n" .
            "set dhcp-client-identifier = $entry->{client_id}\nset ip-address = $entry->{address}\ncreate\nclose\n";
    }
    my $cache = $ipoib_external_hosts;
    $ipoib_external_hosts = undef;
    _run_omshell($commands, $settings);
    for my $name (sort keys %names) {
        my $actual = _isc_ipoib_external_query($name, $settings, $preamble);
        my $expected = $desired{$name};
        die "External ISC reservation update failed for $name\n" if
            ($expected && (!$actual || $actual->{address} ne $expected->{address} ||
             $actual->{client_id} ne $expected->{client_id})) || (!$expected && $actual);
    }
    _isc_ipoib_save_names($node, [sort keys %desired], $reservations);
    $ipoib_external_hosts = [(grep { !$names{$_->{hostname}} } @$cache), @$reservations] if defined($cache);
}

sub _isc_ipoib_external_owners
{
    my $directory = _isc_ipoib_state_directory();
    return unless -d $directory;
    my $prefix = _isc_ipoib_state_path('node');
    $prefix =~ s{.*/}{};
    $prefix =~ s/node[.]json\z//;
    opendir(my $dh, $directory) or die "Cannot read IPoIB reservation inventory: $!\n";
    my @owners = map { /\A\Q$prefix\E(.+)[.]json\z/ ? $1 : () } readdir($dh);
    closedir($dh);
    return @owners;
}

sub _isc_ipoib_external_prune
{
    for my $owner (_isc_ipoib_external_owners()) {
        _isc_ipoib_external_update($owner, []) unless _freebsd_ipoib_node_exists($owner);
    }
}

sub _isc_ipoib_external_hosts
{
    my ($settings, $preamble) = @_;
    return $ipoib_external_hosts if defined($ipoib_external_hosts);
    my @hosts;
    for my $owner (_isc_ipoib_external_owners()) {
        my $state = _isc_ipoib_inventory($owner);
        if (!exists($state->{hosts})) {
            $settings ||= _omapi_settings($callback);
            die "Invalid OMAPI settings\n" unless $settings;
            $preamble ||= _isc_ipoib_external_preamble($settings);
            my @verified;
            for my $name (@{ $state->{names} }) {
                my $host = _isc_ipoib_external_query($name, $settings, $preamble);
                push @verified, $host if $host;
            }
            _isc_ipoib_save_names($owner, $state->{names}, \@verified);
            $state->{hosts} = \@verified;
        }
        push @hosts, @{ $state->{hosts} };
    }
    $ipoib_external_hosts = \@hosts;
    return $ipoib_external_hosts;
}

sub _isc_ipoib_boot_allowed
{
    my ($node, $config) = @_;
    $config ||= \@dhcpconf;
    my $mac = $machash && $machash->{$node} ? $machash->{$node}[0]{mac} : undef;
    return 1 unless $mac;
    my $addresses = _isc_ipoib_index($config)->{addresses};
    my %external;
    if ($::XCATSITEVALS{externaldhcpservers} && -d _isc_ipoib_state_directory()) {
        %external = map { $_->{address} => 1 } @{ _isc_ipoib_external_hosts() };
    }
    for my $value (split(/\|/, $mac)) {
        my ($address, $name) = split(/!/, $value);
        next unless $address;
        $name ||= $node;
        next if $name eq '*NOIP*';
        my $ip = getipaddr($name, OnlyV4 => 1);
        next unless $ip;
        die "MAC reservation $name conflicts with an IPoIB host\n" if $addresses->{$ip} || $external{$ip};
    }
    return 1;
}

sub _kea_ipoib_owner
{
    return { 'xcat-node' => $_[0], 'xcat-purpose' => 'freebsd-ipoib' };
}

sub _kea_ipoib_reservations
{
    my ($backend, $config, $node, $entries, $pending) = @_;
    my @reservations;
    for my $entry (@$entries) {
        my $subnet = $backend->subnet_id_for_ip($config, $entry->{address});
        unless ($subnet) {
            $callback->({ warning => ["No configured Kea subnet for $entry->{interface} ($entry->{address}); skipping IPoIB reservation"] }) if $callback;
            next;
        }
        my @existing = (@{ $pending || [] },
            @{ $backend->query_reservations($config, { 'client-id' => $entry->{client_id} }) },
            @{ $backend->query_reservations($config, { 'ip-address' => $entry->{address} }) });
        for my $other (@existing) {
            next unless ($other->{'client-id'} || '') eq $entry->{client_id} ||
                ($other->{'ip-address'} || '') eq $entry->{address};
            my $owner = $other->{'user-context'} || {};
            die "IPoIB reservation conflicts with another Kea host\n" unless
                ($owner->{'xcat-node'} || '') eq $node && ($owner->{'xcat-purpose'} || '') eq 'freebsd-ipoib';
        }
        push @reservations, { 'subnet-id' => $subnet, 'client-id' => $entry->{client_id},
            'ip-address' => $entry->{address},
            'user-context' => { %{ _kea_ipoib_owner($node) }, 'xcat-interface' => $entry->{interface} } };
    }
    return \@reservations;
}

sub _kea_ipoib_matching
{
    my ($config, $reservations) = @_;
    my %subnets = map { my $id = $_->{'subnet-id'}; ($id => 1) }
        grep { $_->{'client-id'} } @$reservations;
    my $changed = 0;
    for my $subnet (@{ $config->{Dhcp4} ? $config->{Dhcp4}{subnet4} || [] : [] }) {
        my $id = $subnet->{id};
        next unless $subnets{$id};
        unless ($subnet->{'match-client-id'}) {
            $subnet->{'match-client-id'} = JSON::true;
            $changed = 1;
        }
    }
    my $identifiers = $config->{Dhcp4}{'host-reservation-identifiers'};
    if (keys(%subnets) && $identifiers && !grep { $_ eq 'client-id' } @$identifiers) {
        push @$identifiers, 'client-id';
        $changed = 1;
    }
    return $changed;
}

sub _open_omshell_writer
{
    my $settings = shift;

    my $command = xCAT::DHCP::OmapiRunner->open_command_file();
    return unless ref($command) eq 'HASH' && $command->{handle};

    return ($command->{handle}, { command_file => $command->{path}, omshell_path => $settings->{omshell_path} });
}

sub _close_omshell_writer
{
    my ($fh, $writer) = @_;

    close($fh) if $fh;

    return unless ref($writer) eq 'HASH';

    my $status = xCAT::DHCP::OmapiRunner->run_command_file(
        $writer->{command_file}, $writer->{omshell_path}
    );
    unlink $writer->{command_file};
    syslog("local4|err", "omshell did not complete while updating DHCP reservations")
      unless $status eq 'completed';
}

######################################################
# Run omshell to query a host and parse the output.
# Uses a heredoc pipe instead of open2 to avoid deadlock
# when omshell produces output before all input is consumed.
######################################################
sub _omshell_query_host
{
    my $node     = shift;
    my $settings = shift;
    my $omapikey = shift;
    my $port     = shift;

    my $omcmds = xCAT::DHCP::OmapiPolicy->omshell_preamble($settings, secret => $omapikey, port => $port);
    $omcmds .= "connect\nnew host\nset name = \"$node\"\nopen\nclose\n";

    my @output = _run_omshell($omcmds, $settings);

    return _parse_omshell_host_output($node, @output);
}

sub _run_omshell
{
    my $omcmds = shift;
    my $settings = shift || _omapi_settings();
    return () unless $settings;

    my ($in, $out);
    my $err = gensym;
    my $pid = eval { open3($in, $out, $err, $settings->{omshell_path}) };
    return () if $@ || !$pid;

    print $in $omcmds;
    close($in);

    # A line read waits for a newline, and omshell writes its prompt without one.
    my $output = '';
    my $selector = IO::Select->new($out, $err);
    my $deadline = time + 10;
    while ($selector->count) {
        my $remaining = $deadline - time;
        if ($remaining <= 0) {
            kill 'TERM', $pid;
            last;
        }

        foreach my $fh ($selector->can_read($remaining)) {
            my $chunk;
            if (sysread($fh, $chunk, 4096)) {
                $output .= $chunk if fileno($fh) == fileno($out);
            } else {
                $selector->remove($fh);
                close($fh);
            }
        }
    }

    for (1 .. 10) {
        last if waitpid($pid, WNOHANG) == $pid;
        sleep 0.1;
    }
    if (waitpid($pid, WNOHANG) == 0) {
        kill 'KILL', $pid;
        waitpid($pid, 0);
    }

    return split /^/m, $output;
}

sub _parse_omshell_host_output
{
    my ($node, @output) = @_;

    my ($nname, $ipaddr, $hwaddr);
    foreach my $line (@output) {
        chomp $line;
        if ($line =~ /^\s*name\s*=\s*"?(.*?)"?\s*$/) {
            $nname = $1 if $1 eq $node;
        } elsif ($line =~ /^\s*hardware-address\s*=/) {
            $hwaddr = $line;
        } elsif ($line =~ /^\s*ip-address\s*=\s*(.+?)\s*$/) {
            my $ip = $1;
            if ($ip =~ /^(?:[[:xdigit:]]{1,2}:){3}[[:xdigit:]]{1,2}$/) {
                my @parts = split(/\:/, $ip);
                $ipaddr = "ip-address = " . join(".", map { hex($_) } @parts);
            } elsif ($ip =~ /^"([\x20-\x7e]{4})"$/) {
                $ipaddr = 'ip-address = ' . join('.', unpack('C4', $1));
            } else {
                $ipaddr = "ip-address = $ip";
            }
        }
    }

    $nname = $node if !$nname && $ipaddr;
    return ($nname, $ipaddr, $hwaddr);
}

######################################################
# List nodes in DHCP for both IPv4 and IPv6
######################################################
sub listnode
{
    my $node     = shift;
    my $callback = shift;
    my $rsp;

    if ($::XCATSITEVALS{externaldhcpservers}) {
        eval {
            my $names = _isc_ipoib_external_names($node);
            if (@$names) {
                my $settings = _omapi_settings($callback);
                die "Invalid OMAPI settings\n" unless $settings;
                my $preamble = _isc_ipoib_external_preamble($settings);
                for my $name (@$names) {
                    my $host = _isc_ipoib_external_query($name, $settings, $preamble);
                    next unless $host;
                    $callback->({ data => ["$node: ip-address = $host->{address}, client-id = $host->{client_id}, hostname = $name"] });
                }
            }
        };
        $callback->({ error => ["$node: $@"], errorcode => [1] }) if $@;
    } else {
        my ($lines, $error) = _read_isc_conf_lines($dhcpconffile);
        if (!$error) {
            for my $host (@{ _isc_ipoib_hosts($node, $lines) }) {
                $callback->({ data => ["$node: ip-address = $host->{address}, client-id = $host->{client_id}, hostname = $host->{hostname}"] });
            }
        }
    }

    # On Ubuntu's ISC-limited releases the omshell host query can wedge at 100% CPU and never
    # be reaped, so answer from the static host block xCAT already wrote into dhcpd.conf and
    # never spawn omshell. This runs before the omapi key lookup below, which is moot here.
    if (_isc_static_host_fallback()) {
        my ($sname, $sip, $shw, $serr) = _query_isc_static_host($node);
        if ($serr) {
            $callback->({ error => ["$node: $serr"], errorcode => [1] });
            return;
        }
        if ($sip) {
            push @{ $rsp->{data} }, "$sname: $sip, $shw";
            xCAT::MsgUtils->message("I", $rsp, $callback);
        } else {
            $rsp->{data}->[0] = "$node: no DHCP reservation found in $dhcpconffile";
            xCAT::MsgUtils->message("I", $rsp, $callback);
        }
        return;
    }

    my $settings = _omapi_settings($callback);
    return unless $settings;

    my $pent = _omapi_passwd_entry($settings);
    unless ($pent && $pent->{password}) {
        $callback->({ error => ["Unable to access omapi key from passwd table, add the key from dhcpd.conf or makedhcp -n to create a new one"], errorcode => [1] });
        return;
    }
    my $omapikey = $pent->{password};

    my $usingipv6;
    my $nettab = xCAT::Table->new("networks");
    my @vnets = $nettab->getAllAttribs('net', 'mgtifname', 'mask', 'dynamicrange', 'nameservers', 'ddnsdomain', 'domain');
    foreach (@vnets) {
        if ($_->{net} =~ /:/) {
            $usingipv6 = 1;
        }
    }

    my ($nname, $ipaddr, $hwaddr) = _omshell_query_host($node, $settings, $omapikey, undef);
    if ($ipaddr) {
        push @{ $rsp->{data} }, "$nname: $ipaddr, $hwaddr";
        xCAT::MsgUtils->message("I", $rsp, $callback);
    }

    if ($usingipv6) {
        my ($nname6, $ipaddr6, $hwaddr6) = _omshell_query_host($node, $settings, $omapikey, 7912);
        if ($ipaddr6) {
            push @{ $rsp->{data} }, "$nname6: $ipaddr6, $hwaddr6";
            xCAT::MsgUtils->message("I", $rsp, $callback);
        }
    }
}

#-------------------------------------------------------------------------------

=head3 delnode6_commands

    Descriptions: The omshell commands that remove the DHCPv6 host of a node.
    Arguments: $node
    Returns: the commands, or the empty string when there is no node to remove.

    The sequence is the one addnode6 uses to clear a name conflict before it
    creates the host, so a removal and a replacement act on the same object.

=cut

#-------------------------------------------------------------------------------
sub delnode6_commands
{
    my ($node) = @_;

    return '' unless defined($node) && length($node);

    # A client that holds no address is a host of its own, named after the client. A delete that
    # names the node alone leaves those hosts with the boot file of a node it reported as removed.
    my $commands = '';
    foreach my $name ( $node, map { "$node-$_" } dhcp6_secondary_clients() ) {
        $commands .= "new host\n";
        $commands .= "set name = \"$name\"\n";
        $commands .= "open\n";
        $commands .= "remove\n";
        $commands .= "close\n";
    }
    return $commands;
}

#-------------------------------------------------------------------------------

=head3 delnode6

    Descriptions: Remove the DHCPv6 host of a node over an open omapi session.
    Arguments: $node, $writer -- the omshell handle, or undef
    Returns: 1 when the commands were written, 0 when there was nothing to do.

    makedhcp -d removed the DHCPv4 host alone. addnode6 creates the DHCPv6 host
    as a separate object on a separate omapi port, so the reservation survived
    the delete and kept the address and the boot file of a node that makedhcp
    reported as removed.

=cut

#-------------------------------------------------------------------------------
sub delnode6
{
    my ($node, $writer) = @_;

    return 0 unless defined($writer);
    my $commands = delnode6_commands($node);
    return 0 unless length($commands);
    print {$writer} $commands;
    return 1;
}

sub delnode
{
    my $node  = shift;
    my $inetn = inet_aton($node);

    delnode6($node, $omshell6) if $usingipv6;

    if ($::XCATSITEVALS{externaldhcpservers}) {
        eval { _isc_ipoib_external_update($node, []); };
        $callback->({ error => ["$node: $@"], errorcode => [1] }) if $@;
    } else {
        _isc_ipoib_update($node, []);
    }
    eval { _isc_ipoib_boot_allowed($node); };
    if ($@) {
        $callback->({ error => ["$node: $@"], errorcode => [1] });
        return;
    }

    if (_isc_static_host_fallback()) {
        _delete_isc_static_host($node);
        $restartdhcp = 1;
        return;
    }

    my $mactab = xCAT::Table->new('mac');
    my $ent;
    if ($machash) { $ent = $machash->{$node}->[0]; }
    if ($ent and $ent->{mac})
    {
        my @macs = split(/\|/, $ent->{mac});
        my $has_infiniband_identity = _infiniband_identity_present(@macs);
        my $mace;
        my $count = 0;
        foreach $mace (@macs)
        {
            my $mac;
            my $hname;
            ($mac, $hname) = split(/!/, $mace);

            unless ($hname)
            {
                $hname = $node;
            }    #Default to hostname equal to nodename
            unless ($mac) { next; }    #Skip corrupt format

            my $normalized_mac = normalize_mac($mac);
            if ($normalized_mac) {
                $mac = $normalized_mac;
            } elsif (!grep /:/, $mac) {
                $mac = lc($mac);
                $mac =~ s/(\w{2})/$1:/g;
                $mac =~ s/:$//;
            }
            my $hostname       = $hname;
            my %client_nethash = xCAT::DBobjUtils->getNetwkInfo([$node]);
            my $hardwaretype = _hardware_type_for(
                $mac, $client_nethash{$node}{mgtifname}
            );
            if ($client_nethash{$node}{mgtifname} =~ /hf/)
            {
                if (scalar(@macs) > 1) {
                    if ($hname !~ /^(.*)-hf(.*)$/) {
                        $hostname = $hname . "-hf" . $count;
                    } else {
                        $hostname = $1 . "-hf" . $count;
                    }
                }
            }
            $count = $count + 2;

            unless ($hostname) { $hostname = $node; }
            print $omshell "new host\n";
            print $omshell
              "set name = \"$hostname\"\n";    #Find and destroy conflict name
            print $omshell "open\n";
            print $omshell "remove\n";
            print $omshell "close\n";

            my ($ibnamecommands, $ibaddresscommands) =
              _infiniband_twin_delete_commands(
                $hostname, $mac, $hardwaretype,
                $client_nethash{$node}{mgtifname},
                _omapi_pre_create_cleanup_supported(),
                $has_infiniband_identity
              );
            print $omshell $ibnamecommands if ($ibnamecommands);

            my $hardwarecommands =
              _hardware_address_delete_commands($mac, $hardwaretype);
            if ($hardwarecommands)
            {
                print $omshell $hardwarecommands;
                print $omshell $ibaddresscommands if ($ibaddresscommands);
            }
            if ($inetn and _omapi_ip_lookup_supported())
            {
                my $ip;
                if (inet_aton($hostname))
                {
                    $ip = inet_ntoa(inet_aton($hostname));
                }
                if ($ip)
                {
                    print $omshell "new host\n";
                    print $omshell
                      "set ip-address = $ip\n";    #find and destroy ip conflict
                    print $omshell "open\n";
                    print $omshell "remove\n";
                    print $omshell "close\n";
                }
            }
        }
    }
    print $omshell "new host\n";
    print $omshell "set name = \"$node\"\n";    #Find and destroy conflict name
    print $omshell "open\n";
    print $omshell "remove\n";
    print $omshell "close\n";
    if ($inetn and _omapi_ip_lookup_supported())
    {
        my $ip = inet_ntoa(inet_aton($node));
        unless ($ip) { return; }
        print $omshell "new host\n";
        print $omshell "set ip-address = $ip\n";   #find and destroy ip conflict
        print $omshell "open\n";
        print $omshell "remove\n";
        print $omshell "close\n";
    }
}

sub addnode6 {

    # The omshell commands that add the host, or nothing when the node is skipped.
    my ( $node, $identity ) = @_;
    $identity ||= {};
    my $ip = getipaddr($node);
    if ( $identity->{error} ) {
        # A node without an IPv6 address needs no reserved address, so its DUID cannot fail the request.
        if ( $ip and $ip =~ /:/ ) {
            $callback->({ node => [ { name => [$node], error => [ $identity->{error} ], errorcode => [1] } ] });
        } else {
            $callback->({ node => [ { name => [$node], warning => [ "Skipping DHCPv6 setup: $identity->{error}" ] } ] });
        }
        return;
    }

    #phase 1, dynamic and static addresses, hopefully ddns-hostname works, may be tricky to do 'send hostname'
    #since FQDN is the only thing to be sent down, and that RFC clearly suggests that the client
    #assembles that data, not host
    #tricky for us since the client wouldn't know it's hostname/fqdn in advance
    #unless acquired via IPv4 first
    #don't think dhclient is smart enough to assemble advertised domain with it's own name and then
    #request FQDN update
    #goal is simple enough, we want `hostname` to look sane *and* we want DNS to look right
    my $duid = $identity->{duid};
    unless ($duid) {
        my $warning;
        if ( !$identity->{uuid} ) {
            $warning = 'Skipping DHCPv6 setup due to missing vpd.uuid information.';
        } elsif ( dhcp6_uuid_is_placeholder( $identity->{uuid} ) ) {
            $warning = 'Skipping DHCPv6 setup: vpd.uuid is the nil UUID, a placeholder that every node shares.';
        } else {
            $warning = 'Skipping DHCPv6 setup: vpd.uuid is not a UUID.';
        }
        $callback->({ node => [ { name => [$node], warning => [$warning] } ] });
        return;
    }
    if ( $identity->{warning} ) {
        $callback->({ node => [ { name => [$node], warning => [ $identity->{warning} ] } ] });
    }
    if ( $ip and $ip =~ /:/ and _reject_dynamic_node_ip( $node, $ip, 'IPv6', $callback ) ) {
        return;
    }
    my $commands = '';
    if ($ip and $ip =~ /:/) {
        $ip = getipaddr($ip, GetNumber => 1);
        $ip = $ip->as_hex;
        $ip =~ s/^0x//;
        $ip =~ s/(..)/$1:/g;
        $ip =~ s/:\z//;
        $commands .= "set ip-address = $ip\n";
    } else {
        $ip = 0;
    }
    $commands .= "new host\n";
    $commands .= "set name = \"$node\"\n";    #Find and destroy conflict name
    $commands .= "open\n";
    $commands .= "remove\n";
    $commands .= "close\n";
    if ($ip) {
        $commands .= "new host\n";
        $commands .= "set ip-address = $ip\n";  #find and destroy ip conflict
        $commands .= "open\n";
        $commands .= "remove\n";
        $commands .= "close\n";
    }
    $commands .= "new host\n";
    $commands .= "set dhcp-client-identifier = " . $duid . "\n"; #find and destroy DUID-UUID conflict
    $commands .= "open\n";
    $commands .= "remove\n";
    $commands .= "close\n";
    $commands .= "new host\n";
    $commands .= "set name = \"$node\"\n";
    $commands .= "set dhcp-client-identifier = $duid\n";

    # RFC 5970 option 59. Without it the firmware takes the reserved address and has nothing
    # to load, so EDK2 reports "PXE-E21: Remote boot cancelled" and tries the next boot entry.
    my $nrent        = $nrhash       ? $nrhash->{$node}->[0]       : undef;
    my $ntent        = $nodetypeents ? $nodetypeents->{$node}->[0] : undef;
    my ($primary)    = dhcp6_node_clients( $identity->{duids}, $nrent );
    my $bootfile     = isc_dhcp6_bootfile_statement( $node, $nrent, $ntent,
        $primary ? $primary->{client} : undef );
    my $statements6  = 'ddns-hostname "' . $node . '";';
    $statements6 .= " $bootfile" if $bootfile;
    $statements6 =~ s/"/\\"/g;
    $commands .= 'set statements = "' . $statements6 . '";' . "\n";

    if ($ip) {
        $commands .= "set ip-address = $ip\n";
    }
    $commands .= "create\n";
    $commands .= "close\n";
    $commands .= addnode6_other_clients( $node, $identity, $nrent, $ntent );

    return $commands;
}

#---
# =head3 isc_dhcp6_bootfile_statement
# Descriptions: The ISC DHCPv6 statement that names the boot file for one client of a node. The
#               firmware and iPXE of a chainloading node send the two UUID orders, but which one
#               sends which depends on the libvirt domain, so their hosts choose the file by boot
#               stage and not by the label of the DUID.
# Arguments: $node, $nrent -- noderes, $ntent -- nodetype, $client -- the client label
# Returns: the statement, unescaped, or undef when the client needs no boot file
#---
sub isc_dhcp6_bootfile_statement
{
    my ( $node, $nrent, $ntent, $client ) = @_;

    $client ||= 'firmware';
    if ( dhcp6_chainloads($nrent) && $client =~ /\A(?:firmware|ipxe)\z/ ) {
        return xCAT::DHCP::BootPolicy->isc_dhcp6_boot_stage_statement(
            loader_url => dhcp6_bootfile_url_for_node( $node, $node, $nrent, $ntent, 'firmware' ),
            script_url => dhcp6_bootfile_url_for_node( $node, $node, $nrent, $ntent, 'ipxe' ),
        );
    }
    my $url = dhcp6_bootfile_url_for_node( $node, $node, $nrent, $ntent, $client );
    return unless $url;
    return qq(option dhcp6.bootfile-url "$url";);
}

#---
# =head3 addnode6_other_clients
# Descriptions: The omshell commands for the DHCPv6 clients of a node that hold no address. The
#               host above answers the first client; these answer iPXE, which sends a DUID-UUID
#               in RFC 4122 order where EDK2 sends the SMBIOS order, and the Genesis image, which
#               sends the DUID-LL of the NIC. Each reserves no address, because ISC DHCP gives one
#               address to one host, and carries only the boot file that its client needs.
# Arguments: $node, $identity -- the dhcp6_client_duids entry, $nrent -- noderes, $ntent -- nodetype
# Returns: the commands, or the empty string when the node has one client or needs no boot file.
#---
sub addnode6_other_clients
{
    my ( $node, $identity, $nrent, $ntent ) = @_;

    my @clients = dhcp6_node_clients( $identity->{duids}, $nrent );
    shift @clients;
    my $commands = '';
    my %created;
    foreach my $client (@clients) {
        next unless $client->{duid};
        my $statement = isc_dhcp6_bootfile_statement( $node, $nrent, $ntent, $client->{client} );
        next unless $statement;
        $statement =~ s/"/\\"/g;

        my $name = "$node-$client->{client}";
        $created{$name} = 1;
        foreach my $key ( "set name = \"$name\"", "set dhcp-client-identifier = $client->{duid}" ) {
            $commands .= "new host\n$key\nopen\nremove\nclose\n";
        }
        $commands .= "new host\n";
        $commands .= "set name = \"$name\"\n";
        $commands .= "set dhcp-client-identifier = $client->{duid}\n";
        $commands .= 'set statements = "' . $statement . '";' . "\n";
        $commands .= "create\n";
        $commands .= "close\n";
    }

    # A change of netboot or of mac.duid can leave a host of a client that no longer solicits,
    # and nothing else names it.
    foreach my $name ( map { "$node-$_" } dhcp6_secondary_clients() ) {
        $commands .= "new host\nset name = \"$name\"\nopen\nremove\nclose\n" unless $created{$name};
    }

    return $commands;
}

sub _infiniband_twin_mac
{
    my $mac = shift;

    $mac = normalize_mac($mac);
    return unless defined($mac) and length($mac) == 17;
    return substr($mac, 0, 8) . ":03:00" . substr($mac, 8);
}

sub _infiniband_identity_present
{
    foreach my $entry (@_) {
        my ($address) = split(/!/, $entry);
        $address = normalize_mac($address);
        return 1
          if defined($address)
          && (length($address) == 23 || length($address) == 26);
    }
    return 0;
}

sub _hardware_type_for
{
    my ($mac, $mgtifname) = @_;

    return 37 if defined($mgtifname) && $mgtifname =~ /hf/;
    $mac = normalize_mac($mac) || $mac || '';
    return 32 if length($mac) == 23 || length($mac) == 26;
    return 1;
}

sub _is_infiniband_interface
{
    my $mgtifname = shift;
    return defined($mgtifname) && $mgtifname =~ /(?:^|!)ib[^!]*(?:!|$)/;
}

sub _infiniband_twin_identity
{
    my ($hostname, $mac, $hardwaretype, $mgtifname,
        $has_infiniband_identity) = @_;
    my $ibmac = _infiniband_twin_mac($mac);

    return if $hardwaretype != 1
      || !$ibmac
      || !_is_infiniband_interface($mgtifname)
      || $has_infiniband_identity;
    return ("$hostname-xcat-ib", $ibmac);
}

sub _infiniband_twin_create_commands
{
    my ($hostname, $mac, $hardwaretype, $mgtifname, $ip, $hoststatements,
        $cleanup_supported, $has_infiniband_identity) = @_;
    my ($ibhostname, $ibmac) = _infiniband_twin_identity(
        $hostname, $mac, $hardwaretype, $mgtifname,
        $has_infiniband_identity
    );

    return unless $ibmac;

    my $commands = '';
    if ($cleanup_supported && _is_infiniband_interface($mgtifname)) {
        $commands .= "new host\n"
          . "set name = \"$ibhostname\"\n"
          . "open\n"
          . "remove\n"
          . "close\n";
    }
    $commands .= "new host\n"
      . "set name = \"$ibhostname\"\n"
      . "set hardware-address = $ibmac\n"
      . "set dhcp-client-identifier = $ibmac\n"
      . "set hardware-type = 32\n";

    if ($ip eq "DENIED") {
        $commands .= "set statements = \"deny booting;\"\n";
    } else {
        $commands .= "set ip-address = $ip\n" if ($ip);
        $commands .= "set statements = \"$hoststatements\"\n" if ($hoststatements);
    }

    return $commands . "create\nclose\n";
}

sub _infiniband_twin_static_lines
{
    my ($hostname, $mac, $hardwaretype, $mgtifname, $ip, $hoststatements,
        $has_infiniband_identity) = @_;
    my ($ibhostname, $ibmac) = _infiniband_twin_identity(
        $hostname, $mac, $hardwaretype, $mgtifname,
        $has_infiniband_identity
    );

    return unless $ibmac && $ip && $ip ne 'DENIED';

    my @lines = (
        "host $ibhostname {\n",
        "    hardware infiniband $ibmac;\n",
        "    fixed-address $ip;\n",
    );
    push @lines, "    $hoststatements\n" if $hoststatements;
    push @lines, "}\n";
    return @lines;
}

sub _infiniband_twin_delete_commands
{
    my ($hostname, $mac, $hardwaretype, $mgtifname, $cleanup_supported,
        $has_infiniband_identity) = @_;
    my $ibmac = _infiniband_twin_mac($mac);
    return unless $ibmac;
    if (!$cleanup_supported) {
        my (undef, $current_ibmac) = _infiniband_twin_identity(
            $hostname, $mac, $hardwaretype, $mgtifname,
            $has_infiniband_identity
        );
        return unless $current_ibmac;
    }
    my $ibhostname = "$hostname-xcat-ib";

    my $namecommands = "new host\n"
      . "set name = \"$ibhostname\"\n"
      . "open\n"
      . "remove\n"
      . "close\n";
    my $addresscommands;

    if ($cleanup_supported && _is_infiniband_interface($mgtifname)) {
        $addresscommands = _hardware_address_delete_commands($ibmac, 32);
    }

    return ($namecommands, $addresscommands);
}

sub _hardware_address_delete_commands
{
    my ($mac, $hardwaretype) = @_;
    return unless $mac;

    my $commands = "new host\n"
      . "set hardware-address = $mac\n";
    $commands .= "set hardware-type = $hardwaretype\n"
      if $hardwaretype != 1;

    return $commands . "open\nremove\nclose\n";
}

sub _infiniband_twin_update_commands
{
    my ($hostname, $mac, $hardwaretype, $mgtifname, $ip, $hoststatements,
        $cleanup_supported, $has_infiniband_identity) = @_;
    my ($namecommands, $addresscommands);

    if ($cleanup_supported) {
        ($namecommands, $addresscommands) =
          _infiniband_twin_delete_commands(
            $hostname, $mac, $hardwaretype, $mgtifname,
            $cleanup_supported, $has_infiniband_identity
          );
        undef $addresscommands if $has_infiniband_identity;
    }
    my $createcommands = _infiniband_twin_create_commands(
        $hostname, $mac, $hardwaretype, $mgtifname, $ip,
        $hoststatements, 0, $has_infiniband_identity
    );

    return ($namecommands, $addresscommands, $createcommands);
}

sub _isc_omapi_host_commands
{
    my ($hostname, $mac, $hardwaretype, $mgtifname, $ip, $statements,
        $has_infiniband_identity) = @_;
    my ($ibnamecommands, $ibaddresscommands, $ibcreatecommands) =
      _infiniband_twin_update_commands(
        $hostname, $mac, $hardwaretype, $mgtifname, $ip, $statements,
        _omapi_pre_create_cleanup_supported(), $has_infiniband_identity
      );

    my $commands = '';
    if (_omapi_pre_create_cleanup_supported()) {
        $commands .= "new host\nset name = \"$hostname\"\nopen\nremove\nclose\n";    #Find and destroy conflict name
        $commands .= $ibnamecommands if ($ibnamecommands);
    }
    if ($ip and $ip ne 'DENIED' and _omapi_ip_lookup_supported()) {
        $commands .= "new host\nset ip-address = $ip\nopen\nremove\nclose\n";    #find and destroy ip conflict
    }
    if (_omapi_pre_create_cleanup_supported()) {
        $commands .= _hardware_address_delete_commands($mac, $hardwaretype);
        $commands .= $ibaddresscommands if ($ibaddresscommands);
    }
    $commands .= "new host\n"
      . "set name = \"$hostname\"\n"
      . "set hardware-address = $mac\n"
      . "set dhcp-client-identifier = $mac\n"
      . "set hardware-type = $hardwaretype\n";
    if ($ip eq "DENIED") { #Blacklist this mac to preclude confusion, give best shot at things working
        $commands .= "set statements = \"deny booting;\"\n";
    } else {
        $commands .= "set ip-address = $ip\n" if ($ip);
        $commands .= "set statements = \"$statements\"\n";
    }
    $commands .= "create\nclose\n";
    $commands .= $ibcreatecommands if ($ibcreatecommands);

    return $commands;
}

# omshell reads 1023 bytes of a line, and the commands remove the old host before they create it again.
sub _send_isc_omapi_host
{
    my ($omshell, $node, $commands) = @_;

    my ($long) = grep { length($_) > 1023 } $commands =~ /([^\n]*\n)/g;
    return "$node: an omshell command for its DHCP host is " . length($long)
      . " bytes, over the 1023 bytes that omshell reads in a line, so makedhcp leaves the host unchanged"
      if defined $long;
    print $omshell $commands;
    return;
}


sub addnode
{

    #Use omshell to add the node.
    #the process used is blind typing commands that should work
    #it tries to delet any conflicting entries matched by name and
    #hardware address and ip address before creating a brand now one
    #unfortunate side effect: dhcpd.leases can look ugly over time, when
    #doing updates would keep it cleaner, good news, dhcpd restart cleans
    #up the lease file the way we would want anyway.
    my $node = shift;
    my $ent;
    my $nrent;
    my $chainent;
    my $ient;
    my $ntent;
    my $tftpserver;

    my $httpport="80";
     my @hports=xCAT::TableUtils->get_site_attribute("httpport");
     if ($hports[0]){
         $httpport=$hports[0];
     }
    my $portsuffix = httpport_suffix($httpport);

    if ($chainents and $chainents->{$node}) {
        $chainent = $chainents->{$node}->[0];
    }
    if ($iscsients and $iscsients->{$node}) {
        $ient = $iscsients->{$node}->[0];
    }
    if ($nodetypeents and $nodetypeents->{$node}) {
        $ntent = $nodetypeents->{$node}->[0];
    }
    my $lstatements       = $statements;
    my $guess_next_server = 0;
    my $nxtsrv;
    if ($nrhash)
    {
        $nrent = $nrhash->{$node}->[0];
    }

    # Which server this node is sent to. Both backends read the same answer out
    # of next_server_for_node; an undefined tftpserver is the one case nothing
    # here can name, and the subnet's own value carries it.
    ( $nxtsrv, $tftpserver ) = next_server_for_node( $node, $nrent, $ntent );
    return unless defined $nxtsrv;
    if ( defined $tftpserver ) {
        $lstatements = _omapi_next_server_statement($tftpserver) . $statements;
    }
    else {
        $guess_next_server = 1;
    }
    my $native_statement = '';
    if (xCAT::DHCP::BootPolicy->freebsd_native_node($nrent, $ntent)) {
        my $root_path = freebsd_native_root_path($node, $nxtsrv, $ient);
        return unless defined($root_path);
        $native_statement = xCAT::DHCP::BootPolicy->isc_freebsd_native_statement($root_path);
        $native_statement =~ s/"/\\"/g;
    }
    unless ($machash)
    {
        $callback->(
            {
                warning => ["Unable to open mac table, it may not exist yet"]
            }
        );
        return;
    }
    $ent = $machash->{$node}->[0];    #tab->getNodeAttribs($node, [qw(mac)]);
    unless ($ent and $ent->{mac})
    {
        $callback->(
            {
                warning => ["Unable to find mac address for $node"]
            }
        );
        return;
    }

    my @macs = split(/\|/, $ent->{mac});
    my $has_infiniband_identity = _infiniband_identity_present(@macs);
    my $static_host_fallback = _isc_static_host_fallback();
    my $static_host_update_started = 0;
    my $mace;
    my $deflstaments = $lstatements;
    my $count        = 0;
    foreach $mace (@macs)
    {
        $lstatements = $deflstaments;    #force recalc on every entry
        my $mac;
        my $hname;
        $hname = "";
        ($mac, $hname) = split(/!/, $mace);
        unless ($hname)
        {
            $hname = $node;
        }                                #Default to hostname equal to nodename
        unless ($mac) { next; }          #Skip corrupt format
        if ($mac !~ /^[0-9a-fA-F]{2}(-[0-9a-fA-F]{2}){5,8}$|^[0-9a-fA-F]{2}(:[0-9a-fA-F]{2}){5,8}$/)
        {
            $callback->(
                {
                    error => ["Invalid mac address $mac for $node"],
                    errorcode => [1]
                }
            );
            next;
        }
        my $noip_mac = $mac;
        $mac = normalize_mac($mac);
        my $ip = getipaddr($hname, OnlyV4 => 1);
        if ($hname eq '*NOIP*') {
            $hname = _noip_hostname($node, $noip_mac);
            $ip = 'DENIED';

            #        } #if 'guess_next_server', inherit from the network provided value... see how this pans out
            #       if ($guess_next_server and $ip and $ip ne "DENIED")
            #       {
            #           $nxtsrv = xCAT::NetworkUtils->my_ip_facing($hname);
            #           if ($nxtsrv)
            #           {
            #               $tftpserver = $nxtsrv;
            #               $lstatements = "next-server $nxtsrv;$statements";
            #           } #of course, we set the xNBA variable to let that propogation carry forward into filename uri interpolation
        } elsif ($guess_next_server) {
            $nxtsrv = '${next-server}'; #if floating IP support, cause gPXE command-line expansion patch to drive inheritence from network
        }

        # The hostname could not be resolved, print a warning message
        if (!$ip)
        {
            $callback->(
                {
                    warning => [
                        "The hostname $hname of node $node could not be resolved."
                      ]
                }
            );
        }

        if ( $ip and $ip ne 'DENIED' and _reject_dynamic_node_ip( $node, $ip, 'IPv4', $callback ) )
        {
            next;
        }
        my $doiscsi = 0;
        if ($ient and $ient->{server} and $ient->{target}) {
            $doiscsi = 1;
            unless (defined($ient->{lun})) { #Some firmware fails to properly implement the spec, so we must explicitly say zero for such firmware
                $ient->{lun} = 0;
            }
            my $iscsirootpath = 'iscsi:' . $ient->{server} . ':6:3260:' . $ient->{lun} . ':' . $ient->{target};
            if (defined($ient->{iname})) { #Attempt to use gPXE or IBM iSCSI formats to specify the initiator
                 #This all goes on one line, but will break it out to at least be readable in here
                $lstatements = 'if option vendor-class-identifier = \"ISAN\" { ' #This is declared by IBM iSCSI initiators, will call it 'ISAN' mode
                  . 'option isan.iqn \"' . $ient->{iname} . '\"; '               #Use vendor-spcefic option to declare the expected Initiator name
                  . 'option isan.root-path \"' . $iscsirootpath . '\"; '         #We must *not* use standard root-path if using ISAN style options
                  . '} else { '
                  . 'option root-path \"' . $iscsirootpath . '\"; ' #For everything but ISAN, use standard, RFC defined behavior for root
                  . 'if exists gpxe.bus-id { ' #Since our iscsi-initiator-iqn is in no way a standardized thing, only use it for gPXE
                  . ' option iscsi-initiator-iqn \"' . $ient->{iname} . '\";' #gPXE will consider option 203 for initiator IQN
                  . '}'
                  . '}'
                  . $lstatements;
                print $lstatements;
            } else { #We stick to the good old RFC defined behavior, ISAN, gPXE, everyone should be content with this so long as no initiator name need be specified
                $lstatements = 'option root-path \"' . $iscsirootpath . '\";' . $lstatements;
            }
        }
        my $douefi = check_uefi_support($ntent);

        if ($nrent and $nrent->{netboot} and $nrent->{netboot} =~ /^(?:ipxe|xnba|pxe)$/) {
            if ($lstatements !~ /filename/) {
                $lstatements = xCAT::DHCP::BootPolicy->isc_node_boot_statements(
                    netboot        => $nrent->{netboot},
                    loader_present => -f "$tftpdir/xcat/xnba.kpxe",
                    iscsi          => $doiscsi,
                    currstate      => $chainent ? $chainent->{currstate} : undef,
                    uefi           => $douefi,
                    proxydhcp      => sub { proxydhcp($nrent) },
                    node           => $node,
                    next_server    => $nxtsrv,
                    portsuffix     => $portsuffix,
                ) . $lstatements;
            }
        } elsif ($nrent and $nrent->{netboot} and $nrent->{netboot} eq 'yaboot') {
            $lstatements = 'filename = \"/yb/node/yaboot-' . $node . '\";' . $lstatements;
        } elsif ($nrent and $nrent->{netboot} and $nrent->{netboot} =~ /^grub2[-]?.*$/) {
            my $loader = xCAT::DHCP::BootPolicy->grub2_node_loader(node => $node, arch => $ntent && $ntent->{arch},
                tftpdir => ($nrent->{tftpdir} || $tftpdir));
            $lstatements = 'filename = \"/boot/grub2/' . $loader . '\";' . $lstatements;
        } elsif ($nrent and $nrent->{netboot} and $nrent->{netboot} eq 'petitboot') {
            $lstatements = 'option conf-file \"http://' . $nxtsrv . $portsuffix . '/tftpboot/petitboot/' . $node . '\";' . $lstatements;
        } elsif ($nrent and $nrent->{netboot} and $nrent->{netboot} eq 'onie') {
            my $provmethod = $ntent->{provmethod};
            if ($provmethod) {
                my $linuximagetab = xCAT::Table->new('linuximage');
                my $imagetab = $linuximagetab->getAttribs({ imagename => $provmethod }, 'pkgdir');
                if ($imagetab) {
                    my $image_pkgdir = $imagetab->{'pkgdir'};
                    my @pkgdirs = split(/,/,$image_pkgdir);
                    my $validpkgdir;
                    foreach my $mypkgdir (@pkgdirs){
                        if (-f $mypkgdir) {
                            $lstatements = 'if substring (option vendor-class-identifier,0,11) = \"onie_vendor\" { option www-server = \"http://' . $nxtsrv . $portsuffix . $mypkgdir . '\";}' . $lstatements;
                            $validpkgdir = 1;
                            last;
                        }
                     }
                     unless ($validpkgdir) {
                        $callback->({ warning => ["osimage $provmethod pkgdir doesn't exists"]});
                     }
                 } else {
                    $callback->({ warning => ["osimage $provmethod is not defined in the osimage table"]});
                 }
             } else {
                $callback->({ warning => ["provmethod is not defined for $node"]});
             }

        } elsif ($nrent and $nrent->{netboot} and $nrent->{netboot} eq 'nimol') {
            $lstatements = 'supersede server.filename=\"/vios/nodes/' . $node . '\";' . $lstatements;
        }
        $lstatements .= $native_statement;


        if ($^O eq 'aix')
        {
            addnode_aix($ip, $mac, $hname, $tftpserver);
        }
        else
        {
            my $hostname       = $hname;
            my %client_nethash = xCAT::DBobjUtils->getNetwkInfo([$node]);
            my $hardwaretype = _hardware_type_for(
                $mac, $client_nethash{$node}{mgtifname}
            );
            if ($hardwaretype == 37)
            {
                if (scalar(@macs) > 1) {
                    if ($hname !~ /^(.*)-hf(.*)$/) {
                        $hostname = $hname . "-hf" . $count;
                    } else {
                        $hostname = $1 . "-hf" . $count;
                    }
                }
            }

            if ($static_host_fallback) {
                if ($ip ne "DENIED") {
                    $lstatements = _node_host_statements($node, $lstatements);
                } else {
                    $lstatements = "deny booting;";
                }
                _add_isc_static_host(
                    $node, $hostname, $mac, $hardwaretype,
                    $client_nethash{$node}{mgtifname}, $ip, $lstatements,
                    $has_infiniband_identity, undef,
                    \$static_host_update_started
                );
                $count = $count + 2;
                next;
            }

            if ($ip ne "DENIED") {
                $lstatements = _node_host_statements($node, $lstatements);
            }
            my $error = _send_isc_omapi_host(
                $omshell, $node,
                _isc_omapi_host_commands(
                    $hostname, $mac, $hardwaretype,
                    $client_nethash{$node}{mgtifname}, $ip, $lstatements,
                    $has_infiniband_identity
                )
            );
            if ($error) {
                $callback->({ error => [$error], errorcode => [1] });
                $count = $count + 2;
                next;
            }
            unless ($::XCATSITEVALS{externaldhcpservers}) {
                unless (grep /#definition for host $node aka host $hostname/, @dhcpconf)
                {
                    push @dhcpconf,
                    "#definition for host $node aka host $hostname can be found in the dhcpd.leases file (typically /var/lib/dhcpd/dhcpd.leases)\n";
                }
            }
        }
        $count = $count + 2;
    }
}

sub addrangedetection {
    my $net = shift;
    my $tranges = $net->{dynamicrange}; #temp range, the dollar sign makes it look strange
    my $myip;
    my @myipd = xCAT::NetworkUtils->my_ip_facing($net->{net});
    unless ($myipd[0]) { $myip = $myipd[1]; }

    # convert <xcatmaster> to nameserver IP
    if ($net->{nameservers} eq '<xcatmaster>')
    {
        $netcfgs{ $net->{net} }->{nameservers} = $myip;
    }
    else
    {
        $netcfgs{ $net->{net} }->{nameservers} = $net->{nameservers};
    }
    $netcfgs{ $net->{net} }->{ddnsdomain} = $net->{ddnsdomain};
    $netcfgs{ $net->{net} }->{domain}     = $net->{domain};

    unless ($netcfgs{ $net->{net} }->{nameservers}) {

        # convert <xcatmaster> to nameserver IP
        if ($::XCATSITEVALS{nameservers} eq '<xcatmaster>')
        {
            $netcfgs{ $net->{net} }->{nameservers} = $myip;
        }
        else
        {
            $netcfgs{ $net->{net} }->{nameservers} = $::XCATSITEVALS{nameservers};
        }
    }
    foreach my $range_entry ( @{ xCAT::DHCP::Range->parse_dynamic_ranges($tranges) } ) {
        my $isc_range = xCAT::DHCP::Range->isc_range($range_entry);
        $netcfgs{ $net->{net} }->{range} = $isc_range;

        my ( $begin_number, $end_number ) = xCAT::DHCP::Range->bounds($range_entry);
        $dynamicranges{$isc_range} = [ $begin_number, $end_number ] if defined($begin_number) && defined($end_number);
    }
}
######################################################
# Add nodes into dhcpsd.cnf. For AIX only
######################################################
sub addnode_aix
{
    my $ip         = shift;
    my $mac        = shift;
    my $hname      = shift;
    my $tftpserver = shift;

    $restartdhcp = 1;

    # Format the mac address to aix
    $mac =~ s/://g;
    $mac = lc($mac);

    delnode_aix($hname);

    #Find the location to insert node
    my $isSubnetFound = 0;
    my $i;
    my $netmask;
    for ($i = 0 ; $i < scalar(@dhcpconf) ; $i++)
    {
        if ($dhcpconf[$i] =~ /([\d\.]+)\/(\d+) ip configuration end/)
        {
            if (xCAT::NetworkUtils::isInSameSubnet($ip, $1, $2, 1))
            {
                $isSubnetFound = 1;
                $netmask       = $2;
                last;
            }
        }
    }

    # Format the netmask from AIX format (24) to Linux format (255.255.255.0)
    my $netmask_linux = xCAT::NetworkUtils::formatNetmask($netmask, 1, 0);

    # Create node section
    my @node_section = ();
    push @node_section, "        client 1 $mac $ip #node $hname start\n";
    push @node_section, "        {\n";
    push @node_section, "            option 1 $netmask_linux\n";
    push @node_section, "            option 12 $hname\n";

    #    push @node_section, "            option sa $tftpserver\n";
    #    push @node_section, "            option bf \"/tftpboot/$hname\"\n";
    push @node_section, "        } # node $hname end\n";


    if ($isSubnetFound)
    {
        splice @dhcpconf, $i, 0, @node_section;
    }
}

###################################################
# Delete nodes in dhcpsd.cnf. For AIX only
###################################################
sub delnode_aix
{
    my $hname = shift;
    my $i;
    my $node_start = 0;
    my $node_end   = 0;
    for ($i = 0 ; $i < scalar(@dhcpconf) ; $i++)
    {
        if ($dhcpconf[$i] =~ /node $hname start/)
        {
            $node_start = $i;
        }
        elsif ($dhcpconf[$i] =~ /node $hname end/)
        {
            $node_end = $i;
            last;
        }
    }
    if ($node_start && $node_end)
    {
        $restartdhcp = 1;
        splice @dhcpconf, $node_start, ($node_end - $node_start + 1);
        return 1;
    }
    else
    {
        return 0;
    }
}

############################################################
# check_options will process the options for makedhcp and
# give a usage error for any invalid options
############################################################
sub check_options
{
    my $req      = shift;
    my $opt      = shift;
    my $callback = shift;
    my $rc       = 0;

    # Exit if the packet has been preprocessed
    # Comment this line to make sure check_options can be processed on service node.
    if ($req->{_xcatpreprocessed}->[0] == 1) { return 0; }

    # display the usage if -h
    if ($opt->{h})
    {
        my $rsp = {};
        $rsp->{data}->[0] = $usage;
        xCAT::MsgUtils->message("I", $rsp, $callback, 0);
        return 0;
    }

    # check to see if -q is listed with any other options which is not allowed
    if ($opt->{q} and ($opt->{a} || $opt->{d} || $opt->{n} || $opt->{r} || $opt->{l} || $statements)) {
        my $rsp = {};
        $rsp->{data}->[0] = "The -q option cannot be used with other options.";
        xCAT::MsgUtils->message("E", $rsp, $callback, 1);
        return 1;
    }

    # check to see if -n is listed with any other options which is not allowed
    if ($opt->{n} and ($opt->{a} || $opt->{d} || $opt->{q} || $opt->{r} || $opt->{l} || $statements)) {
        my $rsp = {};
        $rsp->{data}->[0] = "The -n option cannot be used with other options.";
        xCAT::MsgUtils->message("E", $rsp, $callback, 1);
        return 1;
    }


    unless (($req->{arg} and (@{ $req->{arg} } > 0)) or $req->{node})
    {
        my $rsp = {};
        $rsp->{data}->[0] = $usage;
        xCAT::MsgUtils->message("I", $rsp, $callback, 1);
        return;
    }

    return 0;
}

############################################################
# preprocess_request will perform syntax checking and do basic precess checking
############################################################
sub preprocess_request
{
    my $req      = shift;
    my $callback = shift;
    my $rc       = 0;

    #>>>>>>>used for trace log>>>>>>>
    my $verbose_on_off = 0;

    Getopt::Long::Configure("bundling");
    $Getopt::Long::ignorecase = 0;
    Getopt::Long::Configure("no_pass_through");

    # Exit if the packet has been preprocessed
    if ($req->{_xcatpreprocessed}->[0] == 1) { return [$req]; }

    # Save the arguements in ARGV for GetOptions
    if   ($req && $req->{arg}) { @ARGV = @{ $req->{arg} }; }
    else                       { @ARGV = (); }

    my %opt;

    # Parse the options for makedhcp
    if (!GetOptions(
            'h|help'      => \$opt{h},
            'a'           => \$opt{a},
            'd'           => \$opt{d},
            'l|localonly' => \$localonly,
            'n'           => \$opt{n},
            'r'           => \$opt{r},
            's=s'         => \$statements,    # $statements is declared globally
            'q'           => \$opt{q},
            'V'           => \$opt{V}         #>>>>>>>used for trace log>>>>>>>
        ))
    {
        # If the arguements do not pass GetOptions then issue error message and return
        my $rsp = {};
        $rsp->{data}->[0] = $usage;
        xCAT::MsgUtils->message("E", $rsp, $callback, 1);
        return 1;
    }

    #>>>>>>>used for trace log>>>>>>>
    if ($opt{V}) { $verbose_on_off = 1; }

    # check the syntax
    $rc = check_options($req, \%opt, $callback);
    if ($rc) {
        xCAT::MsgUtils->trace($verbose_on_off, "e", "dhcp: command syntax error");
        return [];
    }

    my $snonly  = 0;
    my @entries = xCAT::TableUtils->get_site_attribute("disjointdhcps");
    my $t_entry = $entries[0];
    if (defined($t_entry)) {
        $snonly = $t_entry;
    }
    xCAT::MsgUtils->trace($verbose_on_off, "d", "dhcp: disjointdhcps=$t_entry");
    my @requests     = ();
    my $hasHierarchy = 0;
    my @snlist = xCAT::ServiceNodeUtils->getSNList('dhcpserver');
    if (@snlist > 0) { $hasHierarchy = 1; }
    xCAT::MsgUtils->trace($verbose_on_off, "d", "dhcp: hasHierarchy=$hasHierarchy");

    my @dhcpsvrs = ();
    if ($hasHierarchy) {
        #hierarchy detected, enforce more rigorous sanity
        my $ntab = xCAT::Table->new('networks');
        if ($ntab) {
            foreach (@{ $ntab->getAllEntries() }) {
                next unless ($_->{dynamicrange});
                # if dynamicrange specified but dhcpserver was not - issue error message
                unless ($_->{dhcpserver}) {
                    $callback->({ error => [ "Hierarchy requested, therefore networks.dhcpserver must be set for net=" . $_->{net} . "" ], errorcode => [1] });
                    return [];
                }
                push @dhcpsvrs, $_->{dhcpserver} if (xCAT::NetworkUtils->nodeonmynet($_->{dhcpserver}));
                xCAT::MsgUtils->trace($verbose_on_off, "d", "dhcp: dhcp server on $_->{net}: $_->{dhcpserver}");
            }
        }
    } elsif ($snonly == 1) {
        $snonly = 0;
        xCAT::MsgUtils->trace($verbose_on_off, "d", "dhcp: disjointdhcps mode is disabled as no service nodes are running dhcp service.");
    }

    my @nodes = ();

    # if the new option is not specified
    if (!$opt{n}) {

        # save the node names specified
        if ($req->{node}) {
            @nodes = @{ $req->{node} };
        }

        # if option all
        elsif ($opt{a}) {

            # if option delete - Delete all node entries, that were added by xCAT, from the DHCP server configuration.
            if ($opt{d})
            {
                my $nodelist = xCAT::Table->new('nodelist');
                my @entries  = ($nodelist->getAllNodeAttribs([qw(node)]));
                foreach (@entries)
                {
                    push @nodes, $_->{node};
                }
            }

            # Delete not specified so only add - Define all nodes to the DHCP server
            else
            {
                my $mactab  = xCAT::Table->new('mac');
                my @entries = ();
                if ($mactab) {
                    @entries = ($mactab->getAllNodeAttribs([qw(mac)]));
                }
                foreach (@entries)
                {
                    push @nodes, $_->{node};
                }
            }
        }    # end - if -a

        # don't put compute node entries in for AIX nodes
        # this is handled by NIM - duplicate entires will cause
        # an error
        if ($^O eq 'aix') {
            my @tmplist;
            my $Imsg;
            foreach my $n (@nodes)
            {
                # get the nodetype for each node
                my $ntable = xCAT::Table->new('nodetype');
                if ($ntable) {
                    my $mytype = $ntable->getNodeAttribs($n, ['nodetype']);
                    if ($mytype->{nodetype} =~ /osi/) {
                        $Imsg++;
                    }

                    # if its aix and not "osi" then add it to the list of nodes
                    unless ($mytype->{nodetype} =~ /osi/) {
                        push @tmplist, $n;
                    }
                }
            }

            # replace nodes with the tmplist of nodes that are not osi nodetype
            @nodes = @tmplist;

            # if any nodes were found with a ndoetype of osi - issue message that they are handled by NIM
            if ($Imsg) {
                my $rsp;
                push @{ $rsp->{data} }, "AIX nodes with a nodetype of \'osi\' will not be added to the dhcp configuration file.  This is handled by NIM.\n";
                xCAT::MsgUtils->message("I", $rsp, $callback);
            }
        }
    }

    #>>>>>>>used for trace log>>>>>>>
    my $str_node = join(" ", @nodes);
    xCAT::MsgUtils->trace($verbose_on_off, "d", "dhcp: nodes are $str_node");

    my $issn = xCAT::Utils->isServiceNode();
    #check if this node is the service node for any input node
    my @hostinfo = xCAT::NetworkUtils->determinehostname();
    my %iphash   = ();

    # flag the hostnames in iphash
    foreach (@hostinfo) { $iphash{$_} = 1; }

    # If service node and not -n option
    if (($snonly == 1) && (!$opt{n})) {

        # if a list of nodes are specified
        if (@nodes > 0) {

            # get the hash of service nodes
            my $sn_hash = xCAT::ServiceNodeUtils->getSNformattedhash(\@nodes, "xcat", "MN");

            # if processing only on the local host
            if ($localonly) {

                # compare the service node hash with the iphash - a match adds this service node
                foreach (keys %$sn_hash) {
                    if (exists($iphash{$_})) {
                        my $reqcopy = {%$req};
                        $reqcopy->{'node'}                 = $sn_hash->{$_};
                        $reqcopy->{'_xcatdest'}            = $_;
                        $reqcopy->{_xcatpreprocessed}->[0] = 1;
                        push @requests, $reqcopy;
                        last;
                    }
                }
            } else {
                my $handled4me = 0;     # indicate myself is already handled.
                my %prehandledhash = ();# the servers which is already handled.
                foreach (@dhcpsvrs) {
                    # It is required to handle the whole noderange for the dhcp server which serving dynamic range
                    if (! exists($iphash{$_})) {
                        my $reqcopy = {%$req};
                        $reqcopy->{'node'}                 = \@nodes;
                        $reqcopy->{'_xcatdest'}            = $_;
                        $reqcopy->{_xcatpreprocessed}->[0] = 1;
                        push @requests, $reqcopy;
                        $prehandledhash{$_} = 1;
                    } elsif ($handled4me == 0) {
                        my $reqcopy = {%$req};
                        $reqcopy->{'node'}                 = \@nodes;
                        $reqcopy->{_xcatpreprocessed}->[0] = 1;
                        push @requests, $reqcopy;
                        $handled4me = 1;
                    }
                }

                # create a request for each service node
                foreach (keys %$sn_hash) {
                    # to check if the SN already handled
                    next if (exists($prehandledhash{$_}));
                    if (! exists($iphash{$_})) {
                        my $reqcopy = {%$req};
                        $reqcopy->{'node'}                 = $sn_hash->{$_};
                        $reqcopy->{'_xcatdest'}            = $_;
                        $reqcopy->{_xcatpreprocessed}->[0] = 1;
                        push @requests, $reqcopy;
                    } elsif ($handled4me == 0) {
                        my $reqcopy = {%$req};
                        $reqcopy->{'node'} = $sn_hash->{$_};
                        $reqcopy->{_xcatpreprocessed}->[0] = 1;
                        push @requests, $reqcopy;
                        $handled4me = 1;
                    }
                }
            }
        }    # list of nodes specified
             # if new specified or there are nodes
    }    # end if service node only and NOT -n option
         # if -n option or nodes were specified
    elsif (@nodes > 0 or $opt{n}) {    #send the request to every dhservers
        $req->{'node'} = \@nodes;
        $req->{_xcatpreprocessed}->[0] = 1;
        @requests = ({%$req}); #Start with a straight copy to reflect local instance

        # if not localonly - get list of service nodes and create requests
        unless ($localonly || $hasHierarchy == 0) {

            # If running on SN, get site.master from DB and dispatch to it as MN will not be in SN list.
            if ( $issn ) {
                my @entries = xCAT::TableUtils->get_site_attribute("master");
                my $reqcopy = {%$req};
                $reqcopy->{'_xcatdest'} = $entries[0];
                push @requests, $reqcopy;
            }

            # A request naming nodes only concerns the service nodes that serve
            # them. Regenerating the networks still reaches every dhcp server,
            # since a dynamic range is not tied to a node. If none of the named
            # nodes can be mapped to a service node, keep sending to all of them
            # rather than risk leaving one out.
            my %servingsn = ();
            unless ($opt{n}) {
                my $sn_hash = xCAT::ServiceNodeUtils->getSNformattedhash(\@nodes, "xcat", "MN");
                foreach my $sn (keys %$sn_hash) { $servingsn{$sn} = 1; }
            }

            foreach my $s (@snlist)
            {
                if (scalar @nodes == 1 and $nodes[0] eq $s) { next; }
                next if ($issn && exists($iphash{$s}));
                next if (keys(%servingsn) && !exists($servingsn{$s}));

                my $reqcopy = {%$req};
                $reqcopy->{'_xcatdest'} = $s;
                push @requests, $reqcopy;
            }
        }
    }


    #print Dumper(@requests);
    return \@requests;

}

#############################################################################
# process_request will perform syntax checking and do basic process checkingi
# and call other functions to complete the request to add or delete entries
#############################################################################
sub process_request
{
    my $req = shift;
    $callback = shift;
    my $oldmask = umask 0077;
    $restartdhcp = 0;
    _freebsd_ipoib_reset();
    %dhcp6_loader_warned = ();
    my $rsp;

    #print Dumper($req);

    #>>>>>>>used for trace log>>>>>>>
    my $verbose_on_off = 0;

    Getopt::Long::Configure("bundling");
    $Getopt::Long::ignorecase = 0;
    Getopt::Long::Configure("no_pass_through");

    # Save the arguements in ARGV for GetOptions
    if   ($req && $req->{arg}) { @ARGV = @{ $req->{arg} }; }
    else                       { @ARGV = (); }

    my %opt;

    # Parse the options for makedhcp
    if (!GetOptions(
            'h|help'      => \$opt{h},
            'a'           => \$opt{a},
            'd'           => \$opt{d},
            'l|localonly' => \$localonly,
            'n'           => \$opt{n},
            'r'           => \$opt{r},
            's=s'         => \$statements,    # $statements is declared globally
            'q'           => \$opt{q},
            'V'           => \$opt{V}         #>>>>>>>used for trace log>>>>>>>
        ))
    {
        # If the arguements do not pass GetOptions then issue error message and return
        my $rsp = {};
        $rsp->{data}->[0] = $usage;
        xCAT::MsgUtils->message("E", $rsp, $callback, 1);
        return 1;
    }

    #>>>>>>>used for trace log>>>>>>>
    if ($opt{V}) { $verbose_on_off = 1; }

    # Check options again in case we are called from plugin and options have not been processed
    my $rc = 0;
    $rc = check_options($req, \%opt, $callback);

    if ($rc) {
        xCAT::MsgUtils->trace($verbose_on_off, "e", "dhcp: there is invalid option in command");
        return [];
    }

    my $backend = xCAT::DHCP::Backend->new_backend(check_available => 1);
    if ( ref($backend) eq 'HASH' && $backend->{error} ) {
        my $rsp = {};
        $rsp->{data}->[0] = $backend->{error};
        xCAT::MsgUtils->message("E", $rsp, $callback, 1);
        return;
    }
    if ( $backend->can('fallback_from') && ( my $from = $backend->fallback_from ) ) {
        my $rsp = {};
        $rsp->{data}->[0] =
            "DHCP backend '$from' auto-selected for this OS is not installed; "
          . "falling back to the available '" . $backend->name . "' backend. "
          . "Install '$from' or set site.dhcpbackend to silence this.";
        xCAT::MsgUtils->message("W", $rsp, $callback);
    }
    if ( $opt{n} || $opt{a} ) {
        foreach my $warning ( xCAT::DHCP::BootPolicy->upstream_loader_warnings( tftpdir => $tftpdir ) ) {
            my $rsp = {};
            $rsp->{data}->[0] = $warning;
            xCAT::MsgUtils->message("W", $rsp, $callback);
        }
    }
    if ( $backend->name eq 'kea' && $statements ) {
        my $rsp = {};
        $rsp->{data}->[0] = "The -s option contains ISC DHCP statement text and is not supported with the Kea DHCP backend.";
        xCAT::MsgUtils->message("E", $rsp, $callback, 1);
        return;
    }

    # if current node is a servicenode, make sure that it is also a dhcpserver
    my $isok = 1;
    if (xCAT::Utils->isServiceNode()) {
        $isok = 0;
        my @hostinfo = xCAT::NetworkUtils->determinehostname();
        my %iphash   = ();
        foreach (@hostinfo) { $iphash{$_} = 1; }
        my @sn = xCAT::ServiceNodeUtils->getSNList('dhcpserver');
        foreach my $s (@sn) {
            if (exists($iphash{$s})) {
                $isok = 1;
            }
        }
    }

    if ($isok == 0) {    #do nothing if it is a service node, but not dhcpserver
        xCAT::MsgUtils->trace($verbose_on_off, "d", "dhcp: it is a service node, but not dhcpserver. Do nothing");
        print "Do nothing\n";
        return;
    }

    if ($backend->name eq 'isc' && xCAT::Utils->isLinux()
        && !($opt{q} && _isc_static_host_fallback())) {
        my $settings = _omapi_settings();
        return unless $settings;
        my $error = xCAT::DHCP::OmapiRunner->key_algorithm_error($settings);
        if ($error) {
            $callback->({ error => [$error], errorcode => [1] });
            return;
        }
    }

    # if not -n,  dhcp service needs to be running
    if (!($opt{n})) {
        if (xCAT::Utils->isLinux()) {
            my $ret = 0;
            my $service_error = "dhcp server is not running.  please start the dhcp server.";
            if ( $backend->name eq 'kea' ) {
                my $status = $backend->check_services();
                $ret = $status->{error} ? 1 : 0;
                $service_error = $status->{error} if $status->{error};
            } else {
                $ret = xCAT::Utils->checkservicestatus("dhcp");
            }
            if ($ret != 0) {
                my $rsp = {};
                $rsp->{data}->[0] = $service_error;
                xCAT::MsgUtils->message("E", $rsp, $callback, 1);
                return;
            }
        } else {    # AIX
            my @output = xCAT::Utils->runcmd("lssrc -s dhcpsd ", -1);
            if ($::RUNCMD_RC != 0) {    # not running
                my $rsp = {};
                $rsp->{data}->[0] = "dhcpsd is not running. Run startsrc -s dhcpsd  and rerun your command.";
                xCAT::MsgUtils->message("E", $rsp, $callback, 1);
                return;
            } else {                    # check the status
                 # the return output varies, sometime status is the third sometimes the 4th col
                if (grep /inoperative/, @output)
                {
                    my $rsp = {};
                    $rsp->{data}->[0] = "dhcpsd is not running. Run startsrc -s dhcpsd and rerun your command.";
                    xCAT::MsgUtils->message("E", $rsp, $callback, 1);
                    return;

                }
            }
        }
    }

    # if option is query then call listnode for each node and return
    if ($opt{q})
    {
        if ( $backend->name eq 'kea' ) {
            kea_process_request($backend, $req, \%opt, {}, $verbose_on_off);
            return;
        }

        # call listnode for each node requested
        foreach my $node (@{ $req->{node} }) {
            listnode($node, $callback);
        }
        return;
    }

    my $servicenodetab = xCAT::Table->new('servicenode');
    my @nodeinfo       = xCAT::NetworkUtils->determinehostname;
    my $nodename       = pop @nodeinfo;                           # get hostname
    my $dhcpinterfaces = $servicenodetab->getNodeAttribs($nodename, ['dhcpinterfaces']);

    my %activenics;
    my $querynics = 1;

    if (xCAT::Utils->isServiceNode() and $dhcpinterfaces and $dhcpinterfaces->{dhcpinterfaces}) {
        # The keyword 'noboot' was appended to the NICs that doesn't need to reply DHCP configuration file, only used for mknb at present.
        $dhcpinterfaces->{dhcpinterfaces} =~ s/:noboot//g;
        my @dhcpifs = split ',', $dhcpinterfaces->{dhcpinterfaces};
        foreach my $nic (@dhcpifs) {
            $activenics{$nic} = 1;
            $querynics = 0;
        }
    }
    else
    {
        my @entries = xCAT::TableUtils->get_site_attribute("dhcpinterfaces");
        my $t_entry = $entries[0];
        unless (defined($t_entry))
        {    #LEGACY: singular keyname for old style site value
            @entries = xCAT::TableUtils->get_site_attribute("dhcpinterface");
            $t_entry = $entries[0];
        }
        if (defined($t_entry))

          #syntax should be like host|ifname1,ifname2;host2|ifname3,ifname2 etc or simply ifname,ifname2
          #depending on complexity of network wished to be described
        {
            my $dhcpinterfaces = $t_entry;
            # The keyword 'noboot' was appended to the NICs that doesn't need to reply DHCP configuration file, only used for mknb at present.
            $dhcpinterfaces =~ s/:noboot//g;

            my $dhcpif;
          INTF: foreach $dhcpif (split /;/, $dhcpinterfaces) {
                my $host;
                my $savehost;
                my $foundself = 1;
                if ($dhcpif =~ /\|/) {
                    $foundself = 0;

                    (my $ngroup, $dhcpif) = split /\|/, $dhcpif;
                    foreach $host (noderange($ngroup)) {
                        $savehost = $host;
                        unless (xCAT::NetworkUtils->thishostisnot($host)) {
                            $foundself = 1;
                            last;
                        }
                    }
                    if (!defined($savehost)) {    # host not defined in db,
                                                  # probably management node
                        unless (xCAT::NetworkUtils->thishostisnot($ngroup)) {
                            $foundself = 1;
                        }
                    }
                }
                unless ($foundself) {
                    next INTF;
                }
                foreach (split /[,\s]+/, $dhcpif)
                {
                    $activenics{$_} = 1;
                    $querynics = 0;
                }
            }
        }
    }

    # site nameservers/ntpservers/logservers/domain must be read regardless of how the DHCP
    # interfaces were determined. They previously lived inside the `else` branch above, so a
    # service node whose interfaces come from servicenode.dhcpinterfaces (the `if` branch)
    # never read them -- leaving $site_domain empty and making the Kea backend abort with
    # "No domain defined for <net> entry in networks table, and no domain defined in site
    # table." Hoisted out so both branches populate them.
    my @entries = xCAT::TableUtils->get_site_attribute("nameservers");
    my $t_entry = $entries[0];
    if (defined($t_entry)) {
        $sitenameservers = $t_entry;
    }
    @entries = xCAT::TableUtils->get_site_attribute("ntpservers");
    $t_entry = $entries[0];
    if (defined($t_entry)) {
        $sitentpservers = $t_entry;
    }
    @entries = xCAT::TableUtils->get_site_attribute("logservers");
    $t_entry = $entries[0];
    if (defined($t_entry)) {
        $sitelogservers = $t_entry;
    }
    @entries = xCAT::TableUtils->get_site_attribute("domain");
    $t_entry = $entries[0];

    unless (defined($t_entry))
    {
        # this may not be an error
        #    $callback->(
        #         {error => ["No domain defined in site tabe"], errorcode => [1]}
        #         );
        #    return;
    } else {
        $site_domain = $t_entry;
    }

    xCAT::MsgUtils->trace($verbose_on_off, "d", "dhcp: sitelogservers=$sitelogservers sitentpservers=$sitentpservers sitenameservers=$sitenameservers site_domain=$site_domain");

    if ( $backend->name eq 'kea' ) {
        kea_process_request($backend, $req, \%opt, \%activenics, $verbose_on_off);
        return;
    }

    @dhcpconf  = ();
    @dhcp6conf = ();
    my $previous_ipoib = [];

    my $dhcplockfd;
    open($dhcplockfd, ">", "/tmp/xcat/dhcplock");
    flock($dhcplockfd, LOCK_EX);
    if ($::XCATSITEVALS{externaldhcpservers}) {

        # do nothing if remote dhcpservers at this point
        xCAT::MsgUtils->trace($verbose_on_off, "d", "dhcp: remote dhcpservers at this point, do nothing");
    } elsif ($opt{n}) {
        if (-e $dhcpconffile) {
            if ($^O ne 'aix') {
                my $error;
                ($previous_ipoib, $error) = _read_isc_conf_lines($dhcpconffile);
                if ($error) {
                    $callback->({ error => [$error], errorcode => [1] });
                    return;
                }
            }
            if ($^O eq 'aix') {

                # save NIM aix entries - to be restored later
                my $aixconf;
                open($aixconf, $dhcpconffile);
                if ($aixconf) {
                    my $save = 0;
                    while (<$aixconf>) {
                        if ($save) {
                            push @aixcfg, $_;
                        }

                        if ($_ =~ /#Network configuration end\n/) {
                            $save++;
                        }
                    }
                    close($aixconf);
                }
                $restartdhcp = 1;
                @dhcpconf    = ();
            }

            my $rsp;
            push @{ $rsp->{data} }, "Renamed existing dhcp configuration file to  $dhcpconffile.xcatbak\n";
            xCAT::MsgUtils->message("I", $rsp, $callback);

            my $bakname = "$dhcpconffile.xcatbak";
            rename("$dhcpconffile", $bakname);
            xCAT::MsgUtils->trace($verbose_on_off, "d", "dhcp: Renamed existing dhcp configuration file to  $dhcpconffile.xcatbak");
        }
    }
    else
    {
        xCAT::MsgUtils->trace($verbose_on_off, "d", "dhcp: load dhcp config file $dhcpconffile");
        my $rconf;
        open($rconf, $dhcpconffile);    # Read file into memory
        if ($rconf)
        {
            while (<$rconf>)
            {
                push @dhcpconf, $_;
            }
            close($rconf);
        }
        unless ($dhcpconf[0] =~ /^#xCAT/)
        {    #Discard file if not xCAT originated, like 1.x did
            $restartdhcp = 1;
            @dhcpconf    = ();
        }
        # newconfig() declares the options in the configuration it writes for a missing or foreign file.
        if ($^O ne 'aix' and @dhcpconf) {
            my $error = _isc_declare_ipxe_features(\@dhcpconf, $dhcpconffile);
            if ($error) {
                # OMAPI removes a host before it adds it again, so stop before any host update.
                $callback->({ error => [$error], errorcode => [1] });
                return;
            }
        }
        if ($dhcp6conffile and -e $dhcp6conffile) {
            open($rconf, $dhcp6conffile);
            while (<$rconf>) { push @dhcp6conf, $_; }
            close($rconf);
        }
        unless ($dhcp6conf[0] =~ /^#xCAT/)
        {    #Discard file if not xCAT originated
            $restartdhcp6 = 1;
            @dhcp6conf    = ();
        }
    }
    my $nettab = xCAT::Table->new("networks");
    my @vnets = $nettab->getAllAttribs('net', 'mgtifname', 'mask', 'dynamicrange', 'nameservers', 'ddnsdomain', 'domain');

    # get a list of all domains listed in xCAT network defs
    #       - include the site domain - if any
    my $nettab = xCAT::Table->new("networks");
    my @doms   = $nettab->getAllAttribs('domain');
    foreach my $netdom (@doms) {
        if ($netdom->{domain}) {
            push(@alldomains, $netdom->{domain}) unless grep(/^$netdom->{domain}$/, @alldomains);
        }
    }
    $nettab->close;

    # add the site domain
    if ($site_domain) {
        if (!grep(/^$site_domain$/, @alldomains)) {
            push(@alldomains, $site_domain);
        }
    }

    foreach (@vnets) {
        if ($_->{net} =~ /:/) {    #IPv6 detected
            $usingipv6 = 1;
        }
        addrangedetection($_); #add to hash for remembering whether a node has a static address or just happens to live dynamically
    }
    if ($^O eq 'aix')
    {
        @nrn = xCAT::NetworkUtils::get_subnet_aix();
    }
    else
    {
        foreach my $route (local_ipv4_routes()) {
            push @nrn, join(':', @{$route});
        }
        my @ip6routes = `ip -6 route`;
        foreach (@ip6routes) {

            #TODO: filter out multicast?  Don't know if multicast groups *can* appear in ip -6 route...
            #ignore link-local, global-local, junk, and routed networks
            if (/^default/ or /^fe80::\/64/ or /^2002::\/64/ or /^unreachable/ or /^[^ ]+ via/) {
                next;
            }
            my @parts = split /\s+/;
            push @nrn6, { net => $parts[0], iface => $parts[2] };
        }
    }

    foreach (@vnets) {

        #TODO: v6 relayed networks?
        my $n  = $_->{net};
        my $if = $_->{mgtifname};
        my $nm = $_->{mask};
        if ($if =~ /!remote!/ and $n !~ /:/) { #only take in networks with special interface, but only v4 for now
            push @nrn, "$n:$if:$nm";
        }
    }
    if ($querynics)
    {
        # Use netstat to determine activenics only when no site ent.
        # TODO: IPv6 auto-detect, or just really really insist people define dhcpinterfaces or suffer doom?
        foreach (@nrn)
        {
            my @ent        = split /:/;
            my $firstoctet = $ent[0];
            $firstoctet =~ s/^(\d+)\..*/$1/;
            if ($ent[0] eq "169.254.0.0" or ($firstoctet >= 224 and $firstoctet <= 239) or $ent[0] eq "127.0.0.0" or $ent[0] eq '127')
            {
                next;
            }
            my $netif = $ent[1];
            if ($netif =~ /!remote!\S+/) {
                $netif =~ s/!remote!\s*(.*)$/$1/;
            }

            # Bridge nics
            if ((-f "/usr/sbin/brctl") || (-f "/sbin/brctl"))
            {
                #system "brctl showmacs $ent[1] 2>&1 1>/dev/null";
                system "brctl showmacs $netif 2>&1 1>/dev/null";
                if ($? == 0)
                {
                    #$activenics{$ent[1]} = 1;
                    $activenics{$netif} = 1;
                    next;
                }
            }

            #if ($ent[1] =~ m/(remote|ipoib|ib|vlan|bond|eth|myri|man|wlan|en\S*\d+|em\S*\d+)/)
            if ($netif =~ m/(remote|ipoib|ib|vlan|bond|eth|myri|man|wlan|en\S*\d+|em\S*\d+)/)
            {    #Mask out many types of interfaces, like xCAT 1.x
                    #$activenics{$ent[1]} = 1;
                $activenics{$netif} = 1;
            }
        }
    }

    if ($^O ne 'aix')
    {
        my $os = xCAT::Utils->osver();

        #add the active nics to /etc/sysconfig/dhcpd or /etc/default/dhcp3-server(ubuntu)
        my $dhcpver;
        my %missingfiles = ("dhcpd" => 1, "dhcpd6" => 1, "dhcp3-server" => 1);
        foreach $dhcpver ("dhcpd", "dhcpd6", "dhcp3-server", "isc-dhcp-server") {

            # if ipv6 is not present, no need to look at dhcpd6 files
            if (!$usingipv6 and $dhcpver eq "dhcpd6") {
                delete($missingfiles{"dhcpd6"});
                next;
            }

            # check the possible system config paths for the various Linux O/S
            my $syspath;
            foreach $syspath ("/etc/sysconfig", "/etc/default") {

                my $generatedpath = "$syspath/$dhcpver";
                my @dhcpd_keys    = ("DHCPDARGS");

                # For SLES11+ and RHEL7+ Operating system releases, the
                # dhcpd/dhcpd6 configuration is stored in the same file
                if (dhcpd_sysconfig_uses_interface_key($os)) {

                    @dhcpd_keys = ("DHCPD_INTERFACE");
                    if ($usingipv6 and $dhcpver eq "dhcpd6") {
                        @dhcpd_keys    = ("DHCPD6_INTERFACE");
                        $generatedpath = "$syspath/dhcpd";
                    }
                }

                if ($generatedpath and -e "$generatedpath") {

                    # remove the file from the hash because it will be processed
                    if ($dhcpver eq "dhcpd") {

                        # If dhcpd is found, then not necessary to find dhcp3-server
                        delete($missingfiles{"dhcp3-server"});
                    }

                    # UBUNTU/DEBIAN specific
                    if ($dhcpver eq "isc-dhcp-server") {

                        # UBUNTU/DEBIAN configuration ipv6 & ipv4 uses the isc-dhcp-server
                        # remove all other from the missingfiles hash
                        delete($missingfiles{"dhcpd"});
                        delete($missingfiles{"dhcpd6"});
                        delete($missingfiles{"dhcp3-server"});

                        @dhcpd_keys = debian_sysconfig_interface_keys(
                            isc_dhcp_installed_version());
                    }
                    delete($missingfiles{$dhcpver});

                    my $syscfg_dhcpd = "";
                    if (open(DHCPD_FD, "$generatedpath")) {
                        local $/;
                        $syscfg_dhcpd = <DHCPD_FD>;
                        close DHCPD_FD;
                    }
                    $syscfg_dhcpd = _sysconfig_interfaces_content(
                        $syscfg_dhcpd, \@dhcpd_keys, [ keys %activenics ]);

                    # write out the new file with the interfaces defined
                    open DBG_FD, '>', "$generatedpath";
                    print DBG_FD $syscfg_dhcpd;
                    close DBG_FD;
                }
            }
        }

        if ($usingipv6) {

            # sles11.3 and rhels7 has dhcpd and dhcpd6 config in the dhcp file
            if (dhcpd_sysconfig_uses_interface_key($os)) {
                if ($missingfiles{dhcpd}) {
                    $callback->({ error => ["The file /etc/sysconfig/dhcpd doesn't exist, check the dhcp server"] });
                }
            }
        }
        if ($missingfiles{dhcpd}) {
            $callback->({ error => ["The file /etc/sysconfig/dhcpd doesn't exist, check the dhcp server"] });
        }
    }

    my $newconf;
    unless ($dhcpconf[0])
    {    #populate an empty config with some starter data...
        $restartdhcp = 1;
        $newconf     = 1;
        newconfig();
    }

    # Until dhcpd restarts, it can run without the options of this new configuration: see _isc_declare_ipxe_features.
    my $pending = "$dhcpconffile.ipxe-restart";
    if ($newconf and $^O ne 'aix' and not $::XCATSITEVALS{externaldhcpservers}) {
        my $fh;
        unless (open($fh, '>', $pending) and close($fh)) {
            $callback->({ error => ["Unable to write a new configuration to $dhcpconffile: cannot create $pending: $!"], errorcode => [1] });
            return;
        }
    }
    if ($usingipv6 and not $dhcp6conf[0]) {
        $restartdhcp6 = 1;
        newconfig6();
    }
    if ($^O ne 'aix')
    {
        foreach (keys %activenics)
        {
            addnic($_, \@dhcpconf);
            if ($usingipv6) {
                addnic($_, \@dhcp6conf);
            }
        }
    }

    #need to transfer CEC/Frame to FSPs/BPAs
    my @inodes     = ();
    my @validnodes = ();
    my $pnode;
    my $cnode;
    if ($req->{node})
    {
        #@inodes = split /,/,${$req->{noderange}};
        my $typehash = xCAT::DBobjUtils->getnodetype(\@{ $req->{node} });
        foreach $pnode (@{ $req->{node} })
        {
            my $ntype = $$typehash{$pnode};
            if ($ntype =~ /^(cec|frame)$/)
            {
                $cnode = xCAT::DBobjUtils->getchildren($pnode);
                foreach (@$cnode)
                {
                    push @validnodes, $_;
                }
            } else
            {
                push @validnodes, $pnode;
            }
        }
        $req->{node} = \@validnodes;
    }

    if ((!$req->{node}) && ($opt{a}))
    {
        if ($opt{d})    #delete all entries
        {
            $req->{node} = [];
            my $nodelist = xCAT::Table->new('nodelist');
            my @entries  = ($nodelist->getAllNodeAttribs([qw(node)]));
            my @nodeentries;
            foreach (@entries) {
                push @nodeentries, $_->{node};
            }
            my $typehash = xCAT::DBobjUtils->getnodetype(\@nodeentries);
            foreach (@entries)
            {
                #delete the CEC and Frame node
                my $ntype = $$typehash{ $_->{node} };
                unless ($ntype =~ /^(cec|frame)$/)
                {
                    push @{ $req->{node} }, $_->{node};
                }
            }
        }
        else    #add all entries
        {
            $req->{node} = [];
            my $mactab = xCAT::Table->new('mac');

            my @entries = ();
            if ($mactab) {
                @entries = ($mactab->getAllNodeAttribs([qw(mac)]));
            }

            foreach (@entries)
            {
                push @{ $req->{node} }, $_->{node};
            }

            # don't put compute node entries in for AIX nodes
            # this is handled by NIM - duplicate entires will cause
            # an error
            if ($^O eq 'aix') {
                my @tmplist;
                foreach my $n (@{ $req->{node} })
                {
                    # get the nodetype for each node
                    my $ntable = xCAT::Table->new('nodetype');
                    if ($ntable) {
                        my $ntype = $ntable->getNodeAttribs($n, ['nodetype']);

                        # don't add if it is type "osi"
                        unless ($ntype->{nodetype} =~ /osi/) {
                            push @tmplist, $n;
                        }
                    }
                }
                @{ $req->{node} } = @tmplist;
            }
        }
    }

    foreach (@nrn)
    {
        my @line       = split /:/;
        my $firstoctet = $line[0];
        $firstoctet =~ s/^(\d+)\..*/$1/;
        if ($line[0] eq "169.254.0.0" or ($firstoctet >= 224 and $firstoctet <= 239))
        {
            next;
        }
        my $netif = $line[1];
        if ($netif =~ /!remote!\S+/) {
            $netif =~ s/!remote!\s*(.*)$/$1/;
            if (!defined($activenics{$netif})) {
                addnic($netif, \@dhcpconf);
                $activenics{$netif} = 1;
            }
        }

        #if ($activenics{$line[1]} and $line[3] !~ /G/)
        if ($activenics{$netif} and $line[3] !~ /G/)
        {
            addnet($line[0], $line[2]);
        }
    }
    if ($checkdomain)
    {
         $callback->({ error => [ "above error fail to generate new dhcp configuration file, restore dhcp configuration file $dhcpconffile" ], errorcode => [1] });
         my $backupfile = $dhcpconffile.".xcatbak";
         rename("$backupfile", $dhcpconffile);
         xCAT::MsgUtils->trace($verbose_on_off, "d", "dhcp: Restore dhcp configuration file to  $dhcpconffile");
         exit 1;
    }
    foreach (@nrn6) {    #do the ipv6 networks
        addnet6($_);     #already did all the filtering before putting into nrn6
    }

    if ($^O ne 'aix' && !$::XCATSITEVALS{externaldhcpservers}) {
        eval {
            _isc_ipoib_prune(\@dhcpconf);
            _isc_ipoib_restore($previous_ipoib, \@dhcpconf) if @$previous_ipoib;
        };
        if ($@) {
            $callback->({ error => [$@], errorcode => [1] });
            if ($opt{n} && @$previous_ipoib) {
                rename("$dhcpconffile.xcatbak", $dhcpconffile) or
                    $callback->({ error => ["Cannot restore $dhcpconffile: $!"], errorcode => [1] });
            }
            return;
        }
    }

    if ($req->{node})
    {
        my $ip_hash;
        foreach my $node (@{ $req->{node} }) {

            #need to change the way of finding IP for nodes
            my $ifip = xCAT::NetworkUtils->isIpv4addr($node);
            if ($ifip)
            {
                $ip_hash->{$node} = $node;
            }
            else
            {
                my $hoststab = xCAT::Table->new('hosts');
                my $ent = $hoststab->getNodeAttribs($node, ['ip']);
                if ($ent->{ip}) {
                    if ($ip_hash->{ $ent->{ip} }) {
                        $callback->({ error => [ "Duplicated IP addresses in hosts table for following nodes: $node," . $ip_hash->{ $ent->{ip} } ], errorcode => [1] });
                        return;
                    }
                    $ip_hash->{ $ent->{ip} } = $node;
                }
            }
        }

        my ($omapi_settings, $omapi_secret);
        if ($^O ne 'aix' and !_isc_static_host_fallback())
        {
            my $settings = _omapi_settings();
            return unless $settings;

            my $ent = _omapi_passwd_entry($settings);
            unless ($ent && $ent->{username} && $ent->{password})
            {
                $callback->({ error => ["Unable to access omapi key from passwd table, add the key from dhcpd.conf or makedhcp -n to create a new one"], errorcode => [1] });
                syslog("local4|err", "Unable to access omapi key from passwd table, unable to update DHCP configuration");
                return;
            }    # TODO sane err
            ($omapi_settings, $omapi_secret) = ($settings, $ent->{password});

            # OMAPI replaces each host on the running dhcpd, so dhcpd first loads the configuration this run built.
            if ($newconf and @{ $req->{node} } and not $::XCATSITEVALS{externaldhcpservers}) {
                # writeout() empties the configuration in memory, which the final writeout() still needs.
                my @conf  = @dhcpconf;
                my @conf6 = @dhcp6conf;
                writeout();
                @dhcpconf  = @conf;
                @dhcp6conf = @conf6;
                if (restart_dhcpd()) {
                    $callback->({ error => ["Unable to restart the DHCP server with the new configuration in $dhcpconffile"], errorcode => [1] });
                    return;
                }
                unlink($pending);
            }

            #Have nodes to update
            #open2($omshellout,$omshell,"/usr/bin/omshell");
            ($omshell, $omshellpid) = _open_omshell_writer($settings);
            unless ($omshell) {
                $callback->({ error => ["Unable to start $settings->{omshell_path}"], errorcode => [1] });
                syslog("local4|err", "Unable to start $settings->{omshell_path}");
                return;
            }
            print $omshell xCAT::DHCP::OmapiPolicy->omshell_preamble($settings,
                secret => $ent->{password},
                server => $::XCATSITEVALS{externaldhcpservers});
            print $omshell "connect\n";
            if ($usingipv6) {
                ($omshell6, $omshell6pid) = _open_omshell_writer($settings);
                unless ($omshell6) {
                    $callback->({ error => ["Unable to start $settings->{omshell_path}"], errorcode => [1] });
                    syslog("local4|err", "Unable to start $settings->{omshell_path}");
                    _close_omshell_writer($omshell, $omshellpid);
                    return;
                }
                print $omshell6 xCAT::DHCP::OmapiPolicy->omshell_preamble($settings,
                    secret => $ent->{password},
                    port   => 7912,
                    server => $::XCATSITEVALS{externaldhcpservers});
                print $omshell6 "connect\n";
            }
        }

        my $nrtab    = xCAT::Table->new('noderes');
        my $chaintab = xCAT::Table->new('chain');
        if ($chaintab) {
            $chainents = $chaintab->getNodesAttribs($req->{node}, ['currstate']);
        } else {
            $chainents = undef;
        }
        $nrhash = $nrtab->getNodesAttribs($req->{node}, [ 'tftpserver', 'netboot', 'proxydhcp', 'xcatmaster', 'servicenode', 'tftpdir']);
        my $nodetypetab;
        $nodetypetab = xCAT::Table->new('nodetype', -create => 0);
        if ($nodetypetab) {
            $nodetypeents = $nodetypetab->getNodesAttribs($req->{node}, [qw(os provmethod arch)]);
        }
        my $iscsitab = xCAT::Table->new('iscsi', -create => 0);
        if ($iscsitab) {
            $iscsients = $iscsitab->getNodesAttribs($req->{node}, [qw(server target lun iname)]);
        }
        my $mactab = xCAT::Table->new('mac');
        $machash = $mactab->getNodesAttribs($req->{node}, ['mac']);
        unless ($opt{n} or $machash)
        {
            $callback->(
                {
                    error => ["Unable to get mac address in mac table for specified nodes"],
                    errorcode => [1]
                }
            );
            return;
        }
        my $duids = $usingipv6 ? dhcp6_client_duids($req->{node}) : {};
        $dhcp6httpport = dhcp6_site_http_port() if $usingipv6;
        if ($^O ne 'aix' && $::XCATSITEVALS{externaldhcpservers}) {
            eval { _isc_ipoib_external_prune(); };
            $callback->({ error => [$@], errorcode => [1] }) if $@;
        }
        my ($unchanged, $external_error) = ({});
        if ($omapi_settings and not $opt{d}) {
            ($unchanged, $external_error) = _isc_external_ipxe_check($req->{node}, $nrhash, $omapi_settings, $omapi_secret);
            $callback->({ error => [$external_error], errorcode => [1] }) if $external_error;
        }
        foreach (@{ $req->{node} })
        {
            if ($opt{d})
            {
                if ($^O eq 'aix')
                {
                    delnode_aix $_;
                }
                else
                {
                    delnode $_;
                }
            }
            else
            {
                my $boot_local = !xCAT::NetworkUtils->getipaddr($_) || xCAT::NetworkUtils->nodeonmynet($_);
                my $ipoib;
                if ($^O ne 'aix') {
                    eval {
                        $ipoib = _freebsd_ipoib_reservations($_,
                            $nodetypeents && $nodetypeents->{$_} ? $nodetypeents->{$_}[0] : undef);
                        $ipoib = _isc_ipoib_validate($_, $ipoib) unless $::XCATSITEVALS{externaldhcpservers};
                    };
                    if ($@) {
                        $callback->({ error => ["$_: $@"], errorcode => [1] });
                        $ipoib = undef;
                    }
                }
                my $previous = $^O ne 'aix' && !$::XCATSITEVALS{externaldhcpservers}
                    ? _isc_ipoib_hosts($_, \@dhcpconf) : [];
                if ($boot_local && !$unchanged->{$_}) {
                    my $allowed = eval { $^O eq 'aix' || _isc_ipoib_boot_allowed($_); };
                    $callback->({ error => ["$_: $@"], errorcode => [1] }) if $@;
                    addnode $_ if $allowed;
                }
                _isc_ipoib_update($_, $previous) if !defined($ipoib) && @$previous;
                if ($ipoib) {
                    eval {
                        if ($::XCATSITEVALS{externaldhcpservers}) {
                            _isc_ipoib_external_update($_, $ipoib);
                        } else {
                            _isc_ipoib_update($_, $ipoib);
                        }
                    };
                    $callback->({ error => ["$_: $@"], errorcode => [1] }) if $@;
                }
                if ($usingipv6 && $boot_local && !$unchanged->{$_}) {
                    my $commands = addnode6($_, $duids->{$_});
                    print $omshell6 $commands if $commands;
                }
            }
        }
        _close_omshell_writer($omshell, $omshellpid) if ($^O ne 'aix');
        _close_omshell_writer($omshell6, $omshell6pid) if ($omshell6 and $^O ne 'aix');
    }
    writeout();
    if (not $::XCATSITEVALS{externaldhcpservers} and $restartdhcp) {
        xCAT::MsgUtils->trace($verbose_on_off, "d", "dhcp: restart dhcp service");
        if ($^O eq 'aix')
        {
            restart_dhcpd_aix();
        }
        else {
            unlink($pending) unless restart_dhcpd();
            print "xx";
        }
    }
    if (not $::XCATSITEVALS{externaldhcpservers} and $^O ne 'aix'
        and xCAT::DHCP::Backend::ISC->dhcp6_restart_needed(
            changed => $restartdhcp6, ipv6 => $usingipv6)) {
        xCAT::MsgUtils->trace($verbose_on_off, "d", "dhcp: restart dhcp6 service");
        restart_dhcpd6();
    }
    # Outside the restart branch, because radvd can be down while its configuration is
    # already correct. A call that reached this only when dhcpd6 restarted could never try
    # a failed start again. The sub writes nothing when the file matches, and restarts
    # nothing when the service is up.
    configure_router_advertisements($callback, \%activenics) if $^O ne 'aix';
    flock($dhcplockfd, LOCK_UN);
    umask $oldmask;
}

sub kea_process_request
{
    my ( $backend, $req, $opt, $activenics, $verbose_on_off ) = @_;

    if ($::XCATSITEVALS{externaldhcpservers}) {
        xCAT::MsgUtils->trace($verbose_on_off, "d", "dhcp: remote dhcpservers configured, Kea backend has no local work");
        return;
    }

    my $dhcplockfd;
    mkdir "/tmp/xcat" unless -d "/tmp/xcat";
    open($dhcplockfd, ">", "/tmp/xcat/dhcplock");
    flock($dhcplockfd, LOCK_EX);

    if ($opt->{q}) {
        my $loaded4 = $backend->load_dhcp4_config();
        if ($loaded4->{error}) {
            $callback->({ error => [ $loaded4->{error} ], errorcode => [1] });
            flock($dhcplockfd, LOCK_UN);
            return;
        }
        my $loaded6 = $backend->load_dhcp6_config();
        $loaded6 = undef if $loaded6->{error};
        foreach my $node (@{ $req->{node} || [] }) {
            kea_query_node($backend, $loaded4, $node);
            kea_query_node($backend, $loaded6, $node) if $loaded6;
        }
        flock($dhcplockfd, LOCK_UN);
        return;
    }

    my $intent4 = kea_build_dhcp4_intent($backend, $activenics);
    if ($intent4->{error}) {
        $callback->({ error => [ $intent4->{error} ], errorcode => [1] });
        flock($dhcplockfd, LOCK_UN);
        return;
    }
    my $intent6 = kea_build_dhcp6_intent($backend, $activenics);
    if ($intent6->{error}) {
        $callback->({ error => [ $intent6->{error} ], errorcode => [1] });
        flock($dhcplockfd, LOCK_UN);
        return;
    }
    my $using_dhcp6 = @{ $intent6->{subnets} || [] } ? 1 : 0;
    my $ddns_intent = kea_build_ddns_intent();
    if ($ddns_intent && $ddns_intent->{error}) {
        $callback->({ error => [ $ddns_intent->{error} ], errorcode => [1] });
        flock($dhcplockfd, LOCK_UN);
        return;
    }
    my ( $using_ddns, $ddns_warning ) =
      kea_apply_ddns_intent($ddns_intent, $intent4, $intent6, $using_dhcp6);
    $callback->({ warning => [$ddns_warning] }) if $ddns_warning;

    if ($opt->{n}) {
        my $result = $backend->write_dhcp4_config($intent4, backup_existing => 1);
        if ($result->{error}) {
            $callback->({ error => [ $result->{error} ], errorcode => [1] });
            flock($dhcplockfd, LOCK_UN);
            return;
        }
        if ($using_dhcp6) {
            my $dhcp6_result = $backend->write_dhcp6_config($intent6, backup_existing => 1);
            if ($dhcp6_result->{error}) {
                $callback->({ error => [ $dhcp6_result->{error} ], errorcode => [1] });
                flock($dhcplockfd, LOCK_UN);
                return;
            }
        }
        if ($using_ddns) {
            my $ddns_result = $backend->write_ddns_config($ddns_intent, backup_existing => 1);
            if ($ddns_result->{error}) {
                $callback->({ error => [ $ddns_result->{error} ], errorcode => [1] });
                flock($dhcplockfd, LOCK_UN);
                return;
            }
        }
        if (kea_control_agent_enabled()) {
            my $ca_result = $backend->write_ctrl_agent_config({ dhcp6 => $using_dhcp6, ddns => $using_ddns });
            if ($ca_result->{error}) {
                $callback->({ error => [ $ca_result->{error} ], errorcode => [1] });
                flock($dhcplockfd, LOCK_UN);
                return;
            }
        }
        my $restart = $backend->restart_services(ipv6 => $using_dhcp6, ctrl_agent => kea_control_agent_enabled(), ddns => $using_ddns, enable => 1);
        if ($restart->{error}) {
            $callback->({ error => [ $restart->{error} ], errorcode => [1] });
        }
        configure_router_advertisements($callback, $activenics);
        flock($dhcplockfd, LOCK_UN);
        return;
    }

    my $loaded4 = $backend->load_dhcp4_config();
    if ($loaded4->{error}) {
        $callback->({ error => [ $loaded4->{error} ], errorcode => [1] });
        flock($dhcplockfd, LOCK_UN);
        return;
    }
    my $ddns_added = $using_ddns && !$loaded4->{Dhcp4}{'dhcp-ddns'};
    if (!@{ $loaded4->{Dhcp4}{subnet4} || [] }) {
        my $result = $backend->write_dhcp4_config($intent4);
        if ($result->{error}) {
            $callback->({ error => [ $result->{error} ], errorcode => [1] });
            flock($dhcplockfd, LOCK_UN);
            return;
        }
        $loaded4 = $backend->load_dhcp4_config();
    }
    if ($loaded4->{error}) {
        $callback->({ error => [ $loaded4->{error} ], errorcode => [1] });
        flock($dhcplockfd, LOCK_UN);
        return;
    }
    my $loaded6;
    if ($using_dhcp6) {
        $loaded6 = $backend->load_dhcp6_config();
        if ($loaded6->{error}) {
            $callback->({ error => [ $loaded6->{error} ], errorcode => [1] });
            flock($dhcplockfd, LOCK_UN);
            return;
        }
        if (!@{ $loaded6->{Dhcp6}{subnet6} || [] }) {
            my $result = $backend->write_dhcp6_config($intent6);
            if ($result->{error}) {
                $callback->({ error => [ $result->{error} ], errorcode => [1] });
                flock($dhcplockfd, LOCK_UN);
                return;
            }
            $loaded6 = $backend->load_dhcp6_config();
        }
    }

    if ($ddns_added) {
        my $added = kea_add_ddns_to_loaded($backend, $ddns_intent, $intent4, $loaded4, $intent6, $loaded6, $using_dhcp6);
        if ($added->{error}) {
            $callback->({ error => [ $added->{error} ], errorcode => [1] });
            flock($dhcplockfd, LOCK_UN);
            return;
        }
    }

    my $nodes = kea_expand_request_nodes($req, $opt);
    unless ($nodes) {
        flock($dhcplockfd, LOCK_UN);
        return;
    }

    my @deleted4;
    my @deleted6;
    my @replaced4;
    my @replaced6;
    my $reservations4 = [];
    my $reservations6 = [];
    my $client_classes_changed = 0;
    eval { _kea_ipoib_prune($backend, $loaded4, \@deleted4); };
    if ($@) {
        $callback->({ error => [$@], errorcode => [1] });
        flock($dhcplockfd, LOCK_UN);
        return;
    }
    my $option_defs_added = 0;
    if ($opt->{d}) {
        foreach my $match (@{ kea_reservation_matches_for_nodes($nodes) }) {
            push @deleted4, @{ $backend->delete_reservations($loaded4, $match) };
            push @deleted6, @{ $backend->delete_reservations($loaded6, $match) } if $loaded6;
        }
        $client_classes_changed = kea_remove_node_client_classes($loaded4, $nodes);
        $client_classes_changed = 1 if $loaded6 && kea_remove_node_boot_classes6($loaded6, $nodes);
    } else {
        # An upgrade keeps the option definitions of an older makedhcp -n.
        ( $option_defs_added, my $defs_error ) = xCAT::DHCP::BootPolicy->kea_declare_ipxe_features($loaded4->{Dhcp4});
        if ($defs_error) {
            $callback->({ error => [$defs_error], errorcode => [1] });
            flock($dhcplockfd, LOCK_UN);
            return;
        }
        my @accepted;
        $reservations4 = kea_build_node_reservations($backend, $loaded4, $nodes, \@deleted4, \@accepted);
        $backend->upsert_reservations($loaded4, $reservations4, \@replaced4);
        $client_classes_changed = kea_sync_node_client_classes($loaded4, \@accepted);
        $client_classes_changed = 1 if _kea_ipoib_matching($loaded4, $reservations4);
        if ($loaded6) {
            $reservations6 = kea_build_node_reservations6($backend, $loaded6, \@accepted);
            $backend->upsert_reservations($loaded6, $reservations6, \@replaced6);
            $client_classes_changed = 1 if kea_sync_node_boot_classes6($loaded6, $nodes);
        }
    }

    my $result = $backend->write_dhcp4_json( $backend->encode_config($loaded4) );
    if ($result->{error}) {
        $callback->({ error => [ $result->{error} ], errorcode => [1] });
        flock($dhcplockfd, LOCK_UN);
        return;
    }
    if ($loaded6) {
        my $dhcp6_result = $backend->write_dhcp6_json( $backend->encode_config($loaded6) );
        if ($dhcp6_result->{error}) {
            $callback->({ error => [ $dhcp6_result->{error} ], errorcode => [1] });
            flock($dhcplockfd, LOCK_UN);
            return;
        }
    }

    my $live_ok = 0;
    if (kea_control_agent_live_enabled($backend)) {
        my $live4 = $backend->live_delete_reservations(\@deleted4, service => ['dhcp4']);
        $live4 = $backend->live_upsert_reservations($reservations4, service => ['dhcp4'],
            stale_reservations => \@replaced4)
            unless $opt->{d} || $live4->{error};
        my $live6 = { ok => 1 };
        if ($loaded6) {
            $live6 = $opt->{d}
              ? $backend->live_delete_reservations(\@deleted6, service => ['dhcp6'])
              : $backend->live_upsert_reservations(
                  $reservations6,
                  service            => ['dhcp6'],
                  stale_reservations => \@replaced6,
              );
        }
        $live_ok = !$live4->{error} && !$live6->{error};
        if (!$live_ok) {
            my $why = $live4->{error} || $live6->{error};
            $callback->({ warning => ["Kea Control Agent host update failed, restarting Kea services instead: $why"] });
        }
    }

    unless ($live_ok && !$client_classes_changed && !$ddns_added && !$option_defs_added) {
        my $restart = $backend->restart_services(ipv6 => $using_dhcp6, ctrl_agent => kea_control_agent_enabled(), ddns => $using_ddns, enable => $ddns_added);
        if ($restart->{error}) {
            $callback->({ error => [ $restart->{error} ], errorcode => [1] });
        }
    }
    # Also without a DHCPv6 subnet, which is when an advertisement left from before is withdrawn.
    configure_router_advertisements($callback, $activenics);

    flock($dhcplockfd, LOCK_UN);
}

sub kea_build_dhcp4_intent
{
    my ($backend, $activenics) = @_;

    %dynamicranges = ();
    %netcfgs       = ();
    @alldomains    = ();

    my $httpport = "80";
    my @hports = xCAT::TableUtils->get_site_attribute("httpport");
    if ($hports[0]) {
        $httpport = $hports[0];
    }
    my $portsuffix = httpport_suffix($httpport);

    my $nettab = xCAT::Table->new("networks");
    return { error => "Unable to open networks table, please run makenetworks" } unless $nettab;

    my @vnets = $nettab->getAllAttribs('net', 'mgtifname', 'mask', 'dynamicrange', 'nameservers', 'ddnsdomain', 'domain');
    my @doms  = $nettab->getAllAttribs('domain');
    foreach my $netdom (@doms) {
        if ($netdom->{domain}) {
            push(@alldomains, $netdom->{domain}) unless grep(/^$netdom->{domain}$/, @alldomains);
        }
    }
    if ($site_domain) {
        push(@alldomains, $site_domain) unless grep(/^$site_domain$/, @alldomains);
    }

    foreach (@vnets) {
        addrangedetection($_);
    }

    my @routes = kea_ipv4_routes(@vnets);
    my %dhcp_interfaces = %$activenics;
    if (!keys %dhcp_interfaces) {
        my %configured_local_interfaces = map { $_->{mgtifname} => 1 } grep { $_->{mgtifname} && $_->{mgtifname} !~ /!remote!/ } @vnets;
        foreach my $route (@routes) {
            my ( $net, $netif, undef, $flags ) = @$route;
            next if kea_skip_ipv4_network($net);
            next if defined($flags) && $flags =~ /G/;
            next if $netif =~ /!remote!/;
            $dhcp_interfaces{$netif} = 1 if $configured_local_interfaces{$netif};
        }
    }

    my @interfaces = grep { $_ ne '!remote!' && $_ !~ /!remote!/ } sort keys %dhcp_interfaces;
    if (!@interfaces && !$dhcp_interfaces{'!remote!'}) {
        return { error => "Unable to infer local Kea DHCP interfaces. Set site.dhcpinterfaces to the intended provisioning interface." };
    }

    my @subnets;
    my @subnet_classes;
    my $id = 1;
    foreach my $route (@routes) {
        my ( $net, $netif, $mask, $flags ) = @$route;
        next if kea_skip_ipv4_network($net);
        next if defined($flags) && $flags =~ /G/;

        my $interface = $netif;
        my $remote = 0;
        if ($interface =~ /!remote!\S*/) {
            # A relayed network has no local NIC, so site.dhcpinterfaces never names it.
            # Without a subnet4, subnet_id_for_ip finds nothing and no reservation is written.
            $remote = 1;
            $interface =~ s/!remote!\s*(.*)$/$1/;
        } else {
            next unless $dhcp_interfaces{$interface};
        }

        my $subnet = kea_subnet4_intent($nettab, $net, $mask, $interface, $remote, $id, $httpport);
        return $subnet if $subnet->{error};
        push @subnet_classes, @{ delete $subnet->{client_classes} || [] };
        push @subnets, $subnet;
        $id++;
    }
    $nettab->close;

    my $intent = {
        interfaces     => \@interfaces,
        valid_lifetime => kea_dhcp_lease_time(),
        'option-def'   => kea_option_defs(),
        'option-data'  => kea_global_option_data(),
        'client-classes' => [ @{ kea_boot_client_classes() }, @subnet_classes ],
        subnets        => \@subnets,
    };

    # The daemon gets its own control socket whether or not the Control Agent is
    # asked for: the agent is a REST front end onto this socket, not the thing
    # that creates it.
    $intent->{'control-socket'} = {
        'socket-type' => 'unix',
        'socket-name' => $backend->control_socket_path('kea4-ctrl-socket'),
    };

    my @hooks;
    if (kea_control_agent_enabled()) {
        my $hook = $backend->host_cmds_hook_path();
        if ($hook) {
            push @hooks, { library => $hook };
        } else {
            $callback->({ warning => ["Kea Control Agent was requested, but libdhcp_host_cmds.so was not found. Host reservations will use JSON render and reload."] });
        }
    }

    # ISC serves a BOOTP-only client from "range dynamic-bootp"; on Kea a hook
    # does it, and without the hook such clients are never answered at all --
    # they time out for ever with nothing on the wire to say why.
    my $bootp_hook = $backend->bootp_hook_path();
    if ($bootp_hook) {
        push @hooks, { library => $bootp_hook };
    } else {
        $callback->({ warning => ["libdhcp_bootp.so was not found, so BOOTP-only clients will not be answered. Install the Kea hooks package to serve them."] });
    }

    $intent->{'hooks-libraries'} = \@hooks if @hooks;

    return $intent;
}

sub kea_build_dhcp6_intent
{
    my ($backend, $activenics) = @_;

    my @interfaces = grep { $_ ne '!remote!' && $_ !~ /!remote!/ } sort keys %$activenics;
    @interfaces = ('*') unless @interfaces;

    my $nettab = xCAT::Table->new("networks");
    return { error => "Unable to open networks table, please run makenetworks" } unless $nettab;

    my @vnets = $nettab->getAllAttribs('net', 'mgtifname', 'mask', 'dynamicrange', 'nameservers', 'ddnsdomain', 'domain', 'dhcpserver');
    my @subnets;
    my $id = 10001;
    foreach my $entry (@vnets) {
        next unless $entry->{net} && $entry->{net} =~ /:/;
        my $interface = $entry->{mgtifname} || '*';
        my $remote = 0;
        if ($interface =~ /!remote!\S*/) {
            $remote = 1;
            $interface =~ s/!remote!\s*(.*)$/$1/;
            next if %$activenics && !$activenics->{'!remote!'};
        } elsif (%$activenics && !$activenics->{$interface} && $interfaces[0] ne '*') {
            next;
        }

        my $subnet = kea_subnet6_intent($entry, $interface, $remote, $id);
        return $subnet if $subnet->{error};
        push @subnets, $subnet;
        $id++;
    }
    $nettab->close;

    my @subnet_classes;
    foreach my $subnet (@subnets) {
        push @subnet_classes, @{ delete $subnet->{client_classes} || [] };
    }

    my $intent = {
        interfaces           => \@interfaces,
        preferred_lifetime   => kea_dhcp_lease_time(),
        valid_lifetime       => kea_dhcp_lease_time(),
        subnets              => \@subnets,
    };
    $intent->{'client-classes'} = \@subnet_classes if @subnet_classes;

    # As for DHCPv4: the socket is how a reload is confirmed, so it is not
    # conditional on the Control Agent.
    $intent->{'control-socket'} = {
        'socket-type' => 'unix',
        'socket-name' => $backend->control_socket_path('kea6-ctrl-socket'),
    };

    if (kea_control_agent_enabled()) {
        my $hook = $backend->host_cmds_hook_path();
        if ($hook) {
            $intent->{'hooks-libraries'} = [ { library => $hook } ];
        }
    }

    return $intent;
}

sub kea_subnet6_intent
{
    my ( $entry, $interface, $remote, $id ) = @_;

    my $net = $entry->{net};
    # getIPv6PrefixLength reads the prefix from the net value or from the mask
    # column, in either the "64" or the "/64" spelling the networks table uses.
    my $prefix = xCAT::NetworkUtils->getIPv6PrefixLength($net, $entry->{mask});
    unless (defined $prefix) {
        return { error => "IPv6 network $net must include a prefix length for Kea DHCPv6." };
    }
    $net = "$net/$prefix" unless $net =~ m{/\d+$};

    my $domain = $entry->{domain} || $site_domain;
    my @option_data;
    if ($domain) {
        push @option_data, { name => 'domain-search', data => $domain };
    }
    my $nameservers = dhcp6_resolvers_for_network(
        $net,
        $entry->{nameservers} || $sitenameservers
    );
    if ($nameservers) {
        push @option_data, { name => 'dns-servers', data => $nameservers };
    }

    my $dynamicrange = $entry->{dynamicrange};
    if ( $dynamicrange && $entry->{dhcpserver} && xCAT::NetworkUtils->thishostisnot( $entry->{dhcpserver} ) ) {
        $dynamicrange = undef;
    }

    my %subnet = (
        id           => $id,
        subnet       => $net,
        dynamicrange => $dynamicrange,
        option_data  => \@option_data,
    );
    $subnet{interface} = $interface unless $remote || $interface eq '*';

    # A client with no reservation is answered from the pool above, and option 59 is written only
    # inside a reservation, so without these classes it is told an address and nothing to boot.
    # That is what stops discovery: the node must boot Genesis before xCAT can know its DUID.
    my @classes = @{ kea_boot_client_classes6( $net, $id ) };
    if (@classes) {
        $subnet{client_classes}            = \@classes;
        $subnet{additional_client_classes} = [ map { $_->{name} } @classes ];
    }

    return \%subnet;
}

sub kea_ipv6_nameservers
{
    my ( $network, $nameservers ) = @_;
    return unless $nameservers;

    my $peer = $network || '';
    $peer =~ s{/.*$}{};
    my ( @resolved, %seen );
    foreach my $server (split /,/, $nameservers) {
        $server =~ s/^\s+|\s+$//g;
        next unless length($server);

        my $ip = xCAT::NetworkUtils->ipv6_server_for_node($peer, $server);
        next unless $ip
          && $ip =~ /:/
          && xCAT::NetworkUtils->isValidIp($ip)
          && !$seen{$ip}++;
        push @resolved, $ip;
    }

    return @resolved ? join(', ', @resolved) : undef;
}

#-------------------------------------------------------------------------------

=head3 dhcp6_resolvers_for_network

    Descriptions:
        The DNS servers to advertise on one IPv6 network.
    Arguments:
        $network     - the networks table net value, with or without a prefix length
        $nameservers - the networks or site nameservers value
    Returns:
        A comma separated list of IPv6 addresses, or undef when none is available.
    Comments:
        site.nameservers holds IPv4 addresses on a normal cluster, so an IPv6-only node was
        given no resolver at all. The management node answers DNS on the provisioning
        network, which is the address <xcatmaster> names for IPv4. Returns undef rather than
        a guess when the management node has no address on the network: a resolver that
        never answers costs the node its own DNS timeout.

=cut

#-------------------------------------------------------------------------------
sub dhcp6_resolvers_for_network
{
    my ( $network, $nameservers ) = @_;

    my $resolved = kea_ipv6_nameservers( $network, $nameservers );
    return $resolved if defined($resolved) && length($resolved);

    my $peer = defined($network) ? $network : '';
    $peer =~ s{/.*$}{};
    return unless length($peer);

    my $fallback = xCAT::NetworkUtils->ipv6_server_for_node( $peer, '<xcatmaster>' );
    return unless $fallback && $fallback =~ /:/;
    return $fallback;
}

#-------------------------------------------------------------------------------

=head3 isc_dhcp6_nameserver_statement

    Descriptions:
        The ISC dhcpd statement that gives an IPv6 node its resolver.
    Arguments:
        $network     - the networks table net value
        $nameservers - the networks or site nameservers value
    Returns:
        One dhcpd statement, or undef when no resolver is available.
    Comments:
        RFC 3646 names the option dhcp6.name-servers. addnet6 wrote "nameservers <list>;",
        which dhcpd does not accept, and dhcpd refuses the whole file on an unknown
        statement.

=cut

#-------------------------------------------------------------------------------
sub isc_dhcp6_nameserver_statement
{
    my ( $network, $nameservers ) = @_;

    my $resolvers = dhcp6_resolvers_for_network( $network, $nameservers );
    return unless defined($resolvers) && length($resolvers);
    return "option dhcp6.name-servers $resolvers;";
}

sub kea_resolve_ddns_target
{
    my ($target) = @_;
    return unless $target && $target ne '<xcatmaster>';

    my $ip = xCAT::NetworkUtils->isValidIp($target)
      ? $target
      : getipaddr($target);
    return $ip && xCAT::NetworkUtils->isValidIp($ip) ? $ip : undef;
}

sub kea_ddns_update_target
{
    my ( $network, $nameservers ) = @_;

    my @servers = grep { length($_) }
      map {
        my $server = $_;
        $server =~ s/^\s+|\s+$//g;
        $server;
      } split /,/, ( $nameservers || '' );
    return unless @servers;

    return kea_resolve_ddns_target($servers[0])
      unless $servers[0] eq '<xcatmaster>';

    if (xCAT::Utils->isServiceNode()) {
        my $fallback = kea_resolve_ddns_target($servers[1]);
        return $fallback if $fallback;

        my @masters = xCAT::TableUtils->get_site_attribute('master');
        return unless $masters[0];
        return kea_resolve_ddns_target($masters[0]);
    }

    my $peer = $network || '';
    $peer =~ s{/.*$}{};
    if ($peer =~ /:/) {
        my $target = xCAT::NetworkUtils->ipv6_server_for_node(
            $peer, '<xcatmaster>'
        );
        return kea_resolve_ddns_target($target);
    }

    my @myipd = xCAT::NetworkUtils->my_ip_facing($peer);
    return $myipd[0] ? undef : kea_resolve_ddns_target($myipd[1]);
}

sub kea_build_ddns_intent
{
    return unless kea_ddns_enabled();

    my $nettab = xCAT::Table->new("networks");
    return { error => "Unable to open networks table, please run makenetworks" } unless $nettab;

    my @vnets = $nettab->getAllAttribs('net', 'mask', 'nameservers', 'ddnsdomain', 'domain');
    $nettab->close;

    # xcatconfig sets site.dnshandler=ddns on every new installation, and only makedns -n writes
    # the key material.
    my ( $key_algorithm, $key_secret, $key_error ) = kea_ddns_key();
    return { error => $key_error } if $key_error;
    return { warning => "No DDNS key material exists yet. DNS updates stay off until makedns -n runs." } unless $key_secret;

    my @tsig_keys = (
        {
            name      => 'xcat_key',
            algorithm => $key_algorithm,
            secret    => $key_secret,
        }
    );

    my ( %forward_seen, %reverse_seen, @forward, @reverse );
    foreach my $entry (@vnets) {
        my $dns = kea_ddns_update_target(
            $entry->{net},
            $entry->{nameservers} || $sitenameservers || ''
        );
        next unless $dns;

        my $domain = $entry->{ddnsdomain} || $entry->{domain} || $site_domain;
        if ($domain) {
            $domain .= '.' unless $domain =~ /\.$/;
            if (!$forward_seen{$domain}++) {
                push @forward, kea_ddns_domain($domain, $dns);
            }
        }

        foreach my $zone (getzonesfornet($entry->{net}, $entry->{mask})) {
            $zone .= '.' unless $zone =~ /\.$/;
            if (!$reverse_seen{$zone}++) {
                push @reverse, kea_ddns_domain($zone, $dns);
            }
        }
    }

    return {
        'tsig-keys'     => \@tsig_keys,
        forward_domains => \@forward,
        reverse_domains => \@reverse,
    };
}

sub kea_ddns_domain
{
    my ( $name, $server ) = @_;

    return {
        name          => $name,
        'key-name'    => 'xcat_key',
        'dns-servers' => [
            {
                'ip-address' => $server,
                port         => 53,
            }
        ],
    };
}

sub kea_dhcp_ddns_section
{
    return {
        'enable-updates'       => JSON::true,
        'server-ip'            => '127.0.0.1',
        'server-port'          => 53001,
        'ncr-protocol'         => 'UDP',
        'ncr-format'           => 'JSON',
    };
}

sub kea_apply_ddns_intent
{
    my ( $ddns_intent, $intent4, $intent6, $using_dhcp6 ) = @_;

    return ( 0, undef ) unless $ddns_intent;
    return ( 0, $ddns_intent->{warning} ) if $ddns_intent->{warning};

    my $dhcp_ddns = kea_dhcp_ddns_section();
    $intent4->{'dhcp-ddns'} = $dhcp_ddns;
    kea_apply_ddns_behavior($intent4);
    if ($using_dhcp6) {
        $intent6->{'dhcp-ddns'} = $dhcp_ddns;
        kea_apply_ddns_behavior($intent6);
    }
    return ( 1, undef );
}

#--------------------------------------------------------------------------------

=head3   kea_add_ddns_to_loaded

    Descriptions:
        Add the D2 connection to the loaded Kea configurations and write the D2
        and Control Agent configurations.  makedhcp -a uses this when makedns -n
        wrote the DDNS key after makedhcp -n.
    Arguments:
        $backend, $ddns_intent, $intent4, $loaded4, $intent6, $loaded6, $using_dhcp6
    Returns:
        {} on success, { error => $message } on failure

=cut

#--------------------------------------------------------------------------------
sub kea_add_ddns_to_loaded
{
    my ( $backend, $ddns_intent, $intent4, $loaded4, $intent6, $loaded6, $using_dhcp6 ) = @_;

    my @fields = qw/dhcp-ddns ddns-send-updates ddns-override-no-update ddns-override-client-update ddns-qualifying-suffix ddns-update-on-renew/;
    foreach my $field (@fields) {
        $loaded4->{Dhcp4}{$field} = $intent4->{$field} if exists $intent4->{$field};
        $loaded6->{Dhcp6}{$field} = $intent6->{$field} if $loaded6 && exists $intent6->{$field};
    }

    my $result = $backend->write_ddns_config($ddns_intent, backup_existing => 1);
    return $result if $result->{error};

    if (kea_control_agent_enabled()) {
        $result = $backend->write_ctrl_agent_config({ dhcp6 => $using_dhcp6, ddns => 1 });
        return $result if $result->{error};
    }
    return {};
}

sub kea_apply_ddns_behavior
{
    my ($intent) = @_;

    $intent->{'ddns-send-updates'} = JSON::true;
    $intent->{'ddns-override-no-update'} = JSON::true;
    $intent->{'ddns-override-client-update'} = JSON::true;
    $intent->{'ddns-qualifying-suffix'} = $site_domain ? "$site_domain." : 'xcat.local.';
    $intent->{'ddns-update-on-renew'} = JSON::true;
}

sub dhcpd_sysconfig_uses_interface_key
{
    my $os = shift || "";
    my ( $os_family, $os_major, $os_minor ) = xCAT::SvrUtils::parseosver($os);
    if (!$os_family || !defined $os_major || !length $os_major) {
        return 0;
    }

    my $os_version = $os_major;
    if (defined $os_minor && length $os_minor) {
        $os_version .= ".$os_minor";
    }

    # Leap 42 declares ID=opensuse, Leap 15 declares ID=opensuse-leap.
    if (   $os_family =~ /(sles|opensuse|leap)/i
        && xCAT::Utils->version_cmp( $os_version, '11' ) >= 0) {
        return 1;
    }
    if (   $os_family =~ /rhels?/i
        && xCAT::Utils->version_cmp( $os_version, '7' ) >= 0) {
        return 1;
    }
    return 0;
}

# The isc-dhcp-server revision at which the daemon stopped being launched with
# $INTERFACES and started with $INTERFACESv4 / $INTERFACESv6. Not an upstream
# ISC boundary: 20.04 and 22.04 both ship 4.4.1 and differ only in the Debian
# revision, so the whole package version has to be compared.
our $ISC_DHCP_SPLIT_INTERFACES_VERSION = "4.4.1-2.3";

# Compare two isc-dhcp-server package versions. Not a general dpkg comparator:
# it orders the digit runs in the upstream version and then in the Debian
# revision, which is enough for every version isc-dhcp-server has shipped, and
# needs no dpkg on the machine.
sub _isc_dhcp_version_cmp
{
    my ($left, $right) = @_;

    my @sides;
    foreach my $version ($left, $right) {
        $version =~ s/^\d+://;    # epoch plays no part here
        my ($upstream, $revision) = ($version, "");
        if ($version =~ /^(.*)-([^-]*)$/) {
            ($upstream, $revision) = ($1, $2);
        }
        push @sides, [ [ $upstream =~ /(\d+)/g ], [ $revision =~ /(\d+)/g ] ];
    }

    foreach my $part (0, 1) {
        my @l = @{ $sides[0][$part] };
        my @r = @{ $sides[1][$part] };
        while (@l or @r) {
            my $lv = @l ? shift(@l) : 0;
            my $rv = @r ? shift(@r) : 0;
            return $lv <=> $rv if ($lv != $rv);
        }
    }

    return 0;
}

# The version of isc-dhcp-server this machine has installed, or undef when that
# cannot be established.
sub isc_dhcp_installed_version
{
    my $version = `dpkg-query -W -f='\${Version}' isc-dhcp-server 2>/dev/null`;
    return unless (defined($version));
    $version =~ s/\s+//g;
    return unless (length($version) && $version =~ /\d/);
    return $version;
}

# Which variables /etc/default/isc-dhcp-server has to carry for dhcpd to be
# started on the interfaces xCAT is serving. The systemd unit expands exactly one
# of them onto the command line: $INTERFACES up to 20.04, $INTERFACESv4 from
# 22.04, and $INTERFACESv6 for the v6 unit.
#
# The sysvinit script copies INTERFACES into INTERFACESv4, but nothing on a
# systemd host runs it, so that bridge cannot be relied on.
sub debian_sysconfig_interface_keys
{
    # The caller establishes the version, so what is passed here is the whole
    # input: undefined means "could not be established", never "go and look at
    # this machine". The result is then the same anywhere, which makes it
    # testable.
    my $version = shift;

    # With no version to go on, write both spellings: an unset variable leaves
    # dhcpd binding every interface, which is far worse than one no daemon reads.
    unless (defined($version) && length($version) && $version =~ /\d/) {
        return ("INTERFACESv4", "INTERFACESv6", "INTERFACES");
    }

    if (_isc_dhcp_version_cmp($version, $ISC_DHCP_SPLIT_INTERFACES_VERSION) >= 0) {
        return ("INTERFACESv4", "INTERFACESv6");
    }

    return ("INTERFACES");
}

# Rewrite the daemon's default file so it names the interfaces xCAT is serving;
# returns the new contents for the caller to write out.
sub _sysconfig_interfaces_content
{
    my ($content, $keys, $nics) = @_;
    $content = "" unless defined($content);
    $keys = [$keys] unless (ref($keys) eq 'ARRAY');

    my $iflist = "";
    foreach my $nic (@{$nics}) {
        next if ($nic =~ /!remote!/);
        $iflist .= " $nic";
    }
    $iflist =~ s/^ //;

    foreach my $key (@{$keys}) {
        my $ifarg = "$key=\"$iflist\"\n";
        my $out   = "";
        my $found = 0;

        foreach my $line (split /^/, $content) {

            # Anchor on the assignment: INTERFACES is a prefix of INTERFACESv4
            # and INTERFACESv6, and an unanchored match overwrites those.
            if ($line =~ m/^\s*\Q$key\E\s*=/) {

                # An earlier xCAT release could leave several assignments
                # behind. Keep the first, drop the rest.
                next if ($found);
                $found = 1;
                $out .= $ifarg;
            } else {
                $out .= $line;
            }
        }
        $out .= $ifarg unless ($found);
        $content = $out;
    }

    return $content;
}

sub kea_ddns_enabled
{
    return defined($::XCATSITEVALS{dnshandler}) && $::XCATSITEVALS{dnshandler} =~ /ddns/ ? 1 : 0;
}

sub kea_ddns_key
{
    my $settings = xCAT::DHCP::OmapiPolicy->settings();
    return (undef, undef, $settings->{error}) if $settings->{error};

    if (open(my $fh, '<', $kea_ddns_key_path)) {
        local $/;
        my $contents = <$fh>;
        close($fh);
        my ($algorithm) = $contents =~ /algorithm\s+([A-Za-z0-9-]+)\s*;/;
        my ($secret)    = $contents =~ /secret\s+"([^"]+)"/;
        $algorithm ||= 'HMAC-SHA256';
        $algorithm = uc($algorithm);
        if ($settings->{fips_mode} && $algorithm eq 'HMAC-MD5') {
            return (undef, undef, 'The DDNS key uses HMAC-MD5 in FIPS mode. Run makedns -n to regenerate it.');
        }
        $algorithm =~ s/^HMAC-/HMAC-/;
        return ($algorithm, $secret) if $secret;
    }

    my $passtab = xCAT::Table->new('passwd');
    my $pent = $passtab ? $passtab->getAttribs({ key => 'omapi', username => $settings->{key_name} }, ['password']) : undef;
    return (uc($settings->{algorithm}), $pent->{password}) if $pent && $pent->{password};
    return;
}

sub kea_ipv4_routes
{
    my @vnets = @_;
    my @routes;

    push @routes, local_ipv4_routes();

    foreach (@vnets) {
        my $n  = $_->{net};
        my $if = $_->{mgtifname};
        my $nm = $_->{mask};
        if ($if =~ /!remote!/ and $n !~ /:/) {
            push @routes, [ $n, $if, $nm, '' ];
        }
    }

    return @routes;
}

sub local_ipv4_routes
{
    my @routes;

    my $ipcmd = kea_command_path('ip');
    if ($ipcmd) {
        my @route_output = split /\n/, `$ipcmd -4 route show 2>/dev/null`;
        foreach my $line (@route_output) {
            if ($line =~ /^default\b/ && $line =~ /\bdev\s+(\S+)/) {
                push @routes, [ '0.0.0.0', $1, '0.0.0.0', 'G' ];
                next;
            }
            next unless $line =~ /^(\d+(?:\.\d+){3})\/(\d+)\b.*\bdev\s+(\S+)/;
            push @routes, [ $1, $3, xCAT::NetworkUtils::formatNetmask( $2, 1, 0 ), '' ];
        }
    } else {
        my $netstat = kea_command_path('netstat');
        if ($netstat) {
            my @nsrnoutput = split /\n/, `$netstat -rn 2>/dev/null`;
            splice @nsrnoutput, 0, 2;
            foreach (@nsrnoutput) {
                my @parts = split /\s+/;
                next unless $parts[0] && $parts[2] && $parts[7];
                push @routes, [ $parts[0], $parts[7], $parts[2], $parts[3] ];
            }
        }
    }

    return @routes;
}

sub kea_command_path
{
    my ($command) = @_;
    return xCAT::CommandUtils::find_executable($command);
}

sub kea_subnet4_intent
{
    my ( $nettab, $net, $mask, $interface, $remote, $id, $httpport ) = @_;
    my $portsuffix = httpport_suffix($httpport);

    my @myipd = xCAT::NetworkUtils->my_ip_facing($net);
    my $myip;
    unless ($myipd[0]) { $myip = $myipd[1]; }

    my ($ent) = $nettab->getAttribs(
        { net => $net, mask => $mask },
        qw(tftpserver nameservers ntpservers logservers gateway dynamicrange dhcpserver domain mtu)
    );

    my $ntpservers = $ent && $ent->{ntpservers} ? $ent->{ntpservers} : $sitentpservers;
    my $logservers = $ent && $ent->{logservers} ? $ent->{logservers} : $sitelogservers;
    my $domain     = $ent && $ent->{domain}     ? $ent->{domain}     : $site_domain;
    return { error => "No domain defined for $net entry in networks table, and no domain defined in site table." } unless $domain;

    my $nameservers;
    if ($ent and $ent->{nameservers}) {
        $nameservers = $ent->{nameservers};
    } elsif ($sitenameservers) {
        $nameservers = $sitenameservers;
    }
    $nameservers =~ s/<xcatmaster>/$myip/g if $nameservers;

    if (!$ntpservers || ($ntpservers eq '<xcatmaster>')) {
        $ntpservers = $myip;
    }

    $nameservers = putmyselffirst($nameservers) if $nameservers;
    $ntpservers  = putmyselffirst($ntpservers)  if $ntpservers;
    $logservers  = putmyselffirst($logservers)  if $logservers;

    my $tftp = $ent && $ent->{tftpserver} ? $ent->{tftpserver} : undef;
    if (!$tftp || ($tftp eq '<xcatmaster>')) {
        $tftp = $myip;
    }

    my $gateway = $ent && $ent->{gateway} ? $ent->{gateway} : undef;
    if ($gateway && $gateway eq '<xcatmaster>') {
        $gateway = xCAT::NetworkUtils->ip_forwarding_enabled() ? $myip : '';
    }
    if ( $gateway && !xCAT::NetworkUtils::isInSameSubnet( $gateway, $net, $mask, 0 ) ) {
        return { error => "Specified gateway $gateway is not valid for $net/$mask, must be on same network" };
    }

    my @option_data;
    push @option_data, { name => 'routers', data => $gateway } if $gateway;
    push @option_data, { name => 'log-servers', data => $logservers || $myip } if $logservers || $myip;
    push @option_data, { name => 'ntp-servers', data => $ntpservers } if $ntpservers;
    if ($nameservers) {
        push @option_data, { name => 'domain-name', data => $domain };
        push @option_data, { name => 'domain-name-servers', data => $nameservers };
    }
    push @option_data, { name => 'interface-mtu', data => $ent->{mtu} } if $ent && $ent->{mtu};
    push @option_data, { name => 'cumulus-provision-url', data => "http://$tftp$portsuffix/install/postscripts/cumulusztp" } if $tftp;

    my $domainstring = join(', ', map { $_ eq $domain ? $_ : $_ } grep { $_ } @alldomains);
    push @option_data, { name => 'domain-search', data => $domainstring } if $domainstring;

    my $prefix = xCAT::NetworkUtils::formatNetmask( $mask, 0, 1 );
    my $dynamicrange = $ent ? $ent->{dynamicrange} : undef;
    if ( $dynamicrange && $ent->{dhcpserver} && xCAT::NetworkUtils->thishostisnot( $ent->{dhcpserver} ) ) {
        $dynamicrange = undef;
    }

    my $opal_class = kea_opal_client_class($net, $prefix, $tftp, $httpport);
    my $xnba_classes = [];
    if ($dynamicrange) {
        $xnba_classes = xCAT::DHCP::BootPolicy->kea_xnba_network_classes(
            net         => $net,
            prefix      => $prefix,
            next_server => $tftp,
            httpport    => $httpport,
            kea_ipxe_loader_flags(),
        );
    }
    my %subnet = (
        id            => $id,
        subnet        => "$net/$prefix",
        dynamicrange  => $dynamicrange,
        option_data   => \@option_data,
        next_server   => $tftp,
    );
    $subnet{interface} = $interface unless $remote;
    my @client_classes = @$xnba_classes;
    push @client_classes, $opal_class if $opal_class;
    push @client_classes, @{
        xCAT::DHCP::BootPolicy->kea_httpboot_network_classes(
            net            => $net,
            prefix         => $prefix,
            next_server    => $tftp,
            httpport       => $httpport,
            tftpdir        => $tftpdir,
            loader_present => sub { -e $_[0] },
        )
      };
    push @client_classes, @{
        xCAT::DHCP::BootPolicy->kea_s390x_network_classes(
            net    => $net,
            prefix => $prefix,
        )
      };
    push @client_classes, @{
        xCAT::DHCP::BootPolicy->kea_onie_network_classes(
            net         => $net,
            prefix      => $prefix,
            next_server => $tftp,
            httpport    => $httpport,
        )
      };
    if (@client_classes) {
        $subnet{additional_client_classes} = [ map { $_->{name} } @client_classes ];
        $subnet{client_classes} = \@client_classes;
    }

    return \%subnet;
}

sub kea_opal_client_class
{
    my ( $net, $prefix, $tftp, $httpport ) = @_;
    my $portsuffix = httpport_suffix($httpport);

    return unless $net && defined($prefix) && $tftp;

    my $class_name = "xcat-opal-v3-$net-$prefix";
    $class_name =~ s/[^A-Za-z0-9_.-]/_/g;

    return {
        name            => $class_name,
        test            => 'option[93].hex == 0x000e',
        additional_only => JSON::true,
        'option-data'   => [
            {
                name => 'conf-file',
                data => "http://$tftp$portsuffix/tftpboot/pxelinux.cfg/p/" . $net . "_" . $prefix,
            },
        ],
    };
}

sub kea_expand_request_nodes
{
    my ( $req, $opt ) = @_;

    my @nodes;
    if ($req->{node}) {
        my $typehash = xCAT::DBobjUtils->getnodetype(\@{ $req->{node} });
        foreach my $node (@{ $req->{node} }) {
            my $ntype = $$typehash{$node};
            if ($ntype =~ /^(cec|frame)$/) {
                my $children = xCAT::DBobjUtils->getchildren($node);
                push @nodes, @$children;
            } else {
                push @nodes, $node;
            }
        }
        return \@nodes;
    }

    return unless $opt->{a};
    if ($opt->{d}) {
        my $nodelist = xCAT::Table->new('nodelist');
        my @entries  = ($nodelist->getAllNodeAttribs([qw(node)]));
        my @nodeentries = map { $_->{node} } @entries;
        my $typehash = xCAT::DBobjUtils->getnodetype(\@nodeentries);
        foreach (@entries) {
            my $ntype = $$typehash{ $_->{node} };
            push @nodes, $_->{node} unless $ntype =~ /^(cec|frame)$/;
        }
    } else {
        my $mactab = xCAT::Table->new('mac');
        my @entries = $mactab ? ($mactab->getAllNodeAttribs([qw(mac)])) : ();
        foreach (@entries) {
            push @nodes, $_->{node};
        }
    }

    return \@nodes;
}

sub _kea_ipoib_prune
{
    my ($backend, $config, $deleted) = @_;
    my %owners;
    for my $subnet (@{ $config->{Dhcp4} ? $config->{Dhcp4}{subnet4} || [] : [] }) {
        for my $host (@{ $subnet->{reservations} || [] }) {
            my $owner = $host->{'user-context'} || {};
            $owners{$owner->{'xcat-node'}} = 1 if ($owner->{'xcat-purpose'} || '') eq 'freebsd-ipoib';
        }
    }
    for my $owner (keys %owners) {
        next if _freebsd_ipoib_node_exists($owner);
        my $removed = $backend->delete_reservations($config, _kea_ipoib_owner($owner));
        push @$deleted, @$removed if $deleted;
    }
}

sub kea_build_node_reservations
{
    my ( $backend, $config, $nodes, $deleted, $accepted ) = @_;

    kea_prepare_reservation_ownership($nodes);

    my $nrtab    = xCAT::Table->new('noderes');
    my $chaintab = xCAT::Table->new('chain');
    my $nodetypetab = xCAT::Table->new('nodetype', -create => 0);
    my $iscsitab = xCAT::Table->new('iscsi', -create => 0);
    my $mactab = xCAT::Table->new('mac');

    $chainents = $chaintab ? $chaintab->getNodesAttribs($nodes, ['currstate']) : undef;
    $nrhash = $nrtab->getNodesAttribs($nodes, [ 'tftpserver', 'netboot', 'proxydhcp', 'xcatmaster', 'servicenode', 'tftpdir' ]);
    $nodetypeents = $nodetypetab ? $nodetypetab->getNodesAttribs($nodes, [qw(os provmethod arch)]) : undef;
    $iscsients = $iscsitab ? $iscsitab->getNodesAttribs($nodes, [qw(server target lun iname)]) : undef;
    $machash = $mactab ? $mactab->getNodesAttribs($nodes, ['mac']) : undef;

    my @reservations;
    foreach my $node (@$nodes) {
        my $node_reservations = kea_node_reservations($backend, $config, $node);
        my @boot;
        for my $entry (@$node_reservations) {
            my @conflicts = grep { (($_->{'user-context'} || {})->{'xcat-purpose'} || '') eq 'freebsd-ipoib' }
                ($config->{Dhcp4} ? @{ $backend->query_reservations($config, { 'ip-address' => $entry->{'ip-address'} }) } : (),
                 grep { ($_->{'ip-address'} || '') eq $entry->{'ip-address'} } @reservations);
            if (@conflicts) {
                $callback->({ error => ["$node: MAC reservation conflicts with an IPoIB host"], errorcode => [1] });
                next;
            }
            push @boot, $entry;
        }
        push @reservations, @boot;
        push @$accepted, $node if $accepted;
        my $ipoib;
        eval {
            my $entries = _freebsd_ipoib_reservations($node,
                $nodetypeents && $nodetypeents->{$node} ? $nodetypeents->{$node}[0] : undef);
            $ipoib = _kea_ipoib_reservations($backend, $config, $node, $entries, \@reservations);
        };
        if ($@) {
            $callback->({ error => ["$node: $@"], errorcode => [1] });
            next;
        }
        my $removed = $config->{Dhcp4}
            ? $backend->delete_reservations($config, _kea_ipoib_owner($node)) : [];
        my %updating = map {
            my ($subnet, $client) = @{$_}{qw(subnet-id client-id)};
            ("$subnet:$client" => 1)
        } @$ipoib;
        push @$deleted, grep {
            my ($subnet, $client) = @{$_}{qw(subnet-id client-id)};
            !$updating{"$subnet:$client"}
        } @$removed if $deleted;
        push @reservations, @$ipoib;
    }

    return \@reservations;
}

sub kea_build_node_reservations6
{
    my ( $backend, $config, $nodes ) = @_;

    kea_prepare_reservation_ownership($nodes);

    my $nrtab = xCAT::Table->new('noderes');
    my $mactab = xCAT::Table->new('mac');
    my $nodetypetab = xCAT::Table->new('nodetype', -create => 0);

    $nrhash = $nrtab ? $nrtab->getNodesAttribs($nodes, [ 'tftpserver', 'netboot', 'xcatmaster', 'servicenode', 'tftpdir' ]) : undef;
    $machash = $mactab ? $mactab->getNodesAttribs($nodes, ['mac']) : undef;
    $nodetypeents = $nodetypetab ? $nodetypetab->getNodesAttribs($nodes, ['arch']) : undef;
    $dhcp6duids = dhcp6_client_duids($nodes);
    $dhcp6httpport = dhcp6_site_http_port();

    my @reservations;
    foreach my $node (@$nodes) {
        push @reservations, @{ kea_node_reservations6($backend, $config, $node) };
    }

    return \@reservations;
}

#: The purposes of a per-node DHCPv6 client class, so a resync finds the classes of this node
#: set and leaves every other class alone.
my %KEA_NODE_CLASS_PURPOSES6 = ( boot6 => 1 );

#---
# =head3 kea_node_boot_classes6_for_nodes
# Descriptions: The per-node DHCPv6 client classes of every chainloading node in the range, two
#               for each: one for the firmware and one for the iPXE it loads. A node loaded
#               directly by its firmware has one client and keeps the boot file in its
#               reservation, so it gets no class here.
# Arguments: $nodes -- the node range
# Returns: an arrayref of class definitions
#---
sub kea_node_boot_classes6_for_nodes
{
    my ($nodes) = @_;

    my $nrtab = xCAT::Table->new('noderes');
    return [] unless $nrtab;
    my $nttab  = xCAT::Table->new( 'nodetype', -create => 0 );
    my $nrents = $nrtab->getNodesAttribs( $nodes,
        [ 'tftpserver', 'netboot', 'xcatmaster', 'servicenode', 'tftpdir' ] );
    my $ntents = $nttab ? $nttab->getNodesAttribs( $nodes, ['arch'] ) : undef;
    my $mactab = xCAT::Table->new( 'mac', -create => 0 );
    my $macents = $mactab ? $mactab->getNodesAttribs( $nodes, ['mac'] ) : undef;
    my $duids  = dhcp6_client_duids($nodes);

    my @classes;
    foreach my $node (@$nodes) {
        my $nrent = $nrents && $nrents->{$node} ? $nrents->{$node}->[0] : undef;
        next unless dhcp6_chainloads($nrent);

        # kea_node_reservations6 writes nothing for a node with no MAC, and the classes go with
        # the reservation. They match the DUID, so a node kept by its classes alone still boots
        # its own script and never sends the findme that discovery waits for.
        my $macent = $macents && $macents->{$node} ? $macents->{$node}->[0] : undef;
        next unless $macent && $macent->{mac};
        my $ntent = $ntents && $ntents->{$node} ? $ntents->{$node}->[0] : undef;

        # Both UUID orders, because either one can be the firmware: that depends on whether the
        # domain was given vpd.uuid or its byte-swap, and a domain that an earlier mkvm defined
        # keeps the byte-swap. The DUID-LL of the Genesis image is left out -- it is the booted operating
        # system and asks for no boot file.
        my @duids =
          map  { $_->{duid} }
          grep { $_->{duid} && ( $_->{client} || '' ) =~ /\A(?:firmware|ipxe)\z/ }
          @{ ( $duids->{$node} || {} )->{duids} || [] };
        next unless @duids;

        my $loader = dhcp6_bootfile_url_for_node( $node, $node, $nrent, $ntent, 'firmware' );
        my $script = dhcp6_bootfile_url_for_node( $node, $node, $nrent, $ntent, 'ipxe' );
        next unless defined($loader) && defined($script);

        foreach my $class (
            @{  xCAT::DHCP::BootPolicy->kea_node_boot_classes6(
                    node       => $node,
                    duids      => \@duids,
                    loader_url => $loader,
                    script_url => $script,
                )
            }
          )
        {
            $class->{'user-context'} = { 'xcat-node' => $node, 'xcat-purpose' => 'boot6' };
            push @classes, $class;
        }
    }

    return \@classes;
}

#---
# =head3 kea_remove_node_boot_classes6
# Descriptions: Take the per-node DHCPv6 boot classes of one node set out of the configuration,
#               so a resync or a makedhcp -d leaves nothing behind for a node that changed its
#               netboot method or went away.
# Arguments: $config -- the parsed Kea DHCPv6 configuration, $nodes -- the node range
# Returns: 1 when it removed a class
#---
sub kea_remove_node_boot_classes6
{
    my ( $config, $nodes ) = @_;

    return 0 unless $config && $config->{Dhcp6};
    my %wanted = map { $_ => 1 } @$nodes;
    my @kept;
    my $changed = 0;
    foreach my $class ( @{ $config->{Dhcp6}{'client-classes'} || [] } ) {
        my $context = $class->{'user-context'} || {};
        if (   $KEA_NODE_CLASS_PURPOSES6{ $context->{'xcat-purpose'} || '' }
            && $wanted{ $context->{'xcat-node'} || '' } )
        {
            $changed = 1;
            next;
        }
        push @kept, $class;
    }
    $config->{Dhcp6}{'client-classes'} = \@kept if $changed;

    return $changed;
}

#---
# =head3 kea_sync_node_boot_classes6
# Descriptions: Replace the per-node DHCPv6 boot classes of one node set. The new ones go first:
#               Kea takes an option from the first class that defines it, and the per-network
#               architecture classes define the same bootfile-url for every client of that
#               architecture.
# Arguments: $config -- the parsed Kea DHCPv6 configuration, $nodes -- the node range
# Returns: 1 when the configuration changed
#---
sub kea_sync_node_boot_classes6
{
    my ( $config, $nodes ) = @_;

    my $changed = kea_remove_node_boot_classes6( $config, $nodes );
    my $classes = kea_node_boot_classes6_for_nodes($nodes);
    if (@$classes) {
        $config->{Dhcp6} ||= {};
        $config->{Dhcp6}{'client-classes'} =
          [ @$classes, @{ $config->{Dhcp6}{'client-classes'} || [] } ];
        $changed = 1;
    }

    return $changed;
}

sub kea_prepare_reservation_ownership
{
    my ($nodes) = @_;

    $kea_disjoint_reservations = 0;
    $kea_local_dynamic_dhcp_owner = 0;
    %kea_effective_service_owners = ();
    %kea_local_server_cache = ();

    my @settings = xCAT::TableUtils->get_site_attribute('disjointdhcps');
    return unless defined($settings[0]) && $settings[0] eq '1';
    my @dhcp_servers = xCAT::ServiceNodeUtils->getSNList('dhcpserver');
    return unless @dhcp_servers;
    $kea_disjoint_reservations = 1;

    my $owners = xCAT::ServiceNodeUtils->getSNformattedhash($nodes, 'xcat', 'MN');
    if (ref($owners) eq 'HASH') {
        foreach my $owner (keys %$owners) {
            foreach my $node (@{ $owners->{$owner} || [] }) {
                push @{ $kea_effective_service_owners{$node} }, $owner;
            }
        }
    }

    my $nettab = xCAT::Table->new('networks');
    return unless $nettab;
    foreach my $entry ($nettab->getAllAttribs('net', 'mask', 'dynamicrange', 'dhcpserver')) {
        next unless $entry->{dynamicrange} && $entry->{dhcpserver};
        if (kea_server_list_is_local($entry->{dhcpserver})) {
            $kea_local_dynamic_dhcp_owner = 1;
            last;
        }
    }
    $nettab->close();
}

sub kea_server_list_is_local
{
    my ($servers) = @_;
    return 0 unless $servers;

    foreach my $server (split /,/, $servers) {
        $server =~ s/^\s+|\s+$//g;
        next unless length($server);
        if (!exists($kea_local_server_cache{$server})) {
            $kea_local_server_cache{$server} =
              xCAT::NetworkUtils->thishostisnot($server) ? 0 : 1;
        }
        return 1 if $kea_local_server_cache{$server};
    }

    return 0;
}

sub kea_reservation_is_local
{
    my ( $node, $ip ) = @_;
    return 1 unless $kea_disjoint_reservations;
    return 1 if $kea_local_dynamic_dhcp_owner;

    my $owners = $kea_effective_service_owners{$node};
    if ($owners && @$owners) {
        return 1 if kea_server_list_is_local(join(',', @$owners));
        return 0;
    }

    return 1;
}

sub kea_node_reservations
{
    my ( $backend, $config, $node ) = @_;

    my $nrent = $nrhash && $nrhash->{$node} ? $nrhash->{$node}->[0] : undef;
    my $chainent = $chainents && $chainents->{$node} ? $chainents->{$node}->[0] : undef;
    my $ntent = $nodetypeents && $nodetypeents->{$node} ? $nodetypeents->{$node}->[0] : undef;
    my $ient = $iscsients && $iscsients->{$node} ? $iscsients->{$node}->[0] : undef;
    my $macent = $machash && $machash->{$node} ? $machash->{$node}->[0] : undef;

    unless ($macent and $macent->{mac}) {
        $callback->({ warning => ["Unable to find mac address for $node"] });
        return [];
    }

    # Resolved on first use. next_server_for_node reports an unresolvable
    # tftpserver, and an IPv6-only node leaves this loop before it needs one.
    my ( $nxtsrv, $tftpserver, $next_server_resolved );
    my @reservations;
    my @macs = split(/\|/, $macent->{mac});
    foreach my $mace (@macs) {
        my ( $mac, $hname ) = split(/!/, $mace);
        $hname ||= $node;
        next unless $mac;
        # A NIC whose hostname is the *NOIP* sentinel intentionally has no IP
        # (e.g. secondary interfaces in the mac table). Skip it: there is no
        # address to reserve, and trying to resolve "*NOIP*" would otherwise be
        # treated as an unresolved reservation. This mirrors the ISC path.
        next if $hname eq '*NOIP*';

        # An IPv6-only node has no DHCPv4 reservation to write. Skip it before
        # the mac column is read: a DHCPv6 client is identified by DUID, so its
        # mac entry would be reported as an invalid address.
        next if xCAT::NetworkUtils->node_is_ipv6_only($hname);

        my $normalized_mac = kea_normalize_mac($mac);
        unless ($normalized_mac) {
            $callback->({ error => ["Invalid mac address $mac for $node"], errorcode => [1] });
            next;
        }
        $mac = $normalized_mac;

        unless ($next_server_resolved) {
            ( $nxtsrv, $tftpserver ) = next_server_for_node($node, $nrent, $ntent);
            $next_server_resolved = 1;
        }

        my $ip = getipaddr($hname, OnlyV4 => 1);
        unless ($ip) {
            $callback->({ warning => ["The hostname $hname of node $node could not be resolved."] });
            next;
        }
        next unless kea_reservation_is_local($node, $ip);

        if ( _reject_dynamic_node_ip( $node, $ip, 'IPv4', $callback ) ) {
            next;
        }

        my $subnet_id = $backend->subnet_id_for_ip($config, $ip);
        unless ($subnet_id) {
            $callback->({ warning => ["Unable to find a Kea subnet for $node ($ip), skipping DHCP reservation"] });
            next;
        }

        # The name goes in the "hostname" field, and kea_boot_for_node writes it
        # again as a host-name option. The field is the only one a client cannot
        # displace: Kea reads the lease name and the DDNS name from it, and with
        # the field absent it uses whatever the client advertised in option 12 --
        # so a node calling itself "ubuntu" takes the node's DNS record.
        #
        # The cost is that Kea 2.4 runs the field through ddns-qualifying-suffix
        # before it puts it in option 12, so the node is told "node01.cluster" and
        # not "node01" where ISC says the short name. That is the node's own name
        # either way. A name the client chose is not.
        my %reservation = (
            'subnet-id'  => $subnet_id,
            'hw-address' => $mac,
            hostname     => $hname,
            'ip-address' => $ip,
        );
        $reservation{'next-server'} = $nxtsrv if $nxtsrv && $nxtsrv !~ /\$\{/;

        my $boot = kea_boot_for_node($node, $nrent, $chainent, $ntent, $ient, $nxtsrv);
        next unless $boot;
        $reservation{'boot-file-name'} = $boot->{'boot-file-name'} if defined $boot->{'boot-file-name'};
        $reservation{'option-data'} = $boot->{'option-data'} if @{ $boot->{'option-data'} || [] };

        push @reservations, \%reservation;
    }

    return \@reservations;
}

sub kea_sync_node_client_classes
{
    my ( $config, $nodes ) = @_;

    my %rejected;
    my $generated = kea_node_client_classes_for_nodes($nodes, \%rejected);
    my @accepted = grep { !$rejected{$_} } @$nodes;
    my $changed = kea_remove_node_client_classes($config, \@accepted);

    # The remove above took this range's MACs out of the DROP class; these are
    # the ones it is to have from now on.
    if (@{ $generated->{noip} }) {
        kea_set_drop_client_class(
            $config,
            [ @{ kea_drop_client_class_macs($config) }, @{ $generated->{noip} } ]
        );
        $changed = 1;
    }

    # Same bookkeeping for the nodes that are to be handed no boot file.
    if (@{ $generated->{localboot} }) {
        kea_set_localboot_client_class(
            $config,
            [ @{ kea_localboot_client_class_macs($config) }, @{ $generated->{localboot} } ]
        );
        $changed = 1;
    }

    my $classes = $generated->{classes};
    if (@$classes) {
        $config->{Dhcp4} ||= {};
        my @existing = @{ $config->{Dhcp4}{'client-classes'} || [] };
        $config->{Dhcp4}{'client-classes'} = [ @$classes, @existing ];
        $changed = 1;
    }

    kea_apply_localboot_guard($config) if $changed;

    return $changed;
}

# Keep every class that names a boot file from matching a node that is to boot
# from its disk, and keep the class those nodes are named in ahead of them: Kea
# rejects a member() test naming a class not defined above it.
#
# This runs over the whole assembled config, so a class added later is guarded
# too. It is its own inverse: with no such node left, the class and the guard
# both go.
sub kea_apply_localboot_guard
{
    my ($config) = @_;

    return unless $config && $config->{Dhcp4};
    my $classes = $config->{Dhcp4}{'client-classes'} || [];
    my $name    = xCAT::DHCP::BootPolicy->kea_localboot_class_name();
    my $guard   = xCAT::DHCP::BootPolicy->kea_localboot_guard();

    my ($localboot) = grep { ( $_->{name} || '' ) eq $name } @$classes;
    my @rest = grep { ( $_->{name} || '' ) ne $name } @$classes;

    foreach my $class (@rest) {
        next unless defined $class->{test} and defined $class->{'boot-file-name'};

        # Take off the guard this sub put on last time before putting it back,
        # brackets and all, so regenerating does not wrap the test one layer
        # deeper every time.
        my $test = $class->{test};
        $test =~ s/^\((.*)\) and \Q$guard\E$/$1/s;

        $class->{test} = $localboot ? "($test) and $guard" : $test;
    }

    $config->{Dhcp4}{'client-classes'} = $localboot ? [ $localboot, @rest ] : \@rest;

    return;
}

sub kea_localboot_client_class_macs
{
    my ($config) = @_;

    my $name = xCAT::DHCP::BootPolicy->kea_localboot_class_name();
    foreach my $class ( @{ ( $config->{Dhcp4} || {} )->{'client-classes'} || [] } ) {
        next unless ( $class->{name} || '' ) eq $name;
        return ( $class->{'user-context'} || {} )->{'xcat-macs'} || [];
    }
    return [];
}

sub kea_set_localboot_client_class
{
    my ( $config, $macs ) = @_;

    $config->{Dhcp4} ||= {};
    my $name = xCAT::DHCP::BootPolicy->kea_localboot_class_name();
    my @classes = grep { ( $_->{name} || '' ) ne $name }
      @{ $config->{Dhcp4}{'client-classes'} || [] };
    my $localboot = xCAT::DHCP::BootPolicy->kea_localboot_client_class( macs => $macs );
    unshift @classes, $localboot if $localboot;
    $config->{Dhcp4}{'client-classes'} = \@classes;

    return;
}

sub kea_drop_client_class_macs
{
    my ($config) = @_;

    foreach my $class ( @{ ( $config->{Dhcp4} || {} )->{'client-classes'} || [] } ) {
        next unless ( $class->{name} || '' ) eq 'DROP';
        return ( $class->{'user-context'} || {} )->{'xcat-macs'} || [];
    }
    return [];
}

sub kea_set_drop_client_class
{
    my ( $config, $macs ) = @_;

    $config->{Dhcp4} ||= {};
    my @classes = grep { ( $_->{name} || '' ) ne 'DROP' }
      @{ $config->{Dhcp4}{'client-classes'} || [] };
    my $drop = xCAT::DHCP::BootPolicy->kea_drop_client_class( macs => $macs );
    push @classes, $drop if $drop;
    $config->{Dhcp4}{'client-classes'} = \@classes;

    return;
}

#: Every per-node class this plugin generates carries one of these, so a node
#: that changes netboot method loses the classes the old one wrote.
my %KEA_NODE_CLASS_PURPOSES = map { $_ => 1 } qw(
  xnba-second-stage
  freebsd-native-loader
  xnba-first-stage
  ipxe-boot
  pxe-vendor
  proxydhcp-deferral
  iscsi-initiator
);

sub kea_remove_node_client_classes
{
    my ( $config, $nodes ) = @_;

    return 0 unless $config && $config->{Dhcp4};
    my $classes = $config->{Dhcp4}{'client-classes'} || [];
    my %nodes = map { $_ => 1 } @$nodes;
    my @kept;
    my $changed = 0;

    foreach my $class (@$classes) {
        my $context = $class->{'user-context'} || {};
        if ( $KEA_NODE_CLASS_PURPOSES{ $context->{'xcat-purpose'} || '' } && $nodes{ $context->{'xcat-node'} || '' } ) {
            $changed = 1;
            next;
        }
        push @kept, $class;
    }

    $config->{Dhcp4}{'client-classes'} = \@kept if $changed;

    # A node's *NOIP* interfaces share one DROP class with the rest of the
    # cluster, so removing them means rewriting it rather than dropping it.
    my $macs = kea_drop_client_class_macs($config);
    my @kept_macs = grep { !$nodes{ $_->{node} || '' } } @$macs;
    if ( scalar(@kept_macs) != scalar(@$macs) ) {
        kea_set_drop_client_class( $config, \@kept_macs );
        $changed = 1;
    }

    # And out of the class of nodes that are to be handed no boot file, which is
    # shared the same way. A node just reinstalled leaves it here and is put back
    # by the sync that follows if it is still in state boot.
    my $lb_macs = kea_localboot_client_class_macs($config);
    my @kept_lb = grep { !$nodes{ $_->{node} || '' } } @$lb_macs;
    if ( scalar(@kept_lb) != scalar(@$lb_macs) ) {
        kea_set_localboot_client_class( $config, \@kept_lb );
        $changed = 1;
    }

    kea_apply_localboot_guard($config) if $changed;

    return $changed;
}

sub kea_node_client_classes_for_nodes
{
    my ($nodes, $rejected) = @_;

    kea_prepare_reservation_ownership($nodes);

    my $nrtab = xCAT::Table->new('noderes');
    my $mactab = xCAT::Table->new('mac');
    return { classes => [], noip => [], localboot => [] } unless $nrtab && $mactab;

    my $iscsitab = xCAT::Table->new('iscsi', -create => 0);
    my $chaintab = xCAT::Table->new('chain', -create => 0);
    my $nodetypetab = xCAT::Table->new('nodetype', -create => 0);
    my $nrents = $nrtab->getNodesAttribs($nodes, [ 'tftpserver', 'netboot', 'proxydhcp', 'xcatmaster', 'servicenode' ]);
    my $macents = $mactab->getNodesAttribs($nodes, ['mac']);
    my $ients = $iscsitab ? $iscsitab->getNodesAttribs($nodes, [qw(server target lun iname)]) : undef;
    my $chainents = $chaintab ? $chaintab->getNodesAttribs($nodes, ['currstate']) : undef;
    my $ntents = $nodetypetab ? $nodetypetab->getNodesAttribs($nodes, [qw(os provmethod arch)]) : undef;
    my $httpport = "80";
    my @hports = xCAT::TableUtils->get_site_attribute("httpport");
    if ($hports[0]) {
        $httpport = $hports[0];
    }

    my @xnba;
    my @pxe;
    my @iscsi;
    my @noip;
    my @proxydhcp;
    my @localboot;
    foreach my $node (@$nodes) {
        my $nrent = $nrents && $nrents->{$node} ? $nrents->{$node}->[0] : undef;
        my $netboot = $nrent ? $nrent->{netboot} : undef;

        # A node booting from disk, or waiting on the proxyDHCP daemon, is given
        # no loader and so no boot classes. ISC suppresses the same thing by
        # leaving the second-stage branches out of the node's host block.
        my $intent = kea_node_boot_intent(
            $nrent,
            $chainents && $chainents->{$node} ? $chainents->{$node}->[0] : undef,
            $ntents    && $ntents->{$node}    ? $ntents->{$node}->[0]    : undef,
        );

        my $macent = $macents && $macents->{$node} ? $macents->{$node}->[0] : undef;
        next unless $macent && $macent->{mac};

        my $ntent = $ntents && $ntents->{$node} ? $ntents->{$node}->[0] : undef;
        my $native = xCAT::DHCP::BootPolicy->freebsd_native_node($nrent, $ntent);
        my ( $nxtsrv, $next_server_resolved );

        my $ient = $ients && $ients->{$node} ? $ients->{$node}->[0] : undef;
        my $iname = ( $ient and $ient->{server} and $ient->{target} ) ? $ient->{iname} : undef;

        my $root_path;

        foreach my $mace (split(/\|/, $macent->{mac})) {
            my ( $mac, $hname ) = split(/!/, $mace);
            # An IPv6-only node gets no DHCPv4 class, not even the DROP class
            # a *NOIP* alias would otherwise produce. *NOIP* is a sentinel and
            # not a name, so the node's own name answers the family question.
            my $family_name =
              ( defined($hname) and $hname ne '*NOIP*' ) ? $hname : $node;
            next if xCAT::NetworkUtils->node_is_ipv6_only($family_name);
            next unless kea_reservation_is_local($node);
            $mac = kea_normalize_mac($mac);
            next unless $mac;
            unless ($next_server_resolved) {
                ( $nxtsrv ) = next_server_for_node($node, $nrent, $ntent);
                $next_server_resolved = 1;
                if ($native) {
                    $root_path = freebsd_native_root_path($node, $nxtsrv, $ient) if defined($nxtsrv);
                    unless (defined($root_path)) {
                        $rejected->{$node} = 1 if $rejected;
                        last;
                    }
                }
            }
            my %record = ( node => $node, mac => $mac );

            # Marked as having no address on purpose. ISC answers it with
            # "deny booting;"; the Kea equivalent is the DROP class, which the
            # caller merges with the rest of the cluster's.
            if ( defined($hname) and $hname eq '*NOIP*' ) {
                push @noip, {%record};
                next;
            }

            if ( $intent eq 'proxydhcp' ) {

                # Kea reads the reservation's empty boot file as unset, so the
                # MAC also goes into the class every boot-file class excludes.
                push @proxydhcp, {%record};
                push @localboot, {%record};
            } elsif ( $intent eq 'disk' ) {

                # No boot classes of its own, and an empty boot file in the
                # reservation -- but neither stops the shared classes from
                # naming one, so the MAC goes into the class they exclude. A
                # node that boots from an iSCSI target goes into it only for a
                # client that can attach the disk, and gets the loader of its
                # method on one that cannot.
                if ( $ient and $ient->{server} and $ient->{target} ) {
                    push @localboot, { %record, san => 1 };
                    push @xnba, { %record, netboot => $netboot, san_boot => 1 }
                      if $netboot and $netboot =~ /^(?:ipxe|xnba|pxe)$/;
                } else {
                    push @localboot, {%record};
                }
            } elsif ($netboot and ($netboot eq 'xnba' or $netboot eq 'ipxe') and $nxtsrv) {
                push @xnba, {
                    %record,
                    next_server => $nxtsrv,
                    httpport    => $httpport,
                    netboot     => $netboot,
                    freebsd_root_path => $root_path,
                    iscsi       => ( $ient and $ient->{server} and $ient->{target} ) ? 1 : 0,
                };
            } elsif ($netboot and $netboot eq 'pxe') {
                push @pxe, {%record};
            }

            if ( defined $iname ) {
                push @iscsi,
                  { %record, iname => $iname, root_path => kea_iscsi_root_path($ient) };
            }
        }
    }

    return {
        classes => [
            @{ xCAT::DHCP::BootPolicy->kea_xnba_node_classes(
                    nodes     => \@xnba,
                    xnba_kpxe => -f "$tftpdir/xcat/xnba.kpxe" ? 1 : 0,
                    xnba_efi  => -f "$tftpdir/xcat/xnba.efi"  ? 1 : 0,
                ) },
            @{ xCAT::DHCP::BootPolicy->kea_pxe_node_classes( nodes => \@pxe ) },
            @{ xCAT::DHCP::BootPolicy->kea_proxydhcp_node_classes( nodes => \@proxydhcp ) },
            @{ xCAT::DHCP::BootPolicy->kea_iscsi_node_classes( nodes => \@iscsi ) },
        ],
        noip      => \@noip,
        localboot => \@localboot,
    };
}

# What the node has been told to do next, as far as this reply is concerned.
#
# 'disk'      -- chain.currstate is boot or iscsiboot: leave it to start.
# 'proxydhcp' -- Windows install or winshell on UEFI, answered on 4011.
# 'netboot'   -- everything else, which is to be given a loader.
sub kea_node_boot_intent
{
    my ( $nrent, $chainent, $ntent ) = @_;

    my $currstate = ( $chainent && defined $chainent->{currstate} ) ? $chainent->{currstate} : '';
    return 'disk' if $currstate eq 'boot' or $currstate eq 'iscsiboot';

    my $douefi = ( $ntent and $ntent->{os} ) ? check_uefi_support($ntent) : 1;
    if ( ( $douefi == 2 and $currstate =~ /^install/ ) or $currstate =~ /^winshell/ ) {
        return 'proxydhcp' if proxydhcp($nrent);
    }

    return 'netboot';
}

sub kea_iscsi_root_path
{
    my ($ient) = @_;

    my $lun = defined( $ient->{lun} ) ? $ient->{lun} : 0;
    return 'iscsi:' . $ient->{server} . ':6:3260:' . $lun . ':' . $ient->{target};
}

sub normalize_mac
{
    my ($mac) = @_;

    return unless $mac;
    return unless $mac =~ /\A(?:[0-9a-fA-F]{2}(?:-[0-9a-fA-F]{2}){5,8}|[0-9a-fA-F]{2}(?::[0-9a-fA-F]{2}){5,8})\z/;
    $mac =~ tr/-/:/;
    return lc($mac);
}

sub kea_normalize_mac
{
    return normalize_mac(shift);
}

sub kea_node_reservations6
{
    my ( $backend, $config, $node ) = @_;

    my $nrent = $nrhash && $nrhash->{$node} ? $nrhash->{$node}->[0] : undef;
    my $macent = $machash && $machash->{$node} ? $machash->{$node}->[0] : undef;
    my $ntent = $nodetypeents && $nodetypeents->{$node} ? $nodetypeents->{$node}->[0] : undef;
    my $identity = $dhcp6duids && $dhcp6duids->{$node} ? $dhcp6duids->{$node} : {};

    unless ($macent and $macent->{mac}) {
        $callback->({ warning => ["Unable to find mac address for $node"] });
        return [];
    }

    my $duid = $identity->{duid};
    my $warned_order = 0;
    my $others_written = 0;
    my @reservations;
    foreach my $mace (split(/\|/, $macent->{mac})) {
        my ( $mac, $hname ) = split(/!/, $mace);
        $hname ||= $node;
        next unless $mac;
        # A NIC whose hostname is the *NOIP* sentinel intentionally has no IP
        # (e.g. secondary interfaces in the mac table). Skip it: there is no
        # address to reserve, and trying to resolve "*NOIP*" would otherwise be
        # treated as an unresolved reservation. This mirrors the ISC path.
        next if $hname eq '*NOIP*';
        my $normalized_mac = kea_normalize_mac($mac);
        unless ($normalized_mac) {
            $callback->({ error => ["Invalid mac address $mac for $node"], errorcode => [1] });
            next;
        }
        $mac = $normalized_mac;

        my $ip = getipaddr($hname, OnlyV6 => 1);
        next unless $ip;
        next unless kea_reservation_is_local($node, $ip);

        if ( _reject_dynamic_node_ip( $node, $ip, 'IPv6', $callback ) ) {
            next;
        }

        my $subnet_id = $backend->subnet_id_for_ip($config, $ip);
        unless ($subnet_id) {
            $callback->({ warning => ["Unable to find a Kea DHCPv6 subnet for $node ($ip), skipping DHCPv6 reservation"] });
            next;
        }
        if ( $identity->{error} ) {
            $callback->({ error => [ $identity->{error} ], errorcode => [1] });
            return [];
        }
        # Once for the node, not once for each of its NICs.
        if ( $identity->{warning} and not $warned_order ) {
            $warned_order = 1;
            $callback->({ node => [ { name => [$node], warning => [ $identity->{warning} ] } ] });
        }

        # One entry for each DHCPv6 client of the node, which for a chainloading method is two.
        # Only the first keeps the reserved address and the hostname: Kea refuses a second
        # reservation for one address, and _reservation_matches treats a shared hostname as the
        # same reservation, so upsert_reservations would replace one entry with the other. The
        # second client takes an address from the dynamic range and needs only its boot file.
        my @identities =
          $duid ? @{ $identity->{duids} || [ { duid => $duid, client => 'firmware' } ] }
                : ( { 'hw-address' => $mac, client => 'firmware' } );
        @identities = dhcp6_node_clients( \@identities, $nrent );
        # A client that holds no address is identified by a DUID of the node and not of the NIC,
        # so one entry answers it however many IPv6 NICs the node has. A second entry would put
        # the same identifier in the subnet twice.
        @identities = ( $identities[0] ) if $others_written;

        my $first = 1;
        foreach my $client (@identities) {
            # An entry without an address carries no hostname, so nothing else in it names the
            # node. The owner lets an update or a delete find it after the netboot method changed.
            my %reservation = ( 'subnet-id' => $subnet_id, 'user-context' => { 'xcat-node' => $node } );
            if ($first) {
                $reservation{hostname}       = $hname;
                $reservation{'ip-addresses'} = [$ip];
            }
            if ( $client->{duid} ) {
                $reservation{duid} = $client->{duid};
            } else {
                $reservation{'hw-address'} = $client->{'hw-address'};
            }
            # A chainloading node is answered by its two per-node client classes, not here.
            # Kea gives a reservation's option data precedence over a class's, so a boot file
            # written here would answer both boot stages with one URL -- and the DUID byte order
            # that the stage label is derived from is not the same on every platform.
            my $answered_by_class =
              dhcp6_chainloads($nrent)
              && ( $client->{client} || '' ) =~ /\A(?:firmware|ipxe)\z/;
            my $bootfile_url =
              $answered_by_class
              ? undef
              : dhcp6_bootfile_url_for_node( $node, $hname, $nrent, $ntent, $client->{client} );
            if ($bootfile_url) {
                $reservation{'option-data'} = [
                    {
                        name          => 'bootfile-url',
                        data          => $bootfile_url,
                        'always-send' => JSON::true,
                    },
                ];
            }

            # A client that needs no boot file and holds no address reserves nothing. A client
            # a class answers still gets an entry: its DUID is what an update or a delete of the
            # node finds the client by after the netboot method changed.
            next unless $first or $bootfile_url or $answered_by_class;
            $first = 0;
            push @reservations, \%reservation;
        }
        $others_written = 1;
    }

    return \@reservations;
}

sub dhcp6_bootfile_url_for_node
{
    my ( $node, $peer, $nrent, $ntent, $client ) = @_;

    $client ||= 'firmware';
    my $netboot = $nrent ? $nrent->{netboot} : undef;
    return unless $netboot
      && ($netboot eq 'grub2'
        || $netboot eq 'grub2-http'
        || $netboot eq 'grub2-tftp'
        || $netboot eq 'ipxe');

    my $server = dhcp6_boot_server_for_node($node, $peer, $nrent);
    return unless $server;

    my $uri_host = xCAT::NetworkUtils->format_uri_host($server);
    return unless $uri_host;

    my $boot_tftpdir = ( ( $nrent && $nrent->{tftpdir} ) || $tftpdir );

    if ($netboot eq 'ipxe') {
        my $policy = xCAT::DHCP::BootPolicy->x86_loader( method => 'ipxe' );

        # iPXE has already replaced the firmware, so what it asks for next is the boot script
        # of the node. The shim fetches ipxe.efi from the directory it came from, which iPXE
        # cannot do, so a chainloaded iPXE given the shim again stops at
        # "Failed to open ipxe.efi". The DHCPv4 path makes the same split with the iPXE
        # feature options of client class $node-uefi; over DHCPv6 the client is always UEFI.
        if ( $client eq 'ipxe' ) {
            my $port = defined($dhcp6httpport) ? $dhcp6httpport : dhcp6_site_http_port();
            return 'http://' . $uri_host . httpport_suffix($port)
              . "/tftpboot/$policy->{scripts}/nodes/$node.uefi";
        }

        # The firmware that solicits over DHCPv6 is UEFI, so the UEFI loader is the only one
        # such a client can ask for. xnba still gets no option 59.
        my $loader = $policy->{uefi};
        return unless $loader;

        # Naming a file the TFTP server does not have costs the client a timeout it cannot
        # diagnose, which is why the Kea client classes check the loader the same way. The node
        # is named rather than dropped in silence: the tftpdir of the node is not the site one,
        # so the reader cannot derive the path that was looked for.
        if ( my $missing = xCAT::DHCP::BootPolicy->dhcp6_missing_loader_warning(
                node => $node, tftpdir => $boot_tftpdir, loader => $loader ) )
        {
            # Once per node per makedhcp. A node with several IPv6 NICs reaches this for each of
            # them, and the same sentence repeated is noise that hides the rest of the output.
            $callback->({ node => [ { name => [$node], warning => [$missing] } ] })
              unless $dhcp6_loader_warned{$missing}++;
            return;
        }
        return "tftp://$uri_host/$loader";
    }

    # grub2_node_loader is the one place the boot file name of a grub2 node is chosen, so
    # an aarch64 node gets the .efi name its firmware requests over IPv6 as well as IPv4.
    my $loader = xCAT::DHCP::BootPolicy->grub2_node_loader(
        node    => $node,
        arch    => $ntent && $ntent->{arch},
        tftpdir => $boot_tftpdir,
    );
    return "tftp://$uri_host/boot/grub2/$loader";
}

sub dhcp6_boot_server_for_node
{
    my ( $node, $peer, $nrent ) = @_;

    my $configured_server;
    if ($nrent && $nrent->{tftpserver} && $nrent->{tftpserver} ne '<xcatmaster>') {
        $configured_server = $nrent->{tftpserver};
    } elsif ($nrent && $nrent->{xcatmaster} && $nrent->{xcatmaster} ne '<xcatmaster>') {
        $configured_server = $nrent->{xcatmaster};
    }

    my $configured_v6;
    if ($configured_server) {
        $configured_v6 = xCAT::NetworkUtils->ipv6_server_for_node(
            $peer, $configured_server
        );
    }

    my ( $facing_v6, $reason );
    unless ($configured_v6) {
        my @facing = xCAT::NetworkUtils->my_ip_facing_family($peer, 6);
        if ( @facing && !$facing[0] ) {
            $facing_v6 = $facing[1];
        } elsif ( @facing > 1 ) {
            $reason = $facing[1];
        }
    }

    my ( $server, $warning ) = xCAT::DHCP::BootPolicy->dhcp6_boot_server(
        configured    => $configured_server,
        configured_v6 => $configured_v6,
        facing_v6     => $facing_v6,
        reason        => $reason,
    );

    # A warning comes with a server when the configured one was substituted, so it is reported
    # before the server is returned. The reservation keeps its address and its identifier and
    # loses only the boot URL; an error would fail makedhcp for a node that boots over IPv4.
    $callback->({ node => [ { name => [$node], warning => [$warning] } ] }) if $warning;
    return $server;
}

sub dhcp6_uuid_is_placeholder
{
    my ($uuid) = @_;

    return 0 unless defined($uuid);
    $uuid =~ s/[^0-9a-fA-F]//g;
    return ( length($uuid) == 32 and $uuid =~ /\A0{32}\z/ ) ? 1 : 0;
}

sub dhcp6_uuid_looks_byte_swapped
{
    my ($uuid) = @_;

    return 0 unless defined($uuid);
    $uuid = lc($uuid);
    $uuid =~ s/[^0-9a-f]//g;
    return 0 unless length($uuid) == 32;
    # A swap of the first three fields moves the RFC 4122 version nibble from the first nibble of
    # the third field to the third one. Nothing else in the value moves, so a version that is only
    # valid in the swapped position is the one tell a single row carries.
    return 0 if substr( $uuid, 12, 1 ) =~ /\A[1-8]\z/;
    return substr( $uuid, 14, 1 ) =~ /\A[1-8]\z/ ? 1 : 0;
}

sub dhcp6_uuid_order_warning
{
    my ($uuid) = @_;

    return unless dhcp6_uuid_looks_byte_swapped($uuid);
    return 'vpd.uuid looks byte-swapped, so the DHCPv6 reservation may not match the client.'
      . ' Set vpd.uuid to the UUID that the node reports, or set the duid attribute.';
}

sub kea_duid_from_uuid
{
    my ( $uuid, $order ) = @_;

    return unless $uuid;
    # nodeimport writes the nil UUID to vpd.uuid for every PowerKVM node it creates, so one DUID
    # made from it would cover all of them and each reservation would replace the one before it.
    return if dhcp6_uuid_is_placeholder($uuid);
    $uuid =~ s/[^0-9a-fA-F]//g;
    return unless length($uuid) == 32;
    my @octets = unpack('(A2)16', lc($uuid));
    # SMBIOS 2.6 and later store the first three UUID fields little-endian, and EDK2 copies those bytes into its DUID.
    if ( defined($order) && $order eq 'firmware' ) {
        @octets = (
            reverse(@octets[0 .. 3]),
            reverse(@octets[4 .. 5]),
            reverse(@octets[6 .. 7]),
            @octets[8 .. 15],
        );
    }
    return '00:04:' . join(':', @octets);
}

#---
# =head3 kea_duid_ll_from_mac
# Descriptions: The RFC 3315 DUID-LL that a client builds from the address of its own interface:
#               type 0003, hardware type 0001 for Ethernet, then the MAC. SLOF sends this one, and
#               the grub2 ieee1275 network stack builds the same one from the same interface, so a
#               single reservation covers both stages of a ppc64le netboot.
# Arguments: $mac -- the mac attribute of the mac table
# Returns: the DUID, or undef when the value holds no usable address. The provisioning NIC is the
#          first entry, which is the interface that netboots.
#---
sub kea_duid_ll_from_mac
{
    my ($mac) = @_;

    return unless defined($mac) && length($mac);
    ( $mac ) = split( /\|/, $mac );
    ( $mac ) = split( /!/, $mac );
    $mac = kea_normalize_mac($mac);
    return unless $mac;
    return '00:03:00:01:' . $mac;
}

#: Whether the firmware of an architecture identifies itself by its link-layer address instead of
#: by a UUID. SLOF reports no UUID at all, so a DUID-UUID reservation can never match a ppc64le
#: node however the UUID is ordered. EDK2 and its AAVMF build, on x86_64 and on aarch64, send the
#: UUID.
sub dhcp6_firmware_duid_is_link_layer
{
    my ($arch) = @_;

    return ( defined($arch) && $arch =~ /\Appc/i ) ? 1 : 0;
}

sub dhcp6_client_duid
{
    my ( $setting, $uuid, $mac, $arch ) = @_;

    my $choice = lc( defined($setting) ? $setting : '' );
    $choice =~ s/^\s+|\s+$//g;
    # The third value is a warning about the stored vpd.uuid, and only the two orders read it.
    # The warning is reported only when no duid attribute is set. Setting one is the remedy it
    # asks for, so firmware and canonical must silence it as a literal DUID already does.
    if ( $choice eq '' ) {
        # The warning below is about the order of vpd.uuid, which this firmware does not read.
        return ( kea_duid_ll_from_mac($mac), undef, undef )
          if dhcp6_firmware_duid_is_link_layer($arch);
        # mkvm gives a KVM guest the UUID that vpd.uuid holds, so its firmware sends the same
        # order as a physical node.
        my $duid = kea_duid_from_uuid( $uuid, 'firmware' );
        return ( $duid, undef, dhcp6_uuid_order_warning($uuid) );
    }
    if ( $choice eq 'firmware' ) {
        return ( kea_duid_from_uuid( $uuid, 'firmware' ), undef, undef );
    }
    if ( $choice eq 'canonical' ) {
        return ( kea_duid_from_uuid($uuid), undef, undef );
    }
    if ( $choice eq 'll' ) {
        return ( kea_duid_ll_from_mac($mac), undef, undef );
    }
    return $choice if $choice =~ /\A[0-9a-f]{2}(?::[0-9a-f]{2}){2,129}\z/;
    return ( undef, "only firmware, canonical, ll, or a DUID of colon-separated hexadecimal octets is supported" );
}

#---
# =head3 dhcp6_client_duid_list
# Descriptions: Every DUID that the DHCPv6 clients of one node send, and which client sends each.
#               A UEFI node that chainloads solicits twice. EDK2 copies the SMBIOS UUID into its
#               DUID-UUID in the order SMBIOS stores it, little-endian in the first three fields
#               from SMBIOS 2.6 on. iPXE converts the same bytes to RFC 4122 order first. So the
#               two clients send different DUIDs built from one vpd.uuid, and a reservation for
#               one of them does not answer the other.
# Arguments: $setting -- the duid attribute of the mac table
#            $uuid    -- vpd.uuid
#            $primary -- the DUID that $setting selects, which keeps the reserved address
#            $mac     -- the mac attribute, which the DUID-LL of the Genesis client is built from
# Returns: an arrayref of { duid => <duid>, client => 'firmware'|'ipxe'|'genesis' }, the primary
#          first. A literal DUID and a DUID-LL give one entry: mac.duid then names the one client
#          the operator wants answered, and neither value is built from the UUID, so there is no
#          second order to derive.
#---
sub dhcp6_client_duid_list
{
    my ( $setting, $uuid, $primary, $mac ) = @_;

    return [] unless $primary;
    my %duid = (
        firmware => kea_duid_from_uuid( $uuid, 'firmware' ),
        ipxe     => kea_duid_from_uuid($uuid),
    );
    return [ { duid => $primary, client => 'firmware' } ]
      unless grep { defined($_) && $_ eq $primary } values %duid;

    my @order = ( $duid{firmware} eq $primary ) ? qw(firmware ipxe) : qw(ipxe firmware);
    my @clients = map { { duid => $duid{$_}, client => $_ } } @order;

    # The Genesis image is a third client of the same node. Its NetworkManager carries
    # ipv6.dhcp-duid=ll, so the image sends the DUID-LL of the NIC and matches neither UUID
    # order. That DUID is 00:03:00:01 and the address, so it is derived here from the mac table
    # and needs no value the node has to report first.
    my $ll = kea_duid_ll_from_mac($mac);
    push @clients, { duid => $ll, client => 'genesis' } if $ll;

    return \@clients;
}

#: Whether the netboot method of a node replaces the firmware with a loader that runs its own
#: DHCPv6 client. Only such a node solicits twice, so only such a node needs a reservation for
#: its second client. grub2 is loaded by the firmware and asks for nothing more.
sub dhcp6_chainloads
{
    my ($nrent) = @_;

    my $netboot = $nrent ? $nrent->{netboot} : undef;
    return ( defined($netboot) && $netboot eq 'ipxe' ) ? 1 : 0;
}

#: The clients of a node that can hold no address, and which therefore get a host of their own on
#: ISC DHCP. delnode6 removes those hosts, so the names come from one list. The firmware is one of
#: them when mac.duid=canonical gives the address to iPXE.
sub dhcp6_secondary_clients { return qw(firmware ipxe genesis); }

#---
# =head3 dhcp6_node_clients
# Descriptions: The DHCPv6 clients of one node that makedhcp reserves for, in order. The first one
#               keeps the address and the hostname, so it stays first.
#               iPXE solicits only where the netboot method loads it, and a reservation for a
#               client that never solicits is an entry nothing matches. The Genesis image runs
#               whatever loaded it, so its DUID-LL is kept for every netboot method.
# Arguments: $clients -- the duids list of a dhcp6_client_duids entry
#            $nrent   -- the noderes row of the node
# Returns: the clients, the one that keeps the reserved address first.
#---
sub dhcp6_node_clients
{
    my ( $clients, $nrent ) = @_;

    my @clients = @{ $clients || [] };
    return @clients if dhcp6_chainloads($nrent);
    my $primary = shift @clients;
    return () unless $primary;
    return ( $primary, grep { ( $_->{client} || '' ) eq 'genesis' } @clients );
}

sub dhcp6_site_http_port
{
    my @ports = xCAT::TableUtils->get_site_attribute('httpport');
    return ( defined( $ports[0] ) && $ports[0] ne '' ) ? $ports[0] : '80';
}

sub dhcp6_client_duids
{
    my ($nodes) = @_;

    my $mactab = xCAT::Table->new('mac');
    my $vpdtab = xCAT::Table->new('vpd', -create => 0);
    my $nttab  = xCAT::Table->new('nodetype', -create => 0);
    my $settings = $mactab ? $mactab->getNodesAttribs($nodes, [ 'duid', 'mac' ]) : undef;
    my $uuids    = $vpdtab ? $vpdtab->getNodesAttribs($nodes, ['uuid']) : undef;
    # The architecture, because it decides which identifier the firmware of the node sends.
    my $arches   = $nttab ? $nttab->getNodesAttribs($nodes, ['arch']) : undef;

    my %duids;
    foreach my $node (@$nodes) {
        my $macent  = $settings && $settings->{$node} ? $settings->{$node}->[0] : undef;
        my $vpdent  = $uuids && $uuids->{$node} ? $uuids->{$node}->[0] : undef;
        my $ntent   = $arches && $arches->{$node} ? $arches->{$node}->[0] : undef;
        my $setting = $macent ? $macent->{duid} : undef;
        my $uuid    = $vpdent ? $vpdent->{uuid} : undef;
        my ( $duid, $error, $warning ) = dhcp6_client_duid(
            $setting, $uuid, ( $macent ? $macent->{mac} : undef ),
            ( $ntent ? $ntent->{arch} : undef ) );
        $duids{$node} = {
            duid    => $duid,
            duids   => dhcp6_client_duid_list(
                $setting, $uuid, $duid, ( $macent ? $macent->{mac} : undef ) ),
            uuid    => $uuid,
            error   => $error ? "The duid attribute of $node is '$setting', but $error." : undef,
            warning => $warning,
        };
    }

    return \%duids;
}

sub kea_reservation_matches_for_nodes
{
    my ($nodes) = @_;

    my $mactab = xCAT::Table->new('mac');
    my $machash_local = $mactab ? $mactab->getNodesAttribs($nodes, ['mac']) : undef;
    my $nrtab = xCAT::Table->new('noderes', -create => 0);
    my $nrhash_local = $nrtab ? $nrtab->getNodesAttribs($nodes, ['netboot']) : undef;
    my $duids = dhcp6_client_duids($nodes);
    my @matches;

    foreach my $node (@$nodes) {
        push @matches, _kea_ipoib_owner($node);
        push @matches, { hostname => $node };
        # The DHCPv6 entries of every client the node had, whatever its netboot method is now.
        push @matches, { 'user-context' => { 'xcat-node' => $node } };
        my $ip = getipaddr($node, OnlyV4 => 1);
        push @matches, { 'ip-address' => $ip } if $ip;
        my $ip6 = getipaddr($node, OnlyV6 => 1);
        push @matches, { 'ip-address' => $ip6 } if $ip6;
        # Every DUID the node sends, not only the one that holds its address: the other clients
        # have reservations of their own, and a match list without their DUIDs leaves those
        # reservations behind on makedhcp -d. dhcp6_node_clients is the selection the
        # reservations were written from, so a delete can remove no more than was written.
        my $nrent_local = $nrhash_local && $nrhash_local->{$node} ? $nrhash_local->{$node}->[0] : undef;
        my @clients = dhcp6_node_clients( $duids->{$node}{duids}, $nrent_local );
        foreach my $client (@clients) {
            push @matches, { duid => $client->{duid} } if $client->{duid};
        }
        my $macent = $machash_local && $machash_local->{$node} ? $machash_local->{$node}->[0] : undef;
        next unless $macent && $macent->{mac};
        foreach my $mace (split(/\|/, $macent->{mac})) {
            my ( $mac, $hname ) = split(/!/, $mace);
            if ($hname) {
                push @matches, { hostname => $hname };
                my $host_ip = getipaddr($hname, OnlyV4 => 1);
                push @matches, { 'ip-address' => $host_ip } if $host_ip;
                my $host_ip6 = getipaddr($hname, OnlyV6 => 1);
                push @matches, { 'ip-address' => $host_ip6 } if $host_ip6;
            }
            next unless $mac;
            $mac = kea_normalize_mac($mac);
            next unless $mac;
            push @matches, { 'hw-address' => $mac };
        }
    }

    return \@matches;
}

sub kea_query_node
{
    my ( $backend, $config, $node ) = @_;

    my @matches = @{ kea_reservation_matches_for_nodes([$node]) };
    my @found;
    foreach my $match (@matches) {
        push @found, @{ $backend->query_reservations($config, $match) };
    }

    my %seen;
    foreach my $reservation (@found) {
        my $owner = $reservation->{'user-context'} || {};
        next if ($owner->{'xcat-purpose'} || '') eq 'freebsd-ipoib' && ($owner->{'xcat-node'} || '') ne $node;
        my $key = join('|', map { $reservation->{$_} || '' } qw(subnet-id hw-address client-id ip-address hostname));
        next if $seen{$key}++;
        # The name a reservation carries is its host-name option, not a
        # "hostname" field -- see kea_reservations_for_nodes -- so report
        # whichever of the two it was written with.
        my $hostname = $reservation->{hostname};
        foreach my $option ( @{ $reservation->{'option-data'} || [] } ) {
            next unless ( $option->{name} || '' ) eq 'host-name';
            $hostname = $option->{data};
            last;
        }

        my $msg = "$node:";
        $msg .= " ip-address = $reservation->{'ip-address'}" if $reservation->{'ip-address'};
        $msg .= " hardware-address = $reservation->{'hw-address'}" if $reservation->{'hw-address'};
        $msg .= " client-id = $reservation->{'client-id'}" if $reservation->{'client-id'};
        $msg .= " hostname = $hostname" if $hostname;
        $msg .= " interface = $owner->{'xcat-interface'}" if ($owner->{'xcat-purpose'} || '') eq 'freebsd-ipoib';
        $callback->({ data => [$msg] });
    }
}

#: A netboot method that builds a URL needs the server's address in hand, so the
#: search cannot end at "whatever the subnet says".
sub _needs_absolute_next_server
{
    my ($nrent, $ntent) = @_;

    return 1 if xCAT::DHCP::BootPolicy->freebsd_native_node($nrent, $ntent);
    my $netboot = $nrent ? $nrent->{netboot} : undef;
    return 0 unless $netboot;
    return ( $netboot eq 'petitboot' or $netboot eq 'onie' ) ? 1 : 0;
}

#: Which server a node is sent to, in the order noderes states it: the node's
#: own tftpserver, then its xcatmaster, then -- only for the methods above --
#: the interface of this machine that faces the node. A node that named none of
#: them inherits the subnet's value, which is what '${next-server}' stands for
#: and why the second return value is undefined there.
#:
#: Returns ( next-server, tftpserver ) or the empty list, having already told
#: the caller's callback why.
#:
#: Both backends read this, so they answer a hierarchical cluster alike.
sub next_server_for_node
{
    my ( $node, $nrent, $ntent ) = @_;

    #check the value of inet_ntoa(inet_aton("")),if the hostname cannot be resolved,
    #the value of inet_ntoa() will be "undef", which will cause fatal error
    if ( $nrent and $nrent->{tftpserver} and $nrent->{tftpserver} ne '<xcatmaster>' ) {
        # An IPv6 boot server is named in the DHCPv6 reservation, not in a
        # DHCPv4 next-server, so there is no answer to give and nothing wrong.
        return if xCAT::NetworkUtils->isIpv6addr( $nrent->{tftpserver} );
        my $tmp_name = inet_aton( $nrent->{tftpserver} );
        unless ($tmp_name) {

            #tell the reason to the user
            $callback->({ error => ["Unable to resolve the tftpserver for node"], errorcode => [1] });
            return;
        }
        my $server = inet_ntoa($tmp_name);
        return ( $server, $server );
    }

    if ( $nrent and $nrent->{xcatmaster} ) {
        return if xCAT::NetworkUtils->isIpv6addr( $nrent->{xcatmaster} );
        my $tmp_server = inet_aton( $nrent->{xcatmaster} );
        unless ($tmp_server) {
            $callback->({ error => ["Unable to resolve the tftpserver for $node, verify \"xcatmaster\" is set correctly"], errorcode => [1] });
            return;
        }
        my $server = inet_ntoa($tmp_server);
        return ( $server, $server );
    }

    if ( _needs_absolute_next_server($nrent, $ntent) ) {
        my @facing = xCAT::NetworkUtils->my_ip_facing($node);
        unless ( $facing[0] ) {
            return ( $facing[1], $facing[1] );
        }
        my $why =
          ( $facing[0] == 1 )
          ? $facing[1]
          : "Unable to determine the tftpserver for $node, verify \"xcatmaster\" is set correctly";
        $callback->({ error => [$why], errorcode => [1] });
        return;
    }

    return ( '${next-server}', undef );
}

sub freebsd_native_root_path
{
    my ($node, $server, $iscsi) = @_;
    my $root_path = eval { xCAT::DHCP::BootPolicy->freebsd_native_root_path($node, $server, $iscsi) };
    if ($@) {
        $callback->({ error => ["$node: $@"], errorcode => [1] });
        return;
    }
    return $root_path;
}

sub kea_boot_for_node
{
    my ( $node, $nrent, $chainent, $ntent, $ient, $nxtsrv ) = @_;

    my $httpport = "80";
    my @hports = xCAT::TableUtils->get_site_attribute("httpport");
    if ($hports[0]) {
        $httpport = $hports[0];
    }
    my $portsuffix = httpport_suffix($httpport);

    my %boot = ( 'option-data' => [] );
    my $netboot = $nrent ? $nrent->{netboot} : undef;
    if (xCAT::DHCP::BootPolicy->freebsd_native_node($nrent, $ntent)) {
        return unless defined(freebsd_native_root_path($node, $nxtsrv, $ient));
    }
    my $intent = kea_node_boot_intent( $nrent, $chainent, $ntent );

    # A node with an initiator name chooses between the ISAN vendor form and the
    # standard one; option-data outranks any class, so the choice is left to
    # kea_iscsi_node_classes and nothing is reserved.
    if ($ient and $ient->{server} and $ient->{target} and !defined($ient->{iname})) {
        $ient->{lun} = 0 unless defined($ient->{lun});
        push @{ $boot{'option-data'} },
          { name => 'root-path', data => kea_iscsi_root_path($ient) };
    }

    # netboot=pxe is absent from this chain for the same reason: a ScaleMP
    # machine has to be able to win, and only a class can outrank nothing.
    if ( $intent ne 'netboot' ) {

        # A node told to boot from disk, and a Windows UEFI install waiting on
        # the proxyDHCP daemon, are both handed no boot file. On Kea only a
        # reservation outranks a class, so the empty name is set here.
        $boot{'boot-file-name'} = '';
    } elsif ($netboot and $netboot eq 'yaboot') {
        $boot{'boot-file-name'} = "/yb/node/yaboot-$node";
    } elsif ($netboot and $netboot =~ /^grub2[-]?.*$/) {
        $boot{'boot-file-name'} = '/boot/grub2/'
          . xCAT::DHCP::BootPolicy->grub2_node_loader( node => $node, arch => $ntent && $ntent->{arch},
            tftpdir => ( $nrent->{tftpdir} || $tftpdir ) );
    } elsif ($netboot and $netboot eq 'nimol') {
        $boot{'boot-file-name'} = "/vios/nodes/$node";
    } elsif ($netboot and $netboot eq 'petitboot') {
        if ($nxtsrv) {
            # The conf-file and nothing else: petitboot acts on a boot file name
            # if it sees one, sending the machine after a TFTP fetch that never
            # happens on the other backend.
            push @{ $boot{'option-data'} }, { name => 'conf-file', data => "http://$nxtsrv$portsuffix/tftpboot/petitboot/$node" };
        }
    } elsif ($netboot and $netboot eq 'onie') {
        my $onie_url = kea_onie_url_for_node($node, $ntent, $nxtsrv, $httpport);
        push @{ $boot{'option-data'} }, xCAT::DHCP::BootPolicy->kea_onie_url_option($onie_url) if $onie_url;
    }

    push @{ $boot{'option-data'} }, { name => 'host-name', data => $node };
    return \%boot;
}

sub kea_onie_url_for_node
{
    my ( $node, $ntent, $nxtsrv, $httpport ) = @_;
    my $portsuffix = httpport_suffix($httpport);

    return unless $nxtsrv;
    my $provmethod = $ntent ? $ntent->{provmethod} : undef;
    return "http://$nxtsrv$portsuffix/install/onie/onie-installer" unless $provmethod;

    my $linuximagetab = xCAT::Table->new('linuximage');
    my $imagetab = $linuximagetab ? $linuximagetab->getAttribs({ imagename => $provmethod }, 'pkgdir') : undef;
    return "http://$nxtsrv$portsuffix/install/onie/onie-installer" unless $imagetab;

    foreach my $pkgdir (split(/,/, $imagetab->{pkgdir} || '')) {
        return "http://$nxtsrv$portsuffix$pkgdir" if -f $pkgdir;
    }

    $callback->({ warning => ["osimage $provmethod pkgdir doesn't exists"]});
    return;
}

sub kea_boot_client_classes
{
    return xCAT::DHCP::BootPolicy->kea_client_classes( kea_ipxe_loader_flags() );
}

# The DHCPv6 classes for one network. The boot URL carries a server, so it is built per network
# from the address of the management node facing that network -- the same source
# dhcp6_boot_server_for_node uses for a node.
sub kea_boot_client_classes6
{
    my ( $net, $id ) = @_;

    my $peer = defined($net) ? $net : '';
    $peer =~ s{/.*$}{};
    return [] unless length($peer);

    my @facing = xCAT::NetworkUtils->my_ip_facing_family( $peer, 6 );
    return [] unless @facing && !$facing[0] && $facing[1];

    my $uri_host = xCAT::NetworkUtils->format_uri_host( $facing[1] );
    return [] unless $uri_host;

    # mknb names the per-network boot script after the network and its prefix length, so the
    # class that offers it needs both.
    my ( $netaddr, $prefixlen ) = split( m{/}, ( defined($net) ? $net : '' ), 2 );

    return xCAT::DHCP::BootPolicy->kea_client_classes6(
        kea_ipxe_loader_flags(), uri_host => $uri_host, suffix => $id,
        net                     => $netaddr, prefix  => $prefixlen,
        httpport                => dhcp6_site_http_port() );
}

# Which upstream loader files the local TFTP tree has, as the Kea class builders take them.
sub kea_ipxe_loader_flags
{
    my $loader = xCAT::DHCP::BootPolicy->x86_loader( method => 'ipxe' );
    return (
        ipxe_bios => -f "$tftpdir/$loader->{bios}" ? 1 : 0,
        ipxe_uefi => -f "$tftpdir/$loader->{uefi}" ? 1 : 0,
    );
}

sub kea_option_defs
{
    return [
        { name => 'conf-file', code => 209, type => 'string', space => 'dhcp4' },
        { name => 'iscsi-initiator-iqn', code => 203, type => 'string', space => 'dhcp4' },
        { name => 'cumulus-provision-url', code => 239, type => 'string', space => 'dhcp4' },
        @{ xCAT::DHCP::BootPolicy->kea_isan_option_defs() },
        @{ xCAT::DHCP::BootPolicy->kea_ipxe_option_defs() },
    ];
}

sub kea_global_option_data
{
    my @options;
    if ($::XCATSITEVALS{timezone}) {
        push @options, { name => 'tcode', data => $::XCATSITEVALS{timezone} };
    }
    return \@options;
}

sub kea_dhcp_lease_time
{
    return $::XCATSITEVALS{'dhcplease'} if defined $::XCATSITEVALS{'dhcplease'} && $::XCATSITEVALS{'dhcplease'} ne "";
    return 43200;
}

sub kea_control_agent_enabled
{
    my @entries = xCAT::TableUtils->get_site_attribute("keacontrolagent");
    my $value = $entries[0];
    return 0 unless defined($value);
    return $value =~ /^(1|yes|y|true|enabled)$/i ? 1 : 0;
}

sub kea_control_agent_live_enabled
{
    my ($backend) = @_;

    return 0 unless kea_control_agent_enabled();
    return $backend->host_cmds_hook_path() ? 1 : 0;
}

sub kea_skip_ipv4_network
{
    my ($net) = @_;

    my $firstoctet = $net;
    $firstoctet =~ s/^(\d+)\..*/$1/;
    return 1 if $net eq "169.254.0.0";
    return 1 if $net eq "127.0.0.0" || $net eq '127';
    return 1 if ($firstoctet >= 224 and $firstoctet <= 239);
    return 0;
}

sub restart_dhcpd
{
    if ($distro =~ /ubuntu.*/ || $distro =~ /debian.*/i)
    {
        if (-e '/etc/dhcp/dhcpd.conf') {
            system("chmod a+r /etc/dhcp/dhcpd.conf");
        }
        else {
            system("chmod a+r /etc/dhcp3/dhcpd.conf");
        }
    }
    return xCAT::Utils->restartservice("dhcp");
}

# Restart the ISC DHCPv6 daemon. It is a second service, so restarting dhcpd leaves it
# with the previous configuration -- or stopped, which grants no address at all.
# restartservice answers -1 where the name does not resolve, as on Debian.
#-------------------------------------------------------------------------------

=head3 configure_router_advertisements

    Descriptions: Announce the prefix and the route of every IPv6 network xCAT
                  serves DHCPv6 on.

                  makedhcp writes the reservations and nothing else announces
                  the network. A client that follows RFC 4861 uses DHCPv6 only
                  when an advertisement sets the managed flag, so iPXE answers
                  "No configuration methods succeeded" and never solicits, and a
                  client that does solicit gets one address with a prefix length
                  of 128 and no route.

    Arguments:    $callback the request callback, for a warning
    Returns:      nothing

=cut

#-------------------------------------------------------------------------------
#-----------------------------------------------------------------------------

=head3 enable_ipv6_forwarding

    Turns IPv6 forwarding on for one interface.

    Arguments:
        $interface - the name of the interface
    Returns:
        nothing.

    radvd sends nothing on an interface that does not forward.

=cut

#-----------------------------------------------------------------------------
sub enable_ipv6_forwarding {
    my ($interface) = @_;

    system("sysctl -q -w net.ipv6.conf.$interface.forwarding=1");
    return;
}

#-----------------------------------------------------------------------------
#-----------------------------------------------------------------------------

=head3 ra_interface_is_served

    Says whether router advertisements belong on one interface.

    Arguments:
        $interface - the mgtifname of a network
        $activenics - the interfaces DHCP serves, as a hash reference, or undef
    Returns:
        1 when the interface is served, 0 when it is not.

    site.dhcpinterfaces names the interfaces this server answers on. An
    advertisement on any other interface would offer this host as a router to a
    LAN the administrator kept it off. An empty or absent set is no restriction,
    and neither is the wildcard *, which Kea also accepts.

=cut

#-----------------------------------------------------------------------------
sub ra_interface_is_served {
    my ($interface, $activenics) = @_;

    return 0 unless defined($interface) && length($interface);
    return 1 unless ref($activenics) eq 'HASH' && scalar(keys %$activenics);
    return 1 if $activenics->{'*'};
    return $activenics->{$interface} ? 1 : 0;
}

#-----------------------------------------------------------------------------

=head3 radvd_needs_restart

    Says whether radvd has to be restarted.

    Arguments:
        $changed - whether the configuration file was written
        $running - whether the service is running
    Returns:
        1 when a restart is needed, 0 when it is not.

=cut

#-----------------------------------------------------------------------------
sub radvd_needs_restart {
    my ($changed, $running) = @_;

    return 1 if $changed;
    return $running ? 0 : 1;
}

#-----------------------------------------------------------------------------

=head3 withdraw_router_advertisements

    Stops the advertisements of an earlier makedhcp when no IPv6 network is
    left to announce.

    Arguments:
        $callback - the response callback
    Returns:
        nothing.

    radvd announces a router lifetime of zero when it stops, so the clients
    drop the route at once. The file is removed so that a restart does not
    announce the old prefix again. A file that xCAT did not write is left alone.

=cut

#-----------------------------------------------------------------------------
sub withdraw_router_advertisements
{
    my ($callback) = @_;

    my $current;
    if (open(my $fh, '<', $radvdconffile)) {
        local $/;
        $current = <$fh>;
        close($fh);
    }
    return unless xCAT::NetworkUtils::radvd_config_is_xcat($current);

    my $rc = xCAT::Utils->stopservice('radvd');
    if ($rc) {
        $callback->({ warning => ["radvd did not stop (exit $rc), so it still announces the IPv6 networks that were removed."] });
        return;
    }
    xCAT::Utils->disableservice('radvd');
    unless (unlink($radvdconffile)) {
        $callback->({ warning => ["Cannot remove $radvdconffile, so a restart of radvd announces the removed IPv6 networks again: $!"] });
    }
    return;
}

#-----------------------------------------------------------------------------

sub configure_router_advertisements
{
    my ($callback, $activenics) = @_;

    return if $::XCATSITEVALS{externaldhcpservers};

    my $nettab = xCAT::Table->new('networks');
    return unless $nettab;
    my @nets = $nettab->getAllAttribs('net', 'mask', 'mgtifname', 'nameservers');
    $nettab->close();

    my @wanted;
    foreach my $entry (@nets) {
        next unless $entry->{net} && $entry->{net} =~ /:/;
        next unless $entry->{mgtifname};
        next unless ra_interface_is_served($entry->{mgtifname}, $activenics);
        my $prefix = xCAT::NetworkUtils->getIPv6PrefixLength($entry->{net}, $entry->{mask});
        next unless defined $prefix;
        my $net = $entry->{net};
        $net =~ s{/\d+\z}{};
        push @wanted, {
            interface => $entry->{mgtifname},
            prefix    => "$net/$prefix",

            # The same chooser the two DHCPv6 backends use, so a node that configures itself
            # from the advertisement gets the resolver its lease would have carried.
            rdnss => dhcp6_resolvers_for_network(
                "$net/$prefix",
                $entry->{nameservers} || $sitenameservers
            ),
        };
    }

    my $config = xCAT::NetworkUtils::radvd_config(\@wanted);
    unless (defined $config) {
        withdraw_router_advertisements($callback);
        return;
    }

    foreach my $net (@wanted) {
        enable_ipv6_forwarding($net->{interface});
    }

    my $file = $radvdconffile;
    my $current = '';
    if (open(my $fh, '<', $file)) {
        local $/;
        $current = <$fh>;
        close($fh);
    }
    my $changed = !(defined($current) && $current eq $config);

    if ($changed) {
        unless (open(my $fh, '>', $file)) {
            $callback->({ warning => ["Cannot write $file, so the IPv6 networks announce no route: $!"] });
            return;
        }
        else {
            print {$fh} $config;
            close($fh);
        }
    }

    # The service is examined on every call, not only when the file changed. A start that
    # failed leaves the configuration already correct, so a later makedhcp that returned
    # here on the file alone would never try again while the service stayed down.
    xCAT::Utils->enableservice('radvd');
    my $status = xCAT::Utils->checkservicestatus('radvd');
    my $running = defined($status) && !ref($status) && $status == 0;
    return unless radvd_needs_restart($changed, $running);

    my $rc = xCAT::Utils->restartservice('radvd');
    return if $rc == 0;
    if ($rc < 0) {
        $callback->({ warning => ['radvd is not installed, so the IPv6 networks announce no prefix and no route. A node that follows RFC 4861 then has no route, and iPXE does not start DHCPv6 at all.'] });
    }
    else {
        $callback->({ warning => ["radvd did not start (exit $rc), so the IPv6 networks announce no prefix and no route."] });
    }
    return;
}

sub restart_dhcpd6
{
    return xCAT::Utils->restartservice("dhcp6");
}

# Restart dhcpd on aix
sub restart_dhcpd_aix
{
    #Check if dhcpd is running
    my @res = xCAT::Utils->runcmd('lssrc -s dhcpsd', 0);
    if ($::RUNCMD_RC != 0)
    {
        xCAT::MsgUtils->message("E", "Failed to check dhcpsd status\n");
    }
    if (grep /\sactive/, @res)
    {
        xCAT::Utils->runcmd('refresh -s dhcpsd', 0);
        xCAT::MsgUtils->message("E", "Failed to refresh dhcpsd configuration\n") if ($::RUNCMD_RC);
    }
    else
    {
        xCAT::Utils->runcmd('startsrc -s dhcpsd', 0);
        xCAT::MsgUtils->message("E", "Failed to start dhcpsd\n") if ($::RUNCMD_RC);
    }
    return 1;
}

sub getzonesfornet {
    my $net   = shift;
    my $mask  = shift;
    my @zones = ();
    if ($net =~ /:/) {
        # A reverse zone is delegated on a nibble, so a network whose prefix is not a multiple of
        # 4 is covered by several zones of the next nibble. The IPv4 arm below splits a /22 into
        # its /24 zones the same way.
        return ( @zones, xCAT::NetworkUtils->getIPv6ReverseZones( $net, $mask ) );
    }

    #return all in-addr reverse zones for a given mask and net
    #for class a,b,c, the answer is easy
    #for classless, identify the partial byte, do $netbyte | (0xff&~$maskbyte) to get the highest value
    #return sequence from $net to value calculated above
    #since old bind.pm only went as far as class c, we will carry that over for now (more people with smaller than class c complained
    #and none hit the theoretical conflict.  FYI, the 'official' method in RFC 2317 seems cumbersome, but maybe one day it makes sense
    #since this is dhcpv4 for now, we'll use the inet_aton, ntop functions to generate the answers (dhcpv6 omapi would be nice...)
    my $netn  = inet_aton($net);
    my $maskn = inet_aton($mask);
    unless ($netn and $mask) { return (); }
    my $netnum  = unpack('N', $netn);
    my $masknum = unpack('N', $maskn);
    if ($masknum >= 0xffffff00) { #treat all netmasks higher than 255.255.255.0 as class C
        $netnum = $netnum & 0xffffff00;
        $netn   = pack('N', $netnum);
        $net    = inet_ntoa($netn);
        $net =~ s/\.[^\.]*$//;
        return (join('.', reverse(split('\.', $net))) . '.IN-ADDR.ARPA.');
    } elsif ($masknum > 0xffff0000) {    #class b (/16) to /23
        my $tempnumber = ($netnum >> 8);
        $masknum = $masknum >> 8;
        my $highnet = $tempnumber | (0xffffff & ~$masknum);
        foreach ($tempnumber .. $highnet) {
            $netnum = $_ << 8;
            $net = inet_ntoa(pack('N', $netnum));
            $net =~ s/\.[^\.]*$//;
            push @zones, join('.', reverse(split('\.', $net))) . '.IN-ADDR.ARPA.';
        }
        return @zones;
    } elsif ($masknum > 0xff000000) { #class a (/8) to /15, could have made it more flexible, for for only two cases, not worth in
        my $tempnumber = ($netnum >> 16); #the last two bytes are insignificant, shift them off to make math easier
        $masknum = $masknum >> 16;
        my $highnet = $tempnumber | (0xffff & ~$masknum);
        foreach ($tempnumber .. $highnet) {
            $netnum = $_ << 16;    #convert back to the real network value
            $net = inet_ntoa(pack('N', $netnum));
            $net =~ s/\.[^\.]*$//;
            $net =~ s/\.[^\.]*$//;
            push @zones, join('.', reverse(split('\.', $net))) . '.IN-ADDR.ARPA.';
        }
        return @zones;
    } else {    #class a (theoretically larger, but those shouldn't exist)
        my $tempnumber = ($netnum >> 24); #the last two bytes are insignificant, shift them off to make math easier
        $masknum = $masknum >> 24;
        my $highnet = $tempnumber | (0xff & ~$masknum);
        foreach ($tempnumber .. $highnet) {
            $netnum = $_ << 24;    #convert back to the real network value
            $net = inet_ntoa(pack('N', $netnum));
            $net =~ s/\.[^\.]*$//;
            $net =~ s/\.[^\.]*$//;
            $net =~ s/\.[^\.]*$//;
            push @zones, join('.', reverse(split('\.', $net))) . '.IN-ADDR.ARPA.';
        }
        return @zones;
    }
}

sub putmyselffirst {
    my $srvlist = shift;
    if ($srvlist =~ /,/) { #TODO: only reshuffle when requested, or allow opt out of reshuffle?
        my @dnsrvs = split /,/, $srvlist;
        my @reordered;
        foreach (@dnsrvs) {
            if (xCAT::NetworkUtils->thishostisnot($_)) {
                push @reordered, $_;
            } else {
                unshift @reordered, $_;
            }
        }
        $srvlist = join(', ', @reordered);
    }
    return $srvlist;
}

#-------------------------------------------------------------------------------

=head3 net_config_for

    Descriptions: The %netcfgs entry of a subnet.
    Arguments: the subnet, with or without a prefix length
    Returns: the configuration hash reference, or undef when there is none.

    addrangedetection keys %netcfgs on networks.net, which a conf may write
    with no prefix length, while addnet6 names a subnet "<net>/<prefix>" from
    the "ip -6 route" output. A lookup under the long form alone found nothing,
    so the subnet6 lost its domain-search list and its name servers, while
    dynamic_range_for, which already falls back, still found the range.

=cut

#-------------------------------------------------------------------------------
sub net_config_for
{
    my ($net) = @_;

    return unless defined $net;
    return $netcfgs{$net} if $netcfgs{$net};
    (my $bare = $net) =~ s{/.*$}{};
    return $netcfgs{$bare};
}

#-------------------------------------------------------------------------------

=head3 isc_dhcp6_subnet_statements

    Descriptions: The domain and resolver statements of an ISC subnet6.
    Arguments:
        %args - net, config (the net_config_for entry), site_domain,
                alldomains (arrayref), domain_search (0 on sles10 and rh5,
                whose dhcpd does not know the option)
    Returns: the statements, as a list. Empty when the subnet has nothing to say.

=cut

#-------------------------------------------------------------------------------
sub isc_dhcp6_subnet_statements
{
    my (%args) = @_;

    my $cfg = $args{config} || {};
    my @lines;

    my $netdomain = $cfg->{domain} || $args{site_domain};
    $netdomain = '' unless defined $netdomain;
    push @lines, "    option domain-name \"" . $netdomain . "\";\n";

    if ($args{domain_search} and $cfg->{domain}) {

        # We want something like "option domain-search "foo.com", "bar.com";"
        my $domainstring = qq~"$cfg->{domain}"~;
        foreach my $dom (@{ $args{alldomains} || [] }) {
            chomp $dom;
            if ($dom ne $cfg->{domain}) {
                $domainstring .= qq~, "$dom"~;
            }
        }
        push @lines, "    option domain-search  $domainstring;\n";
    }

    my $nsstatement = isc_dhcp6_nameserver_statement($args{net}, $cfg->{nameservers});
    push @lines, "    $nsstatement\n" if $nsstatement;

    return @lines;
}

#-------------------------------------------------------------------------------

=head3 dynamic_range_for

    Descriptions: The dynamic range of a subnet, as ISC writes it.
    Arguments: the subnet, as the DHCP configuration names it
    Returns: the range, or undef when the subnet has none.

    addrangedetection keys the ranges on networks.net, which carries no prefix
    length, while addnet6 names a subnet "<net>/<prefix>". A lookup under the
    long form found nothing, so an IPv6 subnet never got a range6 and any client
    whose DUID does not match a reservation received no address at all.

=cut

#-------------------------------------------------------------------------------
sub dynamic_range_for
{
    my ($net) = @_;

    return unless defined $net;
    my $cfg = $netcfgs{$net};
    return $cfg->{range} if $cfg and $cfg->{range};
    (my $bare = $net) =~ s{/.*$}{};
    $cfg = $netcfgs{$bare};
    return $cfg ? $cfg->{range} : undef;
}

sub addnet6
{
    if ($::XCATSITEVALS{externaldhcpservers}) { return; }
    if (!$usingipv6) { return; }
    my $netentry = shift;
    my $net      = $netentry->{net};
    my $iface    = $netentry->{iface};
    my $idx      = 0;
    if (grep /\} # $net subnet_end/, @dhcp6conf) {    #need to add to dhcp6conf
        return;
    } else {                                          #need to add to dhcp6conf
        $restartdhcp6 = 1;
        while ($idx <= $#dhcp6conf)
        {
            if ($dhcp6conf[$idx] =~ /\} # $iface nic_end/) {
                last;
            }
            $idx++;
        }
        unless ($dhcp6conf[$idx] =~ /\} # $iface nic_end\n/) {
            $callback->(
                {
                    error =>
                      ["Could not add the subnet $net for interface $iface into $dhcpconffile.\nPlease verify the xCAT database matches networks defined on this system."],
                    errorcode => [1]
                }
            );
            return 1;
        }

    }

    my $dhcplease = 43200;
    if (defined $::XCATSITEVALS{'dhcplease'} && $::XCATSITEVALS{'dhcplease'} ne "") {
        $dhcplease = $::XCATSITEVALS{'dhcplease'};
    }

    my @netent = (
        "  subnet6 $net {\n",
        "    authoritative;\n",
        "    max-lease-time $dhcplease;\n",
        "    min-lease-time $dhcplease;\n",
        "    default-lease-time $dhcplease;\n",
    );

    #for now, just do address allocatios (phase 1)
    #phase 2 (by 2.6 presumably) will include the various things like DNS server and other options allowed by dhcpv6
    #gateway is *not* currently allowed to be DHCP designated, router advertises its own self indpendent of dhcp.  We'll just keep it that way
    #domain search list is allowed (rfc 3646)
    #nis domain is also an alloed option (rfc 3898)
    #sntp server list (rfc 4075)
    #ntp server rfc 5908
    #fqdn rfc 4704
    #posix timezone rfc 4833/tzdb timezone
    #phase 3 will include whatever is required to do Netboot6.  That might be in the october timeframe for lack of implementations to test
    #boot url/param (rfc 59070)
    # The lookup falls back to the bare net, as dynamic_range_for does. See
    # net_config_for: a conf may write networks.net with no prefix length,
    # while $net names the subnet "<net>/<prefix>".
    my $netcfg = net_config_for($net) || {};

    my $netdomain = $netcfg->{domain};
    unless ($netdomain) { $netdomain = $site_domain; }

    #  add domain-search if not sles10 or rh5
    my $osv = xCAT::Utils->osver();
    push @netent, isc_dhcp6_subnet_statements(
        net           => $net,
        config        => $netcfg,
        site_domain   => $site_domain,
        alldomains    => \@alldomains,
        domain_search => (($osv =~ /^sle[sc]10/) || ($osv =~ /^rh.*5$/)) ? 0 : 1,
    );

    my $nameservers = $netcfg->{nameservers};
    my $ddnserver = defined($nameservers) ? $nameservers : '';
    $ddnserver =~ s/,.*//;
    my $ddnsdomain;
    if ($netcfg->{ddnsdomain}) {
        $ddnsdomain = $netcfg->{ddnsdomain};
    }
    my $ddns_on = $::XCATSITEVALS{dnshandler} =~ /ddns/ ? 1 : 0;
    my $settings;
    if ($ddns_on) {
        $settings = _omapi_settings();
        return 1 unless $settings;
    }
    push @netent, isc_ddns_zone_statements(
        enabled    => $ddns_on,
        domain     => "$netdomain.",
        ddnsdomain => $ddnsdomain,
        server     => $ddnserver,
        key_name   => $settings ? $settings->{key_name} : undef,
        zones      => [ getzonesfornet($net) ],
    );
    my $dynamic_range = dynamic_range_for($net);
    if ($dynamic_range) {
        push @netent, "    range6 " . $dynamic_range . ";\n";
    } else {
        $callback->({ warning => ["No dynamic range specified for $net. Hosts with no static address will receive no addresses on this subnet."] });
    }
    push @netent, "  } # $net subnet_end\n";
    splice(@dhcp6conf, $idx, 0, @netent);
}

#-------------------------------------------------------------------------------

=head3 isc_ddns_zone_statements

Descriptions: The zone and key statements that let dhcpd update the cluster's
DNS. One forward zone, plus one for every reverse zone the network covers.

An update aimed at no server, or sent unsigned, is refused by named and lost
without a word on the DHCP side, so the server and the key are written with the
zone or not at all. With dynamic DNS switched off nothing is written: makedns
owns the records then, and a second writer holding a key for the same names is
how two answers for one node appear.

Arguments:
    %args - enabled, domain, ddnsdomain, server, key_name, zones (arrayref)
Returns: the configuration lines, as a list. Empty when there is nothing to say.

=cut

#-------------------------------------------------------------------------------
sub isc_ddns_zone_statements
{
    my (%args) = @_;

    return () unless $args{enabled};

    my $forward = $args{ddnsdomain} ? "$args{ddnsdomain}." : $args{domain};
    return () unless $forward;

    my @key_line;
    if ($args{server} && $args{key_name}) {
        my $primary = xCAT::NetworkUtils->isIpv6addr($args{server}) ? 'primary6' : 'primary';
        @key_line = ("       $primary $args{server}; key $args{key_name}; \n");
    }

    my @lines;
    push @lines, "    ddns-domainname \"$args{ddnsdomain}\";\n" if $args{ddnsdomain};
    push @lines, "    zone $forward {\n", @key_line, "    }\n";
    foreach my $zone ( @{ $args{zones} || [] } ) {
        push @lines, "    zone $zone {\n", @key_line, "    }\n";
    }
    return @lines;
}

sub addnet
{
    if ($::XCATSITEVALS{externaldhcpservers}) { return; }
    my $net  = shift;
    my $mask = shift;
    my $nic;
    my $domain;
    my $httpport="80";
     my @hports=xCAT::TableUtils->get_site_attribute("httpport");
     if ($hports[0]){
         $httpport=$hports[0];
     }
    my $portsuffix = httpport_suffix($httpport);
    my $firstoctet = $net;
    $firstoctet =~ s/^(\d+)\..*/$1/;
    if ($net eq "169.254.0.0" or ($firstoctet >= 224 and $firstoctet <= 239)) {
        return;
    }
    unless (grep /\} # $net\/$mask subnet_end/, @dhcpconf)
    {
        $restartdhcp = 1;
        foreach (@nrn)
        {    # search for relevant NIC
            my @ent = split /:/;
            $firstoctet = $ent[0];
            $firstoctet =~ s/^(\d+)\..*/$1/;
            if ($ent[0] eq "169.254.0.0" or ($firstoctet >= 224 and $firstoctet <= 239))
            {
                next;
            }
            if ($ent[0] eq $net and $ent[2] eq $mask)
            {
                $nic = $ent[1];
                if ($nic =~ /!remote!\S+/) {
                    $nic =~ s/!remote!\s*(.*)$/$1/;
                }

                # The first nic that matches the network,
                # what will happen if there are more than one nics in the same subnet,
                # and we want to use the second nic as the dhcp interfaces?
                # this is a TODO
                last;
            }
        }

        #print " add $net $mask under $nic\n";
        my $idx = 0;
        if ($^O ne 'aix')
        {
            while ($idx <= $#dhcpconf)
            {
                if ($dhcpconf[$idx] =~ /\} # $nic nic_end\n/)
                {
                    last;
                }
                $idx++;
            }
            unless ($dhcpconf[$idx] =~ /\} # $nic nic_end\n/)
            {
                $callback->(
                    {
                        error =>
                          ["Could not add the subnet $net for interface $nic into $dhcpconffile.\nPlease verify the xCAT database matches networks defined on this system."],
                        errorcode => [1]
                    }
                );
                return 1;
            }
        }

        # if here, means we found the idx before which to insert
        my $nettab = xCAT::Table->new("networks");
        my $nameservers;
        my $ntpservers;
        my $logservers;
        my $gateway;
        my $tftp;
        my $range;
        my $myip;
        my $mtu;
        my @myipd = xCAT::NetworkUtils->my_ip_facing($net);
        unless ($myipd[0]) { $myip = $myipd[1]; }

        if ($nettab)
        {
            my $mask_formated = $mask;
            if ($^O eq 'aix')
            {
                my $mask_shift = 32 - $mask;
                $mask_formated = inet_ntoa(pack("N", 2**$mask - 1 << $mask_shift));

                #  $mask_formated = inet_ntoa(pack("N", 2**$mask - 1 << (32 - $mask)));
            }

            my ($ent) =
              $nettab->getAttribs({ net => $net, mask => $mask_formated },
                qw(tftpserver nameservers ntpservers logservers gateway dynamicrange dhcpserver domain mtu));
            if ($ent and $ent->{ntpservers}) {
                $ntpservers = $ent->{ntpservers};
            } elsif ($sitentpservers) {
                $ntpservers = $sitentpservers;
            }
            if ($ent and $ent->{logservers}) {
                $logservers = $ent->{logservers};
            } elsif ($sitelogservers) {
                $logservers = $sitelogservers;
            }
            if ($ent and $ent->{domain}) {
                $domain = $ent->{domain};
            } elsif ($site_domain) {
                $domain = $site_domain;
            } else {
                $callback->(
                    {
                        error => [
                            "No domain defined for $net entry in networks table, and no domain defined in site table."
                          ],
                        errorcode => [1]
                    });
                $checkdomain=1;
            }

            if ($ent and $ent->{nameservers})
            {
                $nameservers = $ent->{nameservers};
            }
            else
            {
                if ($sitenameservers) {
                    $nameservers = $sitenameservers;
                } else {
                    $callback->(
                        {
                            warning => [
                            "No $net specific entry for nameservers, and no nameservers defined in site table."
                              ]
                        }
                    );
                }
            }

            # convert <xcatmaster> to nameserver IP
            $nameservers =~ s/<xcatmaster>/$myip/g;

            if (!$ntpservers || ($ntpservers eq '<xcatmaster>'))
            {
                $ntpservers = $myip;
            }

            $nameservers = putmyselffirst($nameservers);
            $ntpservers  = putmyselffirst($ntpservers);
            $logservers  = putmyselffirst($logservers);


            if ($ent and $ent->{tftpserver})
            {
                $tftp = $ent->{tftpserver};
            }
            if (!$tftp || ($tftp eq '<xcatmaster>'))
            {
                $tftp = $myip;
            }

            if ($ent and $ent->{gateway})
            {
                $gateway = $ent->{gateway};

                if ($gateway eq '<xcatmaster>')
                {
                    if (xCAT::NetworkUtils->ip_forwarding_enabled())
                    {
                        $gateway = $myip;
                    }
                    else
                    {
                        $gateway = '';
                    }
                }
            }
            if ($ent and $ent->{dynamicrange})
            {
                unless ($ent->{dhcpserver}
                    and xCAT::NetworkUtils->thishostisnot($ent->{dhcpserver}))
                {    #If specific, only one dhcp server gets a dynamic range
                    $range = join ';', xCAT::DHCP::Range->isc_ranges($ent->{dynamicrange});
                }
            }
            else
            {
                $callback->(
                    {
                        warning => [
                        "No dynamic range specified for $net. If hardware discovery is being used, a dynamic range is required."
                          ]
                    }
                );
            }
            if ($ent and $ent->{mtu})
            {
                $mtu = $ent->{mtu};
            }
        }
        else
        {
            $callback->(
                {
                    error =>
                      ["Unable to open networks table, please run makenetworks"],
                    errorcode => [1]
                }
            );
            return 1;
        }

        if ($^O eq 'aix')
        {
            return gen_aix_net($myip, $net, $mask, $gateway, $tftp,
                $logservers, $ntpservers, $domain,
                $nameservers, $range, $mtu);
        }
        my @netent;

        my $maskn = unpack("N", inet_aton($mask));
        my $netn  = unpack("N", inet_aton($net));
        my $dhcplease = 43200;
        if (defined $::XCATSITEVALS{'dhcplease'} && $::XCATSITEVALS{'dhcplease'} ne "") {
            $dhcplease = $::XCATSITEVALS{'dhcplease'};
        }
        @netent = (
            "  subnet $net netmask $mask {\n",
            "    authoritative;\n",
            "    max-lease-time $dhcplease;\n",
            "    min-lease-time $dhcplease;\n",
            "    default-lease-time $dhcplease;\n"
        );
        if ($gateway)
        {
            my $gaten = unpack("N", inet_aton($gateway));
            if (($gaten & $maskn) == ($maskn & $netn))
            {
                push @netent, "    option routers  $gateway;\n";
            }
            else
            {
                $callback->(
                    {
                        error => [
                        "Specified gateway $gateway is not valid for $net/$mask, must be on same network"
                        ],
                        errorcode => [1]
                    }
                );
            }
        }
        if ($tftp)
        {
            push @netent, "    next-server  $tftp;\n";
        }
        if ($logservers) {
            push @netent, "    option log-servers $logservers;\n";
        } elsif ($myip) {
            push @netent, "    option log-servers $myip;\n";
        }
        if ($ntpservers) {
            push @netent, "    option ntp-servers $ntpservers;\n";
        }
        if ($nameservers)
        {
            push @netent, "    option domain-name \"$domain\";\n";
            push @netent, "    option domain-name-servers  $nameservers;\n";
        }
        if ($mtu)
        {
            push @netent, "    option interface-mtu $mtu;\n";
        }


        #  add domain-search if not sles10 or rh5
        my $osv = xCAT::Utils->osver();
        unless (($osv =~ /^sle[sc]10/) || ($osv =~ /^rh.*5$/)) {

            # want something like "option domain-search "foo.com", "bar.com";"
            my $domainstring = qq~"$domain"~;
            foreach my $dom (@alldomains) {
                chomp $dom;
                if ($dom ne $domain) {
                    $domainstring .= qq~, "$dom"~;
                }
            }

            if ($domain) {
                push @netent, "    option domain-search  $domainstring;\n";
            }
        }
        #for cumulus ZTP process
        push @netent, "    option cumulus-provision-url \"http://$tftp$portsuffix/install/postscripts/cumulusztp\";\n";

        my $ddnserver = $nameservers;
        $ddnserver =~ s/,.*//;
        my $ddnsdomain;
        if ($netcfgs{$net}->{ddnsdomain}) {
            $ddnsdomain = $netcfgs{$net}->{ddnsdomain};
        }
        my $ddns_on = $::XCATSITEVALS{dnshandler} =~ /ddns/ ? 1 : 0;
        my $settings;
        if ($ddns_on) {
            $settings = _omapi_settings();
            return 1 unless $settings;
        }
        push @netent, isc_ddns_zone_statements(
            enabled    => $ddns_on,
            domain     => "$domain.",
            ddnsdomain => $ddnsdomain,
            server     => $ddnserver,
            key_name   => $settings ? $settings->{key_name} : undef,
            zones      => [ getzonesfornet($net, $mask) ],
        );

        my $tmpmaskn = unpack("N", inet_aton($mask));
        my $maskbits = 32;
        while (not($tmpmaskn & 1)) {
            $maskbits--;
            $tmpmaskn = $tmpmaskn >> 1;
        }

        # $lstatements = 'if exists gpxe.bus-id { filename = \"\"; } else if exists client-architecture { filename = \"xcat/xnba.kpxe\"; } '.$lstatements;
        push @netent, @{ xCAT::DHCP::BootPolicy->isc_client_architecture_lines(
                next_server    => $tftp,
                portsuffix     => $portsuffix,
                tftpdir        => $tftpdir,
                net            => $net,
                prefix         => $maskbits,
                loader_present => sub { -e $_[0] },
            ) };

        if ($range) {
            foreach my $singlerange (split /;/, $range) {
                push @netent, "    range dynamic-bootp $singlerange;\n"
            }
        }
        push @netent, "  } # $net\/$mask subnet_end\n";
        splice(@dhcpconf, $idx, 0, @netent);
    }
}

######################################################
# Generate network configuration for aix
######################################################
sub gen_aix_net
{
    my $myip        = shift;
    my $net         = shift;
    my $mask        = shift;
    my $gateway     = shift;
    my $tftp        = shift;
    my $logservers  = shift;
    my $ntpservers  = shift;
    my $domain      = shift;
    my $nameservers = shift;
    my $range       = shift;
    my $mtu         = shift;

    my $idx = 0;
    while ($idx <= $#dhcpconf)
    {
        if ($dhcpconf[$idx] =~ /#Network configuration end\n/)
        {
            last;
        }
        $idx++;
    }

    unless ($dhcpconf[$idx] =~ /#Network configuration end\n/)
    {
        return 1;    #TODO: this is an error condition
    }

    $range =~ s/ /-/;
    my @netent = ("network $net $mask\n{\n");
    if ($gateway)
    {
        if ($gateway eq '<xcatmaster>')
        {
            if (xCAT::NetworkUtils->ip_forwarding_enabled())
            {
                $gateway = $myip;
            }
            else
            {
                $gateway = '';
            }
        }
        if (xCAT::NetworkUtils::isInSameSubnet($gateway, $net, $mask, 1))
        {
            push @netent, "    option 3 $gateway\n";
        }
        else
        {
            $callback->(
                {
                    error => [
                    "Specified gateway $gateway is not valid for $net/$mask, must be on same network"
                    ],
                    errorcode => [1]
                }
            );
        }
    }

    #    if ($tftp)
    #    {
    #        push @netent, "    option 66 $tftp\n";
    #    }
    if ($logservers) {
        $logservers =~ s/,/ /g;
        push @netent, "    option 7 $logservers\n";
    } elsif ($myip) {
        push @netent, "    option 7 $myip\n";
    }
    if ($mtu) {
        push @netent, "    option 26 $mtu\n";
    }
    if ($ntpservers) {
        $ntpservers =~ s/,/ /g;
        push @netent, "    option 42 $ntpservers\n";
    } elsif ($myip) {
        push @netent, "    option 42 $myip\n";
    }
    push @netent, "    option 15 \"$domain\"\n";
    if ($nameservers)
    {
        $nameservers =~ s/,/ /g;
        push @netent, "    option 6 $nameservers\n";
    }
    push @netent, "    subnet $net $range\n    {\n";
    push @netent, "    } # $net/$mask ip configuration end\n";
    push @netent, "} # $net/$mask subnet_end\n\n";

    splice(@dhcpconf, $idx, 0, @netent);
}

sub addnic
{
    if ($::XCATSITEVALS{externaldhcpservers}) { return; }
    my $nic        = shift;
    my $conf       = shift;
    my $firstindex = 0;
    my $lastindex  = 0;
    unless (grep /} # $nic nic_end/, @$conf)
    {    #add a section if not there
            #$restartdhcp=1;
            #print "Adding NIC $nic\n";
        if ($nic eq '!remote!') {
            push @$conf, "#shared-network $nic {\n";
            push @$conf, "#\} # $nic nic_end\n";
        } else {
            push @$conf, "shared-network $nic {\n";
            push @$conf, "\} # $nic nic_end\n";
        }

    }

    #return; #Don't touch it, it should already be fine..
    #my $idx=0;
    #while ($idx <= $#dhcpconf) {
    #  if ($dhcpconf[$idx] =~ /^shared-network $nic {/) {
    #    $firstindex = $idx; # found the first place to chop...
    #  } elsif ($dhcpconf[$idx] =~ /} # $nic network_end/) {
    #    $lastindex=$idx;
    #  }
    #  $idx++;
    #}
    #print Dumper(\@dhcpconf);
    #if ($firstindex and $lastindex) {
    #  splice @dhcpconf,$firstindex,($lastindex-$firstindex+1);
    #}
    #print Dumper(\@dhcpconf);
}

sub writeout
{
    if ($::XCATSITEVALS{externaldhcpservers}) { return; }

    # add the new entries to the dhcp config file
    my $targ;
    open($targ, '>', $dhcpconffile);
    my $idx;
    my $skipone;
    foreach $idx (0 .. $#dhcpconf)
    {
        #avoid writing out empty shared network declarations
        if ($dhcpconf[$idx] =~ /^shared-network/ and $dhcpconf[ $idx + 1 ] =~ /^} .* nic_end/) {
            $skipone = 1;
            next;
        } elsif ($skipone) {
            $skipone = 0;
            next;
        }
        print $targ $dhcpconf[$idx];
    }

    if ($^O eq 'aix')
    {
        # add back any NIM entries that were saved earlier
        if (@aixcfg) {
            foreach $idx (0 .. $#aixcfg)
            {
                print $targ $aixcfg[$idx];
            }
        }
    }
    close($targ);
    @dhcpconf = ();    #dispose of the file contents in memory, no longer needed
    @aixcfg   = ();


    if (@dhcp6conf) {
        open($targ, '>', $dhcp6conffile);
        foreach $idx (0 .. $#dhcp6conf)
        {
            if ($dhcp6conf[$idx] =~ /^shared-network/ and $dhcp6conf[ $idx + 1 ] =~ /^} .* nic_end/) {
                $skipone = 1;
                next;
            } elsif ($skipone) {
                $skipone = 0;
                next;
            }
            print $targ $dhcp6conf[$idx];
        }
        close($targ);
        @dhcp6conf = ();
    }
}

sub _append_omapi_key_config
{
    my ( $config, $settings, $port, $cb, $existing_passwd_table ) = @_;
    my $passwd_table_supplied = @_ > 4;

    push @{$config}, "omapi-port $port;\n";
    push @{$config}, "key $settings->{key_name} {\n";
    push @{$config}, "  algorithm $settings->{algorithm};\n";

    my $passtab = $passwd_table_supplied
      ? $existing_passwd_table
      : xCAT::Table->new( 'passwd', -create => 1 );
    ( my $passent ) =
      $passtab->getAttribs( { key => 'omapi', username => $settings->{key_name} }, 'password' );
    my $secret = encode_base64( genpassword(32) );    #Random from set of  62^32
    chomp $secret;
    if ( $passent && $passent->{password} ) {
        $secret = $passent->{password};
    } else {
        $cb->(
            {
                data =>
                  ["The dhcp server must be restarted for OMAPI function to work"]
            }
        );
        $passtab->setAttribs(
            { key => 'omapi', username => $settings->{key_name} },
            { username => $settings->{key_name}, password => $secret }
        );
    }

    push @{$config}, "  secret \"$secret\";\n";
    push @{$config}, "};\n";
    push @{$config}, "omapi-key $settings->{key_name};\n";
}

sub newconfig6 {
    if ($::XCATSITEVALS{externaldhcpservers}) { return; }

    my $settings = _omapi_settings();
    return 1 unless $settings;

    #phase 1, basic working
    #phase 2, ddns too, evaluate other stuff from dhcpv4 as applicable
    push @dhcp6conf, "#xCAT generated dhcp configuration\n";
    push @dhcp6conf, "\n";
    push @dhcp6conf, "ddns-update-style interim;\n";
    push @dhcp6conf, "ignore client-updates;\n";

    #    push @dhcp6conf, "update-static-leases on;\n";
    _append_omapi_key_config( \@dhcp6conf, $settings, 7912, $callback );

    #that is all for pristine ipv6 config
}

sub newconfig
{
    if ($::XCATSITEVALS{externaldhcpservers}) { return; }
    return newconfig_aix() if ($^O eq 'aix');

    my $settings = _omapi_settings();
    return 1 unless $settings;

    # This function puts a standard header in and enough to make omapi work.
    my $passtab = xCAT::Table->new('passwd', -create => 1);
    push @dhcpconf, "#xCAT generated dhcp configuration\n";
    push @dhcpconf, "\n";
    push @dhcpconf, "option conf-file code 209 = text;\n";
    push @dhcpconf, "option space isan;\n";
    push @dhcpconf, "option isan-encap-opts code 43 = encapsulate isan;\n";
    push @dhcpconf, "option isan.iqn code 203 = string;\n";
    push @dhcpconf, "option isan.root-path code 201 = string;\n";
    push @dhcpconf, "option space gpxe;\n";
    push @dhcpconf, "option gpxe-encap-opts code 175 = encapsulate gpxe;\n";
    push @dhcpconf, "option gpxe.bus-id code 177 = string;\n";
    push @dhcpconf, @{ xCAT::DHCP::BootPolicy->isc_ipxe_feature_option_lines() };
    push @dhcpconf, "option user-class-identifier code 77 = string;\n";
    push @dhcpconf, "option gpxe.no-pxedhcp code 176 = unsigned integer 8;\n";
    push @dhcpconf, "option tcode code 101 = text;\n";

    push @dhcpconf, "option iscsi-initiator-iqn code 203 = string;\n"; #Only via gPXE, not a standard
    push @dhcpconf, "ddns-update-style interim;\n";

    # A node moved to another rack comes up asking for the address it held
    # there. Silence leaves it retrying an address it can never have; a DHCPNAK
    # tells it to start over now.
    #
    # Each subnet says "authoritative" as well, but that is read from the subnet
    # the requested address belongs to -- and the point of this case is that it
    # belongs to none of them. Only the global statement covers it.
    push @dhcpconf, "authoritative;\n";
    push @dhcpconf, "ignore client-updates;\n"; #Windows clients like to do all caps, very un xCAT-like

    #    push @dhcpconf, "update-static-leases on;\n"; #makedns rendered optional
    push @dhcpconf,
      "option client-architecture code 93 = unsigned integer 16;\n";
    if ($::XCATSITEVALS{timezone}) {
        push @dhcpconf, "option tcode \"" . $::XCATSITEVALS{timezone} . "\";\n";
    }
    push @dhcpconf, "option gpxe.no-pxedhcp 1;\n";
    push @dhcpconf, "option www-server code 114 = string;\n";
    push @dhcpconf, "option cumulus-provision-url code 239 = text;\n";
    push @dhcpconf, "\n";
    _append_omapi_key_config( \@dhcpconf, $settings, 7911, $callback, $passtab );
    push @dhcpconf, @{ xCAT::DHCP::BootPolicy->isc_pxe_lease_class_lines() };
}

sub newconfig_aix
{
    push @dhcpconf, "#xCAT generated dhcp configuration\n";
    push @dhcpconf, "\n";

    #push @dhcpconf, "numLogFiles 4\n";
    #push @dhcpconf, "logFileSize 100\n";
    #push @dhcpconf, "logFileName /var/log/dhcpsd.log\n";
    #push @dhcpconf, "logItem SYSERR\n";
    #push @dhcpconf, "logItem OBJERR\n";
    #push @dhcpconf, "logItem PROTERR\n";
    #push @dhcpconf, "logItem WARNING\n";
    #push @dhcpconf, "logItem EVENT\n";
    #push @dhcpconf, "logItem ACTION\n";
    #push @dhcpconf, "logItem INFO\n";
    #push @dhcpconf, "logItem ACNTING\n";
    #push @dhcpconf, "logItem TRACE\n";

    push @dhcpconf, "leaseTimeDefault 43200 seconds\n";
    push @dhcpconf, "#Network configuration begin\n";
    push @dhcpconf, "#Network configuration end\n";
}


sub genpassword
{

    #Generate a pseudo-random password of specified length
    my $length   = shift;
    my $password = '';
    my $characters =
      'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ01234567890';
    srand;    #have to reseed, rand is not rand otherwise
    while (length($password) < $length)
    {
        $password .= substr($characters, int(rand 63), 1);
    }
    return $password;
}

1;
