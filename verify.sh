#!/usr/bin/env bash
# Run from a checkout. This script never allocates an accelerator.
set -euo pipefail
cd "$(dirname "$0")"
lake --wfail build
lake env leanchecker -v Model Check Observe Encode Selection Schedule GridCover Contract ExpInterval ReusableCDF Limits Specialize Floor
for f in examples/*/Witness.lean; do
    lake env lean "$f"
done
"${PYTHON:-python3}" -m unittest discover -s tests -v
if [ "${1:-}" = "--theory" ]; then
    cd theory
    args=()
    if [ -n "${LEAN_PACKAGES_JSON:-}" ]; then args+=("--packages=$LEAN_PACKAGES_JSON" "--no-cache"); fi
    lake "${args[@]}" --wfail build
    # Each target imports Mathlib into its own environment. Load them in
    # sequence so the checker does not map four copies concurrently.
    for module in Sampling.CDF Sampling.Filters Sampling.Laws Sampling.GumbelRace Sampling.ExpBounds; do
        lake "${args[@]}" env leanchecker -v "$module"
    done
fi
