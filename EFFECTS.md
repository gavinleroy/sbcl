# Native effect handlers (`SB-EFFECTS`)

This branch adds one-shot effect handlers to SBCL. A handled computation
runs on its own native stack, and performing an effect suspends that
stack and hands a resumption to a handler clause. It is experimental.

## Where things are

| What | Where |
| --- | --- |
| Public API and Lisp implementation | `src/code/effects.lisp` |
| Stack switching and the per-thread stack list | `src/runtime/thread.c`, under `LISP_FEATURE_SB_EFFECTS` |
| Backtraces through and of handled computations | `src/code/debug-int.lisp`, `src/code/debug.lisp` |
| Design notes | `doc/internals/README.md`, "Experimental effect stacks" |
| Tests | `tests/effects.impure.lisp`, `tests/continuations.impure.lisp` |
| Benchmarks | `benchmarks/effects/` |

The feature `:sb-effects` is on by default for threaded ARM64 Darwin
builds with GENCGC. `--without-sb-effects` turns it off. It is left off
automatically with `--with-mark-region-gc`, `--with-sb-safepoint` and
`--with-nonstop-foreign-call`, which it cannot be combined with.

## The rule for resumptions

A resumption must be used exactly once, with `resume`, `resume-with`,
`discontinue`, `discontinue-with` or `cancel`. A clause that returns
without using its resumption leaves the computation suspended. This is
the rule in interpreted and compiled code. Compiled code that provably
keeps an unused resumption to itself may unwind the computation when the
clause returns. The time at which the cleanups of an ignored computation
run is therefore unspecified. Call `cancel` to run them at a known point.

## Known limitations and open work

### Cost

* **Ordinary code is slower in two places.** Against a build without
  effects, a `handler-case` exit costs about 6.7% more (about 1.2 ns)
  and an `unwind-protect` cleanup on a nonlocal exit about 2.4 to 3.2%
  more (about 0.3 ns). Calls, bindings, `catch` and `throw`, allocation
  and foreign calls are within about 2%. Measured on an Apple M3 Pro on
  2026-12-22, twice, 12 paired trials each, with `benchmarks/effects/run.sh`.
  The cause is not isolated. Start with the special binding that every
  nonlocal `unwind-protect` cleanup makes (`expand-unwind-protect` in
  `src/compiler/ir1-translators.lisp`) and with the changes to `%signal`
  and the restart code in `src/code/target-error.lisp` and
  `src/code/restart.lisp`.
* **Each handler maps a full set of thread-size stacks** (control,
  binding and alien), since SBCL stacks cannot move or grow. Entering a
  handler costs about 2.3 µs and a suspend and resume about 0.9 µs. A
  thread caches at most 32 empty mappings.
* **The result files in `benchmarks/effects/` are out of date.** They
  predate linear resumptions, resumption objects and the stack cache.

### Lifetime

* **A dropped resumption is never reclaimed.** Its computation keeps
  its stack and everything it refers to until the owner thread exits,
  which then unwinds every computation that `list-resumptions` shows
  and whatever those were driving. If a cleanup refuses to unwind
  there, its stack stays mapped for the life of the process. A finalizer was
  considered and rejected: it would add cost to every suspension and
  would skip cleanups.
* **Nothing checks `dynamic-extent` lifetimes across a suspension.** A
  suspended computation that refers to stack-allocated data of a frame
  that has returned is undefined, as for any `dynamic-extent` object.
  The same holds for the clauses of a deep handler, which stay
  installed for as long as the computation lives and can run after the
  handler form has returned.
* **`save-lisp-and-die` is refused while a computation is suspended.**

### Where effects cannot be used

* **A resumption can only be used by the thread that created it.**
* **`perform` signals `effect-barrier`** inside a `handler-bind` handler
  function, an alien callback, an interruption, the function given to
  `map-resumption-backtrace`, and a region that holds extra pinned
  objects. Inside the cleanup of a nonlocal exit only
  suspending the stack that is unwinding is refused.
* **A handler installed with interrupts disabled cannot outlive its
  form.** A clause there must use its resumption before it returns.
  Otherwise the computation is unwound and `unsafe-resumption-escape`
  is signalled, wherever the resumption went: returned, wrapped in a
  list, or stored in a queue. A scheduler therefore learns at the
  suspension site that the handoff failed, not later when it dequeues a
  consumed resumption. The same applies inside the other contexts above
  that refuse a handoff.

### Debugging

* **The runtime's own backtrace**, printed after a fatal error and by
  `ldb`, stops at the first frame of a handled computation.
* **`sb-sprof` reports show the frames of the implementation**
  (`enter-handler`, `%run-handler` and others) between user functions.
* **A frame object kept across a suspension describes the stack as it
  was.** Unwinding to it is refused, but printing or inspecting it is
  not guarded.
* **`sb-debug::stack-allocated-p` checks only the running stack.**
* **Under the interpreter, backtraces show the evaluator's frames**, as
  everywhere in SBCL. The tests that inspect frames are skipped there.

### Scope

* **Threaded ARM64 Darwin with signal-based GENCGC only.** The stack
  switch, the `throw` and `unwind` assembly routines and the debugger
  hop are written for that platform alone.
* **There is no user manual section.** The docstrings and
  `doc/internals/README.md` are the documentation.
* **The collector changes in `src/runtime/gencgc.c` are not gated by
  the feature.** They are fixes with their own tests and are also on
  the local branch `gencgc-fixes` as three separate commits.
