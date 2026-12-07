#!/usr/bin/env perl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/../../build-utils/lib";
use File::Path qw(make_path);
use File::Slurper qw(read_binary write_binary);
use File::Temp qw(tempdir);
use Test::More;
use XCAT::BuildUtils qw(XCAT_PROBE_HELPERS);
use XCAT::Test::File qw(repo_path);
use XCAT::Test::Process qw(run_command);

my $root = tempdir(CLEANUP => 1);
make_path("$root/checkout/xCAT-probe", "$root/checkout/perl-xCAT/xCAT");
write_binary("$root/checkout/xCAT-probe/xcatprobe", "#!/usr/bin/perl\n");
write_binary("$root/checkout/perl-xCAT/xCAT/$_", "1;\n") for XCAT_PROBE_HELPERS;

my $child = <<'PERL';
use strict;
use warnings;
use XCAT::BuildUtils qw(stage_xcat_probe_sources);
my ($checkout, $sources, $failure) = @ARGV;
my $sh = \&XCAT::BuildUtils::sh;
no warnings 'redefine';
local *XCAT::BuildUtils::sh = sub {
    return 37 if $failure eq 'create' && $_[0] =~ /^tar /;
    return $sh->(@_);
};
stage_xcat_probe_sources($checkout, $sources, '9.9.9', 1600000000);
PERL

for my $failure (qw(create rename)) {
    my $sources = "$root/$failure";
    make_path($sources);
    my $archive = "$sources/xCAT-probe-9.9.9.tar.gz";
    if ($failure eq 'rename') {
        make_path($archive);
        write_binary("$archive/sentinel", 'existing directory');
    } else {
        write_binary($archive, 'previous archive');
    }
    my ($status, $output) = run_command($^X, '-I', repo_path('build-utils/lib'),
        '-e', $child, "$root/checkout", $sources, $failure);
    isnt($status, 0, "$failure failure reaches the child exit status");
    my $diagnostic = $failure eq 'create' ? 'Error creating' : 'Unable to publish';
    like($output, qr/\Q$diagnostic $archive\E/, "$failure reports the publication target");
    is(scalar read_binary($failure eq 'create' ? $archive : "$archive/sentinel"),
        $failure eq 'create' ? 'previous archive' : 'existing directory',
        "$failure preserves the previous destination");
    is_deeply([glob("$sources/.xCAT-probe-*")], [], "$failure leaves no temporary archive after exit");
}

done_testing();
