# AGENTS.md

`vow.el` is an Emacs Lisp package: Promises/A+ and async/await.

## Layout

- `vow.el`: the package.
- `test/vow-tests.el`: tests written with cort. The test file does not provide a feature, as MELPA requires.
- `Keg`: package recipe and development dependencies for keg.
- `Makefile`: the build, lint, test, and check targets.
- `flake.nix`: the development shell (Emacs, GNU Make, keg), `nix run` (Emacs with the package loaded), and `nix fmt`.
- `.github/workflows/ci.yml`: runs `make check` on every Emacs version in the matrix.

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
- Handlers catch errors with `(debug error)`, so `debug-on-error` still enters the debugger at the signal.
- The async forms expand into `iter-lambda` from generator.el. `vow-await` yields the awaited value and receives a function that returns the value or signals the reason.
- Edebug: the async macros use `def-body` in their Edebug specs. `vow--expand` takes the body out of the `edebug-enter` wrapper and runs each generator step through `edebug-enter` again, because `edebug-before` and `edebug-after` work only inside it.
- Tests are functions in the lexically bound test file, and the cort forms only call them, because cort evaluates its forms with dynamic binding.
