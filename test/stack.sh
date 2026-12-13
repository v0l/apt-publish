#!/bin/bash

stack_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

web=nginxinc/nginx-unprivileged:1.30-alpine@sha256:f5116ed4606f3eb015dd4a8e28cb9b351476dc0ad4bc6e9f93b19cec130cdf03
image=apt-publish-test-aptly
t=$(mktemp -d /tmp/apt-publish-test.XXXX)
net=apt-publish-test-$$

stop() {
    docker rm -f "$net-aptly" "$net-web" >/dev/null 2>&1 || true
    docker network rm "$net" >/dev/null 2>&1 || true
    docker run --rm --user 0 -v "$t:/t" "$web" sh -c 'rm -rf /t/data /t/gnupg' >/dev/null 2>&1 || true
    rm -rf "$t"
}
trap stop EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok: $*"; }
has() { grep -q -- "$1" <<<"$2"; }

client() {
    local img=$1
    shift
    docker run --rm --platform linux/amd64 --network "$net" -v "$t/site/key.gpg:/etc/apt/keyrings/test.gpg:ro" "$img" bash -c "
        rm -f /etc/apt/sources.list /etc/apt/sources.list.d/debian.sources
        printf 'Types: deb\nURIs: http://$net-web:8080\nSuites: stable\nComponents: main\nSigned-By: /etc/apt/keyrings/test.gpg\n' >/etc/apt/sources.list.d/test.sources
        $*"
}

stack_start() {
    local users=("$@") u pw
    docker build -q -t "$image" "$stack_dir" >/dev/null
    mkdir -p "$t/gnupg" "$t/site" "$t/data" "$t/secret" "$t/ci"
    chmod 700 "$t/gnupg"
    chmod 777 "$t/data"
    GNUPGHOME=$t/gnupg gpg --batch --quiet --pinentry-mode loopback --passphrase '' --quick-gen-key 'apt publish test <test@example.com>' ed25519 sign 1d 2>/dev/null
    fpr=$(GNUPGHOME=$t/gnupg gpg --with-colons --list-keys | awk -F: '/^fpr/{print $10; exit}')
    GNUPGHOME=$t/gnupg gpg --batch --export "$fpr" >"$t/site/key.gpg"
    GNUPGHOME=$t/gnupg gpg --batch --armor --export-secret-keys "$fpr" >"$t/secret/secret.asc"
    GNUPGHOME=$t/gnupg gpgconf --kill all
    chmod 644 "$t/secret/secret.asc" "$t/site/key.gpg"
    printf '{"rootDir":"/data/aptly","architectures":["amd64","arm64","armhf"],"gpgProvider":"gpg2","gpgKeys":["%s"],"skipContentsPublishing":true,"skipBz2Publishing":true}\n' "$fpr" >"$t/aptly.conf"
    declare -gA pw_of=()
    : >"$t/site/htpasswd"
    for u in "${users[@]}"; do
        pw=$(openssl rand -hex 16)
        pw_of[$u]=$pw
        printf '%s:%s\n' "$u" "$(openssl passwd -6 "$pw")" >>"$t/site/htpasswd"
    done
    chmod 644 "$t/site/htpasswd" "$t/aptly.conf"

    docker network create "$net" >/dev/null
    docker run -d --name "$net-aptly" --network "$net" --network-alias aptly --read-only --user 10001:10001 --cap-drop ALL \
        --tmpfs /run/gnupg:uid=10001,gid=10001,mode=700 --tmpfs /tmp \
        -v "$t/secret/secret.asc:/secrets/signing/secret.asc:ro" -v "$t/aptly.conf:/etc/aptly/aptly.conf:ro" \
        -v "$t/data:/data" "$image" >/dev/null
    docker run -d --name "$net-web" --network "$net" --read-only --user 101:101 --cap-drop ALL --tmpfs /tmp \
        -v "$stack_dir/nginx.conf:/etc/nginx/nginx.conf:ro" -v "$t/site:/site:ro" -v "$t/data:/data:ro" \
        -p 127.0.0.1::8080 -p 127.0.0.1::8091 "$web" >/dev/null

    export api public
    api=http://$(docker port "$net-web" 8091 | head -n 1)
    public=http://$(docker port "$net-web" 8080 | head -n 1)
    u=${users[0]}
    for _ in $(seq 30); do [[ $(curl -s -o /dev/null -w '%{http_code}' -u "$u:${pw_of[$u]}" "$api/api/version") == 200 ]] && break; sleep 1; done
    [[ $(curl -s -o /dev/null -w '%{http_code}' -u "$u:${pw_of[$u]}" "$api/api/version") == 200 ]] || { docker logs "$net-aptly"; fail "aptly did not start"; }
    export APT_KEY_FPR=$fpr
}
