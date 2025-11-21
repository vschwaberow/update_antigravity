#!/usr/bin/env bash
# (C) 2025 Volker Schwaberow <volker@schwaberow.de>
set -euo pipefail

# Configuration
BIN_DIR=${AG_BIN_DIR:-"$HOME/.local/bin"}
INSTALL_ROOT=${AG_PREFIX:-"$HOME/.local/antigravity"}
REPO_URL="https://us-central1-apt.pkg.dev/projects/antigravity-auto-updater-dev"
DIST=${AG_DIST:-"antigravity-debian"}

# Helpers
log() { echo -e "\033[1;32m[INFO]\033[0m $*"; }
err() { echo -e "\033[1;31m[ERROR]\033[0m $*" >&2; }
die() { err "$*"; exit 1; }

detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64) echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        armv7l|armv7) echo "armhf" ;;
        *) die "Unsupported architecture: $(uname -m)" ;;
    esac
}

ensure_tools() {
    for tool in "$@"; do
        command -v "$tool" >/dev/null 2>&1 || die "Missing required tool: $tool"
    done
}

main() {
    ensure_tools curl ar tar awk sha256sum

    local arch
    arch=$(detect_arch)
    
    # 1. Resolve latest package from repository
    local packages_url="${REPO_URL}/dists/${DIST}/main/binary-${arch}/Packages"
    log "Fetching metadata from $packages_url..."
    
    local pkgs
    pkgs=$(curl -fsL "$packages_url") || die "Failed to fetch Packages file"
    
    local filename sha256
    filename=$(echo "$pkgs" | awk '/^Filename: /{print $2; exit}')
    sha256=$(echo "$pkgs" | awk '/^SHA256: /{print $2; exit}')
    
    [ -n "$filename" ] || die "No filename found in metadata"
    [ -n "$sha256" ] || die "No SHA256 found in metadata"
    
    local deb_url
    if [[ "$filename" =~ ^https?:// ]]; then
        deb_url="$filename"
    else
        deb_url="${REPO_URL%/}/${filename}"
    fi
    
    # 2. Prepare staging
    local tmp_dir
    tmp_dir=$(mktemp -d)
    trap 'rm -rf "$tmp_dir"' EXIT
    
    # 3. Download
    local deb_file="$tmp_dir/antigravity.deb"
    log "Downloading $deb_url..."
    curl -fsL "$deb_url" -o "$deb_file" || die "Download failed"
    
    # 4. Verify
    log "Verifying checksum..."
    echo "$sha256  $deb_file" | sha256sum -c - || die "Checksum mismatch"
    
    # 5. Extract
    log "Extracting package..."
    cd "$tmp_dir"
    ar x "$deb_file" || die "Failed to extract .deb archive"
    
    local data_tar
    data_tar=$(find . -name "data.tar.*" | head -n1)
    [ -n "$data_tar" ] || die "No data.tar found in package"
    
    tar -xf "$data_tar" || die "Failed to extract payload"
    
    # 6. Install
    log "Installing to $INSTALL_ROOT..."
    mkdir -p "$INSTALL_ROOT"
    
    # Clean up old install to ensure no stale files
    # We use a find delete to be safe, or just overwrite. 
    # Overwriting is safer than rm -rf if the dir is shared, but here it's dedicated.
    # Let's just copy over.
    
    # Determine payload root (usually ./usr or just files)
    # We copy everything that was in data.tar except standard debian control files if any leaked
    # data.tar usually contains ./usr/bin/antigravity etc.
    
    # We use cp -a to preserve permissions
    # We filter out the intermediate tarballs and deb file
    find . -maxdepth 1 ! -name "." ! -name "debian-binary" ! -name "*.deb" ! -name "control.tar.*" ! -name "data.tar.*" ! -name "DEBIAN" -exec cp -a {} "$INSTALL_ROOT/" \;
    
    # 7. Link Binaries
    log "Updating binaries in $BIN_DIR..."
    mkdir -p "$BIN_DIR"
    
    # Find executables in the installed tree
    local linked_count=0
    while read -r bin; do
        local name
        name=$(basename "$bin")
        ln -sf "$bin" "$BIN_DIR/$name"
        linked_count=$((linked_count + 1))
    done < <(find "$INSTALL_ROOT" -type f -perm -u+x ! -path "*/DEBIAN/*")
    
    if [ "$linked_count" -eq 0 ]; then
        log "Warning: No executables found to link."
    else
        log "Linked $linked_count binaries."
    fi
    
    log "Success! Antigravity is up to date."
}

main "$@"
