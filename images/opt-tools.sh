#!/bin/sh
# The shared tools disk for Pico Sandbox: self-contained toolchains under /opt/tools, which every
# sandbox mounts read-only. Run by `sandbox-spike build-tools --script images/opt-tools.sh`, as
# root, in a copy of the tools base with an empty disk at /opt/tools and the network open.
# Downloads are checked against a published SHA-256 before they're used. The script writes
# `KEY=VALUE` lines to /opt/tools/environment; sandboxes run commands with those variables.
#
# System libraries (ffmpeg, ImageMagick, Cairo, Pango) are in the base, from images/tools.sh:
# apt installs into /usr and can't install here.
set -eu
step() { printf '\n== %s\n' "$*"; }
T=/opt/tools
mkdir -p "$T/bin"

# Fetches the newest asset of a GitHub repository's latest release whose name matches a regex,
# and checks it against the SHA-256 digest GitHub publishes. Prints the downloaded path.
github_asset() {  # github_asset <owner/repo> <name regex>
    release=$(curl -fsSL "https://api.github.com/repos/$1/releases/latest")
    asset=$(printf '%s' "$release" | jq -c --arg n "$2" '[.assets[] | select(.name | test($n))][0]')
    name=$(printf '%s' "$asset" | jq -r '.name')
    url=$(printf '%s' "$asset" | jq -r '.browser_download_url')
    digest=$(printf '%s' "$asset" | jq -r '.digest' | sed 's/^sha256://')
    [ "$name" != "null" ] && [ "$digest" != "null" ] || { echo "no asset matching $2 with a digest in $1" >&2; exit 1; }
    curl -fsSL -o "/tmp/$name" "$url"
    echo "$digest  /tmp/$name" | sha256sum -c - >&2
    echo "/tmp/$name"
}

# Downloads a URL to /tmp and checks it against a SHA-256. Prints the downloaded path.
fetch() {  # fetch <url> <sha256>
    file="/tmp/$(basename "$1")"
    curl -fsSL -o "$file" "$1"
    echo "$2  $file" | sha256sum -c - >&2
    echo "$file"
}

step "Go"
go=$(curl -fsSL 'https://go.dev/dl/?mode=json' |
    jq -c '[.[0].files[] | select(.os == "linux" and .arch == "arm64" and .kind == "archive")][0]')
archive=$(fetch "https://go.dev/dl/$(printf '%s' "$go" | jq -r .filename)" "$(printf '%s' "$go" | jq -r .sha256)")
tar -xzf "$archive" -C "$T"
rm "$archive"

step "Rust (minimal profile, with clippy and rustfmt)"
dist=https://static.rust-lang.org/rustup/dist/aarch64-unknown-linux-gnu
init=$(fetch "$dist/rustup-init" "$(curl -fsSL "$dist/rustup-init.sha256" | awk '{print $1}')")
chmod +x "$init"
# Only the toolchain stays: sandboxes run its cargo and rustc directly, since rustup can't
# change a read-only disk. Packages and `cargo install` go to /root/.cargo.
RUSTUP_HOME="$T/rustup" CARGO_HOME=/tmp/cargo "$init" -y -q --no-modify-path \
    --profile minimal --component clippy,rustfmt --default-toolchain stable
ln -s "$(ls -d "$T"/rustup/toolchains/stable-*)" "$T/rust"
rm -rf "$init" /tmp/cargo

step "Java (Temurin 21)"
jdk=$(curl -fsSL 'https://api.adoptium.net/v3/assets/latest/21/hotspot?architecture=aarch64&image_type=jdk&os=linux&vendor=eclipse' |
    jq -c '.[0].binary.package')
archive=$(fetch "$(printf '%s' "$jdk" | jq -r .link)" "$(printf '%s' "$jdk" | jq -r .checksum)")
mkdir "$T/java"
tar -xzf "$archive" -C "$T/java" --strip-components=1
rm "$archive"

step "pandoc"
archive=$(github_asset jgm/pandoc '^pandoc-.*-linux-arm64\.tar\.gz$')
mkdir "$T/pandoc"
tar -xzf "$archive" -C "$T/pandoc" --strip-components=1
ln -s ../pandoc/bin/pandoc "$T/bin/pandoc"
rm "$archive"

step "TinyTeX, with the LaTeX packages Manim uses"
archive=$(github_asset rstudio/tinytex-releases '^TinyTeX-1-linux-arm64-.*\.tar\.xz$')
mkdir "$T/tinytex"
tar -xJf "$archive" -C "$T/tinytex" --strip-components=1
rm "$archive"
texbin=$(ls -d "$T"/tinytex/bin/*-linux)
# tlmgr refuses to install anything while a newer tlmgr is in the repository.
"$texbin/tlmgr" update --self
"$texbin/tlmgr" install standalone preview doublestroke setspace rsfs relsize ragged2e \
    fundus-calligra microtype wasysym physics dvisvgm jknapltx wasy cm-super babel-english \
    gnu-freefont mathastext cbfonts-fd everysel

step "Manim"
export UV_CACHE_DIR=/tmp/uv-cache UV_LINK_MODE=copy UV_PYTHON_DOWNLOADS=never
uv venv -q --python /usr/bin/python3 "$T/manim"
# pycairo and manimpango build from source here, against the base's Cairo and Pango.
uv pip install -q --python "$T/manim/bin/python" --compile-bytecode manim
ln -s ../manim/bin/manim "$T/bin/manim"
rm -rf /tmp/uv-cache

step "Fil"
# SandboxHost stages the same installer used for the standalone Fil disk.
# PICO_INSTALL_FIL
sh /tmp/install-fil.sh
test -x "$T/bin/fil" || { echo "Build this disk with sandbox-spike build-tools" >&2; exit 1; }

step "environment"
path="/root/.local/bin:/root/.cargo/bin:/root/go/bin:$T/bin:$T/go/bin:$T/rust/bin:$T/java/bin:$texbin"
path="$path:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
cat > "$T/environment" <<EOF
PATH=$path
JAVA_HOME=$T/java
CARGO_HOME=/root/.cargo
GOPATH=/root/go
# TeX keeps its font and format caches here instead of in the read-only tree.
TEXMFVAR=/root/.cache/texmf-var
EOF
cat "$T/environment"

step "versions"
export PATH="$path"
go version
rustc --version
cargo --version
java -version 2>&1 | head -1
pandoc --version | head -1
pdflatex --version | head -1
manim --version
du -sh "$T"/* | sort -h
df -h "$T" | tail -1
