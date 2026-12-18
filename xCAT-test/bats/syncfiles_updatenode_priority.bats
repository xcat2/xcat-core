#!/usr/bin/env bats
# updatenode syncs the files from the management node and then runs syncfiles with UPDATENODE=1.
# syncfiles has nothing to do then, and that is not a warning.

bats_require_minimum_version 1.5.0

load 'helpers/shell_source'

setup()
{
    SCRIPT="$(require_repo_file 'xCAT/postscripts/syncfiles')"
    [ ! -d /.statelite ] || skip 'syncfiles stops earlier on a statelite node'
    export LOGGER_LOG="${BATS_TEST_TMPDIR}/logger.log"
    : >"$LOGGER_LOG"
    logger() { printf '%s\n' "$*" >>"$LOGGER_LOG"; }
    export -f logger
}

@test "syncfiles under updatenode exits 0 and logs at info" {
    UPDATENODE=1 run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    run grep -c -- '-p local4.info syncfiles: Did not sync any files' "$LOGGER_LOG"
    [ "$output" = 1 ]
}

@test "syncfiles under updatenode logs no warning or error" {
    UPDATENODE=1 run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    run grep -E -- '-p local4\.(warning|warn|err|error|crit|alert|emerg)( |$)' "$LOGGER_LOG"
    [ "$status" -eq 1 ]
}
