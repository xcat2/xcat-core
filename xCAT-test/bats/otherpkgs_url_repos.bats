#!/usr/bin/env bats

load 'helpers/script_sandbox'

OPENEULER_KEY=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-openEuler
MN_KEYS_FILE=/etc/pki/rpm-gpg/RPM-GPG-KEY-xCAT-otherpkgs
# rpm on the MN writes a Version header and a blank line before each key body. gpg needs the blank line.
MN_KEY=$'-----BEGIN PGP PUBLIC KEY BLOCK-----\nVersion: rpm-4.18.2\n\nmQENBGhdmn0BCADtrusted\n=abcd\n-----END PGP PUBLIC KEY BLOCK-----\n'
MN_KEYS="$MN_KEY"$'\n'"$MN_KEY"

setup()
{
    setup_script_sandbox --no-chdir base64 basename dirname cat cp expr grep ls mkdir rm uname wc
    postscripts=$(repo_path xCAT/postscripts)
    sandbox+=(--setenv PATH /usr/bin)
}

# node_mypostscript OSVER OTHERPKGDIR MN_KEYS
# Writes $fixture/xcatpost/mypostscript as a node receives it from getpostscript: the
# Postage export of MN_KEYS, sent as <data> lines and read back by fetch_mypostscript.
node_mypostscript()
{
    mkdir -p "$fixture/xcatpost" "$fixture/xcatcfg"
    # fetch_mypostscript checks for the MASTER line that every mypostscript carries.
    echo "MASTER='192.0.2.1'" >"$fixture/server-mypostscript"
    XCATROOT=$(repo_path xCAT-server) XCATCFG="$fixture/xcatcfg" \
        perl -I"$(repo_path perl-xCAT)" -I"$(repo_path xCAT-server/lib/perl)" -MxCAT::Postage \
        -e 'print xCAT::Postage::otherpkgs_trusted_keys_export($ARGV[0], $ARGV[1], sub { $ARGV[2] })' \
        "$@" >>"$fixture/server-mypostscript"
    cat >"$fixture/xcatpost/getpostscript.awk" <<SH
#!/bin/sh
echo '<xcatresponse>'
sed -e 's/^/<data>/' -e 's/\$/<\/data>/' '$fixture/server-mypostscript'
echo '</xcatresponse>'
SH
    chmod +x "$fixture/xcatpost/getpostscript.awk"
    (. "$(repo_path xCAT/postscripts/xcatlib.sh)" && fetch_mypostscript "$fixture/xcatpost" >/dev/null)
    [ -s "$fixture/xcatpost/mypostscript" ]
}

# run_otherpkgs OSVER OTHERPKGDIR [MN_KEYS]
# Runs otherpkgs in the sandbox with a dnf that records its arguments. With MN_KEYS, the
# sandbox first sources the mypostscript that node_mypostscript fetched. Leaves the repository
# files otherpkgs wrote in $fixture/final-repos, and the package manager calls in
# $fixture/commands.
run_otherpkgs()
{
    [ -z "${3:-}" ] || node_mypostscript "$1" "$2" "$3"
    printf '#!/usr/bin/sh\nexit 0\n' >"$fixture/bin/logger"
    printf '#!/usr/bin/sh\nexit 0\n' >"$fixture/bin/mount"
    printf '#!/usr/bin/sh\nexit 1\n' >"$fixture/bin/dpkg"
    printf '#!/usr/bin/sh\n[ "$*" = --version ]\n' >"$fixture/bin/rpm"
    cat >"$fixture/bin/dnf" <<'SH'
#!/usr/bin/sh
printf '%s\t' "$@" >> /tmp/fixture/commands
printf '\n' >> /tmp/fixture/commands
exit 0
SH
    chmod +x "$fixture/bin/"*

    local command=("${sandbox[@]}"
        --bind "$fixture" /tmp/fixture
        --ro-bind "$postscripts" /tmp/postscripts --chdir /tmp/fixture
        --setenv OSVER "$1" --setenv ARCH x86_64 --setenv UPDATENODE 1
        --setenv NFSSERVER package-server --setenv HTTPPORT 80
        --setenv INSTALLDIR /install --setenv OTHERPKGDIR "$2"
        --setenv OTHERPKGS_INDEX 1 --setenv OTHERPKGS1 docs-ohpc)
    local runner
    runner=$(cat <<'SH'
[ ! -f /tmp/fixture/xcatpost/mypostscript ] || . /tmp/fixture/xcatpost/mypostscript
/usr/bin/bash /tmp/postscripts/otherpkgs
status=$?
mkdir /tmp/fixture/final-repos
cp /etc/yum.repos.d/*.repo /tmp/fixture/final-repos/ 2>/dev/null || :
cp /etc/pki/rpm-gpg/RPM-GPG-KEY-xCAT-otherpkgs /tmp/fixture/mn-keys 2>/dev/null || :
exit "$status"
SH
    )
    command+=(/usr/bin/sh -c "$runner" otherpkgs-test)
    run "${command[@]}"
}

# repo_value SECTION KEY: the value of KEY in the repository file that declares SECTION.
repo_value()
{
    awk -v section="[$1]" -v key="$2=" '
        FNR == 1 { found = 0 }
        $0 == section { found = 1 }
        found && index($0, key) == 1 { print substr($0, length(key) + 1) }
    ' "$fixture/final-repos/"*.repo
}

baseurls()
{
    cat "$fixture/final-repos/"*.repo | sed -n 's/^baseurl=//p' | LC_ALL=C sort
}

# expect_baseurls URL...: the repositories otherpkgs wrote are exactly these.
expect_baseurls()
{
    diff -u <(printf '%s\n' "$@" | LC_ALL=C sort) <(baseurls)
}

# installed PACKAGE: dnf was asked to install exactly PACKAGE.
installed()
{
    sed 's/^.*\t-y\t/-y\t/' "$fixture/commands" | grep -qxF -e $'-y\tinstall\t'"$1"$'\t'
}

ohpc=https://repos.openhpc.example.invalid/OpenHPC/4/updates/openEuler_24.03
update=https://repo.openeuler.example.invalid/openEuler-24.03-LTS-SP4/update/x86_64

@test "openEuler: a URL-only otherpkgdir adds no repository for /install/post/otherpkgs" {
    run_otherpkgs openeuler24.03sp4 "$ohpc,$update" "$MN_KEYS"
    [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
    expect_baseurls "$ohpc" "$update" http://package-server:80/install/openeuler24.03sp4/x86_64
}

@test "openEuler: URL repositories trust the openEuler key and the MN keys" {
    run_otherpkgs openeuler24.03sp4 "$ohpc,$update" "$MN_KEYS"
    [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
    [ "$(repo_value xcat-otherpkgs0 baseurl)" = "$ohpc" ]
    [ "$(repo_value xcat-otherpkgs0 gpgkey)" = "$OPENEULER_KEY file://$MN_KEYS_FILE" ]
    [ "$(repo_value xcat-otherpkgs1 baseurl)" = "$update" ]
    [ "$(repo_value xcat-otherpkgs1 gpgkey)" = "$OPENEULER_KEY file://$MN_KEYS_FILE" ]
    installed docs-ohpc
}

@test "openEuler: the MN keys reach the node key file intact through getpostscript" {
    run_otherpkgs openeuler24.03sp4 "$ohpc" "$MN_KEYS"
    [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
    diff -u <(printf '%s' "$MN_KEYS") "$fixture/mn-keys"
}

@test "openEuler: without MN keys, URL repositories trust the openEuler key" {
    run_otherpkgs openeuler24.03sp4 "$ohpc"
    [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
    [ "$(repo_value xcat-otherpkgs0 gpgkey)" = "$OPENEULER_KEY" ]
    [ ! -e "$fixture/mn-keys" ]
}

@test "openEuler: a local otherpkgdir beside a URL keeps its repository" {
    run_otherpkgs openeuler24.03sp4 "$ohpc,/install/custom/other" "$MN_KEYS"
    [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
    expect_baseurls "$ohpc" http://package-server:80/install/custom/other/ \
        http://package-server:80/install/openeuler24.03sp4/x86_64
}

@test "rhel: a URL-only otherpkgdir adds no repository for /install/post/otherpkgs" {
    run_otherpkgs rhel9.6 "$ohpc"
    [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
    expect_baseurls "$ohpc" http://package-server:80/install/rhel9.6/x86_64/BaseOS \
        http://package-server:80/install/rhel9.6/x86_64/AppStream
    installed docs-ohpc
}

@test "rhel: without an otherpkgdir, otherpkgs uses /install/post/otherpkgs" {
    run_otherpkgs rhel9.6 ""
    [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
    baseurls | grep -qx http://package-server:80/install/post/otherpkgs/rhel9.6/x86_64/
}
