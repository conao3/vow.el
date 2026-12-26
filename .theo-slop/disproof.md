# Stage 2 independent disproof

Reviewed f9ff68fddb1cce71b1cd01679faee9ae18994747. One finding survived in part, seven were disproved and one was vetoed. Keep all 130 cort cases.

## Sole recommendation

**G, vow/recent-8 only.** In test/vow-tests.el lines 989-997, the body checks buffer liveness after suspension. The helper ignores the value returned by vow-wait. Line 1186 therefore accepts both correct disposal and premature disposal. Compare the two existing observations with (t nil). Early disposal gives (nil nil) and a leak gives (t t). This follows the README resource contract and vow.el lines 1388-1392 and 1462-1463. Leave the quit and process loops unchanged. New deadlines change failure behavior, and forcing exit inside custom startup restricts sentinel timing.

## Rejected changes

| ID | Decision and decisive evidence |
|---|---|
| A | Disproved. Already-due timers can bypass the timed poll and change when buffer and instrumented continuations resume. |
| B | Disproved. Controlled releases change interleaving with the lazy iterator and can impose the disposal order under test. |
| C | Disproved. Pending before cleanup starts proves little. One event turn also shortens the empty race observation. |
| D | Disproved. Early stopping can miss a second warning. Active draining can conceal failure to replace a cancelled timer. |
| E | Disproved. Inline sentinel cleanup and queued filter cleanup differ. A queue marker does not cover later process events. |
| F | Disproved. The outcome helper suppresses errors, throw can leave disposal running, and wrapper removal saves no subprocess. |
| V | Victim-sleep veto. Preserve every timeout, cancellation, startup, inherited stderr and child interruption fixture. The parent wait at 1749 is separate from the protected child sleep at 1743. |
| T | Disproved as a pruning target. Keep reentry, keyboard quit, latency sampling and both stress workloads. |

## Compatibility and evidence limits

The pinned commit differs from 205af0d only in audit files. All 64 distinct snapshot names occur in README.org. Preserve the root vow type as well as the vow- names scanned by mapatoms, including generated accessors, conditions, macros and dynamically bound settings. The table check also uses intern-soft. Keep both keyed policies and public wrappers intact.

The Makefile loads the same lexical helpers for source and bytecode with cort-test-run. The test directory is excluded by .elpaignore. No packaged caller or CLI flag depends on the private buffer helper. The recommendation leaves the package and downstream calling conventions unchanged. External consumers were not executed.

This was a static review. The baseline reports ten passing pairs with no candidate timings. No speedup is claimed. Detailed evidence and scope limits are in disproof.json.
