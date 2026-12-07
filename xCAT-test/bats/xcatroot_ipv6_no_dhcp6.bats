#!/usr/bin/env bats
#
# A static IPv6 node must not take a second address from DHCPv6. The router advertisement on
# an xCAT IPv6 network sets the Managed flag, and systemd-networkd then starts DHCPv6 unless
# the netplan turns off router advertisements. The DUID of the booted system has no
# reservation, so the node gets a pool address, uses it as the source, and xcatd refuses it.

load 'helpers/shell_source'

setup()
{
    XCATROOT_SCRIPT="$(require_repo_file \
      'xCAT-server/share/xcat/netboot/ubuntu/dracut/xcatroot')"
    SNIPPET="${BATS_TEST_TMPDIR}/netplan.sh"
    extract_shell_function "$XCATROOT_SCRIPT" xcat_write_netplan >"$SNIPPET"
    YAML="${BATS_TEST_TMPDIR}/90-xcat.yaml"
}

write_netplan()
{
    (
        # shellcheck disable=SC1090
        . "$SNIPPET"
        xcat_write_netplan "$YAML" eth0 42:00:c0:a8:00:0a "$@"
    )
}

@test "the static IPv6 netplan turns off DHCPv6" {
    run write_netplan 2001:db8:147::10 64 2001:db8:147::1
    [ "$status" -eq 0 ]
    grep -qx '      dhcp6: false' "$YAML"
}

@test "the static IPv6 netplan turns off router advertisements" {
    run write_netplan 2001:db8:147::10 64 2001:db8:147::1
    [ "$status" -eq 0 ]
    grep -qx '      accept-ra: false' "$YAML"
}

@test "the static IPv6 netplan keeps the default route from the kernel command line" {
    run write_netplan 2001:db8:147::10 64 2001:db8:147::1
    [ "$status" -eq 0 ]
    grep -qx '      addresses: \[2001:db8:147::10/64\]' "$YAML"
    grep -qx '          via: 2001:db8:147::1' "$YAML"
}

@test "the DHCPv4 netplan is unchanged" {
    run write_netplan
    [ "$status" -eq 0 ]
    grep -qx '      dhcp4: true' "$YAML"
    ! grep -q 'accept-ra' "$YAML"
}
