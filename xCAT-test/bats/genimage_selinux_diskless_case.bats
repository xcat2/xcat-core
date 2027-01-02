#!/usr/bin/env bats
#
# Run the cmd: lines of the diskless_node_keeps_selinux_types case in order, as xcattest
# does: each line under bash -c, and every line also after a failed one. The xCAT
# commands are test doubles that write their name and arguments to $CALLS.

load 'helpers/shell_source'

setup()
{
    CASES="$(require_repo_file 'xCAT-test/autotest/testcase/genimage/cases2')"
    TESTCASE="${BATS_TEST_TMPDIR}/testcase"
    NETBOOT="${BATS_TEST_TMPDIR}/netboot"
    DIR="$NETBOOT/rhels9.4/x86_64/compute"
    BIN="${BATS_TEST_TMPDIR}/bin"
    CALLS="${BATS_TEST_TMPDIR}/calls"
    export DIR CALLS
    : >"$CALLS"

    mkdir -p "$TESTCASE/genimage" "$TESTCASE/commoncmd" "$BIN" "$DIR/rootimg/etc" "$DIR/rootimg/usr/bin"
    cp "$(repo_path 'xCAT-test/autotest/testcase/genimage')"/*.sh "$TESTCASE/genimage/"
    echo original >"$DIR/rootimg/etc/passwd"
    cp /bin/true "$DIR/rootimg/usr/bin/true"

    local name
    for name in selinuxenabled chdef makedns makegocons makeconservercf makedhcp setfattr \
        packimage rpower rmvm mkvm xdsh; do
        stub "$BIN/$name"
    done
    stub "$TESTCASE/commoncmd/copycds_once.sh"
    stub "$TESTCASE/commoncmd/retry_install.sh"

    # genimage replaces the rootimg. GENIMAGE_RC stops it half way, as a failed
    # setfiles does.
    cat >"$BIN/genimage" <<'EOF'
#!/bin/sh
echo "genimage $*" >>"$CALLS"
rm -rf "$DIR/rootimg"
mkdir -p "$DIR/rootimg/etc" "$DIR/rootimg/usr/bin"
cp /bin/true "$DIR/rootimg/usr/bin/true"
echo unfinished >"$DIR/rootimg/etc/passwd"
[ "${GENIMAGE_RC:-0}" -eq 0 ] || exit "$GENIMAGE_RC"
echo new >"$DIR/rootimg/etc/passwd"
EOF
    chmod +x "$BIN/genimage"
    PATH="$BIN:$PATH"
}

# A double that records its call and the rootimg it sees, and prints what
# retry_install.sh prints on success.
stub()
{
    cat >"$1" <<'EOF'
#!/bin/sh
name=${0##*/}
echo "$name $* passwd=$(cat "$DIR/rootimg/etc/passwd" 2>/dev/null)" >>"$CALLS"
[ "$name" = retry_install.sh ] && echo "Provision node(s): $1"
exit 0
EOF
    chmod +x "$1"
}

# mv fails when its source matches the pattern $1.
fail_mv_source()
{
    cat >"$BIN/mv" <<EOF
#!/bin/sh
case "\$1" in $1) exit 1 ;; esac
exec /bin/mv "\$@"
EOF
    chmod +x "$BIN/mv"
}

run_case()
{
    local cmd
    awk '$0 == "start:diskless_node_keeps_selinux_types" { f = 1; next }
         f && /^end/ { exit }
         f && sub(/^cmd:/, "") { print }' "$CASES" |
        sed -e "s#/opt/xcat/share/xcat/tools/autotest/testcase#$TESTCASE#g" \
            -e "s#/install/netboot#$NETBOOT#g" \
            -e 's#__GETNODEATTR(\$\$CN,os)__#rhels9.4#g' \
            -e 's#__GETNODEATTR(\$\$CN,arch)__#x86_64#g' \
            -e 's#__GETNODEATTR(\$\$CN,mgt)__#kvm#g' \
            -e 's#\$\$CN#cn1#g; s#\$\$MN#mn1#g; s#\$\$ISO#/iso/dvd.iso#g' \
            >"${BATS_TEST_TMPDIR}/cmds"
    [ -s "${BATS_TEST_TMPDIR}/cmds" ]
    while IFS= read -r cmd; do
        /bin/bash -c "$cmd 2>&1" </dev/null >>"${BATS_TEST_TMPDIR}/output" || true
    done <"${BATS_TEST_TMPDIR}/cmds"
}

called()
{
    grep -q "^$1 " "$CALLS"
}

# bats does not fail a test on a "!" command, so this prints the offending call.
not_called()
{
    if grep "^$1 " "$CALLS"; then
        return 1
    fi
}

packed()
{
    grep '^packimage ' "$CALLS" | sed 's/.*passwd=//' | paste -sd, -
}

@test "the case provisions the node from the new image and then repacks the original" {
    run_case
    called rmvm
    called mkvm
    grep -q '^retry_install.sh cn1 rhels9.4-x86_64-netboot-compute ' "$CALLS"
    [ "$(packed)" = new,original ]
    [ "$(cat "$DIR/rootimg/etc/passwd")" = original ]
}

@test "a failed save does not replace or provision the node" {
    fail_mv_source "$DIR/rootimg"
    run_case
    not_called rmvm
    not_called mkvm
    not_called retry_install.sh
    not_called genimage
    not_called packimage
    [ "$(cat "$DIR/rootimg/etc/passwd")" = original ]
}

@test "a failed genimage does not pack or provision, and the original comes back" {
    GENIMAGE_RC=13 run_case
    not_called rmvm
    not_called mkvm
    not_called retry_install.sh
    [ "$(packed)" = original ]
    [ "$(cat "$DIR/rootimg/etc/passwd")" = original ]
}

@test "a failed restore does not repack, and keeps the backup" {
    fail_mv_source '*/rootimg.xcattest.*/rootimg'
    run_case
    [ "$(packed)" = new ]
    [ "$(cat "$DIR"/rootimg.xcattest.*/rootimg/etc/passwd)" = original ]
}
