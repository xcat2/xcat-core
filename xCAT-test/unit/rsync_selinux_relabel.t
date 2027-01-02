#!/usr/bin/env perl
# updatenode -F copies a synclist with rsync, which writes each file to a temporary name and then
# renames it. On an SELinux node the file keeps the context of the temporary name: a synced
# /etc/resolv.conf is etc_t instead of net_conf_t, and NetworkManager then fails every DNS commit
# with "g_rename() failed: Permission denied". The synclist script must restore the context of
# each path it writes.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../../perl-xCAT", "$FindBin::Bin/../../xCAT-server/lib/perl";
use File::Slurper qw(read_text);
use File::Temp qw(tempdir);
use Test::More;
use Text::ParseWords qw(shellwords);

require "$FindBin::Bin/../../perl-xCAT/xCAT/RSYNC.pm";
$::__DCP_DELIM = 'Xcat,DELIMITER,Xcat' unless defined($::__DCP_DELIM);

my %dest = (
    '/etc' => { same_dest_name => ['/etc/resolv.conf', '/etc/hosts'], diff_dest_name => {} },
    '/opt/app' => { same_dest_name => [], diff_dest_name => { '/tmp/x.conf' => 'app.conf' } },
);
is_deeply([ xCAT::RSYNC::synced_paths(\%dest) ],
    [ '/etc/hosts', '/etc/resolv.conf', '/opt/app/app.conf' ],
    'synced_paths names each destination path, renamed ones by their new name');

# rsync copies a source directory named without a trailing slash as a directory, and with one it
# copies the entries of that directory straight into the destination.
my $src = tempdir(CLEANUP => 1);
mkdir "$src/conf" or die "cannot create $src/conf: $!";
for my $entry ('resolv.conf', '.hidden') {
    open(my $fh, '>', "$src/conf/$entry") or die "cannot write $src/conf/$entry: $!";
    close($fh);
}
mkdir "$src/conf/sub" or die "cannot create $src/conf/sub: $!";
is_deeply([ xCAT::RSYNC::synced_paths({ '/tmp/dir' => { same_dest_name => ["$src/conf"] } }) ],
    ['/tmp/dir/conf'], 'a directory without a trailing slash lands as one directory');
is_deeply([ xCAT::RSYNC::synced_paths({ '/tmp/slash' => { same_dest_name => ["$src/conf/"] } }) ],
    [ '/tmp/slash/.hidden', '/tmp/slash/resolv.conf', '/tmp/slash/sub' ],
    'a directory with a trailing slash lands as its entries, not as the directory');

# The local shell reads the ssh command words, and the shell of the node reads the command that
# ssh sends. A path must come out of both as one word, whatever it contains.
my $odd = "/etc/O'Brien \$HOME \"x\".txt";
my @ssh = shellwords(xCAT::RSYNC::relabel_line('root@node1', 0, $odd, '/etc/hosts'));
is_deeply([ @ssh[ 0, 1 ] ], [ '/usr/bin/ssh', 'root@node1' ], 'a copy to a node restores the contexts on that node');
my @words = shellwords($ssh[2] // '');
ok((grep { $_ eq $odd } @words), 'the node reads a path with quotes and a dollar sign as one word');
my @here = shellwords(xCAT::RSYNC::relabel_line(undef, 0, $odd, '/etc/hosts'));
ok((grep { $_ eq $odd } @here), 'the local shell reads the same path as one word');
my $remote = xCAT::RSYNC::relabel_line('root@node1', 0, '/etc/hosts');
ok((grep { $_ eq 'selinuxenabled' } shellwords((shellwords($remote))[2])), 'a node without SELinux skips it');
unlike($remote, qr{copy_status}, 'the relabel never sets the copy status');
like(xCAT::RSYNC::relabel_line('node1', 1, '/etc/hosts'), qr{sudo restorecon}, 'a sudo copy relabels with sudo');
unlike(xCAT::RSYNC::relabel_line(undef, 0, '/etc/hosts'), qr{ssh}, 'a copy on this host relabels here');
is(xCAT::RSYNC::relabel_line('node1', 0), '', 'no path, no line');

# The script that remote_copy_command writes for a synclist runs the relabel after the copies and
# before it exits with the copy status.
my $target = "xcat-rsync-relabel-$$";
my $script = "/tmp/rsync_$target";
END { unlink $script if defined $script; }
my @cmd = xCAT::RSYNC->remote_copy_command({
    'dest-host' => $target, 'dest-user' => 'root', options => '',
    destDir_srcFile => { '/etc' => { same_dest_name => ['/etc/resolv.conf'], diff_dest_name => {} } } },
    '/usr/bin/rsync', 0);
is($cmd[-1], $script, 'the synclist copy runs a generated script');
my $text = read_text($script);
my ($copy, $relabel, $exit) = map { my $i = index($text, $_); $i } ('/usr/bin/rsync ', 'restorecon -R', 'exit "$copy_status"');
cmp_ok($copy, '>=', 0, 'the script copies the file');
cmp_ok($relabel, '>', $copy, 'the script restores the context after the copy');
cmp_ok($exit, '>', $relabel, 'and exits with the copy status after that');
my ($line) = grep { /restorecon/ } split /\n/, $text;
my @relabel = shellwords($line);
is($relabel[0], '/usr/bin/ssh', 'on the destination node');
like($relabel[1], qr{\Q$target\E\z}, 'named by its host');

done_testing();
