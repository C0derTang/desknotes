#!/usr/bin/env bash
# Repo gate: format lint + build + tests. Builders must pass this before opening a PR.
set -euo pipefail
cd "$(dirname "$0")/.."
echo "== swift format lint"
swift format lint --strict --recursive --parallel Sources Tests Package.swift
echo "== swift build"
swift build
echo "== swift test"
swift test
echo "== OK"
