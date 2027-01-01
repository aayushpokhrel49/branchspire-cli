#!/bin/sh
# Copyright 2026 The Gitea Authors. All rights reserved.
# SPDX-License-Identifier: MIT
#
# install.sh downloads the bh binary for this system from the BranchSpire CLI releases, verifies
# its SHA-256 checksum and installs it.
#
#   curl -fsSL https://raw.githubusercontent.com/aayushpokhrel49/branchspire-cli/main/scripts/install.sh | sh
#   curl -fsSL https://raw.githubusercontent.com/aayushpokhrel49/branchspire-cli/main/scripts/install.sh | sh -s -- --nightly
#
# --nightly installs the latest build of the main branch instead of a release; --version VERSION
# installs that version.
#
# Environment variables:
#   GITEA_CLI_VERSION       version to install, such as 1.0.0, or nightly (default: the latest release)
#   GITEA_CLI_INSTALL_DIR   directory to install bh into (default: /usr/local/bin when it is
#                           writable, else ~/.local/bin)
#   GITEA_CLI_DOWNLOAD_URL  base URL of the release files (default: https://github.com/aayushpokhrel49/branchspire-cli/releases/download)

set -eu

custom_download_url=${GITEA_CLI_DOWNLOAD_URL:-}
download_url=${custom_download_url:-https://github.com/aayushpokhrel49/branchspire-cli/releases/download}
releases_latest=https://github.com/aayushpokhrel49/branchspire-cli/releases/latest

fail() {
  echo "install.sh: $*" >&2
  exit 1
}

fetch() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL -o "$2" "$1"
  elif command -v wget >/dev/null 2>&1; then
    wget -q -O "$2" "$1"
  elif [ "$(uname -s)" = OpenBSD ]; then
    ftp -MV -o "$2" "$1" # base OpenBSD has neither curl nor wget, but its ftp speaks HTTPS
  else
    fail "curl or wget is required"
  fi
}

platform() {
  case $(uname -s) in
    Linux) os=linux ;;
    Darwin) os=darwin ;;
    FreeBSD) os=freebsd ;;
    OpenBSD) os=openbsd ;;
    *) fail "unsupported system $(uname -s); download bh from $download_url" ;;
  esac
  case $(uname -m) in
    x86_64 | amd64) arch=amd64 ;;
    aarch64 | arm64) arch=arm64 ;;
    armv8l | armv7*) arch=arm-7 ;;
    armv6*) arch=arm-6 ;;
    armv5*) arch=arm-5 ;;
    *) fail "unsupported architecture $(uname -m); download bh from $download_url" ;;
  esac
  case $os-$arch in
    freebsd-arm*) fail "no bh build for FreeBSD on $(uname -m); download bh from $download_url" ;;
    openbsd-arm-*) fail "no bh build for OpenBSD on $(uname -m); download bh from $download_url" ;;
  esac
  echo "$os-$arch"
}

latest_version() {
  fetch "$releases_latest" "$work/release.html" || fail "cannot read the latest release; set GITEA_CLI_VERSION"
  version=$(sed -n 's|.*<meta property="og:url" content="[^"]*/releases/tag/v\{0,1\}\([^"]*\)".*|\1|p' "$work/release.html" | head -n 1)
  [ -n "$version" ] || fail "cannot read the latest release; set GITEA_CLI_VERSION"
  echo "$version"
}

digest() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | cut -d' ' -f1
  elif command -v sha256 >/dev/null 2>&1; then
    sha256 -q "$1"
  else
    fail "sha256sum, shasum or sha256 is required to verify the download"
  fi
}

install_dir() {
  if [ -n "${GITEA_CLI_INSTALL_DIR:-}" ]; then
    echo "$GITEA_CLI_INSTALL_DIR"
  elif [ -w /usr/local/bin ]; then
    echo /usr/local/bin
  else
    echo "$HOME/.local/bin"
  fi
}

requested=${GITEA_CLI_VERSION:-}
while [ $# -gt 0 ]; do
  case $1 in
    --nightly) requested=nightly ;;
    --version)
      [ $# -gt 1 ] || fail "--version needs a version, such as 1.0.0"
      requested=$2
      shift
      ;;
    *) fail "unknown option $1; use --nightly or --version VERSION" ;;
  esac
  shift
done

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

version=${requested:-$(latest_version)}
version=${version#v}
# Nightly builds of the main branch are published as version main-nightly.
[ "$version" != nightly ] || version=main-nightly
release_dir=$version
# GitHub release tags carry a v prefix; nightly releases use the branch tag itself.
if [ -z "$custom_download_url" ] && [ "$version" != main-nightly ]; then
  release_dir="v$version"
fi
file="branchspire-cli-$version-$(platform)"
# The compressed file is smaller; without xz, the plain binary is downloaded instead.
if command -v xz >/dev/null 2>&1; then
  file="$file.xz"
fi
url="$download_url/$release_dir/$file"

echo "Downloading bh $version ($file)"
fetch "$url" "$work/$file" || fail "cannot download $url"
if fetch "$download_url/$release_dir/checksums.txt" "$work/checksums.txt"; then
  expected=$(awk -v file="$file" '$2 == file { print $1; exit }' "$work/checksums.txt")
  [ -n "$expected" ] || fail "checksums.txt does not list $file"
else
  fetch "$url.sha256" "$work/$file.sha256" || fail "cannot download the checksum of $file"
  expected=$(cut -d' ' -f1 "$work/$file.sha256")
  [ -n "$expected" ] || fail "cannot read the checksum of $file"
fi
[ "$(digest "$work/$file")" = "$expected" ] || fail "checksum mismatch for $file; not installing"

binary="$work/bh"
case $file in
  *.xz) xz -dc "$work/$file" >"$binary" ;;
  *) mv "$work/$file" "$binary" ;;
esac
chmod 755 "$binary"

dir=$(install_dir)
mkdir -p "$dir"
mv "$binary" "$dir/bh" || fail "cannot write to $dir; set GITEA_CLI_INSTALL_DIR to a writable directory"
echo "Installed bh $version to $dir/bh"
case ":$PATH:" in
  *":$dir:"*) ;;
  *) echo "Add $dir to your PATH to run bh" ;;
esac
