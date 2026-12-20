#!/usr/bin/env bash
set -euo pipefail

if command -v pwsh >/dev/null 2>&1; then
  exit 0
fi

version=7.4.13
sha256=59e5df675dacbfe45374c32c1bf2480168a33243423c9b19252d0476fd1b748c
install_dir="${RUNNER_TEMP:?}/pwsh-${version}"
url="https://github.com/PowerShell/PowerShell/releases/download/v${version}/powershell-${version}-linux-x64.tar.gz"

if [ ! -x "$install_dir/pwsh" ]; then
  stage_dir=$(mktemp -d "${RUNNER_TEMP}/pwsh-${version}.XXXXXX")
  archive=$(mktemp "${RUNNER_TEMP}/powershell-${version}-linux-x64.XXXXXX.tar.gz")
  trap 'rm -rf "$stage_dir" "$archive"' EXIT INT TERM
  curl -fsSL --retry 3 "$url" -o "$archive"
  printf '%s  %s\n' "$sha256" "$archive" | sha256sum -c -
  tar -xzf "$archive" -C "$stage_dir"
  chmod +x "$stage_dir/pwsh"
  rm -rf "$install_dir"
  mv "$stage_dir" "$install_dir"
fi

echo "$install_dir" >> "${GITHUB_PATH:?}"
