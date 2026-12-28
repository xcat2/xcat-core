#!/usr/bin/env bats
#
# Drive rootimg_backup.sh, which the SELinux genimage cases use to keep the rootimg of the
# management node while they build a new one. "generate" stands for genimage.

load 'helpers/shell_source'

setup()
{
    SCRIPT="$(require_repo_file 'xCAT-test/autotest/testcase/genimage/rootimg_backup.sh')"
    DIR="${BATS_TEST_TMPDIR}/compute"
    mkdir -p "$DIR/rootimg/etc" "${BATS_TEST_TMPDIR}/bin"
    echo original >"$DIR/rootimg/etc/passwd"
    cp -a "$DIR/rootimg" "${BATS_TEST_TMPDIR}/expected"
}

generate()
{
    "$SCRIPT" saved "$DIR" || return 1
    rm -rf "$DIR/rootimg"
    mkdir -p "$DIR/rootimg/etc"
    echo "$1" >"$DIR/rootimg/etc/passwd"
}

# mv fails when it is asked to move $FAIL_MV_FROM.
fail_mv_from()
{
    cat >"${BATS_TEST_TMPDIR}/bin/mv" <<'EOF'
#!/bin/sh
for arg; do [ "$arg" = "$FAIL_MV_FROM" ] && exit 1; done
exec /bin/mv "$@"
EOF
    chmod +x "${BATS_TEST_TMPDIR}/bin/mv"
    export FAIL_MV_FROM="$1"
    PATH="${BATS_TEST_TMPDIR}/bin:$PATH"
}

@test "the original rootimg comes back after the case" {
    "$SCRIPT" save "$DIR"
    generate new
    "$SCRIPT" restore "$DIR"
    diff -r "${BATS_TEST_TMPDIR}/expected" "$DIR/rootimg"
    [ "$(ls -A "$DIR")" = rootimg ]
}

@test "a backup left by an older run does not stop the save and is not restored" {
    mkdir -p "$DIR/rootimg.selinuxbak/rootimg/etc"
    echo stale >"$DIR/rootimg.selinuxbak/rootimg/etc/passwd"

    "$SCRIPT" save "$DIR"
    generate new
    "$SCRIPT" restore "$DIR"
    diff -r "${BATS_TEST_TMPDIR}/expected" "$DIR/rootimg"
    [ "$(cat "$DIR/rootimg.selinuxbak/rootimg/etc/passwd")" = stale ]
}

@test "the next run recovers the original rootimg after an interrupted run" {
    "$SCRIPT" save "$DIR"
    generate first

    "$SCRIPT" save "$DIR"
    generate second
    "$SCRIPT" restore "$DIR"
    diff -r "${BATS_TEST_TMPDIR}/expected" "$DIR/rootimg"
    [ "$(ls -A "$DIR")" = rootimg ]
}

@test "a failed save stops the case and keeps the rootimg" {
    fail_mv_from "$DIR/rootimg"
    run "$SCRIPT" save "$DIR"
    [ "$status" -ne 0 ]
    [[ "$output" == "rootimg_backup: cannot move $DIR/rootimg"* ]]

    run generate new
    [ "$status" -ne 0 ]
    run "$SCRIPT" restore "$DIR"
    [ "$status" -ne 0 ]
    [ "$(cat "$DIR/rootimg/etc/passwd")" = original ]
}

@test "a restore without a save from this run changes nothing" {
    run "$SCRIPT" restore "$DIR"
    [ "$status" -ne 0 ]
    [[ "$output" == "rootimg_backup: no backup from this run"* ]]
    [ "$(cat "$DIR/rootimg/etc/passwd")" = original ]
}

@test "a failed restore keeps the backup" {
    "$SCRIPT" save "$DIR"
    generate new
    backup="$(echo "$DIR"/rootimg.xcattest.*)"
    fail_mv_from "$backup/rootimg"
    run "$SCRIPT" restore "$DIR"
    [ "$status" -ne 0 ]
    [[ "$output" == "rootimg_backup: cannot restore $DIR/rootimg"* ]]
    [ "$(cat "$backup/rootimg/etc/passwd")" = original ]
}
