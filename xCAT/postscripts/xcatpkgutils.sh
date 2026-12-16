#!/bin/sh
# EPL license http://www.eclipse.org/legal/epl-v10.html

# Shared POSIX shell helpers for the ospkgs and otherpkgs postscripts.

xcat_find_rpm_package_manager()
{
    if [ -x "${1:-/usr/bin}/dnf" ]; then
        printf '%s\n' dnf
    elif [ -x "${1:-/usr/bin}/yum" ]; then
        printf '%s\n' yum
    else
        return 1
    fi
}

# The xCAT repositories are unsigned, and an unattended node cannot answer a debconf prompt.
xcat_apt_get()
{
    DEBIAN_FRONTEND=noninteractive apt-get -y --allow-unauthenticated "$@"
}

# Keep the marker assignment last so callers know the whole library loaded.

xcat_is_el_modular_pkgdir()
{
    case "$1" in
        rhel[89]*|rhel1[0-9]*|rhels[89]*|rhels1[0-9]*|\
        centos[89]*|centos1[0-9]*|rocky[89]*|rocky1[0-9]*|\
        alma[89]*|alma1[0-9]*|almalinux[89]*|almalinux1[0-9]*|\
        ol[89]*|ol1[0-9]*)
            return 0
            ;;
    esac

    return 1
}

xcat_rpm_repository_policy()
{
    case "$1" in
        openeuler*)
            printf '%s\n' 'gpgcheck=1' 'skip_if_unavailable=False'
            printf 'gpgkey=%s\n' "${2:-file:///etc/pki/rpm-gpg/RPM-GPG-KEY-openEuler}"
            ;;
        *)
            printf '%s\n' 'gpgcheck=0' 'skip_if_unavailable=True'
            ;;
    esac
}

# xcat_otherpkgs_local_dir OTHERPKGDIR INSTALLDIR OSVER ARCH
# Prints the local otherpkgs directory, or nothing when there is none.
# An otherpkgdir that lists only URLs has no local directory.
xcat_otherpkgs_local_dir()
(
    set -f
    if [ -z "$1" ]; then
        case "$3" in
            ubuntu*) ;;
            *) printf '%s\n' "$2/post/otherpkgs/$3/$4" ;;
        esac
        exit 0
    fi
    local_dir=
    IFS=,
    for dir in $1; do
        case "$dir" in
            http*) ;;
            *) local_dir=$dir ;;
        esac
    done
    [ -z "$local_dir" ] || printf '%s\n' "$local_dir"
)

# xcat_otherpkgs_url_gpgkey OSVER URL [KEYFILE]
# Prints the gpgkey value of an otherpkgdir URL repository.
# On openEuler, repodata/repomd.xml.key is absent or is not the key that signs the packages.
xcat_otherpkgs_url_gpgkey()
{
    case "$1" in
        openeuler*)
            printf '%s' 'file:///etc/pki/rpm-gpg/RPM-GPG-KEY-openEuler'
            [ -z "$3" ] || printf ' file://%s' "$3"
            printf '\n'
            ;;
        *)
            printf '%s\n' "${2%/}/repodata/repomd.xml.key"
            ;;
    esac
}

xcat_dnf_strict()
{
    dnf --setopt=strict=1 '--setopt=*.skip_if_unavailable=False' '--setopt=*.gpgcheck=1' "$@"
}

xcat_dnf_scoped()
{
    xcat_dnf_strict '--disablerepo=*' "--enablerepo=$xcat_dnf_repositories" "$@"
}

# shellcheck disable=SC2034
XCATPKGUTILS_LOADED=1
