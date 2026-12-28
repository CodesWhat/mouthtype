#!/usr/bin/env bash
# End-to-end signed apt flow in a disposable Debian or Ubuntu container (run as root, repo mounted at /ws or
# passed as $1): throwaway GPG key, build two versions, publish v1, apt update, apt install, publish v2,
# apt upgrade, then confirm a tampered index and an untrusted key are both rejected.
# Pass --desktop after the repo path to test the matched desktop pair on a compatible distro.
set -euo pipefail

if [ "$#" -gt 2 ] || { [ "$#" -eq 2 ] && [ "$2" != --desktop ]; }; then
    echo "usage: test-apt-repo.sh [REPO [--desktop]]" >&2
    exit 2
fi
packages=(mouthtype-linux)
if [ "${2:-}" = --desktop ]; then
    packages+=(mouthtype-linux-desktop)
fi

root=$(cd "${1:-/ws}" && pwd)
[ "$(id -u)" = 0 ] || { echo "run as root inside a disposable container" >&2; exit 2; }
export DEBIAN_FRONTEND=noninteractive GNUPGHOME=/tmp/throwaway-gnupg
step() { printf '\n== %s\n' "$*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
verify_install() {
    local version=$1 package screenshot
    for package in "${packages[@]}"; do
        [ "$(dpkg-query -W -f='${db:Status-Status} ${Version}' "$package")" = "installed $version" ] \
            || fail "$package is not installed at $version"
    done
    step "verified ${packages[*]} at $version"
    mouthtype-linux capabilities >/dev/null
    if [ "${#packages[@]}" -eq 2 ]; then
        step "render Settings offscreen at $version"
        screenshot="/tmp/mouthtype-signed-apt-$version.png"
        rm -f "$screenshot"
        runuser -u mt-apt -- env QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software \
            timeout --kill-after=5s 60s mouthtype-desktop --page home --screenshot "$screenshot"
        [ -s "$screenshot" ] || fail "offscreen settings window did not render at $version"
    fi
}

publish_pair() {
    local signing_key=$1 version=$2
    local debs=(--deb "/tmp/debs/mouthtype-linux_${version}_amd64.deb")
    if [ "${#packages[@]}" -eq 2 ]; then
        debs+=(--deb "/tmp/debs/mouthtype-linux-desktop_${version}_all.deb")
    fi
    bash "$root/packaging/debian/build-apt-repo.sh" --output /tmp/site --key "$signing_key" \
        --url http://127.0.0.1:8000 "${debs[@]}" >/dev/null
}

# shellcheck disable=SC1091
. /etc/os-release
echo "$PRETTY_NAME"

step "tools"
apt-get update -qq
apt-get install -y -qq --no-install-recommends python3 dpkg-dev apt-utils gnupg gzip xz-utils ca-certificates util-linux >/dev/null
if [ "${#packages[@]}" -eq 2 ]; then
    useradd --create-home mt-apt
fi

step "throwaway key (never reused, lives only in this container)"
mkdir -m 700 "$GNUPGHOME"
gpg --batch --pinentry-mode loopback --passphrase '' --quick-generate-key 'Mouthtype Test Throwaway <test@invalid>' ed25519 sign never 2>/dev/null
key=$(gpg --batch --list-secret-keys --with-colons | awk -F: '$1 == "fpr" {print $10; exit}')
echo "key $key"

step "build v1 and v2"
mkdir -p /tmp/debs /tmp/site
# PREBUILT_DEBS=DIR (holding 0.3.0-1 and 0.3.1-1) skips building, for images whose tar cannot run on the host kernel.
if [ -n "${PREBUILT_DEBS:-}" ]; then
    cp "$PREBUILT_DEBS"/mouthtype-linux_0.3.[01]-1_amd64.deb /tmp/debs/
    if [ "${#packages[@]}" -eq 2 ]; then
        cp "$PREBUILT_DEBS"/mouthtype-linux-desktop_0.3.[01]-1_all.deb /tmp/debs/
    fi
else
    bash "$root/packaging/debian/build-deb.sh" --output /tmp/debs --version 0.3.0-1 >/dev/null
    bash "$root/packaging/debian/build-deb.sh" --output /tmp/debs --version 0.3.1-1 >/dev/null
fi
ls /tmp/debs

step "publish v1"
publish_pair "$key" 0.3.0-1
python3 -m http.server 8000 --directory /tmp/site --bind 127.0.0.1 >/tmp/http.log 2>&1 &
server=$!
trap 'kill "$server" 2>/dev/null || true' EXIT
sleep 1
find /tmp/site -type f | sort
gpg --batch --verify /tmp/site/dists/stable/Release.gpg /tmp/site/dists/stable/Release 2>&1 | tail -2
gpg --batch --verify /tmp/site/dists/stable/InRelease 2>&1 | tail -2

step "client: add source (one-time), apt update, apt install"
install -d -m 755 /etc/apt/keyrings
install -m 644 /tmp/site/mouthtype-archive-keyring.gpg /etc/apt/keyrings/mouthtype-archive-keyring.gpg
install -m 644 /tmp/site/mouthtype.sources /etc/apt/sources.list.d/mouthtype.sources
cat /etc/apt/sources.list.d/mouthtype.sources
apt-get update 2>&1 | tee /tmp/update.log
grep -q "127.0.0.1:8000 stable InRelease" /tmp/update.log || fail "apt update did not fetch the signed repo"
if grep -qE "^(W|E):" /tmp/update.log; then fail "apt update warned"; fi
apt-cache policy mouthtype-linux | sed -n 1,5p
if [ "${#packages[@]}" -eq 2 ]; then
    apt-get install -y --no-install-recommends "${packages[@]}" >/dev/null
else
    apt-get install -y mouthtype-linux >/dev/null
fi
verify_install 0.3.0-1

step "publish v2, apt update, apt upgrade"
publish_pair "$key" 0.3.1-1
apt-get update -qq
if [ "${#packages[@]}" -eq 2 ]; then
    apt-get install -y --no-install-recommends --only-upgrade "${packages[@]}"
else
    apt-get upgrade -y 2>&1 | grep -E "mouthtype|upgraded"
fi
verify_install 0.3.1-1

# Use fresh lists so HTTP cache timestamps cannot hide a changed signature.
check_rejection() {
    local lists log
    lists=$(mktemp -d)
    chmod 755 "$lists"
    log="$lists/update.log"
    if apt-get -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/mouthtype.sources \
        -o Dir::Etc::sourceparts=- -o Dir::State::lists="$lists" update >"$log" 2>&1 ||
        ! grep -qiE "$1" "$log"; then
        cat "$log"
        fail "expected apt signature rejection"
    fi
    echo "rejected: ok"
}

step "negative: tampered Release is rejected"
sed -i 's/^Label: Mouthtype/Label: Tampered/' /tmp/site/dists/stable/Release /tmp/site/dists/stable/InRelease
check_rejection 'BADSIG|bad signature|signature verification failed|signature.*invalid|message has been manipulated'

step "negative: repo re-signed by a different key is rejected"
export GNUPGHOME=/tmp/other-gnupg
mkdir -m 700 "$GNUPGHOME"
gpg --batch --pinentry-mode loopback --passphrase '' --quick-generate-key 'Other <other@invalid>' ed25519 sign never 2>/dev/null
other=$(gpg --batch --list-secret-keys --with-colons | awk -F: '$1 == "fpr" {print $10; exit}')
publish_pair "$other" 0.3.1-1
check_rejection 'NO_PUBKEY|missing key|no public key'

step "client: purge"
apt-get purge -y "${packages[@]}" >/dev/null
for package in "${packages[@]}"; do
    if dpkg-query -s "$package" >/dev/null 2>&1; then fail "$package was not purged"; fi
done
[ ! -e /usr/bin/mouthtype-linux ] || fail "core launcher left after purge"
[ ! -e /usr/bin/mouthtype-desktop ] || fail "desktop launcher left after purge"
echo; echo "PASS apt flow on $PRETTY_NAME"
