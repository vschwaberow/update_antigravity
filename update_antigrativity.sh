#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

DEFAULT_BIN_DIR=${AG_BIN_DIR:-"$HOME/.local/bin"}
DEFAULT_INSTALL_ROOT=${AG_PREFIX:-"$HOME/.local/antigravity"}
DEFAULT_REPO_URL=${AG_REPO_URL:-"https://us-central1-apt.pkg.dev/projects/antigravity-auto-updater-dev"}
DEFAULT_DIST=${AG_DIST:-"antigravity-debian"}

resolved_deb_url=""
resolved_sha=""

CURL_BASE_OPTS=(-fsL --connect-timeout 10 --retry 3)
if [ -n "${AG_CURL_OPTS:-}" ]; then
  # shellcheck disable=SC2206
  CURL_EXTRA_OPTS=(${AG_CURL_OPTS})
else
  CURL_EXTRA_OPTS=()
fi

log_info() { printf '\033[1;32m[INFO]\033[0m %s\n' "$*" >&2; }
log_warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
log_error() { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; }
die() { log_error "$*"; exit 1; }

usage() {
  cat <<'EOF'
Usage: update_antigravity.sh [--dry-run] [--url <repo-or-deb>] [--sha256 <hash>]
                             [--prefix <dir>] [--bin-dir <dir>] [--dist <name>]
  --dry-run        Show what would happen without downloading or installing
  --url            APT repo base URL or direct .deb (defaults to official repo)
  --sha256         Expected SHA-256 for the .deb (required for direct URLs unless dpkg-sig is available)
  --prefix         Install root (default: ~/.local/antigravity or AG_PREFIX)
  --bin-dir        Symlink executables here (default: ~/.local/bin or AG_BIN_DIR)
  --dist           Repo distribution name (default: antigravity-debian or AG_DIST)
  --help           Show this help

Env:
  AG_CURL_OPTS     Extra curl flags (e.g., auth headers for private repos)
  AG_REPO_URL      Default repo URL override
EOF
  exit 1
}

curl_fetch() {
  curl "${CURL_BASE_OPTS[@]}" "${CURL_EXTRA_OPTS[@]}" "$@"
}

ensure_tools() {
  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 || die "Missing required tool: $tool"
  done
}

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64) echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    armv7l|armv7) echo "armhf" ;;
    *) die "Unsupported architecture: $(uname -m)" ;;
  esac
}

clean_install_root() {
  local target=$1
  if [ -z "$target" ] || [ "$target" = "/" ]; then
    die "Refusing to clean dangerous path: '$target'"
  fi
  case "$target" in
    "$HOME"/*) ;;
    *) die "Install path must stay under $HOME (got: $target)" ;;
  esac
  if [ -d "$target" ]; then
    log_info "Cleaning previous install at $target..."
    find "$target" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
  fi
}

resolve_repo_artifacts() {
  local repo_url=$1 dist=$2 arch=$3 override_sha=$4
  local packages_base="${repo_url%/}/dists/${dist}/main/binary-${arch}"

  local pkgs="" packages_url=""
  for candidate in Packages.xz Packages.gz Packages; do
    packages_url="${packages_base}/${candidate}"
    log_info "Fetching metadata from $packages_url..."
    if [[ "$candidate" == *.gz ]]; then
      pkgs=$(curl_fetch "$packages_url" | gzip -dc 2>/dev/null || true)
    elif [[ "$candidate" == *.xz ]]; then
      pkgs=$(curl_fetch "$packages_url" | xz -dc 2>/dev/null || true)
    else
      pkgs=$(curl_fetch "$packages_url" || true)
    fi
    [ -n "$pkgs" ] && break
    pkgs=""
  done

  [ -n "$pkgs" ] || die "Failed to fetch Packages metadata"

  local selection
  selection=$(printf '%s\n' "$pkgs" | awk '
    BEGIN { RS=""; FS="\n"; OFS="\t" }
    {
      pkg=""; ver=""; file=""; sha="";
      for (i=1; i<=NF; i++) {
        if ($i ~ /^Package: /) { sub(/^Package: /, "", $i); pkg=$i }
        else if ($i ~ /^Version: /) { sub(/^Version: /, "", $i); ver=$i }
        else if ($i ~ /^Filename: /) { sub(/^Filename: /, "", $i); file=$i }
        else if ($i ~ /^SHA256: /) { sub(/^SHA256: /, "", $i); sha=$i }
      }
      if (ver != "" && file != "") {
        print ver, file, sha, pkg
      }
    }
  ' | sort -t $'\t' -k1,1V | tail -n1)

  [ -n "$selection" ] || die "No package entries found in metadata"

  local version filename sha256 pkg_name
  IFS=$'\t' read -r version filename sha256 pkg_name <<<"$selection"

  local deb_url
  if [[ "$filename" =~ ^https?:// ]]; then
    deb_url="$filename"
  else
    deb_url="${repo_url%/}/${filename#/}"
  fi

  resolved_deb_url="$deb_url"
  resolved_sha="${override_sha:-$sha256}"
  log_info "Resolved ${pkg_name:-package} version ${version:-unknown}"
  [ -n "$resolved_sha" ] || die "No SHA256 found in metadata (and none provided)"
}

resolve_source() {
  local source=$1 sha_override=$2 arch=$3 dist=$4
  resolved_deb_url=""
  resolved_sha=""

  if [ -f "$source" ]; then
    resolved_deb_url="$source"
    resolved_sha="$sha_override"
  elif [[ "$source" == file://* ]]; then
    resolved_deb_url="${source#file://}"
    resolved_sha="$sha_override"
  elif [[ "$source" =~ \.deb($|\?) ]]; then
    resolved_deb_url="$source"
    resolved_sha="$sha_override"
  else
    resolve_repo_artifacts "$source" "$dist" "$arch" "$sha_override"
  fi
}

verify_integrity() {
  local deb_file=$1 expected_sha=$2

  if [ -n "$expected_sha" ]; then
    log_info "Verifying checksum..."
    echo "$expected_sha  $deb_file" | sha256sum -c - || die "Checksum mismatch"
    return
  fi

  if command -v dpkg-sig >/dev/null 2>&1; then
    log_info "No checksum provided; verifying dpkg-sig signature..."
    dpkg-sig --verify "$deb_file" || die "Signature verification failed"
    return
  fi

  die "No checksum provided and dpkg-sig is unavailable; cannot verify package"
}

extract_payload() {
  local deb_file=$1 stage_dir=$2

  log_info "Extracting package..."
  (cd "$stage_dir" && ar x "$deb_file") || die "Failed to extract .deb archive"

  local data_tar
  data_tar=$(find "$stage_dir" -maxdepth 1 -name "data.tar.*" | head -n1)
  [ -n "$data_tar" ] || die "No data.tar found in package"

  mkdir -p "$stage_dir/payload"
  tar -xf "$data_tar" -C "$stage_dir/payload" || die "Failed to extract payload"
}

install_payload() {
  local payload_dir=$1 install_root=$2

  log_info "Installing to $install_root..."
  mkdir -p "$install_root"
  clean_install_root "$install_root"
  find "$payload_dir" -mindepth 1 -maxdepth 1 ! -name "DEBIAN" -exec cp -a {} "$install_root/" \;
}

link_binaries() {
  local install_root=$1 bin_dir=$2

  log_info "Updating binaries in $bin_dir..."
  mkdir -p "$bin_dir"

  local linked_count=0
  while IFS= read -r bin; do
    local name
    name=$(basename "$bin")
    ln -sf "$bin" "$bin_dir/$name"
    linked_count=$((linked_count + 1))
  done < <(find "$install_root" -type f -perm -u+x ! -path "*/DEBIAN/*")

  if [ "$linked_count" -eq 0 ]; then
    log_warn "No executables found to link."
  else
    log_info "Linked $linked_count binaries."
  fi
}

main() {
  ensure_tools curl ar tar awk sha256sum find

  local bin_dir="$DEFAULT_BIN_DIR"
  local install_root="$DEFAULT_INSTALL_ROOT"
  local source_url="$DEFAULT_REPO_URL"
  local dist="$DEFAULT_DIST"
  local expected_sha=""
  local dry_run=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dry-run)
        dry_run=1
        shift
        ;;
      --url)
        [ $# -ge 2 ] || die "--url requires a value"
        source_url=$2
        shift 2
        ;;
      --url=*)
        source_url=${1#*=}
        shift
        ;;
      --sha256)
        [ $# -ge 2 ] || die "--sha256 requires a value"
        expected_sha=$2
        shift 2
        ;;
      --sha256=*)
        expected_sha=${1#*=}
        shift
        ;;
      --prefix)
        [ $# -ge 2 ] || die "--prefix requires a value"
        install_root=$2
        shift 2
        ;;
      --prefix=*)
        install_root=${1#*=}
        shift
        ;;
      --bin-dir)
        [ $# -ge 2 ] || die "--bin-dir requires a value"
        bin_dir=$2
        shift 2
        ;;
      --bin-dir=*)
        bin_dir=${1#*=}
        shift
        ;;
      --dist)
        [ $# -ge 2 ] || die "--dist requires a value"
        dist=$2
        shift 2
        ;;
      --dist=*)
        dist=${1#*=}
        shift
        ;;
      --help)
        usage
        ;;
      *)
        die "Unknown option: $1"
        ;;
    esac
  done

  [ -n "$source_url" ] || die "--url requires a value"
  [ -n "$install_root" ] || die "--prefix requires a value"
  [ -n "$bin_dir" ] || die "--bin-dir requires a value"

  local arch
  arch=$(detect_arch)

  resolve_source "$source_url" "$expected_sha" "$arch" "$dist"

  if [ "$dry_run" -eq 1 ]; then
    log_info "Dry-run: would download $resolved_deb_url"
    if [ -n "$resolved_sha" ]; then
      log_info "Dry-run: would verify SHA256 $resolved_sha"
    else
      log_info "Dry-run: would verify via dpkg-sig if available"
    fi
    log_info "Dry-run: would install into $install_root and link binaries into $bin_dir"
    exit 0
  fi

  local tmp_dir
  tmp_dir=$(mktemp -d)
  trap 'rm -rf "$tmp_dir"' EXIT

  local deb_file="$tmp_dir/antigravity.deb"
  log_info "Downloading $resolved_deb_url..."
  curl_fetch -o "$deb_file" "$resolved_deb_url" || die "Download failed"

  verify_integrity "$deb_file" "$resolved_sha"

  local stage_dir="$tmp_dir/stage"
  mkdir -p "$stage_dir"
  extract_payload "$deb_file" "$stage_dir"
  install_payload "$stage_dir/payload" "$install_root"
  link_binaries "$install_root" "$bin_dir"

  log_info "Success! Antigravity is up to date."
}

main "$@"
