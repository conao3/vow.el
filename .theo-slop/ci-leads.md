# CI WIN candidates

## Version check | High win potential x Med risk

The separate Ubuntu job in ci.yml lines 45-54 installs Nix and enters the default shell. The workflow declares no persistent store cache. Binary substitutes may still be available. The shell includes Emacs 31 and Keg alongside Make, jq and elsmith. Makefile lines 38-44 invoke only elsmith, jq and shell utilities on one file, vow.el.

Measure cold and warm setup, shell realization and check time separately. Compare a minimal shell retaining the locked elsmith input with a store cache keyed by OS, architecture and flake.lock. Check the elsmith closure before assuming that removing direct shell inputs avoids their download. Keep the diagnostic filter, line offsets, tool failure exits and job status. Compare a clean file and a fixture with a known version violation. Count runner time and critical path separately because the matrix runs concurrently.

## Matrix bootstrap | Low win potential x Med risk

Both check jobs clone the current Keg HEAD at ci.yml lines 37-40. Measure checkout and dependency setup before caching. A mutable HEAD needs an explicit refresh policy. Preserve required 31.1 and advisory snapshot coverage, lint and both load modes.

Release.yml uses manual dispatch, one 31.1 verification and a bundle handoff. It has no Nix version job. Leave dispatch, permissions and delivery untouched.

These estimates are qualitative. No hosted timings are available from the local cort baseline. No workflow or action lock edits are required.
