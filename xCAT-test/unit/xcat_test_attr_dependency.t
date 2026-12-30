#!/usr/bin/env perl
# The genimage cases set and read user extended attributes on the management node with setfattr
# and getfattr. The attr package ships both, and an Ubuntu cloud image does not install it, so
# both packagings of xCAT-test must require it.
use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use XCAT::Test::File qw(slurp_repo_file);

my $control = slurp_repo_file('xCAT-test/debian/control');
my ($stanza) = $control =~ /^Package:\s*xcat-test\s*$(.*?)(?:^Package:|\z)/ms;
ok(defined $stanza, 'the xcat-test binary stanza is found') or die "no xcat-test stanza\n";
my ($depends) = $stanza =~ /^Depends:\s*(.*)$/m;
my @depends = map { s/^\s+|\s+$//gr } split /,/, $depends // '';
ok((grep { /^attr(?:\s|$)/ } @depends), 'attr is a Depends of xcat-test');

my $spec = slurp_repo_file('xCAT-test/xCAT-test.spec');
like($spec, qr/^Requires:[^\n]*\battr\b/m, 'the RPM of xCAT-test requires attr');

done_testing();
