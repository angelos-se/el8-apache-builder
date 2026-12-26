#!/usr/bin/env bash
# Static RPM/binary verification and dynamic HTTPS+HTTP/2 runtime verification.
# Requires common.sh and build.sh; set -euo pipefail.

VERIFY_PORT=18443

assert_forbidden_refs() {
    local text=$1 what=$2
    if printf '%s\n' "$text" | grep -Eq 'lib(ssl|crypto)\.so\.1\.1|/usr/lib64/libapr|/opt/rh/|/etc/ld\.so\.conf\.d/'; then
        die "forbidden reference in ${what}"
    fi
}

static_verify_rpm() {
    local rpm=$1 comp=$2 nv expected provides requires scripts f
    [[ "$rpm" != *$'\n'* ]] || die "static_verify_rpm expects one RPM path, got: ${rpm}"
    case "$comp" in
        openssl)
            expected="${PREFIX}-openssl-${VER[openssl]}-${SEQ[openssl]}${DIST}.${ARCH}.rpm" ;;
        openssl-devel)
            expected="${PREFIX}-openssl-devel-${VER[openssl]}-${SEQ[openssl]}${DIST}.${ARCH}.rpm" ;;
        httpd)
            expected=$(expected_httpd_rpm) ;;
        *) die "unknown component for static_verify_rpm: ${comp}" ;;
    esac
    [[ "$(basename "$rpm")" == "$expected" ]] || die "unexpected RPM filename: $(basename "$rpm")"

    nv=$(rpm -qp --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}\n' "$rpm")
    [[ "$nv" == "${expected%.rpm}" ]] || die "unexpected RPM NVR: ${nv}"

    provides=$(rpm -qp --provides "$rpm")
    if printf '%s\n' "$provides" | grep -Eq '^/opt/|lib(ssl|crypto|apr-1|aprutil-1)\.so'; then
        die "auto-generated SONAME leaked into Provides of ${expected}"
    fi

    requires=$(rpm -qp --requires "$rpm")
    assert_forbidden_refs "$requires" "Requires of ${expected}"
    if printf '%s\n' "$requires" | grep -Fq "/opt/${PREFIX}/"; then
        die "auto-generated /opt path leaked into Requires of ${expected}"
    fi
    case "$comp" in
        openssl)
            printf '%s\n' "$requires" | grep -Fxq 'ca-certificates' \
                || die "${expected} missing Requires: ca-certificates" ;;
        openssl-devel)
            printf '%s\n' "$requires" \
                | grep -Fxq "${PREFIX}-openssl = ${VER[openssl]}-${SEQ[openssl]}${DIST}" \
                || die "${expected} missing Requires: ${PREFIX}-openssl = ${VER[openssl]}-${SEQ[openssl]}${DIST}" ;;
        httpd)
            printf '%s\n' "$requires" | grep -Fxq "${PREFIX}-openssl" \
                || die "${expected} missing Requires: ${PREFIX}-openssl" ;;
    esac

    scripts=$(rpm -qp --scripts "$rpm")
    if printf '%s\n' "$scripts" | grep -Eq 'ldconfig|/etc/ld\.so\.conf\.d/'; then
        die "ldconfig/ld.so.conf.d usage in scriptlets of ${expected}"
    fi

    while IFS= read -r f; do
        [[ "$f" == "/opt/${PREFIX}/"* ]] || die "file outside /opt/${PREFIX}/ in ${expected}: ${f}"
    done < <(rpm -qp -l "$rpm")

    log "static RPM check OK: ${expected}"
}

verify_httpd_configure_log() {
    local logf
    logf=$(find "${STAGE}/rpmbuild/BUILD" -maxdepth 2 -type f -name config.log \
        -path '*/httpd-*/config.log' | head -1)
    [[ -n "$logf" ]] || die "httpd config.log not found"
    grep -Fq -- "--with-ssl=/opt/${PREFIX}/openssl" "$logf" \
        || die "httpd did not configure with --with-ssl=/opt/${PREFIX}/openssl"
    if grep -R -- '-I/usr/include/openssl' "${STAGE}"/rpmbuild/BUILD/httpd-*/Makefile 2>/dev/null | grep -q .; then
        die "httpd Makefiles reference /usr/include/openssl"
    fi
}

static_verify_binaries() {
    local olib="/opt/${PREFIX}/openssl/lib64" hlib="/opt/${PREFIX}/httpd/lib"
    local -a targets=(
        "/opt/${PREFIX}/openssl/bin/openssl"
        "${olib}/libssl.so.3"
        "${olib}/libcrypto.so.3"
        "/opt/${PREFIX}/httpd/bin/httpd"
        "/opt/${PREFIX}/httpd/modules/mod_ssl.so"
        "${hlib}/libapr-1.so.0"
        "${hlib}/libaprutil-1.so.0"
    )
    local t out dyn
    for t in "${targets[@]}"; do
        [[ -f "$t" ]] || die "missing built binary: ${t}"
        out=$(ldd "$t" 2>&1) || die "ldd failed for ${t}: ${out}"
        if printf '%s\n' "$out" | grep -q 'not found'; then
            die "unresolved library in ${t}: ${out}"
        fi
        assert_forbidden_refs "$out" "ldd of ${t}"
        dyn=$(readelf -d "$t" 2>&1)
        assert_forbidden_refs "$dyn" "readelf -d of ${t}"
        if printf '%s\n' "$dyn" | grep -q 'RUNPATH'; then
            die "DT_RUNPATH present in ${t} (expected DT_RPATH via --disable-new-dtags)"
        fi
        case "$t" in
            "${olib}/libssl.so.3"|"${olib}/libcrypto.so.3") ;;
            "${hlib}/libapr-1.so.0"|"${hlib}/libaprutil-1.so.0")
                if printf '%s\n' "$dyn" | grep -Eq 'NEEDED.*lib(ssl|crypto)'; then
                    die "bundled APR/APR-util links OpenSSL: ${t}"
                fi
                ;;
            "/opt/${PREFIX}/httpd/bin/httpd")
                printf '%s\n' "$dyn" | grep -Fq "${hlib}" \
                    || die "missing ${hlib} in RPATH of ${t}"
                printf '%s\n' "$out" | grep -Fq "${hlib}/libapr-1.so.0" \
                    || die "${t} did not resolve libapr-1.so.0 to ${hlib}"
                printf '%s\n' "$out" | grep -Fq "${hlib}/libaprutil-1.so.0" \
                    || die "${t} did not resolve libaprutil-1.so.0 to ${hlib}"
                ;;
            *)
                printf '%s\n' "$dyn" | grep -Fq "${olib}" \
                    || die "missing ${olib} in RPATH of ${t}"
                printf '%s\n' "$dyn" | grep -Eq 'NEEDED.*libssl\.so\.3' \
                    || die "missing NEEDED libssl.so.3 in ${t}"
                printf '%s\n' "$dyn" | grep -Eq 'NEEDED.*libcrypto\.so\.3' \
                    || die "missing NEEDED libcrypto.so.3 in ${t}"
                printf '%s\n' "$out" | grep -Fq "${olib}/libssl.so.3" \
                    || die "${t} did not resolve libssl.so.3 to ${olib}"
                printf '%s\n' "$out" | grep -Fq "${olib}/libcrypto.so.3" \
                    || die "${t} did not resolve libcrypto.so.3 to ${olib}"
                ;;
        esac
    done
    log "static binary/link checks OK"
}

check_maps() {
    local pid=$1 maps maps_text
    maps="/proc/${pid}/maps"
    local olib="/opt/${PREFIX}/openssl/lib64" hlib="/opt/${PREFIX}/httpd/lib"
    # Docker drops CAP_SYS_PTRACE by default, so root cannot open /proc/<pid>/maps
    # of the web-owned httpd; read it as web (same UID).
    maps_text=$(run_as_web cat "$maps") || die "cannot read ${maps} as web"
    if ! printf '%s\n' "$maps_text" | grep -Fq "${olib}/libssl.so.3"; then
        printf '%s\n' "$maps_text" | grep -E 'lib(ssl|crypto|apr)|mod_ssl' >&2 || true
        die "libssl.so.3 not from ${olib} in maps"
    fi
    if ! printf '%s\n' "$maps_text" | grep -Fq "${olib}/libcrypto.so.3"; then
        printf '%s\n' "$maps_text" | grep -E 'lib(ssl|crypto|apr)|mod_ssl' >&2 || true
        die "libcrypto.so.3 not from ${olib} in maps"
    fi
    if ! printf '%s\n' "$maps_text" | grep -Fq "${hlib}/libapr-1.so"; then
        printf '%s\n' "$maps_text" | grep -E 'lib(ssl|crypto|apr)|mod_ssl' >&2 || true
        die "bundled APR not mapped from ${hlib}"
    fi
    if printf '%s\n' "$maps_text" | grep -Eq '/usr/lib64/lib(ssl|crypto)\.so\.1\.1|/usr/lib64/libapr|/opt/rh/'; then
        printf '%s\n' "$maps_text" | grep -E 'lib(ssl|crypto|apr)|mod_ssl' >&2 || true
        die "system OpenSSL/APR or SCL library mapped at runtime"
    fi
    log "/proc/${pid}/maps check OK"
}

dynamic_verify() {
    local vdir="${STAGE}/verify" pid proto body i
    rm -rf "$vdir"
    mkdir -p "${vdir}/htdocs"
    printf 'ok\n' > "${vdir}/htdocs/index.html"
    "/opt/${PREFIX}/openssl/bin/openssl" req -x509 -newkey rsa:2048 -nodes \
        -days 1 -subj '/CN=localhost' \
        -keyout "${vdir}/key.pem" -out "${vdir}/cert.pem" >/dev/null 2>&1
    sed -e "s|@PREFIX@|${PREFIX}|g" \
        -e "s|@RUN_DIR@|${RUN_DIR}|g" \
        -e "s|@VERIFY_DIR@|${vdir}|g" \
        -e "s|@VERIFY_PORT@|${VERIFY_PORT}|g" \
        "${IMAGE_LIB_DIR}/httpd-verify.conf" > "${vdir}/httpd.conf"
    chmod -R a+rX "$vdir"

    if (exec 3<>"/dev/tcp/127.0.0.1/${VERIFY_PORT}") 2>/dev/null; then
        die "verify port 127.0.0.1:${VERIFY_PORT} is already in use"
    fi

    log "starting temporary HTTPS+HTTP/2 verification httpd on 127.0.0.1:${VERIFY_PORT}"
    rm -f "${RUN_DIR}/httpd-verify.pid" "${RUN_DIR}/httpd-verify.scoreboard"
    touch "${vdir}/stdout.log" "${vdir}/stderr.log"
    chown web:web "${vdir}/stdout.log" "${vdir}/stderr.log"
    chmod 0644 "${vdir}/stdout.log" "${vdir}/stderr.log"
    # Invoke setpriv directly (not via the run_as_web shell function) so $! is
    # the web-owned httpd PID itself rather than an intermediate root subshell.
    setpriv --reuid=web --regid=web --clear-groups \
        "/opt/${PREFIX}/httpd/bin/httpd" -DFOREGROUND -f "${vdir}/httpd.conf" \
        > "${vdir}/stdout.log" 2> "${vdir}/stderr.log" &
    pid=$!

    for ((i = 0; i < 50; i++)); do
        if ! kill -0 "$pid" 2>/dev/null; then
            cat "${vdir}/stderr.log" >&2 || true
            die "temporary httpd exited before becoming ready"
        fi
        if curl --http2 -k -s -o /dev/null "https://127.0.0.1:${VERIFY_PORT}/" 2>/dev/null; then
            break
        fi
        sleep 0.2
    done

    proto=$(curl --http2 -k -s -o /dev/null -w '%{http_version}' \
        "https://127.0.0.1:${VERIFY_PORT}/") \
        || { cat "${vdir}/stderr.log" >&2 || true; die "HTTPS request failed"; }
    [[ "$proto" == "2" ]] || die "expected HTTP/2, negotiated '${proto}'"
    body=$(curl --http2 -k -s "https://127.0.0.1:${VERIFY_PORT}/")
    [[ "$body" == "ok" ]] || die "unexpected verification response body: ${body}"

    check_maps "$pid"
    kill -TERM "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    rm -f "${RUN_DIR}/httpd-verify.pid" "${RUN_DIR}/httpd-verify.scoreboard"
    rm -rf "$vdir"
    log "dynamic HTTPS+HTTP/2 verification OK"
}
