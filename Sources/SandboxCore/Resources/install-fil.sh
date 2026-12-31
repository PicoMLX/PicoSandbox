#!/bin/sh
# Run in a disposable Ubuntu 24.04 arm64 builder, with a writable /opt/tools disk.
set -eu
T=/opt/tools
mkdir -p "$T/bin" "$T/fil-node" "$T/fil"

# Plain Ubuntu already has flock, libstdc++ and the other runtime libraries.
# Only the builder needs curl, CA certificates and xz.
if [ ! -x /usr/bin/curl ] || [ ! -x /usr/bin/xz ] || [ ! -s /etc/ssl/certs/ca-certificates.crt ]; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -q
    apt-get install -y -q --no-install-recommends ca-certificates curl xz-utils
fi
test -x /usr/bin/flock

# Install a private runtime even if the builder has Node. The account may
# have been created from a plain Ubuntu disk or an older tools base.
node_version=v22.24.0
curl -fsSL --retry 3 -o /tmp/fil-node.tar.xz \
    "https://nodejs.org/dist/$node_version/node-$node_version-linux-arm64.tar.xz"
echo "2c80687029b236cb3db838be270e061391b6cee0bf32ac9aa303a3f15c405152  /tmp/fil-node.tar.xz" | sha256sum -c -
tar -xJf /tmp/fil-node.tar.xz -C "$T/fil-node" --strip-components=1
export PATH="$T/fil-node/bin:$PATH"
test "$(node --version)" = "$node_version"

# Preserve the complete upstream source, lockfile, licences and notices.
fil_revision=53af51c67eea6170bdc29c83d1f4c2921d472086
curl -fsSL --retry 3 -o /tmp/fil.tar.gz \
    "https://codeload.github.com/MengTo/fil/tar.gz/$fil_revision"
echo "54f0558b67b7136a0f77b0ccb2746bfab745e58766d6834d7f5f4727e2eafbcc  /tmp/fil.tar.gz" | sha256sum -c -
cd "$T/fil"
tar -xzf /tmp/fil.tar.gz --strip-components=1
npm ci --no-audit --no-fund --ignore-scripts --include=dev --include=optional
npm run build -- --logLevel warn
node -e 'require("sharp")'
test -s dist/index.html
test ! -e .env.local
test ! -e .fil
printf '%s\n' "$fil_revision" > REVISION

# Only one server may own this account's database. Share the managed
# launcher's lock. -F lets SIGTERM reach Node to close the database.
cat > "$T/bin/fil" <<'EOF'
#!/bin/sh
set -eu
umask 077
exec /usr/bin/env -i HOME=/root PATH=/opt/tools/fil-node/bin:/usr/bin:/bin \
    FIL_DATA=/root/.fil PORT="${PORT:-4747}" NODE_ENV=production \
    /usr/bin/flock -n -F /root/.fil.lock /opt/tools/fil-node/bin/node /opt/tools/fil/server/start.js
EOF
chmod 0755 "$T/bin/fil"
# Keep the private Node runtime out of ordinary shell commands.
# The full tools build writes its own environment after this step.
echo "PATH=$T/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" > "$T/environment"
