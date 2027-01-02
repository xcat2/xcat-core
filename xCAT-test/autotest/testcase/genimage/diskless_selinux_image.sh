#!/bin/sh
#
# diskless_selinux_image.sh build <image directory> <osimage>
# diskless_selinux_image.sh provision <image directory> <osimage> <node> <mgt>
# diskless_selinux_image.sh cleanup <image directory> <osimage>
#
# build      Save the rootimg, then genimage, add a file with a user attribute
#            and packimage. Each step runs only after the previous one succeeded.
# provision  Replace the VM and install the node, only after a complete build.
# cleanup    Restore the saved rootimg, and packimage it only after the restore.
#
# xcattest runs every cmd: line of a case, also after a check fails. The steps
# that depend on each other are therefore in one command.

set -u

here=$(cd "$(dirname "$0")" && pwd)
backup=$here/rootimg_backup.sh

fail()
{
    echo "diskless_selinux_image: $*"
    exit 1
}

usage()
{
    echo "usage: diskless_selinux_image.sh build|cleanup <image directory> <osimage>" >&2
    echo "       diskless_selinux_image.sh provision <image directory> <osimage> <node> <mgt>" >&2
    exit 2
}

[ $# -ge 3 ] || usage
action=$1
dir=$2
osimage=$3
file=$dir/rootimg/usr/bin/xcattest-xattr

case $action in
build)
    [ $# -eq 3 ] || usage
    "$backup" save "$dir" || fail "the save failed, $dir/rootimg is not changed"
    genimage "$osimage" || fail "genimage $osimage failed"
    cp "$dir/rootimg/usr/bin/true" "$file" || fail "cannot create $file"
    setfattr -n user.xcattest -v tarvalue "$file" || fail "cannot set user.xcattest on $file"
    packimage "$osimage" || fail "packimage $osimage failed"
    "$backup" built "$dir"
    ;;
provision)
    [ $# -eq 5 ] || usage
    node=$4
    mgt=$5
    "$backup" isbuilt "$dir" || fail "$osimage is not built, $node is not changed"
    if [ "$mgt" = kvm ]; then
        rpower "$node" off
        rmvm "$node" -f -p
        mkvm "$node" -s 30G -f || fail "mkvm $node failed"
    fi
    "$here/../commoncmd/retry_install.sh" "$node" "$osimage"
    ;;
cleanup)
    [ $# -eq 3 ] || usage
    "$backup" restore "$dir" || fail "the restore failed, $osimage is not packed again"
    packimage "$osimage"
    ;;
*)
    usage
    ;;
esac
