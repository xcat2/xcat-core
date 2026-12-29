#!/bin/bash
set -eu
mount --make-rslave /
# mockbuild/ stands in for the mock Python package that the build loads.
export PYTHONPATH="$(dirname "$0")${PYTHONPATH:+:$PYTHONPATH}"
etc="$BUILD_FIXTURE/etc"
mkdir -p "$etc/mock" "$etc/yum.repos.d"
# machine-id as well: the build lock is an XCAT::NFSLock, and its ownership identity needs one.
for file in passwd group nsswitch.conf ld.so.cache machine-id; do
    [ ! -f "/etc/$file" ] || /bin/cp "/etc/$file" "$etc/$file"
done
/bin/cp "$BUILD_FIXTURE/os-release" "$etc/os-release"
# On EL8, /usr/bin/python3 resolves through /etc/alternatives.
if [ -L /etc/alternatives/python3 ]; then
    mkdir -p "$etc/alternatives"
    /bin/cp -P /etc/alternatives/python3 "$etc/alternatives/"
fi
mount --bind "$etc" /etc
mount --bind "$BUILD_FIXTURE/locks" /var/lock
if [ -d "$BUILD_FIXTURE/repos" ]; then
    mount --bind "$BUILD_FIXTURE/repos" /etc/yum.repos.d
fi
if [ -d "$BUILD_FIXTURE/mock" ]; then
    mount --bind "$BUILD_FIXTURE/mock" /etc/mock
fi
exec "$@"
