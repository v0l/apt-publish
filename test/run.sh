#!/bin/bash
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$here")
. "$here/stack.sh"

mkdeb() {
    local name=$1 ver=$2 arch=$3 out=$4 payload=${5:-}
    local d=$t/src/$name-$ver-$arch-$RANDOM
    mkdir -p "$d/DEBIAN" "$d/usr/share/$name" "$out"
    echo "$name $ver $arch $payload" >"$d/usr/share/$name/v"
    printf 'Package: %s\nVersion: %s\nArchitecture: %s\nMaintainer: test <test@example.com>\nDescription: apt publish test\n' "$name" "$ver" "$arch" >"$d/DEBIAN/control"
    dpkg-deb -Zxz --root-owner-group -b "$d" "$out/${name}_${ver}_${arch}.deb" >/dev/null
}

action() {
    (cd "$t/ci" && INPUT_PROJECT=$1 INPUT_DEBS=$2 APT_API_USER=${3-} APT_API_PASSWORD=${4-} \
        APT_API_URL=$api APT_PUBLIC_URL=$public "$root/action.sh" 2>&1)
}

stack_start alpha beta
pw_a=${pw_of[alpha]}
pw_b=${pw_of[beta]}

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
