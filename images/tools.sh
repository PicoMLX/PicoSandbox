#!/bin/sh
# The "tools" base for Pico Sandbox: Ubuntu 24.04 (arm64) with the tools in docs/plan.md, "Images".
# Run by `sandbox-spike provision tools --script images/tools.sh`, as root, in a fresh sandbox with
# the filtered network. Downloads from outside Ubuntu's repositories are checked against a
# published SHA-256 before they're used.
set -eu
export DEBIAN_FRONTEND=noninteractive
step() { printf '\n== %s\n' "$*"; }

step "apt packages"
apt-get update -q
apt-get install -y -q --no-install-recommends \
    ca-certificates curl wget gnupg \
    git ripgrep fd-find universal-ctags jq yq patch diffutils \
    tmux procps lsof file tree less moreutils rsync \
    tar zip unzip xz-utils zstd \
    python3 python3-venv python3-pip python3-dev \
    build-essential pkg-config cmake \
    sqlite3 poppler-utils \
    python3-numpy python3-pandas python3-matplotlib python3-openpyxl python3-docx \
    python3-pypdf python3-pil python3-bs4 python3-lxml python3-yaml \
    ffmpeg imagemagick fonts-dejavu-core \
    libcairo2-dev libpango1.0-dev
# The last line is for Manim on the tools disk (/opt/tools): pycairo and manimpango ship only as
# source for Linux, and build against Cairo and Pango. apt can't install into /opt/tools, so
# system libraries live here.
ln -sf /usr/bin/fdfind /usr/local/bin/fd

# Fetches the latest release asset of a GitHub repository and checks it against the
# SHA-256 digest GitHub publishes for it. Prints the downloaded path.
github_asset() {  # github_asset <owner/repo> <asset name>
    release=$(curl -fsSL "https://api.github.com/repos/$1/releases/latest")
    url=$(printf '%s' "$release" | jq -r --arg n "$2" '.assets[] | select(.name == $n) | .browser_download_url')
    digest=$(printf '%s' "$release" | jq -r --arg n "$2" '.assets[] | select(.name == $n) | .digest' | sed 's/^sha256://')
    [ -n "$url" ] && [ -n "$digest" ] && [ "$digest" != "null" ] || { echo "no $2 with a digest in $1" >&2; exit 1; }
    curl -fsSL -o "/tmp/$2" "$url"
    echo "$digest  /tmp/$2" | sha256sum -c - >&2
    echo "/tmp/$2"
}

step "Node.js 22 LTS"
shasums=$(curl -fsSL https://nodejs.org/dist/latest-v22.x/SHASUMS256.txt)
tarball=$(printf '%s\n' "$shasums" | awk '/node-v22\.[0-9.]+-linux-arm64\.tar\.xz$/ {print $2}')
curl -fsSL -o "/tmp/$tarball" "https://nodejs.org/dist/latest-v22.x/$tarball"
(cd /tmp && printf '%s\n' "$shasums" | grep " $tarball\$" | sha256sum -c -)
tar -xJf "/tmp/$tarball" -C /usr/local --strip-components=1 --exclude='*.md' --exclude=LICENSE
rm "/tmp/$tarball"
corepack enable

step "uv"
archive=$(github_asset astral-sh/uv uv-aarch64-unknown-linux-gnu.tar.gz)
tar -xzf "$archive" -C /usr/local/bin --strip-components=1
rm "$archive"

step "duckdb"
# DuckDB 2.0 ships the CLI as a tarball (it was a zip, duckdb_cli-linux-arm64.zip, before).
archive=$(github_asset duckdb/duckdb duckdb-cli-linux-arm64.tar.gz)
mkdir -p /tmp/duckdb && tar -xzf "$archive" -C /tmp/duckdb
install -m 0755 "$(find /tmp/duckdb -type f -name duckdb | head -1)" /usr/local/bin/duckdb
rm -rf "$archive" /tmp/duckdb

step "ast-grep"
npm install -g --no-fund --no-audit @ast-grep/cli

step "defaults for a model running commands"
git config --system user.name "Pico"
git config --system user.email "pico@sandbox.local"
git config --system init.defaultBranch main
cat >> /etc/environment <<'EOF'
PAGER=cat
GIT_PAGER=cat
NO_COLOR=1
PIP_DISABLE_PIP_VERSION_CHECK=1
NPM_CONFIG_UPDATE_NOTIFIER=false
NPM_CONFIG_FUND=false
EOF

step "clean up"
apt-get clean
rm -rf /var/lib/apt/lists/* /root/.npm /root/.cache /tmp/*
npm cache clean --force 2>/dev/null || true

step "versions"
for tool in git rg fd jq yq ctags tmux python3 uv node npm corepack cmake gcc sqlite3 duckdb pdftotext ast-grep ffmpeg convert; do
    printf '%-10s ' "$tool"
    case $tool in
        ctags) ctags --version | head -1 ;;
        pdftotext) pdftotext -v 2>&1 | head -1 ;;
        duckdb) duckdb --version ;;
        ffmpeg) ffmpeg -version | head -1 ;;
        *) "$tool" --version 2>&1 | head -1 ;;
    esac
done
python3 -c 'import numpy, pandas, matplotlib, openpyxl, docx, pypdf, PIL, bs4, lxml, yaml; print("python packages ok")'
df -h / | tail -1
