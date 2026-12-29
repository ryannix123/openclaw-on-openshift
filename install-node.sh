#!/bin/sh
# Install the official Node.js binary for one release line into /usr/local,
# verified against the Node.js release team's signing keys.
#
#   install-node.sh <major> [exact-version]
#
# With no exact version it installs the newest release of <major>, so every
# build picks up Node security releases without anyone bumping a pin. CI
# resolves the version once per run and passes it in, so all variants and
# arches of a run get the same Node.
#
# Why not RHEL's nodejs24 RPM: it links the system SQLite (3.46.1 on RHEL 10),
# which OpenClaw refuses because of the upstream WAL-reset corruption bug. The
# official binary embeds a current SQLite. See README "Why the official
# Node.js binary?".
#
# Verification follows nodejs.org's documented procedure: SHASUMS256.txt is
# checked against its detached signature with the release keyring from
# github.com/nodejs/release-keys, then the tarball against SHASUMS256.txt.
set -eu

major="${1:?usage: install-node.sh <major> [exact-version]}"
want="${2:-}"
want="${want#v}"

case "$(uname -m)" in
  x86_64)  arch=x64 ;;
  aarch64) arch=arm64 ;;
  *) echo "install-node: unsupported arch $(uname -m)" >&2; exit 1 ;;
esac

base=https://nodejs.org/dist
if [ -n "$want" ]; then dir="v${want}"; else dir="latest-v${major}.x"; fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"

fetch() { curl -fsSL --retry 4 --retry-delay 5 -o "$1" "$2"; }

fetch SHASUMS256.txt     "${base}/${dir}/SHASUMS256.txt"
fetch SHASUMS256.txt.sig "${base}/${dir}/SHASUMS256.txt.sig"
fetch pubring.kbx https://raw.githubusercontent.com/nodejs/release-keys/HEAD/gpg-only-active-keys/pubring.kbx
gpgv --keyring "${work}/pubring.kbx" SHASUMS256.txt.sig SHASUMS256.txt

file="$(grep -oE "node-v${major}\.[0-9]+\.[0-9]+-linux-${arch}\.tar\.xz" SHASUMS256.txt | head -1 || true)"
[ -n "$file" ] || { echo "install-node: no Node ${major} linux-${arch} tarball listed in ${dir}" >&2; exit 1; }
if [ -n "$want" ] && [ "$file" != "node-v${want}-linux-${arch}.tar.xz" ]; then
  echo "install-node: asked for ${want}, ${dir} lists ${file}" >&2; exit 1
fi

fetch "$file" "${base}/${dir}/${file}"
grep " ${file}\$" SHASUMS256.txt | sha256sum -c -

tar -xJf "$file" -C /usr/local --strip-components=1 \
  --exclude='*/CHANGELOG.md' --exclude='*/LICENSE' --exclude='*/README.md'

echo "install-node: installed $(/usr/local/bin/node --version) (${arch}), signature and checksum verified"
