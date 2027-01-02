#!/bin/sh
#
# rootimg_backup.sh save|saved|built|isbuilt|restore <image directory>
#
# save     Move <image directory>/rootimg into a new backup directory.
# saved    Exit 0 only when the last save succeeded and is not restored yet.
# built    Record that the new rootimg is built and packed.
# isbuilt  Exit 0 only when built is recorded for the last save.
# restore  Put back the rootimg that the last successful save moved.
#
# xcattest runs every cmd: line of a case, also after a check fails. A case
# therefore runs each command that changes the rootimg as "saved <dir> && ...".
#
# <image directory>/rootimg.xcattest names the backup directory and its state,
# "pending", "saved" or "built". The file is written before the move, so a run that
# stops at any point leaves the original rootimg where the next save finds it.

set -u

if [ $# -ne 2 ]; then
    echo "usage: rootimg_backup.sh save|saved|built|isbuilt|restore <image directory>" >&2
    exit 2
fi

action=$1
dir=$2
marker=$dir/rootimg.xcattest

fail()
{
    echo "rootimg_backup: $*"
    exit 1
}

set_state()
{
    printf '%s %s\n' "$1" "$2" >"$marker.tmp" && mv -f "$marker.tmp" "$marker"
}

# Put back the rootimg that the backup named by the marker holds.
put_back()
{
    read -r backup state <"$marker" || fail "cannot read $marker"
    if [ -d "$backup/rootimg" ]; then
        rm -rf "$dir/rootimg" || fail "cannot remove $dir/rootimg, the original is in $backup/rootimg"
        mv "$backup/rootimg" "$dir/rootimg" || fail "cannot restore $dir/rootimg, the original is in $backup/rootimg"
    fi
    rm -rf "$backup" && rm -f "$marker"
}

case $action in
save)
    # A marker here comes from a run that stopped before its restore.
    if [ -e "$marker" ]; then
        read -r backup state <"$marker" || fail "cannot read $marker"
        set_state "$backup" pending || fail "cannot write $marker"
        put_back
    fi
    backup=$(mktemp -d "$dir/rootimg.xcattest.XXXXXX") || fail "cannot create a backup directory in $dir"
    set_state "$backup" pending || fail "cannot write $marker"
    if [ -e "$dir/rootimg" ]; then
        mv "$dir/rootimg" "$backup/rootimg" || fail "cannot move $dir/rootimg to $backup"
    fi
    set_state "$backup" saved || fail "cannot write $marker"
    ;;
saved)
    [ -r "$marker" ] || exit 1
    read -r backup state <"$marker"
    [ "$state" = saved ]
    ;;
built)
    [ -r "$marker" ] || fail "no backup from this run in $dir"
    read -r backup state <"$marker"
    [ "$state" = saved ] || fail "the save of this run failed, $dir/rootimg is not changed"
    set_state "$backup" built || fail "cannot write $marker"
    ;;
isbuilt)
    [ -r "$marker" ] || exit 1
    read -r backup state <"$marker"
    [ "$state" = built ]
    ;;
restore)
    [ -r "$marker" ] || fail "no backup from this run in $dir"
    read -r backup state <"$marker"
    case $state in
    saved | built) ;;
    *) fail "the save of this run failed, $dir/rootimg is not changed" ;;
    esac
    put_back
    ;;
*)
    echo "usage: rootimg_backup.sh save|saved|built|isbuilt|restore <image directory>" >&2
    exit 2
    ;;
esac
