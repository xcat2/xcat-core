#!/usr/bin/env bats
#
# Drive with_attr.sh, which the negative Redfish cases use to put a wrong BMC password or
# address on a node for one command. gettab and chtab are fakes that keep the attribute in
# a file, so each test can make the save or the restore fail.

load 'helpers/shell_source'

setup()
{
    SCRIPT="$(require_repo_file 'xCAT-test/autotest/testcase/redfish/with_attr.sh')"
    export DB="${BATS_TEST_TMPDIR}/db"
    export CHTAB_LOG="${BATS_TEST_TMPDIR}/chtab.log"
    export TMPDIR="${BATS_TEST_TMPDIR}/tmp"
    mkdir -p "$TMPDIR" "${BATS_TEST_TMPDIR}/bin"
    printf 'secret\n' >"$DB"

    cat >"${BATS_TEST_TMPDIR}/bin/gettab" <<'EOF'
#!/bin/sh
[ -n "$FAIL_GETTAB" ] && exit 1
cat "$DB"
EOF
    # FAIL_CHTAB names the value that chtab refuses to write.
    cat >"${BATS_TEST_TMPDIR}/bin/chtab" <<'EOF'
#!/bin/sh
echo "$2" >>"$CHTAB_LOG"
[ -n "$FAIL_CHTAB" ] && [ "${2#*=}" = "$FAIL_CHTAB" ] && exit 1
printf '%s\n' "${2#*=}" >"$DB"
EOF
    chmod +x "${BATS_TEST_TMPDIR}/bin/gettab" "${BATS_TEST_TMPDIR}/bin/chtab"
    PATH="${BATS_TEST_TMPDIR}/bin:$PATH"
}

@test "the command runs with the new value and the old value comes back" {
    run "$SCRIPT" cn1 openbmc.password wrong sh -c 'cat "$DB"; exit 3'
    [ "$status" -eq 3 ]
    [ "$output" = "wrong" ]
    [ "$(cat "$DB")" = "secret" ]
    [ -z "$(ls -A "$TMPDIR")" ]
}

@test "the backup is private from the start under umask 022" {
    umask 022
    run "$SCRIPT" cn1 openbmc.password wrong sh -c 'stat -c %a "$TMPDIR"/with_attr.*'
    [ "$output" = "600" ]
}

@test "a failed save does not change the node" {
    FAIL_GETTAB=1 run "$SCRIPT" cn1 openbmc.password wrong true
    [ "$status" -ne 0 ]
    [[ "$output" == "with_attr: cannot save openbmc.password of cn1"* ]]
    [ "$(cat "$DB")" = "secret" ]
    [ ! -e "$CHTAB_LOG" ]
}

@test "a failed restore keeps the backup and fails" {
    FAIL_CHTAB=secret run "$SCRIPT" cn1 openbmc.password wrong true
    [ "$status" -ne 0 ]
    [[ "$output" == "with_attr: cannot restore openbmc.password of cn1"* ]]
    [ "$(cat "$TMPDIR"/with_attr.*)" = "secret" ]
}
