# AGENTS.md

`vow.el` is an Emacs Lisp package: Promises/A+ and async/await.

## Layout

- `vow.el`: the package.
- `test/vow-tests.el`: tests written with cort. The test file does not provide a feature, as MELPA requires.
- `Keg`: package recipe and development dependencies for keg. The async package is a development dependency because `vow-async-start` requires it at call time.
- `Makefile`: the `build`, `lint`, `test`, `version-check`, `check`, and `clean` targets.
- `flake.nix`: the development shell (Emacs 31, GNU Make, jq, keg, elsmith), `nix run` (Emacs with the package loaded), and `nix fmt`.
- `.github/workflows/ci.yml`: runs `make lint test` on every Emacs version in the matrix and `nix develop --command make version-check` in a dedicated `version-check` job. Every job has a timeout, and a new push to a pull request cancels its previous run.
- `.github/workflows/release.yml`: on manual dispatch from master, bumps the `;; Version:` header of `vow.el` and the version in `flake.nix`, runs `make lint test`, pushes the commit with the tag `v<version>`, and creates the GitHub Release. Release with `gh workflow run release.yml --ref master -f version_bump=patch`; never push tags by hand.

## Verification

Run the checks inside the development shell:

```sh
nix develop --command make check
```

`make check` runs `keg lint` (`package-lint`, `byte-compile`, and `checkdoc`), the `cort` test suite against both interpreted `vow.el` and byte-compiled `vow.elc`, and `elsmith` `version-check` (`emacs-version-requirement`).

## Conventions

- Prefix every symbol with `vow-` (and internal symbols with `vow--`).
- Keep the lower bound of `Package-Requires` in the CI matrix. The lower bound is the latest stable Emacs release at the time the package is created (`31.1`).
- When a workflow or a `uses:` line changes, run `gh actions-lock` and commit `.github/workflows/actions.lock` together with the workflow.

## Design

- Vows follow Promises/A+: they settle once, a vow resolved with another `vow` (`vow-p`) adopts its state, adoption cycles across chains of pending vows (`vow--adopting` / `vow--adoption-cycle-p`) settle to `(vow-cycle)`, and handlers run from the job queue (`vow--enqueue` / `vow--drain`), never synchronously, in registration order.
- `vow--schedule` checks `(memq vow--timer timer-list)` so externally cancelled timers do not stall the queue. `vow--drain` binds `inhibit-quit` only when `throw-on-input` is non-nil (`while-no-input`) and isolates non-`quit` errors signaled by jobs via `display-warning` so a failing `vow-unhandled-rejection-function` cannot abort remaining jobs or an unrelated `vow-wait`.
- `vow-wait` drains already-queued jobs once before checking its deadline so `(vow-wait VOW 0)` settles queued work instead of timing out immediately.
- A rejection reason is an error object `(ERROR-SYMBOL . DATA)` when it comes from a signal. `vow--signal` signals error objects directly (recording copied data tails in the weak hash table `vow--signal-table` so `vow--reason` preserves `eq` identity) and wraps non-error reasons in `(vow-rejected REASON)` tagged in `vow--signal-table` with the `defvar` uninterned marker `vow--wrapped-tag`. `vow--reason` unwraps only `vow--signal`-created wrappers, leaving user-signaled `(signal 'vow-rejected ...)` error objects intact.
- The helpers that the async macros call at expansion time (`vow--yield-p-forms`, `vow--yield-p`, `vow--rewrite-forms`, `vow--rewrite`, `vow--expand`) are in `eval-and-compile`, because `vow-from-async` uses `vow-async` in the same file.
- `vow--expand` wraps the iterator return value with a unique `completion` marker so user-signaled or rejected `iter-end-of-sequence` errors are distinguished from normal completion, and binds `vow--in-async` in `macroexpand-all-environment` so `vow-await` and `vow-using` diagnose expansion outside `vow-async`, `vow-lambda`, or `vow-defun`.
- `vow--yield-p` and `vow--rewrite` walk expression positions of post-`macroexpand-all` special forms (`let`, `let*`, `setq`, `cond`, `condition-case`, `unwind-protect`, `save-current-buffer`, `save-excursion`, `save-restriction`, `cl-locally`, `defvar`, `defconst`, `interactive`, `quote`, `function`). Around `vow-await`, `save-current-buffer` and `save-excursion` become `unwind-protect` forms, `cl-locally` becomes `progn`, and `condition-case` replaces a `nil` variable with a dummy gensym and desugars `:success` clauses. `vow--rewrite` signals clear expansion-time errors for `vow-await` inside `save-restriction`, a nested lambda, or a cleanup form of `unwind-protect`.
- `vow-using` follows the transposition of `await using` in the Explicit Resource Management proposal: it validates 2-element `(VAR INIT)` and 3-element `(VAR INIT DISPOSER)` bindings, catches body errors with `condition-case`, disposes through a `vow-stack` (`vow-stack-new` takes no arguments and `vow-stack-use` checks `vow--disposable-p` at registration time), and signals the final error (chaining disposal errors via `vow-suppressed`).
- The ECMAScript features are taken from the TC39 lists of finished proposals (https://github.com/tc39/proposals/blob/main/finished-proposals.md) and active proposals (https://github.com/tc39/proposals). vow includes the finished proposals and the stage 3 proposals.
- Handlers catch errors with `(debug error)`, so `debug-on-error` still enters the debugger at the signal.
- `vow--spawn` tracks the current buffer across steps (signaling `(vow-buffer-killed BUFFER)` in a temporary buffer if the tracked buffer was killed while waiting) and restores the caller's current buffer after each step.
- A `quit` in an executor, a handler, or async code rejects the vow with `(quit)` and is signaled again, so that `C-g` interrupts `vow-wait` and leaves no running job's vow pending.
- Combinators reject the returned vow when an argument is malformed; they do not signal synchronously.
- Cancellation tokens (`vow-token-create`, `vow-token-any`, `vow-token-timeout`) pop callbacks live during `vow-token-cancel` so `vow-token-remove` from an earlier callback skips unrun callbacks, and `vow-token-timeout` reports timer-time callback errors with `display-warning`.
- Edebug: the async macros use `def-body` in their Edebug specs. `vow--expand` takes the body out of the `edebug-enter` wrapper and runs each generator step through `vow--edebug-enter`, carrying the execution mode of one step over to the next.
- Interactive Edebug behavior is checked with `emacs -nw` in tmux: step with SPC past an await, `g` to a breakpoint after several awaits, and an uncaught error.
- Tests are functions in the lexically bound test file, and the cort forms only call them, because cort evaluates its forms with dynamic binding.
- `vow-async-start` wraps `async-start` of the async package and stays out of `Package-Requires`: it calls `(require 'async)` when it runs. The child wraps `FUNCTION` in `condition-case-unless-debug` to return a tagged `(vow-child-result fulfilled VALUE)` or `(vow-child-result rejected ERR)` list; any untagged or abnormal exit rejects the vow with `(vow-child-failed STATUS CODE)`. Messages from `async-send` go to `ON-MESSAGE`; an error or `quit` in `ON-MESSAGE` rejects the vow, terminates the child Emacs process, and cleans up its buffer.
- `vow-process` / `vow-process-run` validates `COMMAND` upfront, isolates read/write coding systems when multibyte `:input` defaults write coding to `utf-8-unix`, and reads standard error through a separate pipe process. Once the main process exits, if a background grandchild keeps the stderr pipe open, `vow-process-run` closes the pipe after `vow--process-stderr-grace` seconds so settlement cannot hang.
