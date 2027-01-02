# Writes the synclist copy script of xCAT::RSYNC::remote_copy_command to a given path.
# Usage: render-rsync-script.pl <output> <rsync> <local|remote> <dest-dir> <source>...
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../../../perl-xCAT";
use File::Copy qw(move);

my ($output, $rsync, $mode, $dest, @sources) = @ARGV;
$mode =~ /\A(?:local|remote)\z/ or die "mode must be local or remote\n";
require xCAT::RSYNC;
$::__DCP_DELIM = 'Xcat,DELIMITER,Xcat';
my $host = "xcat-bats-rsync-$$";
my @cmd = xCAT::RSYNC->remote_copy_command({
        'dest-host' => $host, 'dest-user' => 'root', options => '',
        destDir_srcFile => { $dest => { same_dest_name => \@sources, diff_dest_name => {} } } },
    $rsync, $mode eq 'local' ? 1 : 0);
move($cmd[-1], $output) or die "cannot move $cmd[-1] to $output: $!\n";
