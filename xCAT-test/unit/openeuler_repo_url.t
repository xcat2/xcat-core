#!/usr/bin/env perl
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/../../build-utils/lib";
use File::Slurper qw(read_text);
use Test::More;
use XCAT::BuildUtils qw(openeuler_repo_url xcat_release_repo_text);

my $root = 'https://xcat.org/files/xcat/repos/openeuler';
my %dir = (
    'devel xcat-core'  => 'devel/core-snap',
    'devel xcat-dep'   => 'devel/xcat-dep',
    'latest xcat-core' => 'latest/xcat-core',
    'latest xcat-dep'  => 'latest/xcat-dep',
);
for my $target ('openeuler-24.03sp4-x86_64', 'openeuler-22.03sp4-ppc64le', 'openeuler-24.03-x86_64') {
    my ($rel, $arch) = $target =~ /\Aopeneuler-(.+)-([^-]+)\z/;
    for my $key (sort keys %dir) {
        my ($channel, $repo) = split / /, $key;
        is(openeuler_repo_url($channel, $repo, $target), "$root/$dir{$key}/openeuler$rel/$arch",
            "$target $channel $repo is under repos/openeuler");
    }
}
is(openeuler_repo_url('latest', 'xcat-core', 'alma+epel-10-x86_64'), undef, 'an EL target has no openEuler address');
eval { openeuler_repo_url('stable', 'xcat-core', 'openeuler-24.03-x86_64') };
like($@, qr/Unknown repository channel 'stable'/, 'an unknown channel is rejected');
eval { openeuler_repo_url('latest', 'xcat-genesis', 'openeuler-24.03-x86_64') };
like($@, qr/Unknown repository 'xcat-genesis'/, 'an unknown repository is rejected');

my $release = "$FindBin::Bin/../../xCAT-release";
for my $repo (qw(xcat-core xcat-dep)) {
    my $source = read_text("$release/$repo.repo");
    my $text = xcat_release_repo_text($source, $repo, 'openeuler-24.03sp4-x86_64');
    my @baseurls = $text =~ /^baseurl=(.*)$/mg;
    is_deeply(\@baseurls, ["$root/latest/$repo/openeuler24.03sp4/x86_64"],
        "xCAT-release $repo.repo points at the latest openEuler channel");
    (my $rest = $text) =~ s/^baseurl=.*\n//m;
    (my $orig = $source) =~ s/^baseurl=.*\n//m;
    is($rest, $orig, "xCAT-release $repo.repo keeps every other line");
    eval { xcat_release_repo_text("$source$source", $repo, 'openeuler-24.03sp4-x86_64') };
    like($@, qr/Expected one bootstrap baseurl in \Q$repo\E\.repo/, "two $repo baseurl lines are rejected");
}
eval { xcat_release_repo_text(read_text("$release/xcat-core.repo"), 'xcat-core', 'alma+epel-10-x86_64') };
like($@, qr/Not an openEuler build target/, 'an EL target is rejected');

done_testing();
