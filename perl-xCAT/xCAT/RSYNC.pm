#!/usr/bin/perl
# IBM(c) 2007 EPL license http://www.eclipse.org/legal/epl-v10.html

package xCAT::RSYNC;

# cannot use strict
use base xCAT::DSHRemoteShell;
use xCAT::TableUtils qw(get_site_attribute);

# Determine if OS is AIX or Linux
# Configure standard locations of commands based on OS

if ($^O eq 'aix')
{

    if (-e ("/usr/bin/rsync")) {
        our $RSYNC_CMD = '/usr/bin/rsync';
    } else {
        our $RSYNC_CMD = '/usr/local/bin/rsync';
    }
}

if ($^O eq 'linux')
{
    our $RSYNC_CMD = '/usr/bin/rsync';
}

#-----------------------------------------------------------------------

=head3
        remote_copy_command

        This routine constructs an rsync remote copy command using the
        given arguments

        Arguments:
        	$class - Calling module name (discarded)
        	$config - Reference to copy command configuration hash table
        	$exec_path - Path to rsync executable
        	$localhost - 1 indicates we are running on the Management Node

        Returns:
        	A command array for the rsync command with the appropriate
        	arguments as defined in the $config hash table

        Globals:
        	None

        Error:
        	None        	

        Example:
        	xCAT::RSYNC->remote_copy_command($config_hash, '/usr/bin/rsync');

        Comments:
        	$config hash table contents:
        	
        		$config{'dest-file'} - path to file on destination host
        		$config{'dest-host'} - destination hostname where file will be copied
        		$config{'dest-user'} - user ID of destination host
        		$config{'options'} - custom options string to include in scp command
        		$config{'preserve'} - configure the preserve attributes on scp command
        		$config{'recursive'} - configure the recursive option on scp command        	
        		$config{'src-file'} - path to file on source host
        		$config{'src-host'} - hostname where source file is located
        		$config{'src-user'} - user ID of source host

=cut

#-----------------------------------------------------------------------

=head3 synced_paths

    Descriptions:
        The paths on the destination that a synclist copy writes. rsync copies a
        source directory with a trailing slash as its entries, so the entries of
        that local directory name the paths.
    Arguments:
        $dest - the destDir_srcFile hash of remote_copy_command
    Returns:
        the sorted list of destination paths

=cut

#-----------------------------------------------------------------------
sub synced_paths
{
    my ($dest) = @_;
    my %paths;
    foreach my $dir (keys %{$dest}) {
        foreach my $src (@{ $dest->{$dir}{'same_dest_name'} || [] }) {
            if ($src =~ m{/$}) {
                opendir(my $dh, $src) or next;
                $paths{"$dir/$_"} = 1 foreach grep { $_ ne '.' && $_ ne '..' } readdir($dh);
                closedir($dh);
                next;
            }
            (my $base = $src) =~ s{.*/}{};
            $paths{"$dir/$base"} = 1 if length($base);
        }
        $paths{"$dir/$_"} = 1 foreach values %{ $dest->{$dir}{'diff_dest_name'} || {} };
    }
    return sort keys %paths;
}

#-----------------------------------------------------------------------

=head3 shell_quote

    Descriptions:
        A word that a POSIX shell reads back as the given string.
    Arguments:
        $str - the string
    Returns:
        the string in single quotes, each single quote written as '"'"'

=cut

#-----------------------------------------------------------------------
sub shell_quote
{
    my ($str) = @_;
    $str =~ s/'/'"'"'/g;
    return "'$str'";
}

#-----------------------------------------------------------------------

=head3 relabel_line

    Descriptions:
        A shell line that gives the synced paths the SELinux context of their location.
        rsync writes each file to a temporary name and renames it, so the file keeps the
        context of the temporary name. A synced /etc/resolv.conf is then etc_t, not
        net_conf_t, and NetworkManager cannot replace it. A node without SELinux or
        without restorecon skips it. Otherwise the line fails when restorecon fails.
    Arguments:
        $dest_user_host - [user@]host of the node, or undef for a copy on this host
        $sudo           - true when the copy runs rsync with sudo
        @paths          - the synced paths
    Returns:
        the command, without a newline, or an empty string when there is no path

=cut

#-----------------------------------------------------------------------
sub relabel_line
{
    my ($dest_user_host, $sudo, @paths) = @_;
    return '' unless @paths;
    my $prefix = $sudo ? 'sudo ' : '';
    my $cmd = "if command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled && command -v restorecon >/dev/null 2>&1; then "
      . "${prefix}restorecon -R " . join(' ', map { shell_quote($_) } @paths) . "; fi";

    # ssh joins its arguments into one command for the shell of the node, so the
    # command is quoted once for that shell and once for the local shell.
    return defined($dest_user_host)
      ? "/usr/bin/ssh $dest_user_host " . shell_quote($cmd) . " >/dev/null 2>&1"
      : $cmd;
}

#-----------------------------------------------------------------------

sub remote_copy_command
{
    my ($class, $config, $exec_path, $localhost) = @_;

    $exec_path || ($exec_path = $RSYNC_CMD);

    # see if we are using rsh or ssh on AIX
    my $usersh = 0;
    if ($^O eq 'aix')
    {
        my @useSSH = xCAT::TableUtils->get_site_attribute("useSSHonAIX");
        if (defined($useSSH[0])) {
            $useSSH[0] =~ tr/a-z/A-Z/;    # convert to upper
            if (($useSSH[0] eq "0") || ($useSSH[0] eq "NO"))
            {
                $usersh = 1;
            }
        }
    }


    my @command = ();
    my $rsyncfile;
    if ($$config{'destDir_srcFile'})
    {

        my $sync_opt;
        if ($^O eq 'aix')
        {
            if (-e ("/usr/bin/rsync")) {
                if (($usersh == 0) || ($localhost == 1)) { # using ssh, or local
                    if ($$config{'sudo'}) {
                        $sync_opt = '--rsync-path=sudo /usr/bin/rsync ';
                    } else {
                        $sync_opt = '--rsync-path /usr/bin/rsync ';
                    }
                } else {
                    $sync_opt = '--rsh /bin/rsh --rsync-path /usr/bin/rsync ';
                }
            } else {
                if (($usersh == 0) || ($localhost == 1)) { # using ssh, or local
                    if ($$config{'sudo'}) {
                        $sync_opt = '--rsync-path=sudo /usr/local/bin/rsync  ';
                    } else {
                        $sync_opt = '--rsync-path=/usr/local/bin/rsync ';
                    }
                } else {
                    $sync_opt = '--rsh /bin/rsh --rsync-path /usr/local/bin/rsync ';
                }
            }
        }
        else                                               #linux
        {
            if ($$config{'sudo'}) {
                $sync_opt = '--rsync-path=\'sudo /usr/bin/rsync\' ';
            } else {
                $sync_opt = '--rsync-path /usr/bin/rsync ';
            }
        }

        # if only syncing the service node or
        # (no postscripts and no append lines)  then do not
        # get update file notification
        if (($::SYNCSN == 1) || ((!(@::postscripts)) && (!(@::appendlines)) && (!(@::mergelines)))) {
            $sync_opt .= '-Lprogtz ';
        } else {
            $sync_opt .= '-Liprogtz --out-format=%f%L ';  # add notify of update
        }
        $sync_opt .= $$config{'options'};
        if ($::SYNCSN == 1)
        {                                                 # syncing service node
            $rsyncfile = "/tmp/rsync_$$config{'dest-host'}";
            $rsyncfile .= "_s";
        }
        else
        {
            $rsyncfile = "/tmp/rsync_$$config{'dest-host'}";
        }
        open RSCYCCMDFILE, "> $rsyncfile"
          or die "Can not open file $rsyncfile";
        my $dest_dir_list = join ' ', keys %{ $$config{'destDir_srcFile'} };
        my $dest_user_host = $$config{'dest-host'};
        if (getpwnam($$config{'dest-user'}))
        {
            $dest_user_host =
              "$$config{'dest-user'}@" . "$$config{'dest-host'}";
        }
        if ($$config{'trace'}) {
            print RSCYCCMDFILE "#!/bin/sh -x\n";
        } else {
            print RSCYCCMDFILE "#!/bin/sh\n";
        }
        if ($localhost == 1) {    # running to the MN from the MN
            print RSCYCCMDFILE
              "/bin/mkdir -p $dest_dir_list\n";
        } else {                  #  running to another node
            if ($usersh == 0) {    # using ssh
                print RSCYCCMDFILE
"/usr/bin/ssh  $dest_user_host '/bin/mkdir -p $dest_dir_list'\n";
            } else {
                print RSCYCCMDFILE
"/usr/bin/rsh  $dest_user_host '/bin/mkdir -p $dest_dir_list'\n";
            }
        }
        foreach my $dest_dir (keys %{ $$config{'destDir_srcFile'} })
        {
            my @src_file =
              @{ $$config{'destDir_srcFile'}{$dest_dir}{'same_dest_name'} };

            my $src_file_list = join ' ', @src_file;
            if ($src_file_list)
            {
                if ($localhost == 1) {    # running local ( on MN)
                    print RSCYCCMDFILE
                      "$exec_path $sync_opt $src_file_list $dest_dir\n";
                } else {                  # running to another node
                    print RSCYCCMDFILE
"$exec_path $sync_opt $src_file_list $dest_user_host:$dest_dir\n";
                }
            }
            my %diff_dest_hash =
              %{ $$config{'destDir_srcFile'}{$dest_dir}{'diff_dest_name'} };
            foreach my $src_file_diff_dest (keys %diff_dest_hash)
            {

                my $diff_basename = $diff_dest_hash{$src_file_diff_dest};

                # if  localhost do not put in hostname:
                if ($localhost == 1) {   # running to the MN from the MN (local)
                    print RSCYCCMDFILE
"$exec_path $sync_opt $src_file_diff_dest $dest_dir/$diff_basename\n";
                } else {                 # running remote
                    print RSCYCCMDFILE
"$exec_path $sync_opt $src_file_diff_dest $dest_user_host:$dest_dir/$diff_basename\n";
                }
            }

        }

        # The script exits with the status of the last copy, or 1 when only the relabel fails.
        if ($^O ne 'aix' && $usersh == 0) {
            print RSCYCCMDFILE "copy_status=\$?\n";
            my $relabel = relabel_line(($localhost == 1 ? undef : $dest_user_host), $$config{'sudo'},
                synced_paths($$config{'destDir_srcFile'}));
            print RSCYCCMDFILE "$relabel || { [ \"\$copy_status\" -ne 0 ] || copy_status=1; }\n" if $relabel;
            print RSCYCCMDFILE "exit \"\$copy_status\"\n";
        }

        #print RSCYCCMDFILE "/bin/rm -f $rsyncfile\n";
        close RSCYCCMDFILE;
        chmod 0755, $rsyncfile;
        @command = ('/bin/sh', '-c', $rsyncfile);

    }
    else
    {
        my @src_files = ();
        my @dest_file = ();

        my @src_file_list = split $::__DCP_DELIM, $$config{'src-file'};

        foreach $src_file (@src_file_list)
        {
            my @src_path = ();
            $$config{'src-user'} && push @src_path, "$$config{'src-user'}@";
            $$config{'src-host'} && push @src_path, "$$config{'src-host'}:";
            $$config{'src-file'} && push @src_path, $src_file;
            push @src_files, (join '', @src_path);
        }

        $$config{'dest-user'} && push @dest_file, "$$config{'dest-user'}@";
        $$config{'dest-host'} && push @dest_file, "$$config{'dest-host'}:";
        $$config{'dest-file'} && push @dest_file, $$config{'dest-file'};

        push @command, $exec_path;
        if ($usersh == 1) {    # using rsh
            push @command, "--rsh";
            push @command, "/bin/rsh";
        }
        $$config{'preserve'} && push @command, ('-p', '-t');
        $$config{'recursive'} && push @command, '-r';

        if ($$config{'options'})
        {
            my @options = split ' ', $$config{'options'};
            push @command, @options;
        }

        push @command, @src_files;
        push @command, (join '', @dest_file);

    }

    return @command;
}

1;
