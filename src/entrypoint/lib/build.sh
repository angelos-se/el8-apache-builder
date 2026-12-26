#!/usr/bin/env bash
# Dependency decisions, release sequencing, rpmbuild invocation, and RPM install.
# Requires common.sh and sources.sh; set -euo pipefail.

declare -A SEQ=()
declare -A BUILT_RPMS=()
PREV_RPM_FILES=()
NEED_OPENSSL=0
NEED_HTTPD=0
NEED_INSTALL_OPENSSL=0
NEED_INSTALL_HTTPD=0
NEED_REPUBLISH=0

cache_dir_for() {
    printf '%s/%s/%s' "$CACHE_BASE" "$1" "${SHA[$1]}"
}

expected_openssl_rpms() {
    local s=${SEQ[openssl]}
    printf '%s\n' \
        "${PREFIX}-openssl-${VER[openssl]}-${s}${DIST}.${ARCH}.rpm" \
        "${PREFIX}-openssl-devel-${VER[openssl]}-${s}${DIST}.${ARCH}.rpm"
}

expected_httpd_rpm() {
    printf '%s' "${PREFIX}-httpd-${VER[httpd]}-${SEQ[httpd]}${DIST}.${ARCH}.rpm"
}

cache_has_rpms() {
    local comp=$1 dir f expected
    dir=$(cache_dir_for "$comp")
    [[ -d "$dir" ]] || return 1
    if [[ "$comp" == openssl ]]; then
        while IFS= read -r expected; do
            [[ -f "${dir}/${expected}" ]] || return 1
        done < <(expected_openssl_rpms)
    else
        expected=$(expected_httpd_rpm)
        [[ -f "${dir}/${expected}" ]] || return 1
    fi
    return 0
}

current_seq() {
    local comp=$1 ver=$2 key base=1
    key="${comp^^}"
    if [[ "${MAN[${key}_VERSION]:-}" == "$ver" && -n "${MAN[${key}_RELEASE_SEQ]:-}" ]]; then
        base=$(( 10#${MAN[${key}_RELEASE_SEQ]} ))
    fi
    printf '%s' "$base"
}

compute_sequences() {
    SEQ[openssl]=$(current_seq openssl "${VER[openssl]}")
    SEQ[httpd]=$(current_seq httpd "${VER[httpd]}")
}

bump_seq() {
    local comp=$1 key
    key="${comp^^}"
    # Only bump when rebuilding the same Version; a new Version starts at 1.
    if [[ "${MAN[${key}_VERSION]:-}" == "${VER[$comp]}" ]]; then
        SEQ[$comp]=$(( 10#${SEQ[$comp]} + 1 ))
    fi
}

identity_changed() {
    [[ "${MAN[EL_MAJOR]:-}" != "$EL" \
       || "${MAN[ARCH]:-}" != "$ARCH" \
       || "${MAN[PKG_PREFIX]:-}" != "$PREFIX" \
       || "${MAN[TOOLCHAIN_SHA256]:-}" != "$TOOLCHAIN_SHA256" \
       || "${MAN[SCRIPT_SHA256]:-}" != "$SCRIPT_SHA256" ]]
}

openssl_changed() {
    identity_changed \
       || [[ "${MAN[SPEC_OPENSSL_SHA256]:-}" != "$SPEC_OPENSSL_SHA256" \
         || "${MAN[OPENSSL_TAG]:-}" != "${CFG[OPENSSL_TAG]}" \
         || "${MAN[OPENSSL_SHA]:-}" != "${SHA[openssl]}" \
         || "${MAN[OPENSSL_VERSION]:-}" != "${VER[openssl]}" ]]
}

httpd_changed() {
    identity_changed || openssl_changed \
       || [[ "${MAN[SPEC_HTTPD_SHA256]:-}" != "$SPEC_HTTPD_SHA256" \
         || "${MAN[HTTPD_TAG]:-}" != "${CFG[HTTPD_TAG]}" \
         || "${MAN[HTTPD_SHA]:-}" != "${SHA[httpd]}" \
         || "${MAN[HTTPD_VERSION]:-}" != "${VER[httpd]}" \
         || "${MAN[APR_TAG]:-}" != "${CFG[APR_TAG]}" \
         || "${MAN[APR_SHA]:-}" != "${SHA[apr]}" \
         || "${MAN[APR_VERSION]:-}" != "${VER[apr]}" \
         || "${MAN[APR_UTIL_TAG]:-}" != "${CFG[APR_UTIL_TAG]}" \
         || "${MAN[APR_UTIL_SHA]:-}" != "${SHA[apr-util]}" \
         || "${MAN[APR_UTIL_VERSION]:-}" != "${VER[apr-util]}" ]]
}

installed_matches() {
    local pkg=$1 version=$2 seq=$3 actual expected
    actual=$(rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' "$pkg" 2>/dev/null || true)
    expected="${version}-${seq}${DIST}.${ARCH}"
    [[ "$actual" == "$expected" ]]
}

collect_previous_rpms() {
    local f prev_sha
    PREV_RPM_FILES=()
    [[ -n "${MAN[OPENSSL_RPMS]:-}" && -n "${MAN[OPENSSL_SHA]:-}" ]] || return 0
    prev_sha=${MAN[OPENSSL_SHA]}
    IFS=',' read -r -a f <<< "${MAN[OPENSSL_RPMS]}"
    local name
    for name in "${f[@]}"; do
        [[ -n "$name" ]] && PREV_RPM_FILES+=("${CACHE_BASE}/openssl/${prev_sha}/${name}")
    done
    if [[ -n "${MAN[HTTPD_RPM]:-}" && -n "${MAN[HTTPD_SHA]:-}" ]]; then
        PREV_RPM_FILES+=("${CACHE_BASE}/httpd/${MAN[HTTPD_SHA]}/${MAN[HTTPD_RPM]}")
    fi
}

determine_work() {
    collect_previous_rpms

    NEED_OPENSSL=0
    NEED_HTTPD=0
    NEED_INSTALL_OPENSSL=0
    NEED_INSTALL_HTTPD=0

    if openssl_changed || ! cache_has_rpms openssl; then
        NEED_OPENSSL=1
        NEED_INSTALL_OPENSSL=1
    elif ! installed_matches "${PREFIX}-openssl" "${VER[openssl]}" "${SEQ[openssl]}" \
      || ! installed_matches "${PREFIX}-openssl-devel" "${VER[openssl]}" "${SEQ[openssl]}"; then
        NEED_INSTALL_OPENSSL=1
    fi

    if httpd_changed || ! cache_has_rpms httpd; then
        NEED_HTTPD=1
        NEED_INSTALL_HTTPD=1
    elif ! installed_matches "${PREFIX}-httpd" "${VER[httpd]}" "${SEQ[httpd]}"; then
        NEED_INSTALL_HTTPD=1
    fi

    if (( NEED_OPENSSL )); then
        bump_seq openssl
    fi
    if (( NEED_HTTPD )); then
        bump_seq httpd
    fi
    compute_input_sha

    if (( NEED_OPENSSL || NEED_HTTPD )) \
       || [[ "${MAN[GENERATION]:-}" != "$GEN_ID" \
         || "${MAN[KEEP_OLD_RPMS]:-}" != "${CFG[KEEP_OLD_RPMS]}" ]]; then
        NEED_REPUBLISH=1
    fi
}

prepare_rpmbuild_tree() {
    local rb="${STAGE}/rpmbuild" comp
    mkdir -p "$rb"/{BUILD,RPMS,SOURCES,SPECS,SRPMS}
    for comp in openssl httpd; do
        cp "${IMAGE_SPECS_DIR}/${comp}.spec" "${rb}/SPECS/"
    done
    chown -R builder:builder "$rb"
}

build_component() {
    local comp=$1 rb="${STAGE}/rpmbuild" cdir f rpms=() want
    local logf="${STAGE}/rpmbuild-${comp}.log"
    rm -rf "${rb}/BUILD" "${rb}/BUILDROOT" "${rb}/RPMS" "${rb}/SRPMS"
    mkdir -p "${rb}/BUILD" "${rb}/BUILDROOT" "${rb}/RPMS" "${rb}/SRPMS"
    chown builder:builder "${rb}/BUILD" "${rb}/BUILDROOT" "${rb}/RPMS" "${rb}/SRPMS"
    log "building ${comp} ${VER[$comp]}-${SEQ[$comp]}${DIST} (rpmbuild $(rpmbuild --version | awk '{print $3}'))"
    if ! run_as_builder rpmbuild -bb "${rb}/SPECS/${comp}.spec" \
        --define "_topdir ${rb}" \
        --define "dist ${DIST}" \
        --define "_smp_mflags -j${CFG[BUILD_JOBS]}" \
        --define "pkgprefix ${PREFIX}" \
        --define "pkg_version ${VER[$comp]}" \
        --define "pkg_seq ${SEQ[$comp]}" \
        --define "apr_version ${VER[apr]}" \
        --define "aprutil_version ${VER[apr-util]}" 2>&1 | tee "$logf"; then
        warn "rpmbuild ${comp} failed; full log at ${logf} (last 60 lines):"
        tail -n 60 "$logf" >&2 || true
        return 1
    fi

    cdir=$(cache_dir_for "$comp")
    rm -rf "$cdir"
    mkdir -p "$cdir"
    chown builder:builder "$cdir"
    while IFS= read -r -d '' f; do
        cp -p "$f" "${cdir}/"
        rpms+=("${cdir}/$(basename "$f")")
    done < <(find "${rb}/RPMS" -type f -name '*.rpm' -print0 | LC_ALL=C sort -z)
    if [[ "$comp" == openssl ]]; then
        want=2
    else
        want=1
    fi
    (( ${#rpms[@]} == want )) \
        || die "expected ${want} RPM(s) for ${comp}, found ${#rpms[@]}: ${rpms[*]}"
    chmod 0644 "${cdir}"/*.rpm
    BUILT_RPMS[$comp]=$(printf '%s\n' "${rpms[@]}")
}

cache_rpm_paths() {
    local comp=$1 cdir f out=()
    cdir=$(cache_dir_for "$comp")
    if [[ "$comp" == openssl ]]; then
        while IFS= read -r f; do
            out+=("${cdir}/${f}")
        done < <(expected_openssl_rpms)
    else
        out+=("${cdir}/$(expected_httpd_rpm)")
    fi
    printf '%s\n' "${out[@]}"
}

install_rpms() {
    local -a files=("$@")
    (( ${#files[@]} > 0 )) || return 0
    log "installing RPMs: $(printf '%s ' "${files[@]##*/}")"
    dnf install -y "${files[@]}"
}

rollback_install() {
    local f
    if (( ${#PREV_RPM_FILES[@]} == 0 )); then
        warn "no previous RPMs recorded; nothing to roll back"
        return 0
    fi
    for f in "${PREV_RPM_FILES[@]}"; do
        [[ -f "$f" ]] || { warn "rollback RPM missing: ${f}"; return 1; }
    done
    warn "rolling back installed RPMs to previous NVRs"
    rpm -Uvh --oldpackage "${PREV_RPM_FILES[@]}"
}
