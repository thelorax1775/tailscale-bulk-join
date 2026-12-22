#!/usr/bin/env bash
# One-command health check: syntax, ShellCheck, bats. Exit 0 = healthy.
# Needs shellcheck, bats and jq; no root, no network, no Proxmox.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
PATH="$HOME/.hermes/tools/bin:$HOME/.hermes/tools/bats-core/bin:$PATH"

missing=0
for tool in shellcheck bats jq; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "check.sh: required tool '$tool' not found in PATH (install shellcheck, bats and jq)" >&2
    missing=1
  fi
done
[ "$missing" -eq 0 ] || exit 2

echo "== bash -n =="
bash -n tailscale-bulk-deploy.sh

echo "== shellcheck =="
shellcheck tailscale-bulk-deploy.sh check.sh tests/*.bash tests/*.bats tests/stubs/host/* tests/stubs/guest/*

echo "== bats =="
bats tests

echo "check.sh: OK"
