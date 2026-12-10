#!/bin/bash
# Usage: copycds_once.sh <os> <iso>
#
# Copy the install media of <os> from <iso>, and skip the copy when the media is already there.
# copycds -w skips it on the anaconda and sles importers. The Ubuntu/Debian importer rejects -w:
# it prints an info message and returns before it copies anything, with rc 0.
os=$1
iso=$2
if [[ $os =~ ^(ubuntu|debian) ]]; then
    exec copycds "$iso"
fi
exec copycds -w "$iso"
