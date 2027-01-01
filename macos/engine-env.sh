# Sourced from the project root by the app and Rust checks.
# Keep older Cargo artifacts that predate the content key out of Mac builds.
# Dependencies are reusable across edits. A Swift-only edit leaves the key alone.
export MACOSX_DEPLOYMENT_TARGET=15.0
QUANT_MAC_ENGINE_STAMP="$(python3 macos/source-stamp.py --engine)"
export QUANT_MAC_ENGINE_STAMP
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/target}/quant-mac"
