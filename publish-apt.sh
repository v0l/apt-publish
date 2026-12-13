#!/bin/bash
set -euo pipefail

API=${APT_API_URL:-}
PUBLIC=${APT_PUBLIC_URL:-https://apt.v0l.io}
FPR=${APT_KEY_FPR:-EBFDD228AEDE5B57FE22BCA3F965A08930C6412F}
KEEP=${APT_KEEP_SNAPSHOTS:-10}
DIST=stable
COMPONENT=main
OWNER=v0l
ARCHS='["amd64","arm64","armhf"]'
STAMP='[0-9]{8}T[0-9]{9}Z'
RESERVED='^(rollback|switch|history|cleanup|remove|stable.*)$'

usage() {
    cat >&2 <<EOF
usage: publish-apt.sh <project> <dir-or-deb>...
       publish-apt.sh history [project]
       publish-apt.sh rollback <project> [snapshot]
       publish-apt.sh switch <stable-snapshot>
       publish-apt.sh cleanup
       publish-apt.sh remove <project>
env:   APT_API_URL (required), APT_API_USER, APT_API_PASSWORD, APT_PUBLIC_URL, APT_KEY_FPR, APT_KEEP_SNAPSHOTS
EOF
    exit 2
}

die() { echo "publish-apt: $*" >&2; exit 1; }
log() { echo "publish-apt: $*" >&2; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

auth_config() {
    [[ -n ${APT_API_USER:-} ]] || return 0
    printf 'user = "%s:%s"\n' "$APT_API_USER" "${APT_API_PASSWORD:?APT_API_PASSWORD is required with APT_API_USER}"
}

api() {
    local method=$1 path=$2 code
    shift 2
    code=$(curl -sS -m 900 -X "$method" -K <(auth_config) -o "$work/body" -w '%{http_code}' "$@" "$API$path") || die "$method $path: request failed"
    cat "$work/body"
    case $code in
        2??) return 0 ;;
        404) return 4 ;;
        409) return 9 ;;
        *) return 1 ;;
    esac
}

api_ok() {
    local method=$1 path=$2
    api "$@" || die "$method $path failed: $(head -c 2000 "$work/body")"
}

api_json() {
    local method=$1 path=$2 body=$3
    api_ok "$method" "$path" -H 'Content-Type: application/json' --data-binary "$body"
}

now() { date -u +%Y%m%dT%H%M%S%3NZ; }

check_project() {
    [[ $1 =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "bad project name '$1'"
    [[ ! $1 =~ $RESERVED ]] || die "project name '$1' is reserved"
}

current_merged() {
    local body rc=0
    body=$(api GET "/api/publish/:./$DIST") || rc=$?
    case $rc in
        0) jq -r '.Sources[0].Name' <<<"$body" ;;
        4) echo "" ;;
        *) die "GET /api/publish/:./$DIST failed: $(head -c 2000 "$work/body")" ;;
    esac
}

merged_sources() {
    [[ -n $1 ]] || return 0
    api_ok GET "/api/snapshots/$1" | jq -r '.Description' | sed -n 's/^Merged from sources: //p' | grep -o "'[^']*'" | tr -d "'" || true
}

project_of() { sed -E "s/-$STAMP\$//" <<<"$1"; }

publish_merged() {
    local merged=$1 cur=$2
    if [[ -z $cur ]]; then
        api_json POST "/api/publish/:." "$(jq -nc --arg s "$merged" --arg d "$DIST" --arg o "$OWNER" --argjson a "$ARCHS" \
            '{SourceKind:"snapshot", Sources:[{Component:"main", Name:$s}], Distribution:$d, Origin:$o, Label:$o, Architectures:$a, AcquireByHash:true, Signing:{}}')" >/dev/null
    else
        api_json PUT "/api/publish/:./$DIST" "$(jq -nc --arg s "$merged" '{Snapshots:[{Component:"main", Name:$s}], AcquireByHash:true, Signing:{}}')" >/dev/null
    fi
}

merge_and_switch() {
    local project=$1 snap=$2 attempt cur merged sources
    for attempt in 1 2 3 4 5; do
        cur=$(current_merged)
        sources=$( { merged_sources "$cur" | while read -r s; do [[ $(project_of "$s") == "$project" ]] || echo "$s"; done; [[ -z $snap ]] || echo "$snap"; } | sort)
        [[ -n $sources ]] || die "nothing to publish"
        merged=$DIST-$(now)
        api_json POST "/api/snapshots/$merged/merge?no-remove=1" "$(jq -nc --arg s "$sources" '{Sources: ($s | split("\n"))}')" >/dev/null
        if [[ $(current_merged) != "$cur" ]]; then
            log "publish changed under us, retrying ($attempt)"
            api DELETE "/api/snapshots/$merged" >/dev/null || true
            continue
        fi
        publish_merged "$merged" "$cur"
        log "published $merged from: $(tr '\n' ' ' <<<"$sources")"
        return 0
    done
    die "could not switch the publish after 5 attempts"
}

query_packages() {
    local repo=$1 q=$2
    api_ok GET "/api/repos/$repo/packages" -G --data-urlencode "q=$q" --data-urlencode format=details
}

ensure_repo() {
    local project=$1
    api GET "/api/repos/$project" >/dev/null && return 0
    [[ $? == 4 ]] || die "GET /api/repos/$project failed: $(head -c 2000 "$work/body")"
    api_json POST /api/repos "$(jq -nc --arg n "$project" --arg d "$DIST" '{Name:$n, Comment:("packages of " + $n), DefaultDistribution:$d, DefaultComponent:"main"}')" >/dev/null
    log "created repo $project"
}

collect_debs() {
    local arg
    for arg in "$@"; do
        if [[ -d $arg ]]; then
            find "$arg" -maxdepth 1 -type f -name '*.deb' | sort
        elif [[ -f $arg && $arg == *.deb ]]; then
            echo "$arg"
        else
            die "not a .deb or directory: $arg"
        fi
    done
}

verify() {
    local -n want=$1
    local g=$work/gnupg arch file sha line want_sha name ver pkgarch got
    install -d -m 700 "$g"
    curl -fsS -m 60 -o "$work/key.gpg" "$PUBLIC/key.gpg" || die "cannot fetch $PUBLIC/key.gpg"
    [[ $(GNUPGHOME=$g gpg --batch --with-colons --show-keys "$work/key.gpg" 2>/dev/null | awk -F: '/^fpr/{print $10; exit}') == "$FPR" ]] || die "$PUBLIC/key.gpg is not $FPR"
    curl -fsS -m 60 -H 'Cache-Control: no-cache' -o "$work/InRelease" "$PUBLIC/dists/$DIST/InRelease" || die "cannot fetch InRelease"
    gpgv --quiet --keyring "$work/key.gpg" --output "$work/Release" "$work/InRelease" 2>"$work/gpgv.log" || die "InRelease signature check failed: $(cat "$work/gpgv.log")"
    for line in "${want[@]}"; do
        read -r name ver pkgarch want_sha <<<"$line"
        arch=$pkgarch
        [[ $arch != all ]] || arch=amd64
        file=$COMPONENT/binary-$arch/Packages
        sha=$(awk -v f="$file" '/^SHA256:/{s=1; next} /^[^ ]/{s=0} s && $3==f {print $1}' "$work/Release")
        [[ -n $sha ]] || die "$file is not in the signed Release"
        curl -fsS -m 300 -o "$work/Packages" "$PUBLIC/dists/$DIST/$file" || die "cannot fetch $file"
        [[ $(sha256sum "$work/Packages" | cut -d' ' -f1) == "$sha" ]] || die "$file does not match the signed Release"
        got=$(awk -v n="$name" -v v="$ver" -v a="$pkgarch" 'BEGIN{RS=""; FS="\n"} {p=""; ver=""; ar=""; s=""; for(i=1;i<=NF;i++){split($i, kv, ": "); if(kv[1]=="Package")p=kv[2]; if(kv[1]=="Version")ver=kv[2]; if(kv[1]=="Architecture")ar=kv[2]; if(kv[1]=="SHA256")s=kv[2]} if(p==n && ver==v && ar==a) print s}' "$work/Packages")
        [[ $got == "$want_sha" ]] || die "$name $ver $pkgarch is not listed in $file with sha256 $want_sha"
        log "verified $name $ver $pkgarch in $file"
    done
}

cleanup() {
    local names cur keep_sources s project
    names=$(api_ok GET /api/snapshots | jq -r '.[].Name' | sort)
    cur=$(current_merged)
    keep_sources=$(merged_sources "$cur")
    grep -E "^$DIST-$STAMP\$" <<<"$names" | head -n -"$KEEP" | while read -r s; do
        [[ -n $s && $s != "$cur" ]] || continue
        api DELETE "/api/snapshots/$s" >/dev/null && log "dropped $s" || true
    done
    grep -E -- "-$STAMP\$" <<<"$names" | grep -Ev "^$DIST-" | while read -r s; do project_of "$s"; done | sort -u | while read -r project; do
        grep -E "^$project-$STAMP\$" <<<"$names" | head -n -"$KEEP" | while read -r s; do
            [[ -n $s ]] && ! grep -qx "$s" <<<"$keep_sources" || continue
            api DELETE "/api/snapshots/$s" >/dev/null && log "dropped $s" || true
        done
    done
    api_ok POST /api/db/cleanup >/dev/null
}

history() {
    local filter=${1:-} cur sources s mark
    cur=$(current_merged)
    sources=$(merged_sources "$cur")
    api_ok GET /api/snapshots | jq -r '.[] | "\(.Name)\t\(.CreatedAt)\t\(.Description)"' | sort | while IFS=$'\t' read -r s created desc; do
        if [[ -n $filter ]]; then
            [[ $s =~ ^$filter-$STAMP$ ]] || continue
        fi
        mark=" "
        if [[ $s == "$cur" ]] || grep -qx "$s" <<<"$sources"; then mark="*"; fi
        printf '%s %s  %s  %s\n' "$mark" "$s" "$created" "$desc"
    done
}

rollback() {
    local project=$1 target=${2:-} current all
    check_project "$project"
    current=$(merged_sources "$(current_merged)" | while read -r s; do [[ $(project_of "$s") == "$project" ]] && echo "$s"; done || true)
    all=$(api_ok GET /api/snapshots | jq -r '.[].Name' | grep -E "^$project-$STAMP\$" | sort || true)
    if [[ -z $target ]]; then
        [[ -n $current ]] || die "$project is not published"
        target=$(grep -B1 -x "$current" <<<"$all" | head -n 1)
        [[ -n $target && $target != "$current" ]] || die "no snapshot of $project older than $current"
    fi
    grep -qx "$target" <<<"$all" || die "no snapshot $target for $project"
    merge_and_switch "$project" "$target"
    log "$project rolled back from ${current:-nothing} to $target"
}

switch_to() {
    local target=$1 cur
    [[ $target =~ ^$DIST-$STAMP$ ]] || die "not a $DIST snapshot: $target"
    api_ok GET "/api/snapshots/$target" >/dev/null
    cur=$(current_merged)
    publish_merged "$target" "$cur"
    log "published $target"
}

remove_project() {
    local project=$1 cur s rc=0 mine all srcs
    check_project "$project"
    api GET "/api/repos/$project" >/dev/null || rc=$?
    [[ $rc == 0 ]] || die "no repo $project"
    cur=$(current_merged)
    srcs=$(merged_sources "$cur")
    mine=$(grep -E "^$project-$STAMP\$" <<<"$srcs" || true)
    if [[ -n $mine ]]; then
        merge_and_switch "$project" ""
        cur=$(current_merged)
    fi
    all=$(api_ok GET /api/snapshots | jq -r '.[].Name' | sort)
    for s in $(grep -E "^$DIST-$STAMP\$" <<<"$all" || true); do
        [[ $s != "$cur" ]] || continue
        srcs=$(merged_sources "$s")
        grep -qE "^$project-$STAMP\$" <<<"$srcs" || continue
        api_ok DELETE "/api/snapshots/$s?force=1" >/dev/null
        log "dropped $s"
    done
    for s in $(grep -E "^$project-$STAMP\$" <<<"$all" || true); do
        api_ok DELETE "/api/snapshots/$s?force=1" >/dev/null
        log "dropped $s"
    done
    api_ok DELETE "/api/repos/$project?force=1" >/dev/null
    api_ok POST /api/db/cleanup >/dev/null
    log "removed project $project"
}

publish() {
    local project=$1 deb name ver arch sha found other repos snap dir repo_refs pub_refs current exists=0
    shift
    check_project "$project"
    mapfile -t debs < <(collect_debs "$@")
    [[ ${#debs[@]} -gt 0 ]] || die "no .deb files given"
    repos=$(api_ok GET /api/repos | jq -r '.[].Name')
    grep -qx "$project" <<<"$repos" && exists=1
    repos=$(grep -vx "$project" <<<"$repos" || true)
    dir=$project-$(now)-$$
    local -a checks=() upload=()
    for deb in "${debs[@]}"; do
        name=$(dpkg-deb -f "$deb" Package)
        ver=$(dpkg-deb -f "$deb" Version)
        arch=$(dpkg-deb -f "$deb" Architecture)
        sha=$(sha256sum "$deb" | cut -d' ' -f1)
        for other in $repos; do
            [[ $(query_packages "$other" "Name (= $name)" | jq length) == 0 ]] || die "package $name belongs to project $other"
        done
        found=""
        [[ $exists == 0 ]] || found=$(query_packages "$project" "Name (= $name), \$Version (= $ver), \$Architecture (= $arch)" | jq -r '.[].SHA256')
        if [[ -n $found && $found != "$sha" ]]; then
            die "$name $ver $arch is already published with sha256 $found, refusing $deb ($sha): bump the version"
        fi
        checks+=("$name $ver $arch $sha")
        if [[ -n $found ]]; then
            log "$name $ver $arch already in $project, skipping upload"
        else
            upload+=(-F "file=@$deb")
        fi
    done
    [[ $exists == 1 ]] || ensure_repo "$project"
    if [[ ${#upload[@]} -gt 0 ]]; then
        api_ok POST "/api/files/$dir" "${upload[@]}" >/dev/null
        local result
        result=$(api_ok POST "/api/repos/$project/file/$dir")
        api DELETE "/api/files/$dir" >/dev/null || true
        if [[ $(jq '.FailedFiles | length' <<<"$result") != 0 ]]; then
            die "aptly refused: $(jq -c '{FailedFiles, Warnings: .Report.Warnings}' <<<"$result")"
        fi
        jq -r '.Report.Added[]?' <<<"$result" | while read -r l; do log "$l"; done
    fi
    current=$(merged_sources "$(current_merged)" | while read -r s; do [[ $(project_of "$s") == "$project" ]] && echo "$s"; done || true)
    repo_refs=$(api_ok GET "/api/repos/$project/packages" | jq -r '.[]' | sort)
    pub_refs=""
    [[ -z $current ]] || pub_refs=$(api_ok GET "/api/snapshots/$current/packages" | jq -r '.[]' | sort)
    if [[ -n $current && $repo_refs == "$pub_refs" ]]; then
        log "$project is already published as $current"
    else
        snap=$project-$(now)
        api_json POST "/api/repos/$project/snapshots" "$(jq -nc --arg n "$snap" '{Name:$n}')" >/dev/null
        log "snapshot $snap"
        merge_and_switch "$project" "$snap"
    fi
    verify checks
    cleanup
}

[[ $# -ge 1 ]] || usage
[[ -n $API ]] || die "APT_API_URL is required"
API=${API%/}
PUBLIC=${PUBLIC%/}
case $1 in
    history) [[ $# -le 2 ]] || usage; history "${2:-}" ;;
    rollback) [[ $# -ge 2 && $# -le 3 ]] || usage; rollback "$2" "${3:-}" ;;
    switch) [[ $# == 2 ]] || usage; switch_to "$2" ;;
    cleanup) [[ $# == 1 ]] || usage; cleanup ;;
    remove) [[ $# == 2 ]] || usage; remove_project "$2" ;;
    -h|--help) usage ;;
    *) [[ $# -ge 2 ]] || usage; publish "$@" ;;
esac
