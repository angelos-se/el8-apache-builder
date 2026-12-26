#!/usr/bin/env bash
# Shared helpers for the EL RPM appliance. Sourced by appliance-entrypoint.
# Requires: set -euo pipefail

readonly IMAGE_DIR=/usr/local/lib/appliance
readonly IMAGE_LIB_DIR="${IMAGE_DIR}/lib"
readonly IMAGE_SPECS_DIR="${IMAGE_DIR}/specs"
readonly CONFIG_FILE=/config/build.conf
readonly CONFIG_TLS_CERT=/config/tls.crt
readonly CONFIG_TLS_KEY=/config/tls.key
readonly DATA_DIR=/data
readonly STATE_DIR="${DATA_DIR}/.state"
readonly MANIFEST_FILE="${STATE_DIR}/manifest"
readonly LOCK_FILE="${STATE_DIR}/lock"
readonly GENERATIONS_DIR="${STATE_DIR}/generations"
readonly SRC_DIR="${DATA_DIR}/src"
readonly CACHE_DIR="${DATA_DIR}/cache"
readonly STAGING_DIR="${DATA_DIR}/staging"
readonly RUN_DIR="${DATA_DIR}/.run"
readonly TLS_DIR="${DATA_DIR}/.tls"
readonly BUILDER_HOME="${STATE_DIR}/builder-home"
readonly REPO_ROOT="${DATA_DIR}/repo"

readonly REQUIRED_KEYS=(PKG_PREFIX OPENSSL_TAG HTTPD_TAG APR_TAG APR_UTIL_TAG BUILD_JOBS KEEP_OLD_RPMS)
readonly TAG_KEYS=(OPENSSL_TAG HTTPD_TAG APR_TAG APR_UTIL_TAG)
readonly COMPONENTS=(openssl httpd apr apr-util)

declare -A CFG=()
declare -A MAN=()
declare -A IDENTITY=()
declare -A SHA=()
declare -A VER=()
declare -A SEQ=()

CONFIG_SHA256=""
TOOLCHAIN_SHA256=""
SCRIPT_SHA256=""
SPEC_OPENSSL_SHA256=""
SPEC_HTTPD_SHA256=""
EL=""
ARCH=""
PREFIX=""
DIST=""
INPUT_SHA=""
GEN_ID=""
GEN_DIR=""
REPODATA_SHA256=""
STAGE=""
CACHE_BASE=""
REPO_ARCH_DIR=""

log()  { printf '[%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >&2; }
warn() { printf '[%s] WARNING: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >&2; }
die()  { log "ERROR: $*"; exit 1; }

sha256_file() { sha256sum "$1" | awk '{print $1}'; }

# Strict KEY=VALUE parser: never sources or evals input.
# Usage: parse_kv <file> <assoc-array-name> <allow-comments:0|1>
parse_kv() {
    local file=$1 arr_name=$2 allow_comments=$3
    local -n kv_ref=$arr_name
    local line key value n=0

    [[ -f "$file" ]] || die "missing file: $file"
    [[ "$(wc -c < "$file")" -eq "$(tr -d '\000' < "$file" | wc -c)" ]] \
        || die "NUL byte in $file"

    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n + 1))
        line=${line%$'\r'}
        if [[ "$allow_comments" == 1 && ( -z "$line" || "$line" =~ ^[[:space:]]*# ) ]]; then
            continue
        fi
        if [[ ! "$line" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]]; then
            die "${file}:${n}: malformed line (expected KEY=VALUE)"
        fi
        key=${BASH_REMATCH[1]}
        value=${BASH_REMATCH[2]}
        if [[ -n "${kv_ref[$key]+x}" ]]; then
            die "${file}:${n}: duplicate key '${key}'"
        fi
        kv_ref[$key]=$value
    done < "$file"
}

load_identity() {
    parse_kv /etc/appliance-el.env IDENTITY 1
    local k
    for k in EL_MAJOR BASE_ID ARCH GCC_TOOLSET; do
        [[ -n "${IDENTITY[$k]+x}" ]] || die "missing identity field: $k"
    done
    [[ "${IDENTITY[EL_MAJOR]}" =~ ^[0-9]+$ ]] || die "invalid EL_MAJOR"
    EL=${IDENTITY[EL_MAJOR]}
    ARCH=${IDENTITY[ARCH]}
    DIST=".el${EL}"
}

sha256_files() {
    local f h
    h=$(mktemp)
    for f in "$@"; do
        printf '%s\0' "$f" >> "$h"
        sha256sum "$f" >> "$h"
    done
    sha256sum "$h" | awk '{print $1}'
    rm -f "$h"
}

validate_config() {
    local k t
    [[ "${CFG[PKG_PREFIX]}" =~ ^[a-z][a-z0-9-]{0,30}$ ]] \
        || die "PKG_PREFIX must match ^[a-z][a-z0-9-]{0,30}$"
    [[ "${CFG[BUILD_JOBS]}" =~ ^[1-9][0-9]{0,2}$ ]] \
        || die "BUILD_JOBS must be an integer 1..128"
    (( 10#${CFG[BUILD_JOBS]} <= 128 )) || die "BUILD_JOBS must be <= 128"
    [[ "${CFG[KEEP_OLD_RPMS]}" == "0" || "${CFG[KEEP_OLD_RPMS]}" == "1" ]] \
        || die "KEEP_OLD_RPMS must be 0 or 1"

    for k in "${TAG_KEYS[@]}"; do
        t=${CFG[$k]}
        [[ "$t" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]{0,127}$ ]] \
            || die "${k} contains illegal characters"
        git check-ref-format "refs/tags/${t}" \
            || die "${k}='${t}' is not a valid git tag name"
    done
}

parse_config() {
    local k found
    [[ -r "$CONFIG_FILE" ]] || die "cannot read ${CONFIG_FILE}"
    parse_kv "$CONFIG_FILE" CFG 1
    for k in "${REQUIRED_KEYS[@]}"; do
        [[ -n "${CFG[$k]+x}" ]] || die "missing required key: ${k}"
    done
    for k in "${!CFG[@]}"; do
        found=0
        for r in "${REQUIRED_KEYS[@]}"; do
            if [[ "$k" == "$r" ]]; then
                found=1
                break
            fi
        done
        (( found == 1 )) || die "unknown key: ${k}"
    done
    validate_config
    CONFIG_SHA256=$(sha256_file "$CONFIG_FILE")
    PREFIX=${CFG[PKG_PREFIX]}
}

# Strip optional tag prefix, map '-' to '~' (rpm 4.14 safe), require numeric-leading Version.
derive_version() {
    local tag=$1 strip=$2 v
    v=$tag
    if [[ -n "$strip" && "$v" == "${strip}"* ]]; then
        v=${v#"$strip"}
    fi
    v=${v#v}
    v=$(printf '%s' "$v" | tr '-' '~')
    [[ "$v" =~ ^[0-9]+(\.[0-9]+)+([~+][A-Za-z0-9._~+-]*)?$ ]] \
        || die "cannot derive RPM Version from tag '${tag}' (got '${v}')"
    printf '%s' "$v"
}

compute_image_hashes() {
    local f
    TOOLCHAIN_SHA256=$(
        {
            rpm -qa | LC_ALL=C sort
            cat /etc/appliance-el.env
            printf 'GCC_TOOLSET=%s\n' "${IDENTITY[GCC_TOOLSET]}"
        } | sha256sum | awk '{print $1}'
    )
    local -a scripts=(/usr/local/sbin/appliance-entrypoint)
    while IFS= read -r -d '' f; do
        scripts+=("$f")
    done < <(find "$IMAGE_LIB_DIR" -maxdepth 1 -type f -name '*.sh' -print0 | LC_ALL=C sort -z)
    SCRIPT_SHA256=$(sha256_files "${scripts[@]}")
    SPEC_OPENSSL_SHA256=$(sha256_file "${IMAGE_SPECS_DIR}/openssl.spec")
    SPEC_HTTPD_SHA256=$(sha256_file "${IMAGE_SPECS_DIR}/httpd.spec")
}

compute_input_sha() {
    # Semantic build inputs only: operational keys (BUILD_JOBS, KEEP_OLD_RPMS)
    # are handled separately.
    local payload
    payload=$(
        printf 'EL=%s\nARCH=%s\nPREFIX=%s\n' "$EL" "$ARCH" "$PREFIX"
        printf 'TOOLCHAIN_SHA256=%s\nSCRIPT_SHA256=%s\n' "$TOOLCHAIN_SHA256" "$SCRIPT_SHA256"
        printf 'SPEC_OPENSSL_SHA256=%s\nSPEC_HTTPD_SHA256=%s\n' "$SPEC_OPENSSL_SHA256" "$SPEC_HTTPD_SHA256"
        local k
        for k in OPENSSL_TAG OPENSSL_SHA HTTPD_TAG HTTPD_SHA APR_TAG APR_SHA APR_UTIL_TAG APR_UTIL_SHA; do
            printf '%s=%s\n' "$k" "${MAN[$k]:-}"
        done
        printf 'OPENSSL_VERSION=%s\nHTTPD_VERSION=%s\n' "${VER[openssl]:-}" "${VER[httpd]:-}"
        printf 'OPENSSL_RELEASE_SEQ=%s\nHTTPD_RELEASE_SEQ=%s\n' "${SEQ[openssl]:-1}" "${SEQ[httpd]:-1}"
        printf 'KEEP_OLD_RPMS=%s\n' "${CFG[KEEP_OLD_RPMS]}"
    )
    INPUT_SHA=$(printf '%s' "$payload" | sha256sum | awk '{print $1}')
    GEN_ID=${INPUT_SHA:0:16}
}

read_manifest() {
    MAN=()
    if [[ -f "$MANIFEST_FILE" ]]; then
        parse_kv "$MANIFEST_FILE" MAN 1
    fi
}

write_manifest() {
    local tmp="${MANIFEST_FILE}.tmp.$$" k
    {
        printf '# generated by appliance-entrypoint; do not edit\n'
        for k in $(printf '%s\n' "${!MAN[@]}" | LC_ALL=C sort); do
            printf '%s=%s\n' "$k" "${MAN[$k]}"
        done
    } > "$tmp"
    chmod 0644 "$tmp"
    mv -Tf "$tmp" "$MANIFEST_FILE"
}

prepare_base_dirs() {
    mkdir -p "$STATE_DIR" "$BUILDER_HOME" "$GENERATIONS_DIR" "$SRC_DIR" "$CACHE_DIR" \
             "$STAGING_DIR" "$RUN_DIR" "$TLS_DIR" "${REPO_ROOT}/el${EL}"
    chown builder:builder "$BUILDER_HOME" "$SRC_DIR" "$CACHE_DIR" "$STAGING_DIR" "$GENERATIONS_DIR"
    chown web:web "$RUN_DIR" "$TLS_DIR"
    chmod 0700 "$TLS_DIR"
    chmod 0755 "$STATE_DIR" "$GENERATIONS_DIR" "$REPO_ROOT" "${REPO_ROOT}/el${EL}"
    CACHE_BASE="${CACHE_DIR}/el${EL}/${ARCH}/${PREFIX}"
    REPO_ARCH_DIR="${REPO_ROOT}/el${EL}/${ARCH}"
}

prepare_tls() {
    local ossl="/opt/${PREFIX}/openssl/bin/openssl"
    local src_crt="" src_key=""
    local self_crt="${TLS_DIR}/tls.crt"
    local self_key="${TLS_DIR}/tls.key"
    local run_crt="${RUN_DIR}/tls.crt"
    local run_key="${RUN_DIR}/tls.key"

    if [[ -e "$CONFIG_TLS_CERT" || -e "$CONFIG_TLS_KEY" ]]; then
        [[ -f "$CONFIG_TLS_CERT" && -f "$CONFIG_TLS_KEY" ]] \
            || die "both ${CONFIG_TLS_CERT} and ${CONFIG_TLS_KEY} must be present (regular files)"
        [[ -s "$CONFIG_TLS_CERT" && -s "$CONFIG_TLS_KEY" ]] \
            || die "mounted TLS cert/key must be non-empty"
        "$ossl" x509 -noout -in "$CONFIG_TLS_CERT" >/dev/null 2>&1 \
            || die "invalid TLS certificate: ${CONFIG_TLS_CERT}"
        "$ossl" pkey -noout -passin pass: -in "$CONFIG_TLS_KEY" >/dev/null 2>&1 \
            || die "invalid or passphrase-protected TLS private key: ${CONFIG_TLS_KEY}"
        src_crt=$CONFIG_TLS_CERT
        src_key=$CONFIG_TLS_KEY
        log "using mounted TLS certificate from ${CONFIG_TLS_CERT}"
    else
        if [[ ! -s "$self_crt" || ! -s "$self_key" ]]; then
            log "generating persistent self-signed TLS certificate in ${TLS_DIR}"
            "$ossl" req -x509 -newkey rsa:2048 -nodes \
                -days 365 -subj '/CN=localhost' \
                -addext 'subjectAltName=DNS:localhost,IP:127.0.0.1' \
                -keyout "$self_key" -out "$self_crt" >/dev/null 2>&1
            chown web:web "$self_crt" "$self_key"
            chmod 0644 "$self_crt"
            chmod 0600 "$self_key"
        fi
        src_crt=$self_crt
        src_key=$self_key
        warn "using self-signed TLS certificate (${self_crt}); mount ${CONFIG_TLS_CERT} and ${CONFIG_TLS_KEY} for a proper cert"
    fi

    install -o web -g web -m 0644 "$src_crt" "$run_crt"
    install -o web -g web -m 0600 "$src_key" "$run_key"
}

prepare_stage_dir() {
    mkdir -p "$CACHE_BASE"
    chown builder:builder "$CACHE_BASE"
    STAGE="${STAGING_DIR}/${GEN_ID}"
    rm -rf "$STAGE"
    mkdir -p "$STAGE"
    chown builder:builder "$STAGE"
}

run_as_builder() {
    (
        export HOME="${BUILDER_HOME}"
        if [[ -n "${IDENTITY[GCC_TOOLSET]}" ]]; then
            # shellcheck disable=SC1090
            . "/opt/rh/${IDENTITY[GCC_TOOLSET]}/enable"
        fi
        setpriv --reuid=builder --regid=builder --clear-groups "$@"
    )
}

run_as_web() {
    setpriv --reuid=web --regid=web --clear-groups "$@"
}
