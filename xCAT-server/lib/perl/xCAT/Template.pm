#!/usr/bin/perl
# IBM(c) 2007 EPL license http://www.eclipse.org/legal/epl-v10.html
use xCAT::TZUtils;
use xCAT::WinUtils;

package xCAT::Template;
use strict;
use xCAT::Table;
use File::Basename;
use File::Path;

#use Data::Dumper;
use Sys::Syslog;
use xCAT::ADUtils;    #to allow setting of one-time machine passwords
use xCAT::Utils;
use xCAT::HTTPUtils ();
use xCAT::TableUtils;
use xCAT::NetworkUtils;
use xCAT::SvrUtils;
use xCAT::PasswordUtils;
use xCAT::MsgUtils;
use xCAT::SELinux;
use XML::Simple;
use JSON ();

BEGIN
{
    $::XCATROOT = $ENV{'XCATROOT'} ? $ENV{'XCATROOT'} : '/opt/xcat';
}



my $netdnssupport = eval {
    require Net::DNS;
    1;
};

my $tmplerr;
my $table;
my $key;
my $field;
my $idir;
my $node;
my $master;
my $master_uri_host;
# 'our', not 'my', so a test can set it: the subiquity netplan helpers below read it and
# nothing else in this file needs it to be lexical.
our $node_ipv6_only;
my $template_os;
my $httpportsuffix;
my %loggedrealms;
my $lastmachinepassdata;
my $localadminenabled; #indicate whether Windows template has local logins enabled or not
my %tab_replacement = (
    "noderes:nfsserver"  => "noderes:xcatmaster",
    "noderes:tftpserver" => "noderes:xcatmaster",
);

sub httpport_suffix {
    my $httpport = shift;
    $httpport = "80" unless defined $httpport and length $httpport;
    return xCAT::HTTPUtils::httpport_suffix($httpport);
}

#-------------------------------------------------------------------------------

=head3 _sles_media_url

    The media_url of an autoyast add-on product.

    Arguments:
        $node_ipv6_only  - whether the node has no IPv4 address
        $master_host     - the master host, already bracketed when it is IPv6
        $httpportsuffix  - the port suffix, empty on port 80
        $pkgdir          - the package directory
    Returns:
        the URL YaST installs the product from.

    The table substitution writes the address of the management node as it
    stands, and "http://2001:db8::1//install" is not a URL YaST can read. A node
    that has IPv4 keeps the substitution, which service nodes rely on.

=cut

#-------------------------------------------------------------------------------
sub _sles_media_url {
    my ($node_ipv6_only, $master_host, $httpportsuffix, $pkgdir) = @_;

    my $host = $node_ipv6_only ? $master_host : '#TABLE:noderes:$NODE:nfsserver#';
    return "http://$host$httpportsuffix/$pkgdir";
}

sub _dynamic_kickstart_network
{
    my ($suffix, $ipv6_only) = @_;
    my $network = "dhcp --device=$suffix";
    $network .= " --noipv4 --ipv6=dhcp" if $ipv6_only;
    return $network;
}

# The IPv6 resolvers of a node. site.nameservers holds one list for the whole cluster, so an
# IPv6-only node can be given the IPv4 resolver of another network. It cannot reach that
# resolver, and an unreachable server in resolv.conf makes every lookup wait for its timeout.
#
# '<xcatmaster>' is the management node, which runs named. It stands in when the cluster
# configures no IPv6 resolver, because a node with none writes no resolv.conf at all. It is not
# the gateway: a cluster whose gateway is a separate router would be given a resolver that
# answers nothing, and a cluster with no gateway would be given none at all.
#
# A management node with no address on the network of the node yields no resolver, rather than
# a guess.
sub _ipv6_nameservers_for_node
{
    my ($candidate) = @_;

    my %nameservers = %{ xCAT::NetworkUtils->getNodeNameservers([$candidate]) };
    my @resolvers;
    foreach my $nameserver (split(/,/, $nameservers{$candidate} // '')) {
        next unless length($nameserver);
        my $resolved = xCAT::NetworkUtils->ipv6_server_for_node($candidate, $nameserver);
        push @resolvers, $resolved
          if defined($resolved) && index($resolved, ':') >= 0;
    }
    return @resolvers if @resolvers;

    my $master6 = xCAT::NetworkUtils->ipv6_server_for_node($candidate, '<xcatmaster>');
    return ($master6) if defined($master6) && index($master6, ':') >= 0;
    return ();
}

sub _static_kickstart_network6
{
    my ($candidate, $suffix) = @_;
    my ($ipaddr, $hostname, $gateway, $prefix) =
      xCAT::NetworkUtils->getNodeNetworkCfg6($candidate);

    unless ($ipaddr && defined($prefix)) {
        $tmplerr = "Cannot resolve the static IPv6 network configuration of $candidate";
        return;
    }

    if (defined($gateway) && length($gateway)) {
        $gateway = xCAT::NetworkUtils->ipv6_server_for_node($candidate, $gateway);
        unless ($gateway) {
            $tmplerr = "Cannot resolve the IPv6 gateway of $candidate";
            return;
        }
    }

    my $network = "static --device=$suffix --activate --noipv4 --ipv6=$ipaddr/$prefix";
    $network .= " --ipv6gateway=$gateway" if defined($gateway) && length($gateway);
    $network .= " --hostname=$hostname" if defined($hostname) && length($hostname);

    my @nameserver_ips = _ipv6_nameservers_for_node($candidate);
    $network .= " --nameserver=" . join(',', @nameserver_ips) if @nameserver_ips;

    return $network;
}


sub subvars {
    my $self = shift;
    my $inf  = shift;
    my $outf = shift;
    $tmplerr = undef;    #clear tmplerr since we are starting fresh
    $node    = shift;
    $node_ipv6_only = xCAT::NetworkUtils->node_is_ipv6_only($node);
    my $pkglistfile      = shift;
    my $media_dir        = shift;
    my $platform         = shift;
    my $partitionfileval = shift;
    my $tmpl_hash = shift;
    my %namedargs = @_; #further expansion of this function will be named arguments, should have happened sooner.
    $template_os = $namedargs{os};

    unless ($namedargs{reusemachinepass}) {
        $lastmachinepassdata->{password} = "";
    }
    my $outh;
    my $inh;
    $idir = dirname($inf);
    open($inh, "<", $inf);
    unless ($inh) {
        return "Unable to open $inf, aborting";
    }
    mkpath(dirname($outf));
    open($outh, ">", $outf);
    unless ($outh) {
        return "Unable to open $outf for writing/creation, aborting";
    }
    my $inc;

    #First load input into memory..
    while (<$inh>) {
        $inc .= $_;
    }
    close($inh);

    #the logic to determine the $ENV{XCATMASTER} confirm to the following priority(from high to low):
    ## 1, the "xcatmaster" attribute of the node
    ## 2, the ip address of the mn/sn facing the compute node
    ## 3, the site.master
    $master = undef;
    $master_uri_host = undef;

    #the "xcatmaster" attribute of the node
    if ($tmpl_hash->{'xcatmaster'}) {
        $master = $tmpl_hash->{'xcatmaster'};
    }

    unless ($master) {

        #the ip address of the mn facing the compute node
        my $ipfn;
        my @ipfnd = $node_ipv6_only
          ? xCAT::NetworkUtils->my_ip_facing_family($node, 6)
          : xCAT::NetworkUtils->my_ip_facing($node);
        unless ($ipfnd[0]) { $ipfn = $ipfnd[1]; }
        if ($ipfn) {
            $master = $ipfn;
        }
    }

    unless ($master) {

        #the site.master
        my @masters = xCAT::TableUtils->get_site_attribute("master");
        my $tmp     = $masters[0];
        if (defined($tmp)) {
            $master = $tmp;
        }
    }

    unless ($master) {
        $tmplerr = "Unable to identify master for $node";
        return;
    }

    $ENV{XCATMASTER} = $master;
    my $ipaddr = $node_ipv6_only
      ? xCAT::NetworkUtils->ipv6_server_for_node($node, $master)
      : xCAT::NetworkUtils->getipaddr($master);
    unless ($ipaddr) {
        $tmplerr = "Unable to resolve master \"$master\" to an IP address for $node";
        return;
    }
    $ENV{MASTER_IP} = "$ipaddr";
    $master_uri_host = $node_ipv6_only
      ? xCAT::NetworkUtils->format_uri_host($ipaddr)
      : $master;

    my @nodestatus = xCAT::TableUtils->get_site_attribute("nodestatus");
    my $tmp        = $nodestatus[0];
    if (defined($tmp)) {
        $ENV{NODESTATUS} = $tmp;
    }
    $ENV{PERSKCMDLINE} = getPersistentKcmdline($node);

    my $installroot;
    $installroot = xCAT::TableUtils->get_site_attribute("installdir");
    if (!defined($installroot)) {
        $installroot = "/install";
    }
    $ENV{INSTALLDIR} = $installroot;

    my $httpport;
    $httpport = xCAT::TableUtils->get_site_attribute("httpport");
    if (!defined($httpport)) {
        $httpport = "80";
    }
    $ENV{HTTPPORT} = $httpport;

    $httpportsuffix = httpport_suffix($httpport);
    #replace the env with the right value so that correct include files can be found
    $inc =~ s/#ENV:([^#]+)#/envvar($1)/eg;
    my $res;
    if ($pkglistfile) {

        #substitute the tag #INCLUDE_DEFAULT_PKGLIST# with package file name (for full install of  rh, centos,SL, esx fedora)
        $inc =~ s/#INCLUDE_DEFAULT_PKGLIST#/#INCLUDE:$pkglistfile#/g;

        #substitute the tag #INCLUDE_DEFAULT_PKGLIST_S# with package file name (for full install of sles)
        #substitute the tag #INCLUDE_DEFAULT_PERNLIST_S# with package file name (for full install sles
        #substitute the tag #INCLUDE_DEFAULT_RMPKGLIST_S# with package file name (for full install sles)
        $inc =~ s/#INCLUDE_DEFAULT_PKGLIST_S#/#INCLUDE_PKGLIST:$pkglistfile#/g;
        $inc =~ s/#INCLUDE_DEFAULT_PTRNLIST_S#/#INCLUDE_PTRNLIST:$pkglistfile#/g;
        $inc =~ s/#INCLUDE_DEFAULT_RMPKGLIST_S#/#INCLUDE_RMPKGLIST:$pkglistfile#/g;
    }

    # An Agama profile is JSON, so its lists are JSON string items, not XML elements.
    if ($inc =~ /#INCLUDE_DEFAULT_(?:PKGLIST|PTRNLIST)_JSON#/) {
        my @records;
        if ($pkglistfile) {
            require xCAT::Postage;
            @records = xCAT::Postage->get_pkglist_records($pkglistfile);
            if (my ($bad) = grep { /^#INCLUDEBAD:/ } @records) {
                $bad =~ s/^#INCLUDEBAD:(.*)#$/$1/;
                return $bad;
            }
        }
        $inc =~ s/#INCLUDE_DEFAULT_PKGLIST_JSON#/agama_json_items(0, @records)/eg;
        $inc =~ s/#INCLUDE_DEFAULT_PTRNLIST_JSON#/agama_json_items(1, @records)/eg;
    }

    # osimage environvar reaches apt-get through ospkgs alone, so such an image installs its list there,
    # and its pkgdir mirrors, which may need those variables too, stay out of the installer's sources
    my $environvar_set = ( $namedargs{environvar} // '' ) =~ /\S/;
    my $installer_pkgdirs = $environvar_set ? undef : $namedargs{pkgdirs};
    my @autoinstall;
    if (("ubuntu" eq $platform) || ("debian" eq $platform)) {

        # since debian/ubuntu uses a preseed file instead of a kickstart file, pkglist
        # must be included via simple string replacement instead of using includefile()

        # the first line of $pkglistfile is the space-delimited package list
        # the additional lines are considered preseed directives and included as is

        if ($pkglistfile) {
            my $allpkglist = xCAT::Postage->get_pkglist_tex($pkglistfile);
            if ($allpkglist =~ /#INCLUDEBAD:(.*)#/) {
                return "$1";
            }
            @autoinstall = ubuntu_autoinstall_packages( xCAT::Postage->get_pkglist_records($pkglistfile) ) unless $environvar_set;
            $allpkglist =~ s/,/ /g;
            $inc =~ s/#INCLUDE_DEFAULT_PKGLIST_PRESEED#/$allpkglist/g;

        } else {

            # handle no $pkglistfile
            $inc =~ s/#INCLUDE_DEFAULT_PKGLIST_PRESEED#//g;
        }
    }

    #if user specify the partion file, replace the default partition strategy
    my $partcontent;
    my $diskcontent;
    my $configcontent;
    my $scriptflag       = 0;
    my $partscriptflag   = 0;
    my $diskscriptflag   = 0;
    my $configscriptflag = 0;
    my $preseedflag      = 0;
    my $configfile;
    my $partitionfile;
    my $diskfile;
    my @partitionfilelist = split(/,/, $partitionfileval);

    foreach my $filepath (@partitionfilelist) {
        $scriptflag = 0;
        if ($filepath =~ /^s:(.*)/) {
            $scriptflag = 1;
            $filepath   = $1;
        }

        # The last entry of each kind wins, with its own s: prefix.
        if ($filepath =~ /^d:(.*)/) {
            $diskfile       = $1;
            $diskscriptflag = $scriptflag;
        } elsif ($filepath =~ /^c:(.*)/) {
            $configfile       = $1;
            $configscriptflag = $scriptflag;
        } elsif ($filepath) {
            $partitionfile  = $filepath;
            $partscriptflag = $scriptflag;
        }
    }

    if ($configfile) {
        if (-r $configfile) {
            open($inh, "<", $configfile);
            while (<$inh>) {
                $configcontent .= $_;
            }
            close($inh);
        }

        # append the partition file into the $inc to do the replacement
        $inc .= "\nFFFFFFFFFFFFPARTITIONCONFIGFILESTART\n" . $configcontent . "\nFFFFFFFFFFFFPARTITIONCONFIGFILEEND\n";
    }

    if ($diskfile) {
        if (-r $diskfile) {
            open($inh, "<", $diskfile);
            while (<$inh>) {
                $diskcontent .= $_;
            }
            close($inh);
        }

        # append the partition file into the $inc to do the replacement
        $inc .= "\nFFFFFFFFFFFFPARTITIONDISKFILESTART\n" . $diskcontent . "\nFFFFFFFFFFFFPARTITIONDISKFILEEND\n";
    }

    if ($partitionfile) {

        if ($inc =~ /#XCA_PARTMAN_RECIPE_SCRIPT#/) {
            $preseedflag = 1;
        }

        if (-r $partitionfile) {
            open($inh, "<", $partitionfile);
            while (<$inh>) {
                $partcontent .= $_;
            }
            close($inh);
        }

        # append the partition file into the $inc to do the replacement
        $inc .= "\nFFFFFFFFFFFFPARTITIONFILESTART\n" . $partcontent . "\nFFFFFFFFFFFFPARTITIONFILEEND\n";
    }


    #do *all* includes, recursive for all
    my $doneincludes = 0;
    while (not $doneincludes) {
        $doneincludes = 1;
        $inc =~ s/#ENV:([^#]+)#/envvar($1)/eg; # handle the variable in #INCLUDE
        if ($inc =~ /#INCLUDE_PKGLIST:[^\n]+#/) {

            # get in this section but might not do the replace since it needs wait
            # for the replace of sting inside the #INCLUDE_PKGLIST:xx#
            $doneincludes = 0;
            $inc =~ s/#INCLUDE_PKGLIST:([^#^\n]+)#/includefile($1, 0, 1)/eg;
        }
        if ($inc =~ /#INCLUDE_PTRNLIST:[^\n]+#/) {
            $doneincludes = 0;
            $inc =~ s/#INCLUDE_PTRNLIST:([^#^\n]+)#/includefile($1, 0, 2)/eg;
        }
        if ($inc =~ /#INCLUDE_RMPKGLIST:[^\n]+#/) {
            $doneincludes = 0;
            $inc =~ s/#INCLUDE_RMPKGLIST:([^#^\n]+)#/includefile($1, 0, 3)/eg;
        }
        if ($inc =~ /#INCLUDE:[^\n]+#/) {
            $doneincludes = 0;
            $inc =~ s/#INCLUDE:([^#^\n]+)#/includefile($1, 0, 0)/eg;
        }


        #support multiple paths of osimage in rh/sles diskfull installation
        my @pkgdirs;
        if (defined($media_dir)) {
            @pkgdirs = split(",", $media_dir);
            my $source;
            my $source_in_pre;
            my $writerepo;
            my $c = 0;
            my $space10 = " " x 10;
            my $space12 = " " x 12;
            my $nextserver_url_var = $node_ipv6_only ? '$nextserver_uri_host' : '$nextserver';
            foreach my $pkgdir (@pkgdirs) {
                if ($platform =~ /^(rh|SL|centos|alma|ol|fedora|rocky|openeuler)$/) {
                    if ($c == 0) {
                        # After some tests, if we put the repo in  pre scripts in the kickstart like for rhels6.x
                        # the rhels5.9 will not be installed successfully. So put in kickstart directly.
                        $source_in_pre .= 'nextserver_uri_host="[$nextserver]"' . "\n" if $node_ipv6_only;
                        $source_in_pre .= "echo 'url --url http://'$nextserver_url_var'$httpportsuffix/$pkgdir' >> /tmp/repos";
                        $source .= "url --url http://#TABLE:noderes:\$NODE:nfsserver#$httpportsuffix/$pkgdir\n"; #For rhels5.9
                    } else {
                        $source_in_pre .= "\necho 'repo --name=pkg$c --baseurl=http://'$nextserver_url_var'$httpportsuffix/$pkgdir' >> /tmp/repos";
                        $source .= "repo --name=pkg$c --baseurl=http://#TABLE:noderes:\$NODE:nfsserver#$httpportsuffix/$pkgdir\n"; #for rhels5.9
                    }
                    my $distrepofile="$installroot/postscripts/repos/$pkgdir/local-repository.tmpl";
                    if( -f "$distrepofile" and -s "$distrepofile"){
                        my $repofd;
                        my $repo_in_post;
                        local $/=undef;
                        open($repofd,"<","$distrepofile");
                        $repo_in_post = <$repofd>;
                        close($repofd);
                        $repo_in_post =~ s#baseurl=#baseurl=http://$master_uri_host$httpportsuffix/#g;
                        $writerepo .= "\ncat >/etc/yum.repos.d/local-repository-$c.repo << 'EOF'\n";
                        $writerepo .="$repo_in_post\n";
                        $writerepo .="EOF\n";
                    }
                } elsif ($platform =~ /^(sles|suse)/ or xCAT::SvrUtils::opensuse_leap_sle_os($platform)) {
                    my $http = _sles_media_url($node_ipv6_only, $master_uri_host, $httpportsuffix, $pkgdir);
                    $source .= "         <listentry>
               <media_url>$http</media_url>
               <product>SuSE-Linux-pkg$c</product>
               <product_dir>/</product_dir>
               <ask_on_error config:type=\"boolean\">false</ask_on_error> <!-- available since openSUSE 11.0 -->
               <name>SuSE-Linux-pkg$c</name> <!-- available since openSUSE 11.1/SLES11 (bnc#433981) -->
             </listentry>";
                    $source_in_pre .= "<listentry><media_url>http://'\$nextserver'$httpportsuffix$pkgdir</media_url><product>SuSE-Linux-pkg$c</product><product_dir>/</product_dir><ask_on_error config:type=\"boolean\">false</ask_on_error><name>SuSE-Linux-pkg$c</name></listentry>";
                } elsif ($platform =~ /^sle15*/) {
                    if ( -d "$pkgdir") {
                        opendir(DIR,$pkgdir);
                        my @subpkgdir=grep(!/\.\.?$|^media.1$/, readdir DIR);
                        foreach my $subdir (@subpkgdir){
                            my $product_name = _sle15_install_product_name($subdir);
                            my $product_dir = $subdir;
                            if (defined($product_name) && defined($product_dir)){
                                $source .="<listentry>\n$space12<media_url>http://XCATNEXTSERVERHOOK$httpportsuffix$pkgdir</media_url>\n$space12<product>$product_name</product>\n$space12<product_dir>/$product_dir</product_dir>\n$space12</listentry>\n$space10";
                            } 
                        }
                    }
                }
                $c++;
            }
            $source =~ s/\s+$//; # trim end of string
            $inc =~ s/#INSTALL_SOURCES#/$source/g;
            $inc =~ s/#INSTALL_SOURCES_IN_PRE#/$source_in_pre/g;
            if (("ubuntu" eq $platform) || ("debian" eq $platform)) {
                $inc =~ s/#INCLUDE_OSIMAGE_PKGDIR#/$pkgdirs[-1]/;
                $inc =~ s/#UBUNTU_SUBIQUITY_APT_CONFIG#/ubuntu_subiquity_apt_config($media_dir, $namedargs{osarch}, $installer_pkgdirs)/eg;
            }
            $inc =~ s/#WRITEREPO#/$writerepo/g;
        }

        #ok, now do everything else..
        my $shortname = $node;
        $shortname =~ s/\..*//;
        $inc =~ s/#TABLE:([^:]+):([^:]+):([^#]+)#/tabdb($1,$2,$3)/eg;
        $inc =~ s/#TABLEBLANKOKAY:([^:]+):([^:]+):([^#]+)#/tabdb($1,$2,$3,'1')/eg;
        $inc =~ s/#INCLUDE_NOP:([^#^\n]+)#/includefile($1,1,0)/eg;
        $inc =~ s/#XCATVAR_JSON:([^#]+)#/json_string(envvar($1))/eg;
        $inc =~ s/#XCATVAR:([^#]+)#/envvar($1)/eg;
        $inc =~ s/#ENV:([^#]+)#/envvar($1)/eg;
        $inc =~ s/#UBUNTU_SUBIQUITY_APT_CONFIG#/ubuntu_subiquity_apt_config($media_dir, $namedargs{osarch}, $installer_pkgdirs)/eg;
        # in the include pass, so a template that includes the stock Subiquity one gets its list as well
        $inc =~ s/^((?:[ \t]*- [^\n]*\n)*)([ \t]*)- #INCLUDE_DEFAULT_PKGLIST_AUTOINSTALL#[ \t]*\n/$1 . ubuntu_autoinstall_items($2, $1, \@autoinstall)/meg;
        $inc =~ s/#SUBIQUITYINSTALLNIC#/subiquity_install_nic()/eg;
        $inc =~ s/#SUBIQUITYINSTALLMAC#/subiquity_install_mac()/eg;
        $inc =~ s/#SUBIQUITYINSTALLMATCH:(\d+)#/subiquity_install_match($1)/eg;
        $inc =~ s/#SUBIQUITYDHCP:(\d+)#/subiquity_dhcp_keys($1)/eg;
        $inc =~ s/#SUBIQUITYTARGETDHCP#/subiquity_target_dhcp_keys()/eg;
        $inc =~ s/#MACHINEPASSWORD#/machinepassword()/eg;
        $inc =~ s/#CRYPT:([^:]+):([^:]+):([^#]+)#/crydb($1,$2,$3)/eg;
        $inc =~ s/#CRYPTORLOCKED:([^:]+):([^:]+):([^#]+)#/crydb_or_locked($1,$2,$3)/eg;
        $inc =~ s/#COMMAND:([^#]+)#/command($1)/eg;
        $inc =~ s/#KICKSTARTNET#/kickstartnetwork($platform)/eg;
        if ($inc =~ /#SELINUX(?:MODE|RELABEL)#/) {
            my $selinux = xCAT::SELinux->node_modes([$node])->{$node};
            $inc =~ s/#SELINUXMODE#/$selinux/g;
            my $relabel = xCAT::SELinux->kickstart_relabel($selinux);
            $inc =~ s/#SELINUXRELABEL#/$relabel/g;
        }
        $inc =~ s/#MIRRORSPEC#/mirrorspec()/eg;
        $inc =~ s/#YAST2NET#/yast2network()/eg;
        $inc =~ s/#YAST2NET6#/yast2network6()/eg;
        $inc =~ s/#KICKSTARTBOOTLOADER#/kickstartbootloader()/eg;
        $inc =~ s/#ESXIPV6SETUP#/esxipv6setup()/eg;
        $inc =~ s/#WINTIMEZONE#/xCAT::TZUtils::get_wintimezone()/eg;
        $inc =~ s/#WINPRODKEY:([^#]+)#/get_win_prodkey($1)/eg;
        $inc =~ s/#WINNETCFG#/windows_net_cfg()/eg;
        $inc =~ s/#WINADJOIN#/windows_join_data()/eg;
        $inc =~ s/#WINPOSTSCRIPTS#/windows_postscripts()/eg;
        $inc =~ s/#WINDNSCFG#/windows_dns_cfg()/eg;
        $inc =~ s/#WINACCOUNTDATA#/windows_account_data()/eg;
        $inc =~ s/#WINDISABLENULLADMIN#/windows_disable_null_admin()/eg;
        $inc =~ s/#MANAGEDADDRESSMODE#/managed_address_mode($node)/eg;
        $inc =~ s/#HOSTNAME#/$node/g;
        $inc =~ s/#SHORTNAME#/$shortname/g;
        $inc =~ s/#GETNODEDOMAIN:([^#]+)#/get_node_domain($1)/eg;
        $inc =~ s/#GETPRINICMAC:([^#]+)#/xCAT::Utils::parseMacTabEntry(tabdb("mac",$1,"mac"),$1)/eg;
        $inc =~ s/#COLONHTTPPORT#/$httpportsuffix/eg;
        # The master as a URI host: bracketed when it is an IPv6 literal, so a URL built in a
        # template can carry it. #XCATVAR:XCATMASTER# is the bare value and stays that way,
        # because bash reads /dev/tcp/<host>/<port> with no brackets.
        $inc =~ s/#MASTERURIHOST#/$master_uri_host/eg;

        if (($::XCATSITEVALS{xcatdebugmode} eq "1") or ($::XCATSITEVALS{xcatdebugmode} eq "2")) {
            $inc =~ s/#UNCOMMENTOENABLEDEBUGPORT#//g;
        }

        if ($::XCATSITEVALS{xcatdebugmode} eq "2") {
            $inc =~ s/#UNCOMMENTOENABLESSH#/ /g;
        }

        my $sles_sdk_media = "http://" . $tmpl_hash->{tftpserver}.$httpportsuffix . $media_dir . "/sdk1";

        $inc =~ s/#SLES_SDK_MEDIA#/$sles_sdk_media/eg;

        if ($partitionfile && $doneincludes) {

            #the content of the specified file is a script which can write partition definition into /tmp/partitionfile
            # split the partition file out from the $inc
            ($inc, $partcontent) = split(/FFFFFFFFFFFFPARTITIONFILESTART\n/, $inc);
            ($partcontent, $res) = split(/\nFFFFFFFFFFFFPARTITIONFILEEND/, $partcontent);
            $inc .= $res;
            if ($partscriptflag or $preseedflag) {

                # since the whole partition file needs be packaged in %pre first and generate an executable file at running time,
                # all the special chars like ',",%,\ need be kept, we have to use the base64 coding to code it and put it in
                # %pre and decode it out during the running time.
                use MIME::Base64;
                $partcontent = encode_base64($partcontent);
                $partcontent =~ s/\n//g;

                #for redhat/sl/centos/kvm/fedora
                if ($inc =~ /#XCAT_PARTITION_START#/) {

                    # Put the base64 coded partitionfile into %pre part
                    $partcontent = "cat > /tmp/partscript.enc << EOFEOF\n" . $partcontent . "\nEOFEOF\n";
                    $partcontent .= "rm -rf /tmp/partitionfile\n";

                    # Put the code to decode the partitionfile
                    # A traced decode prints the partition data, which can hold a passphrase.
                    $partcontent .= "(set +x; base64decode</tmp/partscript.enc >/tmp/partscript)\n";
                    $partcontent .= "chmod 755 /tmp/partscript\n";
                    $partcontent .= "/tmp/partscript\n";

                    #replace the #XCA_PARTITION_SCRIPT#
                    $inc =~ s/#XCA_PARTITION_SCRIPT#/$partcontent/;
                }

                #for sles/suse
                elsif ($inc =~ /<!-- XCAT-PARTITION-START -->/) {
                    my $tempstr = "<drive><device>XCATPARTITIONTEMP</device></drive>";
                    $inc =~ s/<!-- XCAT-PARTITION-START -->[\s\S]*<!-- XCAT-PARTITION-END -->/$tempstr/;

                    # Put the base64 coded partitionfile into %pre part
                    $partcontent = "cat > /tmp/partscript.enc << EOFEOF\n" . $partcontent . "\nEOFEOF\n";

                    # Put the code to decode the partitionfile
                    $partcontent .= "perl -ne 'use MIME::Base64; print decode_base64(\$_)' </tmp/partscript.enc > /tmp/partscript\n";
                    $partcontent .= "chmod 755 /tmp/partscript\n";
                    $partcontent .= "/tmp/partscript\n";
                    $inc =~ s/#XCA_PARTITION_SCRIPT#/$partcontent/;
                }

                #for ubuntu
                elsif ($inc =~ /#XCA_PARTMAN_RECIPE_SCRIPT#/) {

                    # Put the base64 coded partitionfile into %pre part
                    $partcontent = "cat > /tmp/partscript.enc << EOFEOF\n" . $partcontent . "\nEOFEOF\n";
                    if ($partscriptflag) {

                        # Put the code to decode preseed script and run it to generate pressed recipe file
                        #$partcontent .= "python -c 'import base64; print base64.b64decode(open(\"/tmp/partscript.enc\",\"rb\").read())' >/tmp/partscript\n";
                        $partcontent .= "base64decode</tmp/partscript.enc >/tmp/partscript\n";
                        $partcontent .= "chmod 755 /tmp/partscript\n";
                        $partcontent .= "/tmp/partscript\n";
                    } else {

                        # Put the code to decode the preseed recipe file
                        #$partcontent .= "python -c 'import base64; print base64.b64decode(open(\"/tmp/partscript.enc\",\"rb\").read())' >/tmp/partitionfile\n";
                        $partcontent .= "base64decode</tmp/partscript.enc >/tmp/partitionfile\n";

                    }

                    #replace the #XCA_PARTMAN_RECIPE_SCRIPT#
                    $inc =~ s/#XCA_PARTMAN_RECIPE_SCRIPT#/$partcontent/;
                }
            }
            else {
                $partcontent =~ s/\s$//;
                if ($inc =~ /#XCAT_PARTITION_START#/) {

                    # %pre and decode it out during the running time.
                    use MIME::Base64;
                    $partcontent = encode_base64($partcontent);
                    $partcontent =~ s/\n//g;

                    # Put the base64 coded partitionfile into %pre part
                    $partcontent = "cat > /tmp/partitionfile.enc << EOFEOF\n" . $partcontent . "\nEOFEOF\n";
                    $partcontent .= "rm -rf /tmp/partitionfile\n";

                    # Put the code to decode the partitionfile
                    # A traced decode prints the partition data, which can hold a passphrase.
                    $partcontent .= "(set +x; base64decode</tmp/partitionfile.enc >/tmp/partitionfile)\n";

                    #replace the #XCA_PARTITION_SCRIPT#
                    $inc =~ s/#XCA_PARTITION_SCRIPT#/$partcontent/;
                }
                elsif ($inc =~ /<!-- XCAT-PARTITION-START -->/) {
                    $inc =~ s/<!-- XCAT-PARTITION-START -->[\s\S]*<!-- XCAT-PARTITION-END -->/$partcontent/;
                }
            }
        }


        if ($diskfile && $doneincludes) {

            # The content of the specified file is the disknames to partition or a script which can write disk names into /tmp/xcat.install_disk
            # split the disk file out from the $inc
            ($inc, $diskcontent) = split(/FFFFFFFFFFFFPARTITIONDISKFILESTART\n/, $inc);
            ($diskcontent, $res) = split(/\nFFFFFFFFFFFFPARTITIONDISKFILEEND/, $diskcontent);
            $inc .= $res;

            # since the whole partition file needs be packaged in %pre first and generate an executable file at running time,
            # all the special chars like ',",%,\ need be kept, we have to use the base64 coding to code it and put it in
            # %pre and decode it out during the running time.
            use MIME::Base64;
            $diskcontent = encode_base64($diskcontent);
            $diskcontent =~ s/\n//g;

            if ($inc =~ /#XCA_PARTMAN_DISK_SCRIPT#/) {

                # Put the base64 coded disk file/script into %pre part
                $diskcontent = "cat > /tmp/diskscript.enc << EOFEOF\n" . $diskcontent . "\nEOFEOF\n";
                if ($diskscriptflag) {

                    # Put the code to decode disk script and run it to generate pressed disk file
                    #$diskcontent .= "python -c 'import base64; print base64.b64decode(open(\"/tmp/diskscript.enc\",\"rb\").read())' >/tmp/diskscript\n";
                    $diskcontent .= "base64decode</tmp/diskscript.enc >/tmp/diskscript\n";
                    $diskcontent .= "chmod 755 /tmp/diskscript\n";
                    $diskcontent .= "/tmp/diskscript\n";
                } else {

                    # Put the code to decode the preseed disk file
                    $diskcontent .= "base64decode</tmp/diskscript.enc > /tmp/xcat.install_disk\n";

                }

                #replace the #XCA_PARTMAN_DISK_SCRIPT#
                $inc =~ s/#XCA_PARTMAN_DISK_SCRIPT#/$diskcontent/;
            }
        }
        elsif ("ubuntu" eq $platform) {
            my $default_script = "    wget http://`cat /tmp/xcatserver`" . httpport_suffix($ENV{HTTPPORT}) . $ENV{INSTALLDIR} . "/autoinst/getinstdisk; chmod u+x getinstdisk; ./getinstdisk;";
            $inc =~ s/#INCLUDE_GET_INSTALL_DISK_SCRIPT#/$default_script/;
        }
        else {
            $inc =~ s/#INCLUDE_GET_INSTALL_DISK_SCRIPT#/    /;
        }


        if ($configfile && $doneincludes) {

            #the content of the specified file is the additional pressed config with 'd-i' or
            # a script set the additional pressed config with "debconf-set"
            # split the config file out from the $inc
            ($inc, $configcontent) = split(/FFFFFFFFFFFFPARTITIONCONFIGFILESTART\n/, $inc);
            ($configcontent, $res) = split(/\nFFFFFFFFFFFFPARTITIONCONFIGFILEEND/, $configcontent);
            $inc .= $res;



            if ($configscriptflag) {

                # since the whole partition file needs be packaged in %pre first and generate an executable file at running time,
                # all the special chars like ',",%,\ need be kept, we have to use the base64 coding to code it and put it in
                # %pre and decode it out during the running time.
                use MIME::Base64;
                $configcontent = encode_base64($configcontent);
                $configcontent =~ s/\n//g;

                # Put the base64 coded config script into %pre part
                $configcontent = "cat > /tmp/configscript.enc << EOFEOF\n" . $configcontent . "\nEOFEOF\n";

                # Put the code to decode config script and run it to generate pressed config
                $configcontent .= "base64decode</tmp/configscript.enc >/tmp/configscript\n";
                $configcontent .= "chmod 755 /tmp/configscript\n";
                $configcontent .= "/tmp/configscript\n";
                $inc =~ s/#XCA_PARTMAN_ADDITIONAL_CONFIG_SCRIPT#/$configcontent/;
            } else {
                $inc =~ s/#XCA_PARTMAN_ADDITIONAL_CFG#/$configcontent/;
            }
        }
    }

    if ($tmplerr) {
        close($outh);
        return $tmplerr;
    }
    print $outh $inc;
    close($outh);
    return 0;
}


sub windows_disable_null_admin {

    #in the event where windows_account_data has not set an administrator user, we explicitly disable the administrator user
    unless ($localadminenabled) {
        return "<RunSynchronousCommand wcm:action=\"add\">\r
                       <Order>100</Order>\r
                       <Path>cmd /c %systemroot%\\system32\\net.exe user Administrator /active:no</Path>\r
               </RunSynchronousCommand>";
    }
    return "";
}

sub windows_account_data {

    #this will add domain accounts if configured to be in active directory
    #it will also put in an administrator password for local account, *if* specified
    my $passtab = xCAT::Table->new('passwd', -create => 0);
    my $useraccountxml = "";
    $localadminenabled = 0;
    if ($passtab) {
        my $passent = $passtab->getAttribs({ key => "system", username => "Administrator" }, ['password']);
        if ($passent and $passent->{password}) {
            $useraccountxml = "<AdministratorPassword>\r\n<Value>" . $passent->{password} . "</Value>\r\n<PlainText>true</PlainText>\r\n</AdministratorPassword>\r\n";
            $useraccountxml .= "<!-- Plaintext=false would only protect against the most cursory over the shoulder glance, this implementation opts not to even give the illusion of privacy by only doing plaintext. -->\r\n";
            $localadminenabled = 1;
        }
    }

    my $domain;
    my $doment;
    my $domaintab = xCAT::Table->new('domain', -create => 0);
    if ($domaintab) {
        $doment = $domaintab->getNodeAttribs($node, [ 'authdomain', 'type' ], prefetchcache => 1);
    }
    unless ($::XCATSITEVALS{directoryprovider} eq "activedirectory" or ($doment and $doment->{type} eq "activedirectory")) {
        return $useraccountxml;
    }
    if ($doment and $doment->{authdomain}) {
        $domain = $doment->{authdomain};
    } else {
        $domain = $::XCATSITEVALS{domain};
    }
    $useraccountxml .= "<DomainAccounts><DomainAccountList>\r\n<DomainAccount wcm:action=\"add\">\r\n<Group>Administrators</Group>\r\n<Name>Domain Admins</Name>\r\n</DomainAccount>\r\n<Domain>" . $domain . "</Domain>\r\n</DomainAccountList>\r\n</DomainAccounts>\r\n";
    return $useraccountxml;
}

sub windows_net_cfg {
    if ($::XCATSITEVALS{managedaddressmode} =~ /static/) { return "<!-- WINCFG Static not supported -->"; }
    unless ($::XCATSITEVALS{managedaddressmode} =~ /autoula/) {

        # handle the general windows deployment that create interfaces sections from nic table
        my $component_head = '<component name="Microsoft-Windows-TCPIP" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">';
        my $component_end = '</component>';

        my $interfaces_cfg = '<Interfaces>';

        # get the installnic
        my $nrtab = xCAT::Table->new('noderes', -create => 0);
        my $installnic;
        if ($nrtab) {
            my $nrent = $nrtab->getNodeAttribs($node, [ 'installnic', 'primarynic' ]);
            if ($nrent) {
                if (defined($nrent->{'installnic'})) {
                    $installnic = $nrent->{'installnic'};
                } elsif (defined($nrent->{'primarynic'})) {
                    $installnic = $nrent->{'primarynic'};
                }
            }
        }

        # get the site.setinstallnic
        my @ents = xCAT::TableUtils->get_site_attribute("setinstallnic");
        my $setinstallnic;
        if ($ents[0] =~ /1|yes|y/i) {
            $setinstallnic = 1;
        }

        my $nicstab = xCAT::Table->new('nics', -create => 0);
        my $hasif;
        if ($nicstab) {
            my $nicsent = $nicstab->getNodeAttribs($node, ['nicips']);
            if ($nicsent->{nicips}) {
                my @nics = split(/,/, $nicsent->{nicips});
                foreach (@nics) {
                    my $gateway;
                    my $interface_cfg = '<Interface wcm:action="add">';
                    my ($nicname, $ips) = split(/!/, $_);
                    unless ($nicname) { next; }
                    if ($nicname =~ /^bmc/) { next; } # do nothing for bmc interface
                    my $dosetgw = 0;
                    if ($nicname eq $installnic) {
                        if ($setinstallnic) {

                            # set to static with gateway
                            $dosetgw = 1;
                        } else {    # else: do nothing means using dhcp
                            next;
                        }
                    } # else: do not set gateway, since gateway only set for installnic
                    if ($ips) {
                        $interface_cfg .= '<Ipv4Settings><DhcpEnabled>false</DhcpEnabled></Ipv4Settings><Ipv6Settings><DhcpEnabled>false</DhcpEnabled></Ipv6Settings>';
                        $interface_cfg .= "<Identifier>$nicname</Identifier>";
                        $interface_cfg .= '<UnicastIpAddresses>';

                        my @setip = split(/\|/, $ips);
                        my $num = 1;
                        foreach my $ip (@setip) {
                            my ($netmask, $gw) = getNM_GW($ip);
                            unless ($netmask) {
                                next;
                            }
                            if ($gw) { $gateway = $gw; }
                            if ($gateway eq '<xcatmaster>') {
                                my @gatewayd = xCAT::NetworkUtils->my_ip_facing($ip);
                                unless ($gatewayd[0]) { $gateway = $gatewayd[1]; }
                            }
                            $interface_cfg .= '<IpAddress wcm:action="add" wcm:keyValue="' . $num++ . '">' . $ip . "/$netmask" . '</IpAddress>';
                        }
                        if ($num == 1) {

                            # no correct IP with correct network is found
                            next;
                        }

                        $interface_cfg .= "</UnicastIpAddresses>"
                    } else {

                        # set with dhcp
                        $interface_cfg .= '<Ipv4Settings><DhcpEnabled>true</DhcpEnabled></Ipv4Settings><Ipv6Settings><DhcpEnabled>true</DhcpEnabled></Ipv6Settings>';
                        $interface_cfg .= "<Identifier>$nicname</Identifier>";
                    }


                    # add the default gateway
                    if ($gateway && $dosetgw) {
                        $interface_cfg .= '<Routes><Route wcm:action="add"><Identifier>1</Identifier><NextHopAddress>' . $gateway . '</NextHopAddress><Prefix>0/0</Prefix></Route></Routes>';
                    }
                    $interface_cfg .= '</Interface>';

                    $interfaces_cfg .= $interface_cfg;
                    $hasif = 1;
                }
            }
        }
        $interfaces_cfg .= "</Interfaces>";
        if ($hasif) {
            return "$component_head$interfaces_cfg$component_end"; #windows default behavior
        } else {
            return "";
        }
    }

    #autoula,
    my $hoststab;
    my $mactab = xCAT::Table->new('mac', -create => 0);
    unless ($mactab) { die "mac table should always exist prior to template processing when doing autoula"; }
    my $ent = $mactab->getNodeAttribs($node, ['mac'], prefetchcache => 1);
    unless ($ent and $ent->{mac}) { die "missing mac data for $node"; }
    my $suffix = xCAT::Utils->parseMacTabEntry($ent->{mac}, $node);
    my $mac = $suffix;
    $suffix = lc($suffix);
    $mac =~ s/:/-/g;
    unless ($hoststab) { $hoststab = xCAT::Table->new('hosts', -create => 1); }
    my $ulaaddr = autoulaaddress($suffix);
    $hoststab->setNodeAttribs($node, { ip => $ulaaddr });
    return '<component name="Microsoft-Windows-TCPIP" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">' . "\r\n<Interfaces><Interface wcm:action=\"add\">\r\n<Ipv4Settings><DhcpEnabled>false</DhcpEnabled></Ipv4Settings><Ipv6Settings><DhcpEnabled>false</DhcpEnabled></Ipv6Settings>\r\n<Identifier>$mac</Identifier>\r\n<UnicastIpAddresses>\r\n<IpAddress wcm:action=\"add\" wcm:keyValue=\"1\">$ulaaddr/64</IpAddress>\r\n</UnicastIpAddresses>\r\n</Interface>\r\n</Interfaces>\r\n</component>\r\n";
}

sub windows_dns_cfg {
    my $domain;
    my $doment;
    my $noderesent;
    my $noderestab = xCAT::Table->new("noderes", -create => 0);
    unless ($noderestab) { return ""; }
    $noderesent = $noderestab->getNodeAttribs($node, ['nameservers'], prefetchcache => 1);
    unless ($noderesent and $noderesent->{nameservers}) { return ""; }
    my $mac = "==PRINIC==";
    my $mactab = xCAT::Table->new('mac', -create => 0);

    if ($mactab) {
        my $macent = $mactab->getNodeAttribs($node, ['mac'], prefetchcache => 1);
        if ($macent and $macent->{mac}) {
            $mac = $macent->{mac};
            $mac =~ s/!.*//;
            $mac =~ s/\|.*//;
            $mac =~ s/:/-/g;
        }
    }
    my $nameservers = $noderesent->{nameservers};

    my $domaintab = xCAT::Table->new('domain', -create => 0);
    if ($domaintab) {
        $doment = $domaintab->getNodeAttribs($node, ['authdomain'], prefetchcache => 1);
    }
    if ($doment and $doment->{authdomain}) {
        $domain = $doment->{authdomain};
    } else {
        $domain = $::XCATSITEVALS{domain};
    }
    my $componentxml = '<component name="Microsoft-Windows-DNS-Client" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">' . "\r\n<DNSDomain>$domain</DNSDomain>\r\n" .
"<Interfaces><Interface wcm:action=\"add\">\r\n<Identifier>$mac</Identifier>\r\n<DNSServerSearchOrder>\r\n";
    my $idx = 1;
    foreach (split /,/, $nameservers) {
        $componentxml .= "<IpAddress wcm:action=\"add\" wcm:keyValue=\"$idx\">$_</IpAddress>\r\n";
        $idx += 1;
    }
    $componentxml .= "</DNSServerSearchOrder>\r\n</Interface>\r\n</Interfaces>\r\n</component>\r\n";
    return $componentxml;
}

#this will lay out the data from postscripts table in a manner that is appropriate for windows consumption in Microsoft-Windows-Deployment
#component under specialize pass
sub windows_postscripts {
    my $posttab = xCAT::Table->new('postscripts', -create => 0);
    unless ($posttab) { return ""; }
    my $psent = $posttab->getNodeAttribs($node, ['postscripts'], prefetchcache => 1);
    unless ($psent and $psent->{postscripts}) { return ""; }
    my @cmds = split /,/, $psent->{postscripts};
    my $order = 1;
    my $xml;
    my $pscript;

    foreach $pscript (@cmds) {
        unless ($pscript =~ /\\/) {
            $pscript = "C:\\xcatpost\\" . $pscript;
        }
        $xml .= "<RunSynchronousCommand wcm:action=\"add\">\r\n<Order>$order</Order>\r\n<Path>$pscript</Path>\r\n</RunSynchronousCommand>\r\n";
    }
}

#this will examine table data, decide *if* a Microsoft-Windows-UnattendedJoin is warranted
#there are two variants in how to proceed:
#-Hide domain administrator from node: xCAT will use MACHINEPASSWORD to do joining to AD.  Currently requires SSL be enabled on DC.  Samba 4 TODO
#-Provide domain administrator credentials, avoiding the SSL scenario.  This is by default forbidden as it is high risk for exposing sensitive credentials.
# Also populate MachineObjectOU
sub windows_join_data {
    my $doment;
    my $domaintab = xCAT::Table->new('domain', -create => 0);
    if ($domaintab) {
        $doment = $domaintab->getNodeAttribs($node, [ 'ou', 'type', 'authdomain', 'adminuser', 'adminpassword' ], prefetchcache => 1);
    }
    unless ($::XCATSITEVALS{directoryprovider} eq "activedirectory" or ($doment and $doment->{type} eq "activedirectory")) {
        return "";
    }

    #we are still here, meaning configuration has a domain and activedirectory set, probably want to join..
    #TODO: provide a per-node 'disable' so that non-AD could be mixed into a nominally AD environment
    my $prejoin = 1;
    if (defined $::XCATSITEVALS{prejoinactivedirectory} and not $::XCATSITEVALS{prejoinactivedirectory}) {
        $prejoin = 0;
    }
    my $domain;
    my $ou;
    if ($doment and $doment->{ou}) {
        $ou = $doment->{ou};
    }
    if ($doment and $doment->{authdomain}) {
        $domain = $doment->{authdomain};
    } else {
        $domain = $::XCATSITEVALS{domain};
    }
    my $componentxml = '<component name="Microsoft-Windows-UnattendedJoin" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">' . "\r\n<Identification>\r\n<JoinDomain>" . $domain . "</JoinDomain>\r\n";
    if ($ou) {
        $componentxml .= "<MachineObjectOU>" . $ou . "</MachineObjectOU>\r\n";
    }
    if ($prejoin) {
        my $adinfo = machinepassword(wantref => 1); #TODO: needs rearranging in non prejoin case
           #a note, MS is incorrect when they document unsecure join as " UnsecureJoin is performed, by using a null session with a pre-existing account. This means there is no authentication to the domain controller when configuring the machine account; it is done anonymously".
           #the more informative bit is http://technet.microsoft.com/en-us/library/cc730845%28v=ws.10%29.aspx which says of 'securejoin': this method is actually less secure because the credentials reside in the ImageUnattend.xml file in plain text.
           #xCAT is generating a one-time password that is kept as limited as is feasible for the deployment strategy
           #in theory, a domain join will either fail of the one-time password is compromised and changed, or domain
           #join will invalidate any 'snooped' one time password
        $componentxml .= "<MachinePassword>" . $adinfo->{password} . "</MachinePassword>\n<UnsecureJoin>true</UnsecureJoin>\n";
    } else { #this is the pass-through credentials case, currrently inaccessible until TODO, this must be used
         #with care as used incorrectly, an LDAP manager account is at high risk of compromise
        my $adminuser;
        my $adminpass;
        if ($doment and $doment->{adminuser}) {
            $adminuser = $doment->{adminuser};
        }
        if ($doment and $doment->{adminpassword}) {
            $adminpass = $doment->{adminpassword};
        }
        unless ($adminuser and $adminpass) {
            my $passtab = xCAT::Table->new('passwd', -create => 0);
            unless ($passtab) {
                xCAT::MsgUtils->message("SE", "[ERROR]$node: Error authenticating to Active Directory");
                return;
            }
            my @adpents = $passtab->getAttribs({ key => 'activedirectory' }, [ 'username', 'password', 'authdomain' ]);
            my $adpent;
            foreach $adpent (@adpents) {
                if ($adpent and $adpent->{authdomain} and $adpent->{authdomain} ne $domain) { next; }
                if ($adpent and $adpent->{username} and $adpent->{password}) {
                    $adminuser = $adpent->{username};
                    $adminpass = $adpent->{password};
                    last;
                }
            }
        }
        unless ($adminuser and $adminpass) { die "Missing active directory admin auth data from passwd table" }
        $componentxml .= "<Credentials><Domain>" . $domain . "</Domain>\r\n<Username>" . $adminuser . "</Username>\r\n<Password>" . $adminpass . "</Password>\r\n</Credentials>\r\n";
    }
    $componentxml .= "</Identification>\r\n</component>\r\n";

}

sub get_win_prodkey {
    my $osvariant = shift;
    my $keytab = xCAT::Table->new("prodkey", -create => 0);
    my $keyent;
    if ($keytab) {
        my @keyents = $keytab->getNodeAttribs($node, [qw/product key/]);
        foreach my $tkey (@keyents) {
            if ($tkey->{product} eq $osvariant) {
                $keyent = $tkey;
                last;
            } elsif (not $tkey->{product}) {
                $keyent = $tkey;
            }
        }
        unless ($keyent) {
            $keyent = $keytab->getAttribs({ product => $osvariant }, "key");
        }
    }
    if ($keyent and $keyent->{key}) {
        return "<ProductKey><WillShowUI>OnError</WillShowUI><Key>" . $keyent->{key} . "</Key></ProductKey>";
    }
    if ($xCAT::WinUtils::kmskeymap{$osvariant}) {
        return "<ProductKey><WillShowUI>OnError</WillShowUI><Key>" . $xCAT::WinUtils::kmskeymap{$osvariant} . "</Key></ProductKey>";
    }
    return ""; #in the event that we have no specified key and no KMS key, then try with no key, user may have used some other mechanism
}

sub managed_address_mode {
    my ($node) = @_;

    # An IPv6-only node has no IPv4 address to ask a DHCP server for, and both the Kickstart
    # and the AutoYaST profile configure it statically. The site attribute describes the
    # cluster, so it cannot answer for such a node: post.sles.common reads this value and
    # rewrites the interface with BOOTPROTO=dhcp for anything but static.
    return 'static'
      if defined($node) && xCAT::NetworkUtils->node_is_ipv6_only($node);

    return $::XCATSITEVALS{managedaddressmode};
}


sub get_node_domain {
    my $lcnode = shift;
    if ($lcnode eq 'THISNODE') {
        $lcnode = $node;
    }

    my $nd          = xCAT::NetworkUtils->getNodeDomains([$lcnode]);
    my %nodedomains = %$nd;
    my $domain      = $nodedomains{$lcnode};

    return $domain;

}


#get persistent command options from node and osimage definition
sub getPersistentKcmdline {
    my $lcnode = shift;
    if ($lcnode eq 'THISNODE') {
        $lcnode = $node;
    }

    my @nodes = ($lcnode);

    my $bptab = xCAT::Table->new('bootparams', -create => 1);
    my $bphash = $bptab->getNodesAttribs(\@nodes, ['addkcmdline']);

    my $typetab = xCAT::Table->new('nodetype', -create => 1);
    my $typehash = $typetab->getNodesAttribs(\@nodes, ['provmethod']);
    my $linuximgtab = xCAT::Table->new('linuximage', -create => 1);

    my $ent       = $typehash->{$lcnode}->[0];
    my $osimgname = $ent->{'provmethod'};

    my $linuximghash = $linuximgtab->getAttribs({ imagename => $osimgname }, 'boottarget', 'addkcmdline');
    my $kern = $bphash->{$lcnode}->[0];

    my $addkcmdline;
    if ($kern->{addkcmdline}) {
        $addkcmdline .= $kern->{addkcmdline} . " ";
    }

    if ($linuximghash and $linuximghash->{'addkcmdline'})
    {
        unless ($linuximghash->{'boottarget'})
        {
            $addkcmdline .= $linuximghash->{'addkcmdline'} . " ";
        }
    }

    my $cmdhashref;
    if ($addkcmdline) {
        $cmdhashref = xCAT::Utils->splitkcmdline($addkcmdline);
    }

    my $ret = "";
    if ($cmdhashref and $cmdhashref->{persistent})
    {
        $ret = $cmdhashref->{persistent};
    }

    return $ret;
}


sub kickstartbootloader {
    my $line = "bootloader";
    if ($ENV{PERSKCMDLINE}) {
        $line .= " --append=\"" . $ENV{PERSKCMDLINE} . "\"";
    }
    return $line;
}


sub esxipv6setup {
    if (not $::XCATSITEVALS{managedaddressmode} or $::XCATSITEVALS{managedaddressmode} =~ /v4/) { return ""; } # blank line for ipv4 schemes
    my $v6addr;
    if ($::XCATSITEVALS{managedaddressmode} eq "autoula") {
        my $hoststab;
        my $mactab = xCAT::Table->new('mac', -create => 0);
        my $ent = $mactab->getNodeAttribs($node, ['mac'], prefetchcache => 1);
        my $suffix = xCAT::Utils->parseMacTabEntry($ent->{mac}, $node);
        $suffix = lc($suffix);
        unless ($mactab) { die "mac table should always exist prior to template processing when doing autoula"; }

        #in autoula, because ESXi weasel doesn't seemingly grok IPv6 at all, we'll have to do it in %pre
        unless ($hoststab) { $hoststab = xCAT::Table->new('hosts', -create => 1); }
        $v6addr = autoulaaddress($suffix);
        $hoststab->setNodeAttribs($node, { ip => $v6addr });
    } else {
        my $hoststab = xCAT::Table->new('hosts', -create => 0);
        unless ($hoststab) { die "unable to proceed, no hosts table to  read from" }
        my $ent = $hoststab->getNodeAttribs($node, ["ip"], prefetchcache => 1);
        unless ($ent and $ent->{ip}) { die "no hosts table entry with viable IP in hosts table for $node" }
        $v6addr = $ent->{ip};
        unless ($v6addr =~ /:/) { die "incorrect format for static ipv6 in hosts table for $node" }
    }
    return 'esxcfg-vmknic -i ' . $v6addr . '/64 "Management Network"' . " #ESXISTATICV6\n";
}




sub kickstartnetwork {
    my $platform = shift;
    my $line = "network --onboot=yes --bootproto=";
    my $hoststab;
    my $mactab = xCAT::Table->new('mac', -create => 0);
    unless ($mactab) { $tmplerr = "mac table should always exist prior to template processing when doing autoula"; return; }
    my $ent = $mactab->getNodeAttribs($node, ['mac'], prefetchcache => 1);
    unless ($ent and $ent->{mac}) { $tmplerr = "missing mac data for $node"; return; }
    my ($installnic, $primarynic);
    my $nrtab = xCAT::Table->new('noderes', -create => 0);
    if ($nrtab) {
        my $nrent = $nrtab->getNodeAttribs($node, [ 'installnic', 'primarynic' ], prefetchcache => 1);
        if ($nrent) {
            $installnic = $nrent->{installnic};
            $primarynic = $nrent->{primarynic};
        }
    }
    my $params = install_device_params($installnic, $primarynic, $ent->{mac}, $node);
    my $macaddr = defined($params->{mac}) ? lc($params->{mac}) : '';
    my $suffix = defined($params->{nicname}) ? $params->{nicname} : $macaddr;
    my $ipv6_only = defined($node_ipv6_only)
      ? $node_ipv6_only
      : xCAT::NetworkUtils->node_is_ipv6_only($node);

    if ($ipv6_only
        && xCAT::SvrUtils->uses_static_ipv6_boot($template_os)
        && $::XCATSITEVALS{managedaddressmode} ne "autoula")
    {
        my $static_network = _static_kickstart_network6($node, $suffix);
        return unless defined($static_network);
        $line .= $static_network;
    } elsif ($::XCATSITEVALS{managedaddressmode} eq "autoula") {
        unless ($hoststab) { $hoststab = xCAT::Table->new('hosts', -create => 1); }
        $line .= "static --device=$suffix --noipv4 --ipv6=";
        my $ulaaddr = autoulaaddress($macaddr);
        $hoststab->setNodeAttribs($node, { ip => $ulaaddr });
        $line .= $ulaaddr;
    } elsif ($::XCATSITEVALS{managedaddressmode} =~ /static/) {
        my ($ipaddr, $hostname, $gateway, $netmask) = xCAT::NetworkUtils->getNodeNetworkCfg($node);
        unless ($ipaddr) { $tmplerr = "cannot resolve the network configuration of $node"; return; }

        if ($gateway eq '<xcatmaster>') {

            my @gatewayd = xCAT::NetworkUtils->my_ip_facing($ipaddr);
            unless ($gatewayd[0]) { $gateway = $gatewayd[1]; }
        }

        $line .= "static  --device=$suffix --ip=$ipaddr --netmask=$netmask --gateway=$gateway --hostname=$hostname ";

        my %nameservers = %{ xCAT::NetworkUtils->getNodeNameservers([$node]) };
        my @nameserverARR = split(",", $nameservers{$node});
        my @nameserversIP;
        foreach (@nameserverARR)
        {
            my $ip;
            if ($_ eq '<xcatmaster>') {
                my @ipd = xCAT::NetworkUtils->my_ip_facing($gateway);
                unless ($ipd[0]) { $ip = $ipd[1]; }
            } else {
                (undef, $ip) = xCAT::NetworkUtils->gethostnameandip($_);
            }
            push @nameserversIP, $ip;

        }

        #there is no network option to set dns search domain in kickstart, it will be set in %post
        if (scalar @nameserversIP) {
            $line .= " --nameserver=" . join(",", @nameserversIP);
        }


        #return "#KSNET static unsupported";
    } else {
        $line .= _dynamic_kickstart_network($suffix, $ipv6_only);
        $line .= " --hostname=$node" if (defined($platform) && $platform eq 'openeuler');
    }
    return $line;
}

sub mirrorspec {
    my $line;
    my $ostab = xCAT::Table->new('nodetype');
    my %oents = %{ $ostab->getNodesAttribs([$node], [qw(os arch profile provmethod)]) };
    my $ent = $oents{$node}->[0];
    my $imagename;
    if ($ent and $ent->{provmethod} and ($ent->{provmethod} ne 'install') and ($ent->{provmethod} ne 'netboot') and ($ent->{provmethod} ne 'statelite')) {
        $imagename = $ent->{provmethod};
    }
    unless ($imagename) {
        $tmplerr = "cannot determine the osimage for $node";
        return;
    }

    my $pkgdirval;
    my $linuximagetab = xCAT::Table->new('linuximage', -create => 1);
    my $ref = $linuximagetab->getAttribs({ imagename => $imagename }, 'pkgdir');
    if (($ref) && ($ref->{'pkgdir'})) {
        $pkgdirval = $ref->{'pkgdir'};
    }

    my $pkgdir;
    my @mirrors;
    my @pkgdirlist = split(/,/, $pkgdirval);
    my $masternode = xCAT::TableUtils->get_site_Master();

    foreach (@pkgdirlist) {
        if ($_ =~ /^http|ssh/) {
            push @mirrors, $_;
        } else {

            # If multiple pkgdirs are provided,  The first path in the value of osimage.pkgdir
            if (!$pkgdir) {
                $pkgdir = $_;
            } else {
                my $httpport = $ENV{HTTPPORT} || $ENV{httpport} || '80';
                my $osuurl = "http://" . $masternode . httpport_suffix($httpport) . $_ . " ./";
                push @mirrors, $osuurl;
            }
        }
    }

    if ($pkgdir) {
        my $httpport = $ENV{HTTPPORT} || $ENV{httpport} || '80';
        my $security_host = $masternode;
        $security_host .= httpport_suffix($httpport);
        $line .= "
d-i mirror/country string manual\n
d-i mirror/protocol string http\n
d-i mirror/http/directory string $pkgdir\n
d-i apt-setup/security_host string $security_host\n
d-i apt-setup/security_path string $pkgdir\n
d-i mirror/http/proxy string\n";
    }

    if (scalar @mirrors) {
        my $index = 0;
        foreach (@mirrors) {
            $line .= "
d-i apt-setup/local$index/repository string deb $_\n
d-i apt-setup/local$index/comment string online mirror $index\n";
            $index = $index + 1;
        }
    }

    return $line;
}



# The AutoYaST networking section chosen by address family. An IPv4 node gets the same DHCP
# block the SUSE templates carried before this directive replaced it, so its profile does not
# change; only an IPv6-only node gets something different, because DHCP cannot serve it.
sub yast2network6 {
    if (xCAT::NetworkUtils->node_is_ipv6_only($node)
        && $::XCATSITEVALS{managedaddressmode} ne "autoula")
    {
        my $section = _autoyast_network6($node);
        return defined($section) ? $section : '';
    }
    return <<'EOY';
<networking>
   <dns>
    <dhcp_hostname config:type="boolean">true</dhcp_hostname>
    <hostname>linux</hostname>
  </dns>
  <interfaces config:type="list">
    <interface>
      <bootproto>dhcp</bootproto>
      <device>eth0</device>
      <startmode>onboot</startmode>
    </interface>
  </interfaces>
  <keep_install_network config:type="boolean">true</keep_install_network>
  <routing>
    <ipv4_forward config:type="boolean">false</ipv4_forward>
  </routing>
</networking>
EOY
}

# The AutoYaST networking section of an IPv6-only node. AutoYaST takes a prefix length rather
# than a netmask for IPv6, and the default route carries the IPv6 gateway. SUSE has no static
# handoff on the kernel command line, so a static address here is the only way an IPv6-only node
# reaches its installer: DHCPv6 would need the client to send the DUID of the reservation.
sub _autoyast_network6 {
    my ($node) = @_;

    my ($ipaddr, $hostname, $gateway, $prefix) =
      xCAT::NetworkUtils->getNodeNetworkCfg6($node);
    unless ($ipaddr && defined($prefix) && $prefix =~ /^\d+$/ && $prefix <= 128) {
        $tmplerr = "Cannot resolve the static IPv6 network configuration of $node";
        return;
    }

    if (defined($gateway) && length($gateway)) {
        $gateway = xCAT::NetworkUtils->ipv6_server_for_node($node, $gateway);
        unless ($gateway) {
            $tmplerr = "Cannot resolve the IPv6 gateway of $node";
            return;
        }
    }

    my $nd     = xCAT::NetworkUtils->getNodeDomains([$node]);
    my $domain = $nd->{$node};
    my @nameserversIP = _ipv6_nameservers_for_node($node);

    my $interface = {
        'bootproto' => ['static'],
        'startmode' => ['onboot'],
        'device'    => ['eth0'],
        'ipaddr'    => [$ipaddr],
        'prefixlen' => ["$prefix"],
    };
    my $routing = {
        'ip_forward' => [ { 'content' => 'false', 'config:type' => 'boolean' } ],
    };
    if (defined($gateway) && length($gateway)) {
        $routing->{routes} = [
            {
                'route' => [
                    {
                        'destination' => ['default'],
                        'gateway'     => [$gateway],
                        'netmask'     => ['-'],
                        'device'      => ['-'],
                    }
                ],
                'config:type' => 'list',
            }
        ];
    }

    my $networkhash = {
        'networking' => [
            {
                'dns' => [
                    {
                        'domain'        => ["$domain"],
                        'dhcp_hostname' => [ { 'content' => 'false', 'config:type' => 'boolean' } ],
                        # dhcp_hostname is false, because an IPv6-only node has no DHCPv4 to
                        # take a hostname from. YaST writes none at all without this one, and
                        # the installed node answers "localhost".
                        'hostname'   => [$hostname],
                        # searchlist takes config:type="list" in the AutoYaST schema, the
                        # way nameservers below does. Without it YaST validates nothing and
                        # reports only "Element profile failed to validate content".
                        'searchlist' => [ { 'config:type' => 'list', 'search' => [$domain] } ],
                        # dhcp_resolv says whether DHCP may overwrite resolv.conf. The
                        # AutoYaST schema of Leap 15.6 refuses it, and one element it
                        # refuses makes YaST reject the whole profile. This section is
                        # static, so no DHCP can touch resolv.conf anyway.
                        'nameservers'   => [ { 'config:type' => 'list', 'nameserver' => [@nameserversIP] } ],
                    }
                ],
                # AutoYaST keeps the network the installer used unless the profile says
                # otherwise, and the section this one replaces sets it true. Without this the
                # interface below is ignored: the node installs, then boots with
                # BOOTPROTO=dhcp and no address of its own.
                'keep_install_network' =>
                  [ { 'content' => 'false', 'config:type' => 'boolean' } ],
                'interfaces' => [ { 'interface' => [$interface], 'config:type' => 'list' } ],
                'routing'    => [$routing],
            }
        ]
    };
    return XML::Simple->new(KeepRoot => 1)->XMLout($networkhash);
}

sub yast2network {
    my $line;
    my $hoststab;
    my $mactab = xCAT::Table->new('mac', -create => 0);
    unless ($mactab) { $tmplerr="mac table should always exist prior to template processing when doing autoula"; return;}
    my $ent = $mactab->getNodeAttribs($node, ['mac'], prefetchcache => 1);
    unless ($ent and $ent->{mac}) { $tmplerr="missing mac data for $node"; return; }
    my $suffix = xCAT::Utils->parseMacTabEntry($ent->{mac}, $node);
    $suffix = lc($suffix);

    # An IPv6-only node cannot take the IPv4 arms below: getNodeNetworkCfg returns nothing for it.
    if (xCAT::NetworkUtils->node_is_ipv6_only($node)
        && $::XCATSITEVALS{managedaddressmode} ne "autoula")
    {
        return _autoyast_network6($node);
    }

    if ($::XCATSITEVALS{managedaddressmode} eq "autoula") {

        #TODO
        return "#YAST2NET autoula unsupported"
    } elsif ($::XCATSITEVALS{managedaddressmode} =~ /static/) {
        my ($ipaddr, $hostname, $gateway, $netmask) = xCAT::NetworkUtils->getNodeNetworkCfg($node);
        unless ($ipaddr) { $tmplerr = "cannot resolve the network configuration of $node"; return; }

        if ($gateway eq '<xcatmaster>') {
            my @gatewayd = xCAT::NetworkUtils->my_ip_facing($ipaddr);
            unless ($gatewayd[0]) { $gateway = $gatewayd[1]; }
        }

        my %nameservers = %{ xCAT::NetworkUtils->getNodeNameservers([$node]) };

        my @nameserverARR = split(",", $nameservers{$node});

        my @nameserversIP;
        foreach (@nameserverARR)
        {
            my $ip;
            if ($_ eq '<xcatmaster>') {
                my @ipd = xCAT::NetworkUtils->my_ip_facing($gateway);
                unless ($ipd[0]) { $ip = $ipd[1]; }
            } else {
                (undef, $ip) = xCAT::NetworkUtils->gethostnameandip($_);
            }
            push @nameserversIP, $ip;

        }

        # get the domains for each node - one call for all nodes in hosts file
        my $nd          = xCAT::NetworkUtils->getNodeDomains([$node]);
        my %nodedomains = %$nd;
        my $domain      = $nodedomains{$node};
        my $networkhash = {
            'networking' => [
                {
                    'dns' => [
                        {
                            'domain' => [
                                "$domain"
                            ],
                            'dhcp_hostname' => [
                                {
                                    'content'     => 'false',
                                    'config:type' => 'boolean'
                                }
                            ],
                            'dhcp_resolv' => [
                                {
                                    'content'     => 'false',
                                    'config:type' => 'boolean'
                                }
                            ],
                            'nameservers' => [
                                {
                                    'config:type' => 'list',
                                    'nameserver'  => [@nameserversIP]
                                }
                            ],
                            'hostname' => [
                                $hostname
                            ],
                            'searchlist' => [
                                {
                                    'search' => [
                                        $domain
                                    ],
                                    'config:type' => 'list'
                                }
                              ]
                        }
                    ],
                    'interfaces' => [
                        {
                            'interface' => [
                                {
                                    'bootproto' => [
                                        'static'
                                    ],
                                    'startmode' => [
                                        'onboot'
                                    ],
                                    'netmask' => [
                                        $netmask
                                    ],
                                    'device' => [
                                        'eth0'
                                    ],
                                    'ipaddr' => [
                                        $ipaddr
                                      ]
                                }
                            ],
                            'config:type' => 'list'
                        }
                    ],
                    'routing' => [
                        {
                            'ip_forward' => [
                                {
                                    'content'     => 'false',
                                    'config:type' => 'boolean'
                                }
                            ],
                            'routes' => [
                                {
                                    'route' => [
                                        {
                                            'destination' => [
                                                'default'
                                            ],
                                            'gateway' => [
                                                $gateway
                                            ],
                                            'netmask' => [
                                                '-'
                                            ],
                                            'device' => [
                                                '-'
                                              ]
                                        }
                                    ],
                                    'config:type' => 'list'
                                }
                              ]
                        }
                      ]
                }
              ]
        };
        my $xml = new XML::Simple(KeepRoot => 1);
        $line = $xml->XMLout($networkhash);

        #return "#KSNET static unsupported";
    } else {

        my $networkhash = {
            'networking' => [
                {
                    'dns' => [
                        {
                            'domain' => [
                                'local'
                            ],
                            'dhcp_hostname' => [
                                {
                                    'content'     => 'true',
                                    'config:type' => 'boolean'
                                }
                            ],
                            'hostname' => [
                                'linux'
                            ],
                            'dhcp_resolv' => [
                                {
                                    'content'     => 'true',
                                    'config:type' => 'boolean'
                                }
                              ]
                        }
                    ],
                    'interfaces' => [
                        {
                            'interface' => [
                                {
                                    'startmode' => [
                                        'onboot'
                                    ],
                                    'bootproto' => [
                                        'dhcp'
                                    ],
                                    'device' => [
                                        'eth0'
                                      ]
                                }
                            ],
                            'config:type' => 'list'
                        }
                    ],
                    'routing' => [
                        {
                            'ip_forward' => [
                                {
                                    'content'     => 'false',
                                    'config:type' => 'boolean'
                                }
                            ],
                            'routes' => [
                                {
                                    'config:type' => 'list'
                                }
                              ]
                        }
                      ]
                }
              ]
        };


        my $xml = new XML::Simple(KeepRoot => 1);
        $line = $xml->XMLout($networkhash);

    }

    return $line;
}

sub autoulaaddress {
    my $suffix = shift;
    my $prefix = $::XCATSITEVALS{autoulaprefix};
    $suffix =~ /(..):(..:..):(..:..):(..)/;
    my $leadbyte = $1;
    my $mask     = ((hex($leadbyte) & 2) ^ 2);
    if ($mask) {
        $leadbyte = hex($leadbyte) | $mask;
    } else {
        $leadbyte = hex($leadbyte) & 0xfd;    #mask out the one bit
    }
    $suffix = sprintf("%02x$2ff:fe$3$4", $leadbyte);

    return $prefix . $suffix;
}

sub machinepassword {
    my %funargs = @_;
    if ($lastmachinepassdata->{password}) { #note, this should only happen after another call
            #to subvars that does *not* request reuse
            #the issue being avoiding reuse in the installmonitor case
            #subvars function clears this if appropriate
        if ($funargs{wantref}) {
            return $lastmachinepassdata;
        }
        return $lastmachinepassdata->{password};
    }
    my $passdata;
    my $domaintab = xCAT::Table->new('domain');
    $ENV{HOME}   = '/etc/xcat';
    $ENV{LDAPRC} = 'ad.ldaprc';
    my $ou;
    my $domain;
    if ($domaintab) {
        my $ouent = $domaintab->getNodeAttribs($node, [ 'ou', 'authdomain' ], prefetchcache => 1);
        if ($ouent and $ouent->{ou}) {
            $ou = $ouent->{ou};
        }
        if ($ouent and $ouent->{authdomain}) {
            $domain = $ouent->{authdomain};
        }
    }
    $passdata->{ou} = $ou;

    #my $sitetab = xCAT::Table->new('site');
    #unless ($sitetab) {
    #    return "ERROR: unable to open site table";
    #}
    #(my $et) = $sitetab->getAttribs({key=>"domain"},'value');
    unless ($domain) {
        my @domains = xCAT::TableUtils->get_site_attribute("domain");
        my $tmp     = $domains[0];
        if (defined($tmp)) {
            $domain = $tmp;
        } else {
            return "ERROR: no domain set in site table or in domain.authdomain for $node";
        }
    }
    $passdata->{domain} = $domain;
    my $realm = uc($domain);
    $realm =~ s/\.$//;
    $realm =~ s/^\.//;
    $ENV{KRB5CCNAME} = "/tmp/xcat/krbcache.$realm.$$";
    unless ($loggedrealms{$realm}) {
        my $passtab = xCAT::Table->new('passwd', -create => 0);
        unless ($passtab) {
            xCAT::MsgUtils->message("SE", "[ERROR]$node: Error authenticating to Active Directory");
            return;
        }
        my @adpents = $passtab->getAttribs({ key => 'activedirectory' }, [ 'username', 'password', 'authdomain' ]);
        my $adpent;
        my $username;
        my $password;
        foreach $adpent (@adpents) {
            if ($adpent and $adpent->{authdomain} and $adpent->{authdomain} ne $domain) { next; }
            if ($adpent and $adpent->{username} and $adpent->{password}) {
                $username = $adpent->{username};
                $password = $adpent->{password};
                last;
            }
        }
        unless ($username and $password) {
            return "ERROR: activedirectory entry missing from passwd table";
        }
        my $err = xCAT::ADUtils::krb_login(username => $adpent->{username}, password => $adpent->{password}, realm => $realm);
        if ($err) {
            return "ERROR: authenticating to Active Directory";
        }
        $loggedrealms{$realm} = 1;
    }

    #my $server = $sitetab->getAttribs({key=>'directoryserver'},['value']);
    my $server;
    my @servers = xCAT::TableUtils->get_site_attribute("directoryserver");
    my $tmp     = $servers[0];
    if (defined($tmp)) {
        $server = $tmp;
    } else {
        $server = '';
        if ($netdnssupport) {
            my $res = Net::DNS::Resolver->new;
            my $query = $res->query("_ldap._tcp.$domain", "SRV");
            if ($query) {
                foreach my $srec ($query->answer) {
                    $server = $srec->{target};
                }
            }
        }
        unless ($server) {
            xCAT::MsgUtils->message("SE", "[ERROR]Unable to determine a directory server to communicate with, try site.directoryserver");
            return;
        }
    }
    $passdata->{dc} = $server;
    my %args = (
        node             => $node,
        dnsdomain        => $domain,
        directoryserver  => $server,
        changepassondupe => 1,
    );
    if ($ou) { $args{ou} = $ou }
    my $data = xCAT::ADUtils::add_host_account(%args);
    if ($data->{error}) {
        return "ERROR: " . $data->{error};
    } else {
        $passdata->{password} = $data->{password};
        $lastmachinepassdata = $passdata;
        if ($funargs{wantref}) {
            return $passdata;
        }
        return $data->{password};
    }
}

sub includefile
{
    my $file    = shift;
    my $special = shift;
    my $pkglist = shift;    #1 means package list,
                            #2 means pattern list, pattern list starts with @,
         #3 means remove package list, packages to be removed start with -.
    my $text = "";
    $file=xCAT::Utils->varsubinline($file,\%ENV);
    unless ($file =~ /^\//) {
        $file = $idir . "/" . $file;
    }

    open(INCLUDE, $file) || return "#INCLUDEBAD:cannot open $file#";

    my $pkgb = "";
    my $pkge = "";
    if ($pkglist) {
        if ($pkglist == 2) {
            $pkgb = "<pattern>";
            $pkge = "</pattern>";
        } else {
            $pkgb = "<package>";
            $pkge = "</package>";
        }
    }
    while (<INCLUDE>) {
        if ($pkglist == 1) {
            s/#INCLUDE:/#INCLUDE_PKGLIST:/;
        } elsif ($pkglist == 2) {
            s/#INCLUDE:/#INCLUDE_PTRNLIST:/;
        } elsif ($pkglist == 3) {
            s/#INCLUDE:/#INCLUDE_RMPKGLIST:/;
        }

        if (($_ =~ /^\s*#/) || ($_ =~ /^\s*$/)) {
            $text .= "$_";
        } else {
            my $tmp = $_;
            chomp($tmp);         #remove return char
            $tmp =~ s/\s*$//;    #removes trailing spaces
            next if (($pkglist == 1) && (($tmp =~ /^\s*@/) || ($tmp =~ /^\s*-/))); #for packge list, do not include the lines start with @
            if ($pkglist == 2) { #for pattern list, only include the lines start with @
                if ($tmp =~ /^\s*@(.*)/) {
                    $tmp = $1;
                    $tmp =~ s/^\s*//;    #removes leading spaces
                } else { next; }
            } elsif ($pkglist == 3) { #for rmpkg list, only include the lines start with -
                if ($tmp =~ /^\s*-(.*)/) {
                    $tmp = $1;
                    $tmp =~ s/^\s*//;    #removes leading spaces
                } else { next; }
            }
            $text .= "$pkgb$tmp$pkge\n";
        }
    }

    close(INCLUDE);

    if ($special) {
        $text =~ s/\$/\\\$/g;
        $text =~ s/`/\\`/g;
    }

    chomp($text);
    if (($pkglist == 2) && (length($text)) < 1) {
        # If processing a "pattern" (pkglist==2), and no patterns 
        # were listed in pkglist file, just return start and end tags
        $text="$pkgb$pkge"
    }
    return ($text);
}

sub command
{
    my $command = shift;
    my $r;

    #	if(($r = `$command`) == 0) {
    #		chomp($r);
    #		return($r);
    #	}
    #	else {
    #		return("#$command: failed $r#");
    #	}

    $r = `$command`;
    chomp($r);
    return ($r);
}

sub envvar
{

    my $envvar = shift;

    if ($envvar =~ /^\$/) {
        $envvar =~ s/^\$//;
    }

    return $::XCATROOT if $envvar eq 'XCATROOT' && !exists $ENV{XCATROOT};

    return ($ENV{$envvar});
}

sub crypt_field
{
    my ($table, $key, $field) = @_;
    my @fields = [$field, 'cryptmethod'];
    my $kp;

    my $get_query_map = sub {
        my $key = shift;
        my %kp;
        foreach (split /,/, $key) {
            my ($k, $v);
            ($k, $v) = split /=/, $_;
            $kp{$k} = $v if defined($k);
        }
        return \%kp if %kp;
        xCAT::MsgUtils->message("SE", "[ERROR]Unable to parse password parameters $key");
        return undef;
    };
    $kp = $get_query_map->($key);
    return undef if (!defined($kp));
    return '*' if ($::XCATSITEVALS{secureroot} eq "1");
    return xCAT::PasswordUtils::crypt_system_password($table, $kp, \@fields);
}

sub crydb
{
    my ( $table, $key, $field ) = @_;
    my $crypted = crypt_field( $table, $key, $field );
    return $crypted if defined($crypted) && length($crypted);
    $tmplerr = "Unable to find requested field <$field> from table <$table>, with key <$key>";
    return "";
}

sub crydb_or_locked
{
    my ( $table, $key, $field ) = @_;
    my $crypted = crypt_field( $table, $key, $field );
    return $crypted if defined($crypted) && length($crypted);
    return '*';
}

#--------------------------------------------------------------------------------

=head3 install_device_params

    Resolve the interface the INSTALLED system must bring up, in xCAT's own order:
    noderes.installnic, else noderes.primarynic, else match on mac.mac. Either attribute may name
    an interface OR carry a MAC address. xCAT::NetworkUtils::gen_net_boot_params already owns that
    order for the netboot kernel parameters, so it is reused here rather than re-derived -- and in
    particular an install template never re-derives any part of it in shell.

    Every install template that has to name the install device shares this resolution, so the
    device an installer configures cannot disagree with the device the netboot kernel parameters
    name. The resolution carries no boot loader dependency of any kind.

    Arguments:
        $installnic - noderes.installnic (may be undef or empty)
        $primarynic - noderes.primarynic (may be undef or empty)
        $macentry   - the raw mac.mac entry (may hold |-separated, !hostname-suffixed entries)
        $nodename   - the node the entry is resolved for
    Returns:
        the hash reference from gen_net_boot_params. Of interest to install templates:
        nicname     - the interface name, set only when installnic/primarynic names an interface
        mac         - the address, set whenever one is known

=cut

#--------------------------------------------------------------------------------
sub install_device_params {
    my ($installnic, $primarynic, $macentry, $nodename) = @_;

    my $macmac = xCAT::Utils->parseMacTabEntry(defined($macentry) ? $macentry : '', $nodename);
    return xCAT::NetworkUtils->gen_net_boot_params($installnic, $primarynic, $macmac);
}

#--------------------------------------------------------------------------------

=head3 subiquity_install_netcfg

    Shape install_device_params for netplan, which matches a device by MAC and optionally renames
    it.

    Arguments:
        as install_device_params
    Returns:
        ($setname, $macaddress)
        $setname    - the name netplan must rename the matched device to, empty when the device is
                      matched by MAC alone (installnic unset/"mac", or a MAC address given)
        $macaddress - the address netplan matches on, lower-cased

=cut

#--------------------------------------------------------------------------------
sub subiquity_install_netcfg {
    my ($installnic, $primarynic, $macentry, $nodename) = @_;

    my $params = install_device_params($installnic, $primarynic, $macentry, $nodename);

    my $setname    = defined($params->{nicname}) ? $params->{nicname} : '';
    my $macaddress = defined($params->{mac})     ? lc($params->{mac}) : '';
    return ($setname, $macaddress);
}

#--------------------------------------------------------------------------------

=head3 subiquity_install_nic / subiquity_install_mac

    Render #SUBIQUITYINSTALLNIC# / #SUBIQUITYINSTALLMAC# for the node being templated. installnic
    and primarynic are read blank-okay (a node that sets neither is normal, and is what
    "match on mac.mac" means); mac.mac stays a required lookup, as it was when the template read it
    directly -- a node with no MAC cannot be matched by netplan at all.

=cut

#--------------------------------------------------------------------------------
sub subiquity_install_netcfg_for_node {
    my ($nodename) = @_;

    $nodename = $node unless defined($nodename);
    return subiquity_install_netcfg(
        tabdb('noderes', '$NODE', 'installnic', 1),
        tabdb('noderes', '$NODE', 'primarynic', 1),
        tabdb('mac',     '$NODE', 'mac'),
        $nodename);
}

#-----------------------------------------------------------------------------

=head3 _subiquity_netplan6

    The netplan keys of an IPv6-only node, static, as one block of lines.

    Arguments:
        $nodename the node being templated
        $indent   how many spaces each top-level key is indented by
    Returns:
        the keys, one per line, or undef when the node has no usable address

=cut

#-----------------------------------------------------------------------------
sub _subiquity_netplan6 {
    my ($nodename, $indent) = @_;

    my $pad = ' ' x (defined($indent) ? $indent : 8);

    my ($address, undef, $gateway, $prefix) =
      xCAT::NetworkUtils->getNodeNetworkCfg6($nodename);
    unless ($address && defined($prefix) && $prefix =~ /^\d+$/ && $prefix <= 128) {
        $tmplerr = "Cannot resolve the static IPv6 network configuration of $nodename";
        return;
    }

    if (defined($gateway) && length($gateway)) {
        $gateway = xCAT::NetworkUtils->ipv6_server_for_node($nodename, $gateway);
    }

    my @resolvers = _ipv6_nameservers_for_node($nodename);

    # A router advertisement with the managed flag starts DHCPv6 in systemd-networkd even with
    # dhcp6 off. The pool address it takes has no PTR record, and xcatd refuses a callback from
    # an address it cannot name.
    my @lines = (
        "${pad}dhcp4: false", "${pad}dhcp6: false", "${pad}accept-ra: false",
        "${pad}addresses: [$address/$prefix]"
    );
    if (defined($gateway) && length($gateway)) {
        # 'to: default' rather than the deprecated gateway6, which netplan warns about and
        # drops. This is the shape xcatroot already writes for a diskless IPv6 node, so the
        # cluster runs one netplan dialect.
        push @lines, "${pad}routes:", "${pad}  - to: default", "${pad}    via: $gateway";
    }
    # The installer resolves through the systemd-resolved stub, which sends no single-label
    # name to a unicast server. The late command names the MN by its short name.
    if (@resolvers) {
        push @lines, "${pad}nameservers:", "${pad}  addresses: [" . join(', ', @resolvers) . "]";
        my $domain = xCAT::NetworkUtils->getNodeDomains([$nodename])->{$nodename};
        push @lines, "${pad}  search: [$domain]" if defined($domain) && length($domain);
    }

    return join("\n", @lines);
}

#-----------------------------------------------------------------------------

=head3 subiquity_dhcp_keys

    The netplan keys that tell the Subiquity installer how to address the
    provisioning NIC.

    An IPv6-only node has no DHCPv4 server to answer, and netplan brings the
    interface up with no address at all when it is told to use DHCPv4 only. The
    installer then cannot reach its package source and falls back to asking at
    the console, which on a serial console waits forever.

    DHCPv6 is not the answer either. A DHCPv6 client is identified by its DUID,
    not by the MAC, so the installer sends a DUID that matches no Kea
    reservation and takes an address out of the dynamic range. That address has
    no PTR record, makedns writes PTRs from the hosts table, and xcatd
    identifies a client over IPv6 only by the name its address resolves to. The
    install then reaches post.xcat, which fetches mypostscript and is answered
    by a getpostscript that cannot say which node asked. So the node is given
    the address makedhcp reserved for it.

    Arguments:
        $indent   how many spaces each key is indented by
        $nodename optional, for tests; defaults to the node being templated
    Returns:
        the keys, one per line, indented as asked.

=cut

#-----------------------------------------------------------------------------
sub subiquity_dhcp_keys {
    my ($indent, $nodename) = @_;

    my $pad = ' ' x (defined($indent) ? $indent : 8);
    return "${pad}dhcp4: true" unless $node_ipv6_only;

    $nodename = $node unless defined($nodename);
    my $section = _subiquity_netplan6($nodename, defined($indent) ? $indent : 8);
    return defined($section) ? $section : '';
}

#-----------------------------------------------------------------------------

=head3 subiquity_target_dhcp_keys

    The same keys for the netplan that the late command writes into the
    installed system, as printf arguments.

    An IPv6-only node keeps the static address here too. systemd-networkd
    generates its own DUID, so a reinstalled node that asked for DHCPv6 would
    come up on a third address, again with no PTR, and the first xcatdsklspost
    and every later updatenode would fail the same way as the install.

    Arguments:
        $nodename optional, for tests; defaults to the node being templated
    Returns:
        the arguments, each already quoted and indented for netplan.

=cut

#-----------------------------------------------------------------------------
sub subiquity_target_dhcp_keys {
    my ($nodename) = @_;

    unless ($node_ipv6_only) {
        return '"      dhcp4: true" "      dhcp4-overrides:" "        use-domains: true"';
    }
    $nodename = $node unless defined($nodename);
    my $section = _subiquity_netplan6($nodename, 6);
    return '' unless defined($section);
    return join(' ', map { qq("$_") } split(/\n/, $section));
}

#-----------------------------------------------------------------------------

=head3 subiquity_install_match

    The netplan match key that picks the provisioning NIC of the node being
    installed.

    An IPv4 node keeps the glob the templates carried: DHCPv4 answers on one
    interface only, so every candidate may be offered the lease. An IPv6-only
    node is given a static address, and a static address on each of three
    interfaces of one bridge is a broken network, so that node is matched by
    its own MAC.

    Arguments:
        $indent   how many spaces the key is indented by
        $nodename optional, for tests; defaults to the node being templated
    Returns:
        the key, indented as asked.

=cut

#-----------------------------------------------------------------------------
sub subiquity_install_match {
    my ($indent, $nodename) = @_;

    my $pad = ' ' x (defined($indent) ? $indent : 10);
    return "${pad}name: \"e*\"" unless $node_ipv6_only;

    $nodename = $node unless defined($nodename);
    my (undef, $macaddress) = subiquity_install_netcfg_for_node($nodename);
    unless (defined($macaddress) && length($macaddress)) {
        $tmplerr = "Cannot resolve the MAC address of $nodename";
        return '';
    }
    return "${pad}macaddress: \"$macaddress\"";
}

#-----------------------------------------------------------------------------

sub subiquity_install_nic {
    my ($setname) = subiquity_install_netcfg_for_node();
    return $setname;
}

sub subiquity_install_mac {
    my (undef, $macaddress) = subiquity_install_netcfg_for_node();
    return $macaddress;
}

#-------------------------------------------------------

=head3 agama_json_items

    Descriptions: The packages or the patterns of a SUSE pkglist, as the items of a JSON array.
    Arguments: 1 for the patterns (records that start with @), 0 for the packages; then the
               pkglist records
    Returns: the quoted names separated by ", ", or an empty string
=cut

#-------------------------------------------------------
sub agama_json_items
{
    my ($patterns, @records) = @_;
    my @names;
    foreach my $record (@records) {
        foreach my $word (split /\s+/, $record) {
            next if $word eq '' or $word =~ /^[#-]/;
            if ($word =~ /^@(.+)$/) {
                push @names, $1 if $patterns;
            } elsif (!$patterns) {
                push @names, $word;
            }
        }
    }
    return join(', ', map { json_string($_) } @names);
}

#-------------------------------------------------------

=head3 json_string

    Descriptions: A value as a JSON string, for a template that is read as JSON.
    Arguments: the value; undef gives the empty string
    Returns: the JSON string, with its quotes
=cut

#-------------------------------------------------------
sub json_string
{
    my ($value) = @_;
    return JSON->new->allow_nonref->encode($value // '');
}

# ubuntu_autoinstall_packages: the packages of the pkglist records (whole lines, as
# get_pkglist_records returns them) that a Subiquity autoinstall can install through its packages
# list. A record holds one or more space-separated packages, as the preseed path reads it, each a
# plain name or a task. A version pin or a target release stays with ospkgs, because the installer
# runs apt-get without --allow-downgrades and a pin can require one, and so does a name with an
# architecture qualifier, because a foreign architecture is enabled by a postscript that runs later. A preseed directive, told by its question type, a record that begins with a removal
# or a group, which ospkgs removes or installs whole, a removal written with a trailing hyphen as
# apt-get reads it, or a marker has
# no autoinstall form, a comment ends the packages of a record, and a record with a token that is
# none of these is left out whole. A list
# that carries a #ENV: setting, which only ospkgs can pass to apt-get, or an unreadable include is
# left to ospkgs whole; ospkgs still applies the whole list after the install.
my %PRESEED_TYPE = map { $_ => 1 } qw(string boolean select multiselect note password text seen title error);

sub ubuntu_autoinstall_packages
{
    my @records = grep { defined } @_;
    return () if grep { /#(?:ENV:|INCLUDEBAD:)/ } @records;
    my (@packages, %seen);
  RECORD: foreach my $record (@records) {
        my @tokens = grep { length } split( /\s+/, $record );
        next unless @tokens;
        next if @tokens >= 3 && $PRESEED_TYPE{ $tokens[2] };
        next if $tokens[0] =~ /^[-@]/;    # ospkgs removes or installs the whole record
        my @found;
        foreach my $token (@tokens) {
            last if $token =~ /^#/;
            next if $token =~ /^[-@]/ || $token =~ /-$/;
            next RECORD unless $token =~ m{^[a-z0-9][a-z0-9+.-]*(?::[a-z0-9-]+)?(?:[=/][^\s/=]+|\^)?$};
            next if $token =~ m{[:=/]};
            push @found, $token;
        }
        push @packages, grep { !$seen{$_}++ } @found;
    }
    return @packages;
}

# ubuntu_autoinstall_items: the list items for the pkglist packages at the token's indentation,
# leaving out packages the items above the token already name, each quoted so a name such as null
# or true stays a string. The time daemons exclude each
# other, so when the template names one, the pkglist's stay with ospkgs, as they did before.
my %UBUNTU_TIME_DAEMON = map { $_ => 1 } qw(chrony ntp ntpsec ntpdate ntpsec-ntpdate openntpd systemd-timesyncd);

sub ubuntu_autoinstall_items
{
    my ($indent, $listed, $packages) = @_;
    my %named = map { $_ => 1 } ( $listed =~ /^[ \t]*- (\S+)[ \t]*$/mg );
    my $fixed_time_daemon = grep { $UBUNTU_TIME_DAEMON{$_} } keys %named;
    my @items = grep { !$named{$_} } @$packages;
    @items = grep { !$UBUNTU_TIME_DAEMON{ (split /[:=\/^]/, $_)[0] } } @items if $fixed_time_daemon;
    return join( '', map { "$indent- \"$_\"\n" } @items );
}

sub ubuntu_subiquity_apt_mirror
{
    my ($osarch) = @_;

    my $default = xCAT::Utils->ubuntu_default_mirror($osarch || 'amd64');

    my $site_tab = xCAT::Table->new('site');
    return $default unless $site_tab;
    my $ent = $site_tab->getAttribs({ key => 'ubuntu_apt_mirror' }, 'value');
    return ($ent && defined($ent->{value}) && length($ent->{value})) ? $ent->{value} : $default;
}

# The key curtin names in the Deb822 source it writes for the primary apt mirror on 24.04 and later.
my $UBUNTU_ARCHIVE_KEYRING = '/usr/share/keyrings/ubuntu-archive-keyring.gpg';

# The apt lines that keep the recommended packages out of the install. ospkgs installs without
# them and the installer matches it. ppc64el is the exception: curtin installs a bootloader
# package of its own for UEFI and for s390x only, and on a PReP machine install_grub runs
# "dpkg-reconfigure grub-ieee1275" on a package the Ubuntu kernel image only recommends.
sub ubuntu_subiquity_no_recommends_lines
{
    my ($osarch) = @_;

    return () if defined($osarch) && $osarch =~ /^ppc64/i;
    return (q(    conf: 'APT::Install-Recommends "false";'));
}

sub ubuntu_subiquity_apt_config
{
    my ($media_dir, $osarch, $pkgdirs) = @_;
    my $use_deb822 = ubuntu_subiquity_uses_deb822_sources($media_dir);
    my $online_mirror    = ubuntu_subiquity_apt_mirror($osarch);
    my $mirror_key       = $use_deb822 ? $UBUNTU_ARCHIVE_KEYRING : '';
    my @otherpkg_sources = map { ubuntu_subiquity_otherpkg_source_spec( $_, $mirror_key, $online_mirror ) } ubuntu_subiquity_otherpkg_sources();
    my @pkgdir_sources   = ubuntu_subiquity_pkgdir_source_specs( $pkgdirs, $mirror_key, $online_mirror );

    # apt rejects two sources for one repository whose options differ, so a pkgdir entry that repeats an
    # otherpkgs repository adds its components to that source instead
    my %otherpkg_by_key = map { ( my $uri = $_->{uri} ) =~ s{/+$}{}; ( "$uri $_->{suites}" => $_ ) } @otherpkg_sources;
    @pkgdir_sources = grep {
        ( my $uri = $_->{uri} ) =~ s{/+$}{};
        my $other = $otherpkg_by_key{"$uri $_->{suites}"};
        ubuntu_subiquity_add_components( $other, $_->{components} ) if $other;
        !$other;
    } @pkgdir_sources;

    if ($online_mirror) {
        # Online install: use the configured archive as the primary apt mirror so
        # Subiquity/curtin can fetch whatever the minimal media lacks. No
        # disable_suites / offline fallback here -- updates & security stay enabled.
        my @lines = (
            '  apt:',
            '    preserve_sources_list: false',
            '    geoip: false',
            ubuntu_subiquity_no_recommends_lines($osarch),
            '    mirror-selection:',
            '      primary:',
            "      - uri: $online_mirror",
        );
        # curtin sends the -security pocket to security.ubuntu.com unless told otherwise. A site
        # that names its own mirror may not reach that host, and the Ubuntu mirrors carry the pocket.
        if ($online_mirror ne xCAT::Utils->ubuntu_default_mirror($osarch || 'amd64')) {
            push @lines, '    security:';
            push @lines, '      - arches: [default]';
            push @lines, "        uri: $online_mirror";
        }
        # On 20.04/22.04 Subiquity renders the target's sources.list from the install media
        # alone, so in-target apt cannot find packages the ISO does not carry (chrony). Add the
        # online archive through `sources:` -- `sources_list:` is a curtin key Subiquity's
        # schema ignores. Excluded on Deb822 releases, where the primary mirror already lands
        # in ubuntu.sources and these legacy .list files would duplicate the same suites.
        my $need_sources_block = !$use_deb822;
        if ($need_sources_block) {
            push @lines, '    sources:';
            push @lines, '      xcat-ubuntu-archive.list:';
            push @lines, qq(        source: "deb $online_mirror \$RELEASE main restricted universe multiverse");
            push @lines, '      xcat-ubuntu-updates.list:';
            push @lines, qq(        source: "deb $online_mirror \$RELEASE-updates main restricted universe multiverse");
        }
        if (@otherpkg_sources || @pkgdir_sources) {
            push @lines, '    sources:' unless $need_sources_block;
            my $index = 0;
            foreach my $source (@otherpkg_sources) {
                push @lines, ubuntu_subiquity_source_lines( "xcat-otherpkgs-$index", $source, $use_deb822 );
                $index++;
            }
            $index = 0;
            foreach my $source (@pkgdir_sources) {
                push @lines, ubuntu_subiquity_source_lines( "xcat-pkgdir-$index", $source, $use_deb822 );
                $index++;
            }
        }
        return join( "\n", @lines );
    }

    my @lines = (
        '  apt:',
        '    preserve_sources_list: false',
        '    fallback: offline-install',
        '    geoip: false',
        ubuntu_subiquity_no_recommends_lines($osarch),
        '    disable_suites:',
        '      - updates',
        '      - backports',
        '      - security',
    );

    if ($use_deb822) {
        if (ubuntu_subiquity_uses_generated_cdrom_source($media_dir)) {
            # Ubuntu 26.04 and newer Subiquity overlays provide cdrom.sources.
            # Rendering a second file:///cdrom source triggers apt option conflicts.
            # Curtin still requires a valid Deb822 template, so write an inactive source.
            push @lines, '    sources_list: |';
            push @lines, '      Types: deb';
            push @lines, '      URIs: http://xcat.invalid/disabled';
            push @lines, '      Suites: $RELEASE';
            push @lines, '      Components: main';
            push @lines, '      Enabled: no';
        } else {
            push @lines, '    sources_list: |';
            push @lines, '      Types: deb';
            push @lines, '      URIs: file:///cdrom';
            push @lines, '      Suites: $RELEASE';
            push @lines, '      Components: main universe restricted multiverse';
            push @lines, '      Check-Date: no';
        }

        foreach my $source (@otherpkg_sources) {
            push @lines, '';
            push @lines, '      Types: deb';
            push @lines, "      URIs: $source->{uri}";
            push @lines, "      Suites: $source->{suites}";
            push @lines, '      Components:' . ( length $source->{components} ? " $source->{components}" : '' );
            push @lines, '      Trusted: yes';
        }
        foreach my $source (@pkgdir_sources) {
            push @lines, '';
            push @lines, '      Types: deb';
            push @lines, "      URIs: $source->{uri}";
            push @lines, "      Suites: $source->{suites}";
            push @lines, '      Components:' . ( length $source->{components} ? " $source->{components}" : '' );
            push @lines, '      Trusted: yes' if $source->{trusted};
        }
    } else {
        push @lines, '    mirror-selection:';
        push @lines, '      primary:';
        push @lines, '      - uri: file:/cdrom';

        if (@otherpkg_sources || @pkgdir_sources) {
            push @lines, '    sources:';
            my $index = 0;
            foreach my $source (@otherpkg_sources) {
                push @lines, "      xcat-otherpkgs-$index.list:";
                push @lines, qq(        source: "$source->{line}");
                $index++;
            }
            $index = 0;
            foreach my $source (@pkgdir_sources) {
                push @lines, "      xcat-pkgdir-$index.list:";
                push @lines, qq(        source: "$source->{line}");
                $index++;
            }
        }
    }

    return join( "\n", @lines );
}

# ubuntu_subiquity_pkgdir_source_specs: the apt sources of the entries after the install media in
# an osimage pkgdir value, which mkinstall hands over as pkgdirs and ospkgs receives as OSPKGDIR.
# An entry written as "URL suite components" is an apt source line, as ospkgs writes it, and a
# suite that is an exact path needs no component. A local directory that is a flat repository is
# served by the management node and trusted, as an otherpkgdir is. Anything else is no apt source
# for ospkgs either and is left out. An entry that names an Ubuntu archive mirror the installer
# already has a source for, the configured one or a default one, carries that source's signing
# key, the archive keyring on the Deb822 releases and none before them: apt rejects a second source
# for the same suite whose signing key differs.
sub ubuntu_subiquity_pkgdir_source_specs
{
    my ( $pkgdirval, $mirror_key, @mirrors ) = @_;
    $mirror_key //= '';
    my %signed_uri = ubuntu_subiquity_signed_mirror_uris(@mirrors);
    my @specs;
    foreach my $entry ( split( /,/, $pkgdirval // '' ) ) {
        $entry =~ s/^\s+|\s+$//g;
        next if $entry eq '';
        if ( $entry =~ m{^https?://} ) {
            my ( $uri, $suite, @components ) = split( /\s+/, $entry );
            next unless defined $suite && ( @components || $suite =~ m{/$} );
            ( my $bare = $uri ) =~ s{/+$}{};
            my %spec = ( uri => $uri, suites => $suite, components => join( ' ', @components ), trusted => 0, signed_by => $signed_uri{$bare} ? $mirror_key : '' );
            $spec{line} = ubuntu_subiquity_source_line( \%spec );
            push @specs, \%spec;
        }
        elsif ( $entry !~ m{^[a-z]+://} && ubuntu_subiquity_local_apt_repo($entry) ) {
            my $uri = ubuntu_subiquity_pkgdir_uri($entry);
            my %spec = ( uri => $uri, suites => './', components => '', trusted => 1, signed_by => '' );
            $spec{line} = ubuntu_subiquity_source_line( \%spec );
            push @specs, \%spec;
        }
    }

    # a directory and its own URL are one repository: one source, with the trust and components of both
    my ( %kept, @unique );
    foreach my $spec (@specs) {
        ( my $uri = $spec->{uri} ) =~ s{/+$}{};
        if ( my $first = $kept{"$uri $spec->{suites}"} ) {
            $first->{trusted}   ||= $spec->{trusted};
            $first->{signed_by} ||= $spec->{signed_by};
            ubuntu_subiquity_add_components( $first, $spec->{components} );
            next;
        }
        push @unique, $kept{"$uri $spec->{suites}"} = $spec;
    }
    return @unique;
}


sub ubuntu_subiquity_otherpkg_sources
{
    my $nodetype_tab = xCAT::Table->new('nodetype');
    return unless $nodetype_tab;

    my $nodetype_ent = $nodetype_tab->getNodeAttribs( $node, ['provmethod'] );
    return unless $nodetype_ent && $nodetype_ent->{provmethod};

    my $linuximage_tab = xCAT::Table->new('linuximage');
    return unless $linuximage_tab;

    my $linuximage_ent = $linuximage_tab->getAttribs( { imagename => $nodetype_ent->{provmethod} }, 'otherpkgdir' );
    return unless $linuximage_ent && $linuximage_ent->{otherpkgdir};

    my @sources;
    foreach my $otherpkgdir ( split( /,/, $linuximage_ent->{otherpkgdir} ) ) {
        $otherpkgdir =~ s/^\s+|\s+$//g;
        next unless $otherpkgdir;
        next if $otherpkgdir !~ m{^https?://} && !ubuntu_subiquity_local_apt_repo($otherpkgdir);

        my $uri = ubuntu_subiquity_pkgdir_uri($otherpkgdir);
        push @sources, $uri;
    }

    return @sources;
}

# ubuntu_subiquity_add_components: the components of a repeated repository join the source kept for it.
sub ubuntu_subiquity_add_components
{
    my ( $spec, $components ) = @_;
    my %have = map { $_ => 1 } split( ' ', $spec->{components} );
    $spec->{components} = join( ' ', split( ' ', $spec->{components} ), grep { !$have{$_}++ } split( ' ', $components // '' ) );
    $spec->{line} = ubuntu_subiquity_source_line($spec);
    return;
}

# ubuntu_subiquity_signed_mirror_uris: the apt mirror the installer already has a source for, the
# configured one or the architecture default, without a trailing slash.
sub ubuntu_subiquity_signed_mirror_uris
{
    my (@mirrors) = @_;
    return map { ( my $uri = $_ ) =~ s{/+$}{}; ( $uri => 1 ) } grep { defined && length } @mirrors;
}

# ubuntu_subiquity_source_line: the one-line form of a source, with the option its Deb822 form carries.
sub ubuntu_subiquity_source_line
{
    my ($spec) = @_;
    my @option = $spec->{trusted} ? ('[trusted=yes]') : $spec->{signed_by} ? ("[signed-by=$spec->{signed_by}]") : ();
    return join( ' ', 'deb', @option, $spec->{uri}, $spec->{suites}, grep { length } $spec->{components} );
}

# ubuntu_subiquity_otherpkg_source_spec: the apt source of one otherpkgdir entry the installer gets.
# A bare URL or a local repository is a flat trusted repository, as otherpkgs treats it. An entry
# written as URL, suite and components is that source, trusted as well, unless the URL is an Ubuntu
# archive mirror the installer already has a source for: that one gets the same signing key and no
# trust, since apt rejects a second source for one suite whose options differ.
sub ubuntu_subiquity_otherpkg_source_spec
{
    my ( $entry, $mirror_key, @mirrors ) = @_;
    my ( $uri, $suite, @components ) = split( /\s+/, $entry );
    my %spec = ( uri => $uri, suites => './', components => '', trusted => 1, signed_by => '' );
    if ( defined $suite && length $suite ) {
        my %signed = ubuntu_subiquity_signed_mirror_uris(@mirrors);
        ( my $bare = $uri ) =~ s{/+$}{};
        @spec{qw(suites components)} = ( $suite, join( ' ', @components ) );
        @spec{qw(trusted signed_by)} = ( 0, $mirror_key // '' ) if $signed{$bare};
    }
    $spec{line} = ubuntu_subiquity_source_line( \%spec );
    return \%spec;
}

# ubuntu_subiquity_source_lines: one entry of the autoinstall sources mapping, a one-line source
# before Deb822 and a Deb822 stanza from 24.04 on: curtin converts a one-line source to Deb822
# there and keeps only its type, URI, suite and components, so a trusted repository would come out
# unsigned and be rejected.
sub ubuntu_subiquity_source_lines
{
    my ( $name, $source, $use_deb822 ) = @_;
    return ( "      $name.list:", qq(        source: "$source->{line}") ) unless $use_deb822;
    my @lines = (
        "      $name.sources:",
        '        source: |',
        '          Types: deb',
        "          URIs: $source->{uri}",
        "          Suites: $source->{suites}",
        '          Components:' . ( length $source->{components} ? " $source->{components}" : '' ),
    );
    push @lines, "          Signed-By: $source->{signed_by}" if $source->{signed_by};
    push @lines, '          Trusted: yes' if $source->{trusted};
    return @lines;
}

sub ubuntu_subiquity_uses_deb822_sources
{
    my ($media_dir) = @_;
    return ubuntu_subiquity_release_at_least( $media_dir, '24.0' );
}

sub ubuntu_subiquity_uses_generated_cdrom_source
{
    my ($media_dir) = @_;
    return ubuntu_subiquity_release_at_least( $media_dir, '26.0' );
}

sub ubuntu_subiquity_release_at_least
{
    my ( $media_dir, $minimum ) = @_;
    my $release = ubuntu_subiquity_release($media_dir);

    foreach my $version ( $release =~ m{ubuntu(\d{2}\.\d+)}g ) {
        return 1 if xCAT::Utils->version_cmp( $version, $minimum ) >= 0;
    }
    return 0;
}

sub ubuntu_subiquity_release
{
    my ($media_dir) = @_;
    my $release = $media_dir || '';

    if ( !$release ) {
        my $nodetype_tab = xCAT::Table->new('nodetype');
        my $nodetype_ent = $nodetype_tab ? $nodetype_tab->getNodeAttribs( $node, ['os'] ) : undef;
        $release = $nodetype_ent->{os} if $nodetype_ent && $nodetype_ent->{os};
    }

    return $release;
}

sub ubuntu_subiquity_local_apt_repo
{
    my ($path) = @_;
    return 0 unless $path && -d $path;
    return 1 if ( -f "$path/Packages" || -f "$path/Packages.gz" ) && -f "$path/Release";
    return 0;
}

sub ubuntu_subiquity_pkgdir_uri
{
    my ($path) = @_;
    $path ||= '/install';
    $path =~ s/\s+$//;
    $path =~ s{/+$}{};

    return $path if $path =~ m{^https?://};

    $path = "/$path" if $path !~ m{^/};
    my $url_host = $master_uri_host || $master;
    return "http://$url_host$httpportsuffix$path";
}

sub tabdb
{
    my $table   = shift;
    my $key     = shift;
    my $field   = shift;
    my $blankok = shift;

    if (%::GLOBAL_TAB_HASH && defined($::GLOBAL_TAB_HASH{$table})) {
        if (!defined($::GLOBAL_TAB_HASH{$table}{$key})) {
            return "''";
        }

        if (defined($::GLOBAL_TAB_HASH{$table}{$key}{$field})) {
            return "'" . $::GLOBAL_TAB_HASH{$table}{$key}{$field} . "'";
        } else {
            return "''";
        }

    }

    my $tabh = xCAT::Table->new($table);
    unless ($tabh) {
        $tmplerr = "Unable to open table named $table";
        if ($table =~ /\.tab/) {
            $tmplerr .= " (.tab should not be specified as part of the table name in xCAT 2, as seems to be the case here)";
        }
        return "";
    }
    my $ent;
    my $bynode = 0;
    if ($key eq "THISNODE" or $key eq '$NODE') {
        $ent = $tabh->getNodeAttribs($node, [$field]);
        $key = "node=$node";
    } else {
        my %kp;
        foreach (split /,/, $key) {
            my $key;
            my $val;
            if ($_ eq 'THISNODE' or $_ eq '$NODE') {
                $bynode = 1;
            } else {
                ($key, $val) = split /=/, $_;
                $kp{$key} = $val;
            }
        }
        if ($bynode) {
            my @ents = $tabh->getNodeAttribs($node, [ keys %kp, $field ]);
            my $tent;    #Temporary ent
          TENT: foreach $tent (@ents) {
                foreach (keys %kp) {
                    unless ($kp{$_} eq $tent->{$_}) {
                        next TENT;
                    }
                }        #If still here, we found it
                $ent = $tent;

            }
        } else {
            ($ent) = $tabh->getAttribs(\%kp, $field);
        }
    }
    $tabh->close;
    unless ($ent and defined($ent->{$field})) {
        unless ($blankok) {
            if ($field eq "xcatmaster") {
                my $ipfn;
                my $ipv6_only = defined($node_ipv6_only)
                  ? $node_ipv6_only
                  : xCAT::NetworkUtils->node_is_ipv6_only($node);
                my @ipfnd = $ipv6_only
                  ? xCAT::NetworkUtils->my_ip_facing_family($node, 6)
                  : xCAT::NetworkUtils->my_ip_facing($node);
                unless ($ipfnd[0]) { $ipfn = $ipfnd[1]; }
                if ($ipfn) {
                    return $ipfn;
                }
            }

            #$tmplerr="Unable to find requested $field from $table, with $key";
            my $savekey = $key;
            $key = '$NODE'; # make sure we use getNodeAttribs when get_replacement
                            # calls this routine (tabdb)
            my $rep = get_replacement($table, $key, $field);
            $key = $savekey; # restore just in case we rely on the node=$node setting
            if ($rep) {
                return tabdb($rep->[0], $rep->[1], $rep->[2]);
            } else {
                $tmplerr = "Unable to find requested field <$field> from table <$table>, with key <$key>"
            }
        }
        return "";

        #return "#TABLEBAD:$table:field $field not found#";
    } else {

        # check for site.xcatdebugmode
        if (($table =~ /site/) and ($key =~ /xcatdebugmode/)) {
            if ((($ent->{$field}) ne "0") and (($ent->{$field}) ne "1") and (($ent->{$field}) ne "2")) {
                $tmplerr = "Unable to recognise field <$field> from table <$table>, with key <$key>. Please enter '0' '1' or '2'"
            }
        }
    }
    return $ent->{$field};


    #if($key =~ /^\$/) {
    #	$key =~ s/^\$//;
    #	$key = $ENV{$key};
    #}
    #if($field =~ /^\$/) {
    #	$field =~ s/^\$//;
    #	$field = $ENV{$field};
    #}
    #if($field == '*') {
    #	$field = 1;
    #	$all = 1;
    #}

    #--$field;

    #if($field < 0) {
    #	return "#TABLE:field not found#"
    #}

    #open(TAB,$table) || \
    #	return "#TABLE:cannot open $table#";

    #while(<TAB>) {
    #	if(/^$key(\t|,| )/) {
    #		m/^$key(\t|,| )+(.*)/;
    #		if($all == 1) {
    #			return "$2";
    #		}
    #		@fields = split(',',$2);
    #		if(defined $fields[$field]) {
    #			return "$fields[$field]";
    #		}
    #		else {
    #			return "#TABLE:field not found#"
    #		}
    #	}
    #}

    #close(TAB);
    #return "#TABLE:key not found#"
}

sub get_replacement {
    my $table = shift;
    my $key   = shift;
    my $field = shift;
    my $rep;
    if (exists($tab_replacement{"$table:$field"})) {
        my $repstr = $tab_replacement{"$table:$field"};
        if ($repstr) {
            my @a = split(':', $repstr);
            if (@a > 2) {
                $rep = \@a;
            } else {
                $rep->[0] = $a[0];
                $rep->[1] = $key;
                $rep->[2] = $a[1];
            }
        }
    }
    return $rep;
}

#  This routine is used in the creation of the mypostscript file and is defined
# in /opt/xcat/share/xcat/templates/mypostcript/mypostscript.tmpl
# It cannot be moved to another perl library, due to migration problems.
#
sub enablesshbetweennodes
{
    my $node = shift;
    my $result;

    my $enablessh = xCAT::TableUtils->enablessh($node);
    if ($enablessh == 1) {
        $result = "'YES'";
    } else {
        $result = "'NO'";
    }

    return $result;
}

sub getNM_GW()
{
    my $ip = shift;

    my $nettab = xCAT::Table->new("networks");
    if ($nettab) {
        my @nets = $nettab->getAllAttribs('net', 'mask', 'gateway');
        foreach my $net (@nets) {
            if (xCAT::NetworkUtils::isInSameSubnet($net->{'net'}, $ip, $net->{'mask'}, 0)) {
                return (xCAT::NetworkUtils::formatNetmask($net->{'mask'}, 0, 1), $net->{'gateway'});
            }
        }
    }

    return (undef, undef);
}

sub _sle15_install_product_name {
    my ($subdir) = @_;

    if ($subdir =~ /^Module-SAP-/) {
        return;
    }

    if ($subdir =~ /^Module-/) {
        return "sle-" . lc($subdir);
    }

    if ($subdir =~ /^Product-SUSE-Manager-Server|^Product-SLES_SAP|^Product-SLED/) {
        # Skip product directories that are not generic SLES; these can conflict with SLE 15 installs.
        return;
    }

    if ($subdir =~ /^Product-(.+)$/) {
        return $1;
    }

    return;
}



1;
