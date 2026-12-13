#!/bin/bash
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
project=${INPUT_PROJECT:?project is required}

if [[ -z ${APT_API_PASSWORD:-} ]]; then
    echo "::warning::apt publish of $project skipped: no API password (set the APT_API_USER and APT_API_PASSWORD secrets)"
    exit 0
fi
[[ -n ${APT_API_USER:-} ]] || { echo "::error::APT_API_USER is empty while a password is set"; exit 1; }
echo "::add-mask::$APT_API_PASSWORD"

shopt -s nullglob globstar
read -r -d '' -a patterns <<<"${INPUT_DEBS:?debs is required}" || true
debs=()
for pattern in "${patterns[@]}"; do
    mapfile -t matched < <(compgen -G "$pattern" || true)
    [[ ${#matched[@]} -gt 0 ]] || { echo "::error::nothing matches $pattern"; exit 1; }
    debs+=("${matched[@]}")
done

"$here/publish-apt.sh" "$project" "${debs[@]}"
