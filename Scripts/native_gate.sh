#!/usr/bin/env bash
set -euo pipefail

# macOS and Linux gate: real PTY tests plus both modules' API baselines.
# SwiftTerm and the PTY layer do not support Windows or WASI.

script_source="${BASH_SOURCE[0]}"
if command -v realpath >/dev/null 2>&1; then
  script_path="$(realpath "$script_source")"
else
  script_path="$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$script_source")"
fi

# Structural resolution (script lives at Scripts/): the coordination overlay
# materializes this repo WITHOUT .git and nested inside the coordination repo's checkout, so a
# git-toplevel lookup would escape to the wrong root.
repo_root="$(cd "$(dirname "$script_path")/.." && pwd)"

cd "$repo_root"

run_swift() {
  if command -v swiftly >/dev/null 2>&1; then
    swiftly run swift "$@"
  else
    swift "$@"
  fi
}

# Tests include process-wide stdout capture alongside real PTY subprocesses.
# A suite-local .serialized trait does not serialize unrelated suites.
run_swift test --no-parallel

Scripts/check_public_api_baseline.sh

# A consumer resolves SwiftTerm independently of this package's lock.
# Keep relative dependency paths valid, and leave the checkout untouched.
(
  fresh="$(mktemp -d "$repo_root/../.swiftterm-resolution.XXXXXXXX")"
  trap 'rm -rf "$fresh"' EXIT
  cp -R Package.swift Sources Tests "$fresh/"
  if [[ -f Package.resolved ]]; then
    cp Package.resolved "$fresh/"
  fi
  run_swift package --package-path "$fresh" update swiftterm
  run_swift test --package-path "$fresh" --no-parallel
)
