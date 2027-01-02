#!/usr/bin/env perl
# On ppc64le, the kernel-install hook 99-grub-mkconfig.install runs grub2-mkconfig when genimage
# installs the kernel into the image root. Its os-prober step maps every partition of the
# management node with device-mapper, and the management node kernel logs "Device lookup failed
# (-EBUSY)" for each mounted one. A diskless image boots from the loader on the management node and
# never reads its own grub.cfg.
use strict;
use warnings;
use FindBin;
use File::Path qw(make_path);
use File::Slurper qw(read_text write_text);
use File::Temp qw(tempdir);
use lib "$FindBin::Bin/../../perl-xCAT";
use lib "$FindBin::Bin/../../xCAT-server/lib/perl";
use lib "$FindBin::Bin/../../xCAT-server/share/xcat/netboot/imgutils";
use Test::More;
use imgutils;

sub grub_defaults { my ($r) = @_; my $f = "$r/etc/default/grub"; return -e $f ? read_text($f) : q{}; }
sub root { my $r = tempdir(CLEANUP => 1) . '/rootimg'; make_path("$r/etc"); return $r; }

{
    my $r = root();
    imgutils::disable_grub_os_prober($r);
    like(grub_defaults($r), qr/^GRUB_DISABLE_OS_PROBER=true$/m, 'a new image root gets GRUB_DISABLE_OS_PROBER=true');
}

{
    my $r = root();
    make_path("$r/etc/default");
    write_text("$r/etc/default/grub", "GRUB_TIMEOUT=5\nGRUB_ENABLE_BLSCFG=true\n");
    imgutils::disable_grub_os_prober($r);
    my $t = grub_defaults($r);
    like($t, qr/^GRUB_DISABLE_OS_PROBER=true$/m, 'an existing defaults file gets the setting');
    like($t, qr/^GRUB_TIMEOUT=5\nGRUB_ENABLE_BLSCFG=true\n/, 'and keeps its own settings');
}

{
    my $r = root();
    make_path("$r/etc/default");
    write_text("$r/etc/default/grub", "GRUB_DISABLE_OS_PROBER=true\n");
    imgutils::disable_grub_os_prober($r);
    imgutils::disable_grub_os_prober($r);
    is(grub_defaults($r), "GRUB_DISABLE_OS_PROBER=true\n", 'a second genimage run writes nothing again');
}

{
    my $r = root();
    make_path("$r/etc/default");
    write_text("$r/etc/default/grub", "GRUB_DISABLE_OS_PROBER=false\n");
    imgutils::disable_grub_os_prober($r);
    my @v = grub_defaults($r) =~ /^GRUB_DISABLE_OS_PROBER=(\S+)$/mg;
    is($v[-1], 'true', 'the last value is true, so the shell that sources the file reads true');
}

done_testing();
