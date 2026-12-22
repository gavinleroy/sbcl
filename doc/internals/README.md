This is the SBCL Internals Manual. Be aware that it's not very
up-to-date.

Compile the Texinfo sources to PDF, HTML or Info with `Makefile`. Note
that some TeX packages not installed by default are needed . On
Debian, these are `texlive-font-utils` and `texlive-plain-generic`.

## Experimental effect stacks

The `SB-EFFECTS` package is built by default on threaded ARM64 Darwin
with signal-based GENCGC, and nowhere else. `--without-sb-effects`
disables it. The implementation lives in
`src/code/effects.lisp` and `src/runtime/thread.c`. The following restrictions
apply to the experimental build.

An operation clause can resume, discontinue, or cancel its one-shot handle
immediately. A resumption must be used exactly once. The system does not
prove this and does not reclaim a handle that is dropped.

### When a computation outlives its handler

A clause that returns without using its resumption leaves the
computation suspended, whatever the clause returns. The handler form
returns the clause's values. The computation keeps its stack and
everything it refers to until someone resumes, discontinues or cancels
it, or until its thread exits and unwinds it. This is the rule for
interpreted and compiled code at every optimization policy. It is the
rule of OCaml 5, where a continuation must be used exactly once.

The compiler may release such a computation early. It checks each
clause for whether its handle can leave it. See
[resumption allocation](#resumption-allocation-and-lifetime). When the
handle provably stays in the clause and the clause returns without using
it, nothing can ever resume the computation, so the guard unwinds it
there and then. The interpreter proves nothing and never does this. A
handle that was stored, returned, captured or passed to unknown code is
never released early.

So the time at which the cleanups of an ignored computation run is
unspecified: when the clause returns, or when the thread exits. A
program that needs them at a known point says so. This matters most for
an effect used as an exception:

```lisp
;; Cleanups in COMPUTE run at an unspecified time.
(handle (compute) (fail (k) (declare (ignore k)) :default))
;; Cleanups in COMPUTE run before the clause returns.
(handle (compute) (fail (k) (cancel k) :default))
```

A clause that leaves by a nonlocal exit without using its handle always
unwinds the computation first.

A clause can resume its computation from inside another handler, and
that handler's computation can be suspended in the middle of the
`resume`. The resumed computation then belongs to the suspended one.
It stays intact when its own handler form returns, and it is continued
or unwound together with its new owner.

The record of a computation has one owning driver: the handler form
that started it, or the `resume` that took it from the thread's list of
suspended computations. Any other `resume` of it is made while that
owner is still there, and only borrows it. The boundary counts its
borrowers. A driver that leaves while others are still counted leaves
the computation alone. If it was the owner, it marks the boundary
orphaned and clears the native link to the stack that created it, which
may be gone before the computation runs again. It does so even when the
computation is suspended with a handle: a computation on the thread's
list never has borrowers, which is how a borrower that finds none left
and no orphan mark knows that its owner is still there. The last
borrower to leave an orphaned boundary owns it: it puts the computation
on the thread's list if a clause suspended it, and otherwise unwinds
and releases it. Until then a suspended orphan is reachable through its
handle but `list-resumptions` shows only the suspended driver, and
thread exit reaches the orphan through that driver.

A clause can also use a resumption that an inner `resume` returned to
it, before its handler form has returned. The computation is suspended
but not yet on the thread's list, so `list-resumptions` does not show
it, and this `resume` borrows it too. The owner puts it on the list on
its way out if it is still suspended then.

The clauses of a deep handler stay installed for as long as its
computation lives, which can be long after the handler form returned. A
clause must not refer to `dynamic-extent` data of the function that
installed it unless the computation finishes inside that function.

Resuming a suspended computation later returns the values of the next
clause that suspends it, or the values of the computation when it
finishes. A clause that returns `(values item k)` is a generator. A
clause that returns `k` to a loop keeping a queue is a scheduler. The
regression tests `:generators` and `:scheduler` cover both.

The child owns its control, binding and alien stacks. Their addresses
remain stable, but the driver's frames can disappear. Nothing checks
that the child is independent of them. As for any object with
`dynamic-extent`, a suspended computation that refers to stack-allocated
data of a frame that has returned is undefined. This includes a
`dynamic-extent` list reached through a special variable or a heap
vector. An earlier version scanned the child for words pointing into
the driver's stack. A computation that has been resumed leaves stale
words in its frames, such as the address of a reply, so the scan would
refuse valid handoffs. A [nonlocal exit](#nonlocal-exits-across-a-handler)
to a frame that has returned is still detected.

The computation takes its dynamic environment from each resumer. Bindings
made inside the handler travel with the child. Bindings outside it are
those in effect where it is resumed.

A handoff is refused in a few states of the driver. The handler must
have been installed with interrupts enabled. The driver must not be
inside condition dispatch, a callback or an interruption, must hold no
pins beyond those it started with, and must not be a foreign thread. A
clause that returns without using its handle in such a state signals
`unsafe-resumption-escape`, whatever it returns. The handle may have
been returned, wrapped in a list or stored in a queue; the driver cannot
tell, so it does not look. The computation is unwound before the
condition is signalled, and the handle is then `:consumed`. To give up
an operation in such a state, call `cancel` or `discontinue` in the
clause. The one exception is the usual one: a handle that compiled code
provably keeps to itself is released without a condition.

The handler and the driver can each be on any stack. A handler
installed inside another computation can outlive it, and a suspended
computation keeps any stacks suspended beneath it. A parked handle is
published when the driver that owns its computation returns. Until then
only that clause's own dynamic extent can use it.

### Using a resumption exactly once

A resumption is linear, as in OCaml 5. Its holder must pass it to
`resume`, `resume-with`, `discontinue`, `discontinue-with` or `cancel`
exactly once. A second use signals `consumed-resumption`. Not using it
is a leak that nothing reports. The garbage collector does not reclaim
a suspended computation whose handle became unreachable. Its stacks
stay mapped, and everything they refer to stays live, until the owner
thread exits. The thread then cancels what is left, so cleanup forms
do run, only late. [`list-resumptions`](#inspecting-resumptions) shows
what a thread still holds.

A generator shows the rule. Each call of `next` consumes the handle of
the previous suspension and stores the handle of the next one.

```lisp
(deffect yield (item))

(defstruct gen k started function)

(defun next (gen)
  "Return the next item and whether there was one."
  (multiple-value-bind (item k)
      (cond ((not (gen-started gen))
             (setf (gen-started gen) t)
             (handle (progn (funcall (gen-function gen)) (values nil nil))
               (yield (k item) (values item k))))
            ((gen-k gen) (resume (shiftf (gen-k gen) nil) nil))
            (t (values nil nil)))
    (setf (gen-k gen) k)
    (values item (and k t))))

(defun naturals () (loop for i from 0 do (perform 'yield i)))
```

A caller that stops early holds a live handle. Dropping the generator
leaks one suspended computation per call:

```lisp
(defun take-3-leaky ()
  (let ((g (make-gen :function #'naturals)))
    (list (next g) (next g) (next g))))
```

Whoever stops early must cancel. A scope that does so on every exit
makes that automatic:

```lisp
(defun close-gen (gen)
  (let ((k (shiftf (gen-k gen) nil)))
    (when k (cancel k))))

(defmacro with-generator ((var &body body) &body forms)
  `(let ((,var (make-gen :function (lambda () ,@body))))
     (unwind-protect (progn ,@forms)
       (close-gen ,var))))

(defun take-3 ()
  (with-generator (g (naturals))
    (list (next g) (next g) (next g))))
```

A generator that leaves such a scope carries the obligation with it.
None of these definitions is part of `SB-EFFECTS`. The regression test
`:generator-scope` keeps the example working.

### Handler setup and reuse

The macros validate operation arities before entry. A single clause
passes its literal key and function directly, just as a singleton
replacement does. Two or more clauses use a private vector.
The boundary itself serves as the catch tag for cancellation and
relayed case exits. It is unique until the catch has unwound.

The parent pins a shared entry function and lends the child the
computation, mode and clauses through bindings around the first native
switch. The child constructs the 144-byte boundary in its own entry
frame and replaces the mode in the startup binding with that record.
The parent reads it after a successful switch. The child never needs
the startup bindings again. Entry from an allocation arena is rejected
before checkout of any clause table.

Every boundary has the lifetime of its segment, including when an
ordinary handler encloses a delayed resumption. Links to other live
boundaries stay on the stacks or in the owner's thread-local registry.
A relayed case exit records the number of intervening drivers in its
heap list so it can reach the destination without storing a stack
pointer there. Each driver removes one level as it unwinds.

### Delayed resumption ownership

When a clause leaves an escaping handle unused, its driver checks
eligibility and records the handle in the boundary. The final unwind
guard of the outermost driver links that boundary into the owner's
parked list. That driver is the installing handler form or the delayed
`resume` that last attached the computation, so a computation can be
parked any number of times. The
native inactive stack list keeps each entry frame visible to GENCGC.
The boundary stays at a fixed address while the collector updates its
boxed fields, including any fallback handle. No heap record or spare
boundary is needed, even on a thread's first handoff.

Attachment claims the handle before entering the child. On refusal
the boundary stays linked and the driver restores its key for retry.
On success the driver unlinks the record from the current list. The
child can consume a sibling during the transfer, so its predecessor
can change. Unlinking clears the handle and link before the next
dispatch. The delayed resumer owns final teardown, including when
relaying a nonlocal exit. A nested synchronous resume can finish the
computation but leaves the segment to the owner's guard, unless the
owner has left and [orphaned](#when-a-computation-outlives-its-handler)
it. The guard releases it only after unlinking, unwinding and copying
any results. No code can read the record after release. Each handoff uses
a fresh [resumption identity](#resumption-allocation-and-lifetime).

### Multi-clause tables

The macro writes alternating literal keys and functions directly into
a boxed simple vector. Each key pairs an operation name with that
clause's handle escape result. A NIL slot ends a shorter table, even
when NIL itself is an operation name. Lookup compares operation names
with `eq`. Normal vector stores maintain the GC write barrier when an
old table receives a young closure.

Each thread keeps one cleared spare table.
Checkout removes it before installing any functions. A cold
checkout, a larger table or simultaneous live handlers can require a
new vector. On return the larger spare wins. The cache retains no keys,
functions or stack addresses. User closures and escaping resumptions
can still allocate.

A shallow driver detaches and clears its table before calling the
selected clause, so even a dead reference to the vector on the parent
stack cannot keep the other closures alive. A replacement can reuse
that storage and outlive the frame that called `resume-with`. A rejected
attachment drops the proposed replacement. A deep handler retains the
table, including any closures, across suspension. Teardown detaches any remaining
table before releasing the segment, including on cancellation.

### Tail resumption

The driver in `dispatch-effect` loops over requests. On ARM64, a full
Lisp call starts its frame at the caller's control stack pointer. A tail
call reuses the frame. Immediately before applying a clause, the driver
records that pointer in a dynamic binding of `*clause-frame*`. The
non-inlined `%resume` checks its own frame pointer and the identity of
the innermost handle. Helper functions can participate when every call
in the chain is a compiled tail call.

The resumer checks ownership, claims the handle and switches stacks in
the current dynamic environment. After a successful tail transfer it
sets the private driver action and returns through the clause guard.
The driver releases the spent handle's binding before dispatching the
next request. It tests the action separately from the clause's values.
Forwarding also iterates at each skipped boundary.

The ordinary return path remains necessary when the caller has work
left, when another handle is resumed, or when the compiler keeps the
caller frame. For example, `(optimize (debug 3) (speed 1))` enables
debug catches that inhibit tail calls. Such chains can grow the parent
stack. No optimization changes the debugger policy or removes a live
binding, condition handler, restart or cleanup.

### Resumption allocation and lifetime

Every handled suspension gets a fresh `resumption` object. It records
its owner thread, the operation it answers and the location of its
handler record. A handle that may escape its clause is allocated on the
heap, 48 bytes on ARM64. A handle the compiler proves local has dynamic
extent and costs nothing.

The location is the untagged address of the boundary, kept as a fixnum
so that no heap object points into a stack. It is cleared when the
handle is spent: on a successful transfer, and when a clause declines a
local handle. The boundary's stack stays mapped until then, so the owner
can follow a nonzero location. No other thread may, because the owner
can retire the stack at any time. A structure with a raw slot cannot
have dynamic extent on this target, hence the fixnum.

The owner must find the handle in its active bindings, or as the parked
handle of the boundary it locates. The matched boundary supplies the
mode. Before entering the child the driver clears the active binding's
key or replaces the parked key with `:claimed`. Even a reentrant call
then sees a spent handle. A refused native transfer restores the key and
discards the proposed input and replacement clauses. A successful
transfer never republishes the key, including on a nonlocal exit.

The compiler checks each clause independently, including the replacements
in `resume-with` and `discontinue-with`. At the IR1 constraint phase,
`%stack-resumption-p` follows the first lexical parameter through local
calls. Each reference must stay in its home function and feed the first
argument of a proven local call or a private transfer. The compiler macro
for `resume` and inlining `cancel` and `discontinue` expose those transfers.
The analysis checks every reachable parameter once, including in recursive
call graphs.

Returning a handle, storing it, capturing it in a closure or sending it
to the child as a result takes the escaping path. So do special parameters,
unresolved calls and interpreted clauses. A shallow clause calling a
separately compiled helper gets its handle before the call. A replacement
inside that helper can still qualify for stack allocation.

The operation and proof bit share a literal clause key. `dispatch-clause`
uses a separate `dynamic-extent` constructor for proven handles. The
driver's frame stays live through the transfer, nested calls and cleanup,
then returns before the next tail dispatch. Both allocation paths use
the same ownership checks, claim and rollback. The lookup entry lives
on the driver stack in both cases. Only an escaping handle can be retained
by a [parked boundary](#delayed-resumption-ownership).

For a singleton shallow handler or replacement the driver detaches both
the key and the function before calling the clause.

### Inspecting resumptions

A resumption prints with its operation and state, for example
`#<SB-EFFECTS:RESUMPTION YIELD suspended {1001A2B3}>`. `describe` and
the inspector show its slots. `resumption-state` returns `:active` while
the clause that received the handle can still resume it directly,
`:suspended` once the computation has outlived that clause, and
`:consumed` afterwards. A thread other than the owner sees `:live` for
the first two. `list-resumptions` returns the current thread's suspended
resumptions, most recent first. It is the way to find a computation
that was dropped without being cancelled. `sb-ext:search-roots` reports
a suspended stack as the root of an object it keeps alive.
`print-resumption-backtrace` shows where a suspended computation
stopped, and `describe` prints its first frames. See
[backtraces of a suspended computation](#backtraces-of-a-suspended-computation).

### Passing resumption values

`%resume` receives a handle, mode and action followed by the reply in
boxed `&more` slots. For `resume-with`, the last two slots hold the new
handler table and singleton function. Evaluating them last preserves the
order of the handle, value form and replacement checks even when the
value form returns zero values. Neither slot is part of the reply.

One result travels directly under the tag `:one`. An integer count denotes
zero or multiple results. Cancellation and injected errors have separate
tags, so any of these tags can also travel as ordinary Lisp data. For two
or more values the boundary borrows the address of the first reply slot.
`%resume` remains suspended in the attachment call while GENCGC scans
and updates those slots. Each intervening driver takes and clears the
address before forwarding it. At the operation site, `perform` copies the
results with `%more-arg-values` before returning to user code. Refusing
attachment clears the address and restores the claim.

For `(multiple-value-call #'resume k form)` with a lexical variable
`k`, IR1 can expose the same private entry as a direct call. The analysis
requires the handle to be a separate first argument. Sending it back as a
result still forces heap allocation. Locally defined and `notinline` calls
use ordinary function dispatch.

Recompile code using the experimental effects interface after changing
the private transfer calling convention.

### Returning handler values

The boundary's exit field is `nil` while a computation is running.
A normal exit records a value count, including zero. The private
cancellation tag and case exits are separate from user values. A single
result travels directly in the boundary. Every exit leaves the child's
catch and dynamic bindings before a terminal stack switch. The entry
frame remains on the inactive root list even for zero values.

For two or more values, `return-values` also keeps the boxed `&more`
slots live. The native return call must be non-tail so its saved frame
pointer and return PC cannot overwrite the first two values. GENCGC
can still move objects and update their slots. The fresh token for
this bridge permits only release.
The parent copies the values with `%more-arg-values` before its unwind
guard clears the borrowed address and releases the mapping. The guard
also handles an exit before the copy or a cleanup that supersedes
cancellation. The unused tail of a completed stack never becomes live
again and needs no GC scrubbing.

A clause returns on the driver stack. Its multiple values stay rooted
through the unwind guard, including while an unused resumption's
cleanup runs on the child. For escaping handles, `clause-values` checks
that the unused handle is the sole result before parking it. The
driver uses `multiple-value-prog1` to preserve ordinary values while
checking the separate redispatch action. Clearing the frame witness
after an ordinary call also keeps the driver from tail-calling the
clause itself.

### Passing effect arguments

Each operation has one immutable definition containing its name and
arity. Both handler installation and `perform` check the arity against
that definition. A conflicting redeclaration fails. The checked arity
also determines how many argument slots the driver can read.

On ARM64, `&more` gathers register and stack arguments in contiguous
boxed slots on the control stack. The boundary temporarily holds the
definition and, for a nonempty request, the argument block's address.
The address stays valid because `perform` waits for the reply in its
original frame. GENCGC rewrites the slots when it moves their contents.
Forwarding passes the same address through the intervening handlers
while the originating segment stays suspended.

The driver clears both fields before dispatch. `%more-arg-values` copies
the descriptors into the clause's call frame after the handle. The
clause can then resume or cancel the child and still use its arguments.
No parked handle needs the address. A refused suspension or cancellation
before dispatch also clears the request. The `unhandled-effect` path
materializes a heap list because the condition can outlive the stack.
The normal lifetime rules for objects declared `dynamic-extent` still apply.

### Transfer and lifetime checks

| Boundary | Enforcement |
| --- | --- |
| Foreign callbacks and signals | Callback dispatch and interruption entry bind the capture barrier. The native guard also checks the interrupt context index. An ordinary completed foreign call leaves no barrier. |
| Runtime state | Entry, suspension and attachment require protected guards, no pseudo-atomic section, GC enabled and no active arena. Suspension checks the pin list against its entry baseline. Delayed handoff and public reattachment require the ordinary enabled interrupt policy. |
| Conditions and unwinding | Local bindings travel with the child. The driver lends its handler and restart chains only during attachment. Condition dispatch and outer restart associations forbid capture. The cleanup of a nonlocal exit forbids suspending the stack that is unwinding. |
| Collection and profiling | Stack exchange blocks GC stops, deferrable signals and SIGPROF until the active registers, TLS and inactive root list agree. GENCGC visits inactive control and binding slots. The bridge drops its raw entry and pin references at detachment. |
| Ownership and reuse | Each suspension has a fresh Lisp identity and native token. Only the owner can claim it. Native refusal leaves it available for retry. The parent retires the mapping after completion. |

The owner keeps strong roots for every parked stack, with no limit. A
dropped handle keeps its stack mapped until orderly thread exit, when
the owner cancels remaining work while Lisp can still run. The private
`parked-resumption-count` reports the current thread's outstanding
handoffs for the tests.

Resuming a parked stack takes constant time however many are parked.
The handle locates its boundary, and the boundary keeps the address of
its native bridge from the time it was parked. The parked list and both
native lists are doubly linked. The native list of bridges keeps the
attached stacks first, so finding the running stack or one suspended a
moment ago is a short walk. Every collection still scans every parked
stack. No finalizer runs
user cleanups. Saving a core with inactive stacks is unsupported.

### Reusing completed stacks

An effects-enabled thread keeps up to 32 empty guarded mappings in a
last-in, first-out list. A scheduler that finishes a burst of tasks can
then start the next burst without mapping memory. A reset mapping holds
address space only. A parked
child still owns its entire stack. Only after the child finishes and
switches back to its parent can the runtime unlink its bridge from both
the driver list and the inactive GC roots. Signals remain blocked
during the stack exchange. The owning driver uses `without-gcing` for
the subsequent unlink and reset. That step changes no active stack or
TLS bindings. The [boundary](#handler-setup-and-reuse) disappears with
the rest of the entry frame.

The runtime leaves the guards in place and uses `MADV_ZERO` on the
writable control, binding and native stack ranges. It clears the bridge
except for the mapping base and size. A full cache, lowered guards,
unavailable zeroing or a failed reset causes immediate unmapping.
The runtime records the child's guard state at completion and restores
the parent's guards before returning to Lisp. The reset bounds come
from the mapping layout, independently of the GC scrub marker.
Checkout removes the mapping from the cache and initializes a fresh
bridge before publication. Thread teardown releases the cached mappings
before the thread structure can be recycled. A mapping of another size
than the cached ones is not kept.

Every suspension gets a new process-wide serial number. The driver
looks it up only among the current thread's bridges. Neither reuse of
a virtual address nor another suspension on the same live bridge can
give a spent token access to a new continuation.

### Condition dispatch

`%signal` masks the current handler cluster during both the type test
and the handler call. Even on the root stack, either can try to resume
a parked computation. A single thread-local binding of
`*effect-capture-barrier*` blocks capture and hides any outer case
transfer. Local dispatch inlines the cluster loop so only the parent
path needs to look up a stack owner.

The barrier is normally `nil`. Local dispatch binds it to `t`. When
calling a handler or restart on loan from a parent stack,
`call-parent-function` binds it to a transfer function. That non-nil
value still blocks capture. A generated `handler-case` or `restart-case`
exit calls the function to unwind intervening stacks before jumping on
the owning stack. Nested signals and local restarts mask the function
without lifting the barrier. The selected clause runs after the
corresponding dispatch bindings have unwound.

The cleanup forms of a nonlocal exit get a weaker barrier. The native
unwinder keeps its destination and the values in flight on the stack
that is unwinding, so that stack must not be suspended. `cleanup-barrier`
binds the barrier to the boundary of the running stack, or to `:root`.
`perform` signals `effect-barrier` when the search for a clause reaches
that boundary, because handling there or further out suspends that
stack. Everything short of it is allowed. A cleanup can install
handlers, run a generator to its end, and resume, discontinue or cancel
a suspended computation. Scoped cleanup of a [generator](#using-a-resumption-exactly-once)
depends on this. A cleanup inside condition dispatch keeps the stronger
barrier.

### Nonlocal exits across a handler

A `throw`, `return-from` or `go` can name a target outside the handler.
Each stack has its own catch chain, and a lexical exit holds the address
of an unwind block on the stack that established it. The ARM64 `throw`
routine traps when the running stack has no matching catch. The `unwind`
routine traps when the block lies outside the running stack. Both traps
call `relay-exit` before signaling anything.

`stack_segment_catch_depth` and `stack_segment_block_depth` walk the
bridges that are not suspended. These form the chain of attached stacks,
innermost first, and each holds the saved catch chain and live control
range of the stack that resumed it. The result is the number of drivers
between the running stack and the owner of the target. The nearest
matching catch wins, as on a single stack.

`relay-exit` copies the values off the interrupted frame and throws to
the private catch of its boundary, exactly as a relayed case exit does.
Each intervening driver removes one level. Every segment runs its
cleanups before the exit completes on the owning stack. A single-value
block exit passes its value in the start register with a count of zero,
so that word travels with the request.

When no attached stack owns the target, the trap signals the usual
`control-error` at the exit site without unwinding. This covers a
missing tag, a block that has returned, and a target on a parked stack.
Thread exit, `exit` and the debugger's `toplevel` command use ordinary
catch tags on the original stack and need no special treatment.

### Backtraces through a handler

A handled computation runs on its own stack, and its first frame,
`enter-handler`, is called from C. Its frame chain ends there. The
frame walker in `debug-int.lisp` continues with the frame that resumed
the stack, so a backtrace shows the computation, then the function that
called `handle` or `resume`, and so on to the thread's first frame.

Before each switch the resumer pushes its frame pointer and return PC,
and the bridge of the child records that address and the resumer's live
control range. `stack_segment_resumer_frame` returns the pair for the
stack holding a given frame. `stack_segment_frame_live` says whether an
address lies in the live range of a stack that waits for the running
one. Both see only attached stacks. These cannot go away while a frame
above them runs. A suspended computation is on no call chain and is
never followed.

`compute-calling-frame` accepts a caller on an attached stack. Only the
`enter-handler` frame may continue onto another stack, and only to an
address that `resumer-frame` has checked against the recorded range. A
chain that breaks anywhere else ends the backtrace as before. The link
leads to the stack that drives the computation now. After a resumption
that is the function that called `resume`, not the one that installed
the handler. A clause runs on the driver's stack, so its backtrace shows
the clause and the driver's callers, without the suspended computation.

`frame-down` leaves out the frames of the implementation: every
function named by a symbol of `SB-EFFECTS` that is not exported, and
their local functions. Frame numbers stay consecutive, and the debugger,
`map-backtrace` and any tool built on `sb-di:frame-down` agree. Binding
`sb-debug:*show-effect-internal-frames*` to true shows them. The
variable is read when the caller of a frame is first computed. `resume`
calls the implementation in tail position and has no frame. A function
whose last action is `handle` has none either.

`unwind-to-frame-and-call` and the debugger's `return` and
`restart-frame` commands work for a frame beneath the handler. The
frame's catch blocks, cleanups and bindings belong to another stack, so
the request travels as a [relayed exit](#nonlocal-exits-across-a-handler):
each stack above the frame unwinds with its cleanups, and the unwind
completes on the stack that owns the frame.

A frame object outlives its frame, and after a suspension the same
address can belong to the call chain of a later resumer. So
`unwind-to-frame-and-call` first walks the stack afresh and signals a
`control-error` unless it still holds the frame, at the same address
and for the same function. It checks again on the owning stack. It
also refuses the implementation's own frames beneath a handler, since
those return while the stacks above them unwind. The links that frame
objects record are not revalidated: a frame object kept across a
suspension describes the stack as it was.

| Walker | Follows the resumer |
| --- | --- |
| Debugger, `print-backtrace`, `list-backtrace`, `map-backtrace` | Yes, also from a trap, an interruption or `interrupt-thread`. |
| `sb-sprof` in `:cpu` and `:time` modes | Yes. `gather_lisp_frames` runs in the SIGPROF handler of the sampled thread and continues only from the first frame of a child stack. The attached bridges change only with that signal masked, as does every stack exchange, so it reads that part of the list whole. It shows the implementation's frames. |
| `sb-sprof` in `:alloc` mode | Records the caller of the allocating function, as elsewhere. |
| `print_lisp_backtrace` after a fatal runtime error, and `ldb` | No. They stop at `enter-handler`. |
| `sb-debug::stack-allocated-p` | Checks the running stack only. |

### Backtraces of a suspended computation

`map-resumption-backtrace`, `list-resumption-backtrace` and
`print-resumption-backtrace` take a resumption and walk the frames of
its computation: the `perform` call that suspended it, the functions
that led there, and last the first frame of the computation. The
function that installed the handler is not part of a suspended
computation and may have returned, so the walk does not continue there.

A suspended stack keeps the frame pointer and return PC that it saved
at the switch, and the bridge records its live range.
`stack_segment_suspended_frame` returns both for the token that the
boundary holds. `call-with-suspended-top-frame` in `debug-int.lisp`
builds the first frame from that pair and adds the range to
`*suspended-stack-ranges*`, which `compute-calling-frame` accepts for
the duration of the walk only.

A computation suspended inside nested handlers spans several stacks.
While a driver forwards an operation, `dispatch-effect` records the
boundary of the computation that performed it in the `inner` slot of
the boundary of the stack that is about to suspend. The walk follows
these links from the resumption's boundary and visits the innermost
stack first.

Only the owner thread may ask. A frame is valid only until the function
given to `map-resumption-backtrace` returns. The walk binds the capture
barrier, so that function cannot perform, resume or cancel, and the
computation cannot change under it. The list and print functions return
names and arguments, never frames.
`unwind-to-frame-and-call` refuses a suspended frame, as it is not on
the running call chain. A consumed resumption has no frames.

The limitations of the whole feature are listed in `EFFECTS.md` at the
top of the source tree.

### Scrubbing inactive control stacks

Each stack exchange records the saved control stack pointer and the
start of the guard. The first scavenging pass clears the unused bytes
between them. A frame allocated after resumption can expose uninitialized
slots to the next GC, so even old pointers far above the saved top must
be cleared. Scanning the live frames alone would leave stale addresses
when their referents move.

On Darwin, GENCGC uses `MADV_ZERO` for whole kernel pages strictly within
the unused range. This leaves untouched pages nonresident. Partial pages
are zeroed byte-for-byte to preserve adjacent roots and guards. If the
SDK lacks the operation or the kernel rejects it, the collector zeroes
the entire unused range explicitly. The collector clears `scrub_end`
afterward and continues scanning the live slots on every collection.
The next suspension sets the bound again.

The regression cases are in `tests/effects.impure.lisp` and
`tests/continuations.impure.lisp`. Run both with `--gc-verify` when
changing the recognition rules, the binding exchange or the native bridge.
