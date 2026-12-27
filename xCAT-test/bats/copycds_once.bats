#!/usr/bin/env bats
#
# Drive copycds_once.sh, which the flat installation cases use to copy the install media. It must
# pass -w only to an importer that supports it. copycds is stubbed to record its arguments.

load 'helpers/shell_source'

setup()
{
    SCRIPT="$(require_repo_file 'xCAT-test/autotest/testcase/commoncmd/copycds_once.sh')"
    BIN="${BATS_TEST_TMPDIR}/bin"
    mkdir -p "$BIN"
    printf '#!/bin/sh\necho "copycds $*"\n' >"$BIN/copycds"
    chmod +x "$BIN/copycds"
    PATH="$BIN:$PATH"
}

@test "Ubuntu media is copied without -w" {
    run "$SCRIPT" ubuntu24.04.2 /iso/ubuntu.iso
    [ "$status" -eq 0 ]
    [ "$output" = "copycds /iso/ubuntu.iso" ]
}

@test "Debian media is copied without -w" {
    run "$SCRIPT" debian12.11 /iso/debian.iso
    [ "$status" -eq 0 ]
    [ "$output" = "copycds /iso/debian.iso" ]
}

@test "EL media is copied with -w" {
    run "$SCRIPT" rhels9.6 /iso/rhel.iso
    [ "$status" -eq 0 ]
    [ "$output" = "copycds -w /iso/rhel.iso" ]
}

@test "SLES media is copied with -w" {
    run "$SCRIPT" sles15.6 /iso/sles.iso
    [ "$status" -eq 0 ]
    [ "$output" = "copycds -w /iso/sles.iso" ]
}

@test "the copycds exit status reaches the case" {
    printf '#!/bin/sh\nexit 3\n' >"$BIN/copycds"
    run "$SCRIPT" alma10.0 /iso/alma.iso
    [ "$status" -eq 3 ]
}
