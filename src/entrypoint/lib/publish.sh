#!/usr/bin/env bash
# Repo assembly, createrepo_c, atomic symlink swap, and manifest update.
# Requires common.sh, sources.sh, build.sh; set -euo pipefail.

current_rpm_filenames() {
    local f
    while IFS= read -r f; do
        printf '%s\n' "$(basename "$f")"
    done < <(cache_rpm_paths openssl)
    printf '%s\n' "$(expected_httpd_rpm)"
}

assemble_generation() {
    local gen_dir="${GENERATIONS_DIR}/el${EL}-${ARCH}-${GEN_ID}"
    local stage_repo="${STAGE}/repo" f cdir

    if [[ -f "${gen_dir}/repodata/repomd.xml" ]]; then
        log "generation ${GEN_ID} already published"
    else
        log "assembling yum repo in ${stage_repo}"
        rm -rf "$stage_repo"
        mkdir -p "$stage_repo"

        if [[ "${CFG[KEEP_OLD_RPMS]}" == "1" ]]; then
            while IFS= read -r -d '' f; do
                cp -p "$f" "${stage_repo}/"
            done < <(find "$CACHE_BASE" -type f -name "${PREFIX}-*.rpm" -print0 | LC_ALL=C sort -z)
        fi
        for cdir in "$(cache_dir_for openssl)" "$(cache_dir_for httpd)"; do
            cp -p "${cdir}"/*.rpm "${stage_repo}/"
        done

        createrepo_c "$stage_repo" >/dev/null
        chmod -R a+rX "$stage_repo"
        if [[ -d "$gen_dir" ]]; then
            rm -rf "$stage_repo"
        else
            mv "$stage_repo" "$gen_dir"
        fi
    fi
    chmod -R a+rX "$gen_dir"
    REPODATA_SHA256=$(sha256_file "${gen_dir}/repodata/repomd.xml")
    GEN_DIR=$gen_dir
}

swap_repo_symlink() {
    local tmp="${REPO_ARCH_DIR}.tmp.$$"
    mkdir -p "$(dirname "$REPO_ARCH_DIR")"
    if [[ -d "$REPO_ARCH_DIR" && ! -L "$REPO_ARCH_DIR" ]]; then
        die "${REPO_ARCH_DIR} is a real directory; expected a symlink. Refusing to overwrite."
    fi
    ln -s "$GEN_DIR" "$tmp"
    mv -Tf "$tmp" "$REPO_ARCH_DIR"
    log "published live repo: ${REPO_ARCH_DIR} -> ${GEN_DIR}"
}

update_manifest() {
    local k openssl_list httpd_name
    openssl_list=$(printf '%s' "$(expected_openssl_rpms)" | tr '\n' ',' | sed 's/,$//')
    httpd_name=$(expected_httpd_rpm)

    for k in "${TAG_KEYS[@]}"; do
        MAN[$k]=${CFG[$k]}
    done
    MAN[OPENSSL_SHA]=${SHA[openssl]}
    MAN[HTTPD_SHA]=${SHA[httpd]}
    MAN[APR_SHA]=${SHA[apr]}
    MAN[APR_UTIL_SHA]=${SHA[apr-util]}
    MAN[OPENSSL_VERSION]=${VER[openssl]}
    MAN[HTTPD_VERSION]=${VER[httpd]}
    MAN[APR_VERSION]=${VER[apr]}
    MAN[APR_UTIL_VERSION]=${VER[apr-util]}
    MAN[OPENSSL_RELEASE_SEQ]=${SEQ[openssl]}
    MAN[HTTPD_RELEASE_SEQ]=${SEQ[httpd]}
    MAN[OPENSSL_RPMS]=${openssl_list}
    MAN[HTTPD_RPM]=${httpd_name}
    MAN[GENERATION]=${GEN_ID}
    MAN[REPODATA_SHA256]=${REPODATA_SHA256}
    MAN[INPUT_SHA]=${INPUT_SHA}
    MAN[PUBLISHED_AT]=$(date -u '+%Y-%m-%dT%H:%M:%SZ')

    MAN[EL_MAJOR]=$EL
    MAN[BASE_ID]=${IDENTITY[BASE_ID]}
    MAN[ARCH]=$ARCH
    MAN[PKG_PREFIX]=$PREFIX
    MAN[CONFIG_SHA256]=$CONFIG_SHA256
    MAN[TOOLCHAIN_SHA256]=$TOOLCHAIN_SHA256
    MAN[SCRIPT_SHA256]=$SCRIPT_SHA256
    MAN[SPEC_OPENSSL_SHA256]=$SPEC_OPENSSL_SHA256
    MAN[SPEC_HTTPD_SHA256]=$SPEC_HTTPD_SHA256
    MAN[BUILD_JOBS]=${CFG[BUILD_JOBS]}
    MAN[KEEP_OLD_RPMS]=${CFG[KEEP_OLD_RPMS]}

    write_manifest
    log "manifest updated (generation ${GEN_ID})"
}
