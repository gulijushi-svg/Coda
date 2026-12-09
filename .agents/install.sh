#!/usr/bin/env bash
# Idempotent cloud environment setup for Coda (Linux devbox / Ubuntu 24.04).
# Installs Swift 6.1.2 (for syntax checking via `swiftc -parse` and `swift format`),
# ShellCheck (for linting Scripts/*.sh), and ensures Python Pillow is available
# (for Scripts/frame-screenshots.py).
set -euo pipefail

SWIFT_VERSION="6.1.2"
SWIFT_DIR="${HOME}/.local/swift"
# shellcheck disable=SC2016
SWIFT_BIN_EXPORT='export PATH="$HOME/.local/swift/usr/bin:$PATH"'

install_linux_deps() {
  local packages=(
    shellcheck
    binutils
    libc6-dev
    libcurl4-openssl-dev
    libedit2
    libgcc-13-dev
    libpython3-dev
    libsqlite3-0
    libstdc++-13-dev
    libxml2-dev
    libncurses-dev
    pkg-config
    tzdata
    unzip
    zlib1g-dev
  )

  local missing=()
  local pkg
  for pkg in "${packages[@]}"; do
    if ! dpkg-query -W -f='${Status}\n' "$pkg" 2>/dev/null | grep -qx 'install ok installed'; then
      missing+=("$pkg")
    fi
  done

  if [ "${#missing[@]}" -gt 0 ]; then
    sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${missing[@]}"
  fi
}

install_linux_swift() {
  if "${SWIFT_DIR}/usr/bin/swift" --version 2>/dev/null | grep -q "Swift version ${SWIFT_VERSION}"; then
    return 0
  fi

  local arch url_platform tar_suffix
  arch="$(uname -m)"
  case "$arch" in
    x86_64|amd64)
      url_platform="ubuntu2404"
      tar_suffix="ubuntu24.04"
      ;;
    aarch64|arm64)
      url_platform="ubuntu2404-aarch64"
      tar_suffix="ubuntu24.04-aarch64"
      ;;
    *)
      echo "Unsupported Linux architecture for Swift tarball: ${arch}" >&2
      return 1
      ;;
  esac

  local url="https://download.swift.org/swift-${SWIFT_VERSION}-release/${url_platform}/swift-${SWIFT_VERSION}-RELEASE/swift-${SWIFT_VERSION}-RELEASE-${tar_suffix}.tar.gz"
  local tmp_tar
  tmp_tar="$(mktemp /tmp/swift-XXXXXX.tar.gz)"
  trap 'rm -f "${tmp_tar:-}"' RETURN

  mkdir -p "${HOME}/.local"
  curl -fsSL "$url" -o "$tmp_tar"
  rm -rf "$SWIFT_DIR"
  mkdir -p "$SWIFT_DIR"
  tar -xzf "$tmp_tar" --strip-components=1 -C "$SWIFT_DIR"
}

persist_bashrc_path() {
  local bashrc="${HOME}/.bashrc"
  touch "$bashrc"
  # Strip the Debian/Ubuntu non-interactive early-return guard so non-interactive
  # shells sourcing ~/.bashrc via BASH_ENV pick up PATH exports below.
  sed -i '/case \$- in/,/esac/d' "$bashrc" 2>/dev/null || true
  if ! grep -qxF "$SWIFT_BIN_EXPORT" "$bashrc"; then
    printf '%s\n' "$SWIFT_BIN_EXPORT" >> "$bashrc"
  fi
}

ensure_pillow() {
  if command -v python3 >/dev/null 2>&1; then
    if ! python3 -c 'import PIL' >/dev/null 2>&1; then
      python3 -m pip install --no-input Pillow
    fi
  fi
}

if [ "$(uname -s)" = "Linux" ]; then
  if command -v apt-get >/dev/null 2>&1; then
    install_linux_deps
  fi
  install_linux_swift
  persist_bashrc_path
  export PATH="${SWIFT_DIR}/usr/bin:${PATH}"
fi

ensure_pillow
