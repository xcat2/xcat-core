#!/usr/bin/env bats
#
# Drive getcert with openssl absent, and with a certificate key that is not ready yet.
# doxcat runs getcert in the foreground and ignores its status, so a wait with no bound stops
# the boot and prints nothing.

load 'helpers/genesis_sandbox'

write_stub()
{
    printf '#!/bin/sh\n%s\n' "$2" >"$fixture/bin/$1"
    chmod 0755 "$fixture/bin/$1"
}

setup()
{
    setup_genesis_sandbox getcert
    write_stub allowcred.awk 'exec sleep 3'
    write_stub hostname 'echo node1'
    write_stub logger 'echo "$@" >&2'
    write_stub sleep 'exec /bin/sleep "$@"'
}

run_getcert()
{
    local with_openssl="$1" limit="$2" csr_timeout="$3"
    if [ "$with_openssl" = 1 ]; then
        write_stub openssl '
[ "$1" = req ] || exit 0
echo req >> /run/fixture/req-count
echo "$OPENSSL_REQ_ERROR" >&2
exit 1'
    fi
    run timeout -k 2 "$limit" "${sandbox[@]}" \
        --setenv PATH /run/fixture/bin \
        --setenv GETCERT_CSR_TIMEOUT "$csr_timeout" \
        --setenv OPENSSL_REQ_ERROR "${OPENSSL_REQ_ERROR:-}" \
        /bin/bash /run/script 192.0.2.1:3001 </dev/null
}

@test "getcert stops and names openssl when the image ships none" {
    # The el10 legacy image ships no openssl.
    run_getcert 0 10 60
    [ "$status" -ne 124 ]
    [ "$status" -ne 0 ]
    [[ "$output" == *openssl* ]]
}

@test "getcert retries the certificate request, then gives up and names the key" {
    # doxcat writes /etc/xcat/certkey.pem in the background, so the first requests can fail.
    run_getcert 1 30 5
    [ "$status" -ne 124 ]
    [ "$status" -ne 0 ]
    [[ "$output" == *certkey.pem* ]]

    tries="$(grep -cx req "$fixture/req-count")"
    [ "$tries" -gt 1 ]
}

@test "the give up message repeats what openssl printed" {
    # OPENSSLDIR/openssl.cnf is absent more often than the key is broken, and the key is
    # usually intact. A message that names only certkey.pem sends the reader to the wrong file.
    OPENSSL_REQ_ERROR="Can't open \"/usr/lib/ssl/openssl.cnf\" for reading, No such file or directory"
    run_getcert 1 30 5
    [ "$status" -ne 124 ]
    [ "$status" -ne 0 ]
    [[ "$output" == *openssl.cnf* ]]
}
