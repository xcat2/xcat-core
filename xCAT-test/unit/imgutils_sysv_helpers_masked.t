#!/usr/bin/env perl
# genimage puts the statelite and localdisk scripts in /etc/init.d of every diskless image. The
# xCAT dracut module runs them by path before switch_root. In the booted node, systemd-sysv-generator
# finds them and logs three warnings each at every boot (systemd 256 and later), unless a native
# unit of the same name exists.
use strict;
use warnings;
use FindBin;
use File::Path qw(make_path);
use File::Slurper qw(write_text);
use File::Temp qw(tempdir);
use lib "$FindBin::Bin/../../perl-xCAT";
use lib "$FindBin::Bin/../../xCAT-server/lib/perl";
use lib "$FindBin::Bin/../../xCAT-server/share/xcat/netboot/imgutils";
use Test::More;
use imgutils;

sub image_root {
    my (@dirs) = @_;
    my $root = tempdir(CLEANUP => 1) . '/rootimg';
    make_path(map { "$root/$_" } 'etc/init.d', @dirs);
    write_text("$root/etc/init.d/$_", "#!/bin/bash\n") for qw(statelite localdisk);
    return $root;
}

{
    my $root = image_root('usr/lib/systemd/system');
    imgutils::mask_sysv_helpers($root, qw(statelite localdisk));
    for my $name (qw(statelite localdisk)) {
        is(readlink("$root/etc/systemd/system/$name.service"), '/dev/null',
            "a systemd image masks $name.service");
        ok(-e "$root/etc/init.d/$name", "the $name script stays for the dracut module");
    }
}

{
    # A second genimage run on the same root finds the links already there.
    my $root = image_root('usr/lib/systemd/system', 'etc/systemd/system');
    symlink('/dev/null', "$root/etc/systemd/system/localdisk.service") or die "symlink: $!";
    imgutils::mask_sysv_helpers($root, qw(statelite localdisk));
    is(readlink("$root/etc/systemd/system/localdisk.service"), '/dev/null', 'a second run keeps the mask');
    is(readlink("$root/etc/systemd/system/statelite.service"), '/dev/null', 'and adds the missing one');
}

{
    # An image without systemd has no sysv generator, and nothing to mask.
    my $root = image_root();
    imgutils::mask_sysv_helpers($root, qw(statelite localdisk));
    ok(!-e "$root/etc/systemd", 'an image without systemd gets no /etc/systemd');
}

{
    # A unit file that the image already ships is not replaced.
    my $root = image_root('lib/systemd/system', 'etc/systemd/system');
    write_text("$root/etc/systemd/system/statelite.service", "[Unit]\n");
    imgutils::mask_sysv_helpers($root, qw(statelite));
    ok(!-l "$root/etc/systemd/system/statelite.service", 'an existing unit file is kept');
}

done_testing();
