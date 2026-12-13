# apt-publish

GitHub Action that publishes `.deb` files to the signed apt repository at `https://apt.v0l.io`.

It uploads the files through the publish API, adds them to the project's own repository, publishes a new snapshot of suite `stable`, then checks the result from the public side: the signing key fingerprint, the InRelease signature, the `Packages` hashes against the signed Release, and that every uploaded package is listed with the uploaded sha256.

## Use

```yaml
- uses: v0l/apt-publish@v1
  with:
    project: my-app
    debs: dist/*.deb
    user: ${{ secrets.APT_API_USER }}
    password: ${{ secrets.APT_API_PASSWORD }}
```

| input | default | |
|---|---|---|
| `project` | | Project name. A package name belongs to one project. |
| `debs` | | Files, directories or globs (`**` works), separated by spaces or newlines. A pattern that matches nothing fails the step. |
| `user`, `password` | empty | API credentials of the project. With no password the step prints a warning and skips, so forks and repositories without the secrets keep releasing. |
| `api-url` | `https://apt-api.v0l.io` | |
| `public-url` | `https://apt.v0l.io` | |

The runner needs bash, curl, jq, gpg, gpgv and dpkg-deb (all on `ubuntu-latest`).

Publishing is idempotent: the same file again is skipped, the same name, version and architecture with a different sha256 fails and asks for a version bump.

## Script

`publish-apt.sh` does the work and runs on its own with `APT_API_URL`, `APT_API_USER`, `APT_API_PASSWORD` in the environment:

```
publish-apt.sh <project> <dir-or-deb>...
publish-apt.sh history [project]
publish-apt.sh rollback <project> [snapshot]
publish-apt.sh switch <stable-snapshot>
publish-apt.sh cleanup
publish-apt.sh remove <project>
```

Every publish snapshots the project as `<project>-<UTC time>`, merges the newest snapshot of every project into `stable-<UTC time>` and switches the published suite to it. `rollback` goes back one snapshot for one project and leaves the others alone. The last 10 snapshots of each kind are kept.

## Installing from the repository

```
sudo install -d -m 0755 /etc/apt/keyrings
sudo curl -fsSL -o /etc/apt/keyrings/v0l-apt.gpg https://apt.v0l.io/key.gpg
sudo tee /etc/apt/sources.list.d/v0l.sources >/dev/null <<'EOF'
Types: deb
URIs: https://apt.v0l.io
Suites: stable
Components: main
Signed-By: /etc/apt/keyrings/v0l-apt.gpg
EOF
sudo apt update
```

Signing key fingerprint `EBFD D228 AEDE 5B57 FE22 BCA3 F965 A089 30C6 412F`.

## Test

`test/run.sh` starts aptly and nginx in Docker with a throwaway key and two users, then runs the action against them and checks the result with Debian 12 and 13 apt clients. It needs Docker, gpg, openssl, jq and dpkg-deb.
