# IBM(c) 2007 EPL license http://www.eclipse.org/legal/epl-v10.html
package xCAT_plugin::debian;

BEGIN
{
    $::XCATROOT = $ENV{'XCATROOT'} ? $ENV{'XCATROOT'} : '/opt/xcat';
}
use lib "$::XCATROOT/lib/perl";
use Storable qw(dclone);
use Sys::Syslog;
use File::Temp qw/tempdir/;
use xCAT::Table;
use xCAT::MediaPerms;
use xCAT::Utils;
use xCAT::SvrUtils;
use xCAT::UFTP;
use xCAT::MsgUtils;
use xCAT::ConsolePolicy;
use xCAT::SubiquityUtils;
use Data::Dumper;
use Getopt::Long;
Getopt::Long::Configure("bundling");
Getopt::Long::Configure("pass_through");
use File::Path;
use File::Copy;

use Socket;

#use strict;
my $useflowcontrol = "0";
my @cpiopid;

##############################################################################
#
# Author:
#
# Arif Ali (OCF plc) <mail@arif-ali.co.uk>
#
# Notes:
#
# This will not work with Ubuntu Desktop Edition, as all the packages are in
# a compressed image, and not readily available for creating images. So will
# only support Server ISOs.
#
#
#
# ChangeLog:
#
# 13 Aug 2010 - Initial release
#             - Implementation of only copycd
#             - Tested with 9.10 desktop and server ISOs
# 06 Oct 2010 - Added copycd support for Ubuntu 10.04 Server (LTS releases)
#             - Added support for mkinstall, install successfull for 10.04
#               -> used function from anaconda.pm
#               -> Need to cleanup so that it has no references to rhel
# 07 Oct 2010 - Added preprocess_request (direct copy from anaconda.pm)
#
##############################################################################

sub handled_commands
{
    return {
        copycd      => "debian",
        mknetboot   => "nodetype:os=(ubuntu.*)|(debian.*)",
        mkinstall   => "nodetype:os=(ubuntu.*)|(debian.*)",
        mkstatelite => "nodetype:os=(ubuntu.*)|(debian.*)",
    };
}

sub preprocess_request
{
    my $req      = shift;
    my $callback = shift;
    return [$req];    #calls are only made from pre-farmed out scenarios
    if ($req->{command}->[0] eq 'copycd')
    {                 #don't farm out copycd
        return [$req];
    }

    my $stab = xCAT::Table->new('site');
    my $sent;
    ($sent) = $stab->getAttribs({ key => 'sharedtftp' }, 'value');
    unless ($sent
        and defined($sent->{value})
        and ($sent->{value} eq "no" or $sent->{value} eq "NO" or $sent->{value} eq "0"))
    {

        #unless requesting no sharedtftp, don't make hierarchical call
        return [$req];
    }

    my %localnodehash;
    my %dispatchhash;
    my $nrtab = xCAT::Table->new('noderes');
    my $nrents = $nrtab->getNodesAttribs($req->{node}, [qw(tftpserver servicenode)]);
    foreach my $node (@{ $req->{node} })
    {
        my $nodeserver;
        my $tent = $nrents->{$node}->[0]; #$nrtab->getNodeAttribs($node, ['tftpserver']);
        if ($tent) { $nodeserver = $tent->{tftpserver} }
        unless ($tent and $tent->{tftpserver})
        {
            $tent = $nrents->{$node}->[0]; #$nrtab->getNodeAttribs($node, ['servicenode']);
            if ($tent) { $nodeserver = $tent->{servicenode} }
        }
        if ($nodeserver)
        {
            $dispatchhash{$nodeserver}->{$node} = 1;
        }
        else
        {
            $localnodehash{$node} = 1;
        }
    }
    my @requests;
    my $reqc = {%$req};
    $reqc->{node} = [ keys %localnodehash ];
    if (scalar(@{ $reqc->{node} })) { push @requests, $reqc }

    foreach my $dtarg (keys %dispatchhash)
    {    #iterate dispatch targets
        my $reqcopy = {%$req};    #deep copy
        $reqcopy->{'_xcatdest'} = $dtarg;
        $reqcopy->{node} = [ keys %{ $dispatchhash{$dtarg} } ];
        push @requests, $reqcopy;
    }
    return \@requests;
}

sub process_request
{
    my $request  = shift;
    my $callback = shift;
    my $doreq    = shift;
    my $distname = undef;
    my $arch     = undef;
    my $path     = undef;
    if ($::XCATSITEVALS{"useflowcontrol"}) { $useflowcontrol = $::XCATSITEVALS{"useflowcontrol"}; }
    if ($request->{command}->[0] eq 'copycd')
    {
        return copycd($request, $callback, $doreq);
    }
    elsif ($request->{command}->[0] eq 'mkinstall')
    {
        return mkinstall($request, $callback, $doreq);
    }
    elsif ($request->{command}->[0] eq 'mknetboot' or
        $request->{command}->[0] eq 'mkstatelite')
    {
        return mknetboot($request, $callback, $doreq);
    }
}

# Check whether the dracut is supported by this os
sub using_dracut
{
    my $os = shift;
    if ($os =~ /ubuntu(\d+)/) {
        if ($1 >= 12.04) {
            return 1;
        }
    } elsif ($os =~ /debian(\d+)/) {
        if ($1 >= 6.0) {
            return 1;
        }
    }

    return 0;
}

# Check whether the new subiquity installer is used by this os
sub using_subiquity
{
    my $os = shift;
    my $tmplfile = shift;
    if ($os =~ /ubuntu(\d+\.\d+)/) {
        if (($1 >= 20.04) and ($tmplfile =~ /subiquity/)) {
            return 1;
        }
    }

    return 0;
}

# The first readable pair wins, so netboot trees precede live images and a
# hardware-enablement kernel precedes the release one.
my %INSTALL_BOOT_FILES = (
    'x86' => [
        [ 'install/hwe-netboot/ubuntu-installer/{darch}/linux', 'install/hwe-netboot/ubuntu-installer/{darch}/initrd.gz' ],
        [ 'install/netboot/ubuntu-installer/{darch}/linux',     'install/netboot/ubuntu-installer/{darch}/initrd.gz' ],
        [ 'install/netboot/vmlinuz',                            'install/netboot/initrd.gz' ],
        [ 'casper/hwe-vmlinuz',                                 'casper/hwe-initrd' ],
        [ 'casper/vmlinuz',                                     'casper/initrd' ],
    ],
    'ppc64' => [
        [ 'install/netboot/ubuntu-installer/{darch}/vmlinux', 'install/netboot/ubuntu-installer/{darch}/initrd.gz' ],
        [ 'install/vmlinux',                                  'install/netboot/initrd.gz' ],
        [ 'casper/hwe-vmlinux',                               'casper/hwe-initrd' ],
        [ 'casper/vmlinux',                                   'casper/initrd' ],
    ],
    'riscv64' => [
        [ 'casper/vmlinux', 'casper/initrd' ],
    ],
);

sub install_boot_files
{
    my ($arch, $darch, $pkgdir) = @_;
    return unless defined($arch) && defined($pkgdir);
    $darch = '' unless defined $darch;

    my $family =
        $arch =~ /x86/i     ? 'x86'
      : $arch =~ /ppc64/i   ? 'ppc64'
      : $arch =~ /riscv64/i ? 'riscv64'
      :                       undef;
    return unless $family;

    foreach my $candidate (@{ $INSTALL_BOOT_FILES{$family} }) {
        my ($kernel, $initrd) = @{$candidate};
        s/\{darch\}/$darch/g for ($kernel, $initrd);
        ($kernel, $initrd) = ("$pkgdir/$kernel", "$pkgdir/$initrd");
        return ($kernel, $initrd) if -r $kernel and -r $initrd;
    }
    return;
}

# The grub2 image on the media boots only from the media: it carries a built-in
# configuration that looks for the live filesystem and never reads the network
# configuration nodeset writes. A netboot image is built from the grub2 package
# the media ships instead.
my %MEDIA_GRUB2_BUILDS = (
    'riscv64' => {
        format  => 'riscv64-efi',
        package => 'grub-efi-riscv64-bin',
        machine => 0x5064,
    },
);

# Where the loader looks for the configuration nodeset writes, stored inside the image.
my $GRUB2_PREFIX = '/boot/grub2';

# The modules the network path needs before it can read a configuration file.
my @GRUB2_NETBOOT_MODULES = qw(
  efinet tftp http net normal linux echo test configfile
  search search_label search_fs_uuid search_fs_file
  gzio part_gpt part_msdos ext2 fat all_video video font terminal reboot halt
);

sub install_media_grub2_loader {
    my ($path, $arch, $callback) = @_;

    my $build = $MEDIA_GRUB2_BUILDS{$arch};
    return unless $build;

    my $tftpdir = xCAT::TableUtils->getTftpDir();
    unless ($tftpdir) {
        _no_grub2_loader($arch, 'the TFTP directory is not known', $callback);
        return;
    }
    my $target = "$tftpdir/boot/grub2/grub2.$arch";
    return $target if _is_netboot_loader($target, $build);

    # A file that failed the check is left where it is. The check cannot tell an image built for
    # another boot path from one this plugin did not build: the loader on the media carries the
    # same modules and differs only in the prefix. Moving a file aside on that evidence can take
    # a working loader away from every node of the architecture, so it is replaced only once a
    # working one exists, by the rename below.
    my $kept = -e $target ? 1 : 0;

    my ($package) = glob("$path/pool/main/g/grub2/$build->{package}_*_$arch.deb");
    unless ($package && -r $package) {
        _no_grub2_loader($arch, "the media carry no $build->{package} package", $callback, $kept);
        return;
    }

    my $workdir = tempdir(CLEANUP => 1);
    if (system('dpkg-deb', '-x', $package, $workdir) != 0) {
        _no_grub2_loader($arch, "$package could not be unpacked", $callback, $kept);
        return;
    }

    my $moduledir = "$workdir/usr/lib/grub/$build->{format}";
    unless (-d $moduledir) {
        _no_grub2_loader($arch, "$package carries no $build->{format} modules", $callback, $kept);
        return;
    }

    mkpath("$tftpdir/boot/grub2");

    # Built beside the target and renamed, so an interrupted run cannot leave a partial
    # loader that nodeset would hand to every node of the architecture.
    my $partial = "$target.$$";
    my $rc = system('grub-mkimage', '-O', $build->{format}, '-d', $moduledir,
        '-p', $GRUB2_PREFIX, '-o', $partial, @GRUB2_NETBOOT_MODULES);
    unless ($rc == 0 and _is_netboot_loader($partial, $build)) {
        unlink $partial;
        _no_grub2_loader($arch, 'grub-mkimage could not build it', $callback, $kept);
        return;
    }
    chmod 0644, $partial;
    unless (rename($partial, $target)) {
        unlink $partial;
        _no_grub2_loader($arch, "it could not be renamed to $target: $!", $callback, $kept);
        return;
    }
    $callback->({ data => "Installed $target from the media" }) if $callback;
    return $target;
}

# UEFI loads the loader as a PE image for one machine, so anything else -- a truncated
# file, a stub carrying only headers, or the loader of another architecture -- cannot boot
# a node and is replaced. The fields below are the ones an image must have to be executed
# at all: sections to load, an entry point to jump to, and the subsystem UEFI runs.
sub _is_uefi_image {
    my ($file, $machine) = @_;

    my $size = -s $file;
    return 0 unless ($machine and $size);
    open(my $fh, '<', $file) or return 0;
    binmode($fh);

    my $ok = 0;
    my ($dos, $coff, $optional);
    if (read($fh, $dos, 64) == 64
        and substr($dos, 0, 2) eq 'MZ'
        and seek($fh, unpack('V', substr($dos, 60, 4)), 0)
        and read($fh, $coff, 24) == 24
        and substr($coff, 0, 4) eq "PE\0\0"
        and unpack('v', substr($coff, 4, 2)) == $machine
        and unpack('v', substr($coff, 6, 2)) > 0
        and read($fh, $optional, 72) == 72
        and unpack('v', substr($optional, 0, 2)) == 0x20b)
    {
        my $entry   = unpack('V', substr($optional, 16, 4));
        my $image   = unpack('V', substr($optional, 56, 4));
        my $headers = unpack('V', substr($optional, 60, 4));
        my $system  = unpack('v', substr($optional, 68, 2));

        # 10 is the EFI application subsystem, the only one the firmware loads.
        $ok = ($entry and $image and $headers and $system == 10
              and $headers <= $size and $image <= $size);
    }
    close($fh);
    return $ok ? 1 : 0;
}

# The modules a net boot cannot happen without. grub-mkimage records the name of every module
# it embeds, so their absence says the file is not a grub2 image built for this boot path,
# whatever its headers claim.
my @GRUB2_REQUIRED_MODULES = qw(efinet tftp http linux normal configfile search);

# grub-mkimage stores the prefix inside the image, so a loader built for this boot path
# carries the directory nodeset writes its configuration into. The image on the media has
# the same modules but no such prefix, which is why it cannot find that configuration: a
# file without it is replaced rather than trusted.
sub _is_netboot_loader {
    my ($file, $build) = @_;

    return 0 unless _is_uefi_image($file, $build->{machine});
    open(my $fh, '<', $file) or return 0;
    binmode($fh);
    my $image = do { local $/; <$fh> };
    close($fh);
    return 0 unless defined $image and index($image, $GRUB2_PREFIX) >= 0;
    for my $module (@GRUB2_REQUIRED_MODULES) {
        return 0 if index($image, "\0$module\0") < 0;
    }
    return 1;
}

# Nothing else on an Ubuntu management node installs this loader, so a node of this
# architecture cannot boot until an administrator supplies one.
sub _no_grub2_loader {
    my ($arch, $reason, $callback, $kept) = @_;

    return unless $callback;
    my $consequence = $kept
      ? "The grub2.$arch already in the boot/grub2 directory of the TFTP root was left alone. It "
        . "was not built for this boot path, so check that nodes of this architecture still boot."
      : "Nodes of this architecture will not boot until one is placed in the boot/grub2 "
        . "directory of the TFTP root.";
    $callback->({
        warning => [ "No grub2.$arch boot loader was installed because $reason. $consequence" ] });
    return;
}

#-------------------------------------------------------

=head3  install_prescript

    Descriptions: Return the pre-install script an Ubuntu or Debian install runs.
    Arguments:
        $platform   - the distribution family, for example ubuntu
        $arch       - the architecture of the node
        $subiquity  - true when the osimage template is a Subiquity autoinstall
    Returns: the full path of the pre-install script

=cut

#-------------------------------------------------------
sub install_prescript
{
    my ($platform, $arch, $subiquity) = @_;
    my $base = "$::XCATROOT/share/xcat/install/scripts/pre.$platform";

    # pre.ubuntu.ppc64 writes a partman recipe, which only the debian-installer
    # reads. Subiquity gets its POWER partitioning from pre.ubuntu.subiquity.
    return "$base.subiquity" if ($subiquity);
    return "$base.ppc64" if (defined($arch) and $arch =~ /ppc64/i and $platform eq "ubuntu");
    return $base;
}

#-------------------------------------------------------

=head3  install_media_is_bootable

    Descriptions: Report whether copied media carries an install kernel and initrd.
    Arguments:
        $arch   - the xCAT architecture of the node
        $darch  - the dpkg architecture
        $pkgdir - the directory copycds wrote the media to
    Returns: 1 when the media can boot a network install, 0 when it cannot

=cut

#-------------------------------------------------------
sub install_media_is_bootable
{
    my ($arch, $darch, $pkgdir) = @_;

    return install_boot_files($arch, $darch, $pkgdir) ? 1 : 0;
}

sub is_ubuntu_live_media
{
    my $media_path = shift;

    return 0 unless ($media_path && -d "$media_path/casper");
    return 1 if (-r "$media_path/casper/install-sources.yaml");

    my @squashfs_images = glob("$media_path/casper/*.squashfs");
    return scalar(@squashfs_images) ? 1 : 0;
}

sub warn_ubuntu_live_media_pkg_source
{
    my $callback = shift;
    my $media_path = shift;

    return unless is_ubuntu_live_media($media_path);

    $callback->({
        warning => [
            "Ubuntu live media was copied successfully, but this media is not a complete Ubuntu apt package mirror. Install osimages can use it, but netboot/statelite image generation with genimage may require additional package sources through linuximage.pkgdir or linuximage.otherpkgdir, such as a local mirror or an explicitly configured HTTP/HTTPS Ubuntu apt repository."
        ]
    });
}

sub copyAndAddCustomizations {
    my $source = shift;
    my $dest   = shift;

    #first, it's simple, we copy...
    copy($source, $dest);

    #next, we apply xCAT customizations to enhance debian installer..
    chdir("$::XCATROOT/share/xcat/install/debian/initoverlay");
    system("find . |cpio -o -H newc | gzip -c - -9 >> $dest");
}

sub copycd
{
    my $request     = shift;
    my $callback    = shift;
    my $doreq       = shift;
    my $distname    = "";
    my $detdistname = "";
    my $installroot;
    my $arch;
    my $path;
    my $isopath;
    $installroot = "/install";
    my $sitetab = xCAT::Table->new('site');

    if ($sitetab)
    {
        (my $ref) = $sitetab->getAttribs({ key => 'installdir' }, 'value');

        #print Dumper($ref);
        if ($ref and $ref->{value})
        {
            $installroot = $ref->{value};
        }
    }

    @ARGV = @{ $request->{arg} };
    GetOptions(
        'n=s' => \$distname,
        'a=s' => \$arch,
        'p=s' => \$copypath,
        'm=s' => \$path,
        'I=s' => \$isopath,
        'i'   => \$inspection,
        'o'   => \$noosimage,
        'w'   => \$nonoverwrite,
    );
    unless ($path)
    {

        #this plugin needs $path...
        return;
    }
    if ($distname
        and $distname !~ /^debian/i
        and $distname !~ /^ubuntu/i)
    {

        #If they say to call it something unidentifiable, give up?
        return;
    }

    unless (-r $path . "/.disk/info")
    {
        #xCAT::MsgUtils->message("S","The CD doesn't look like a Debian CD, exiting...");
        return;
    }

    if ($copypath || $nonoverwrite)
    {
        $callback->({ info => ["copycds on Ubuntu/Debian does not support -p or -w option."] });
        return;
    }

    my $dinfo;
    open($dinfo, $path . "/.disk/info");
    my $line = <$dinfo>;
    chomp($line);
    my @line2 = split(/ /, $line);
    close($dinfo);

    my $isnetinst = 0;
    my $legacyUB20 = "";          # Is this a Ubuntu20.04.1 legacy ISO
    my $prod      = $line2[0];    # The product should be the first word
    my $ver       = $line2[1];    # The version should be the second word
    my $darch     = $line2[6];    # The architecture should be the seventh word

    # Check to see if $darch is defined
    unless ($darch)
    {
        return;
    }

    my $discno = '';
    if ($prod eq "Debian")
    {
        # Debian specific, the arch and version are in different places
        $darch  = $line2[6];
        $ver    = $line2[2];
        $discno = $line2[8];

        # For the purpose of copying the netinst cd before the main one
        # So that we have the netboot images
        $isnetinst = 1 if ($line2[7] eq "NETINST");

        if (!$distname) {
            $distname = "debian" . $ver;
        }
        $detdistname = "debian" . $ver;
    }
    elsif ($prod eq "Ubuntu" or $prod eq "Ubuntu-Server")
    {
        # to cover for LTS releases
        $darch = $line2[7] if ($line2[2] eq "LTS");

        if (!$distname) {
            $distname = "ubuntu" . $ver;
        }
        $detdistname = "ubuntu" . $ver;
        $discno = `cat $path/README.diskdefines | grep 'DISKNUM ' | awk '{print \$3}'`;
    }
    else
    {
        return;
    }

    # So that I can use amd64 below
    my $debarch = $darch;

    my $mapped = xCAT::Utils->xcat_arch_from_debian($darch);
    $darch = $mapped if $mapped;

    if ($darch)
    {
        unless ($arch)
        {
            $arch = $darch;
        }
        if ($arch and ($arch ne $darch) and ($arch ne $debarch))
        {
            $callback->(
                {
                    error =>
                      ["Requested Debian architecture $arch, but media is $darch"],
                    errorcode => [1]
                }
            );
            return;
        }
    }
    if ((-r $path . "/install/vmlinuz") and ($distname =~ /ubuntu20.04/))
    {
        # Presence of /install/vmlinuz file on Ubuntu20.04 iso indicates
        # a legacy (non subiquity installer) image
        $legacyUB20 = "(legacy)";
    }
    if ($inspection) {
        $callback->(
            {
                info => "DISTNAME:$distname" . "$legacyUB20" ." \n" . "ARCH:$debarch\n" . "DISCNO:$discno\n"
            }
        );
        return;
    }
    %{$request} = ();    #clear request we've got it.

    $callback->(
        { data => "Copying media to $installroot/$distname/$arch" });
    my $omask = umask 0022;
    mkpath("$installroot/$distname/$arch");
    link_install_iso("$installroot/$distname/$arch", $isopath, $callback);
    mkpath("$installroot/$distname/$arch/install/netboot") if ($isnetinst);
    umask $omask;
    my $rc;
    $SIG{INT} = $SIG{TERM} = sub {
        foreach (@cpiopid) {
            kill 2, $_;
        }
        if ($path) {
            chdir("/");
            system("umount $path");
        }
    };
    my $kid;
    chdir $path;
    my $numFiles = `find . -print | wc -l`;
    my $child = open($kid, "|-");
    unless (defined $child) {
        $callback->({ error => "Media copy operation fork failure" });
        return;
    }
    if ($child) {
        push @cpiopid, $child;
        my @finddata = `find .`;
        for (@finddata) {
            print $kid $_;
        }
        close($kid);
        $rc = $?;
    } else {
        my $c = "nice -n 20 cpio -vdump $installroot/$distname/$arch";
        my $k2 = open(PIPE, "$c 2>&1 |") ||
          $callback->({ error => "Media copy operation fork failure" });
        push @cpiopid, $k2;
        my $copied = 0;
        my ($percent, $fout);
        while (<PIPE>) {
            next if /^cpio:/;
            $percent = $copied / $numFiles;
            $fout = sprintf "%0.2f%%", $percent * 100;
            $callback->({ sinfo => "$fout" });
            ++$copied;
        }
        exit;
    }

    #  system(
    #    "cd $path; find . | nice -n 20 cpio -dump $installroot/$distname/$arch/"
    #    );
    chmod 0755, "$installroot/$distname/$arch";

    # The media carries its own modes. xCAT serves the install directory over HTTP, so a file
    # the web server cannot read is answered 403 and the node that fetches it cannot boot.
    xCAT::MediaPerms::make_readable("$installroot/$distname/$arch");

    # Need to do this otherwise there will be warning about corrupt Packages file
    # when installing a system

    # Grabs the distribution codename
    my @line = split(" ", `ls -lh $installroot/$distname/$arch/dists/ | grep dr`);
    my $dist = $line[ @line - 1 ];

    # Ensure the uncompressed Packages file exists.  The ISO ships only
    # Packages.gz; an empty Packages file causes apt hash-sum failures
    # during autoinstall because apt reads the zero-length file instead
    # of falling back to the compressed variant.
    my $pkgdir = "$installroot/$distname/$arch/dists/$dist/restricted/binary-$debarch";
    if (-d $pkgdir) {
        my $pkgfile = "$pkgdir/Packages";
        my $pkggz   = "$pkgfile.gz";
        if (-f $pkggz && (! -f $pkgfile || -z $pkgfile)) {
            if (open(my $in, '-|', 'gzip', '-dc', $pkggz)) {
                if (open(my $out, '>', $pkgfile)) {
                    copy($in, $out);
                    close($out);
                }
                close($in);
            }
        } elsif (! -f $pkgfile) {
            open(my $fh, '>', $pkgfile);
            close($fh) if $fh;
        }
    }

    # removes the links unstable and testing, otherwise the repository does not work for debian
    system("rm -f $installroot/$distname/$arch/dists/unstable");
    system("rm -f $installroot/$distname/$arch/dists/testing");

    # copies the netboot files for debian
    if ($isnetinst)
    {
        system("cp install.*/initrd.gz $installroot/$distname/$arch/install/netboot/.");
        system("cp install.*/vmlinuz $installroot/$distname/$arch/install/netboot/.");
    }

    if ($rc != 0)
    {
        $callback->({ error => "Media copy operation failed, status $rc" });
    }
    else
    {
        my $osdistroname = $distname . "-" . $arch;
        my $temppath    = "$installroot/$distname/$arch";
        my @ret = xCAT::SvrUtils->update_osdistro_table($distname, $arch, $temppath, $osdistroname);
        if ($ret[0] != 0) {
            $callback->({ data => "Error when updating the osdistro tables: " . $ret[1] });
        }

        if (($prod eq "Ubuntu") || ($prod eq "Ubuntu-Server")) {
            warn_ubuntu_live_media_pkg_source($callback, $temppath);
        }

        $callback->({ data => "Media copy operation successful" });
        install_media_grub2_loader($temppath, $arch, $callback);
        unless ($noosimage) {
            my @ret = xCAT::SvrUtils->update_tables_with_templates($distname, $arch, $temppath, $osdistroname, $legacyUB20);
            if ($ret[0] != 0) {
                $callback->({ data => "Error when updating the osimage tables: " . $ret[1] });
            }
            my @ret = xCAT::SvrUtils->update_tables_with_diskless_image($distname, $arch, undef, "netboot", $temppath, $osdistroname);
            if ($ret[0] != 0) {
                $callback->({ data => "Error when updating the osimage tables for stateless: " . $ret[1] });
            }
        }
    }
}

#-------------------------------------------------------------------------------

=head3 static_ip6_boot_arg

    The dracut arguments that give an IPv6-only node a static address.

    networks.gateway holds what the administrator wrote, and '<xcatmaster>' is the common
    value. Unresolved it reaches the boot argument as "[<xcatmaster>]", and the node has no
    route to a server off its own link. A gateway that does not resolve is dropped: an
    address with no route still reaches an image server on the same link.

    grub2 adds BOOTIF= to every node. The systemd-network-generator of Ubuntu 26.04 turns
    it into 70-BOOTIF.network, which has no address and sorts before the file of a named
    interface, and it drops an ip= that names no interface. rd.bootif=0 removes that file.
    A node with no installnic gets the name xcatboot0 from its MAC, as on EL.

    Arguments:
        $node        the node being installed
        $net_params  the hash from gen_net_boot_params; reads nicname and mac
        $cfg6        optional coderef, for tests; defaults to getNodeNetworkCfg6
        $resolve     optional coderef, for tests; defaults to ipv6_server_for_node
    Returns:
        the arguments, or undef when the node has no usable address

=cut

#-------------------------------------------------------------------------------
sub static_ip6_boot_arg {
    my ($node, $net_params, $cfg6, $resolve) = @_;

    $net_params ||= {};
    $cfg6    ||= sub { return xCAT::NetworkUtils->getNodeNetworkCfg6($_[0]); };
    $resolve ||= sub { return xCAT::NetworkUtils->ipv6_server_for_node($_[0], $_[1]); };

    my $nicname = $net_params->{nicname};
    my @args;
    unless ($nicname) {
        my $mac = lc(defined($net_params->{mac}) ? $net_params->{mac} : '');
        $mac =~ tr/-/:/;
        if ($mac =~ /\A(?:[0-9a-f]{2}:){5}[0-9a-f]{2}\z/) {
            $nicname = 'xcatboot0';
            push @args, "ifname=$nicname:$mac";
        }
    }

    my ($address, undef, $gateway, $prefix) = $cfg6->($node);
    $gateway = $resolve->($node, $gateway)
      if defined($gateway) && length($gateway);
    my $ip = xCAT::NetworkUtils::dracut_static_ip6($address, $gateway, $prefix, $nicname, $node);
    return unless $ip;
    return join(' ', @args, 'rd.bootif=0', $ip);
}

#-------------------------------------------------------------------------------

=head3 ipv6_only_resolver_args

    The dracut arguments that give an IPv6-only node its name servers and its
    search domain.

    A static ip= gets no DHCP lease, so xcatroot writes resolv.conf from these.

    Arguments:
        $node  the node being booted
    Returns:
        the arguments, space separated, or '' when the node has no IPv6 name server

=cut

#-------------------------------------------------------------------------------
sub ipv6_only_resolver_args {
    my ($node) = @_;

    return xCAT::NetworkUtils::dracut_resolver_args(
        [ xCAT::NetworkUtils->ipv6_nameservers_for_node($node) ],
        xCAT::NetworkUtils->getNodeDomains([$node])->{$node});
}

#-------------------------------------------------------------------------------

=head3 install_iso_name

    The name the install ISO takes inside the install tree.

    Returns:
        the name.

    One name for every distribution, so the kernel command line does not carry
    the name of the media it was built from. casper checks the ISO against the
    initrd with matches_uuid, so a tree serves the ISO it was copied from and
    no other.

=cut

#-------------------------------------------------------------------------------
sub install_iso_name { return 'install.iso'; }

#-------------------------------------------------------------------------------

=head3 link_install_iso

    Link the install ISO into the install tree, so httpd can serve it.

    Arguments:
        $treedir  the install tree of this distribution and architecture
        $isopath  the ISO copycds was given, or undef for a block device
        $callback the callback, for the warning
    Returns:
        1 when the link is in place, 0 when it is not.

    A symbolic link, not a copy: the ISO is 3.2G for Ubuntu 24.04, and the
    xcat.conf that ships with xCAT gives /install "Options FollowSymLinks".

=cut

#-------------------------------------------------------------------------------
sub link_install_iso {
    my ($treedir, $isopath, $callback) = @_;

    return 0 unless defined($isopath) && length($isopath);
    return 0 unless -f $isopath;
    my $link = "$treedir/" . install_iso_name();

    # copycds can be given the ISO that is already in the tree, or the link to it. The
    # unlink below would then delete the media and leave a link pointing at nothing, so
    # the two are compared by device and inode first, which also follows the link.
    my @from = stat($isopath);
    my @to   = stat($link);
    return 1 if @from && @to && $from[0] == $to[0] && $from[1] == $to[1];

    unlink($link);
    unless (symlink($isopath, $link)) {
        $callback->({ warning => ["Cannot link $isopath to $link, so an IPv6-only node cannot install from this media: $!"] })
          if $callback;
        return 0;
    }
    return 1;
}

#-------------------------------------------------------------------------------

=head3 subiquity_iso_url

    The URL that casper downloads the install ISO from.

    Arguments:
        $authority the install server, bracketed when it is IPv6
        $treepath  the install tree path under the document root
    Returns:
        the URL.

=cut

#-------------------------------------------------------------------------------
sub subiquity_iso_url {
    my ($authority, $treepath) = @_;

    return unless defined($authority) && length($authority);
    return unless defined($treepath) && length($treepath);
    return "http://$authority$treepath/" . install_iso_name();
}

#-------------------------------------------------------------------------------

=head3 subiquity_url_kcmdline

    Build the kernel command line for a Subiquity install that fetches its ISO
    over HTTP, which is how an IPv6-only node reaches its root.

    ip=off: casper calls configure_networking only inside
    "if [ -n "$STATICIP" -a "$STATICIP" != frommedia ]", and STATICIP comes from
    ip=. Leaving ip= out therefore skips the whole networking stage, and wget
    answers "Cannot assign requested address" because no interface has an
    address. The value 'off' takes the branch while asking for no IPv4:
    configure_networking reads ip= into IP and treats off as already done.

    ip6=dhcp: casper reads ip6= and configures the interface with dhcpcd -6.
    There is no static form. initramfs-tools reads ip6= in
    scripts/functions:configure_networking, where every value but
    ""/none/done/off runs dhcpcd -6, and a value that is not on/dhcp/any is
    taken as the name of a device. A static address written here would become a
    device name, so the lease dhcpcd takes comes from the dynamic range and
    carries a DUID that matches no reservation. The node is given its reserved
    address by the static netplan in the autoinstall instead, which replaces
    that lease before the installer runs.

    netboot=url: do_urlmount downloads the ISO with casper's own wget, which
    speaks IPv6, and loop-mounts it. nfsroot= is left out, because klibc
    nfsmount has no IPv6 and casper would try it first.

    No toram: do_urlmount has already put the ISO in the initramfs tmpfs, so
    the live filesystem is read from memory and copying it again only doubles
    the memory the node needs.

    Arguments:
        $base       the command line built so far
        $isourl     the URL of the install ISO
        $authority  the install server for the seed URL, bracketed when IPv6
        $node       the node being installed
    Returns:
        the completed command line

=cut

#-------------------------------------------------------------------------------
sub subiquity_url_kcmdline {
    my ($base, $isourl, $authority, $node) = @_;

    my $kcmdline = $base;
    $kcmdline .= " autoinstall ip=off ip6=dhcp boot=casper netboot=url url=${isourl}";
    $kcmdline .= " ds=nocloud-net;s=http://${authority}/install/autoinst/${node}/";
    $kcmdline .= " ---";

    return $kcmdline;
}

#-------------------------------------------------------------------------------

=head3 subiquity_nfsroot_server

    Resolve the install server to the address casper's klibc nfsmount needs.

    '!myipfn!' is a placeholder, not a name: pxe.pm and grub2.pm substitute it with
    my_ip_facing($node) when they write the boot config, so it is already an address by the
    time klibc sees it. Resolving it here would only ever fail, and failing would drop a node
    whose noderes.xcatmaster is simply unset -- which noderes.5.rst documents as supported.
    anaconda.pm and sles.pm guard the same placeholder the same way.

    Arguments:
        $instserver the install server name, address, or the '!myipfn!' placeholder
        $resolver   optional coderef, for tests; defaults to NetworkUtils::getipaddr, IPv4 only
    Returns:
        the value to put in nfsroot, or undef when a real name does not resolve

=cut

#-------------------------------------------------------------------------------
sub subiquity_nfsroot_server {
    my ($instserver, $resolver) = @_;

    return undef unless defined($instserver) && length($instserver);
    return $instserver if $instserver eq '!myipfn!';

    # A dual-stack management node also has an AAAA record, and the live filesystem must be
    # mounted over IPv4. casper passes nfsroot= through untouched; it is klibc nfsmount that
    # cannot read an IPv6 server. Measured on noble: "[2001:db8::1]:/export" and
    # "2001:db8::1:/export" both answer "need a path", while "192.0.2.1:/export" is accepted.
    $resolver ||= sub { xCAT::NetworkUtils->getipaddr($_[0], OnlyV4 => 1) };
    return $resolver->($instserver);
}

#-------------------------------------------------------------------------------

=head3 subiquity_kcmdline

    Build the kernel command line for a Subiquity (Ubuntu live installer) diskful install.

    boot=casper: without it casper never processes netboot=nfs -- it scans the local disks,
    finds no live media and panics into the initramfs shell, which PXE-loops.

    nfsroot must be a literal IP: casper mounts the live filesystem with klibc's nfsmount,
    which has no resolver. The ds= URL is fetched later by cloud-init, where DNS works, so it
    keeps the install server's name.

    toram: casper copies the squashfs to RAM and unmounts the NFS source, so nothing holds the
    network root at shutdown. Without it a process doing I/O to it blocks uninterruptibly,
    systemd-shutdown waits forever and the node never reboots into the disk it just installed.
    casper parses only nfsroot= and takes the whole value as the path, so mount options cannot
    be appended; toram is its supported alternative. It does mean the node needs memory for the
    live filesystem on top of the installer -- roughly 1.5G on 24.04 -- or it dies part-way
    through and reboots into the installer again, which looks like a boot-flip failure. See
    docs/source/troubleshooting/os_installation/ubuntu_subiquity_memory.rst.

    Arguments:
        $base       the command line built so far
        $nfsip      the install server as a literal IP, for casper's klibc nfsmount
        $pkgdir     the install media path exported over NFS
        $instserver the install server name, for the cloud-init seed URL
        $httpport   the xCAT HTTP port
        $node       the node being installed
    Returns:
        the completed command line

=cut

#-------------------------------------------------------------------------------
sub subiquity_kcmdline {
    my ($base, $nfsip, $pkgdir, $instserver, $httpport, $node) = @_;

    my $kcmdline = $base;
    $kcmdline .= " autoinstall ip=dhcp boot=casper netboot=nfs nfsroot=${nfsip}:${pkgdir} toram";
    $kcmdline .= " ds=nocloud-net;s=http://${instserver}:${httpport}/install/autoinst/${node}/";
    $kcmdline .= " ---";

    return $kcmdline;
}

#-------------------------------------------------------------------------------

=head3 subiquity_boot_params

    Resolve the install server and build the Subiquity command line, or say why not.

    An IPv4 node mounts its root over NFS. An IPv6-only node downloads the ISO over HTTP,
    because klibc nfsmount has no IPv6.

    The steps are composed here rather than in mkinstall so the composition can be driven:
    mkinstall needs a management node, and the decisions that matter -- which install server
    ends up in nfsroot, and which of the two routes a node takes -- are exactly what a
    regression would change. The caller keeps the side effects: reporting the error and
    skipping the node.

    Arguments:
        $base       the command line built so far
        $instserver the install server name, address, or the '!myipfn!' placeholder
        $pkgdir     the install media path exported over NFS
        $httpport   the xCAT HTTP port
        $node       the node being installed
        $resolver   optional coderef, for tests; passed through to subiquity_nfsroot_server
        $ipv6_only  optional coderef, for tests; defaults to NetworkUtils::node_is_ipv6_only
        $iso_exists optional coderef, for tests; defaults to a file test on the ISO link
    Returns:
        ($kcmdline, undef) on success, or (undef, $message) when the node cannot install

=cut

#-------------------------------------------------------------------------------
sub subiquity_boot_params {
    my ($base, $instserver, $pkgdir, $httpport, $node, $resolver, $ipv6_only, $iso_exists) = @_;

    # An IPv6-only node takes the HTTP route. casper mounts the live filesystem with klibc
    # nfsmount, which has no IPv6: it answers "need a path" for "[2001:db8::1]:/export" and
    # for "2001:db8::1:/export", while an IPv4 server gets past parsing to the mount. The
    # network itself is not the limit, because casper reads ip6= and configures the interface
    # with dhcpcd -6. That lease is from the dynamic range, because dhcpcd generates its own
    # DUID in the initramfs: the reserved address reaches the node through the static netplan
    # of the autoinstall, not through ip6=.
    #
    # do_urlmount downloads the ISO with casper's own wget, which speaks IPv6. That needs the
    # ISO in the install tree, which copycds links there, so a tree copied before this change
    # has none and the node is refused rather than sent to a URL that answers 404.
    $ipv6_only  ||= sub { return xCAT::NetworkUtils->node_is_ipv6_only($_[0]); };
    $iso_exists ||= sub { return -e $_[0]; };
    if ($ipv6_only->($node)) {
        my $authority = xCAT::NetworkUtils->format_host_port($instserver, $httpport);
        return (undef, "Could not format the install server '$instserver' for a URL.")
          unless $authority;
        return (undef, "$node has no IPv4 address, and $pkgdir/" . install_iso_name()
              . " does not exist. The Ubuntu live installer mounts its root with klibc "
              . "nfsmount, which has no IPv6 support, so an IPv6-only node installs from the "
              . "ISO over HTTP instead. Run copycds again to link the ISO into the install "
              . "tree.")
          unless $iso_exists->("$pkgdir/" . install_iso_name());
        my $isourl = subiquity_iso_url($authority, $pkgdir);
        return (subiquity_url_kcmdline($base, $isourl, $authority, $node), undef);
    }

    my $nfsip = subiquity_nfsroot_server($instserver, $resolver);
    return (undef, "Could not resolve the install server '$instserver' to an address. "
          . "The Ubuntu live installer mounts its root with klibc nfsmount, which cannot "
          . "resolve names, so nfsroot must be an address.")
      unless $nfsip;

    return (subiquity_kcmdline($base, $nfsip, $pkgdir, $instserver, $httpport, $node), undef);
}

# The Debian name of an install architecture, and whether xCAT installs Ubuntu
# on it. ppc64le is kept as is: the media paths key on both spellings.
my %INSTALL_ARCH = map { $_ => 1 } qw(x86_64 x86 ppc64le ppc64el riscv64);

sub install_darch {
    my ($arch) = @_;
    return ( xCAT::Utils::debian_arch($arch), $INSTALL_ARCH{ $arch // '' } ? 1 : 0 );
}

sub mkinstall {
    xCAT::MsgUtils->message("S", "Doing debian mkinstall");
    my $request  = shift;
    my $callback = shift;
    my $doreq    = shift;
    my @nodes    = @{ $request->{node} };
    my $bootparams = ${$request->{bootparams}};
    my $sitetab  = xCAT::Table->new('site');
    my $linuximagetab;
    my $osimagetab;
    my %img_hash = ();

    #>>>>>>>used for trace log start>>>>>>>
    my @args = ();
    my %opt;
    if (ref($request->{arg})) {
        @args = @{ $request->{arg} };
    } else {
        @args = ($request->{arg});
    }
    @ARGV = @args;
    GetOptions('V' => \$opt{V});
    my $verbose_on_off = 0;
    if ($opt{V}) { $verbose_on_off = 1; }

    #>>>>>>>used for trace log end>>>>>>>

    my $installroot;
    $installroot = "/install";
    if ($sitetab)
    {
        (my $ref) = $sitetab->getAttribs({ key => 'installdir' }, 'value');
        if ($ref and $ref->{value})
        {
            $installroot = $ref->{value};
        }
    }

    xCAT::MsgUtils->trace($verbose_on_off, "d", "debian->mkinstall: installroot=$installroot");

    # Check whether the default getinstdisk script exist, if so, copy it into /install/autoinst/
    if (-r "$::XCATROOT/share/xcat/install/scripts/getinstdisk") {
        if (!(-e "$installroot/autoinst")) {
            mkdir("$installroot/autoinst");
        }
        copy("$::XCATROOT/share/xcat/install/scripts/getinstdisk", "$installroot/autoinst/getinstdisk");
    }

    my $node;
    my $ostab = xCAT::Table->new('nodetype');
    my %donetftp;
    my $restab = xCAT::Table->new('noderes');
    my $hmtab  = xCAT::Table->new('nodehm');
    my $mactab = xCAT::Table->new('mac');
    my %osents = %{ $ostab->getNodesAttribs(\@nodes, [ 'profile', 'os', 'arch', 'provmethod' ]) };
    my %rents =
      %{ $restab->getNodesAttribs(\@nodes,
            [ 'xcatmaster', 'nfsserver', 'primarynic', 'installnic', 'tftpserver' ]) };
    my %hents =
      %{ $hmtab->getNodesAttribs(\@nodes,
            [ 'serialport', 'serialspeed', 'serialflow' ]) };
    my %macents = %{ $mactab->getNodesAttribs(\@nodes, ['mac']) };

    require xCAT::Template;


    foreach $node (@nodes)
    {
        my $os;
        my $arch;
        my $darch;
        my $profile;
        my $tmplfile;
        my $partitionfile;
        my $pkgdir;
        my $pkgdirval;
        my $environvar;
        my @mirrors;
        my $pkglistfile;
        my $imagename;    # set it if running of 'nodeset osimage=xxx'
        my $platform;
        my %tmpl_hash;

        my $ient = $rents{$node}->[0];
        if ($ient and $ient->{xcatmaster}) {
            $tmpl_hash{"xcatmaster"} = $ient->{xcatmaster};
        }
        if ($ient and $ient->{tftpserver}) {
            $tmpl_hash{"tftpserver"} = $ient->{tftpserver};
        }

        my $osinst;
        my $ent = $osents{$node}->[0]; #$ostab->getNodeAttribs($node, ['profile', 'os', 'arch']);
        if ($ent and $ent->{provmethod} and ($ent->{provmethod} ne 'install') and ($ent->{provmethod} ne 'netboot') and ($ent->{provmethod} ne 'statelite')) {
            $imagename = $ent->{provmethod};
            if (!exists($img_hash{$imagename})) {
                if (!$osimagetab) {
                    $osimagetab = xCAT::Table->new('osimage', -create => 1);
                }
                (my $ref) = $osimagetab->getAttribs({ imagename => $imagename }, 'osvers', 'osarch', 'profile', 'provmethod', 'environvar');
                if ($ref) {
                    $img_hash{$imagename}->{osver}      = $ref->{'osvers'};
                    $img_hash{$imagename}->{osarch}     = $ref->{'osarch'};
                    $img_hash{$imagename}->{profile}    = $ref->{'profile'};
                    $img_hash{$imagename}->{provmethod} = $ref->{'provmethod'};
                    $img_hash{$imagename}->{environvar} = $ref->{'environvar'};
                    if (!$linuximagetab) {
                        $linuximagetab = xCAT::Table->new('linuximage', -create => 1);
                    }
                    (my $ref1) = $linuximagetab->getAttribs({ imagename => $imagename }, 'template', 'pkgdir', 'pkglist', 'partitionfile');
                    if ($ref1) {
                        if ($ref1->{'template'}) {
                            $img_hash{$imagename}->{template} = $ref1->{'template'};
                        }
                        if ($ref1->{'pkgdir'}) {
                            $img_hash{$imagename}->{pkgdir} = $ref1->{'pkgdir'};
                        }
                        if ($ref1->{'pkglist'}) {
                            $img_hash{$imagename}->{pkglist} = $ref1->{'pkglist'};
                        }
                        if ($ref1->{'partitionfile'}) {
                            $img_hash{$imagename}->{partitionfile} = $ref1->{'partitionfile'};
                        }
                    }

                    # if the install template wasn't found, then lets look for it in the default locations.
                    unless ($img_hash{$imagename}->{template}) {
                        my $pltfrm = getplatform($ref->{'osvers'});
                        my $tmplfile = xCAT::SvrUtils::get_tmpl_file_name("$installroot/custom/install/$pltfrm",
                            $ref->{'profile'}, $ref->{'osvers'}, $ref->{'osarch'}, $ref->{'osvers'});
                        if (using_subiquity($os,$tmplfile)) {

                            # in this context we use the genos parameter to search for the subiquity template
                            $tmplfile = xCAT::SvrUtils::get_tmpl_file_name("$installroot/custom/install/$pltfrm",
                                $ref->{'profile'}, $ref->{'osvers'}, $ref->{'osarch'}, $ref->{'osvers'}, "subiquity");
                        }
                        if (!$tmplfile) {
                            $tmplfile = xCAT::SvrUtils::get_tmpl_file_name("$::XCATROOT/share/xcat/install/$pltfrm",
                                $ref->{'profile'}, $ref->{'osvers'}, $ref->{'osarch'}, $ref->{'osvers'});
                        }

                        # if we managed to find it, put it in the hash:
                        if ($tmplfile) {
                            $img_hash{$imagename}->{template} = $tmplfile;
                        }
                    }

                    #if the install pkglist wasn't found, then lets look for it in the default locations
                    unless ($img_hash{$imagename}->{pkglist}) {
                        my $pltfrm = getplatform($ref->{'osvers'});
                        my $pkglistfile = xCAT::SvrUtils::get_pkglist_file_name("$installroot/custom/install/$pltfrm",
                            $ref->{'profile'}, $ref->{'osvers'}, $ref->{'osarch'}, $ref->{'osvers'});
                        if (!$pkglistfile) {
                            $pkglistfile = xCAT::SvrUtils::get_pkglist_file_name("$::XCATROOT/share/xcat/install/$pltfrm",
                                $ref->{'profile'}, $ref->{'osvers'}, $ref->{'osarch'}, $ref->{'osvers'});
                        }

                        # if we managed to find it, put it in the hash:
                        if ($pkglistfile) {
                            $img_hash{$imagename}->{pkglist} = $pkglistfile;
                        }
                    }
                }
                else {
                    xCAT::MsgUtils->report_node_error($callback, $node, "The OS image '$imagename' for node does not exist");
                    next;
                }
            }

            my $ph = $img_hash{$imagename};
            $os            = $ph->{osver};
            $arch          = $ph->{osarch};
            $profile       = $ph->{profile};
            $partitionfile = $ph->{partitionfile};
            $platform      = xCAT_plugin::debian::getplatform($os);

            $tmplfile  = $ph->{template};
            $pkgdirval = $ph->{pkgdir};
            $environvar = $ph->{environvar};
            my @pkgdirlist = split(/,/, $pkgdirval);
            foreach (@pkgdirlist) {
                if ($_ =~ /^http|ssh/) {
                    push @mirrors, $_;
                } else {

                    # If multiple pkgdirs are provided,  The first path in the value of osimage.pkgdir
                    # must be the OS base pkg dir path, so use the first path as pkgdir
                    if (!$pkgdir) {
                        $pkgdir = $_;
                    }
                }
            }

            if (!$pkgdir) {
                $pkgdir = "$installroot/$os/$arch";
            }
            $pkglistfile = $ph->{pkglist};

            xCAT::MsgUtils->trace($verbose_on_off, "d", "debian->mkinstall: imagename=$imagename pkgdir=$pkgdir pkglistfile=$pkglistfile tmplfile=$tmplfile");
        }
        else {
            # This is deprecated mode to define node's provmethod, not supported now.
            xCAT::MsgUtils->report_node_error($callback, $node, "OS image name must be specified in nodetype.provmethod");
            next;

            $os       = $ent->{os};
            $arch     = $ent->{arch};
            $profile  = $ent->{profile};
            $platform = xCAT_plugin::debian::getplatform($os);
            my $genos = $os;
            $genos =~ s/\..*//;

            $tmplfile = xCAT::SvrUtils::get_tmpl_file_name("$installroot/custom/install/$platform", $profile, $os, $arch, $genos);
            if (!$tmplfile) {
                $tmplfile = xCAT::SvrUtils::get_tmpl_file_name("$::XCATROOT/share/xcat/install/$platform", $profile, $os, $arch, $genos);
            }

            $pkglistfile = xCAT::SvrUtils::get_pkglist_file_name("$installroot/custom/install/$platform", $profile, $os, $arch, $genos);
            if (!$pkglistfile) {
                $pkglistfile = xCAT::SvrUtils::get_pkglist_file_name("$::XCATROOT/share/xcat/install/$platform", $profile, $os, $arch, $genos);
            }

            $pkgdir = "$installroot/$os/$arch";
            xCAT::MsgUtils->trace($verbose_on_off, "d", "debian->mkinstall: pkgdir=$pkgdir pkglistfile=$pkglistfile tmplfile=$tmplfile");
        }

        my $known;
        ($darch, $known) = install_darch($arch);
        xCAT::MsgUtils->message("S", "debian.pm: Unknown arch ($arch)") unless $known;

        my @missingparms;
        unless ($os) {
            if ($imagename) {
                push @missingparms, "osimage.osvers";
            }
            else {
                push @missingparms, "nodetype.os";
            }
        }

        unless ($arch) {
            if ($imagename) {
                push @missingparms, "osimage.osarch";
            }
            else {
                push @missingparms, "nodetype.arch";
            }
        }
        unless ($profile) {
            if ($imagename) {
                push @missingparms, "osimage.profile";
            }
            else {
                push @missingparms, "nodetype.profile";
            }
        }

        unless ($os and $arch and $profile) {
            xCAT::MsgUtils->report_node_error($callback, $node, "Missing " . join(',', @missingparms) . " for $node");
            next;    # No profile
        }

        unless (-r "$tmplfile") {
            xCAT::MsgUtils->report_node_error($callback, $node, "No $platform preseed template exists for " . $profile);
            next;
        }

        #Call the Template class to do substitution to produce a preseed file in the autoinst dir
        my $tmperr;
        my $preerr;
        my $posterr;
        if ($imagename) {
            $tmperr = "Unable to find template file: $tmplfile";
        } else {
            $tmperr = "Unable to find template in $installroot/custom/install/$platform or $::XCATROOT/share/xcat/install/$platform (for $profile/$os/$arch combination)";
        }
        if (-r "$tmplfile") {
            my $autoinstfile = "$installroot/autoinst/" . $node;

            # handle nocloud-net datasource for ubuntu 20.04+
            if (using_subiquity($os,$tmplfile)) {

                # clean up existing files to make way for the new directory
                if (-f $autoinstfile) {
                    unlink($autoinstfile);
                }
                mkpath($autoinstfile);

                # create empty meta-data and vendor-data files
                open(my $fh, ">", $autoinstfile . "/meta-data");
                close($fh);
                open($fh, ">", $autoinstfile . "/vendor-data");
                print $fh "{}\n";
                close($fh);

                # point the template output at the /user-data file
                $autoinstfile = "$autoinstfile/user-data";
            }
            $tmperr =
              xCAT::Template->subvars($tmplfile,
                $autoinstfile,
                $node,
                $pkglistfile,
                $pkgdir,
                $platform,
                $partitionfile,
                \%tmpl_hash,
                osarch     => $arch,
                pkgdirs    => $pkgdirval,
                environvar => $environvar
              );
        }

        my $prescript =
          install_prescript($platform, $arch, using_subiquity($os, $tmplfile));
        my $postscript = "$::XCATROOT/share/xcat/install/scripts/post.$platform";


        if (-r "$prescript") {
            $preerr = xCAT::Template->subvars($prescript,
                "$installroot/autoinst/" . $node . ".pre",
                $node,
                "",
                "",
                "",
                $partitionfile,
                \%tmpl_hash
            );
        }

        if (-r "$postscript") {
            $posterr = xCAT::Template->subvars($postscript,
                "$installroot/autoinst/" . $node . ".post",
                $node,
                "",
                "",
                "",
                "",
                \%tmpl_hash
            );
        }

        my $errtmp;

        if ($errtmp = $tmperr or $errtmp = $preerr or $errtmp = $posterr) {
            xCAT::MsgUtils->report_node_error($callback, $node, $errtmp);
            next;
        }

        # The POWER live-server ISO keeps its installer under casper and ships no netboot
        # tree, so the media that can boot it is the media install_boot_files resolves.
        unless (install_media_is_bootable($arch, $darch, $pkgdir)) {
            xCAT::MsgUtils->report_node_error($callback, $node,
                "No install kernel and initrd were found on the media in $pkgdir."
                );
            next;
        }
        my $tftpdir = "/tftpboot";

        # create the node-specific post scripts
        #mkpath "$installroot/postscripts/";
        my $kernpath;
        my $initrdpath;
        my $maxmem;

        ($kernpath, $initrdpath) = install_boot_files($arch, $darch, $pkgdir);
        if ($kernpath) {
            #TODO: driver slipstream, targetted for network.

            # Copy the install resource to /tftpboot and check to only copy once
            my $docopy = 0;
            my $tftppath;
            my $rtftppath;    # the relative tftp path without /tftpboot/
            if ($imagename) {
                $tftppath  = "$tftpdir/xcat/osimage/$imagename";
                $rtftppath = "xcat/osimage/$imagename";
                unless ($donetftp{$imagename}) {
                    $docopy = 1;
                    $donetftp{$imagename} = 1;
                }
            } else {
                $tftppath  = "/$tftpdir/xcat/$os/$arch/$profile";
                $rtftppath = "xcat/$os/$arch/$profile";
                unless ($donetftp{"$os|$arch"}) {
                    $docopy = 1;
                    $donetftp{"$os|$arch"} = 1;
                }
            }

            if ($docopy) {
                mkpath("$tftppath");
                copy($kernpath, "$tftppath/vmlinuz");
                # we don't want to customise the subiquity initrd
                if (using_subiquity($os,$tmplfile)) {
                    copy($initrdpath, "$tftppath/initrd.img");
                } else {
                    copyAndAddCustomizations($initrdpath, "$tftppath/initrd.img");
                }
            }

            # We have a shot...
            my $ent    = $rents{$node}->[0];
            my $sent   = $hents{$node}->[0];
            my $macent = $macents{$node}->[0];
            my $instserver;
            if ($ent and $ent->{xcatmaster}) {
                $instserver = $ent->{xcatmaster};
            }
            else {
                $instserver = '!myipfn!';
            }

            my $httpport="80";
            my @hports=xCAT::TableUtils->get_site_attribute("httpport");
            if ($hports[0]){
                $httpport=$hports[0];
            }

            if ($ent and $ent->{nfsserver}) {
                $instserver = $ent->{nfsserver};
            }

            my $kcmdline = "nofb utf8 auto xcatd=" . $instserver;

            # The base ends before "---", so the installed system does not get network-config=.
            $kcmdline .= xCAT::SubiquityUtils::installer_network_arg($os,
                xCAT::NetworkUtils->gen_net_boot_params($ent->{installnic}, $ent->{primarynic},
                    xCAT::Utils->parseMacTabEntry($macent->{mac}, $node))->{mac})
              if (using_subiquity($os, $tmplfile) && $macent && $macent->{mac});

            if (using_subiquity($os,$tmplfile)) {
                # Fail rather than hand casper a name: klibc's nfsmount cannot resolve one, so
                # the node would panic "can't parse IP address" at boot, on the node, with
                # nothing said on the management node.
                my ($subiquity_cmdline, $subiquity_error) =
                  subiquity_boot_params($kcmdline, $instserver, $pkgdir, $httpport, $node);
                if ($subiquity_error) {
                    xCAT::MsgUtils->report_node_error($callback, $node, $subiquity_error);
                    next;
                }
                $kcmdline = $subiquity_cmdline;
            } else {
                $kcmdline .= " url=http://${instserver}:$httpport/install/autoinst/$node";
                $kcmdline .= " mirror/http/hostname=${instserver}:$httpport";

                # default answers as much as possible, we don't want any interactiveness :)
                $kcmdline .= " priority=critical";

                # parse Mac table to get one mac address in case there are multiples.
                my $net_params = xCAT::NetworkUtils->gen_net_boot_params($ent->{installnic}, $ent->{primarynic}, $mac);
                if (exists($net_params->{nicname})) {
                    $kcmdline .= " netcfg/choose_interface=" . $net_params->{nicname};
                } elsif (exists($net_params->{mac})) {
                    $kcmdline .= " netcfg/choose_interface=" . $net_params->{mac};
                }

                #from 12.10, the live install changed, so add the live-installer
                if (-r "$pkgdir/install/filesystem.squashfs") {
                    $kcmdline .= " live-installer/net-image=http://${instserver}:$httpport${pkgdir}/install/filesystem.squashfs";
                }
            }

            if ($maxmem) {
                $kcmdline .= " mem=$maxmem";
            }

            # parse Mac table to get one mac address in case there are multiples.
            my $mac;
            if ($macent->{mac}) {
                $mac = xCAT::Utils->parseMacTabEntry($macent->{mac}, $node);
            }

            #TODO: dd=<url> for driver disks
            if (defined($sent->{serialport})) {
                unless ($sent->{serialspeed}) {
                    xCAT::MsgUtils->report_node_error($callback, $node, "serialport defined, but no serialspeed for this node in nodehm table");
                    next;
                }
                $kcmdline .= " " . xCAT::ConsolePolicy::kernel_console_arguments(
                    $arch, $sent->{serialport}, $sent->{serialspeed});
                if ($sent->{serialflow} =~ /(hard|cts|ctsrts)/) {
                    $kcmdline .= "n8r";
                }
            } else {
                $callback->({ warning => ["rcons may not work since no serialport is specified for $node"], });
            }

            # need to add these in, otherwise aptitude will ask questions
            $kcmdline .= " locale=en_US";

            #$kcmdline .= " netcfg/wireless_wep= netcfg/get_hostname= netcfg/get_domain=";

            # Automatically detect all HDD
            # $kcmdline .= " all-generic-ide irqpoll";

            # by default do text based install
            # $kcmdline .= " DEBIAN_FRONTEND=text";

            # Maybe useful for debugging purposes
            #
            # $kcmdline .= " BOOT_DEBUG=3";
            # $kcmdline .= " DEBCONF_DEBUG=5";

            # I don't need the timeout for ubuntu, but for debian there is a problem with getting dhcp in a timely manner
            # safer way to set hostname, avoid problems with nameservers
            $kcmdline .= " hostname=" . $node;

            xCAT::MsgUtils->trace($verbose_on_off, "d", "debian->mkinstall: kcmdline=$kcmdline kernal=$rtftppath/vmlinuz initrd=$rtftppath/initrd.img");
            $bootparams->{$node}->[0]->{kernel} = "$rtftppath/vmlinuz";
            $bootparams->{$node}->[0]->{initrd} = "$rtftppath/initrd.img";
            $bootparams->{$node}->[0]->{kcmdline} = $kcmdline;
        }
        else {
            xCAT::MsgUtils->report_node_error($callback, $node, "Install image not found in $installroot/$os/$arch");
            next;
        }
    }# end foreach node
}

sub mknetboot
{
    my $xenstyle  = 0;
    my $req       = shift;
    my $callback  = shift;
    my $doreq     = shift;
    my $statelite = 0;
    if ($req->{command}->[0] =~ 'mkstatelite') {
        $statelite = "true";
    }
    my $bootparams = ${$req->{bootparams}};
    my $tftpdir = "/tftpboot";
    my $nodes   = @{ $req->{node} };
    my @args    = @{ $req->{arg} };
    my @nodes   = @{ $req->{node} };
    my $ostab   = xCAT::Table->new('nodetype');
    my $sitetab = xCAT::Table->new('site');
    my $linuximagetab;
    my $osimagetab;
    my %img_hash = ();
    my $installroot;
    $installroot = "/install";
    my $xcatdport  = "3001";
    my $xcatiport  = "3002";
    my $nodestatus = "y";
    my $httpport="80";
    my @myself     = xCAT::NetworkUtils->determinehostname();
    my $myname     = $myself[ (scalar @myself) - 1 ];

    if ($sitetab)
    {
        (my $ref) = $sitetab->getAttribs({ key => 'installdir' }, 'value');
        if ($ref and $ref->{value})
        {
            $installroot = $ref->{value};
        }
        ($ref) = $sitetab->getAttribs({ key => 'xcatdport' }, 'value');
        if ($ref and $ref->{value})
        {
            $xcatdport = $ref->{value};
        }
        ($ref) = $sitetab->getAttribs({ key => 'xcatiport' }, 'value');
        if ($ref and $ref->{value})
        {
            $xcatiport = $ref->{value};
        }
        ($ref) = $sitetab->getAttribs({ key => 'tftpdir' }, 'value');
        if ($ref and $ref->{value})
        {
            $globaltftpdir = $ref->{value};
        }
        ($ref) = $sitetab->getAttribs({ key => 'nodestatus' }, 'value');
        if ($ref and $ref->{value})
        {
            $nodestatus = $ref->{value};
        }
        ($ref) = $sitetab->getAttribs({ key => 'httpport' }, 'value');
        if ($ref and $ref->{value})
        {
            $httpport = $ref->{value};
        }

    }
    my %donetftp = ();
    my %rootimg_warned;
    my %oents = %{ $ostab->getNodesAttribs(\@nodes, [qw(os arch profile provmethod)]) };
    my $restab = xCAT::Table->new('noderes');
    my $hmtab  = xCAT::Table->new('nodehm');
    my $mactab = xCAT::Table->new('mac');

    my $machash = $mactab->getNodesAttribs(\@nodes, [ 'interface', 'mac' ]);

    my $reshash = $restab->getNodesAttribs(\@nodes, [ 'primarynic', 'tftpserver', 'xcatmaster', 'nfsserver', 'nfsdir', 'installnic' ]);
    my $hmhash =
      $hmtab->getNodesAttribs(\@nodes,
        [ 'serialport', 'serialspeed', 'serialflow' ]);
    my $statetab;
    my $stateHash;
    if ($statelite) {
        $statetab = xCAT::Table->new('statelite', -create => 1);
        $stateHash = $statetab->getNodesAttribs(\@nodes, ['statemnt']);
    }

    foreach my $node (@nodes)
    {
        my $osver;
        my $arch;
        my $profile;
        my $platform;
        my $rootimgdir;
        my $nodebootif; # nodebootif will be used if noderes.installnic is not set
        my $dump; # for kdump, its format is "nfs://<nfs_server_ip>/<kdump_path>"
        my $crashkernelsize;
        my $rootfstype;
        my $nfsrootopts;
        my $tftpdir;
        my $rootimgchecksum;
        my $rootimgtransport;
        my $addkcmdline;
        my $imagename;    # set it if running of 'nodeset osimage=xxx'

        if ($reshash->{$node}->[0] and $reshash->{$node}->[0]->{tftpdir}) {
            $tftpdir = $reshash->{$node}->[0]->{tftpdir};
        } else {
            $tftpdir = $globaltftpdir;
        }

        my $ent = $oents{$node}->[0]; #ostab->getNodeAttribs($node, ['os', 'arch', 'profile']);
        if ($ent and $ent->{provmethod} and ($ent->{provmethod} ne 'install') and ($ent->{provmethod} ne 'netboot') and ($ent->{provmethod} ne 'statelite')) {
            $imagename = $ent->{provmethod};
            if (!exists($img_hash{$imagename})) {
                if (!$osimagetab) {
                    $osimagetab = xCAT::Table->new('osimage', -create => 1);
                }
                (my $ref) = $osimagetab->getAttribs({ imagename => $imagename }, 'osvers', 'osarch', 'profile', 'provmethod', 'rootfstype', 'nfsrootopts');
                if ($ref) {
                    $img_hash{$imagename}->{osver}       = $ref->{'osvers'};
                    $img_hash{$imagename}->{osarch}      = $ref->{'osarch'};
                    $img_hash{$imagename}->{profile}     = $ref->{'profile'};
                    $img_hash{$imagename}->{provmethod}  = $ref->{'provmethod'};
                    $img_hash{$imagename}->{rootfstype}  = $ref->{'rootfstype'};
                    $img_hash{$imagename}->{nfsrootopts} = $ref->{'nfsrootopts'};
                    if (!$linuximagetab) {
                        $linuximagetab = xCAT::Table->new('linuximage', -create => 1);
                    }
                    (my $ref1) = $linuximagetab->getAttribs({ imagename => $imagename }, 'rootimgdir', 'rootimgchecksum', 'rootimgtransport', 'addkcmdline');
                    if (($ref1) && ($ref1->{'rootimgdir'})) {
                        $img_hash{$imagename}->{rootimgdir} = $ref1->{'rootimgdir'};
                    }
                    $img_hash{$imagename}->{rootimgchecksum} = $ref1->{'rootimgchecksum'} if $ref1;
                    @{ $img_hash{$imagename} }{qw(rootimgtransport addkcmdline)} = @$ref1{qw(rootimgtransport addkcmdline)} if $ref1;
                    if (($ref1) && ($ref1->{'nodebootif'})) {
                        $img_hash{$imagename}->{nodebootif} = $ref1->{'nodebootif'};
                    }
                    if ($ref1) {
                        if ($ref1->{'dump'}) {
                            $img_hash{$imagename}->{dump} = $ref1->{'dump'};
                        }
                    }
                    if (($ref1) && ($ref1->{'crashkernelsize'})) {
                        $img_hash{$imagename}->{crashkernelsize} = $ref1->{'crashkernelsize'};
                    }
                } else {
                    xCAT::MsgUtils->report_node_error($callback, $node, "The OS image '$imagename' for node does not exist");
                    next;
                }
            }
            my $ph = $img_hash{$imagename};
            $osver   = $ph->{osver};
            $arch    = $ph->{osarch};
            $profile = $ph->{profile};

            $rootfstype = $ph->{rootfstype};
            $nfsrootopts = $ph->{nfsrootopts};

            $rootimgdir = $ph->{rootimgdir};
            unless ($rootimgdir) {
                $rootimgdir = "$installroot/netboot/$osver/$arch/$profile";
            }

            $nodebootif      = $ph->{nodebootif};
            $crashkernelsize = $ph->{crashkernelsize};
            $dump            = $ph->{dump};
            $rootimgchecksum = $ph->{rootimgchecksum};
            $rootimgtransport = $ph->{rootimgtransport};
            $addkcmdline     = $ph->{addkcmdline};
        }
        else {
            # This is deprecated mode to define node's provmethod, not supported now.
            xCAT::MsgUtils->report_node_error($callback, $node, "OS image name must be specified in nodetype.provmethod");
            next;

            $osver      = $ent->{os};
            $arch       = $ent->{arch};
            $profile    = $ent->{profile};
            $rootimgdir = "$installroot/netboot/$osver/$arch/$profile";

            $rootfstype = "nfs";  # TODO: try to get it from the option or table
            my $imgname;
            if ($statelite) {
                $imgname = "$osver-$arch-statelite-$profile";
            } else {
                $imgname = "$osver-$arch-netboot-$profile";
            }


            if (!$osimagetab) {
                $osimagetab = xCAT::Table->new('osimage');
            }

            if ($osimagetab) {
                my ($ref1) = $osimagetab->getAttribs({ imagename => $imgname }, 'rootfstype', 'nfsrootopts');
                if ($ref1) {
                    $rootfstype = $ref1->{'rootfstype'} if $ref1->{'rootfstype'};
                    $nfsrootopts = $ref1->{'nfsrootopts'};
                }
            } else {
                xCAT::MsgUtils->report_node_error($callback, $node,
                    qq{Cannot find the linux image called "$osver-$arch-$imgname-$profile", maybe you need to use the "nodeset <nr> osimage=<osimage name>" command to set the boot state}
                    );
                next;
            }

            if (!$linuximagetab) {
                $linuximagetab = xCAT::Table->new('linuximage');
            }
            if ($linuximagetab) {
                (my $ref1) = $linuximagetab->getAttribs({ imagename => $imgname }, 'dump', 'crashkernelsize', 'rootimgchecksum', 'rootimgtransport', 'addkcmdline');
                if ($ref1 and $ref1->{'dump'}) {
                    $dump = $ref1->{'dump'};
                }
                $rootimgchecksum = $ref1->{'rootimgchecksum'} if $ref1;
                ($rootimgtransport, $addkcmdline) = @$ref1{qw(rootimgtransport addkcmdline)} if $ref1;
                if ($ref1 and $ref1->{'crashkernelsize'}) {
                    $crashkernelsize = $ref1->{'crashkernelsize'};
                }
            } else {
                xCAT::MsgUtils->report_node_error($callback, $node,
                    qq{Cannot find the linux image called "$osver-$arch-$imgname-$profile", maybe you need to use the "nodeset <nr> osimage=<osimage name>" command to set the boot state}
                    );
                next;
            }
        }

        #print"osvr=$osver, arch=$arch, profile=$profile, imgdir=$rootimgdir\n";
        unless ($osver and $arch and $profile)
        {
            xCAT::MsgUtils->report_node_error($callback, $node, "Insufficient nodetype entry or osimage entry for $node");
            next;
        }

        $platform = xCAT_plugin::debian::getplatform($osver);
        my $compressedrootimg=xCAT::SvrUtils->searchcompressedrootimg("$rootimgdir");

        # statelite images are not packed.
        if ($statelite) {
            unless (-r "$rootimgdir/kernel") {
                xCAT::MsgUtils->report_node_error($callback, $node,
                    qq{Did you run "genimage" before running "liteimg"? kernel cannot be found at $rootimgdir/kernel on $myname}
                    );
                next;
            }
            if (!-r "$rootimgdir/initrd-statelite.gz") {
                if (!-r "$rootimgdir/initrd.gz") {
                    xCAT::MsgUtils->report_node_error($callback, $node,
                        qq{Did you run "genimage" before running "liteimg"? initrd.gz or initrd-statelite.gz cannot be found}
                        );
                    next;
                }
                else {
                    copy("$rootimgdir/initrd.gz", "$rootimgdir/initrd-statelite.gz");
                }
            }
            if ($rootfstype eq "ramdisk" and !-r "$rootimgdir/rootimg-statelite.gz") {
                xCAT::MsgUtils->report_node_error($callback, $node,
                    qq{No packed image for platform $osver, architecture $arch and profile $profile, please run "liteimg" to create it.}
                    );
                next;
            }
        } else {
            unless (-r "$rootimgdir/kernel") {
                xCAT::MsgUtils->report_node_error($callback, $node,
                    qq{Did you run "genimage" before running "packimage"? kernel cannot be found at $rootimgdir/kernel on $myname}
                    );
                next;
            }
            if (!-r "$rootimgdir/initrd-stateless.gz") {
                if (!-r "$rootimgdir/initrd.gz") {
                    xCAT::MsgUtils->report_node_error($callback, $node,
                        qq{Did you run "genimage" before running "packimg"? initrd.gz or initrd-statelite.gz cannot be found}
                        );
                    next;
                    next;
                }
                else {
                    copy("$rootimgdir/initrd.gz", "$rootimgdir/initrd-stateless.gz");
                }
            }
            unless (-f -r "$rootimgdir/$compressedrootimg") {
                xCAT::MsgUtils->report_node_error($callback, $node,
                    "No packed image for platform $osver, architecture $arch, and profile $profile, please run packimage (e.g.  packimage -o $osver -p $profile -a $arch)"
                    );
                next;
            }
        }

        # create the node-specific post scripts
        #mkpath "/install/postscripts/";
        #xCAT::Postage->writescript($node,"/install/postscripts/".$node, "netboot", $callback);

        # Copy the boot resource to /tftpboot and check to only copy once
        my $tftppath;
        my $rtftppath;    # the relative tftp path without /tftpboot/
        my $copykey;
        if ($imagename) {
            $tftppath  = "$tftpdir/xcat/osimage/$imagename";
            $rtftppath = "xcat/osimage/$imagename";
            $copykey   = $imagename;
        } else {
            $tftppath  = "/$tftpdir/xcat/netboot/$osver/$arch/$profile/";
            $rtftppath = "xcat/netboot/$osver/$arch/$profile/";
            $copykey   = join($;, $osver, $arch, $profile);
        }
        my $docopy = !$donetftp{$copykey};

        # This runs before the boot files are copied, so a failure keeps the boot files that the node uses now.
        if (!$statelite || $rootfstype eq "ramdisk") {
            my $error = xCAT::SvrUtils->prepare_rootimg_checksum(value => $rootimgchecksum, rootimgdir => $rootimgdir,
                imagename => $imagename, warned => \%rootimg_warned, callback => $callback);
            if ($error) {
                xCAT::MsgUtils->report_node_error($callback, $node, $error);
                next;
            }
        }
        # Nodes boot the initial ramdisk of the image once the copy below runs.
        my $uftp_args = '';
        unless ($statelite) {
            my ($transport, $uftp_error) = xCAT::SvrUtils->rootimg_transport($rootimgtransport);
            ($uftp_args, $uftp_error) = xCAT::UFTP::boot_arguments(rootimgdir => $rootimgdir, artifact => $compressedrootimg,
                checksum => xCAT::SvrUtils->rootimg_checksum_enabled($rootimgchecksum), httpmethod => 'http',
                addkcmdline => $addkcmdline, node_addkcmdline => $bootparams->{$node}->[0]->{addkcmdline},
                initrd => "$rootimgdir/initrd-stateless.gz", marker => "$rootimgdir/initrd-stateless.gz.uftp")
              if $transport && $transport eq 'uftp';
            if ($uftp_error) {
                xCAT::MsgUtils->report_node_error($callback, $node, $uftp_error);
                next;
            }
        }

        my $copied = 1;
        if ($docopy) {
            mkpath("$tftppath");
            if (-f "$rootimgdir/hypervisor") {
                $copied &&= copy("$rootimgdir/hypervisor", "$tftppath");
                $xenstyle = 1;
            }
            $copied &&= copy("$rootimgdir/kernel", "$tftppath");
            if ($statelite) {
                if ($rootfstype eq "ramdisk") {
                    $copied &&= copy("$rootimgdir/initrd-stateless.gz", "$tftppath");
                } else {
                    $copied &&= copy("$rootimgdir/initrd-statelite.gz", "$tftppath");
                }
            } else {
                $copied &&= copy("$rootimgdir/initrd-stateless.gz", "$tftppath");
            }
        }
        unless ($copied) {
            xCAT::MsgUtils->report_node_error($callback, $node, qq{Copying to $tftppath failed: $!});
            next;
        }
        $donetftp{$copykey} = 1;

        if ($statelite) {
            my $initrdloc = "$tftppath";
            if ($rootfstype eq "ramdisk") {
                $initrdloc .= "/initrd-stateless.gz";
            } else {
                $initrdloc .= "/initrd-statelite.gz";
            }
            unless (-r "$tftppath/kernel" and -r $initrdloc) {
                xCAT::MsgUtils->report_node_error($callback, $node, qq{Copying to $tftppath failed.});
                next;
            }
        } else {

            unless (-r "$tftppath/kernel" and -r "$tftppath/initrd-stateless.gz") {
                xCAT::MsgUtils->report_node_error($callback, $node, qq{Copying to $tftppath failed.});
                next;
            }
        }
        # Nodes boot the initial ramdisk that is in TFTP now, so that copy decides the check.
        my $checksum_arg = '';
        if (!$statelite || $rootfstype eq "ramdisk") {
            $checksum_arg = xCAT::SvrUtils->rootimg_checksum_boot(value => $rootimgchecksum, rootimgdir => $rootimgdir,
                initrd => "$tftppath/initrd-stateless.gz", imagename => $imagename, warned => \%rootimg_warned, callback => $callback);
        }

        my $ent = $reshash->{$node}->[0]; #$restab->getNodeAttribs($node, ['primarynic']);
        my $sent = $hmhash->{$node}->[0];

        #          $hmtab->getNodeAttribs($node,
        #                                 ['serialport', 'serialspeed', 'serialflow']);

        # determine image server, if tftpserver use it, else use xcatmaster
        # last resort use self
        my $imgsrv;
        my $ient;
        my $xcatmaster;

        $ient = $reshash->{$node}->[0]; #$restab->getNodeAttribs($node, ['tftpserver']);
        if ($ient and $ient->{xcatmaster}) {
            $xcatmaster = $ient->{xcatmaster};
        } else {
            $xcatmaster = '!myipfn!'; #allow service nodes to dynamically nominate themselves as a good contact point, this is of limited use in the event that xcat is not the dhcp/tftp server
        }

        if ($ient and $ient->{nfsserver} and $ient->{nfsserver} ne '<xcatmaster>') {
            $imgsrv = $ient->{nfsserver};
        }elsif ($ient and $ient->{tftpserver} and $ient->{tftpserver} ne '<xcatmaster>') {
            $imgsrv = $ient->{tftpserver};
        } else {
            $imgsrv = $xcatmaster;
        }
        unless ($imgsrv) {
            xCAT::MsgUtils->report_node_error($callback, $node, "Unable to determine or reasonably guess the image server for $node");
            next;
        }

        my $kcmdline;
        if ($statelite) {
            if ($rootfstype ne "ramdisk") {

                # get entry for nfs root if it exists:
                # have to get nfssvr and nfsdir from noderes table
                my $nfssrv = $imgsrv;
                my $nfsdir = $rootimgdir;
                if ($ient->{nfsdir} ne '') {
                    $nfsdir = $ient->{nfsdir} . "/netboot/$osver/$arch/$profile";

                    #this code sez, "if nfsdir starts with //, then
                    #use a absolute path, i.e. do not append xCATisms"
                    #this is required for some statelite envs.
                    #still open for debate.

                    if ($ient->{nfsdir} =~ m!^//!) {
                        $nfsdir = $ient->{nfsdir};
                        $nfsdir =~ s!^/!!;
                    }
                }

                # special case for redhat6, fedora12/13/14
                if (&using_dracut($osver)) {
                    my ($nfsroot, $error) = xCAT::SvrUtils->build_statelite_nfsroot_parameter($nfssrv, "$nfsdir/rootimg", $nfsrootopts);
                    if ($error) {
                        xCAT::MsgUtils->report_node_error($callback, $node, $error);
                        next;
                    }
                    $kcmdline = "$nfsroot STATEMNT=";
                } else {
                    $kcmdline = "NFSROOT=$nfssrv:$nfsdir STATEMNT=";
                }
            } else {
                $kcmdline = "imgurl=http://" . xCAT::NetworkUtils->format_host_port($imgsrv, $httpport)
                  . "/$rootimgdir/rootimg-statelite.gz STATEMNT=";
                $kcmdline = $checksum_arg . $kcmdline;
            }


            # add support for subVars in the value of "statemnt"
            my $statemnt = "";
            if (exists($stateHash->{$node})) {
                $statemnt = $stateHash->{$node}->[0]->{statemnt};
                if (grep /\$/, $statemnt) {
                    my ($server, $dir) = split(/:/, $statemnt);

                    #if server is blank, then its the directory
                    unless ($dir) {
                        $dir    = $server;
                        $server = '';
                    }
                    if (grep /\$|#CMD/, $dir) {
                        $dir = xCAT::SvrUtils->subVars($dir, $node, 'dir', $callback);
                        $dir = ~s/\/\//\//g;
                    }
                    if ($server) {
                        $server = xCAT::SvrUtils->subVars($server, $node, 'server', $callback);
                    }
                    $statemnt = $server . ":" . $dir;
                }
            }
            $kcmdline .= $statemnt . " ";
            $kcmdline .=
              "XCAT=" . xCAT::NetworkUtils::xcatd_cmdline_address($xcatmaster, $xcatdport) . " ";
            $kcmdline .=
              "NODE=$node ";

            # add flow control setting
            $kcmdline .= "FC=$useflowcontrol ";

            # BEGIN service node
            my $isSV = xCAT::Utils->isServiceNode();
            my $res = xCAT::Utils->runcmd("hostname", 0);
            my $sip = inet_ntoa(inet_aton($res)); # this is the IP of service node
            if ($isSV and (($xcatmaster eq $sip) or ($xcatmaster eq $res))) {

                # if the NFS directory in litetree is on the service node,
                # and it is not exported, then it will be mounted automatically
                xCAT::SvrUtils->setupNFSTree($node, $sip, $callback);

                # then, export the statemnt directory if it is on the service node
                if ($statemnt) {
                    xCAT::SvrUtils->setupStatemnt($sip, $statemnt, $callback);
                }
            }

            # END service node
        }
        else
        {
            $kcmdline =
              "imgurl=http://" . xCAT::NetworkUtils->format_host_port($imgsrv, $httpport) . "/$rootimgdir/$compressedrootimg ";
            $kcmdline .= $checksum_arg;
            $kcmdline .= $uftp_args;
            $kcmdline .= "XCAT=" . xCAT::NetworkUtils::xcatd_cmdline_address($xcatmaster, $xcatdport) . " ";
        }

        
        # if site.nodestatus='n', add "nonodestatus" to kcmdline to inform the node not to update nodestatus during provision
        if (($nodestatus eq "n") or ($nodestatus eq "N") or ($nodestatus eq "0")) {
            $kcmdline .= " nonodestatus ";
        }


        $kcmdline .=" XCATHTTPPORT=$httpport ";
        if (($::XCATSITEVALS{xcatdebugmode} eq "1") or ($::XCATSITEVALS{xcatdebugmode} eq "2")) {

            my ($host, $ipaddr) = xCAT::NetworkUtils->gethostnameandip($xcatmaster);
            if ($ipaddr) {
                $kcmdline .= " LOGSERVER=$ipaddr ";
            }
            else {
                $kcmdline .= " LOGSERVER=$xcatmaster ";
            }

            $kcmdline .= " xcatdebugmode=$::XCATSITEVALS{xcatdebugmode} ";
        }


        # add one parameter: ifname=<eth0>:<mac address>
        # which is used for dracut
        # the redhat5.x os will ignore it

        my $installnic = undef;
        my $primarynic = undef;
        my $mac        = undef;

        if ($reshash->{$node}->[0] and $reshash->{$node}->[0]->{installnic}) {
            $installnic = $reshash->{$node}->[0]->{installnic};
        }
        if ($reshash->{$node}->[0] and $reshash->{$node}->[0]->{primarynic}) {
            $primarynic = $reshash->{$node}->[0]->{primarynic};
        }

        #else { #no, we autodetect and don't presume anything
        #    $kcmdline .="eth0:";
        #    print "eth0 is used as the default booting network devices...\n";
        #}
        # append the mac address
        my $mac;
        if ($machash->{$node}->[0] && $machash->{$node}->[0]->{'mac'}) {

            # TODO: currently, only "mac" attribute with classic style is used, the "|" delimited string of "macaddress!hostname" format is not used
            $mac = xCAT::Utils->parseMacTabEntry($machash->{$node}->[0]->{'mac'}, $node);
        }
        my $net_params = xCAT::NetworkUtils->gen_net_boot_params($installnic, $primarynic, $mac, $nodebootif);
        if (defined($net_params->{ifname})) {
            $kcmdline .= "$net_params->{ifname} ";
        }
        if (defined($net_params->{netdev})) {
            $kcmdline .= "$net_params->{netdev} ";
        } elsif (defined($net_params->{BOOTIF}) && ($net_params->{setmac} || $arch =~ /ppc/)) {
            $kcmdline .= "$net_params->{BOOTIF} ";
        }

        # dracut reads no ip= from the parameters above, and with none it uses DHCPv4. An
        # IPv6-only node then has no address and cannot fetch the root image.
        #
        # The static form is preferred over either6: DHCPv6 carries one address with a
        # prefix length of 128 and no route, and the provision network sends no router
        # advertisement, so a node that takes the DHCPv6 answer alone cannot reach its
        # server.
        if (xCAT::NetworkUtils->node_is_ipv6_only($node)) {
            my $ip6 = static_ip6_boot_arg($node, $net_params)
              || $net_params->{ip6};
            $kcmdline .= "$ip6 " if $ip6;

            my $resolver_args = ipv6_only_resolver_args($node);
            $kcmdline .= "$resolver_args " if $resolver_args;
        }

        my %client_nethash = xCAT::DBobjUtils->getNetwkInfo([$node]);
        if ($client_nethash{$node}{mgtifname} =~ /hf/)
        {
            $kcmdline .= "rdloaddriver=hf_if ";
        }


        if (defined $sent->{serialport}) {

            #my $sent = $hmtab->getNodeAttribs($node,['serialspeed','serialflow']);
            unless ($sent->{serialspeed}) {
                xCAT::MsgUtils->report_node_error($callback, $node,"serialport defined, but no serialspeed for $node in nodehm table");
                next;
            }
            $kcmdline .= xCAT::ConsolePolicy::kernel_console_arguments(
                $arch, $sent->{serialport}, $sent->{serialspeed});
            if ($sent->{serialflow} =~ /(hard|tcs|ctsrts)/)
            {
                $kcmdline .= "n8r";
            }
        } else {
            $callback->(
                {
                    warning => ["rcons may not work since no serialport is specified for $node"],
                }
            );
        }

        # add the addkcmdline attribute  to the end
        # of the command, if it exists
        #my $addkcmd   = $addkcmdhash->{$node}->[0];
        # add the extra addkcmd command info, if in the table
        #if ($addkcmd->{'addkcmdline'}) {
        #        $kcmdline .= " ";
        #        $kcmdline .= $addkcmd->{'addkcmdline'};

        #}

        my $kernstr = "$rtftppath/kernel";
        if ($xenstyle) {
            $kernstr .= "!$rtftppath/hypervisor";
        }
        my $initrdstr = "$rtftppath/initrd-stateless.gz";
        $initrdstr = "$rtftppath/initrd-statelite.gz" if ($statelite);

        # special case for the dracut-enabled OSes
        if (&using_dracut($osver)) {
            if ($statelite and $rootfstype eq "ramdisk") {
                $initrdstr = "$rtftppath/initrd-stateless.gz";
            }
        }

        if ($statelite)
        {
            my $statelitetb = xCAT::Table->new('statelite');
            my $mntopts = $statelitetb->getNodeAttribs($node, ['mntopts']);

            my $mntoptions = $mntopts->{'mntopts'};
            unless (defined($mntoptions))
            {
                $kcmdline .= " MNTOPTS=";
            }
            else
            {
                $kcmdline .= " MNTOPTS=$mntoptions";
            }
        }
        $bootparams->{$node}->[0]->{kernel} = $kernstr;
        $bootparams->{$node}->[0]->{initrd} = $initrdstr;
        $bootparams->{$node}->[0]->{kcmdline} = $kcmdline;
    }

    #my $rc = xCAT::TableUtils->create_postscripts_tar();
    #if ( $rc != 0 ) {
    #	xCAT::MsgUtils->message( "S", "Error creating postscripts tar file." );
    #}
}

sub getplatform {
    my $os = shift;
    my $platform;
    if ($os =~ /debian.*/) {
        $platform = "debian";
    }
    elsif ($os =~ /ubuntu.*/) {
        $platform = "ubuntu";
    }
    return $platform;
}

# sub subVars
# copied from litetreee.pm
# TODO: need to move the function to xCAT::Utils?

# some directories will have xCAT database values, like:
# $nodetype.os.  If that is the case we need to open up
# the database and look at them.  We need to make sure
# we do this sparingly...  We don't like tons of hits
# to the database.

sub subVars()
{
    my $dir      = shift;
    my $node     = shift;
    my $type     = shift;
    my $callback = shift;

    # parse all the dollar signs...
    # if its a directory then it has a / in it, so you have to parse it.
    # if its a server, it won't have one so don't worry about it.
    my @arr = split("/", $dir);
    my $fdir = "";
    foreach my $p (@arr) {

        # have to make this geric so $ can be in the midle of the name: asdf$foobar.sitadsf
        if ($p =~ /\$/) {
            my $pre;
            my $suf;
            my @fParts;
            if ($p =~ /([^\$]*)([^# ]*)(.*)/) {
                $pre = $1;
                $p   = $2;
                $suf = $3;
            }

            # have to sub here:
            # get rid of the $ sign.
            foreach my $part (split('\$', $p)) {
                if ($part eq '') { next; }

                #$callback->({error=>["part is $part"],errorcode=>[1]});
                # check if p is just the node name:
                if ($part eq 'node') {

                    # it is so, just return the node.
                    #$fdir .= "/$pre$node$suf";
                    push @fParts, $node;
                } else {

                    # ask the xCAT DB what the attribute is.
                    my ($table, $col) = split('\.', $part);
                    unless ($col) { $col = 'UNDEFINED' }
                    my $tab = xCAT::Table->new($table);
                    unless ($tab) {
                        $callback->({ error => ["$table does not exist"], errorcode => [1] });
                        return;
                    }
                    my $ent;
                    my $val;
                    if ($table eq 'site') {
                        $val = $tab->getAttribs({ key => "$col" }, 'value');
                        $val = $val->{'value'};
                    } else {
                        $ent = $tab->getNodeAttribs($node, [$col]);
                        $val = $ent->{$col};
                    }
                    unless ($val) {

                        # couldn't find the value!!
                        $val = "UNDEFINED"
                    }
                    push @fParts, $val;
                }
            }
            my $val = join('.', @fParts);
            if ($type eq 'dir') {
                $fdir .= "/$pre$val$suf";
            } else {
                $fdir .= $pre . $val . $suf;
            }
        } else {

            # no substitution here
            $fdir .= "/$p";
        }
    }

    # now that we've processed variables, process commands
    # this isn't quite rock solid.  You can't name directories with #'s in them.
    if ($fdir =~ /#CMD=/) {
        my $dir;
        foreach my $p (split(/#/, $fdir)) {
            if ($p =~ /CMD=/) {
                $p =~ s/CMD=//;
                my $cmd = $p;

                #$callback->({info=>[$p]});
                $p = `$p 2>&1`;
                chomp($p);

                #$callback->({info=>[$p]});
                unless ($p) {
                    $p = "#CMD=$p did not return output#";
                }
            }
            $dir .= $p;
        }
        $fdir = $dir;
    }

    return $fdir;
}


1;
