# Project Rules: EL RPM Build-and-Serve Appliance

## Architecture
- Single-stage `docker run` appliance: users build locally from `Containerfile`; only `BASE_IMAGE` is pulled from a registry.
- Config file `/config/build.conf` is mounted read-only (plain `KEY=VALUE`, parsed line-by-line — NEVER `source`/`eval`).
- Persistent sources, manifest state, staging, cache, and served RPM repo live under `/data`.
- Target **EL8** first (`ARG BASE_IMAGE=rockylinux:8` is the default; `almalinux:8` also valid; NEVER use EOL CentOS 8). Parameterize `BASE_IMAGE` so EL9 and EL10 can be added later via the same `Containerfile`.
  - If using RHEL UBI (`ubi8/ubi`), remember full `-devel` repos require host entitlement/subscription; keep `rockylinux:8` as the default.
- One configurable prefix, `PKG_PREFIX` (default/example `myorg`), becomes `/opt/<prefix>/...`, package names `<prefix>-openssl{,-devel}` and `<prefix>-httpd`, RPM macros (`%{pkgprefix}`), rpath, and `PKG_CONFIG_PATH`. It is a required `/config/build.conf` key, validated as `^[a-z][a-z0-9-]{0,30}$`.
- The process serving ports `8080` (HTTP) and `8081` (HTTPS) is the **built** `<prefix>-httpd`, not the OS httpd package.

## EL8 Toolchain & Dependency Rules
- Enable the extra `-devel` repo dynamically by EL major version (install `dnf-plugins-core` first if `dnf config-manager` is missing):
  - EL8 clones (AlmaLinux/Rocky): `powertools` (verify exact repo ID via `dnf repolist --all` if unsure)
  - RHEL 8: `codeready-builder` (requires host entitlement/subscription)
  - EL9 / EL10: `crb`
- Prefer `pcre2-devel` (pass `--with-pcre=/usr/bin/pcre2-config` for `httpd` 2.4.x) rather than legacy `pcre-devel`. `httpd --enable-http2` silently disables HTTP/2 without `libnghttp2-devel`, so install it and declare `libnghttp2` as an explicit runtime `Requires:` (auto-requires from `/opt/%{pkgprefix}/` are filtered).
- Install `perl-IPC-Cmd` for OpenSSL builds (`FindBin` is core Perl on EL8 — there is no `perl-FindBin` package); configure OpenSSL with `no-docs` to avoid EL8 doc-module issues.
- EL8 ships older system GCC, Python, `git`, and Autoconf:
  - Use bash/awk/coreutils only for appliance scripts; do not rely on modern Python stdlib modules (e.g., `tomllib`) or modern `git` flags (stick to portable `git clone --depth 1 --branch <tag>` / `git fetch --tags` / `git ls-remote`).
  - If an upstream release requires a newer compiler than EL8's default GCC, install a `gcc-toolset-*` SCL via `ARG GCC_TOOLSET=` and activate `/opt/rh/<toolset>/enable` **only inside the build subshell**; never replace system GCC and never let `/opt/rh/` leak into install/serve or linked binaries.
  - Check `httpd`/`apr`/`apr-util` `./buildconf` compatibility with EL8's Autoconf early in Step 4; bundled APR's `buildconf` needs `python3`, `autoconf`, and `libtool` (providing both `libtool` and `libtoolize`). `build.sh` tees every `rpmbuild` run to `${STAGE}/rpmbuild-<comp>.log` and prints the last 60 lines on failure.
- EL8 minimal images ship `coreutils-single` (provides `sha256sum`, `sort`, `wc`, etc. as a multicall binary); do not explicitly install `coreutils` — it conflicts with `coreutils-single`.
- EL8 `x86_64` baseline is `x86-64-v1` (avoid adding non-portable CPU tuning flags).
- Do not install the OS `openssl` package: the temporary HTTPS test certificate is generated with `/opt/<prefix>/openssl/bin/openssl` after our OpenSSL RPM is installed.

## RPM & Dynamic Linker Invariants
- Build real RPMs with `rpmbuild` and `.spec` files (do not use `fpm`). Include `%{?dist}` in `Release:` so EL8 RPMs never collide with future EL9/EL10 repos (pass `--define "dist .el${EL_MAJOR}"` explicitly). Set `%global debug_package %{nil}` (a macro definition, NOT `%debug_package %{nil}`, which invokes the macro and injects `%package debug` into the preamble) to avoid `-debuginfo` clutter, and `%global _build_id_links none` so rpm 4.14 does not add `/usr/lib/.build-id` symlinks outside `/opt/%{pkgprefix}/`.
- Use the guarded macro `%{!?pkgprefix:%global pkgprefix myorg}` in every spec so the CLI `--define "pkgprefix ..."` overrides the default.
- Isolate all installed files under `/opt/%{pkgprefix}/openssl` and `/opt/%{pkgprefix}/httpd` with distinct package names (`%{pkgprefix}-openssl`, `%{pkgprefix}-openssl-devel`, `%{pkgprefix}-httpd`).
- Configure OpenSSL with `--prefix=/opt/%{pkgprefix}/openssl --libdir=lib64` (on `x86_64`) so paths stay deterministic across EL8/9/10.
- Guard strictly against EL8's system OpenSSL 1.1.1 leaking into builds:
  - Export `PKG_CONFIG_PATH=/opt/%{pkgprefix}/openssl/lib64/pkgconfig` and pass `--with-ssl=/opt/%{pkgprefix}/openssl` when configuring `httpd`.
  - Verify `httpd` and `mod_ssl.so` do NOT pick up `/usr/include/openssl` headers or `/usr/lib64/libssl*` / `libcrypto*` libs.
- Filter auto-generated SONAMEs in every `.spec`:
  - `%global __provides_exclude_from ^/opt/%{pkgprefix}/`
  - `%global __requires_exclude_from ^/opt/%{pkgprefix}/`
  - Declare explicit `Requires:` on `<prefix>-*` package names.
- NEVER write to `/etc/ld.so.conf.d/` and never run `ldconfig` in scriptlets. Link with `LDFLAGS="-Wl,-rpath=/opt/%{pkgprefix}/openssl/lib64 -Wl,--disable-new-dtags"`.
- Symlink OpenSSL `ssl/certs` and `ssl/cert.pem` to `/etc/pki/tls/` and add `Requires: ca-certificates`. Run `make install_ssldirs DESTDIR=%{buildroot}` in addition to `install_sw` (the latter does not create `openssldir`); `install_ssldirs` also installs `bin/c_rehash` (remove it) and `install_dev` installs `lib64/cmake/OpenSSL/*.cmake` (package it in `-devel`) — both otherwise trip `%check-files`. (Note: upstream OpenSSL will not automatically follow EL8 `update-crypto-policies` or FIPS settings.)
- Bundle pinned APR and APR-util in `httpd`'s `srclib/` (as `Source1`/`Source2` tarballs generated via `git archive`, extracted to `srclib/apr` and `srclib/apr-util`, configured with `--with-included-apr`) so system `apr-util` cannot pull system `libcrypto.so` into `httpd`.

## Repo & Runtime Rules
- Build, verify (`ldd`, `readelf -d`, `rpm -qp --provides`, `rpm -qp --requires`, `/proc/<pid>/maps` during temp HTTPS + HTTP/2 test), and run `createrepo_c` in `/data/staging/...` before atomically swapping into `/data/repo/elN/arch/`.
- Never leave a broken build over a working live repo; keep the repo world-readable (`chmod -R a+rX`).
- Run the built `httpd` as non-root (`web`) on ports `8080` (HTTP) and `8081` (HTTPS + HTTP/2), logging to inherited stdout/stderr via Apache 2.4 piped loggers (`CustomLog "|/bin/cat" combined` and `ErrorLog "|/bin/sh -c 'exec /bin/cat >&2'"`, because non-root `web` cannot reopen root-owned Docker stdout/stderr `/proc/self/fd/*` pipes), with `STOPSIGNAL SIGWINCH` and `exec` as PID 1 (via `setpriv` from `util-linux`). If `/config/tls.crt` and `/config/tls.key` are mounted (both required when either is present), copy them to `/data/.run/tls.{crt,key}` for `web`; otherwise generate a persistent self-signed cert in `/data/.tls/` using the built `/opt/<prefix>/openssl/bin/openssl`.
- Track built tags, commit SHAs, and `.spec`/script hashes in `/data/.state/manifest`. Rebuilding OpenSSL or APR* must invalidate Apache; changing only `HTTPD_TAG` reuses cached OpenSSL RPMs.
- Keep shell scripts `set -euo pipefail`, ShellCheck-clean, and cap parallelism via `BUILD_JOBS` (pass `--define "_smp_mflags -j${BUILD_JOBS}"` to rpmbuild and use `make %{?_smp_mflags}` in specs — never `make -j%{?_smp_mflags}`, since `_smp_mflags` already starts with `-j`).

## Agreed Design Decisions
- **Config contract (`/config/build.conf`):** all keys required; unknown/missing/duplicate keys fail startup. Allowed keys: `PKG_PREFIX`, `OPENSSL_TAG`, `HTTPD_TAG`, `APR_TAG`, `APR_UTIL_TAG`, `BUILD_JOBS`, `KEEP_OLD_RPMS`. Full-line `#` comments and blank lines allowed; no inline comments, no quoting, no trimming of values, no shell expansion. `BUILD_JOBS` integer `1..128`, `KEEP_OLD_RPMS` literal `0|1`, `PKG_PREFIX` `^[a-z][a-z0-9-]{0,30}$`, tags `^[A-Za-z0-9][A-Za-z0-9._+-]{0,127}$` plus `git check-ref-format "refs/tags/$TAG"`. RPM `Version` is derived by stripping `openssl-`/optional `v`, replacing `-` with `~` (EL8 rpm 4.14 supports `~`, not `^`), and requiring dot-separated numeric components with an optional `~`/`+` suffix (`^[0-9]+(\.[0-9]+)+([~+][A-Za-z0-9._~+-]*)?$`).
- **`/data` layout:** `.state/lock` (`flock`), `.state/manifest`, `.state/generations/elN-arch-<genid>/`, `src/<component>/`, `cache/elN/arch/<prefix>/<component>/<sha>/` (kept forever), `staging/<genid>/`, `repo/elN/arch` (symlink to the current generation). `repo/elN/arch` is swapped atomically via `ln -s` + `mv -Tf`; the built httpd config sets `Options FollowSymLinks`.
- **Manifest:** plain `KEY=VALUE`, atomic temp+rename, written only after success. Records identity, tags + resolved SHAs, config/script/spec/toolchain hashes, derived Versions + monotonic per-(component,Version) release sequences, output RPM filenames, generation id, and repodata checksum. Semantic changes trigger rebuild; `KEEP_OLD_RPMS` alone republishes; `BUILD_JOBS` alone updates the manifest.
- **Privileges:** entrypoint starts as root; build runs as `builder` via `setpriv`; install/publish run as root; final httpd runs as `web` via `setpriv` as PID 1. `/data/.run` is owned by `web` for the scoreboard.
- **Freshness / refresh:** local-first — no network call when config + manifest + local checkouts + artifacts match. Remote `git ls-remote ... "refs/tags/${TAG}^{}"` (peeled to commit) runs only when a checkout is missing, a config tag changes, or `--refresh` is passed to `docker run`. Tags are treated as immutable after first resolution; `--refresh` re-resolves them, warns loudly on a moved tag, preserves release sequences, and bumps `Release` if the derived Version is unchanged.
- **Failure / rollback:** static verification runs before any live install. OpenSSL RPMs are built/installed before httpd because `httpd.spec` declares `BuildRequires: <prefix>-openssl-devel`. Any failure after install rolls back installed `<prefix>-*` RPMs to the previous NVRs recorded in the manifest via `rpm -Uvh --oldpackage` from the cache, leaves the live repo symlink untouched, and exits non-zero. On a fresh boot with no previous install, fail hard.
