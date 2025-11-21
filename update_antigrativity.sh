#!/usr/bin/env bash
# (C) 2025 Volker Schwaberow <volker@schwaberow.de>
set -euo pipefail
set -o errtrace
IFS=$'\n\t'
umask 022

BIN_DIR=${AG_BIN_DIR:-"$HOME/.local/bin"}
INSTALL_ROOT=${AG_PREFIX:-"$HOME/.local/antigravity"}
DEFAULT_DEB_URL="https://us-central1-apt.pkg.dev/projects/antigravity-auto-updater-dev"
DEFAULT_DIST=${AG_DIST:-"antigravity-debian"}
DEB_SOURCE=${AG_DEB:-$DEFAULT_DEB_URL}
EXPECTED_SHA=${AG_SHA256:-""}
DRY_RUN=false
FORCE=false
stage_dir=""
CURL_OPTS=()
if [ -n "${AG_CURL_OPTS:-}" ]; then
  # shellcheck disable=SC2206
  CURL_OPTS=(${AG_CURL_OPTS})
fi

amiga_palette=(18 19 20 25 31 37 45 51 50 44 38 32 26 20 19 18)

log_info() { printf "\033[1;36m[INFO]\033[0m %s\n" "$*" >&2; }
log_warn() { printf "\033[1;33m[WARN]\033[0m %s\n" "$*" >&2; }
log_error() { printf "\033[1;31m[ERROR]\033[0m %s\n" "$*" >&2; }
on_err() {
  local ec=$1 line=$2
  log_error "Aborted with exit $ec at line $line"
  exit "$ec"
}
trap 'on_err $? $LINENO' ERR

log_highlight() { printf "\033[1;38;5;51m%s\033[0m\n" "$*" >&2; }
log_step() { printf "\033[1;38;5;45m⇒\033[0m %s\n" "$*" >&2; }

draw_gradient_line() {
  local width=${COLUMNS:-80}
  local colors=("${amiga_palette[@]}")
  local block_len=$((width / ${#colors[@]}))
  if [ "$block_len" -le 0 ]; then block_len=1; fi
  for c in "${colors[@]}"; do printf "\033[48;5;%sm%*s" "$c" "$block_len" " "; done
  printf "\033[0m\n"
}

draw_banner() {
  local title=${1:-"Google Antigravity IDE"}
  draw_gradient_line
  printf "\033[1;38;5;123m  %s\033[0m\n" "$title"
  draw_gradient_line
  printf "\n"
}

usage() {
  cat <<EOF
Usage: update_antigrativity.sh [--url <url-or-path>] [--bin-dir PATH] [--sha256 HASH] [--dry-run] [--force]

Options:
  --url        URL or local path to the Antigravity IDE .deb package or repo root (default repo: ${DEFAULT_DEB_URL}).
  --bin-dir    Directory for installed executables (default: $HOME/.local/bin).
  --prefix     Install root for extracted payload (default: $HOME/.local/antigravity).
  --sha256     Expected SHA-256 checksum for the .deb (auto-fetched from repo when available; optional if package is signed and dpkg-sig can verify).
  --dry-run    Show planned actions without writing to disk.
  --force      Overwrite existing binaries even if checksum matches.

Examples:
  update_antigrativity.sh --dry-run
  update_antigrativity.sh --url ~/Downloads/antigravity.deb
EOF
}

ensure_tool() {
  local tool=$1
  command -v "$tool" >/dev/null 2>&1 || { log_error "Missing tool: $tool"; exit 1; }
}

ensure_tools() {
  local t
  for t in "$@"; do ensure_tool "$t"; done
}

copy_payload() {
  local stage_root=$1
  local prefix_root=$2
  if [ "$DRY_RUN" = true ]; then
    log_info "[dry-run] Would copy payload into $prefix_root"
    return
  fi
  mkdir -p "$prefix_root"
  if command -v rsync >/dev/null 2>&1; then
    rsync -a --exclude 'DEBIAN/' "$stage_root"/ "$prefix_root"/
  else
    log_warn "rsync not found; falling back to cp -a (may be slower)"
    (cd "$stage_root" && find . -path "./DEBIAN" -prune -o -print0 | cpio -p0dmu "$prefix_root")
  fi
}

detect_arch() {
  local uname_arch
  uname_arch=$(uname -m)
  case "$uname_arch" in
    x86_64|amd64) printf "amd64" ;;
    aarch64|arm64) printf "arm64" ;;
    armv7l|armv7) printf "armhf" ;;
    *) log_error "Unsupported architecture: $uname_arch"; exit 1 ;;
  esac
}

resolve_path() {
  local p=$1
  if command -v realpath >/dev/null 2>&1; then
    realpath "$p"
  elif command -v readlink >/dev/null 2>&1; then
    readlink -f "$p"
  else
    log_error "Neither realpath nor readlink found; cannot resolve path for $p"
    exit 1
  fi
}

ensure_absolute_path() {
  local path=$1
  case "$path" in
    /*) ;;
    *) log_error "Path must be absolute: $path"; exit 1 ;;
  esac
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --url|--deb) DEB_SOURCE=${2:-}; shift 2 ;;
      --bin-dir) BIN_DIR=${2:-}; shift 2 ;;
      --prefix) INSTALL_ROOT=${2:-}; shift 2 ;;
      --sha256) EXPECTED_SHA=${2:-}; shift 2 ;;
      --dry-run) DRY_RUN=true; shift ;;
      --force) FORCE=true; shift ;;
      -h|--help) usage; exit 0 ;;
      *) log_error "Unknown option: $1"; usage; exit 1 ;;
    esac
  done

  : "${DEB_SOURCE:?Missing package source}"
  ensure_absolute_path "$BIN_DIR"
  ensure_absolute_path "$INSTALL_ROOT"
}

resolve_deb_url() {
  local index_url=$1
  log_step "Resolving package from index ${index_url}"
  ensure_tools curl grep awk
  local html
  html=$(curl -fsL "${CURL_OPTS[@]}" "$index_url") || { log_error "Failed to fetch index: ${index_url}. Provide --url <deb> and --sha256."; exit 1; }
  local link
  link=$(printf "%s" "$html" | grep -Eo 'https?://[^\"'\'' ]+\\.deb' | head -n 1)
  [ -n "$link" ] || { log_error "No .deb link found at ${index_url}"; exit 1; }
  printf "%s" "$link"
}

fetch_remote_sha() {
  local deb_url=$1
  local sha_url="${deb_url}.sha256"
  ensure_tool curl
  log_step "Fetching checksum from ${sha_url}"
  local content
  content=$(curl -fsL "${CURL_OPTS[@]}" "$sha_url" || true)
  if [ -z "$content" ]; then
    log_warn "No checksum available at ${sha_url}"
    return 1
  fi
  printf "%s" "$content" | awk '{print $1; exit}'
}

resolve_repo_package() {
  local index_url=$1
  local dist=${DEFAULT_DIST}
  local arch=${AG_ARCH:-$(detect_arch)}
  local packages_url="${index_url%/}/dists/${dist}/main/binary-${arch}/Packages"
  log_step "Fetching repository Packages file ${packages_url}"
  ensure_tools curl awk grep
  local pkgs
  if ! pkgs=$(curl -fsL "${CURL_OPTS[@]}" "$packages_url"); then
    log_warn "Failed to fetch Packages metadata (may require repository access): ${packages_url}"
    log_warn "Falling back to HTML scrape; provide --sha256 if available."
    local deb_url
    deb_url=$(resolve_deb_url "$index_url")
    printf "%s\n%s" "$deb_url" ""
    return
  fi
  local filename sha
  filename=$(printf "%s" "$pkgs" | awk '/^Filename: /{print $2; exit}')
  sha=$(printf "%s" "$pkgs" | awk '/^SHA256: /{print $2; exit}')
  [ -n "$filename" ] || { log_error "No Filename entry in Packages at ${packages_url}"; exit 1; }
  [ -n "$sha" ] || { log_error "No SHA256 entry in Packages at ${packages_url}"; exit 1; }
  local base="${index_url%/}"
  if [[ "$filename" =~ ^https?:// ]]; then
    printf "%s\n%s" "$filename" "$sha"
  else
    printf "%s/%s\n%s" "$base" "$filename" "$sha"
  fi
}

fetch_deb() {
  local dest_dir=$1
  local source_ref=$2
  local deb_path

  if [ "$DRY_RUN" = true ]; then
    log_info "[dry-run] Skipping download; no file will be fetched."
    printf "%s" ""
    return
  fi

  if [[ "${source_ref}" =~ ^https?:// ]]; then
    ensure_tool curl
    deb_path="$dest_dir/antigravity.deb"
    log_step "Downloading package from ${source_ref}"
    if ! curl -fL "${CURL_OPTS[@]}" "${source_ref}" -o "$deb_path"; then
      local rc=$?
      log_error "Download failed (curl exit ${rc}) from ${source_ref}. Supply a valid URL via --url or AG_DEB."
      exit "$rc"
    fi
    [ -s "$deb_path" ] || { log_error "Downloaded file is empty: ${deb_path}"; exit 1; }
  else
    deb_path=$(resolve_path "${source_ref}")
    [ -f "$deb_path" ] || { log_error "Local .deb not found: ${source_ref}"; exit 1; }
    log_step "Using local package at ${deb_path}"
  fi

  printf "%s" "$deb_path"
}

extract_deb() {
  local deb_file=$1
  local stage_dir=$2

  if [ "$DRY_RUN" = true ]; then
    log_info "[dry-run] Skipping extraction."
    printf "%s" ""
    return
  fi

  ensure_tool bsdtar
  log_info "Unpacking .deb into staging"
  bsdtar -xf "$deb_file" -C "$stage_dir"
  local data_tar
  data_tar=$(find "$stage_dir" -maxdepth 1 -name 'data.tar.*' | head -n 1 || true)
  [ -n "$data_tar" ] || { log_error "data.tar.* not found inside .deb"; exit 1; }
  tar -tf "$data_tar" >/dev/null
  printf "%s" "$data_tar"
}

checksum_file() {
  local file=$1
  sha256sum -b "$file" | awk '{print $1}'
}

verify_deb_checksum() {
  local deb_file=$1
  local expected=$2
  [ -z "$expected" ] && return 1
  local actual
  actual=$(checksum_file "$deb_file")
  if [ "$actual" != "$expected" ]; then
    log_error "Checksum mismatch for package. Expected: $expected, got: $actual"
    exit 1
  fi
  log_info "Package checksum OK (SHA-256)."
  return 0
}

verify_deb_signature() {
  local deb_file=$1
  if ! command -v dpkg-sig >/dev/null 2>&1; then
    log_warn "dpkg-sig not available; cannot verify package signature."
    return 1
  fi
  log_step "Verifying package signature with dpkg-sig"
  if dpkg-sig --verify "$deb_file"; then
    log_info "Package signature verification succeeded."
    return 0
  else
    log_error "Package signature verification failed."
    exit 1
  fi
}

collect_binaries() {
  local search_root=$1
  local matches
  matches=$(find "$search_root" -type f -perm -u+x ! -path "*/DEBIAN/*" | sort || true)
  if [ -z "$matches" ]; then
    log_error "No executables found in package payload."
    exit 1
  fi
  printf "%s\n" "$matches"
}

link_bin_if_needed() {
  local src=$1
  local dest_dir=$2
  local name
  name=$(basename "$src")
  local dest="$dest_dir/$name"

  if [ "$DRY_RUN" = true ]; then
    log_info "[dry-run] Would ensure directory $dest_dir"
  else
    mkdir -p "$dest_dir"
    [ -w "$dest_dir" ] || { log_error "Destination not writable: $dest_dir"; exit 1; }
  fi

  if [ -f "$dest" ]; then
    local old_sum new_sum
    old_sum=$(checksum_file "$dest")
    new_sum=$(checksum_file "$src")
    if [ "$old_sum" = "$new_sum" ] && [ "$FORCE" = false ]; then
      log_info "Up-to-date: $name (checksum matches; skipping)"
      return
    fi
    log_warn "Updating link $name (checksum differs)"
  else
    log_info "Linking new binary $name"
  fi

  if [ "$DRY_RUN" = true ]; then
    log_info "[dry-run] Would link $dest -> $src"
  else
    ln -sf "$src" "$dest"
  fi
}

main() {
  parse_args "$@"
  draw_banner "Antigravity IDE installer"
  if [ "${EUID:-$(id -u)}" -eq 0 ]; then
    log_warn "Running as root is not necessary; user-level install is recommended."
  fi
  ensure_tools find sha256sum tar install mktemp

  stage_dir=$(mktemp -d)
  trap 'if [ -n "${stage_dir-}" ]; then rm -rf "$stage_dir"; fi' EXIT INT TERM

  local deb_source
  deb_source="$DEB_SOURCE"
  if [ "$DRY_RUN" = false ] && [[ "$deb_source" =~ ^https?:// ]] && [[ ! "$deb_source" =~ \.deb($|\?) ]]; then
    local resolved
    if ! resolved=$(resolve_repo_package "$deb_source"); then
      log_error "Repository resolution failed; provide --url <deb> and --sha256."
      exit 1
    fi
    deb_source=$(printf "%s" "$resolved" | head -n 1)
    EXPECTED_SHA=$(printf "%s" "$resolved" | sed -n '2p')
  fi
  if [ -z "$deb_source" ]; then
    log_error "No package source resolved. Provide --url <deb> and --sha256."
    exit 1
  fi

  if [ "$DRY_RUN" = false ] && [ -z "$EXPECTED_SHA" ] && [[ "$deb_source" =~ ^https?:// ]]; then
    EXPECTED_SHA=$(fetch_remote_sha "$deb_source" || true)
  fi

  local deb_file data_tar
  deb_file=$(fetch_deb "$stage_dir" "$deb_source")
  if [ "$DRY_RUN" = false ] && { [ -z "$deb_file" ] || [ ! -f "$deb_file" ]; }; then
    log_error "Download failed; no package file present."
    exit 1
  fi

  log_step "Checksum verification"
  if [ "$DRY_RUN" = true ]; then
    log_info "[dry-run] Skipping checksum verification and extraction."
    data_tar=""
    copied="none"
    log_highlight "Dry run complete."
    exit 0
  fi

  if ! verify_deb_checksum "$deb_file" "$EXPECTED_SHA"; then
    verify_deb_signature "$deb_file"
  fi
  data_tar=$(extract_deb "$deb_file" "$stage_dir")
  log_step "Extracting payload archive"
  if [ -n "$data_tar" ]; then
    tar -xf "$data_tar" -C "$stage_dir"
  fi
  log_step "Copying payload to ${INSTALL_ROOT}"
  copy_payload "$stage_dir" "$INSTALL_ROOT"

  local copied=false
  while IFS= read -r exe; do
    link_bin_if_needed "$exe" "$BIN_DIR"
    copied=true
  done < <(collect_binaries "$INSTALL_ROOT")

  if [ "$copied" = false ]; then
    log_warn "No binaries were processed; package may be empty."
  fi

  log_highlight "Completed. Ensure $BIN_DIR is on PATH."
}

main "$@"
