FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0

ARG APTLY_VERSION=1.6.3
ARG APTLY_RELEASE_FINGERPRINT=78D6517AB92E22947F577996A0546A43624A8331

COPY aptly-repo.asc /etc/apt/keyrings/aptly.asc

RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates gpg; \
    test "$(gpg --show-keys --with-colons /etc/apt/keyrings/aptly.asc | awk -F: '/^fpr/{print $10; exit}')" = "$APTLY_RELEASE_FINGERPRINT"; \
    printf 'Types: deb\nURIs: http://repo.aptly.info/release\nSuites: trixie\nComponents: main\nSigned-By: /etc/apt/keyrings/aptly.asc\n' > /etc/apt/sources.list.d/aptly.sources; \
    apt-get update; \
    apt-get install -y --no-install-recommends "aptly=${APTLY_VERSION}" bzip2 xz-utils gpgv gpg-agent; \
    rm -rf /var/lib/apt/lists/*; \
    useradd --uid 10001 --user-group --home-dir /data --no-create-home --shell /usr/sbin/nologin aptly

COPY entrypoint.sh /usr/local/bin/entrypoint.sh

USER 10001:10001
ENV GNUPGHOME=/run/gnupg
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["aptly", "api", "serve", "-config=/etc/aptly/aptly.conf", "-listen=:8090"]
