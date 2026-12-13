#!/bin/bash
set -euo pipefail

install -d -m 700 "$GNUPGHOME"
gpg --batch --quiet --import /secrets/signing/secret.asc
install -d -m 755 /data/aptly /data/aptly/public
exec "$@"
