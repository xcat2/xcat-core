#!/usr/bin/env bats
#
# doxcat starts rpc.statd in the Ubuntu Genesis image, and the daemon reads state that Debian
# puts in other places than EL.
#
# Debian builds nfs-utils with the state directory /var/lib/nfs, so rpc.statd and sm-notify
# read /var/lib/nfs/sm and /var/lib/nfs/sm.bak, not /var/lib/nfs/statd/sm. When the image
# carries neither, each daemon logs a failure at start.
#
# The test runs the module's install() against a fake build root and reads the paths it asks
# dracut to install.

load 'helpers/shell_source'

record_install()
{
    local module="$1"
    sysroot="${BATS_TEST_TMPDIR}/sysroot"
    log="${BATS_TEST_TMPDIR}/install.log"
    mkdir -p "$sysroot/etc"
    : >"$log"
    (
        for helper in dracut_install inst inst_simple inst_multiple inst_binary inst_script \
                      inst_symlink inst_dir inst_hook inst_rules instmods; do
            eval "$helper() { printf '%s\n' \"\$@\" >>'$log'; return 0; }"
        done
        command_not_found_handle() { return 0; }
        dfatal() { return 0; }
        moddir="${BATS_TEST_TMPDIR}"; hostonly=''; srcmods=''
        initdir="${BATS_TEST_TMPDIR}/image"; dracutsysrootdir="$sysroot"
        mkdir -p "$initdir/etc/chrony"
        printf 'pool ntp.ubuntu.com iburst\nkeyfile /etc/chrony/chrony.keys\nleapsectz right/UTC\n' \
            >"$initdir/etc/chrony/chrony.conf"
        . "$module" >/dev/null 2>&1 || true
        install >/dev/null 2>&1 || true
    )
}

@test "the ubuntu module gives rpc.statd and sm-notify the directories of the Debian state dir" {
    MODULE="$(require_repo_file 'xCAT-genesis-base/dracut_105/ubuntu/module-setup.sh')"
    sysroot="${BATS_TEST_TMPDIR}/sysroot"
    record_install "$MODULE"
    grep -qx '/var/lib/nfs/sm' "$log"
    grep -qx '/var/lib/nfs/sm.bak' "$log"
}
