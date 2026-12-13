#!/bin/bash
set -euo pipefail

usage() {
    cat >&2 <<EOF
usage: test/workflow.sh <workflow.yml> <job> <tag> <artifact-dir>
Runs the v0l/apt-publish step of <job> in <workflow.yml> against a local repository, with
<artifact-dir> as the job's working directory (lay out the files as download-artifact would),
then checks that every .deb in it is installable with Debian 12 and 13 apt.
EOF
    exit 2
}
[[ $# == 4 ]] || usage
workflow=$(realpath "$1")
job=$2
tag=$3
artifacts=$(realpath "$4")
here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$here")
. "$here/stack.sh"

step=$(python3 "$here/step.py" "$workflow" "$job")
[[ -n $step ]] || fail "no v0l/apt-publish step in job $job of $workflow"
[[ $(jq -s length <<<"$step") == 1 ]] || fail "more than one v0l/apt-publish step in job $job"
echo "step: $(jq -c . <<<"$step")"

resolve() {
    local v=$1
    v=${v//'${{ github.event.inputs.tag || github.ref_name }}'/$tag}
    v=${v//'${{ github.ref_name }}'/$tag}
    v=${v//'${{ env.TAG }}'/$tag}
    [[ $v != *'${{'* || $v == *'secrets.'* ]] || fail "unresolved expression in step: $v"
    printf '%s' "$v"
}

project=$(resolve "$(jq -r '.with.project' <<<"$step")")
debs=$(resolve "$(jq -r '.with.debs' <<<"$step")")
user_expr=$(jq -r '.with.user // ""' <<<"$step")
pass_expr=$(jq -r '.with.password // ""' <<<"$step")
[[ $user_expr == '${{ secrets.APT_API_USER }}' ]] || fail "user is not the APT_API_USER secret: $user_expr"
[[ $pass_expr == '${{ secrets.APT_API_PASSWORD }}' ]] || fail "password is not the APT_API_PASSWORD secret: $pass_expr"
cond=$(jq -r '.if // ""' <<<"$step")
echo "project=$project debs=$debs if=${cond:-none}"

stack_start "$project"

run_step() {
    (cd "$artifacts" && INPUT_PROJECT=$project INPUT_DEBS=$debs APT_API_URL=$api APT_PUBLIC_URL=$public \
        APT_API_USER=$1 APT_API_PASSWORD=$2 "$root/action.sh" 2>&1)
}

out=$(run_step "" "")
has "::warning::apt publish of $project skipped" "$out" || fail "without secrets the step did not skip: $out"
pass "without the secrets the step warns and skips"

out=$(run_step "$project" "${pw_of[$project]}") || fail "publish: $out"
echo "$out"
fields() { dpkg-deb -f "$artifacts/$1" Package Version Architecture | awk '{printf "%s ", $2}'; }

mapfile -t files < <(cd "$artifacts" && shopt -s nullglob globstar && for p in $debs; do compgen -G "$p"; done)
[[ ${#files[@]} -gt 0 ]] || fail "no debs"
for f in "${files[@]}"; do
    read -r name ver arch <<<"$(fields "$f")"
    has "verified $name $ver $arch" "$out" || fail "$f not verified"
done
pass "${#files[@]} debs published and verified from the public side"

out=$(run_step "$project" "${pw_of[$project]}") || fail "republish: $out"
has "already published as" "$out" || fail "rerun is not a no-op: $out"
pass "rerunning the release job is a no-op"

names=$(for f in "${files[@]}"; do dpkg-deb -f "$artifacts/$f" Package; done | sort -u | paste -sd ' ')
for img in debian:bookworm-slim debian:trixie-slim; do
    out=$(client "$img" "apt-get update 2>&1; for n in $names; do apt-cache policy \$n | grep -E '^[a-z]|Candidate'; done")
    has "^[WE]:" "$out" && fail "$img: $out"
    for f in "${files[@]}"; do
        read -r name ver arch <<<"$(fields "$f")"
        [[ $arch == amd64 || $arch == all ]] || continue
        has "Candidate: $ver" "$(grep -A1 "^$name:" <<<"$out")" || fail "$img does not offer $name $ver: $out"
    done
    pass "$img: signed update with no warnings, $names offered at the released version"
done
echo "workflow dry run passed: $(basename "$workflow") job $job tag $tag"
