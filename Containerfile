ARG BASE_IMAGE=rockylinux:8
FROM ${BASE_IMAGE}

ARG GCC_TOOLSET=

LABEL org.opencontainers.image.title="EL RPM Build-and-Serve Appliance" \
      org.opencontainers.image.description="Builds pinned OpenSSL/httpd RPMs and serves the yum repo"

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

RUN set -euo pipefail; \
    . /etc/os-release; \
    ID="${ID:-}"; \
    EL_MAJOR="${VERSION_ID%%.*}"; \
    ARCH="$(rpm --eval '%{_arch}')"; \
    if [[ "$ID" == "centos" ]]; then \
        echo "ERROR: CentOS 8 is EOL and unsupported; use rockylinux:8 or almalinux:8" >&2; \
        exit 1; \
    fi; \
    case "${EL_MAJOR}:${ID}" in \
        8:rocky|8:almalinux|8:rhel|9:rocky|9:almalinux|9:rhel|10:rocky|10:almalinux|10:rhel) ;; \
        *) echo "ERROR: unsupported EL base image: ID=${ID} VERSION_ID=${VERSION_ID:-}" >&2; exit 1 ;; \
    esac; \
    if [[ -n "$GCC_TOOLSET" && ! "$GCC_TOOLSET" =~ ^gcc-toolset-[0-9]+$ ]]; then \
        echo "ERROR: invalid GCC_TOOLSET=${GCC_TOOLSET}" >&2; exit 1; \
    fi; \
    printf 'EL_MAJOR=%s\nBASE_ID=%s\nARCH=%s\nGCC_TOOLSET=%s\n' \
        "$EL_MAJOR" "$ID" "$ARCH" "$GCC_TOOLSET" > /etc/appliance-el.env; \
    dnf install -y dnf-plugins-core; \
    case "${EL_MAJOR}:${ID}" in \
        8:rocky|8:almalinux) DEVEL_REPO=powertools ;; \
        8:rhel) DEVEL_REPO="codeready-builder-for-rhel-8-${ARCH}-rpms" ;; \
        9:*|10:*) DEVEL_REPO=crb ;; \
    esac; \
    if [[ "${EL_MAJOR}:${ID}" == "8:rhel" ]]; then \
        command -v subscription-manager >/dev/null 2>&1 || { \
            echo "ERROR: RHEL UBI requires host entitlement/subscription for ${DEVEL_REPO}" >&2; exit 1; }; \
        subscription-manager repos --enable "$DEVEL_REPO"; \
    else \
        if ! dnf repolist --all | awk '{print $1}' | grep -qx "$DEVEL_REPO"; then \
            echo "ERROR: expected devel repo '${DEVEL_REPO}' not found in 'dnf repolist --all'" >&2; \
            dnf repolist --all >&2; exit 1; \
        fi; \
        dnf config-manager --set-enabled "$DEVEL_REPO"; \
    fi; \
    if ! dnf repolist --enabled | awk '{print $1}' | grep -qx "$DEVEL_REPO"; then \
        echo "ERROR: devel repo '${DEVEL_REPO}' is not enabled" >&2; exit 1; \
    fi; \
    dnf install -y \
        rpm-build redhat-rpm-config gcc gcc-c++ make \
        autoconf automake libtool pkgconf-pkg-config \
        perl perl-IPC-Cmd python3 \
        pcre2-devel expat-devel libnghttp2-devel zlib-devel zlib ca-certificates \
        git curl util-linux createrepo_c \
        bash findutils gzip tar diffutils which; \
    if [[ -n "$GCC_TOOLSET" ]]; then \
        dnf install -y "$GCC_TOOLSET"; \
    fi; \
    id -u builder >/dev/null 2>&1 || useradd -r -M -u 10001 -s /sbin/nologin builder; \
    id -u web     >/dev/null 2>&1 || useradd -r -M -u 10002 -s /sbin/nologin web; \
    mkdir -p /config /data /data/.run; \
    chown web:web /data/.run; \
    dnf clean all; \
    rm -rf /var/cache/dnf

COPY config/build.conf.example /etc/appliance-build.conf.example
COPY src/entrypoint/appliance-entrypoint /usr/local/sbin/appliance-entrypoint
COPY src/entrypoint/lib/ /usr/local/lib/appliance/lib/
COPY specs/ /usr/local/lib/appliance/specs/

RUN chmod 0755 /usr/local/sbin/appliance-entrypoint \
               /usr/local/lib/appliance/lib/*.sh

STOPSIGNAL SIGWINCH

ENTRYPOINT ["/usr/local/sbin/appliance-entrypoint"]
