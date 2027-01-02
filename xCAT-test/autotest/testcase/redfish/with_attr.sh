#!/bin/sh
#
# with_attr.sh <node> <table.column> <value> <command> [<arg>...]
#
# Set one table attribute of a node, run a command, then restore the old value.
# The exit status is the status of the command. Output that starts with
# "with_attr:" means that the node was not changed or was not restored.
#
# xcattest runs every cmd: line of a case, also after a check fails, so the save,
# the change and the restore must be one command.
#
# The attribute can be a password. mktemp creates the backup with mode 0600.

if [ $# -lt 4 ]; then
    echo "usage: with_attr.sh <node> <table.column> <value> <command> [<arg>...]" >&2
    exit 2
fi

node=$1
attr=$2
value=$3
shift 3

backup=$(mktemp "${TMPDIR:-/tmp}/with_attr.XXXXXXXX") || {
    echo "with_attr: cannot create a backup file, $node is not changed"
    exit 2
}

if ! gettab "node=$node" "$attr" >"$backup"; then
    echo "with_attr: cannot save $attr of $node, $node is not changed"
    rm -f "$backup"
    exit 2
fi

if chtab "node=$node" "$attr=$value"; then
    "$@"
    rc=$?
else
    echo "with_attr: cannot set $attr of $node"
    rc=2
fi

saved=$(cat "$backup")
if ! chtab "node=$node" "$attr=$saved"; then
    echo "with_attr: cannot restore $attr of $node, the old value is in $backup"
    exit 2
fi
rm -f "$backup"
exit $rc
