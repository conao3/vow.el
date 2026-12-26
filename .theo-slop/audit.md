# Stage 1 audit of vow.el

**Keep all 130 cases.** The best low-risk experiment is to retain asynchronous timer delivery with zero delay in group A. Group B offers a larger nominal delay budget but must preserve sequential disposal. No whole assertion is demonstrably incapable of failing.

## Baseline

At 205af0d01731b55db545239d13799cec1c8b7c64 the 12 cort groups pass in all ten fresh processes per mode. The median wall times are 7.302829356 s for source, 4.1071353775 s for bytecode and 11.473016288 s for paired runs. All 2,600 comparisons pass. Zero observed flakes leaves scheduling risk on other machines.

See baseline.json for individual readings, commands and dependency revisions. The VM uses a local unoptimized Emacs 31.1 build. Direct cort runs omit Keg, lint, Nix setup and the snapshot matrix leg. Nix is unavailable. Source and bytecode are two baseline modes. There is no candidate implementation, after timing or measured speedup.

## Case review

The audit.json rows use cort execution order, assertion and helper lines in test/vow-tests.el, and review IDs. A keep row retains its existing coverage. Multiple IDs separate a fixture from its observer. Estimates below count requested durations per mode, excluding setup, scheduling overhead and overlapping losing timers. They are not additive wall-time predictions.

| ID | Win x risk | Test lines | Review |
|---|---|---|---|
| A | Med x Low | 70, 96, 463, 475, 491, 727, 750, 1782-1794 | Ten 10 ms delays model suspension. Preserve a pending timer at each site, including all three instrumented forms. |
| B | Med x Med | 908-961 | 40 ms for keyed and sequence inputs, 30 ms for mapper steps, 90 ms for nine resource disposals and 30 ms for three bodies. Use gates to distinguish starting a step from finishing it. Preserve iterator close, rejection and partial initialization order. |
| C | Low x Med | 189-239 | 60 ms on the nominal completed paths. The three 50 ms losers can outlive their assertions. Resolve the second racer first, hold the first pending through the observation, then settle it and check stability. Preserve immediate rejection, nil values, vector order and a turn for empty race. |
| D | Low x Med | 310, 362, 418, 429, 1321 | 90 ms of timer delays plus a process wait capped at 20 ms. Use bounded completion checks. At 429 only external dispatch proves a cancelled timer is replaced. At 1321 observe the warning after both callbacks. |
| E | Low x Low | 1725, 1749 | 60 ms of parent waits. The sentinel cleans up inline, while a failing message callback enqueues buffer cleanup. Check the first on return and the second behind a queue barrier with a deadline. |
| F | Low x Low | 89-90, 138, 1066, 1353-1354, 1402 | Wait for the last registered reaction directly. A pending resolver suffices for identity. Review the extra turn after throw for late side effects. The delay completion case waits twice. The output wrapper has no closures. |
| G | Low x Med | 789, 989-997, 1075, 1498 | The quit loop only counts caught quits. The dead-process loop has no overall deadline. The custom startup loop can stop on a quiet interval. Bound all three and assert the expected exit state. Check both buffer observations. |
| V | Low x High | 289, 1248-1369, 1429, 1507-1625, 1743 | Veto changes to the long operations listed below. |
| T | Low x High | 328, 352, 380-389, 662, 1357 | Preserve reentry, quit delivery, the median of eleven four-timer chains under 10 ms, 6,000 awaits and 1,000 disposals. |

## Victim-sleep veto

- The 10 s delay at 289 must outlast the 50 ms deadline. The waiter leaves its timer pending. A later experiment can cancel it after checking timeout. The separate 10 ms deadline at 395 exercises input-aware waiting.
- The 30 s delays and token timer at 1248, 1269, 1278, 1283, 1294, 1343, 1347 and 1369 exercise cancellation or suppression of startup. Preserve timer registration counts, callback removal, reason identity and catch behavior.
- The grandchild at 1429 holds stderr open for 5 s beyond the 2 s wait bound. The implementation gives stderr 100 ms of grace. A short child can mask a missing close.
- The 30 s subprocesses at 1507, 1529, 1537 and 1625 must be terminated or prevented from starting. The child at 1743 must be interrupted before its second message. Keep both startup cancellation timings and all live-process and buffer checks.

## Assertion and source review

The delayed cleanup at 189 only checks the original rejection. A premature pass-through can return the same reason. Hold cleanup pending and inspect the outer state before resolving it. At 996 the body computes liveness but the helper returns only the later check. Early disposal can pass, while a leaked buffer still fails. The literal ok at the end of stack validation checks that disposing a dead process does not signal. The README checks currently scan actual symbols, table entries and six anchors. Empty tables or navigation could make the latter checks vacuous.

Cort evaluates forms dynamically. Retain lexical helpers that capture callbacks. The outcome helper distinguishes a pending timeout from a rejected timeout but suppresses other wait errors, so retain the direct signal checks. The 1, 5, 10 and 30 second wait bounds generally cap failure latency. Zero-delay timers and explicit resolver gates preserve event ordering.

In vow.el, retain the queue and rejection boundaries, cancellation cleanup, process sentinels, generator rewrite and Edebug entry, and stack unwinding. The keyed combinators at 600-617 duplicate the key reconstruction, but each relies on vow-try for malformed inputs and a distinct aggregation policy. The public catch and process wrappers preserve call signatures. No source removal is justified. The 64-name snapshot uses loaded functions, variables, conditions and classes, including generated accessors and the root vow type, excluding double-hyphen internals. The directory locals only control indentation.

Stage 2 can challenge each group independently by testing opposite completion orders and deliberately stalled callbacks. For surviving candidates compare alternating baseline and candidate runs within each load mode on the same VM configuration.
