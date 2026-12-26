#!/usr/bin/env bash
# Local-first source resolution and reproducible source tarball generation.
# Requires common.sh and set -euo pipefail.

declare -A UPSTREAMS=(
    [openssl]="https://github.com/openssl/openssl.git"
    [httpd]="https://github.com/apache/httpd.git"
    [apr]="https://github.com/apache/apr.git"
    [apr-util]="https://github.com/apache/apr-util.git"
)

REFRESH_FLAG=0

tag_key_for() {
    case "$1" in
        openssl)  printf 'OPENSSL_TAG' ;;
        httpd)    printf 'HTTPD_TAG' ;;
        apr)      printf 'APR_TAG' ;;
        apr-util) printf 'APR_UTIL_TAG' ;;
        *) die "unknown component: $1" ;;
    esac
}

sha_key_for() {
    local tk
    tk=$(tag_key_for "$1")
    printf '%s' "${tk%_TAG}_SHA"
}

derive_versions() {
    VER[openssl]=$(derive_version "${CFG[OPENSSL_TAG]}" "openssl-")
    VER[httpd]=$(derive_version "${CFG[HTTPD_TAG]}" "")
    VER[apr]=$(derive_version "${CFG[APR_TAG]}" "")
    VER[apr-util]=$(derive_version "${CFG[APR_UTIL_TAG]}" "")
}

resolve_sources() {
    local comp tk sk tag url dir remote_sha local_sha peeled need_remote

    for comp in "${COMPONENTS[@]}"; do
        tk=$(tag_key_for "$comp")
        sk=$(sha_key_for "$comp")
        tag=${CFG[$tk]}
        url=${UPSTREAMS[$comp]}
        dir="${SRC_DIR}/${comp}"

        need_remote=0
        if (( REFRESH_FLAG == 1 )) \
           || [[ -z "${MAN[$sk]:-}" || "${MAN[$tk]:-}" != "$tag" || ! -d "$dir/.git" ]]; then
            need_remote=1
        else
            local_sha=$(run_as_builder git -C "$dir" rev-parse HEAD)
            [[ "$local_sha" == "${MAN[$sk]}" ]] || need_remote=1
        fi

        if (( need_remote == 1 )); then
            log "resolving ${comp} tag '${tag}' from ${url}"
            remote_sha=$(git ls-remote "$url" "refs/tags/${tag}^{}" | awk 'NR==1{print $1}')
            [[ -n "$remote_sha" ]] || die "tag '${tag}' not found in ${url}"
            if [[ -n "${MAN[$sk]:-}" && "${MAN[$tk]:-}" == "$tag" && "$remote_sha" != "${MAN[$sk]}" ]]; then
                warn "tag '${tag}' for ${comp} moved: ${MAN[$sk]} -> ${remote_sha}"
            fi
            SHA[$comp]=$remote_sha
        else
            log "using cached ${comp} ${SHA[$comp]:=${MAN[$sk]}} (local-first)"
            SHA[$comp]=${MAN[$sk]}
        fi

        if [[ ! -d "$dir/.git" ]]; then
            log "cloning ${comp} into ${dir}"
            run_as_builder git clone --depth 1 --branch "$tag" "$url" "$dir"
            local_sha=$(run_as_builder git -C "$dir" rev-parse HEAD)
            if [[ "$local_sha" != "${SHA[$comp]}" ]]; then
                run_as_builder git -C "$dir" fetch --depth 1 origin "refs/tags/${tag}"
                run_as_builder git -C "$dir" checkout -f "${SHA[$comp]}"
            fi
        else
            local_sha=$(run_as_builder git -C "$dir" rev-parse HEAD)
            if [[ "$local_sha" != "${SHA[$comp]}" ]]; then
                log "updating ${comp} checkout to ${SHA[$comp]}"
                run_as_builder git -C "$dir" fetch --depth 1 origin "refs/tags/${tag}"
                run_as_builder git -C "$dir" checkout -f FETCH_HEAD
                peeled=$(run_as_builder git -C "$dir" rev-parse 'FETCH_HEAD^{commit}')
                if [[ "$peeled" != "${SHA[$comp]}" ]]; then
                    run_as_builder git -C "$dir" fetch --depth 1 origin "${SHA[$comp]}"
                    run_as_builder git -C "$dir" checkout -f "${SHA[$comp]}"
                fi
                run_as_builder git -C "$dir" clean -fdx
            fi
        fi
    done
}

make_tarballs() {
    local comp name sources="${STAGE}/rpmbuild/SOURCES"
    mkdir -p "$sources"
    chmod 0755 "$STAGE" "$STAGE/rpmbuild" "$sources"
    for comp in "${COMPONENTS[@]}"; do
        name=$comp
        run_as_builder git -C "${SRC_DIR}/${comp}" archive \
            --format=tar.gz \
            --prefix="${name}-${VER[$comp]}/" \
            "${SHA[$comp]}" > "${sources}/${name}-${VER[$comp]}.tar.gz"
    done
}
