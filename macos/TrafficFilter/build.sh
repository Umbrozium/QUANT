#!/bin/bash
# Keep the optional Network Extension outside the default build and distribution.
set -euo pipefail
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
exec python3 "$(dirname "$0")/package_filter.py" "$@"
