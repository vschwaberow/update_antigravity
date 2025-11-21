# Antigravity IDE User-Space Installer

This repo contains a single Bash script, `update_antigrativity.sh`, that downloads and installs the Antigravity IDE into your home directory (no root needed). It pulls the `.deb` from the Antigravity APT repo (or a URL you supply), verifies integrity (SHA-256 or dpkg-sig), extracts the payload into `~/.local/antigravity`, and links executables into `~/.local/bin`.

## Quick Start

Dry-run (no network or disk writes):
```bash
./update_antigrativity.sh --dry-run
```

Install from the official repo (add auth if required):
```bash
AG_CURL_OPTS="--header 'Authorization: Bearer <token>'" \
./update_antigrativity.sh --url https://us-central1-apt.pkg.dev/projects/antigravity-auto-updater-dev
```

Install from a direct `.deb` with a known checksum:
```bash
./update_antigrativity.sh --url /path/to/antigravity.deb --sha256 <EXPECTED_HASH>
```

## Defaults
- Install root: `~/.local/antigravity` (override with `--prefix` or `AG_PREFIX`)
- Bin links: `~/.local/bin` (override with `--bin-dir` or `AG_BIN_DIR`)
- Repo: `https://us-central1-apt.pkg.dev/projects/antigravity-auto-updater-dev`
- Arch auto-detected (`amd64`, `arm64`, `armhf`)

## Integrity & Security
- Uses repo SHA-256 when available; otherwise tries `<deb>.sha256`.
- Falls back to `dpkg-sig --verify` if no checksum is provided.
- Fails if neither checksum nor signature verification succeeds.
- Honors `AG_CURL_OPTS` for curl auth/headers.

## What It Does
1. Resolves the latest `.deb` + SHA from the repo’s `Packages` file (or uses your URL).
2. Downloads the `.deb`.
3. Verifies integrity (checksum or signature).
4. Extracts payload into `~/.local/antigravity` (excluding `DEBIAN/`).
5. Links executables found in the payload into `~/.local/bin`.

## Notes
- Keep `~/.local/bin` on your `PATH`.
- If the repo is private, set `AG_CURL_OPTS` with the required auth; otherwise use a direct `.deb` + `--sha256`.
- Dry run is side-effect free; use it to inspect the flow before installing.
