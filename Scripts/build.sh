#!/usr/bin/env bash
# Builds the worker into build/worker with WorkerKit's worker-build:
# worker.mjs (the entry module) and WorkerKit.wasm.
#
#   Scripts/build.sh            release build
#   Scripts/build.sh -c debug   debug build
# Extra arguments go to `swift package worker-build`.
set -euo pipefail
cd "$(dirname "$0")/.."

swift package --allow-writing-to-package-directory worker-build --product FlareMailWasm "$@" -- --build-system native
ls -l build/worker
