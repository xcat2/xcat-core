#!/usr/bin/env bats

# The synclist copy script of xCAT::RSYNC runs restorecon on the paths it
# copied, and exits with the copy status.

load 'helpers/shell_source'

setup()
{
    [ "$(uname -s)" = Linux ] || skip 'Script filesystem isolation requires Linux'
    command -v bwrap >/dev/null || { echo 'bubblewrap is required' >&2; return 1; }
    [ -e /usr/bin/ssh ] || { echo '/usr/bin/ssh is required as a bind target' >&2; return 1; }
    fixture="${BATS_TEST_TMPDIR:?bats-core 1.4 or newer is required}/rsync"
    mkdir -p "$fixture"/{bin,tmp,src/quoted,src/plain}
    : >"$fixture/src/quoted/O'Brien.txt"
    : >"$fixture/src/quoted/plain.txt"
    : >"$fixture/src/plain/hosts"
    : >"$fixture/restorecon.args"
    printf '0\n' >"$fixture/rsync.rc"
    printf '0\n' >"$fixture/restorecon.rc"
    cat >"$fixture/bin/rsync" <<'SH'
#!/bin/sh
exit "$(cat /work/rsync.rc)"
SH
    cat >"$fixture/bin/selinuxenabled" <<'SH'
#!/bin/sh
exit 0
SH
    cat >"$fixture/bin/restorecon" <<'SH'
#!/bin/sh
printf '%s\n' "$@" >>/work/restorecon.args
exit "$(cat /work/restorecon.rc)"
SH
    # ssh hands its command words, joined by spaces, to the shell of the destination.
    cat >"$fixture/bin/ssh" <<'SH'
#!/bin/sh
shift
exec /bin/sh -c "$*"
SH
    chmod +x "$fixture/bin/"*
    sandbox=(env -i PATH=/usr/bin:/bin bwrap --unshare-all --die-with-parent --new-session
        --tmpfs / --ro-bind /usr /usr --ro-bind /bin /bin
        --ro-bind /lib /lib --proc /proc --dev /dev
        --bind "$fixture" /work --bind "$fixture/tmp" /tmp --ro-bind "$fixture/src" "$fixture/src"
        --ro-bind "$fixture/bin/ssh" /usr/bin/ssh
        --setenv PATH /work/bin:/usr/bin:/bin --setenv LC_ALL C)
    [ ! -d /etc/alternatives ] || sandbox+=(--ro-bind /etc/alternatives /etc/alternatives)
    [ ! -d /lib64 ] || sandbox+=(--ro-bind /lib64 /lib64)
}

# run_copy <local|remote> <source>...
# The script lists the entries of a source directory when it is written, so a
# source has the same path outside and inside the sandbox.
run_copy()
{
    local mode=$1
    shift
    run env -i PATH=/usr/bin:/bin perl "$(repo_path xCAT-test/bats/fixtures/render-rsync-script.pl)" \
        "$fixture/copy" /work/bin/rsync "$mode" /tmp/dst "$@"
    [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
    run "${sandbox[@]}" timeout 20 /bin/sh /work/copy
}

expect_relabeled()
{
    printf '%s\n' -R "$@" >"$fixture/expected"
    diff -u "$fixture/expected" "$fixture/restorecon.args"
}

@test "a local copy relabels a synced file whose name has an apostrophe" {
    run_copy local "$fixture"/src/quoted/
    [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
    expect_relabeled "/tmp/dst/O'Brien.txt" /tmp/dst/plain.txt
}

@test "a remote copy relabels a synced file whose name has an apostrophe" {
    run_copy remote "$fixture"/src/quoted/
    [ "$status" -eq 0 ] || { echo "$output" >&2; false; }
    expect_relabeled "/tmp/dst/O'Brien.txt" /tmp/dst/plain.txt
}

@test "the script exits with the status of a failed copy" {
    printf '23\n' >"$fixture/rsync.rc"
    run_copy remote "$fixture"/src/plain/hosts
    [ "$status" -eq 23 ]
    expect_relabeled /tmp/dst/hosts
}

@test "a local copy fails when restorecon fails" {
    printf '1\n' >"$fixture/restorecon.rc"
    run_copy local "$fixture"/src/plain/hosts
    [ "$status" -ne 0 ]
    expect_relabeled /tmp/dst/hosts
}

@test "a remote copy fails when restorecon fails on the node" {
    printf '1\n' >"$fixture/restorecon.rc"
    run_copy remote "$fixture"/src/plain/hosts
    [ "$status" -ne 0 ]
    expect_relabeled /tmp/dst/hosts
}
