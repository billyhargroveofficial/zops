# zops

Ultra-lean, zero-dependency system utilities written in pure Zig 0.16.0:

1. **`zproxy`** — Multi-threaded static HTTP/1.1 file server & reverse proxy.
2. **`zpub`** — Serialized Unix-socket atomic frontend builder, validator, and publisher with crash recovery and automatic HTTP/HTTPS rollback.
3. **`zinhibit`** — Drop-in replacement for `sleep-inhibitor` that parses `/etc/sleep-inhibitor.conf` and manages `systemd-inhibit` child locks.

All three binaries compile statically for Linux (`aarch64-linux-musl`, `x86_64-linux-musl`) with zero external dependencies and minimal RSS (~1–2 MB).

## Building

Requires Zig 0.16.0:

```sh
# Run all unit tests (debug allocator, leak-checked)
zig build test

# Build native binaries
zig build -Doptimize=ReleaseSafe

# Cross-compile static ARM64 Linux binaries
zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe
```

Output binaries are installed to `zig-out/bin/{zproxy,zpub,zinhibit}`.

---

## `zproxy`

Multi-threaded HTTP/1.1 static server and API reverse proxy. Each accepted connection is handled in a detached thread (`reuse_address = true`).

### Options

| Flag | Env var | Default | Description |
| --- | --- | --- | --- |
| `--listen <host:port>` | `ZPROXY_LISTEN` | `0.0.0.0:8080` | Bind address (`[ipv6]:port` supported) |
| `--web-root <dir>` | `ZPROXY_WEB_ROOT` | `.` | Static web root directory |
| `--upstream <host:port>` | `ZPROXY_UPSTREAM` | `127.0.0.1:8081` | Upstream TCP HTTP/1.1 target |
| `--proxy-paths <csv>` | `ZPROXY_PROXY_PATHS` | `/api,/healthz` | Exact request paths (without query string) to forward |

### Behavior

- `GET`, `HEAD`, `POST` matching `--proxy-paths` (exact path without query string) are forwarded over TCP HTTP/1.1 (30s timeout) with original method, path+query, body, and headers (excluding `host`, `connection`, `transfer-encoding`, `content-length`). Response headers (excluding `transfer-encoding`, `connection`, `content-length`), exact `Content-Length`, and body (omitted for `HEAD`) are returned to the client.
- `POST` to any non-proxy path returns `405 Method Not Allowed`.
- Static `GET` / `HEAD` requests URL-decode paths, reject null bytes, backslashes, and `..` traversal, verify canonical path stays within `--web-root`, serve `index.html` for directories, and set accurate `Content-Type` headers.

---

## `zpub`

Serialized Unix-domain-socket frontend publisher (`<root>/site.sock`, `flock` on `<root>/lock`, `umask 0o077`, socket mode `0600`).

### Options

| Flag | Env var | Default | Description |
| --- | --- | --- | --- |
| `--root <dir>` | `ZPUB_ROOT` | *(required)* | Publisher root (`template/`, `build.mjs`, `state.json`, `lock`, `site.sock`) |
| `--src <dir>` | `ZPUB_SRC` | *(required)* | Source directory to snapshot |
| `--tmp <dir>` | `ZPUB_TMP` | *(required)* | Staging temporary directory (verified `0700` owned by current UID) |
| `--web <dir>` | `ZPUB_WEB` | *(required)* | Live web root containing `index.html` and `assets/` |
| `--node <path>` | `ZPUB_NODE` | `/usr/local/bin/node` | Node.js binary path |
| `--tsc-rel <relpath>` | `ZPUB_TSC_REL` | `@typescript/typescript-linux-arm64/lib/tsc` | TypeScript compiler path relative to `template/node_modules` |
| `--wrapper-user <user>` | `ZPUB_WRAPPER_USER` | *(empty)* | Optional sandbox user (invokes `sudo -u <user> <wrapper-bin> ...`) |
| `--wrapper-bin <path>` | `ZPUB_WRAPPER_BIN` | *(empty)* | Optional sandbox wrapper executable |
| `--health-url <url>` | `ZPUB_HEALTH_URL` | *(empty)* | Optional health endpoint probed for HTTP `204` |
| `--public-base <url>` | `ZPUB_PUBLIC_BASE` | *(empty)* | Optional public base URL to probe `/`, `/api` (`POST` -> `401`), and `/assets/*` |
| `--required-files <csv>` | `ZPUB_REQUIRED_FILES` | `main.tsx,gull.svg` | Required filenames in `--src` |

### Protocol (`site.sock`)

Send a single newline-terminated command (`status\n`, `check\n`, `deploy\n`, or `rollback\n`, max 16 bytes, no trailing data) and read `OK <message>` or `ERR <message>`.

- **Snapshot & Validation**: rejects symlinks in `--src`, enforces max 64 files matching `^[A-Za-z0-9][A-Za-z0-9_-]{0,64}\.(ts|tsx|css|svg|png|webp|jpg)$`, `<= 1 MiB` per file, `<= 4 MiB` total, strict SVG element/attribute allowlist without directives/events/hrefs, CSS `@import`/`\`/`url(...)` allowlist, TS/TSX static-import enforcement, and PNG/JPEG/WebP magic bytes.
- **Sandboxed Build**: runs `tsc --noEmit --pretty false` and `node build.mjs` with `nice(5)`, `RLIMIT_FSIZE=8 MiB`, `RLIMIT_CPU=35..40s`, and a 60s total process-group timeout.
- **Atomic Publish & Rollback**: writes `state.json` (`pending` + last 4 `history` entries) and `index.html`/assets via temp-file + `fsync` + `rename`, runs configured HTTP/HTTPS probes, and automatically recovers the previous version if any probe fails.

---

## `zinhibit`

Lightweight systemd sleep inhibitor daemon compatible with `/etc/sleep-inhibitor.conf`.

### Options

| Flag | Env var | Default | Description |
| --- | --- | --- | --- |
| `--config <path>` | `ZINHIBIT_CONFIG` | `/etc/sleep-inhibitor.conf` | YAML configuration file path |
| `--plugin-dir <dir>` | `ZINHIBIT_PLUGIN_DIR` | *(empty)* | Highest-priority plugin search directory |

### Behavior

- Parses `plugin_dir`, `period`, `what`, and `plugins:` entries (`path`, `args`, `name`, `period`, `period_on`, `what`, including leading-dot fractional minutes like `.1`).
- Resolves relative `path` against `--plugin-dir`, config `plugin_dir`, `/usr/share/sleep-inhibitor/plugins`, `/usr/local/share/sleep-inhibitor/plugins`, `/usr/lib/python3.14/site-packages/sleep_inhibitor/plugins`, and `/usr/lib/python3.12/site-packages/sleep_inhibitor/plugins`.
- Includes fast built-in checks for `ssh-session-open` (via `/run/systemd/sessions` and `/proc/net/tcp{,6}`) and `apk-running` (via `/proc/*/comm`) when external plugin scripts are absent.
- Holds `systemd-inhibit --mode=block sleep infinity` when a plugin exits `254`, releases it cleanly when the plugin exits `0`, and terminates all active inhibitor children on `SIGINT`/`SIGTERM`.

## Systemd Deployment

Template service units are provided under [`deploy/systemd/`](deploy/systemd/):

- [`deploy/systemd/zproxy.service`](deploy/systemd/zproxy.service)
- [`deploy/systemd/zpub.service`](deploy/systemd/zpub.service)
- [`deploy/systemd/zinhibit.service`](deploy/systemd/zinhibit.service)

## License

[MIT](LICENSE)
