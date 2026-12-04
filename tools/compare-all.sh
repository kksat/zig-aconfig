#!/usr/bin/env bash
# Full pinned comparison (the parity gate): set up the environment, build,
# then run all comparison scenarios.
set -euo pipefail
cd "$(dirname "$0")/.."

tools/setup-compare-env.sh
zig build
tools/compare.sh
