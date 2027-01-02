#!/usr/bin/env bats
#
# restapi_ssl.sh cleanup must undo only what setup changed. An HTTPS setting that was on before
# setup must still be on after cleanup, and a setting that setup turned on must be off again.
#
# The Apache tools are shell functions that keep their state under the scratch root.

load helpers/shell_source

setup() {
    root="$BATS_TEST_TMPDIR/root"
    mkdir -p "$root/etc"
    export RESTAPI_SSL_ROOT="$root"
    source "$(repo_path xCAT-test/autotest/testcase/restapi/restapi_ssl.sh)"
    systemctl() { :; }
}

# --- openSUSE: a2enmod and a2enflag edit /etc/sysconfig/apache2 ---

sysconfig_words() {
    sed -n "s/^$1=\"\(.*\)\"\$/\1/p" "$root/etc/sysconfig/apache2"
}

has_word() {
    [[ " $(sysconfig_words "$1") " == *" $2 "* ]]
}

set_word() {
    local var=$1 word=$2 op=$3 value
    value=" $(sysconfig_words "$var") "
    value=${value// $word / }
    [ "$op" = del ] || value="$value $word"
    value=$(echo $value)
    sed -i "s/^$var=.*/$var=\"$value\"/" "$root/etc/sysconfig/apache2"
}

suse_fixture() {
    local modules=$1 flags=$2
    a2enmod() { set_word APACHE_MODULES "$1" add; }
    a2dismod() { set_word APACHE_MODULES "$1" del; }
    a2enflag() { set_word APACHE_SERVER_FLAGS "$1" add; }
    a2disflag() { set_word APACHE_SERVER_FLAGS "$1" del; }
    mkdir -p "$root/etc/sysconfig" "$root/etc/apache2/vhosts.d"
    printf 'ID="opensuse-leap"\nID_LIKE="suse opensuse"\n' >"$root/etc/os-release"
    printf 'APACHE_MODULES="%s"\nAPACHE_SERVER_FLAGS="%s"\n' "$modules" "$flags" \
        >"$root/etc/sysconfig/apache2"
    printf 'SSLCertificateFile /etc/apache2/ssl.crt/vhost-example.crt\n' \
        >"$root/etc/apache2/vhosts.d/vhost-ssl.template"
}

@test "openSUSE cleanup keeps the SSL module, flag and virtual host that were on before setup" {
    suse_fixture "actions alias ssl" "SSL"
    printf 'SSLCertificateFile /etc/apache2/ssl.crt/site.crt\n' >"$root/etc/apache2/vhosts.d/vhost-ssl.conf"
    main setup
    main cleanup
    has_word APACHE_MODULES ssl
    has_word APACHE_SERVER_FLAGS SSL
    [ "$(cat "$root/etc/apache2/vhosts.d/vhost-ssl.conf")" = 'SSLCertificateFile /etc/apache2/ssl.crt/site.crt' ]
}

@test "openSUSE cleanup turns off the SSL module, flag and virtual host that setup turned on" {
    suse_fixture "actions alias" ""
    main setup
    has_word APACHE_MODULES ssl
    has_word APACHE_SERVER_FLAGS SSL
    main cleanup
    run has_word APACHE_MODULES ssl
    [ "$status" -ne 0 ]
    run has_word APACHE_SERVER_FLAGS SSL
    [ "$status" -ne 0 ]
    [ ! -e "$root/etc/apache2/vhosts.d/vhost-ssl.conf" ]
}

# --- Debian and Ubuntu: a2enmod and a2ensite manage the *-enabled links ---

debian_fixture() {
    a2enmod() { touch "$root/etc/apache2/mods-enabled/$1.load"; }
    a2dismod() { rm -f "$root/etc/apache2/mods-enabled/$1.load"; }
    a2ensite() { touch "$root/etc/apache2/sites-enabled/$1.conf"; }
    a2dissite() { rm -f "$root/etc/apache2/sites-enabled/$1.conf"; }
    mkdir -p "$root/etc/apache2/"{mods-enabled,sites-enabled,sites-available}
    printf 'ID=ubuntu\nID_LIKE=debian\n' >"$root/etc/os-release"
    printf 'SSLCertificateFile /etc/ssl/certs/site.pem\n' \
        >"$root/etc/apache2/sites-available/default-ssl.conf"
}

@test "Debian cleanup keeps the SSL module and default-ssl site that were on before setup" {
    debian_fixture
    a2enmod ssl
    a2ensite default-ssl
    main setup
    main cleanup
    [ -e "$root/etc/apache2/mods-enabled/ssl.load" ]
    [ -e "$root/etc/apache2/sites-enabled/default-ssl.conf" ]
    [ "$(cat "$root/etc/apache2/sites-available/default-ssl.conf")" = 'SSLCertificateFile /etc/ssl/certs/site.pem' ]
}

@test "Debian cleanup turns off the SSL module and default-ssl site that setup turned on" {
    debian_fixture
    main setup
    [ -e "$root/etc/apache2/mods-enabled/ssl.load" ]
    [ -e "$root/etc/apache2/sites-enabled/default-ssl.conf" ]
    main cleanup
    [ ! -e "$root/etc/apache2/mods-enabled/ssl.load" ]
    [ ! -e "$root/etc/apache2/sites-enabled/default-ssl.conf" ]
}

# --- EL: dnf installs mod_ssl, rpm -q reports it ---

redhat_fixture() {
    dnf() { case $1 in install) touch "$root/mod_ssl.installed" ;; remove) rm -f "$root/mod_ssl.installed" ;; esac; }
    rpm() { [ "$1" = -q ] && [ -e "$root/$2.installed" ]; }
    mkdir -p "$root/etc/httpd/conf.d"
    printf 'ID="almalinux"\nID_LIKE="rhel centos fedora"\n' >"$root/etc/os-release"
    printf 'SSLCertificateFile /etc/pki/tls/certs/localhost.crt\n' >"$root/etc/httpd/conf.d/ssl.conf"
}

@test "EL cleanup keeps mod_ssl when it was installed before setup" {
    redhat_fixture
    touch "$root/mod_ssl.installed"
    main setup
    main cleanup
    [ -e "$root/mod_ssl.installed" ]
    [ "$(cat "$root/etc/httpd/conf.d/ssl.conf")" = 'SSLCertificateFile /etc/pki/tls/certs/localhost.crt' ]
}

@test "EL cleanup removes mod_ssl when setup installed it" {
    redhat_fixture
    main setup
    [ -e "$root/mod_ssl.installed" ]
    main cleanup
    [ ! -e "$root/mod_ssl.installed" ]
}
