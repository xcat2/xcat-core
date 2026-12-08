#!/bin/bash
# Turn Apache HTTPS on or off on the management node for the REST API cases.
#
# Usage: restapi_ssl.sh setup|cleanup
#
# setup follows docs/source/advanced/restapi/restapi_setup: it enables mod_ssl and points the
# SSL virtual host at the xCAT server credential, which holds the key and the certificate.
# cleanup puts back the files that setup changed and turns off only what setup turned on.
#
# RESTAPI_SSL_ROOT prefixes every path the script reads or writes. The tests set it.

root=${RESTAPI_SSL_ROOT:-}
cred=/etc/xcat/cert/server-cred.pem

os_family() {
    local id id_like
    id=$(sed -n 's/^ID=//p' "$root/etc/os-release" | tr -d '"')
    id_like=$(sed -n 's/^ID_LIKE=//p' "$root/etc/os-release" | tr -d '"')
    case " $id $id_like " in
        *" debian "* | *" ubuntu "*) echo debian ;;
        *" suse "* | *" sles "* | *" opensuse "*) echo suse ;;
        *) echo redhat ;;
    esac
}

# The .xcattest-orig copy is what cleanup restores. Keep the first copy only, so a second setup
# does not save the edited file over the original.
use_xcat_cred() {
    local file=$1
    [ -f "$file.xcattest-orig" ] || cp -p "$file" "$file.xcattest-orig"
    sed -i -e "s|^\(\s*\)SSLCertificateFile.*$|\1SSLCertificateFile $cred|" \
        -e 's|^\(\s*SSLCertificateKeyFile.*\)$|#\1|' "$file"
}

restore() {
    local file=$1
    if [ -f "$file.xcattest-orig" ]; then mv -f "$file.xcattest-orig" "$file"; fi
}

# setup writes one line to the state file for each change it makes, and cleanup undoes only
# those. A setting that was on before setup stays on.
state_file() {
    case $1 in
        redhat) echo "$root/etc/httpd/xcattest-restapi-ssl.state" ;;
        *) echo "$root/etc/apache2/xcattest-restapi-ssl.state" ;;
    esac
}

note() {
    echo "$1" >>"$state"
}

made() {
    [ -f "$state" ] && grep -qx "$1" "$state"
}

# a2enmod and a2enflag on openSUSE keep their lists in /etc/sysconfig/apache2.
suse_sysconfig_has() {
    local file="$root/etc/sysconfig/apache2" value
    [ -f "$file" ] || return 1
    value=$(sed -n "s/^$1=\"\(.*\)\"\$/\1/p" "$file")
    case " $value " in *" $2 "*) return 0 ;; esac
    return 1
}

debian_enabled() {
    [ -e "$root/etc/apache2/$1" ] || [ -L "$root/etc/apache2/$1" ]
}

main() {
    local action=$1 family state
    family=$(os_family)
    state=$(state_file "$family")
    case "$family/$action" in
        redhat/setup)
            # openEuler is in this branch: it ships httpd and mod_ssl with the RHEL layout.
            if ! rpm -q mod_ssl >/dev/null 2>&1; then
                dnf install -y mod_ssl
                note mod_ssl
            fi
            use_xcat_cred "$root/etc/httpd/conf.d/ssl.conf"
            systemctl restart httpd
            ;;
        redhat/cleanup)
            restore "$root/etc/httpd/conf.d/ssl.conf"
            if made mod_ssl; then
                dnf remove -y mod_ssl
                # httpd.service wants httpd-init.service, which left with mod_ssl. Without a reload
                # systemd still runs the removed unit and it fails.
                systemctl daemon-reload
            fi
            rm -f "$state"
            systemctl restart httpd
            ;;
        suse/setup)
            if ! suse_sysconfig_has APACHE_MODULES ssl; then
                a2enmod ssl
                note module
            fi
            if ! suse_sysconfig_has APACHE_SERVER_FLAGS SSL; then
                a2enflag SSL
                note flag
            fi
            if [ ! -f "$root/etc/apache2/vhosts.d/vhost-ssl.conf" ]; then
                cp "$root/etc/apache2/vhosts.d/vhost-ssl.template" "$root/etc/apache2/vhosts.d/vhost-ssl.conf"
                note vhost
            fi
            use_xcat_cred "$root/etc/apache2/vhosts.d/vhost-ssl.conf"
            systemctl restart apache2
            ;;
        suse/cleanup)
            if made vhost; then
                rm -f "$root/etc/apache2/vhosts.d/vhost-ssl.conf" "$root/etc/apache2/vhosts.d/vhost-ssl.conf.xcattest-orig"
            else
                restore "$root/etc/apache2/vhosts.d/vhost-ssl.conf"
            fi
            if made flag; then a2disflag SSL; fi
            if made module; then a2dismod ssl; fi
            rm -f "$state"
            systemctl restart apache2
            ;;
        debian/setup)
            if ! debian_enabled mods-enabled/ssl.load; then
                a2enmod ssl
                note module
            fi
            if ! debian_enabled sites-enabled/default-ssl.conf; then
                a2ensite default-ssl
                note site
            fi
            use_xcat_cred "$root/etc/apache2/sites-available/default-ssl.conf"
            systemctl restart apache2
            ;;
        debian/cleanup)
            if made site; then a2dissite default-ssl; fi
            if made module; then a2dismod ssl; fi
            restore "$root/etc/apache2/sites-available/default-ssl.conf"
            rm -f "$state"
            systemctl restart apache2
            ;;
        *)
            echo "usage: $0 setup|cleanup" >&2
            return 2
            ;;
    esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    set -e
    main "$@"
fi
