#!/usr/bin/env bash
# Builds the worker into build/worker: WorkerKit's worker-build writes
# worker.mjs and WorkerKit.wasm, and this copies the entry module next to them.
#
#   Scripts/build.sh            release build
#   Scripts/build.sh -c debug   debug build
# Extra arguments go to `swift package worker-build`.
set -euo pipefail
cd "$(dirname "$0")/.."

swift package --allow-writing-to-package-directory worker-build --product FlareMailWasm "$@" -- --build-system native
cp JavaScript/index.mjs build/worker/index.mjs
ls -l build/worker
