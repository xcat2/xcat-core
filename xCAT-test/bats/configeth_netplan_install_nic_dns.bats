#!/usr/bin/env bats
#
# configeth -s replaces the DHCP configuration of the install NIC with a static netplan
# drop-in. That drop-in sets dhcp4: false, so systemd-resolved also loses the name servers
# that DHCP gave the NIC. Without a nameservers: list the node resolves no names, and on
# Ubuntu 24.04 every later "curl https://<mn>" from the compute node fails.

load 'helpers/script_sandbox'

setup()
{
    local configeth xcatlib fn
    configeth="$(require_repo_file 'xCAT/postscripts/configeth')"
    xcatlib="$(require_repo_file 'xCAT/postscripts/xcatlib.sh')"
    LIB="${BATS_TEST_TMPDIR}/netplan.sh"
    extract_shell_function "$xcatlib" v4mask2prefix >"$LIB"
    for fn in netplan_file _netplan_touch _netplan_state _netplan_record _netplan_forget \
        _netplan_param_key _netplan_yaml_scalar _netplan_route_dest _netplan_render \
        netplan_reset_nic write_netplan_addr write_netplan_route write_netplan_dns \
        write_netplan_install_nic; do
        extract_shell_function "$configeth" "$fn" >>"$LIB" || {
            echo "configeth has no $fn" >&2
            return 1
        }
    done
    export NETPLAN_DIR="${BATS_TEST_TMPDIR}/netplan"
    mkdir -p "$NETPLAN_DIR"
}

# install_nic <dns> <search> -- print the drop-in written for ens3
install_nic()
{
    bash -c '
        str_default_token=default
        . "$1"
        write_netplan_install_nic ens3 192.168.224.22 255.255.255.0 192.168.224.1 "" "$2" "$3"
        cat "$NETPLAN_DIR/90-xcat-ens3.yaml"
    ' bash "$LIB" "$1" "$2"
}

@test "the static install NIC keeps its name servers and search domain" {
    run install_nic '192.168.224.1' 'xcat24.lab'
    [ "$status" -eq 0 ]
    printf '%s\n' "$output" | grep -qx '      dhcp4: false'
    printf '%s\n' "$output" | grep -qx '        - 192.168.224.22/24'
    printf '%s\n' "$output" | grep -qx '      nameservers:'
    printf '%s\n' "$output" | grep -qx '          - 192.168.224.1'
    printf '%s\n' "$output" | grep -qx '          - xcat24.lab'
}

@test "a comma-separated server list gives one entry per server" {
    run install_nic '192.0.2.1,192.0.2.2' ''
    [ "$status" -eq 0 ]
    printf '%s\n' "$output" | grep -qx '          - 192.0.2.1'
    printf '%s\n' "$output" | grep -qx '          - 192.0.2.2'
    [[ "$output" != *'search:'* ]]
}

@test "no name server and no domain writes no nameservers key" {
    run install_nic '' ''
    [ "$status" -eq 0 ]
    printf '%s\n' "$output" | grep -qx '      dhcp4: false'
    [[ "$output" != *'nameservers:'* ]]
}

# ---------------------------------------------------------------------------
# configeth -s end to end, on a sandboxed Debian root with a dhclient lease. The name servers and
# the search domain come from the lease first, and from NAMESERVERS and DOMAIN only where the
# lease has none.

# setup_node <lease options> -- a netplan node with a dhclient lease for ens3
setup_node()
{
    setup_script_sandbox awk sed grep tail head cat dirname uname tr mkdir mv cp rm ls cut tee \
        sort wc basename date env || return
    local f
    mkdir -p "$fixture/scripts" "$fixture/etc/netplan" "$fixture/etc/network" \
        "$fixture/var/lib/dhcp" || return
    for f in configeth xcatlib.sh nicutils.sh; do
        cp "$(require_repo_file "xCAT/postscripts/$f")" "$fixture/scripts/$f" || return
    done
    echo 13 >"$fixture/etc/debian_version"
    : >"$fixture/etc/network/interfaces"
    # Only what configeth -s asks of the system. ip answers nothing, so the lease is the only
    # source of the address.
    for f in netplan hostname logger systemctl ip; do
        printf '#!/bin/sh\nexit 0\n' >"$fixture/bin/$f"
    done
    chmod 0755 "$fixture/bin"/*
    add_lease 192.168.224.22 "$@"
}

# add_lease <address> <lease options> -- append a lease record for ens3. dhclient appends a
# record at each renewal, so the last record is the current lease.
add_lease()
{
    local address="$1"
    shift
    {
        echo 'lease {'
        echo '  interface "ens3";'
        echo "  fixed-address $address;"
        echo '  option subnet-mask 255.255.255.0;'
        echo '  option routers 192.168.224.1;'
        printf '%s\n' "$@"
        echo '}'
    } >>"$fixture/var/lib/dhcp/dhclient.ens3.leases"
}

# configeth_s <NAMESERVERS> <DOMAIN> -- run configeth -s ens3 and print the drop-in
configeth_s()
{
    run "${sandbox[@]}" --setenv NODE cn1 --setenv NAMESERVERS "$1" --setenv DOMAIN "$2" \
        timeout 30 bash -c 'bash /run/fixture/scripts/configeth -s ens3 >/dev/null 2>&1
            rc=$?; cat /etc/netplan/90-xcat-ens3.yaml; exit $rc'
}

@test "configeth -s takes the name servers and search domains from the lease" {
    setup_node '  option domain-name-servers 192.0.2.1,192.0.2.2;' \
        '  option domain-name "xcat24.lab";' \
        '  option domain-search "xcat24.lab", "other.lab";'
    configeth_s '' ''
    [ "$status" -eq 0 ]
    printf '%s\n' "$output" | grep -qx '      dhcp4: false'
    printf '%s\n' "$output" | grep -qx '          - 192.0.2.1'
    printf '%s\n' "$output" | grep -qx '          - 192.0.2.2'
    printf '%s\n' "$output" | grep -qx '          - xcat24.lab'
    printf '%s\n' "$output" | grep -qx '          - other.lab'
    [[ "$output" != *'"'* ]]
}

@test "configeth -s uses NAMESERVERS and DOMAIN only for what the lease does not carry" {
    setup_node '  option domain-name-servers 192.0.2.1;'
    configeth_s '192.0.2.53' 'site.lab'
    [ "$status" -eq 0 ]
    printf '%s\n' "$output" | grep -qx '          - 192.0.2.1'
    [[ "$output" != *'192.0.2.53'* ]]
    printf '%s\n' "$output" | grep -qx '          - site.lab'
}

@test "configeth -s uses NAMESERVERS and DOMAIN when the lease has no DNS options" {
    setup_node
    configeth_s '192.0.2.53' 'site.lab'
    [ "$status" -eq 0 ]
    printf '%s\n' "$output" | grep -qx '          - 192.0.2.53'
    printf '%s\n' "$output" | grep -qx '          - site.lab'
}

# An older lease with DNS options, then a renewal with other options.
setup_renewed_node()
{
    setup_node '  option domain-name-servers 198.51.100.53;' \
        '  option domain-name "old.test";' '  option domain-search "old.test";' || return
    add_lease 192.168.224.23 "$@"
}

@test "configeth -s ignores the DNS options of an older lease when the renewal has none" {
    setup_renewed_node
    configeth_s '192.0.2.99' 'fallback.test'
    [ "$status" -eq 0 ]
    printf '%s\n' "$output" | grep -qx '        - 192.168.224.23/24'
    printf '%s\n' "$output" | grep -qx '          - 192.0.2.99'
    printf '%s\n' "$output" | grep -qx '          - fallback.test'
    [[ "$output" != *'198.51.100.53'* ]]
    [[ "$output" != *'old.test'* ]]
}

@test "configeth -s takes the name servers of the renewal and DOMAIN for its missing domain" {
    setup_renewed_node '  option domain-name-servers 192.0.2.1;'
    configeth_s '192.0.2.99' 'fallback.test'
    [ "$status" -eq 0 ]
    printf '%s\n' "$output" | grep -qx '          - 192.0.2.1'
    printf '%s\n' "$output" | grep -qx '          - fallback.test'
    [[ "$output" != *'198.51.100.53'* ]]
    [[ "$output" != *'192.0.2.99'* ]]
    [[ "$output" != *'old.test'* ]]
}
