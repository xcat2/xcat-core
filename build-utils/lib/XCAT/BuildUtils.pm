package XCAT::BuildUtils;
# Reusable, unit-testable helpers shared by the xcat-core build tooling: buildrpms.pl
# (rpm/mock) and builddebs.pl (deb/reprepro). Both derive the same Version-Release from
# the same git state, stage the same xCAT-probe helpers, and shell out the same way, so
# that logic lives here once instead of twice.
#
# Everything here is a pure function of its arguments, or a thin wrapper whose side
# effect is the argument. Nothing reaches for an orchestrator global, so
# xCAT-test/unit/build_utils.t drives every function directly rather than grepping the
# builders for evidence that they call it.
#
# It mirrors xcat-dep's BuildUtils.pm in shape and intent; the two repos ship separate
# copies because neither installs the other's tooling.
use strict;
use warnings;
use Exporter 'import';
use Cwd ();
use File::Copy qw(copy move);
use File::Find qw(find);
use File::Basename qw(basename dirname);
use File::Path qw(make_path remove_tree);
use File::Temp qw(tempdir tempfile);
use File::Slurper qw(read_binary read_text write_binary write_text);
use POSIX qw(strftime);
use Sys::Hostname ();
use Pod::Usage qw(pod2usage);
use feature 'say';

our @EXPORT_OK = qw(
    mock_gpgkey_override
    source_date_epoch snap_release deb_version
    stage_probe_helpers XCAT_PROBE_HELPERS stage_genesis_base_sources
    stage_xcat_probe_sources stage_xcatsn_templates create_source_archive
    deb_package_arches dist_arches default_dists
    orig_tarball_name upstream_version resolve_dest
    pin_control_version rewrite_changelog_header
    reprepro_distributions reprepro_options
    lock_id_for take_build_lock acquire_lock_dir
    attach_build_workers detach_build_workers start_build_worker
    build_sources_base build_sources_dir prepare_build_sources_dir
    remove_build_sources_dir sweep_build_sources_dirs share_build_sources_dir
    sh_quote clean_debian_residue git_revision
    backup_file restore_file
    sh sh_or_die usage
    rewrite_file write_script read_line
    buildinfo_text
    targetarch_from_target
    openeuler_build_target openeuler_repo_subdir package_skip_reason
    openeuler_repo_url xcat_release_repo_text
    mock_config_text mock_build_owner prepare_mock_resultdirs
    genesis_chroot_name genesis_target_arch genesis_build_plan
    genesis_log_errors genesis_log_deny_rules deb_belongs_to_dist
    genesis_dists genesis_dist_reason
    fips_policy_artifacts fips_policy_plan sync_fips_policy
    generated_policy_plan sync_generated_policy
    netboot_policy_artifacts sync_netboot_policy
    bmc_field_artifacts sync_bmc_fields
    package_skip_reason
);

# Both builders echo the commands they run under --verbose.  Set once, after
# option parsing, rather than threaded through every sh() call site.
our $VERBOSE = 0;

# The xCAT-probe helpers. xcat-probe reuses functions shipped by xCAT; they are COPIED
# rather than symlinked because a symlink does not survive packaging, and rather than
# maintained twice because they would drift. Both builders stage them the same way.
# The stamp both builders write beside a published repository. deploy.sh copies
# the file verbatim and cluster-test.pl parses it, so the field names and their
# order are a contract; each builder passes its own time format and writes to
# its own filename, which are part of that contract too.
sub buildinfo_text {
    my (%args) = @_;
    my $commit = $args{commit} // 'unknown';
    my $host   = $args{host};
    unless (defined $host) {
        $host = `hostname 2>/dev/null` || 'unknown';
        chomp $host;
    }
    return join('', map { "$_\n" }
        "VERSION=$args{version}",
        "RELEASE=$args{release}",
        "BUILD_TIME=" . strftime($args{time_format}, gmtime($args{epoch})),
        "BUILD_MACHINE=$host",
        "COMMIT_ID=" . substr($commit, 0, 7),
        "COMMIT_ID_LONG=$commit");
}

# Write a helper script and make it executable.  Both builders ship a
# mklocalrepo.sh beside the packages they publish, and builddebs.pl installs the
# genesis postscripts the same way; a script written without the executable bit
# is shipped broken, so the mode is not left to the caller to remember.  It
# still varies -- the published repo helper is group-writable, the postscripts
# are not -- so the caller may say, and 0775 is only the default.
sub write_script {
    my ($path, $content, $mode) = @_;
    $mode = 0775 unless defined $mode;
    write_text($path, $content);
    chmod $mode, $path or die "Cannot chmod $path: $!\n";
    return;
}

# The first line of a file, without its newline.  Version and Release are
# one-line stamps that both builders read, and each spelled the open, the read
# and the chomp differently -- buildrpms.pl chomped ten lines away from its
# read, which is how a stamp keeps a trailing newline nobody notices until it
# lands in a package name.  Returns undef when the file is absent, which is
# what a caller with a fallback wants.
sub read_line {
    my ($path) = @_;
    return undef unless -f $path;
    my ($line) = split /\n/, read_text($path), 2;
    return undef unless defined $line && length $line;
    return $line;
}

# Read a file, pass its contents through $transform, write the result back.
# A file that is not there is left alone, which is what every caller wanted.
sub rewrite_file {
    my ($path, $transform) = @_;
    return 0 unless -f $path;
    write_text($path, $transform->(read_text($path)));
    return 1;
}

# Run a shell command, returning its EXIT STATUS.  system() yields the raw wait
# status, which is the exit code times 256, so it is shifted here: a caller
# comparing the result against a specific code gets the code it expects, not a
# multiple of it.
# The pid of the command sh() is running, so a cancellation handler can stop it before the
# build lock is released. system() gives no pid, which is why this forks explicitly.
our $CURRENT_CHILD;

# Locks this process holds, weakly. Released by a signal handler or at exit, because
# DESTROY does not run when a signal ends the process.
our @LIVE_LOCKS;
END { release_build_locks() }

sub sh {
    my ($cmd) = @_;
    require POSIX;
    say "Running: $cmd" if $VERBOSE;

    # Do not let cancellation run between fork and publishing the process group.
    my $blocked = POSIX::SigSet->new(POSIX::SIGINT(), POSIX::SIGTERM());
    my $oldmask = POSIX::SigSet->new();
    POSIX::sigprocmask(POSIX::SIG_BLOCK(), $blocked, $oldmask)
        or die "Cannot block build cancellation signals: $!\n";

    # The child runs nothing until every held lock records its group, which happens while the
    # signal mask is still blocked, so a cancellation cannot land between fork and record.
    my ($pid, $registered) = start_build_worker();
    unless (defined $pid) {
        my $error = "$!";
        POSIX::sigprocmask(POSIX::SIG_SETMASK(), $oldmask)
            or POSIX::_exit(127);
        warn "FATAL: cannot fork to run $cmd: $error\n";
        return 127;
    }
    unless ($pid) {
        $SIG{INT} = $SIG{TERM} = 'DEFAULT';
        POSIX::sigprocmask(POSIX::SIG_SETMASK(), $oldmask)
            or POSIX::_exit(127);
        exec('/bin/sh', '-c', $cmd) or POSIX::_exit(127);
    }

    local $CURRENT_CHILD = $pid;  # also the command's process-group ID
    unless ($registered) {
        warn "FATAL: cannot record build process group $pid on the build lock; not running $cmd\n";
        kill 'KILL', -$pid, $pid;
        my $got;
        do { $got = waitpid($pid, 0) } while ($got == -1 && $!{EINTR});
        detach_build_workers($pid);
        POSIX::sigprocmask(POSIX::SIG_SETMASK(), $oldmask);
        return 127;
    }
    POSIX::sigprocmask(POSIX::SIG_SETMASK(), $oldmask) or do {
        warn "FATAL: cannot restore signal mask: $!\n";
        cancel_build('TERM');
        POSIX::_exit(127);
    };

    my $got;
    do { $got = waitpid($pid, 0) } while ($got == -1 && $!{EINTR});
    my $status = $?;
    detach_build_workers($pid);
    return 127 if $got == -1;
    return ($status & 127) ? 128 + ($status & 127) : $status >> 8;
}

# pod2usage reads the POD of the running program, so each builder keeps its own
# help text while sharing the way it is printed and the status it exits with.
# Run a command and stop the build when it fails.  The same operation was
# spelled in opposite polarities -- `sh(...) == 0 or die` in builddebs.pl,
# `sh(...) and die` in buildrpms.pl, which also used both -- and the `and die`
# form reads as though the die is what happens next rather than what happens on
# failure.  One name, one direction, and the exit code lands in the message.
sub sh_or_die {
    my ($cmd, $message) = @_;
    my $rc = sh($cmd);
    return 0 if $rc == 0;
    $message = "FATAL: command failed: $cmd" unless defined $message;
    $message =~ s/\n\z//;
    die "$message (exit $rc)\n";
}

sub usage {
    my (%args) = @_;
    pod2usage(
        -verbose => $args{verbose} // 1,
        -exitval => $args{exitval} // 2,
        (defined($args{message}) && length($args{message})
            ? (-message => "$args{message}\n") : ()),
    );
}

use constant XCAT_PROBE_HELPERS => qw(
    CommandUtils.pm
    GlobalDef.pm
    NetworkUtils.pm
    PacketCapture.pm
    ServiceNodeUtils.pm
);

# Packages whose .deb carries a real architecture, and the architectures each is built
# for. Everything else in xcat-core is Perl and ships as Architecture: all -- one binary
# serving every Ubuntu release and every arch, which is why this build never needs a
# per-codename chroot. xCAT-genesis-scripts has no riscv64 control file: riscv64 Genesis
# ships as an OpenEmbedded package.
my %ARCH_PACKAGES = (
    'xCAT'                 => [qw(amd64 ppc64el riscv64)],
    'xCATsn'               => [qw(amd64 ppc64el riscv64)],
    'xCAT-genesis-scripts' => [qw(amd64 ppc64el)],
);

# Ubuntu releases predating ppc64el. Kept as data rather than an `if` in the caller so
# the repo-assembly and the package-selection paths cannot disagree about it.
my %NO_PPC64EL = map { $_ => 1 } qw(saucy);

my @DEB_ARCHES = qw(amd64 ppc64el riscv64);

# The Ubuntu releases the apt repository serves by default. Single source of truth:
# the builder, the repo assembly and the tests all read it here, so they cannot drift.
my @DEFAULT_DISTS = qw(focal jammy noble resolute);

sub default_dists { return @DEFAULT_DISTS; }

# sh_quote: single-quote a string for safe use in a shell command.
# clean_debian_residue: remove what dpkg-buildpackage leaves inside a package's
# debian/ directory.
#
# debian/files accumulates one line per artifact and is never truncated by
# `dh_clean -d`, which only removes directories. dpkg-genchanges then reads the
# stale entries on the next build and fstats artifacts that are no longer there:
#   dpkg-genchanges: error: cannot fstat file ../perl-xcat_<old release>_amd64.buildinfo
# so a second build in the same checkout dies as soon as the release string moves.
# The staging directories go for the same reason the old shell builder removed
# them -- they are the previous build's payload, not source.
#
# Call this only after a package's LAST architecture: debian/files carries the
# amd64 artifacts that the ppc64el run's dpkg-genchanges still needs.
# backup_file / restore_file: put a file back exactly as it was.
#
# File::Copy::copy does NOT carry permissions, so a naive backup-and-restore returns
# an executable with its exec bit stripped -- the content compares equal and only
# `git diff` notices the mode change. xCAT/postscripts/{bmcsetup,getipmi} are shipped
# executable and are rewritten during the xCAT build, so this is not hypothetical.
# git_revision: the commit the packages are built from.
#
# This is not cosmetic. perl-xCAT/debian/rules and perl-xCAT.spec both pass it to
# modifyUtils, which substitutes it and the version into xCAT::Version. Hand
# modifyUtils an empty string and it does nothing, and the built package reports no
# version at all -- `lsxcatd -v` prints a bare "Version". So a revision is always
# produced: the git checkout when there is one, an existing Gitinfo when there is
# not (a source export carries the real revision that way, and clobbering it with
# a placeholder would throw away the only provenance the tree has), and only then
# the "unknown" placeholder.
sub git_revision {
    my (%args) = @_;
    my $run       = $args{git}       || sub { `git rev-parse HEAD 2>/dev/null` };
    my $read_file = $args{read_file} || sub {
        return unless -f 'Gitinfo';
        return scalar read_text('Gitinfo');
    };

    for my $source ($run, $read_file) {
        my $rev = $source->();
        next unless defined $rev;
        $rev =~ s/\s+\z//;
        return $rev if length $rev;
    }
    return 'unknown';
}

sub backup_file {
    my ($path) = @_;
    return unless defined $path && -f $path;
    my $backup = "$path.build.save";
    my $mode   = ( stat $path )[2] & 07777;
    copy( $path, $backup ) or die "Cannot back up $path: $!\n";
    return [ $backup, $path, $mode ];
}

sub restore_file {
    my ($entry) = @_;
    return 0 unless $entry;
    my ( $backup, $path, $mode ) = @{$entry};
    move( $backup, $path ) or do { warn "Could not restore $path: $!\n"; return 0; };
    chmod $mode, $path if defined $mode;
    return 1;
}

sub clean_debian_residue {
    my ($package_root) = @_;
    return () unless defined $package_root && -d "$package_root/debian";

    my @removed;
    my $files = "$package_root/debian/files";
    if (-e $files) {
        unlink $files or die "Cannot remove $files: $!\n";
        push @removed, $files;
    }

    my $stem = lc(basename($package_root));
    foreach my $dir (glob("$package_root/debian/$stem*")) {
        next unless -d $dir;
        remove_tree($dir);
        push @removed, $dir;
    }

    # debhelper's own bookkeeping. Never tracked, and it accumulates per build.
    # glob returns a wildcard-free pattern verbatim whether or not it exists, so
    # the -e guard is what makes a second call a no-op rather than a fatal unlink.
    foreach my $residue (glob("$package_root/debian/*.debhelper.log"),
                         "$package_root/debian/.debhelper") {
        next unless -e $residue;
        if (-d $residue) { remove_tree($residue); }
        else { unlink $residue or die "Cannot remove $residue: $!\n"; }
        push @removed, $residue;
    }

    return @removed;
}

sub sh_quote {
    my ($s) = @_;
    $s = '' if !defined $s;
    $s =~ s/'/'"'"'/g;
    return "'$s'";
}

# source_date_epoch: the commit time the build is reproducible against.
#
# Gitepoch wins when present -- CI writes it so every arch of one release stamps an
# identical epoch even when the arches build minutes apart. Falling back to the local
# clock is last-resort: it makes the build non-reproducible, so the caller is told.
sub source_date_epoch {
    my (%args) = @_;
    my $read = $args{read_file} || sub {
        my ($p) = @_;
        return unless -f $p;
        return scalar read_text($p);
    };
    my $git = $args{git_epoch} || sub { return scalar `git log -1 --format=%ct HEAD 2>/dev/null`; };

    for my $candidate ($read->('Gitepoch'), $git->()) {
        next unless defined $candidate;
        chomp $candidate;
        return $candidate if $candidate =~ /\A\d+\z/;
    }
    return $args{now} || time();
}

# snap_release: the Release string, derived from the commit time so identical sources
# give identical NVRs. UTC, because a build host's timezone must not change the name.
sub snap_release {
    my ($epoch) = @_;
    return strftime("snap%Y%m%d%H%M", gmtime($epoch));
}

# deb_version: the Debian version. Same Version-Release pair the rpms carry, so an
# apt repo and a yum repo built from one commit report the same thing.
sub deb_version {
    my ($version, $release) = @_;
    return "$version-$release";
}

# stage_probe_helpers: copy the shared helpers into xCAT-probe's tree.
# Returns the list of destination paths, so a caller can remove exactly what it added.
sub stage_probe_helpers {
    my ($source_dir, $dest_dir) = @_;
    make_path($dest_dir) unless -d $dest_dir;
    my @staged;
    for my $helper (XCAT_PROBE_HELPERS) {
        my $from = "$source_dir/$helper";
        my $to   = "$dest_dir/$helper";
        copy($from, $to) or die "Unable to stage $from into $dest_dir: $!\n";
        push @staged, $to;
    }
    return @staged;
}

#-------------------------------------------------------------------------------

=head3 stage_genesis_base_sources

    Descriptions:
        Write the build support tarball that xCAT-genesis-base.spec unpacks:
        the dracut_105 modules, 80-net-name-slot.rules, and
        verify-genesis-payload with its XCAT::GenesisPayload module, taken from
        the xCAT-genesis-base directory of a checkout.
    Arguments:
        $checkout: the top of the xcat-core checkout
        $tarball:  the path of the tarball to write
        $epoch:    SOURCE_DATE_EPOCH, the mtime of every member
    Returns:
        $tarball. Dies when the checkout has no xCAT-genesis-base directory,
        so a rename stops the build instead of producing an empty tarball.

=cut

#-------------------------------------------------------------------------------
sub stage_genesis_base_sources {
    my ($checkout, $tarball, $epoch) = @_;
    my $source = "$checkout/xCAT-genesis-base";
    die "Assertion failed! No directory xCAT-genesis-base in $checkout\n"
        unless -d $source;

    my $staging_parent = "/tmp/xcat-genesis-base-build-support.$$";
    my $staging_root   = "$staging_parent/xCAT-genesis-base-build-support";
    remove_tree($staging_parent) if -e $staging_parent;
    make_path("$staging_root/dracut_105");

    sh_or_die(qq(cp -a "$source/dracut_105" "$staging_root/"),
        "Error copying dracut_105 sources");
    copy("$source/80-net-name-slot.rules", "$staging_root/80-net-name-slot.rules")
        or die "Unable to stage $source/80-net-name-slot.rules: $!\n";
    # The spec runs the verifier against the extracted payload in %install.
    copy("$source/verify-genesis-payload", "$staging_root/verify-genesis-payload")
        or die "Unable to stage $source/verify-genesis-payload: $!\n";
    make_path("$staging_root/lib/XCAT");
    copy("$source/lib/XCAT/GenesisPayload.pm", "$staging_root/lib/XCAT/GenesisPayload.pm")
        or die "Unable to stage $source/lib/XCAT/GenesisPayload.pm: $!\n";

    unlink $tarball if -f $tarball;
    sh_or_die(qq(tar --sort=name --owner=0 --group=0 --mtime="\@$epoch" -cjf "$tarball" -C "$staging_parent" xCAT-genesis-base-build-support),
        "Error creating $tarball");

    remove_tree($staging_parent);
    return $tarball;
}

sub create_source_archive {
    my ($staging_parent, $member, $archive_path, $epoch, $tarball) = @_;
    sh_or_die(qq(tar --sort=name --owner=0 --group=0 --numeric-owner --mtime="\@$epoch" )
            . qq(--use-compress-program="gzip -n" -cf "$archive_path" -C "$staging_parent" $member),
        "Error creating $tarball");
    return;
}

# Stage the xCAT-probe package sources, with the xCAT helper modules xcatprobe loads at
# runtime copied in beside them. The archive is built under a temporary name in $sources_dir
# and renamed into place, so a mock build never reads a partial file.
#
# $sources_dir is the staging directory of ONE package build, and it is validated rather than
# interpolated: buildrpms.pl sets it in the child it forks per package, so a caller that runs
# before the fork passes the empty string. That composed /xCAT-probe-<version>.tar.gz and every
# RPM target died on the rename. Composing the file name here also keeps one spelling of it.
sub stage_xcat_probe_sources {
    my ($checkout, $sources_dir, $version, $epoch) = @_;
    my $source = "$checkout/xCAT-probe";
    die "Assertion failed! No directory xCAT-probe in $checkout\n"
        unless -d $source;
    die "stage_xcat_probe_sources: staging directory is required\n"
        unless defined $sources_dir && length $sources_dir;
    die "stage_xcat_probe_sources: no staging directory $sources_dir\n"
        unless -d $sources_dir;
    die "stage_xcat_probe_sources: version is required\n"
        unless defined $version && length $version;

    my $tarball        = "$sources_dir/xCAT-probe-$version.tar.gz";
    my $staging_parent = tempdir("xcat-probe-source.XXXXXX", TMPDIR => 1, CLEANUP => 1);
    my $staging_root   = "$staging_parent/xCAT-probe";
    sh_or_die(qq(cp -a "$source" "$staging_root"), "Error staging xCAT-probe sources");

    my $helper_dir = "$staging_root/lib/perl/xCAT";
    remove_tree($helper_dir) if -e $helper_dir;
    make_path($helper_dir);
    chmod 0755, $helper_dir;
    chmod 0644, $_ for stage_probe_helpers("$checkout/perl-xCAT/xCAT", $helper_dir);

    my ($archive_fh, $archive_path) =
        tempfile(".xCAT-probe-$version.XXXXXX", DIR => $sources_dir, UNLINK => 1);
    close $archive_fh;
    create_source_archive($staging_parent, 'xCAT-probe', $archive_path, $epoch, $tarball);
    chmod 0644, $archive_path;
    rename $archive_path, $tarball
        or die "Unable to publish $tarball: $!\n";
    return $tarball;
}

#-------------------------------------------------------------------------------

=head3 stage_xcatsn_templates

Descriptions: Write the templates archive that xCATsn.spec extracts into
              %{prefix}/share/xcat, with members rooted at templates/.

Arguments:
  $checkout    - the xcat-core source tree
  $sources_dir - the staging directory of the xCATsn build
  $epoch       - SOURCE_DATE_EPOCH for the archive mtimes

Returns: the path of the archive.

=cut

#-------------------------------------------------------------------------------
sub stage_xcatsn_templates {
    my ($checkout, $sources_dir, $epoch) = @_;
    die "stage_xcatsn_templates: no staging directory\n"
        unless defined $sources_dir && -d $sources_dir;

    my $tarball = "$sources_dir/templates.tar.gz";
    sh_or_die(qq(tar --sort=name --owner=0 --group=0 --mtime="\@$epoch" )
            . qq(-czf "$tarball" -C "$checkout/xCAT" templates),
        "Error creating $tarball");
    return $tarball;
}

# deb_package_arches: the architectures to build a package for.
# 'all' is a single arch-independent build; the three arch packages get one per arch.
sub deb_package_arches {
    my ($package) = @_;
    my $arches = $ARCH_PACKAGES{ $package // '' };
    return $arches ? @{$arches} : ('all');
}

# dist_arches: the architectures a release's apt repo declares.
sub dist_arches {
    my ($dist) = @_;
    return ('amd64') if $NO_PPC64EL{$dist // ''};
    return @DEB_ARCHES;
}

# orig_tarball_name: the .orig.tar.gz dpkg-source expects for a 3.0 (quilt) package.
#
# The name carries the UPSTREAM version only -- dpkg looks for
# <source>_<upstream>.orig.tar.gz, with no Debian revision, because one upstream
# tarball is shared by every revision built from it. The revision is stripped here
# rather than at the call site so passing the full Version-Release cannot produce a
# tarball dpkg will not find. Lower-cased because dpkg requires a lower-case source
# package name.
sub upstream_version {
    my ($version) = @_;
    return '' unless defined $version;
    $version =~ s/-[^-]*\z//;    # drop the Debian revision, if any
    return $version;
}

sub orig_tarball_name {
    my ($package, $version) = @_;
    return lc($package) . '_' . upstream_version($version) . '.orig.tar.gz';
}

# resolve_dest: turn a --dest argument into an absolute path.
#
# NOT Cwd::abs_path: that returns undef when a PARENT component is missing, and the
# caller then interpolates undef, so `--dest /no/such/parent/out` silently becomes
# `/debs` and `/xcat-core` at the filesystem root. rel2abs is purely lexical and
# works for a path that does not exist yet, which is the normal case for an output
# directory.
sub resolve_dest {
    my ($dest, $default) = @_;
    return $default unless defined $dest && length $dest;
    require File::Spec;
    return File::Spec->rel2abs($dest);
}

# pin_control_version: pin xCAT's inter-package dependencies to this exact build.
#
# debian/control carries the sentinel ">= 2.13-snap000000000000" on every intra-xCAT
# dependency. Left alone, apt would satisfy them with any older xCAT already installed,
# so a partial upgrade could mix versions. Replacing it with "= <version>" makes the set
# install or fail as a unit.
sub pin_control_version {
    my ($control, $version) = @_;
    return $control unless defined $control;
    $control =~ s/>= \Q2.13-snap000000000000\E/= $version/g;
    return $control;
}

# rewrite_changelog_header: set the version and the trailer date of the top stanza.
#
# The date comes from SOURCE_DATE_EPOCH rather than "now" so two builds of one commit
# produce byte-identical packages. Only the first stanza is touched -- the history below
# it is not ours to rewrite.
sub rewrite_changelog_header {
    my ($changelog, $version, $date, $maintainer) = @_;
    return $changelog unless defined $changelog;
    $changelog =~ s/\A(\S+) \([^)]*\)/$1 ($version)/;
    $changelog =~ s/^ -- .*$/ -- $maintainer  $date/m;
    return $changelog;
}

# reprepro_distributions: the conf/distributions body for the whole repo.
#
# One stanza per release, all listing the same packages: xcat-core debs are Perl and are
# byte-identical across releases, so the build produces them once and every codename
# serves the same files. keyid is undef for an unsigned repo.
sub reprepro_distributions {
    my ($dists, $keyid) = @_;
    my $out = '';
    for my $dist (@$dists) {
        my $arches = join ' ', dist_arches($dist);
        $out .= <<"STANZA";
Origin: xCAT internal repository
Label: xcat-core bazaar repository
Codename: $dist
Architectures: $arches
Components: main
Description: Repository automatically genereted conf
STANZA
        $out .= "SignWith: $keyid\n" if defined $keyid && length $keyid;
        $out .= "\n";
    }
    return $out;
}

# reprepro_options: the conf/options body.
#
# ask-passphrase is omitted when a GNUPGHOME is supplied, because that key is
# passphrase-less and an unattended build must never stop to prompt.
sub reprepro_options {
    my ($gpg_home) = @_;
    my $out = "verbose\n";
    $out .= "ask-passphrase\n" unless defined $gpg_home && length $gpg_home;
    $out .= "basedir .\n";
    return $out;
}


# lock_id_for: a short, stable id for a checkout path.
#
# The build rewrites debian/changelog and debian/control and runs dpkg-buildpackage
# inside the package directories, so what two builds contend for is the CHECKOUT, not
# the host. A host-global lock made the devel and stable CD lanes collide even though
# they share nothing. Keying on the path lets distinct checkouts build in parallel while
# two builds of one checkout still fail fast.
sub lock_id_for {
    my ($path) = @_;
    require Digest::MD5;
    return substr(Digest::MD5::md5_hex(defined $path ? $path : ''), 0, 12);
}

# lock_path_for: where that checkout's lock lives.
# Local /var/lock deliberately: the checkout itself may be on NFS, where flock is not
# reliable.
sub lock_path_for {
    my ($path, $dir) = @_;
    $dir = '/var/lock' unless defined $dir;
    return "$dir/xcatbld-" . lock_id_for($path) . ".lock";
}

# acquire_lock_dir: take one named lock, or die.
#
# XCAT::NFSLock, not an flock and not a bare mkdir. Its protocol recovers a lock whose owner is
# provably dead, which is the whole point here: a build killed by SIGKILL or the OOM-killer runs
# no handler, and a lock with no recovery then fails every later build of the same target until
# an operator removes it by hand.
#
# The lock lives in /var/lock, which is local. What it guards is host-local too --
# /etc/mock/<cfg>.cfg, /var/lib/mock/<cfg>/ and its buildroot.lock -- so the scope is one host
# and one target. A lock on the shared checkout would serialise the per-arch builds of one
# checkout that run on two hosts, which share nothing.
#
# $held is the advice printed when another build still holds the lock. $what names what contends,
# so the two callers keep their own wording -- a checkout for builddebs.pl, a mock target for
# buildrpms.pl -- while the protocol lives in one place.
sub acquire_lock_dir {
    my ($lockdir, $what, $held) = @_;
    require XCAT::NFSLock;
    $what = $lockdir unless defined $what;
    $held = ''       unless defined $held;

    # Three attempts. A take-over needs one; the budget leaves two for a contended lock, where
    # another build is superseding the same dead owner. Builds must fail fast rather than queue.
    my $lock = eval {
        XCAT::NFSLock->acquire($lockdir, retries => 2, label => $what, quiet => 1);
    };
    unless ($lock) {
        my $why = $@ // '';
        $why =~ s/\s+\z//;
        $why =~ s/^/       /mg;
        # NFSLock says which failure it was. Only an exhausted retry budget means something else
        # holds the lock; a mkdir that failed outright is a different problem, and every failure
        # used to be reported as a concurrent build.
        my $contended = $why =~ /\bstill held after [0-9]+ retr/;
        die "FATAL: cannot take the build lock for $what\n"
          . ($contended ? "       another build still holds $lockdir\n" : '')
          . "$why\n"
          . ($contended ? $held : '');
    }
    push @LIVE_LOCKS, $lock;
    # Registered weakly, so holding it here does not keep the lock alive past its caller's
    # scope. The registry exists only so a signal can release what DESTROY will not.
    require Scalar::Util;
    Scalar::Util::weaken($LIVE_LOCKS[-1]);
    return $lock;
}

# take_build_lock: take the checkout's lock, or die.
# Returns the guard object -- the lock is held for as long as the caller keeps it.
sub take_build_lock {
    my ($path, $dir) = @_;
    return acquire_lock_dir(lock_path_for($path, $dir) . '.d', $path);
}

#-------------------------------------------------------------------------------

=head3 release_build_locks

Descriptions:
    Release every build lock this process still holds.

    DESTROY does not run when a signal terminates the process, so a cancelled build left its
    lock directory behind and the next build of that checkout died on "another build already
    holds" naming a pid that had long exited. One such directory blocked an openSUSE target
    across three consecutive runs before anyone looked.

Arguments:
    None.
Returns:
    Nothing.

=cut

#-------------------------------------------------------------------------------
sub release_build_locks {
    for my $l (@LIVE_LOCKS) { $l->release if defined $l }
    return;
}

# attach_build_workers: record a process group on every lock this process holds. A build lock
# protects a checkout and a mock target, and sh() runs each command in its own group, so the
# lock has to name the group rather than only the wrapper that started it.
sub attach_build_workers {
    my ($pgid) = @_;
    my $all = 1;
    for my $l (@LIVE_LOCKS) {
        next unless defined $l;
        $all = 0 unless $l->attach($pgid);
    }
    return $all;
}

#-------------------------------------------------------------------------------

=head3 start_build_worker

Descriptions:
    Fork a process in its own process group, and let it run only after every held build lock
    records that group.

    A lock whose owner is dead is recoverable unless it records a live group. A worker that
    runs before its record exists can therefore outlive a killed parent while a second build
    takes the lock. The child waits on a pipe. It continues only when the parent writes to the
    pipe, which the parent does after every attach succeeds. When the parent dies first, the
    child reads end-of-file and exits.

Arguments:
    $fork - optional coderef that forks, with the return value of fork(). Default: fork().
            Parallel::ForkManager callers pass sub { $pm->start($ident) }.
Returns:
    In the parent, in list context: ($pid, 1) when the worker may run, ($pid, 0) when the record
    failed and the worker exits with status 127, and () when the fork failed. In scalar
    context: the pid, or undef.
    In the child: 0, after the parent released it. The child never returns otherwise.
    When $fork returns 0 without forking, as Parallel::ForkManager does with max_procs 0: 0
    (list context: (0, 1)) in the calling process, which then runs the work itself.

=cut

#-------------------------------------------------------------------------------
sub start_build_worker {
    my ($fork) = @_;
    require POSIX;
    $fork //= sub { fork() };
    pipe(my $gate_r, my $gate_w) or return;
    my $self = $$;
    my $pid  = $fork->();
    unless (defined $pid) {
        my $error = $!;
        close($gate_r);
        close($gate_w);
        $! = $error;
        return;
    }
    # Parallel::ForkManager->new(0) does not fork, and start() returns 0 in this process. The
    # work then runs here, under the locks this process already holds.
    if (!$pid && $$ == $self) {
        close($gate_r);
        close($gate_w);
        return wantarray ? (0, 1) : 0;
    }
    unless ($pid) {
        close($gate_w);
        POSIX::setpgid(0, 0) or POSIX::_exit(127);
        my ($got, $go) = (undef, '');
        do { $got = sysread($gate_r, $go, 1) } while (!defined($got) && $!{EINTR});
        POSIX::_exit(127) unless $got && $go eq 'g';
        close($gate_r);
        return 0;
    }
    close($gate_r);
    # Both sides set the group, so the record never names a pid that is not yet a group leader.
    # ESRCH means the pid is not a child of this process. A record of that group can keep the
    # lock forever, and the gated child has not run, so record nothing.
    my $ok = (POSIX::setpgid($pid, $pid) || $!{EACCES}) ? 1 : 0;
    $ok = attach_build_workers($pid) if $ok;
    if ($ok) {
        # A worker that died after the record leaves no reader. SIGPIPE would end the builder
        # and skip its cleanup, so let the write fail with EPIPE instead.
        local $SIG{PIPE} = 'IGNORE';
        $ok = 0 if (syswrite($gate_w, 'g') // 0) != 1;
    }
    close($gate_w);
    # Scalar context gives the pid, so `start_build_worker(...) and next` keeps the meaning of
    # `$pm->start and next` whether or not the record succeeded.
    return wantarray ? ($pid, $ok) : $pid;
}

# detach_build_workers: drop that record. Called once the group is reaped, and from
# cancel_build once kill(0, -pgid) answers ESRCH.
sub detach_build_workers {
    my ($pgid) = @_;
    for my $l (@LIVE_LOCKS) { $l->detach($pgid) if defined $l }
    return;
}

#-------------------------------------------------------------------------------

=head3 install_build_cancellation

Descriptions:
    Install the INT and TERM handlers that stop the build and release its locks.

    It lives here rather than in the builder so the behaviour can be tested. A builder that
    wired its own handler inline could only be covered by reading its source, and a test that
    installs an equivalent handler of its own proves the helper works while saying nothing
    about whether anything calls it.

    The signal is re-raised with the default disposition afterwards, so the exit status still
    tells a caller the build was cancelled rather than that it failed.

Arguments:
    $announce - optional coderef called with the signal name before the build is stopped
Returns:
    Nothing.

=cut

#-------------------------------------------------------------------------------
sub install_build_cancellation {
    my ($announce) = @_;
    for my $sig (qw(INT TERM)) {
        $SIG{$sig} = sub {
            my ($caught) = @_;
            $announce->($caught) if $announce;
            cancel_build($caught);
            $SIG{$caught} = 'DEFAULT';
            kill $caught => $$;
        };
    }
    return;
}

#-------------------------------------------------------------------------------

=head3 cancel_build

Descriptions:
    Stop the command in flight, then release the build locks.

    The order matters. Releasing first would hand the checkout to a second build while
    dpkg-buildpackage is still rewriting debian/changelog and debian/control in it.

    The wait is bounded: a child that ignores the signal must not keep the lock for ever, so
    it is given a few seconds and then killed outright.

Arguments:
    $sig - the signal name that started the cancellation
Returns:
    Nothing.

=cut

#-------------------------------------------------------------------------------
sub cancel_build {
    my ($sig) = @_;
    require POSIX;
    # A second Ctrl-C must not interrupt cleanup and release the lock early.
    local $SIG{INT}  = 'IGNORE';
    local $SIG{TERM} = 'IGNORE';

    if (my $pgid = $CURRENT_CHILD) {
        my $reaped = 0;
        for my $stop_signal ($sig, 'KILL') {
            kill $stop_signal, -$pgid;
            for (1 .. 50) {
                unless ($reaped) {
                    my $got = waitpid($pgid, POSIX::WNOHANG());
                    $reaped = 1 if $got == $pgid || ($got == -1 && $!{ECHILD});
                }
                # The shell exiting is not enough: its workers may still exist.
                if (!kill(0, -$pgid) && $!{ESRCH}) {
                    $CURRENT_CHILD = undef;
                    detach_build_workers($pgid);
                    release_build_locks();
                    return;
                }
                select undef, undef, undef, 0.1;
            }
        }
        # Never let END/DESTROY unlock a checkout whose workers may still run. The group is
        # still recorded on the lock, because it was not detached, so a later build reads that
        # record and refuses the lock instead of recovering it from a dead owner.
        warn "FATAL: build process group $pgid has not disappeared; retaining locks\n";
        POSIX::_exit(1);
    }
    release_build_locks();
    return;
}


# The packages a target does not build, and why. A rule names either the target
# prefixes that do NOT build the package, or, with `only`, the pattern of the
# targets that DO.
#
# openSUSE ships no legacy Genesis. Operator decision, 2026-10-22. The payload manifest
# verify-genesis-payload checks is written for EL: on opensuse-leap-15.6-x86_64 it reports 566
# missing zoneinfo/posix paths, etc/redhat-release and 45 EL paths and tool names, so the package
# cannot be built there and under that decision does not need to be.
#
# xCAT-selinux is EL only: its policy module is compiled against the selinux-policy
# of the build target, and openEuler 20.03 and 22.03 carry selinux-policy 3.14.2,
# which defines none of unconfined_server_stream_connectto(), files_map_etc_files()
# or chronyd_manage_pid_files(). m4 leaves an undefined interface name in its output
# and checkmodule stops on it. openEuler 24.03sp4 carries selinux-policy 40.7 and
# does compile the module, and is excluded too, so no openEuler release ships a
# package the other releases cannot build. openSUSE Leap ships no
# selinux-policy-devel at all.
#
# It is named with `only` rather than by listing the families that are not EL,
# because naming them means a family added later TRIES to build it. openSUSE was
# added after the first version of this guard, matched neither arm of its
# /\Aopeneuler-/ test, and xcat-core-build-opensuse #42 spent three attempts on
# "No matching package to install: selinux-policy-devel" and failed the whole
# openSUSE family.

# The EL build targets, named positively: alma+epel-<N>-<arch> for the three EL
# releases, and the suffixed rocky target mock cross-builds riscv64 through.
my $EL_TARGET = qr/\A(?:alma|rocky|centos|rhel)(?:\+epel)?-/;

# The targets that build xCAT-selinux: EL, and openSUSE Leap 16, the first
# Leap that ships selinux-policy-devel and runs SELinux enforcing.
my $SELINUX_TARGET = qr/$EL_TARGET|\Aopensuse-leap-16\./;

my @PACKAGE_SKIPS = (
    {   package  => 'xCAT-genesis-base',
        prefixes => ['opensuse-'],
        reason   => 'openSUSE ships no legacy Genesis',
    },
    {   package  => 'xCAT-selinux',
        only     => $SELINUX_TARGET,
        reason   => 'SELinux support is EL and openSUSE Leap 16 only',
    },
);

# Why $pkg is not built for $target, or undef when the pair is built.
sub package_skip_reason {
    my ($pkg, $target) = @_;
    return undef unless defined($pkg) && defined($target) && length($target);
    for my $skip (@PACKAGE_SKIPS) {
        next unless $pkg eq $skip->{package};
        return $skip->{reason} if $skip->{only} && $target !~ $skip->{only};
        return $skip->{reason}
            if $skip->{prefixes}
            && grep { index($target, $_) == 0 } @{ $skip->{prefixes} };
    }
    return undef;
}

sub openeuler_build_target {
    my ($os, $arch) = @_;
    return undef unless lc($os->{ID} // '') eq 'openeuler';
    my $version = $os->{VERSION} || $os->{VERSION_ID} || '';
    if ($version =~ /\A(20|22|24)\.03\s+\(LTS(?:-SP([1-9][0-9]*))?\)\z/) {
        $version = "$1.03" . (defined($2) ? "sp$2" : '');
    }
    my $target = "openeuler-$version-$arch";
    openeuler_repo_subdir($target);
    return $target;
}

sub openeuler_repo_subdir {
    my ($target) = @_;
    return undef unless defined($target) && $target =~ /\Aopeneuler-/;
    die "Unsupported openEuler build target '$target'\n"
        unless $target =~ /\Aopeneuler-((?:20|22|24)\.03(?:sp[1-9][0-9]*)?)-(x86_64|ppc64le)\z/;
    return "openeuler$1/$2";
}

#-------------------------------------------------------------------------------

=head3 openeuler_repo_url

    Descriptions:
        The xcat.org address of a published openEuler repository.
    Arguments:
        $channel: devel or latest
        $repo:    xcat-core or xcat-dep
        $target:  the build target, for example openeuler-24.03sp4-x86_64
    Returns:
        The base URL, or undef when $target is not an openEuler target.
        Dies on an unknown channel or repository.

=cut

#-------------------------------------------------------------------------------
sub openeuler_repo_url {
    my ($channel, $repo, $target) = @_;
    my $subdir = openeuler_repo_subdir($target);
    return undef unless defined $subdir;
    die "Unknown repository channel '$channel'\n" unless $channel =~ /\A(?:devel|latest)\z/;
    die "Unknown repository '$repo'\n" unless $repo =~ /\Axcat-(?:core|dep)\z/;
    # The devel channel publishes the core as core-snap.
    my $dir = $channel eq 'devel' && $repo eq 'xcat-core' ? 'core-snap' : $repo;
    return "https://xcat.org/files/xcat/repos/openeuler/$channel/$dir/$subdir";
}

#-------------------------------------------------------------------------------

=head3 xcat_release_repo_text

    Descriptions:
        Point one xCAT-release repository file at the latest openEuler channel.
    Arguments:
        $contents: the text of xcat-core.repo or xcat-dep.repo
        $repo:     xcat-core or xcat-dep
        $target:   the openEuler build target
    Returns:
        The new text. Dies unless the file has exactly one EL baseurl line.

=cut

#-------------------------------------------------------------------------------
sub xcat_release_repo_text {
    my ($contents, $repo, $target) = @_;
    my $url = openeuler_repo_url('latest', $repo, $target);
    die "Not an openEuler build target: $target\n" unless defined $url;
    my $suffix = $repo eq 'xcat-dep' ? '/rh$releasever/$basearch' : '';
    my $changed = $contents =~ s{^baseurl=\S+/\Q$repo$suffix\E$}{baseurl=$url}mg;
    die "Expected one bootstrap baseurl in $repo.repo\n" unless $changed == 1;
    return $contents;
}

# The rpm architecture a mock target builds for. A target carries the arch as its
# last meaningful token (alma+epel-10-ppc64le), and a suffixed target keeps it in
# the middle (rocky-10-riscv64-xcat), so the token is found from the right.
sub targetarch_from_target {
    my ( $target, $default_arch ) = @_;
    return $default_arch unless defined($target) && length($target);

    my @parts = map {
        my $part = lc($_);
        $part =~ s/^\s+|\s+$//g;
        $part;
    } split /-/, $target;

    for my $part (reverse @parts) {
        return $part
          if $part =~ /^(?:x86_64|i[3-6]86|ppc64le|ppc64|aarch64|riscv64|s390x|armv7hl)$/;
    }
    return $parts[-1];
}

# ------------------------------------------------------------------ Genesis --
#
# The Genesis image carries the kernel and the kernel modules of the release it boots,
# because dracut copies them out of the root it runs in. So the Ubuntu Genesis deb is built
# once per Ubuntu codename, inside that codename's chroot. A single build on the build host
# gives every codename the build host's kernel.

# genesis_chroot_name: the schroot chroot that builds the Genesis deb for one codename.
#
# Same name xcat-dep's sbuild-all.pl ensure_chroots creates, so both repositories build in
# the same chroots and neither has to bootstrap a second set.
sub genesis_chroot_name {
    my ($codename, $arch) = @_;
    die "genesis_chroot_name: a codename is required\n"
        unless defined $codename && length $codename;
    die "genesis_chroot_name: an architecture is required\n"
        unless defined $arch && length $arch;
    return "$codename-$arch-sbuild";
}

# genesis_target_arch: the directory xCAT reads the Genesis image from, for a deb
# architecture. mknb reads /opt/xcat/share/xcat/netboot/genesis/<arch>, and that name is
# the rpm architecture, not the deb one.
my %GENESIS_TARGET_ARCH = (
    amd64   => 'x86_64',
    ppc64el => 'ppc64',
);

sub genesis_target_arch {
    my ($arch) = @_;
    my $target = $GENESIS_TARGET_ARCH{ $arch // '' };
    die "genesis_target_arch: no Genesis image directory for '" . ($arch // '') . "'\n"
        unless $target;
    return $target;
}

# genesis_build_plan: one Genesis build per codename, for one architecture.
#
# The set of codenames comes from the caller, so a pipeline builds exactly the releases it
# publishes.
sub genesis_build_plan {
    my ($dists, $arch) = @_;
    my @dists = @{ $dists || [] };
    die "genesis_build_plan: at least one codename is required\n" unless @dists;
    die "genesis_build_plan: an architecture is required\n"
        unless defined $arch && length $arch;

    my %seen;
    return map {
        {
            codename => $_,
            arch     => $arch,
            chroot   => genesis_chroot_name($_, $arch),
            package  => "xcat-genesis-base-$arch",
            target   => genesis_target_arch($arch),
        }
    } grep { !$seen{$_}++ } @dists;
}

# genesis_log_deny_rules / genesis_log_errors: what a Genesis build log says when the build
# failed but the exit status did not.
#
# dracut reports a command it cannot install with a FAILED: line and returns 0. apt has the
# same shape: a missing package leaves a diagnostic and a zero status behind a `|| true`. So
# the log is the gate, not the exit status.
my @GENESIS_LOG_DENY = (
    [ qr/\bFAILED:/                    => 'dracut could not install a command' ],
    [ qr/Cannot find module/           => 'a kernel module the build names is absent' ],
    [ qr/dracut: Cannot/               => 'dracut refused the request' ],
    [ qr/command not found/            => 'the build root has no such command' ],
    [ qr/E: Unable to locate package/  => 'apt has no such package' ],
    [ qr/Unable to correct problems/   => 'apt could not resolve the build root' ],
);

sub genesis_log_deny_rules { return @GENESIS_LOG_DENY; }

# The package built once per codename. It is the only one: it carries the kernel and the kernel
# modules of the root that built it.
my $GENESIS_IMAGE_DEB = qr{\Axcat-genesis-base-};

# Releases whose stock chroot cannot build that package, and why. focal ships debhelper 12 and
# xCAT-genesis-base declares debhelper-compat (= 13), so sbuild stops on the build dependencies
# before dracut runs.
my %GENESIS_DIST_UNSUPPORTED = (
    focal => 'debhelper 12 cannot satisfy debhelper-compat (= 13)',
);

# genesis_dists: the releases of @dists a Genesis image can be built on.
sub genesis_dists {
    my (@dists) = @_;
    return grep { !exists $GENESIS_DIST_UNSUPPORTED{$_} } @dists;
}

# genesis_dist_reason: why a release was left out, or undef.
sub genesis_dist_reason { return $GENESIS_DIST_UNSUPPORTED{ $_[0] // '' }; }

# deb_belongs_to_dist: whether a built .deb may be published into one release.
#
# Almost every xcat-core deb is Architecture:all and the same file serves every release, so the
# answer is yes. The Genesis image is not: it is built per codename and carries that codename in
# its version (2.19.0-snap...~noble). Publishing all three into every suite lets apt serve the
# newest, which is the image of another release.
#
# Only that package is asked. A ~ in a version is Debian's prerelease separator before it is
# anything else, and --release takes whatever the caller gives it, so reading every ~ as a
# codename drops a whole `--release 1~rc1` build from every suite.
sub deb_belongs_to_dist {
    my ($deb, $dist) = @_;
    return 1 unless defined $deb && defined $dist && $dist ne '';
    my $base = basename($deb);
    my ($name) = $base =~ /\A([^_]+)_/;
    return 1 unless defined $name && $name =~ $GENESIS_IMAGE_DEB;
    return 1 unless $base =~ /_[^_]*~([A-Za-z0-9.]+)_[^_]*\.deb\z/;
    return $1 eq $dist ? 1 : 0;
}

sub genesis_log_errors {
    my ($text) = @_;
    return () unless defined $text && length $text;
    my @found;
    for my $line (split /\n/, $text) {
        for my $rule (@GENESIS_LOG_DENY) {
            my ($pattern, $why) = @{$rule};
            next unless $line =~ $pattern;
            push @found, { line => $line, why => $why };
            last;
        }
    }
    return @found;
}

#-------------------------------------------------------------------------------

=head3 build_sources_base

Descriptions: The directory that holds the per-process rpmbuild SOURCES directories.

Arguments:
  $checkout - the source checkout; defaults to the working directory

Returns: the absolute path of the base directory.

=cut

#-------------------------------------------------------------------------------
# mock reads the sources as chrootuid, and $HOME of a root build is /root, mode 0550.
sub build_sources_base {
    my ($checkout) = @_;
    $checkout = Cwd::getcwd() unless defined $checkout && length $checkout;
    die "build_sources_base: no checkout directory\n" unless defined $checkout && length $checkout;
    return "$checkout/dist/sources";
}

#-------------------------------------------------------------------------------

=head3 build_sources_dir

Descriptions: The rpmbuild SOURCES directory of one build process.

Arguments:
  $base - the directory from build_sources_base
  $pid  - the pid of the process that stages; defaults to $$
  $host - the host name; defaults to this host

Returns: the absolute path of the staging directory.

=cut

#-------------------------------------------------------------------------------
# Keyed by the process that stages. buildrpms.pl forks a child per package and target,
# and mock --sources copies the whole directory, so a shared directory lets a peer's tar
# truncate an archive mid-copy. A pid is unique only on one host, and the checkout can be on NFS.
sub build_sources_dir {
    my ($base, $pid, $host) = @_;
    die "build_sources_dir: no base directory\n" unless defined $base && length $base;
    $pid  = $$ unless defined $pid;
    die "build_sources_dir: pid '$pid' is not a number\n" unless $pid =~ /^[0-9]+$/;
    $host = _sources_host($host);
    return "$base/SOURCES.$host.$pid";
}

sub _sources_host {
    my ($host) = @_;
    $host = Sys::Hostname::hostname() unless defined $host && length $host;
    $host =~ s/[^A-Za-z0-9._-]/-/g;
    return $host;
}

#-------------------------------------------------------------------------------

=head3 prepare_build_sources_dir

Descriptions: Create the staging directory of one build process, empty, and return it.

Arguments: the same as build_sources_dir.

Returns: the absolute path of the staging directory.

=cut

#-------------------------------------------------------------------------------
sub prepare_build_sources_dir {
    my $dir = build_sources_dir(@_);
    # A directory with this name belongs to a dead process that had the same pid.
    remove_tree($dir) if -e $dir;
    chmod 0755, make_path($dir), $dir;
    die "build_sources_dir: $dir was not created\n" unless -d $dir;
    return $dir;
}

#-------------------------------------------------------------------------------

=head3 share_build_sources_dir

Descriptions: Make a staging directory and its contents readable by every user,
              whatever the umask was when they were written.

Arguments:
  $dir - the directory from prepare_build_sources_dir

Returns: nothing.

=cut

#-------------------------------------------------------------------------------
# mock copies --sources into the chroot as chrootuid, not as the uid that staged them.
sub share_build_sources_dir {
    my ($dir) = @_;
    find({ no_chdir => 1, wanted => sub {
        return if -l $_;
        my $mode = (lstat $_)[2] & 07777;
        chmod $mode | (-d _ ? 0555 : 0444), $_;
    } }, $dir);
}

#-------------------------------------------------------------------------------

=head3 remove_build_sources_dir

Descriptions: Delete the staging directory of one build process.

Arguments: the same as build_sources_dir. The caller makes sure the process has exited.

Returns: true when the directory is gone.

=cut

#-------------------------------------------------------------------------------
sub remove_build_sources_dir {
    my $dir = build_sources_dir(@_);
    remove_tree($dir) if -e $dir;
    return !-e $dir;
}

#-------------------------------------------------------------------------------

=head3 sweep_build_sources_dirs

Descriptions: Delete the staging directories that processes on this host left behind
              when they were killed before their parent could delete them.

Arguments:
  $base  - the directory from build_sources_base
  $host  - the host name; defaults to this host
  $alive - a sub that takes a pid and returns true when that process exists;
           defaults to kill 0

Returns: the list of directories deleted.

=cut

#-------------------------------------------------------------------------------
sub sweep_build_sources_dirs {
    my ($base, $host, $alive) = @_;
    $host  = _sources_host($host);
    $alive //= \&_pid_alive;
    opendir(my $dh, $base) or return ();
    my @entries = readdir $dh;
    closedir $dh;

    my @removed;
    for my $entry (sort @entries) {
        # Another host's pids say nothing about this host's processes.
        my ($pid) = $entry =~ /^SOURCES\.\Q$host\E\.([0-9]+)$/ or next;
        next if $alive->($pid);
        remove_tree("$base/$entry");
        push @removed, "$base/$entry" unless -e "$base/$entry";
    }
    return @removed;
}

# EPERM means the process exists and belongs to another user. An unreaped zombie
# also answers here, and its parent deletes the directory when it reaps it.
sub _pid_alive {
    my ($pid) = @_;
    return 1 if kill 0, $pid;
    return $!{EPERM} ? 1 : 0;
}

1;

#-------------------------------------------------------------------------------

=head3 mock_config_text

    Descriptions: Render the per-package mock configuration from a target configuration.

    Arguments:
        $pkg    - the package being built, e.g. xCAT or perl-xCAT
        $target - the mock target, e.g. openeuler-24.03-ppc64le
        $base   - the text of /etc/mock/<target>.cfg
        $epoch  - SOURCE_DATE_EPOCH, passed into the chroot

    Returns: the text to write to /etc/mock/<pkg>-<target>.cfg

=cut

#-------------------------------------------------------------------------------
sub mock_config_text {
    my ($pkg, $target, $base, $epoch) = @_;
    my $chroot = "$pkg-$target";
    my $text = $base;
    $text =~ s/config_opts\['root'\]\s+=.*/config_opts['root'] = \"$chroot\"/;
    if ($pkg eq "perl-xCAT" && $target !~ /suse|sles|leap/i) {
        # perl-generators exports perl(xCAT::...) provides on RHEL/Fedora; it does not
        # exist on openSUSE/SLES (rpm there generates perl provides itself), so injecting
        # it into a SUSE chroot aborts chroot setup. Suppress it for SUSE targets.
        $text .= "config_opts['chroot_additional_packages'] = 'perl-generators'\n";
    }
    $text .= "config_opts['environment']['SOURCE_DATE_EPOCH'] = '$epoch'\n";
    # Avoid systemd-nspawn: it INTERMITTENTLY fails chroot setup with
    #   "Failed to determine whether the unified cgroups hierarchy is used: No medium found"
    # (ENOMEDIUM), which drops that package from the (still-signed) core -> an incomplete build
    # that only surfaces later as a confusing MN install failure. 'simple' isolation is a plain
    # chroot -- reliable for these RPM builds -- and sidesteps the nspawn cgroup race entirely.
    $text .= "config_opts['isolation'] = 'simple'\n";
    $text .= mock_gpgkey_override($target);
    return $text;
}

#-------------------------------------------------------------------------------

=head3 mock_gpgkey_override

    Descriptions: The mock configuration lines that replace a signing key the
                  host cannot import with a current copy of the same key.

    Arguments:
        $target - the mock target, e.g. opensuse-leap-16.0-x86_64

    Returns: the lines to append after the target configuration, or ''

=cut

#-------------------------------------------------------------------------------

# rpm-sequoia rejects the ALP-Main key in distribution-gpg-keys 1.123 and
# earlier: "No binding signature". dnf runs inside the chroot, so the
# replacement is a URL, not a host path.
my @MOCK_GPGKEY_OVERRIDES = (
    [ qr/^opensuse-leap-16\./,
      'file:///usr/share/distribution-gpg-keys/suse/RPM-GPG-KEY-SuSE-ALP-Main',
      'https://download.opensuse.org/distribution/leap/16.0/repo/oss/gpg-pubkey-09d9ea69-68595a8c.asc' ],
);

sub mock_gpgkey_override {
    my ($target) = @_;
    my $text = '';
    for my $o (@MOCK_GPGKEY_OVERRIDES) {
        my ($match, $old, $new) = @$o;
        next unless $target =~ $match;
        $text .= "config_opts['dnf.conf'] = config_opts['dnf.conf'].replace('$old', '$new')\n";
    }
    return $text;
}

#-------------------------------------------------------------------------------

=head3 mock_build_owner

    Descriptions: Report the uid and gid mock builds as, from mock's own
                  configuration loader. The loader resolves include() and
                  the assignments around it as a build does.

    Arguments:
        $chroot    - the name passed to mock -r
        $configdir - the mock configuration directory; mock's default when undef

    Returns: ($uid, $gid). With no chrootuid, $uid is the caller, as in mock:
             as root, the user that SUDO_UID, USERHELPER_UID or PKEXEC_UID
             names. $gid is undef when the loader reports none.

=cut

#-------------------------------------------------------------------------------
my $MOCK_OWNER_LOADER = <<'PYTHON';
import sys
import os
try:
    from mockbuild.config import MOCKCONFDIR, load_config
    from mockbuild.uid import setup_uid_manager
except ImportError:
    sys.exit('mock is not installed: cannot import mockbuild.config')
args = (sys.argv[2] or MOCKCONFDIR, sys.argv[1])
if os.geteuid() == 0:
    # As mock main(): load the configuration as the user that sudo names.
    opts = setup_uid_manager().run_in_subprocess_without_privileges(load_config, *args)
else:
    opts = load_config(*args)
print(opts['chrootuid'], opts.get('chrootgid', ''))
PYTHON

sub mock_build_owner {
    my ($chroot, $configdir) = @_;
    open my $pipe, '-|', 'python3', '-c', $MOCK_OWNER_LOADER, $chroot, $configdir // ''
        or die "Cannot run python3 to load the mock configuration $chroot: $!\n";
    my $out = do { local $/; <$pipe> } // '';
    close $pipe or die "mock cannot load the configuration $chroot\n";
    my ($uid, $gid) = $out =~ /\A(\d+) (\d*)\n\z/
        or die "mock gives no chrootuid for $chroot\n";
    return ($uid, length $gid ? $gid : undef);
}

#-------------------------------------------------------------------------------

=head3 prepare_mock_resultdirs

    Descriptions: Give the --resultdir directories, and the files a previous
                  build left in them, to the uid and gid mock builds as.
                  mock writes its logs and packages there as chrootuid. A
                  root build that stopped part way leaves root-owned 0644
                  files that a non-root build cannot append to or replace.

    Arguments:
        $chroot    - the name passed to mock -r
        $configdir - the mock configuration directory; mock's default when undef
        @dirs      - the result directories, created when missing

    Returns: nothing. Dies when a chown fails. The parent directories
             that this sub creates get mode 0755.

=cut

#-------------------------------------------------------------------------------
sub prepare_mock_resultdirs {
    my ($chroot, $configdir, @dirs) = @_;
    my ($uid, $gid) = mock_build_owner($chroot, $configdir);
    my %resultdir = map { $_ => 1 } @dirs;
    # make_path applies the umask, and mock must pass through the new parents.
    for my $parent (grep { !$resultdir{$_} } make_path(@dirs)) {
        chmod 0755, $parent or die "Cannot make $parent traversable: $!\n";
    }
    return if $uid == $>;
    $gid //= -1;
    for my $dir (@dirs) {
        opendir(my $dh, $dir) or die "Cannot read $dir: $!\n";
        my @files = grep { -f $_ && !-l $_ } map { "$dir/$_" } readdir $dh;
        closedir $dh;
        for my $path ($dir, @files) {
            chown($uid, $gid, $path) == 1
                or die "FATAL: cannot give $path to uid $uid: $!\n";
        }
        # mock writes the packages as chrootuid:chrootgid.
        chmod 0775, $dir;
    }
}


#-------------------------------------------------------------------------------

=head3 fips_policy_artifacts

    Descriptions: Report the runtime libraries that carry a generated copy of
                  the FIPS shell policy, relative to the repository root.

    Arguments: none.

    Returns: the list of relative paths, in generation order.

=cut

#-------------------------------------------------------------------------------
sub fips_policy_artifacts {
    return ('xCAT-genesis-scripts/usr/lib/xcat/fips.sh',
        'xCAT/postscripts/xcatlib.sh');
}

sub _fips_policy_options {
    return (label => 'FIPS', source => 'build-utils/fips-policy.sh',
        command => 'build-utils/sync-fips-policy', artifacts => [fips_policy_artifacts()]);
}

sub netboot_policy_artifacts {
    return map { "xCAT-server/share/xcat/netboot/$_" } qw(
        rh/compute.rhels7.ppc64.postinstall
        rh/compute.rhels7.x86_64.postinstall
        rh/compute.rhels8.ppc64le.postinstall
        rh/compute.rhels8.x86_64.postinstall
        rh/compute.rhels9.ppc64le.postinstall
        rh/compute.rhels9.x86_64.postinstall
        rh/compute.rhels10.aarch64.postinstall
        rh/compute.rhels10.ppc64le.postinstall
        rh/compute.rhels10.x86_64.postinstall
        rh/service.postinstall
        rocky/compute.rocky10.riscv64.postinstall
    );
}

sub sync_netboot_policy {
    my (%args) = @_;
    return sync_generated_policy(%args, label => 'netboot',
        source => 'build-utils/netboot-policy.sh', command => 'build-utils/sync-netboot-policy',
        artifacts => [netboot_policy_artifacts()]);
}

#-------------------------------------------------------------------------------

=head3 fips_policy_plan

    Descriptions: Read the canonical FIPS shell policy and each runtime
                  library, and report what generation would write. Reads
                  only; it writes nothing.

    Arguments:
        root - the repository root

    Returns: a hash reference.
             block     - the delimited policy block generation inserts
             artifacts - one hash reference per runtime library, in
                         generation order, with: relative, path, mode,
                         current, rendered and stale

             Dies when the policy is empty, does not end with a newline, or
             when a library is not a regular file or does not hold exactly
             one policy block.

=cut

#-------------------------------------------------------------------------------
sub fips_policy_plan {
    my (%args) = @_;
    my $root = $args{root} // die "fips_policy_plan needs a root\n";
    return generated_policy_plan(root => $root, _fips_policy_options());
}

=head3 generated_policy_plan

Read a canonical policy and plan replacements within marked artifact blocks.
Accepts root, source, label, command and an array reference of artifact paths.
All paths are relative to root. No files are written.

=cut

sub generated_policy_plan {
    my (%args) = @_;
    my $root = $args{root} // die "generated_policy_plan needs a root\n";
    my ($label, $source, $command, $paths) = @args{qw(label source command artifacts)};
    my $name = $args{block_name} // "$label policy";
    my $policy = read_binary("$root/$source");
    die "$name is empty\n" unless length $policy;
    die "$name must end with a newline\n" unless $policy =~ /\n\z/;
    my $begin = "# BEGIN generated $name: $command --write\n";
    my $end   = "# END generated $name\n";
    my $block = $begin . $policy . $end;

    my @artifacts;
    for my $relative (@$paths) {
        my $path = "$root/$relative";
        die "$relative must be a regular file\n" unless -f $path && !-l $path;
        my $current = read_binary($path);
        my $rendered = $current;
        my $count = $rendered =~ s/\Q$begin\E.*?\Q$end\E/$block/sg;
        die "$relative must contain one $name block\n"
            unless $count == 1
                && (() = $current =~ /\Q$begin\E/g) == 1
                && (() = $current =~ /\Q$end\E/g) == 1;
        push @artifacts, {
            relative => $relative,
            path     => $path,
            mode     => (stat($path))[2] & oct('0777'),
            current  => $current,
            rendered => $rendered,
            stale    => ($rendered eq $current ? 0 : 1),
        };
    }
    return {block => $block, artifacts => \@artifacts};
}

#-------------------------------------------------------------------------------

=head3 sync_fips_policy

    Descriptions: Compare each runtime library with the canonical FIPS shell
                  policy, and in write mode replace a stale block. Both
                  builders call this before they package xCAT or
                  xCAT-genesis-scripts, so a stale library never reaches a
                  package.

    Arguments:
        root - the repository root
        mode - 'check' to report only, 'write' to regenerate

    Returns: a hash reference.
             mode     - the mode that ran
             stale    - the relative paths that did not match the policy
             written  - the relative paths this call rewrote; empty in check
                        mode
             messages - one diagnostic per stale path in check mode; the
                        caller prints them

             Dies on every condition fips_policy_plan dies on. A stale path is
             a result, not a failure, so the caller decides what it means.

=cut

#-------------------------------------------------------------------------------
sub sync_fips_policy {
    my (%args) = @_;
    return sync_generated_policy(%args, _fips_policy_options());
}

#-------------------------------------------------------------------------------

=head3 bmc_field_artifacts

    Descriptions: Return the standalone scripts that carry the BMC field readers,
                  relative to the repository root, in generation order.

=cut

#-------------------------------------------------------------------------------
sub bmc_field_artifacts {
    return ('xCAT-genesis-scripts/usr/bin/bmcsetup', 'xCAT/postscripts/bmcsetup');
}

#-------------------------------------------------------------------------------

=head3 sync_bmc_fields

    Descriptions: Check or regenerate the embedded BMC field readers.

    Arguments: root - repository root; mode - 'check' (default) or 'write'.

    Returns: mode, stale, written and messages, as for sync_fips_policy.
             Invalid inputs die before writing either script. Check mode
             reports stale artifacts without changing them.

=cut

#-------------------------------------------------------------------------------
sub sync_bmc_fields {
    my (%args) = @_;
    die "sync_bmc_fields needs a root\n" unless defined $args{root};
    return sync_generated_policy(%args, block_name => 'BMC fields',
        source => 'build-utils/bmc-fields.sh', command => 'build-utils/sync-bmc-fields',
        artifacts => [bmc_field_artifacts()]);
}

=head3 sync_generated_policy

Check or regenerate marked policy blocks. Accepts generated_policy_plan arguments
and mode (check or write). Returns mode, stale, written and messages.

=cut

sub sync_generated_policy {
    my (%args) = @_;
    my $mode = $args{mode} // 'check';
    my $name = $args{block_name} // "$args{label} policy";
    die "$name mode must be check or write, not '$mode'\n"
        unless $mode eq 'check' || $mode eq 'write';
    my $plan = generated_policy_plan(%args);
    my (@stale, @written, @messages);
    for my $artifact (grep { $_->{stale} } @{$plan->{artifacts}}) {
        push @stale, $artifact->{relative};
        if ($mode eq 'check') {
            push @messages, "$artifact->{relative} is out of date;"
                . " run $args{command} --write";
            next;
        }
        # Rename over the artifact so readers never see a partial block.
        my ($fh, $temporary) = tempfile('.generated-policy-XXXXXX',
            DIR => dirname($artifact->{path}), UNLINK => 1);
        close $fh or die "close $temporary: $!\n";
        write_binary($temporary, $artifact->{rendered});
        chmod($artifact->{mode}, $temporary) or die "chmod $temporary: $!\n";
        rename($temporary, $artifact->{path})
            or die "replace $artifact->{path}: $!\n";
        push @written, $artifact->{relative};
    }
    return {mode => $mode, stale => \@stale, written => \@written,
        messages => \@messages};
}
