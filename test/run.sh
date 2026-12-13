#!/bin/bash
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$here")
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

mkdeb() {
    local name=$1 ver=$2 arch=$3 out=$4 payload=${5:-}
    local d=$t/src/$name-$ver-$arch-$RANDOM
    mkdir -p "$d/DEBIAN" "$d/usr/share/$name" "$out"
    echo "$name $ver $arch $payload" >"$d/usr/share/$name/v"
    printf 'Package: %s\nVersion: %s\nArchitecture: %s\nMaintainer: test <test@example.com>\nDescription: apt publish test\n' "$name" "$ver" "$arch" >"$d/DEBIAN/control"
    dpkg-deb -Zxz --root-owner-group -b "$d" "$out/${name}_${ver}_${arch}.deb" >/dev/null
}

client() {
    local img=$1
    shift
    docker run --rm --platform linux/amd64 --network "$net" -v "$t/site/key.gpg:/etc/apt/keyrings/test.gpg:ro" "$img" bash -c "
        rm -f /etc/apt/sources.list /etc/apt/sources.list.d/debian.sources
        printf 'Types: deb\nURIs: http://$net-web:8080\nSuites: stable\nComponents: main\nSigned-By: /etc/apt/keyrings/test.gpg\n' >/etc/apt/sources.list.d/test.sources
        $*"
}

action() {
    (cd "$t/ci" && INPUT_PROJECT=$1 INPUT_DEBS=$2 APT_API_USER=${3-} APT_API_PASSWORD=${4-} \
        APT_API_URL=$api APT_PUBLIC_URL=$public "$root/action.sh" 2>&1)
}

docker build -q -t "$image" "$here" >/dev/null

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
pw_a=$(openssl rand -hex 16)
pw_b=$(openssl rand -hex 16)
printf 'alpha:%s\nbeta:%s\n' "$(openssl passwd -6 "$pw_a")" "$(openssl passwd -6 "$pw_b")" >"$t/site/htpasswd"
chmod 644 "$t/site/htpasswd" "$t/aptly.conf"

docker network create "$net" >/dev/null
docker run -d --name "$net-aptly" --network "$net" --network-alias aptly --read-only --user 10001:10001 --cap-drop ALL \
    --tmpfs /run/gnupg:uid=10001,gid=10001,mode=700 --tmpfs /tmp \
    -v "$t/secret/secret.asc:/secrets/signing/secret.asc:ro" -v "$t/aptly.conf:/etc/aptly/aptly.conf:ro" \
    -v "$t/data:/data" "$image" >/dev/null
docker run -d --name "$net-web" --network "$net" --read-only --user 101:101 --cap-drop ALL --tmpfs /tmp \
    -v "$here/nginx.conf:/etc/nginx/nginx.conf:ro" -v "$t/site:/site:ro" -v "$t/data:/data:ro" \
    -p 127.0.0.1::8080 -p 127.0.0.1::8091 "$web" >/dev/null

api=http://$(docker port "$net-web" 8091 | head -n 1)
public=http://$(docker port "$net-web" 8080 | head -n 1)
for _ in $(seq 30); do [[ $(curl -s -o /dev/null -w '%{http_code}' -u "alpha:$pw_a" "$api/api/version") == 200 ]] && break; sleep 1; done
[[ $(curl -s -o /dev/null -w '%{http_code}' -u "alpha:$pw_a" "$api/api/version") == 200 ]] || { docker logs "$net-aptly"; fail "aptly did not start"; }
export APT_KEY_FPR=$fpr

mkdir -p "$t/ci/dist/x86_64" "$t/ci/dist/aarch64"
mkdeb alpha 1.0 amd64 "$t/ci/dist/x86_64"
mkdeb alpha 1.0 arm64 "$t/ci/dist/aarch64"
mkdeb alpha-data 1.0 all "$t/ci/dist/x86_64"

out=$(action alpha 'dist/**/*.deb')
has "::warning::apt publish of alpha skipped" "$out" || fail "missing password did not skip: $out"
[[ $(curl -s -u "alpha:$pw_a" "$api/api/repos" | jq length) == 0 ]] || fail "skip still created a repo"
pass "no password: the step warns and skips"

out=$(action alpha 'dist/**/*.deb' alpha wrong) && fail "wrong password accepted"
has "failed" "$out" || fail "wrong password: $out"
pass "wrong password fails the step"

out=$(action alpha 'dist/**/*.deb missing/*.deb' alpha "$pw_a") && fail "unmatched glob accepted"
has "nothing matches missing/\*.deb" "$out" || fail "unmatched glob: $out"
pass "a pattern that matches nothing fails the step"

out=$(action alpha "dist/**/*.deb" alpha "$pw_a") || fail "publish: $out"
has "verified alpha 1.0 amd64" "$out" && has "verified alpha 1.0 arm64" "$out" && has "verified alpha-data 1.0 all" "$out" || fail "publish not verified: $out"
pass "publish through basic auth, verified from the public side"

out=$(action alpha "dist/**/*.deb" alpha "$pw_a") || fail "republish: $out"
has "already published as" "$out" || fail "republish is not a no-op: $out"
pass "republish of the same files is a no-op"

mkdeb alpha 1.0 amd64 "$t/ci/bad" changed
out=$(action alpha "bad/*.deb" alpha "$pw_a") && fail "changed file with the same version accepted"
has "refusing" "$out" || fail "conflict: $out"
pass "same version with a different sha256 refused"

mkdeb beta 0.1 arm64 "$t/ci/beta"
out=$(action beta "dist/x86_64/alpha-data_1.0_all.deb" beta "$pw_b") && fail "package of another project accepted"
has "belongs to project alpha" "$out" || fail "cross project: $out"
out=$(action beta "beta/*.deb" beta "$pw_b") || fail "beta publish: $out"
pass "second project with its own user, package names stay per project"

mkdeb alpha 2.0 amd64 "$t/ci/v2"
action alpha "v2/*.deb" alpha "$pw_a" >/dev/null || fail "alpha 2.0"
want=$(sha256sum "$t/ci/v2/alpha_2.0_amd64.deb" | cut -d' ' -f1)
for img in debian:bookworm-slim debian:trixie-slim; do
    out=$(client "$img" 'apt-get update 2>&1; dpkg --add-architecture arm64; apt-get update >/dev/null 2>&1; apt-cache policy beta:arm64 | grep Candidate; cd /tmp && apt-get download alpha >/dev/null 2>&1 && sha256sum alpha_*.deb')
    has "^[WE]:" "$out" && fail "$img: $out"
    has "Candidate: 0.1" "$out" || fail "$img does not see beta: $out"
    has "$want  alpha_2.0_amd64.deb" "$out" || fail "$img downloaded a different alpha: $out"
    pass "$img: signed update with no warnings, sha256 matches"
done

export APT_API_URL=$api APT_PUBLIC_URL=$public APT_API_USER=alpha APT_API_PASSWORD=$pw_a
"$root/publish-apt.sh" rollback alpha >/dev/null 2>&1 || fail "rollback"
has "Candidate: 1.0" "$(client debian:trixie-slim 'apt-get update >/dev/null 2>&1; apt-cache policy alpha | grep Candidate')" || fail "rollback not visible"
pass "rollback of one project"

"$root/publish-apt.sh" remove beta >/dev/null 2>&1 || fail "remove"
[[ $(curl -s -u "alpha:$pw_a" "$api/api/repos" | jq -c 'map(.Name)') == '["alpha"]' ]] || fail "beta repo still there"
[[ $(curl -s -u "alpha:$pw_a" "$api/api/snapshots" | jq '[.[] | select(.Name | startswith("beta-"))] | length') == 0 ]] || fail "beta snapshots still there"
out=$(client debian:trixie-slim 'dpkg --add-architecture arm64; apt-get update >/dev/null 2>&1; apt-cache policy alpha beta:arm64')
has "Candidate: 1.0" "$out" || fail "alpha lost by the remove: $out"
has "Candidate: 0.1" "$out" && fail "beta still installable: $out"
pass "remove of a project leaves the others published"

echo "all apt-publish checks passed"
