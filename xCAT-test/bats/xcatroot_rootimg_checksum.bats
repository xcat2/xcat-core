#!/usr/bin/env bats

load 'helpers/shell_source'

URL=http://192.0.2.1:80//install/netboot/img/rootimg.cpio.gz
FP=31:94:09:9D:B1:24:3F:32:C0:B9:1A:BB:AC:F4:74:2B:80:F9:77:B2

ALL_SCRIPTS='xCAT-server/share/xcat/netboot/rh/dracut_033/xcatroot bash
xCAT-server/share/xcat/netboot/rh/dracut_047/xcatroot bash
xCAT-server/share/xcat/netboot/rh/dracut_105/stateless/xcatroot bash
xCAT-server/share/xcat/netboot/sles/dracut_033/xcatroot bash
xCAT-server/share/xcat/netboot/ubuntu/dracut/xcatroot dash'

# The scripts that receive the root image over UFTP when nodeset asks for it.
UFTP_SCRIPTS='xCAT-server/share/xcat/netboot/rh/dracut_033/xcatroot bash
xCAT-server/share/xcat/netboot/rh/dracut_047/xcatroot bash
xCAT-server/share/xcat/netboot/rh/dracut_105/stateless/xcatroot bash
xCAT-server/share/xcat/netboot/sles/dracut_033/xcatroot bash
xCAT-server/share/xcat/netboot/ubuntu/dracut/xcatroot dash'

setup()
{
    [ "$(uname -s)" = Linux ] || skip 'xcatroot needs a Linux root filesystem sandbox'
    bwrap=$(PATH=/usr/bin:/bin type -P bwrap) || {
        echo 'Install bubblewrap to run the xcatroot test' >&2
        return 1
    }
    for tool in bash dash cpio gzip sha256sum timeout; do
        PATH=/usr/bin:/bin type -P "$tool" >/dev/null || {
            echo "Required utility is unavailable: $tool" >&2
            return 1
        }
    done
    FX="$BATS_TEST_TMPDIR/fx"

    # nodeset asks a node to check its root image with this kernel argument.
    CMDLINE=rootimgchecksum=yes
    mkdir -p "$FX/bin" "$FX/served" "$FX/tree/etc" "$FX/lib"
    printf 'packed image\n' >"$FX/tree/etc/marker"
    (cd "$FX/tree" && find . | cpio -H newc -o 2>/dev/null | gzip -c) >"$FX/served/rootimg.cpio.gz"
    (cd "$FX/served" && sha256sum rootimg.cpio.gz >rootimg.cpio.gz.sha256)
    SHA=$(cat "$FX/served/rootimg.cpio.gz.sha256")
    SHA=${SHA%% *}
    TRANSFER=http://192.0.2.1:1045/xcat-uftp/v1/transfer/$SHA/install/netboot/img/rootimg.cpio.gz
    cp "$FX/served/rootimg.cpio.gz" "$FX/payload"
    printf '%s\n' status=queued job=0123456789abcdef file=rootimg.cpio.gz port=1044 mcast=230.4.4.1 \
        server_id=0xC0000201 server_ip=192.0.2.1 client_ip=192.0.2.50 start_in=0 timeout=5 >"$FX/ack"

    cat >"$FX/lib/dracut-lib.sh" <<'SH'
getarg() {
    _found=1
    _value=
    for _token in $(cat /fx/cmdline); do
        case "$1" in
        *=)
            case "$_token" in
            "$1"*) _value=${_token#"$1"}; _found=0 ;;
            esac
            ;;
        *) [ "$_token" != "$1" ] || _found=0 ;;
        esac
    done
    [ -z "$_value" ] || echo "$_value"
    return $_found
}
SH
    # /fx/image.plan and /fx/checksum.plan hold one answer for each request: ok, damaged, 503, garbage or other.
    # other is a checksum file that lists another image, as after packimage replaced it.
    cat >"$FX/bin/serve" <<'SH'
#!/bin/sh
url=$1 out=$2
printf '%s\n' "$url" >>/fx/downloads
case "$url" in
*/xcat-uftp/v1/transfer/*) [ -f /fx/ack ] && cp /fx/ack "$out" && echo 200 || echo 503; exit ;;
*/xcat-uftp/v1/job/*) echo 404; exit ;;
esac
name=${url##*/}
case "$name" in *.sha256) plan=/fx/checksum.plan ;; *) plan=/fx/image.plan ;; esac
set -- $(cat "$plan" 2>/dev/null)
answer=${1:-ok}
[ $# -eq 0 ] || shift
echo "$*" >"$plan"
[ -f "/fx/served/$name" ] || { echo 404; exit; }
case "$answer" in
503) echo 503; exit ;;
damaged) head -c 100 "/fx/served/$name" >"$out" ;;
garbage) echo '<html>busy</html>' >"$out" ;;
other) printf '%064d  %s\n' 0 "${name%.sha256}" >"$out" ;;
*) cp "/fx/served/$name" "$out" ;;
esac
echo 200
SH
    cat >"$FX/bin/curl" <<'SH'
#!/bin/sh
out= format= fail=
for arg do
    [ "$prev" != -o ] || out=$arg
    [ "$prev" != -w ] || format=$arg
    [ "$arg" != --fail ] || fail=1
    case "$arg" in *://*) url=$arg ;; esac
    prev=$arg
done
code=$(/fx/bin/serve "$url" "${out:-${url##*/}}")
[ -z "$format" ] || printf '%s' "$code"
[ "$code" = 200 ] || [ -z "$fail" ] || exit 22
SH
    cat >"$FX/bin/wget" <<'SH'
#!/bin/sh
out=
for arg do
    [ "$prev" != -O ] || out=$arg
    case "$arg" in *://*) url=$arg ;; esac
    prev=$arg
done
code=$(/fx/bin/serve "$url" "${out:-${url##*/}}")
echo "  HTTP/1.1 $code" >&2
[ "$code" = 200 ] || exit 8
SH
    for tool in logger mount; do
        printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>/fx/%s\n' "$tool" >"$FX/bin/$tool"
    done
    # uftpd delivers /fx/payload in a session with the server that the listener named.
    cat >"$FX/bin/uftpd" <<'SH'
#!/bin/sh
while [ $# -gt 0 ]; do
    case "$1" in
    -D) dest=$2; shift ;;
    -T) temp=$2; shift ;;
    -F) status=$2; shift ;;
    -p|-M|-I|-x|-S) shift ;;
    esac
    shift
done
# uftpd takes only absolute directories.
for dir in "$dest" "$temp"; do
    case "$dir" in
    /*) ;;
    *) echo "ERROR: must specify absolute pathname for $dir" >&2; exit 1 ;;
    esac
done
printf 'CONNECT;t;C0000201;1;192.0.2.1;mn\n' >>"$status"
cp /fx/payload "$temp/rootimg.cpio.gz"
printf 'RESULT;t;C0000201;1;rootimg.cpio.gz;1KB;copied\n' >>"$status"
mv "$temp/rootimg.cpio.gz" "$dest/rootimg.cpio.gz"
trap 'exit 0' TERM
while :; do sleep 1 & wait $!; done
SH
    # A node retries for ever, so the stub stops xcatroot after /fx/maxwaits waits.
    # The UFTP receiver and its helper poll every second, which really waits.
    cat >"$FX/bin/sleep" <<'SH'
#!/bin/sh
[ "$*" != 1 ] || exec /usr/bin/sleep 1
printf '%s\n' "$*" >>/fx/sleep
[ "$(grep -c . /fx/sleep)" -lt "$(cat /fx/maxwaits)" ] || kill -TERM "$PPID"
SH
    chmod +x "$FX/bin/"*
}

# Run xcatroot as dracut does: from /, with the new root as the third argument.
run_xcatroot()
{
    local script="$1" shell="$2"
    shift 2
    local sandbox=("$bwrap" --unshare-all --die-with-parent --new-session
        --ro-bind /usr /usr --ro-bind /etc /etc
        --dir /lib --proc /proc --dev /dev --tmpfs /tmp --dir /sysroot
        --bind "$FX" /fx --ro-bind "$FX/lib/dracut-lib.sh" /lib/dracut-lib.sh
        --ro-bind "$(repo_path "$script")" /xcatroot --chdir /
        --setenv PATH /fx/bin:/usr/bin:/bin --setenv imgurl "$URL" --setenv XCAT 192.0.2.1:3001
        --setenv rootimgchecksum "${CMDLINE#rootimgchecksum=}" --setenv XCAT_UFTP_POLL 60 "$@")
    local directory
    for directory in bin sbin; do
        if [ -L "/$directory" ]; then
            sandbox+=(--symlink "usr/$directory" "/$directory")
        else
            sandbox+=(--ro-bind "/$directory" "/$directory")
        fi
    done
    [ ! -e /lib64 ] || sandbox+=(--ro-bind /lib64 /lib64)
    for multiarch in /usr/lib/*-linux-gnu; do
        [ ! -d "$multiarch" ] || sandbox+=(--ro-bind "$multiarch" "/lib/${multiarch##*/}")
    done
    local checksum_helper
    checksum_helper=$(repo_path xCAT-server/share/xcat/netboot/imgutils/xcat-rootimg-checksum.sh)
    [ ! -f "$checksum_helper" ] || [ -n "$NO_CHECKSUM_HELPER" ] || sandbox+=(--ro-bind "$checksum_helper" /lib/xcat-rootimg-checksum.sh)
    # genimage puts the helper in every initial ramdisk that can receive the root image over UFTP.
    [ -n "$NO_UFTP_HELPER" ] || sandbox+=(--ro-bind "$(repo_path xCAT-server/share/xcat/netboot/imgutils/xcat-rootimg-fetch.sh)" /lib/xcat-rootimg-fetch.sh)
    echo "imgurl=$URL XCAT=192.0.2.1:3001 nonodestatus $CMDLINE $UFTP $KERNEL_ARGS" >"$FX/cmdline"
    echo "$IMAGE_PLAN" >"$FX/image.plan"
    echo "$CHECKSUM_PLAN" >"$FX/checksum.plan"
    echo "${MAXWAITS:-100}" >"$FX/maxwaits"
    rm -f "$FX/downloads" "$FX/sleep" "$FX/logger" "$FX/extracted" "$FX/newroot-resolv.conf" "$FX/newroot-hostname"
    timeout 60 "${sandbox[@]}" /bin/bash -c "
        [ ! -e /fx/stale ] || cp /fx/stale /rootimg.cpio.gz
        $shell /xcatroot eth0 xcat /sysroot </dev/null >/fx/console 2>&1
        echo \$? >/fx/xcatroot.status
        cat /sysroot/etc/marker >/fx/extracted 2>/dev/null
        cp -P /sysroot/etc/resolv.conf /fx/newroot-resolv.conf 2>/dev/null
        cp -P /sysroot/etc/hostname /fx/newroot-hostname 2>/dev/null
        true"
}

# Every script must end with the expected extraction, downloads, waits and message.
check_each_script()
{
    local extracted="$1" downloads="$2" waits="$3" message="$4" script shell log
    shift 4
    while read -r script shell; do
        run_xcatroot "$script" "$shell" "$@"
        [ "$(cat "$FX/extracted" 2>/dev/null)" = "$extracted" ] || { echo "$script extracted: $(cat "$FX/extracted" 2>/dev/null)"; return 1; }
        [ "$(tr '\n' ' ' <"$FX/downloads")" = "$downloads" ] || { echo "$script fetched: $(cat "$FX/downloads")"; return 1; }
        [ "$(cat "$FX/sleep" 2>/dev/null | grep -c .)" = "$waits" ] || { echo "$script waited: $(cat "$FX/sleep" 2>/dev/null)"; return 1; }
        case "$script" in */ubuntu/*) log="$FX/console" ;; *) log="$FX/logger" ;; esac
        [ -z "$message" ] || grep -q -- "$message" "$log" || { echo "$script did not log: $message"; return 1; }
    done <<<"${SCRIPTS:-$ALL_SCRIPTS}"
}

@test 'an image that matches its published checksum is extracted' {
    check_each_script 'packed image' "$URL.sha256 $URL $URL.sha256 " 0 ''
}

@test 'a missing checksum helper stops xcatroot before an image is downloaded or extracted' {
    NO_CHECKSUM_HELPER=1
    while read -r script shell; do
        run_xcatroot "$script" "$shell"
        [ "$(cat "$FX/xcatroot.status")" -ne 0 ]
        [ ! -e "$FX/downloads" ]
        [ ! -s "$FX/extracted" ]
        grep -q 'xcat-rootimg-checksum.sh' "$FX/console"
    done <<<"$ALL_SCRIPTS"
}

@test 'checksum-only boots do not require the UFTP helper' {
    NO_UFTP_HELPER=1
    check_each_script 'packed image' "$URL.sha256 $URL $URL.sha256 " 0 ''
}

@test 'curl checksum failures retain the HTTP status in the diagnostic' {
    SCRIPTS='xCAT-server/share/xcat/netboot/rh/dracut_047/xcatroot bash
xCAT-server/share/xcat/netboot/rh/dracut_105/stateless/xcatroot bash'
    CHECKSUM_PLAN='503 503' MAXWAITS=1
    check_each_script '' "$URL.sha256 $URL $URL.sha256 " 1 'cannot download .*sha256 (HTTP 503)'
}

@test 'wget checksum failures retain the diagnostic without an HTTP status suffix' {
    CHECKSUM_PLAN='503 503' MAXWAITS=1
    while read -r script shell; do
        case "$script" in */dracut_047/*|*/dracut_105/*) continue ;; esac
        run_xcatroot "$script" "$shell"
        case "$script" in */ubuntu/*) log="$FX/console" ;; *) log="$FX/logger" ;; esac
        grep -Fq "cannot download $URL.sha256, retrying..." "$log"
        [ ! -s "$FX/extracted" ]
    done <<<"$ALL_SCRIPTS"
}

@test 'an image that matches a later line of the checksum file is extracted, as while packimage replaces it' {
    { printf '%064d  rootimg.cpio.gz\n' 0; cat "$FX/served/rootimg.cpio.gz.sha256"; } >"$FX/list"
    mv "$FX/list" "$FX/served/rootimg.cpio.gz.sha256"
    check_each_script 'packed image' "$URL.sha256 $URL $URL.sha256 " 0 ''
}

@test 'a download that began before packimage replaced the image matches the checksum file fetched before it' {
    CHECKSUM_PLAN='ok other'
    check_each_script 'packed image' "$URL.sha256 $URL $URL.sha256 " 0 ''
}

@test 'an image that matches no line of the checksum file is never extracted' {
    printf '%064d  rootimg.cpio.gz\n%064d  rootimg.cpio.gz\n' 0 1 >"$FX/served/rootimg.cpio.gz.sha256"
    MAXWAITS=2
    check_each_script '' "$URL.sha256 $URL $URL.sha256 $URL.sha256 $URL $URL.sha256 " 2 'rootimg.cpio.gz does not match'
}

@test 'a damaged download is fetched again until it matches the checksum' {
    IMAGE_PLAN=damaged
    check_each_script 'packed image' "$URL.sha256 $URL $URL.sha256 $URL.sha256 $URL $URL.sha256 " 1 'rootimg.cpio.gz does not match'
}

@test 'a failed checksum download is retried, also after a damaged download' {
    IMAGE_PLAN='damaged ok' CHECKSUM_PLAN='ok ok ok 503'
    check_each_script 'packed image' "$URL.sha256 $URL $URL.sha256 $URL.sha256 $URL $URL.sha256 $URL.sha256 $URL $URL.sha256 " 2 'cannot download'
}

@test 'a checksum file that holds no checksum is retried' {
    CHECKSUM_PLAN='garbage garbage'
    check_each_script 'packed image' "$URL.sha256 $URL $URL.sha256 $URL.sha256 $URL $URL.sha256 " 1 'rootimg.cpio.gz does not match'
}

@test 'a file that an interrupted download left is checked before it is used' {
    head -c 100 "$FX/served/rootimg.cpio.gz" >"$FX/stale"
    check_each_script 'packed image' "$URL.sha256 $URL.sha256 $URL $URL.sha256 " 0 ''
}

@test 'an image without a published checksum is never extracted while the check is on' {
    rm "$FX/served/rootimg.cpio.gz.sha256"
    MAXWAITS=2
    check_each_script '' "$URL.sha256 $URL $URL.sha256 $URL.sha256 $URL $URL.sha256 " 2 'cannot download .*rootimg.cpio.gz.sha256'
}

@test 'an initial ramdisk without sha256sum never extracts the image while the check is on' {
    # /usr/bin becomes links to the real tools, without sha256sum.
    mkdir "$FX/usrbin"
    for tool in /usr/bin/*; do
        [ "${tool##*/}" = sha256sum ] || ln -s "/realusr/bin/${tool##*/}" "$FX/usrbin/${tool##*/}"
    done
    MAXWAITS=2
    check_each_script '' "$URL.sha256 $URL $URL.sha256 $URL " 2 'has no sha256sum' --ro-bind /usr /realusr --ro-bind "$FX/usrbin" /usr/bin
}

@test 'an image is extracted unchecked when nodeset does not ask for the check' {
    rm "$FX/served/rootimg.cpio.gz.sha256"
    CMDLINE=
    check_each_script 'packed image' "$URL " 0 'did not ask for a check of rootimg.cpio.gz, so it is not checked'
}

@test 'an image is extracted unchecked when the check is turned off' {
    rm "$FX/served/rootimg.cpio.gz.sha256"
    CMDLINE=rootimgchecksum=no
    check_each_script 'packed image' "$URL " 0 'did not ask for a check of rootimg.cpio.gz, so it is not checked'
}

# Serves the tree as rootimg.tar.gz. The tar stub records its arguments, and setfattr exits with $1.
serve_tar_image()
{
    URL=${URL%/*}/rootimg.tar.gz
    (cd "$FX/tree" && tar -czf "$FX/served/rootimg.tar.gz" .)
    (cd "$FX/served" && sha256sum rootimg.tar.gz >rootimg.tar.gz.sha256)
    cat >"$FX/bin/tar" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >>/fx/tar.args
exec /usr/bin/tar "$@"
SH
    printf '#!/bin/sh\nexit %s\n' "$1" >"$FX/bin/setfattr"
    chmod +x "$FX/bin/tar" "$FX/bin/setfattr"
}

# Every script extracts the tar image once, with the extended attribute options $1.
check_tar_options()
{
    local options="$1" script shell
    while read -r script shell; do
        rm -f "$FX/tar.args"
        run_xcatroot "$script" "$shell"
        [ "$(cat "$FX/extracted" 2>/dev/null)" = 'packed image' ] || { echo "$script extracted: $(cat "$FX/extracted" 2>/dev/null)"; return 1; }
        [ "$(cat "$FX/tar.args")" = "--selinux --xattrs-include=* $options-zxf /rootimg.tar.gz" ] || { echo "$script ran tar $(cat "$FX/tar.args")"; return 1; }
    done <<<"$ALL_SCRIPTS"
}

@test 'a new root that refuses user extended attributes gets the tar image without them' {
    serve_tar_image 1
    check_tar_options '--xattrs-exclude=user.* '
}

@test 'a new root that stores user extended attributes gets the tar image with all of them' {
    serve_tar_image 0
    check_tar_options ''
}

@test 'an image received over UFTP that matches its checksum is extracted without an HTTP download' {
    SCRIPTS=$UFTP_SCRIPTS UFTP="xcat.uftp=1045 xcat.uftpfp=$FP"
    check_each_script 'packed image' "$URL.sha256 $TRANSFER $URL.sha256 " 0 'Received rootimg.cpio.gz over UFTP'
}

@test 'an image received over UFTP that does not match its checksum is downloaded again over HTTP' {
    head -c 100 "$FX/served/rootimg.cpio.gz" >"$FX/payload"
    SCRIPTS=$UFTP_SCRIPTS UFTP="xcat.uftp=1045 xcat.uftpfp=$FP"
    check_each_script 'packed image' "$URL.sha256 $TRANSFER $URL.sha256 $URL.sha256 $URL $URL.sha256 " 1 'rootimg.cpio.gz does not match'
}

@test 'an image received over UFTP while packimage replaces it matches the checksum file fetched before the request' {
    CHECKSUM_PLAN='ok other'
    SCRIPTS=$UFTP_SCRIPTS UFTP="xcat.uftp=1045 xcat.uftpfp=$FP"
    check_each_script 'packed image' "$URL.sha256 $TRANSFER $URL.sha256 " 0 'Received rootimg.cpio.gz over UFTP'
}

@test 'an unavailable listener is followed by an HTTP download without a wait' {
    rm "$FX/ack"
    SCRIPTS=$UFTP_SCRIPTS UFTP="xcat.uftp=1045 xcat.uftpfp=$FP"
    check_each_script 'packed image' "$URL.sha256 $TRANSFER $TRANSFER $URL $URL.sha256 " 0 'Cannot receive .*rootimg.cpio.gz over UFTP'
}

@test 'a checksum file that cannot be downloaded before the request is followed by an HTTP download' {
    CHECKSUM_PLAN=503
    SCRIPTS=$UFTP_SCRIPTS UFTP="xcat.uftp=1045 xcat.uftpfp=$FP"
    check_each_script 'packed image' "$URL.sha256 $URL $URL.sha256 " 0 'lists no SHA-256 checksum for rootimg.cpio.gz'
}

@test 'an initial ramdisk without the UFTP helper downloads the image over HTTP' {
    NO_UFTP_HELPER=1 SCRIPTS=$UFTP_SCRIPTS UFTP="xcat.uftp=1045 xcat.uftpfp=$FP"
    check_each_script 'packed image' "$URL.sha256 $URL $URL.sha256 " 0 'Cannot receive .*rootimg.cpio.gz over UFTP'
}

@test 'UFTP is not used for an image that is not checked' {
    rm "$FX/served/rootimg.cpio.gz.sha256"
    CMDLINE= SCRIPTS=$UFTP_SCRIPTS UFTP="xcat.uftp=1045 xcat.uftpfp=$FP"
    check_each_script 'packed image' "$URL " 0 'Cannot receive .*rootimg.cpio.gz over UFTP'
}

# Leave the legacy input and output paths usable, so a silent copy would succeed.
check_el10_handoff()
{
    local script=$1 image=${2:-rootimg.cpio.gz}
    local initrd_etc=(--tmpfs /etc --ro-bind "$FX/resolv.conf" /etc/resolv.conf)
    [ ! -d /etc/alternatives ] || initrd_etc+=(--ro-bind /etc/alternatives /etc/alternatives)
    mkdir -p "$FX/tree/etc/sysconfig/network-scripts" "$FX/tree/var/lib/dhclient" \
        "$FX/tree/.statelite" "$FX/tree/etc/init.d" "$FX/initrd-tmp" "$FX/hooks/initqueue" "$FX/newroot"
    printf 'existing lease\n' >"$FX/tree/var/lib/dhclient/dhclient-eth1.leases"
    printf 'existing configuration\n' >"$FX/tree/etc/sysconfig/network-scripts/ifcfg-eth1"
    printf 'lease for eth0\n' >"$FX/initrd-tmp/dhclient.eth0.lease"
    printf 'nameserver 192.0.2.53\n' >"$FX/resolv.conf"
    for tool in localdisk statelite; do
        printf '#!/bin/sh\nprintf "%%s\\n" %s >>/fx/init-scripts\n' "$tool" >"$FX/tree/etc/init.d/$tool"
        chmod +x "$FX/tree/etc/init.d/$tool"
    done
    printf '#!/bin/sh\nexit 0\n' >"$FX/bin/modprobe"
    chmod +x "$FX/bin/modprobe"
    (cd "$FX/tree" && find . | cpio -H newc -o 2>/dev/null | gzip -c) >"$FX/served/$image"
    (cd "$FX/served" && sha256sum "$image" >"$image.sha256")
    URL="http://192.0.2.1:80//install/netboot/img/$image"
    case "$script" in *xcat-prepivot.sh) cp -a "$FX/tree/." "$FX/newroot/" ;; esac
    KERNEL_ARGS='ifname=eth0:52:54:00:12:34:56'
    run_xcatroot "$script" bash \
        --bind "$FX/newroot" /sysroot --bind "$FX/initrd-tmp" /tmp --bind "$FX/hooks" /hooks \
        "${initrd_etc[@]}" --setenv hookdir /hooks \
        --setenv BASH_ENV /lib/dracut-lib.sh --setenv ifname eth0:52:54:00:12:34:56
    case "$script" in
        *xcat-prepivot.sh) ;;
        *) [ "$(cat "$FX/extracted")" = 'packed image' ] ;;
    esac
    cmp "$FX/resolv.conf" "$FX/newroot/etc/resolv.conf"
    [ -s "$FX/hooks/initqueue/xcat.sh" ]
    [ -f "$FX/hooks/initqueue/work" ]
    [ "$(find "$FX/newroot/var/lib/dhclient" -mindepth 1 -printf '%f\n')" = dhclient-eth1.leases ]
    [ "$(cat "$FX/newroot/var/lib/dhclient/dhclient-eth1.leases")" = 'existing lease' ]
    [ "$(find "$FX/newroot/etc/sysconfig/network-scripts" -mindepth 1 -printf '%f\n')" = ifcfg-eth1 ]
    [ "$(cat "$FX/newroot/etc/sysconfig/network-scripts/ifcfg-eth1")" = 'existing configuration' ]
    case "$script" in
        */statelite/*) [ "$(cat "$FX/init-scripts")" = "$(printf 'localdisk\nstatelite')" ] ;;
    esac
}

@test 'the EL10 stateless handoff leaves leases and ifcfg files unchanged' {
    check_el10_handoff xCAT-server/share/xcat/netboot/rh/dracut_105/stateless/xcatroot
}

@test 'the EL10 statelite image handoff leaves leases and ifcfg files unchanged' {
    check_el10_handoff xCAT-server/share/xcat/netboot/rh/dracut_105/statelite/xcatroot rootimg-statelite.gz
}

@test 'the EL10 statelite prepivot handoff leaves leases and ifcfg files unchanged' {
    check_el10_handoff xCAT-server/share/xcat/netboot/rh/dracut_105/statelite/xcat-prepivot.sh
}

@test 'the Ubuntu xcatroot reads its kernel arguments when systemd starts it without them' {
    # On a systemd initial ramdisk the kernel arguments reach init as variables, and init does
    # not pass them to dracut-initqueue, which runs xcatroot.
    run_xcatroot xCAT-server/share/xcat/netboot/ubuntu/dracut/xcatroot dash \
        --unsetenv imgurl --unsetenv XCAT --unsetenv rootimgchecksum
    [ "$(cat "$FX/extracted" 2>/dev/null)" = 'packed image' ]
    [ "$(tr '\n' ' ' <"$FX/downloads")" = "$URL.sha256 $URL $URL.sha256 " ]
}

@test 'the Ubuntu xcatroot writes resolv.conf from the networkd lease, so the node can resolve its server' {
    # dhclient wrote resolv.conf. systemd-networkd keeps the servers in its lease file only.
    mkdir -p "$FX/leases"
    printf 'ADDRESS=192.0.2.50\nDNS=192.0.2.53 192.0.2.54\nDOMAINNAME=cluster.example\n' >"$FX/leases/2"
    run_xcatroot xCAT-server/share/xcat/netboot/ubuntu/dracut/xcatroot dash \
        --setenv XCAT_NETWORKD_LEASES /fx/leases --setenv XCAT_RESOLV_CONF /fx/resolv.conf
    [ "$(cat "$FX/extracted" 2>/dev/null)" = 'packed image' ]
    [ "$(cat "$FX/resolv.conf")" = "$(printf 'search cluster.example\nnameserver 192.0.2.53\nnameserver 192.0.2.54')" ]
}

@test 'the Ubuntu xcatroot writes resolv.conf from the kernel command line when no lease names a server' {
    # An IPv6-only node takes a static ip=, so no DHCP lease carries a name server. debian.pm
    # passes the resolvers and the domain on the command line instead.
    KERNEL_ARGS='nameserver=2001:db8:147::1 nameserver=2001:db8:147::2 XCATDOMAIN=cluster.example'
    run_xcatroot xCAT-server/share/xcat/netboot/ubuntu/dracut/xcatroot dash \
        --setenv XCAT_NETWORKD_LEASES /fx/leases --setenv XCAT_RESOLV_CONF /fx/resolv.conf \
        --setenv XCAT_CMDLINE /fx/cmdline
    [ "$(cat "$FX/extracted" 2>/dev/null)" = 'packed image' ]
    [ "$(cat "$FX/resolv.conf")" = "$(printf 'search cluster.example\nnameserver 2001:db8:147::1\nnameserver 2001:db8:147::2')" ]
    [ "$(cat "$FX/newroot-resolv.conf")" = "$(cat "$FX/resolv.conf")" ]
}

@test 'the Ubuntu xcatroot adds the search domain to the resolv.conf that dracut wrote from nameserver=' {
    # dracut network-legacy turns nameserver= into a resolv.conf with no search line, and the
    # server name in imgurl is a short name.
    printf 'nameserver 2001:db8:147::1\n' >"$FX/resolv.conf"
    KERNEL_ARGS='nameserver=2001:db8:147::1 XCATDOMAIN=cluster.example'
    run_xcatroot xCAT-server/share/xcat/netboot/ubuntu/dracut/xcatroot dash \
        --setenv XCAT_NETWORKD_LEASES /fx/leases --setenv XCAT_RESOLV_CONF /fx/resolv.conf \
        --setenv XCAT_CMDLINE /fx/cmdline
    [ "$(cat "$FX/extracted" 2>/dev/null)" = 'packed image' ]
    [ "$(cat "$FX/resolv.conf")" = "$(printf 'search cluster.example\nnameserver 2001:db8:147::1')" ]
}

@test 'the Ubuntu xcatroot keeps a search line that resolv.conf already has' {
    printf 'search other.example\nnameserver 2001:db8:147::1\n' >"$FX/resolv.conf"
    KERNEL_ARGS='nameserver=2001:db8:147::1 XCATDOMAIN=cluster.example'
    run_xcatroot xCAT-server/share/xcat/netboot/ubuntu/dracut/xcatroot dash \
        --setenv XCAT_NETWORKD_LEASES /fx/leases --setenv XCAT_RESOLV_CONF /fx/resolv.conf \
        --setenv XCAT_CMDLINE /fx/cmdline
    [ "$(cat "$FX/resolv.conf")" = "$(printf 'search other.example\nnameserver 2001:db8:147::1')" ]
}

@test 'the Ubuntu xcatroot prefers the lease to the kernel command line' {
    mkdir -p "$FX/leases"
    printf 'DNS=192.0.2.53\nDOMAINNAME=lease.example\n' >"$FX/leases/2"
    KERNEL_ARGS='nameserver=2001:db8:147::1 XCATDOMAIN=cluster.example'
    run_xcatroot xCAT-server/share/xcat/netboot/ubuntu/dracut/xcatroot dash \
        --setenv XCAT_NETWORKD_LEASES /fx/leases --setenv XCAT_RESOLV_CONF /fx/resolv.conf \
        --setenv XCAT_CMDLINE /fx/cmdline
    [ "$(cat "$FX/resolv.conf")" = "$(printf 'search lease.example\nnameserver 192.0.2.53')" ]
}

@test 'the Ubuntu xcatroot keeps a resolv.conf that already names a server' {
    mkdir -p "$FX/leases"
    printf 'DNS=192.0.2.53\n' >"$FX/leases/2"
    printf 'nameserver 192.0.2.99\n' >"$FX/resolv.conf"
    run_xcatroot xCAT-server/share/xcat/netboot/ubuntu/dracut/xcatroot dash \
        --setenv XCAT_NETWORKD_LEASES /fx/leases --setenv XCAT_RESOLV_CONF /fx/resolv.conf
    [ "$(cat "$FX/extracted" 2>/dev/null)" = 'packed image' ]
    [ "$(cat "$FX/resolv.conf")" = 'nameserver 192.0.2.99' ]
}

@test 'the Ubuntu xcatroot gives the new root its resolv.conf in place of the resolver stub link' {
    # The image links resolv.conf to the systemd-resolved stub, which cannot resolve the short
    # name of the server. A copy through that link writes into the empty run directory.
    ln -s ../run/systemd/resolve/stub-resolv.conf "$FX/tree/etc/resolv.conf"
    (cd "$FX/tree" && find . | cpio -H newc -o 2>/dev/null | gzip -c) >"$FX/served/rootimg.cpio.gz"
    (cd "$FX/served" && sha256sum rootimg.cpio.gz >rootimg.cpio.gz.sha256)
    mkdir -p "$FX/leases"
    printf 'DNS=192.0.2.53\nDOMAINNAME=cluster.example\n' >"$FX/leases/2"
    run_xcatroot xCAT-server/share/xcat/netboot/ubuntu/dracut/xcatroot dash \
        --setenv XCAT_NETWORKD_LEASES /fx/leases --setenv XCAT_RESOLV_CONF /fx/resolv.conf
    [ "$(cat "$FX/extracted" 2>/dev/null)" = 'packed image' ]
    [ ! -L "$FX/newroot-resolv.conf" ]
    [ "$(cat "$FX/newroot-resolv.conf")" = "$(printf 'search cluster.example\nnameserver 192.0.2.53')" ]
}

@test 'the Ubuntu xcatroot names the node from its networkd lease when the image has no hostname' {
    # genimage leaves an empty hostname file, and systemd then names the node localhost.
    : >"$FX/tree/etc/hostname"
    (cd "$FX/tree" && find . | cpio -H newc -o 2>/dev/null | gzip -c) >"$FX/served/rootimg.cpio.gz"
    (cd "$FX/served" && sha256sum rootimg.cpio.gz >rootimg.cpio.gz.sha256)
    mkdir -p "$FX/leases"
    printf 'DNS=192.0.2.53\nHOSTNAME=node01.cluster.example\n' >"$FX/leases/2"
    run_xcatroot xCAT-server/share/xcat/netboot/ubuntu/dracut/xcatroot dash \
        --setenv XCAT_NETWORKD_LEASES /fx/leases --setenv XCAT_RESOLV_CONF /fx/resolv.conf
    [ "$(cat "$FX/extracted" 2>/dev/null)" = 'packed image' ]
    [ "$(cat "$FX/newroot-hostname")" = node01 ]
}

@test 'the Ubuntu xcatroot names a static IPv6 node from its ip= argument' {
    # A node with a static address has no lease, and the hostname field of ip= carries its name.
    : >"$FX/tree/etc/hostname"
    (cd "$FX/tree" && find . | cpio -H newc -o 2>/dev/null | gzip -c) >"$FX/served/rootimg.cpio.gz"
    (cd "$FX/served" && sha256sum rootimg.cpio.gz >rootimg.cpio.gz.sha256)
    mkdir -p "$FX/leases"
    KERNEL_ARGS='ip=[2001:db8::10]::[2001:db8::1]:64:node02:eth0:none'
    run_xcatroot xCAT-server/share/xcat/netboot/ubuntu/dracut/xcatroot dash \
        --setenv XCAT_NETWORKD_LEASES /fx/leases --setenv XCAT_RESOLV_CONF /fx/resolv.conf \
        --setenv XCAT_CMDLINE /fx/cmdline
    [ "$(cat "$FX/extracted" 2>/dev/null)" = 'packed image' ]
    [ "$(cat "$FX/newroot-hostname")" = node02 ]
}

@test 'the Ubuntu xcatroot prefers the lease name to the ip= argument' {
    : >"$FX/tree/etc/hostname"
    (cd "$FX/tree" && find . | cpio -H newc -o 2>/dev/null | gzip -c) >"$FX/served/rootimg.cpio.gz"
    (cd "$FX/served" && sha256sum rootimg.cpio.gz >rootimg.cpio.gz.sha256)
    mkdir -p "$FX/leases"
    printf 'HOSTNAME=node01.cluster.example\n' >"$FX/leases/2"
    KERNEL_ARGS='ip=[2001:db8::10]::[2001:db8::1]:64:node02:eth0:none'
    run_xcatroot xCAT-server/share/xcat/netboot/ubuntu/dracut/xcatroot dash \
        --setenv XCAT_NETWORKD_LEASES /fx/leases --setenv XCAT_RESOLV_CONF /fx/resolv.conf \
        --setenv XCAT_CMDLINE /fx/cmdline
    [ "$(cat "$FX/extracted" 2>/dev/null)" = 'packed image' ]
    [ "$(cat "$FX/newroot-hostname")" = node01 ]
}

@test 'the Ubuntu xcatroot keeps a hostname that the image sets' {
    printf 'fixed\n' >"$FX/tree/etc/hostname"
    (cd "$FX/tree" && find . | cpio -H newc -o 2>/dev/null | gzip -c) >"$FX/served/rootimg.cpio.gz"
    (cd "$FX/served" && sha256sum rootimg.cpio.gz >rootimg.cpio.gz.sha256)
    mkdir -p "$FX/leases"
    printf 'HOSTNAME=node01.cluster.example\n' >"$FX/leases/2"
    run_xcatroot xCAT-server/share/xcat/netboot/ubuntu/dracut/xcatroot dash \
        --setenv XCAT_NETWORKD_LEASES /fx/leases --setenv XCAT_RESOLV_CONF /fx/resolv.conf
    [ "$(cat "$FX/extracted" 2>/dev/null)" = 'packed image' ]
    [ "$(cat "$FX/newroot-hostname")" = fixed ]
}

# With systemd as /init (Leap 16, dracut 059 with network-manager), dracut runs xcatroot from a
# service, which gets no kernel argument in its environment. Each script reads imgurl itself.
@test 'every script reads imgurl from the kernel command line when its environment has none' {
    check_each_script 'packed image' "$URL.sha256 $URL $URL.sha256 " 0 '' --unsetenv imgurl
}
