#!/bin/bash
# Run the same Mac contracts locally and in CI. Cargo may fetch locked crates.
set -euo pipefail
cd "$(dirname "$0")/.."
source macos/engine-env.sh
report=$(mktemp)
trap 'rm -f "$report"' EXIT

# libtest can exit successfully even if a renamed test no longer matches.
require_pass() {
    local prefix
    for prefix in "$@"; do
        if ! grep -q "^test $prefix.* ok$" "$report"; then
            echo "No passing contract for $prefix" >&2
            exit 1
        fi
    done
}

if [[ $# == 1 && "$1" == --media ]]; then
    # Separate pass for machines with FFmpeg and ffprobe.
    cargo test --release --locked --test mac_engine media_ -- --format pretty --color never | tee "$report"
    require_pass media_
    media_checks=(engine::covered_video_is_a_separate_copy mega::combined_pdf_page_order_and_no_overwrite)
    cargo test --release --locked --lib -- "${media_checks[@]}" --format pretty --color never | tee "$report"
    require_pass "${media_checks[@]}"
    exit 0
elif [[ $# != 0 ]]; then
    echo "Usage: $0 [--media]" >&2
    exit 2
fi

cargo check --locked --all-targets
cargo test --release --locked --bin quant-mac-engine -- --format pretty --color never | tee "$report"
require_pass cli_

# The other integration cases require a known FFmpeg build.
cargo test --release --locked --test mac_engine cli_ -- --format pretty --color never | tee "$report"
require_pass cli_

filters=(engine::download::tests::youtube_sizes_are_capped_in_every_mode
         narration_core::tests:: engine::link_tests:: engine::public_links:: engine::every_error_has_english_text
         engine::mac_tools::platform_names_and_bundle_minimum engine::mac_media::
         engine::export_keeps_existing_files mega::tests::converter_choices_match_the_engine
         split::split_sample_preserves_peaks_and_quantization split::split_block_continuity)
cargo test --release --locked --lib -- "${filters[@]}" --format pretty --color never | tee "$report"
require_pass "${filters[@]}"
