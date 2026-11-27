# AGENTS.md

`vow.el` is an Emacs Lisp package: Promises/A+ and async/await.

## Layout

- `vow.el`: the package.
- `test/vow-tests.el`: tests written with cort. The test file does not provide a feature, as MELPA requires.
- `Keg`: package recipe and development dependencies for keg. The async package is a development dependency because `vow-async-start` requires it at call time.
- `Makefile`: the build, lint, test, and check targets.
- `flake.nix`: the development shell (Emacs, GNU Make, keg), `nix run` (Emacs with the package loaded), and `nix fmt`.
- `.github/workflows/ci.yml`: runs `make check` on every Emacs version in the matrix.
- `.github/workflows/release.yml`: on manual dispatch from master, bumps the `;; Version:` header of `vow.el` and the version in `flake.nix`, runs `make check`, pushes the commit with the tag `v<version>`, and creates the GitHub Release. Release with `gh workflow run release.yml --ref master -f version_bump=patch`; never push tags by hand.

## Verification

Run the checks inside the development shell:

```sh
nix develop --command make check
```

`make check` runs `keg lint` and the cort tests. CI runs the same target.

## Conventions

- Prefix every symbol with `vow-`.
- Keep the lower bound of `Package-Requires` in the CI matrix. The lower bound is the latest stable Emacs release at the time the package is created.
- When a workflow or a `uses:` line changes, run `gh actions-lock` and commit `.github/workflows/actions.lock` together with the workflow.

## Design

- Vows follow Promises/A+: they settle once, a vow resolved with another vow adopts its state, and handlers run from the job queue (`vow--enqueue` / `vow--drain`), never synchronously, in registration order.
- A rejection reason is an error object `(ERROR-SYMBOL . DATA)` when it comes from a signal. `vow--signal` signals it as is, and wraps any other reason in `vow-rejected`.
- A non-error reason that `vow--signal` wrapped in `vow-rejected` is unwrapped by `vow--reason` when it rejects a vow again, so a reason passes through `vow-await` unchanged, as in ECMAScript.
- The helpers that the async macros call at expansion time (`vow--yield-p`, `vow--rewrite`, `vow--expand`) are in `eval-and-compile`, because `vow-from-async` uses `vow-async` in the same file.
- `vow-using` follows the transposition of `await using` in the Explicit Resource Management proposal: it catches the error of the body with `condition-case`, disposes through a `vow-stack`, and signals the final error. It cannot use `unwind-protect`, because generator.el cannot yield in a cleanup form.
- The ECMAScript features are taken from the TC39 lists of finished proposals (https://github.com/tc39/proposals/blob/main/finished-proposals.md) and active proposals (https://github.com/tc39/proposals). vow includes the finished proposals and the stage 3 proposals.
- Handlers catch errors with `(debug error)`, so `debug-on-error` still enters the debugger at the signal.
- The async forms expand into `iter-lambda` from generator.el. `vow-await` yields the awaited value and receives a function that returns the value or signals the reason.
- `vow--expand` macroexpands the body and `vow--rewrite` rewrites `save-current-buffer` and `save-excursion` around `vow-await` into `unwind-protect` forms, because generator.el cannot yield inside them. It signals an error for `vow-await` inside a nested lambda or a cleanup form of `unwind-protect`.
- `vow--spawn` runs each step in the buffer where the previous step stopped, inside `save-current-buffer`.
- A quit in an executor, a handler or async code rejects the vow with `(quit)` and is signaled again, so that `C-g` interrupts `vow-wait` and leaves no vow pending.
- Edebug: the async macros use `def-body` in their Edebug specs. `vow--expand` takes the body out of the `edebug-enter` wrapper and runs each generator step through `vow--edebug-enter`, because `edebug-before` and `edebug-after` work only inside `edebug-enter`. It carries the execution mode of one step over to the next, because Edebug otherwise starts each fresh entry in `edebug-initial-mode`.
- Interactive Edebug behavior is checked with `emacs -nw` in tmux: step with SPC past an await, `g` to a breakpoint after several awaits, and an uncaught error.
- Tests are functions in the lexically bound test file, and the cort forms only call them, because cort evaluates its forms with dynamic binding.
- `vow-async-start` wraps `async-start` of the async package and stays out of `Package-Requires`: it calls `(require 'async)` when it runs. Its sentinel calls `async-when-done`, rejects the vow with the error that `async-when-done` signals for an error in the child, and rejects it with `vow-child-failed` when the child does not exit with code 0. Messages from `async-send` go to ON-MESSAGE and do not settle the vow.
- `vow-process` reads standard error through a separate pipe process and settles only after both the program and the pipe are dead, so the output is complete. The finishing function runs from both sentinels and returns at once after the first run killed the buffers.
