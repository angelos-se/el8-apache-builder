# EL RPM Build-and-Serve Appliance

Single-stage `docker run` appliance that builds pinned OpenSSL and Apache httpd RPMs for EL8, verifies their dynamic linking, publishes a yum repo under `/data/repo/el8/x86_64/`, and serves that repo with the **built** httpd on ports `8080` (HTTP) and `8081` (HTTPS with HTTP/2).

See `AGENTS.md` for the full design rules and agreed decisions.

## Build the image

Primary workflow is BuildKit via `buildx` (the legacy `docker build` builder is deprecated):

```sh
docker buildx build -f Containerfile --load -t myorg/el8-apache-builder .
```

`--load` puts the result into the local Docker image store so `docker run` can use it. If `docker buildx` is missing, install `docker-buildx-plugin` (on EL/RHEL: `dnf install docker-buildx-plugin`), or use the legacy fallback:

```sh
docker build -f Containerfile -t myorg/el8-apache-builder .
```

Only `BASE_IMAGE` is pulled from a registry (default `rockylinux:8`; `almalinux:8` also works):

```sh
docker buildx build -f Containerfile --load \
  --build-arg BASE_IMAGE=almalinux:8 -t myorg/el8-apache-builder .
```

If an upstream tag needs a newer compiler, rebuild the image with a GCC toolset SCL (activated only during the build step, never replacing system GCC):

```sh
docker buildx build -f Containerfile --load \
  --build-arg GCC_TOOLSET=gcc-toolset-13 -t myorg/el8-apache-builder .
```

RHEL UBI (`--build-arg BASE_IMAGE=ubi8/ubi`) requires host entitlement/subscription for `codeready-builder`.

## Configure

Copy `config/build.conf.example` to `build.conf` and set real upstream tags. All seven keys are required; unknown or missing keys fail startup. Full-line `#` comments and blank lines are allowed; no inline comments.

```ini
PKG_PREFIX=myorg
OPENSSL_TAG=openssl-3.5.10
HTTPD_TAG=2.4.72
APR_TAG=1.7.4
APR_UTIL_TAG=1.6.3
BUILD_JOBS=4
KEEP_OLD_RPMS=0
```

`PKG_PREFIX` sets `/opt/<prefix>/...`, RPM names `<prefix>-openssl{,-devel}` and `<prefix>-httpd`, and all rpath/pkg-config paths.

## Run

```sh
mkdir -p /srv/appliance-config /srv/appliance-data
cp config/build.conf.example /srv/appliance-config/build.conf

docker run --rm \
  -v /srv/appliance-config:/config:ro \
  -v /srv/appliance-data:/data \
  -p 8080:8080 \
  -p 8081:8081 \
  myorg/el8-apache-builder
```

The container builds on start (skipping work when `/data/.state/manifest` shows everything fresh), then `exec`s `/opt/<prefix>/httpd/bin/httpd -DFOREGROUND` as non-root on ports `8080` (HTTP) and `8081` (HTTPS + HTTP/2).

Published repo URLs:
- HTTP: `http://localhost:8080/el8/x86_64/`
- HTTPS: `https://localhost:8081/el8/x86_64/`

To run detached (in the background), add `-d` and `--name`:

```sh
docker run -d --restart unless-stopped --name el8-apache-builder \
  -v /srv/appliance-config:/config:ro \
  -v /srv/appliance-data:/data \
  -p 8080:8080 \
  -p 8081:8081 \
  myorg/el8-apache-builder

docker logs -f el8-apache-builder   # follow logs
docker stop el8-apache-builder      # graceful stop (SIGWINCH)
docker rm el8-apache-builder        # remove after stopping
```

For a one-off detached run that cleans itself up on stop, replace `--restart unless-stopped` with `--rm`.

## TLS / HTTPS (port 8081)

On every start, the appliance prepares the TLS certificate and key in `/data/.run/tls.{crt,key}` (readable by the `web` user):

- **Default (no cert mounted):** generates a persistent 365-day self-signed certificate (SAN: `DNS:localhost, IP:127.0.0.1`) under `/data/.tls/tls.{crt,key}` using the built `/opt/<prefix>/openssl/bin/openssl`. Clients need either `sslcacert=/path/to/tls.crt` (or `sslverify=0` for testing only).
- **Proper certificate:** place both files in the mounted config directory (or mount them directly at `/config/tls.crt` and `/config/tls.key` read-only):
  - `/config/tls.crt` — PEM certificate (use your full chain file, leaf cert first, if your CA requires intermediates).
  - `/config/tls.key` — unencrypted PEM private key (passphrase-protected keys are rejected at startup).
  - Both files must be present together; mounting only one fails startup.

Example with a CA-issued certificate:

```sh
cp /path/to/fullchain.pem /srv/appliance-config/tls.crt
cp /path/to/privkey.pem   /srv/appliance-config/tls.key
chmod 644 /srv/appliance-config/tls.crt
chmod 600 /srv/appliance-config/tls.key

docker run --rm \
  -v /srv/appliance-config:/config:ro \
  -v /srv/appliance-data:/data \
  -p 8080:8080 \
  -p 8081:8081 \
  myorg/el8-apache-builder
```

To rotate a mounted certificate, replace `tls.crt` and `tls.key` on the host and restart the container (no rebuild required). To test HTTPS and HTTP/2:

```sh
curl --http2 --cacert /srv/appliance-config/tls.crt -I https://localhost:8081/el8/x86_64/
```

To re-resolve tags that moved upstream while preserving release sequences, append `--refresh`:

```sh
docker run --rm ... myorg/el8-apache-builder --refresh
```

## Persistence layout under `/data`

| Path | Purpose |
|---|---|
| `.state/lock` | `flock` serialization for concurrent runs |
| `.state/manifest` | Plain `KEY=VALUE` applied-state + hashes/SHAs/release sequences |
| `.state/generations/el8-x86_64-<id>/` | Immutable published repo generations |
| `src/<component>/` | Canonical git checkouts at recorded SHAs |
| `cache/el8/x86_64/<prefix>/<component>/<sha>/` | Built RPMs, retained forever for reuse/rollback |
| `staging/<id>/` | rpmbuild tree, repo assembly, verification artifacts |
| `.run/` | Scoreboard, PID file, and staged runtime TLS cert/key owned by `web` |
| `.tls/` | Persistent self-signed TLS cert/key (used when `/config/tls.{crt,key}` are not mounted) |
| `repo/el8/x86_64` | Symlink to the active generation (atomic swap) |

On any failure after installing RPMs, the entrypoint rolls back installed `<prefix>-*` RPMs to the previous NVRs from the cache and leaves the live repo symlink untouched. On a fresh boot with no previous install, it fails hard.
