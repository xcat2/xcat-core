#!/usr/bin/env bats

setup_file()
{
    [ "$(uname -s)" = Linux ] || return 0
    [ "$(id -u)" -ne 0 ]
    export BMC_REPO
    BMC_REPO=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
    export BMC_PAYLOAD="$BATS_FILE_TMPDIR/payload"
    mkdir -p "$BMC_PAYLOAD"
    env -u PERL5OPT -u PERL5LIB -u PERLLIB -u XCATROOT \
        perl -I "$BMC_REPO/xCAT-test/lib" -MXCAT::Test::Lifecycle -MXCAT::Test::RPM -e '
            my ($root) = @ARGV;
            if (-f "/etc/debian_version") {
                my $deb = XCAT::Test::Lifecycle::build_deb("xCAT");
                XCAT::Test::Lifecycle::checked("dpkg-deb", "-x", $deb, $root);
            } else {
                my $rpm = XCAT::Test::RPM->build("xCAT", 1);
                XCAT::Test::Lifecycle::checked("bash", "-o", "pipefail", "-c",
                    q{cd "$1" && rpm2cpio "$2" | cpio -idm --quiet}, "extract", $root, $rpm);
            }
        ' "$BMC_PAYLOAD"
}

setup()
{
    [ "$(uname -s)" = Linux ] || skip 'requires Linux package tools'
}

check_payload()
{
    local script=$1
    [ -f "$script" ] && [ ! -L "$script" ]
    sed 's/xcat\.genesis\.bmcsetup/bmcsetup/g' \
        "$BMC_REPO/xCAT-genesis-scripts/usr/bin/bmcsetup" > "$BATS_TEST_TMPDIR/expected"
    # RPM normalizes the interpreter path on merged-/usr systems.
    sed '1s|^#!/usr/bin/bash$|#!/bin/bash|' "$script" > "$BATS_TEST_TMPDIR/delivered"
    cmp "$BATS_TEST_TMPDIR/expected" "$BATS_TEST_TMPDIR/delivered"
    [ "$(stat -c %a "$script")" = 755 ]
}

exercise_payload()
{
    run env XCAT_TEST_BMCSETUP="$1" bats --tap \
        "$BMC_REPO/xCAT-test/bats/genesis_bmcsetup_users.bats" \
        "$BMC_REPO/xCAT-test/bats/genesis_bmcsetup_ipv6.bats"
    [ "$status" -eq 0 ]
    [[ "$output" == *'1..26'* ]]
    [[ "$output" != *'# skip'* ]]
}

@test 'direct packages deliver the complete Genesis BMC script with its postscript label' {
    check_payload "$BMC_PAYLOAD/install/postscripts/bmcsetup"
}

@test 'the packaged BMC postscript preserves IPv4 and IPv6 command behavior' {
    exercise_payload "$BMC_PAYLOAD/install/postscripts/bmcsetup"
}

@test 'Debian source exports rebuild without the Genesis source tree' {
    [ -f /etc/debian_version ] || skip 'Debian source-package contract'
    mkdir -p "$BATS_TEST_TMPDIR/source"
    cp -a "$BMC_REPO/xCAT" "$BMC_REPO/xCAT-genesis-scripts" "$BATS_TEST_TMPDIR/source/"
    cd "$BATS_TEST_TMPDIR/source/xCAT"
    run dpkg-buildpackage -uc -us -d
    [ "$status" -eq 0 ]
    local sources=("$BATS_TEST_TMPDIR/source/"*.dsc)
    [ "${#sources[@]}" -eq 1 ]
    run dpkg-source --no-check -x "${sources[0]}" "$BATS_TEST_TMPDIR/standalone"
    [ "$status" -eq 0 ]
    cd "$BATS_TEST_TMPDIR/standalone"
    run dpkg-buildpackage -b -uc -us -d
    [ "$status" -eq 0 ]
    local packages=("$BATS_TEST_TMPDIR/"*.deb)
    [ "${#packages[@]}" -eq 1 ]
    dpkg-deb -x "${packages[0]}" "$BATS_TEST_TMPDIR/rebuilt"
    check_payload "$BATS_TEST_TMPDIR/rebuilt/install/postscripts/bmcsetup"
    exercise_payload "$BATS_TEST_TMPDIR/rebuilt/install/postscripts/bmcsetup"
}
