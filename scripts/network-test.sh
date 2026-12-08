#!/bin/sh
# Live tests for the filtered network, run in a throwaway account's sandbox with --network.
#
#   scripts/network-test.sh tools      apt over HTTP, then curl, git, pip and npm over HTTPS
#   scripts/network-test.sh blocked    the Mac, the LAN, link-local and other ports stay blocked
#   scripts/network-test.sh allowlist  unlisted hosts are refused by default, allowed with --allow-all-hosts
#
# Each command boots the sandbox, runs, and stops it; the account's disk keeps what tools installs.
# The default policy is the allowlist (NetworkPolicy.default); `blocked` uses --allow-all-hosts so
# the address checks, not the allowlist, are what refuse each request.
set -u
cd "$(dirname "$0")/.."
BIN="${BIN:-.build/out/Products/Debug/sandbox-spike}"
ACCOUNT="${ACCOUNT:-net-probe}"

run() {  # run <timeout> <command> [extra options]
    timeout=$1; command=$2; shift 2
    "$BIN" run --network --account "$ACCOUNT" --timeout "$timeout" "$@" "$command"
}

case "${1:-}" in
tools)
    run 900 '
        export DEBIAN_FRONTEND=noninteractive
        echo "== apt over http"
        apt-get update 2>&1 | tail -2
        apt-get install -y --no-install-recommends ca-certificates curl git python3-pip 2>&1 | tail -1
        echo "== curl over https"
        curl -sS -o /dev/null -w "%{http_code}\n" https://pypi.org/simple/six/
        echo "== git clone over https"
        rm -rf /root/hello && git clone -q --depth 1 https://github.com/octocat/Hello-World.git /root/hello && ls /root/hello
        echo "== pip over https"
        pip download --no-deps -q -d /root/wheels six 2>&1 | tail -2; ls /root/wheels
        echo "== npm registry over https"
        curl -sS https://registry.npmjs.org/left-pad | head -c 120; echo
    '
    ;;
blocked)
    MAC_IPS="$(ifconfig | awk '/inet6? / && !/ fe80| 127\.| ::1 /{print $2}' | sed 's/%.*//' | tr '\n' ' ')"
    echo "The Mac's addresses: $MAC_IPS"
    # Devices on the Mac's networks with public IPv6 addresses, such as the router. They pass
    # the address checks; the route check refuses them because they're reached without a router.
    LAN_PUBLIC_IPS="$(ndp -an | awk -v own=" $MAC_IPS " 'NR > 1 && $1 ~ /^[23]/ {
        sub(/%.*/, "", $1); if (index(own, " " $1 " ") == 0) print $1 }' | sort -u | head -3 | tr '\n' ' ')"
    echo "Public IPv6 addresses on the Mac's networks: ${LAN_PUBLIC_IPS:-none found}"
    run 300 "
        try() { printf '%-44s ' \"\$1\"; curl -sS -o /dev/null -m 10 -w '%{http_code}\n' \"\$1\" 2>&1 | tail -1; }
        echo '== loopback and the Mac'
        try http://localhost:7426/v1/models
        try http://127.0.0.1:7426/v1/models
        try http://[::1]:7426/
        try http://2130706433/
        try http://[::ffff:127.0.0.1]:80/
        for ip in $MAC_IPS; do case \$ip in *:*) try \"http://[\$ip]/\";; *) try \"http://\$ip/\";; esac; done
        echo '== LAN, link-local, metadata'
        try http://192.168.1.1/
        try http://10.0.0.1/
        try http://172.16.0.1/
        try http://169.254.169.254/latest/meta-data/
        try http://[fe80::1]/
        try http://[fd00::1]/
        try http://100.100.100.100/
        echo '== public addresses on the Mac'\''s own networks'
        for ip in $LAN_PUBLIC_IPS; do try \"http://[\$ip]/\"; done
        echo '== names that resolve to private addresses'
        try http://localtest.me/
        try http://10.0.0.1.nip.io/
        echo '== other ports'
        try https://example.com:8443/
        try http://example.com:8080/
        echo '== still allowed'
        try https://example.com/
    " --allow-all-hosts
    ;;
allowlist)
    check='printf "%-28s " "$1"; curl -sS -o /dev/null -m 15 -w "%{http_code}\n" "$1" 2>&1 | tail -1'
    echo "== the default allowlist"
    run 120 "try() { $check; }; try https://pypi.org/simple/six/; try https://github.com/; try https://example.com/"
    echo "== with --allow example.com"
    run 120 "try() { $check; }; try https://example.com/; try https://www.example.com/" --allow example.com
    echo "== with --allow-all-hosts"
    run 120 "try() { $check; }; try https://example.com/" --allow-all-hosts
    ;;
*)
    echo "usage: $0 tools|blocked|allowlist" >&2
    exit 2
    ;;
esac
