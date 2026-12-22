# Benchmarking SBCL effect handlers on ARM64 Darwin

The [original measurements](arm64-darwin.md) and the reruns for
[tail resumption](arm64-darwin-tail.md), [inactive stacks](arm64-darwin-scrub.md),
[condition dispatch](arm64-darwin-dispatch.md), [stack reuse](arm64-darwin-reuse.md),
[resumption allocation](arm64-darwin-allocation.md),
[escape analysis](arm64-darwin-escape.md),
[fixed-arity arguments](arm64-darwin-arguments.md),
[multiple-value resumptions](arm64-darwin-replies.md),
[final handler returns](arm64-darwin-returns.md),
[fixed handler overhead](arm64-darwin-fixed.md),
[multi-clause handlers](arm64-darwin-tables.md),
[delayed resumption](arm64-darwin-delayed.md),
[generation-tagged tokens](arm64-darwin-tokens.md) and
[cold delayed handlers](arm64-darwin-cold.md)
each compare two full threaded GENCGC builds. The disabled build stays
the same because the changes affect only code compiled with `:sb-effects`.
Ordinary Lisp runs without installing an effect handler. A separate
process benchmarks active handlers. Application performance depends
on how often each path runs.

The [ordinary-code GC comparison](arm64-darwin-gc.md) covers a shared
GENCGC change. It uses four builds so the effects-off and effects-on
runtimes both get the same fix. Across six ordinary workloads, the
enabled build spent 10.4% less time in the collector at the default
threshold and 14.3% less at 8 MiB than before the change. The independent
post-change comparison measured −1.3% and +0.2% GC time, respectively,
for enabling effects without installing a handler.

## Cold delayed handlers on Apple M3 Pro

The [handler boundary](../../doc/internals/README.md#handler-setup-and-reuse)
now lives on the child's control stack. A first handoff uses no Lisp
heap record. The per-thread boundary cache is gone. The [allocation
probe](delayed-allocation.lisp) counted open and closed regions over
8,192 lifetimes per combination, with no intervening GC. Shallow and
deep handlers gave the same results.

| Handoff | Simultaneously parked | Before, B/handler | After, B/handler |
|---|---:|---:|---:|
| Cold resume | 1, 8, 32 | 128 | 0 |
| Cold cancel | 1, 8, 32 | 128 | 0 |
| Warm resume | 1, 8, 32 | 0 | 0 |
| Warm cancel | 1, 8, 32 | 0 | 0 |

Cold runs discard all spare Lisp boundaries before each batch on builds
with that cache. They leave the native mapping cache alone. It holds
one stack, so batches of 32 need at least 31 fresh mappings. The cold
regression test also starts a new thread per mode and checks the first
32 simultaneous handoffs before any warm-up.

The [fixed allocation probe](fixed-allocation.lisp) also measured zero
bytes for ordinary cold single-clause handlers and warmed two-clause
handoffs over 16,384 lifetimes per mode. A fresh two-clause vector
still costs about 48 bytes. User closures and exhausted token ranges
can allocate. Native stack memory is separate from Lisp heap bytes.

The [24 paired trials](arm64-darwin-cold-paired.md) used the previous
effects-enabled build as the baseline. The middle half of the time
changes crossed zero for each cold path. The allocation reduction was
consistent across all trials. The timed loops count only closed regions,
which gives 109.2 B/handler for the old build. The separate allocation
probe includes the final open region and gives 128.

| Cold handoff | Before, ns | After, ns | Paired time change [IQR] |
|---|---:|---:|---:|
| Shallow resume | 3,326 | 3,305 | −0.5% [−1.4, +2.2] |
| Deep resume | 3,270 | 3,285 | −0.9% [−2.7, +2.2] |
| Shallow cancel | 3,309 | 3,339 | +0.3% [−1.9, +3.2] |
| Deep cancel | 3,332 | 3,304 | +0.1% [−2.6, +2.2] |

Warm delayed timings rose by 1.0–1.9% across the four cases. Shallow
single-clause entry rose by 3.0% [0.3, 6.7]. The parent control stack
used 1,328 bytes, up from 1,312, at every tested tail depth through
512 operations. See the [ordinary Lisp comparison](arm64-darwin-cold.md)
for the unchanged effects-disabled baseline.

## Generation-tagged tokens on Apple M3 Pro

The [resumption representation](../../doc/internals/README.md#resumption-allocation-and-lifetime)
in this earlier build replaced the escaping 32-byte object with a
fixnum holding an owner and a generation. The [allocation probe](delayed-allocation.lisp)
counts open allocation regions and checks for intervening GC. Each
row measures 8,192 lifetimes per mode and action. Both modes gave the
same totals.

| Handoff | Simultaneously parked | Before, B/handler | After, B/handler |
|---|---:|---:|---:|
| Resume with the boundary cache cleared | 1 | 160 | 128 |
| Warm resume or cancel | 1 | 32 | 0 |
| Warm resume or cancel | 8 | 32 | 0 |
| Warm resume or cancel | 32 | 32 | 0 |

The [fixed allocation probe](fixed-allocation.lisp) also measured zero
bytes over 16,384 warmed two-clause delayed handoffs per mode. A cold
boundary still cost 128 bytes at this stage. Captured user closures,
larger tables and the fallback after exhausting a generation or owner range can
still allocate. These counters measure Lisp heap bytes. Parked children
still occupy native stacks.

The [24 paired trials](arm64-darwin-tokens-paired.md) compare two
effects-enabled builds. The middle half of the paired time changes
crossed zero for all four single-handler cases. The allocation savings
were consistent across trials.

| Action | Before, ns | After, ns | Paired time change [IQR] |
|---|---:|---:|---:|
| Shallow resume | 3,201 | 3,313 | +1.5% [−1.9, +4.7] |
| Deep resume | 3,181 | 3,172 | −0.2% [−2.3, +3.4] |
| Shallow cancel | 3,188 | 3,250 | +0.1% [−1.3, +3.5] |
| Deep cancel | 3,209 | 3,229 | +1.6% [−2.8, +6.4] |

The timed batches count only closed allocation regions, so they read
27.3 bytes per handler in the old build. The separate probe counts
the remaining bytes in open regions too. See the [probe command](#delayed-resumption-on-apple-m3-pro)
below. The [ordinary Lisp comparison](arm64-darwin-tokens.md) uses
the unchanged effects-disabled build as its baseline.

## Delayed resumption on Apple M3 Pro

The [parked registry](../../doc/internals/README.md#delayed-resumption-ownership)
in this earlier build linked a handler's own boundary into the owner
thread's list. This saved two conses per capture. Reusing a cleared
128-byte boundary saved another 128 bytes after warm-up. The remaining
allocation in these workloads was a fresh 32-byte one-shot handle.

The [allocation probe](delayed-allocation.lisp) measures 8,192 lifetimes
per case. It parks a batch, consumes it oldest first, then repeats.
Both modes gave the same readings for normal resumption and cancellation.

| Simultaneously parked | Before, B/handler | After, B/handler | Reduction |
|---|---:|---:|---:|
| 1, cache cleared before each capture | 192 | 160 | 16.7% |
| 1, warm | 192 | 32 | 83.3% |
| 8, warm | 192 | 32 | 83.3% |
| 32, warm | 192 | 32 | 83.3% |

Run the probe with each effects-enabled build from the repository root.

```sh
nix develop -c sh run-sbcl.sh --noinform --no-sysinit --no-userinit \
    --script benchmarks/effects/delayed-allocation.lisp
```

The probe adds bytes used in the current thread's open allocation
regions to `get-bytes-consed` at both endpoints and checks that no GC
intervened. The standard timed runs use only `get-bytes-consed`, which
counts closed regions. Their 2,400-handler batches read 163.6 and
27.3 bytes per handler. Both methods give the same percentage change.

The [24 paired trials](arm64-darwin-delayed-paired.md) compare the
two effects-enabled builds. Each observation includes capture, return
to the caller and later consumption. The time differences are small.
The middle half of paired changes crossed zero for both resume paths.

| Action | Before, ns | After, ns | Paired time change [IQR] |
|---|---:|---:|---:|
| Shallow resume | 3,298 | 3,240 | −1.7% [−4.8, +0.2] |
| Deep resume | 3,235 | 3,169 | −1.0% [−4.9, +0.9] |
| Shallow cancel | 3,268 | 3,208 | −0.7% [−4.0, +2.3] |
| Deep cancel | 3,274 | 3,210 | −1.8% [−4.4, −0.2] |

The pool grows on demand to at most 32 records (4 KiB per thread).
The [native mapping cache](../../doc/internals/README.md#reusing-completed-stacks)
still holds just one released stack. Cold captures and additional
live handlers can require new storage. Neither the pool nor the
allocation probe changes the one-shot identity of a delayed handle.

## Multi-clause handlers on Apple M3 Pro

The [24-pair comparison](arm64-darwin-tables-paired.md) measures the
same compiled workloads before and after replacing two conses per
clause with a [reusable vector](../../doc/internals/README.md#multi-clause-tables).
Both modes measured **zero bytes** for every warmed table width on
entry and in the stream. The clauses in this sweep capture no user
variables. Entry measures a complete handler lifetime without a request.
The stream performs 32 requests per lifetime, selecting the last clause.
Each shallow reply installs all the clauses again. Deep handlers keep
the initial table.

| Clauses | Entry before, B/handler | Entry after, B/handler | Shallow stream time change [IQR] | Deep stream time change [IQR] |
|---:|---:|---:|---:|---:|
| 2 | 64.0 | 0.0 | +0.2% [−3.3, +4.2] | −2.0% [−3.5, −1.0] |
| 4 | 127.9 | 0.0 | −2.6% [−4.6, −0.8] | −5.1% [−7.7, −3.4] |
| 8 | 255.9 | 0.0 | −6.6% [−8.9, −3.4] | −8.7% [−10.8, −7.4] |
| 16 | 511.8 | 0.0 | −12.9% [−15.0, −10.2] | −15.0% [−18.2, −13.4] |

The entry timing intervals all crossed zero. Lookup still scans the
table in order, so the last-clause timings need not predict workloads
that usually select the first clause.

The [allocation probe](fixed-allocation.lisp) separates the table
cache from the boundary cache over 16,384 lifetimes. It clears just
the table cache for the cold-table case. Each delayed handler performs
two operations with the original caller gone before the second one.

| Two-clause lifetime | Shallow before, B | Deep before, B | Both after, B |
|---|---:|---:|---:|
| Warm | 63.979 | 63.979 | 0.000 |
| Cold table | 63.979 | 63.979 | 47.988 |
| Delayed | 319.727 | 255.741 | 191.758 |

A cold two-clause vector occupies 48 bytes. Each thread retains one
cleared spare. Increasing the width or checking out simultaneous
tables can require fresh storage. At this stage the delayed case matched
the singleton handoff, which still allocated a boundary, escaping handle
and registry entry. Recompile effect clients when switching between the
old list expansion and this vector expansion.

## Fixed handler overhead on Apple M3 Pro

The [handler setup changes](../../doc/internals/README.md#handler-setup-and-reuse)
remove the per-entry closure, fresh catch tag and singleton clause
table. This build let each thread reuse one cleared 128-byte boundary.
A driver that issued a heap handle gave up that record on completion.

The [allocation probe](fixed-allocation.lisp) measures 16,384 lifetimes
per case with effects enabled. Both modes gave the same readings.
The cold case empties only the Lisp cache before each lifetime. The
immediate case uses a direct local resumption. Delayed capture returns
through a separately compiled function before resuming the handle.

| Handler lifetime | Before, bytes | After, bytes |
|---|---:|---:|
| One clause, warm | 287.930 | 0.000 |
| One clause, cold | 287.930 | 124.000 |
| Immediate local resumption | 287.930 | 0.000 |
| Two clauses, warm | 319.916 | 63.979 |
| Delayed capture and resumption | 351.914 | 191.758 |

`get-bytes-consed` counts whole allocation regions. A cache miss
allocates a 128-byte record. A delayed handoff also needed a 32-byte
handle and a pair of conses in the owner's registry. The larger probe
reduces rounding compared with the short timing batches. A separate
run over 16,384 lifetimes also measured zero bytes for warmed body,
clause and non-tail returns at each width from the preceding study.

The [24-pair comparison](arm64-darwin-fixed-paired.md) uses identical
workloads on both effects-enabled builds. The table shows median
within-pair changes in time per handler and the middle half of the
paired changes.

| Handler lifetime | Shallow change [IQR] | Deep change [IQR] |
|---|---:|---:|
| One clause, warm | −2.3% [−6.2, −0.4] | −3.7% [−5.8, −2.3] |
| Immediate local resumption | −1.7% [−3.2, +0.6] | −2.4% [−4.3, −0.6] |
| Delayed capture and resumption | −1.1% [−3.8, +0.2] | −1.1% [−4.6, +0.4] |
| Two clauses | −2.7% [−5.0, −0.4] | −1.9% [−3.5, +0.1] |

The original shallow `immediate` and `stream` rows use a global
helper. Their first handle still goes on the heap. The `local-immediate`
row keeps that call local in both modes. A nested entry needs two
simultaneously live records. The tail probe used one driver entry,
1,456 control-stack bytes (up 64) and 160 binding-stack bytes at every
measured length through 512 requests.

## Final handler returns on Apple M3 Pro

The [24-pair comparison](arm64-darwin-returns-paired.md) measures
one handler lifetime per operation on two effects-enabled builds.
The parent sums every result without building a list. The body case
returns immediately. The clause case declines to resume and returns
its own values while the runtime cancels the child. The non-tail case
resumes once, does work after the resumption and passes the body's
results back through the clause. It exercises both
[return paths](../../doc/internals/README.md#returning-handler-values).

| Values | Body or clause before, B/op | Non-tail before, B/op | All paths after, B/op |
|---|---:|---:|---:|
| 0 | 287.9 | 287.9 | 287.9 |
| 1 | 303.9 | 319.9 | 287.9 |
| 2 | 319.9 | 351.9 | 287.9 |
| 8 | 415.9 | 543.9 | 287.9 |
| 32 | 799.8 | 1,311.7 | 287.9 |

Both modes gave the same allocation readings. Returning 32 values
reduced total allocation **64%** for a body or clause and **78%**
for a non-tail resumption. The old implementation allocated one cons
per value at each crossing. The remaining cost includes installing
the handler. A separate probe over 16,384 lifetimes at each width
measured 287.930 B/op for every path. The boundary stayed at 128 bytes.

| 32-value return | Shallow paired time change [IQR] | Deep paired time change [IQR] |
|---|---:|---:|
| Body | −0.9% [−2.8, +2.4] | +0.1% [−2.6, +2.4] |
| Clause | −2.5% [−4.0, −1.1] | −2.1% [−4.2, −0.1] |
| Non-tail | −2.1% [−4.3, −0.9] | −2.2% [−3.9, −0.4] |

Body and narrower return timings were mixed. The tail probe used
1,392 parent control-stack bytes, up from 1,272, and 160 binding-stack
bytes. Each measured length from 1 through 512 requests used a single
driver entry in both modes.

## Multiple-value resumptions on Apple M3 Pro

The [24-pair comparison](arm64-darwin-replies-paired.md) runs identical
workloads on the preceding and current effects-enabled builds. Each
handler processes 32 zero-argument requests. The clause replies with
the integers 1 through N, and the child sums them without constructing
a list. For N = 0 the clause sends no values. Both modes now
[copy replies from the resumer's stack](../../doc/internals/README.md#passing-resumption-values).

| Reply values | Before B/op, both modes | After B/op, both modes | Shallow time change | Deep time change |
|---|---:|---:|---:|---:|
| 0 | 6.4 | 6.4 | +0.2% | +0.5% |
| 1 | 6.4 | 6.4 | +0.1% | +0.5% |
| 2 | 38.4 | 6.4 | −0.8% | +1.4% |
| 8 | 134.3 | 6.4 | −1.7% | +0.2% |
| 32 | 519.1 | 6.4 | −5.2% | −3.6% |

At 32 values, allocation fell **98.8%**. Median time fell from 1,114 to
1,057 ns shallow and from 1,093 to 1,060 ns deep. The middle half of
paired changes spanned −6.3% to −3.7% shallow and −5.8% to −1.6% deep.
With smaller replies the time changes were mixed. The tail probe still
used one driver entry, 1,272 parent control-stack bytes and 160 binding-stack
bytes at all measured lengths through 512 requests.

The remaining allocation includes handler setup and teardown. Whole
allocation regions affect the absolute reading. A separate probe with
2,048 handler lifetimes per mode and width measured 7.998 B/op at every
width, including an eight-value reply whose count was unknown to the
compiler. With a single handler processing 16,384 requests, all cases
read 0.000 B/op. The previous build measured 32.0, 127.9 and 510.0 B/op
for 2, 8 and 32 values in that test. The figures exclude any work a
user value form might do to create its results.

## Fixed-arity effect arguments on Apple M3 Pro

The [24-pair comparison](arm64-darwin-arguments-paired.md) runs the
same payload benchmark on two effects-enabled builds. Each handler
processes 32 requests. Each clause sums all the fixnum arguments and
resumes with one value. Shallow handlers replace their clause on every
request. The driver now [copies arguments from the suspended frame](../../doc/internals/README.md#passing-effect-arguments)
without building a list.

| Arguments | Before B/op, both modes | After B/op, both modes | Shallow time change | Deep time change |
|---|---:|---:|---:|---:|
| 0 | 6.4 | 6.4 | −1.5% | −0.7% |
| 1 | 22.4 | 6.4 | −1.2% | −1.2% |
| 8 | 134.4 | 6.4 | −1.8% | −1.9% |
| 32 | 518.3 | 6.4 | −9.2% | −9.6% |

At 32 arguments, measured allocation fell **98.8%**. Shallow time
fell from 1,096 to 999 ns per request and deep time from 1,102 to 993 ns.
The middle half of paired time changes spanned −9.9% to −7.9% shallow
and −10.8% to −8.7% deep. The zero-argument tail probe used 1,272
parent control-stack bytes, up 8 bytes, and 160 binding-stack bytes at
every measured length from 1 through 512 requests.

The remaining bytes include amortized handler costs. The standard
payload run uses 640 handler lifetimes and `get-bytes-consed` counts
whole allocation regions. A larger check repeated each payload case
with 8,192 lifetimes (262,144 requests). All four arities used exactly
the original zero-argument total within each mode, 2,751,840 bytes
shallow and 2,489,760 bytes deep. The boundary stayed at 128 bytes.
An unhandled effect still allocates a list for its condition.

## Resumption escape analysis on Apple M3 Pro

The [compiler analysis](../../doc/internals/README.md#resumption-allocation-and-lifetime)
removes the 32-byte heap allocation for each proven handle. The
[24-pair comparison](arm64-darwin-escape-paired.md) uses the same
zero-argument, single-result streams as the previous run. Both builds
have effects enabled. Median heap bytes per operation include handler
setup and teardown.

| Requests per handler | Shallow before | Shallow after | Deep before | Deep after |
|---|---:|---:|---:|---:|
| 8 | 72.0 | 44.0 | 72.0 | 42.0 |
| 32 | 38.0 | 8.0 | 38.0 | 6.0 |
| 128 | 32.0 | 2.0 | 32.0 | 0.0 |

The 0.0 reading reflects allocation region rounding. At 128 requests,
the timed batch installs only 256 handlers. To measure the fixed cost
more accurately, the [allocation probe](resumption-allocation.lisp)
installs **16,384 handlers** at each stream length. The following
measurements are bytes **per handler lifetime**.

| Requests | Before, all three streams | After, shallow | After, local shallow | After, deep |
|---|---:|---:|---:|---:|
| 1 | 363.9 | 363.9 | 335.9 | 335.9 |
| 8 | 587.8 | 363.9 | 335.9 | 335.9 |
| 128 | 4,423.0 | 363.9 | 335.9 | 335.9 |

The old cost grew by about 32 bytes per additional request. The new
cost stayed flat. The timed shallow stream passes the first handle to
a global helper, so that handle still goes on the heap. Its recursive
replacement calls are local and qualify for stack allocation. Using a
local helper from the start brings shallow allocation in line with deep.
Delayed handoff still needs a heap handle and measured 327.6 bytes per
lifetime in both builds. This run predates the removal of payload lists.

At 128 requests the paired median time changed by +0.6% shallow
(middle half +0.1% to +1.6%) and −0.4% deep (−0.9% to +0.8%).
The parent control stack grew from 1,184 to 1,264 bytes. Both modes
used that same space, one driver entry and 160 binding-stack bytes at
every measured length from 1 through 512.

Run the allocation probe from the repository root with either
effects-enabled build.

```sh
nix develop -c sh run-sbcl.sh --noinform --no-sysinit --no-userinit \
  --script benchmarks/effects/resumption-allocation.lisp
```

## Per-operation allocation on Apple M3 Pro

The [direct comparison](arm64-darwin-allocation-paired.md) ran 24 pairs of
fresh effects-enabled processes, balancing build order and handler order.
Each stream performs a zero-argument operation and resumes in tail position
with one value. The shallow handler installs one replacement clause.
The table shows median Lisp heap bytes per request, including the share
of handler setup and teardown. Region accounting makes these estimates
approximate.

| Requests per handler | Shallow before | Shallow after | Deep before | Deep after |
|---|---:|---:|---:|---:|
| 8 | 183.9 | 72.0 | 152.0 | 72.0 |
| 32 | 150.0 | 38.0 | 118.0 | 38.0 |
| 128 | 144.0 | 32.0 | 112.0 | 32.0 |

At 128 requests, allocation fell by **77.8% shallow** and **71.4% deep**.
Each suspension in this earlier run still allocated a fresh heap handle.
The measured parent control stack grew from 1,136 to 1,184 bytes and stayed
constant from 1 through 512 requests. The binding stack stayed at 160 bytes.
Arguments still cost one cons per value in that run. With
32 arguments and 32 requests, both modes measured 550.3 bytes per request.

Latency changed much less. At 128 requests, the shallow median fell from
853 to 838 ns per operation, with a paired change of −1.8% and a middle
half of −2.7% to −1.1%. Deep went from 828 to 824 ns, with a paired
change of −0.5% and a middle half of −1.7% to +0.5%.

## Per-thread stack reuse on Apple M3 Pro

The [direct comparison](arm64-darwin-reuse-paired.md) ran 24 pairs of
fresh effects-enabled processes, balancing build order independently of
handler order. Warmup fills the [one-slot cache](../../doc/internals/README.md#reusing-completed-stacks)
before timing. Times are medians in microseconds for one entire handler
lifetime, including teardown.

| Workload | Shallow before | Shallow after | Deep before | Deep after |
|---|---:|---:|---:|---:|
| Empty handler | 13.12 | 2.52 | 13.36 | 2.44 |
| Immediate resumption | 14.76 | 3.41 | 14.69 | 3.30 |
| Delayed resumption | 14.17 | 3.42 | 14.68 | 3.41 |
| Cancellation | 14.22 | 3.28 | 14.71 | 3.32 |
| Delayed cancellation | 14.18 | 3.39 | 14.74 | 3.39 |

Empty handler time fell by 81.3% shallow and 81.2% deep by paired
median. Longer streams amortize setup. At 128 requests, time per
operation fell by 9.8% shallow and 10.5% deep. Lisp allocation was
unchanged for these cases.

The [queue experiment](arm64-darwin-reuse-paired.md#delayed-handoff-in-batches)
separates capture from resumption and teardown. With one outstanding
handle, capture fell from 7.86–7.97 µs to 0.95–0.96 µs. Resumption
and teardown fell from 5.99–6.35 µs to 2.44–2.49 µs. All 24 pairs
improved in both modes. With 32 simultaneously parked handles, only
one mapping per batch can be reused. The paired improvements shrank
to 2.7–6.2%, with the middle half spanning zero for deep resumption.

The first handler on a thread still needs a new mapping. A separate
24-pair experiment started 32 workers per process and measured memory
before and after each ran one empty deep handler. All workers stayed
alive and idle through both full-GC samples. The median paired increase
per worker was **4,112 KiB virtual and 64 KiB resident**. This workload
touches little stack. Resident memory can vary with prior stack use.
The runtime frees each cached mapping when its owner exits.

The [full rerun](arm64-darwin-reuse.md) measures parked stacks from a
warm baseline that already includes one cached mapping. Parking 32
computations therefore reserved 31 additional mappings (127,472 KiB).
After cancellation and GC, virtual size returned to that warm baseline.

## Condition dispatch on Apple M3 Pro

The [24-pair rerun](arm64-darwin-dispatch.md) measured 16.21 ns with
effects disabled and 17.03 ns enabled to signal a preallocated condition
and catch it with `handler-case`. The paired median overhead was 5.2%
(middle half 3.8% to 6.6%), down from 11.5% in the
[previous run](arm64-darwin-scrub.md). Neither build allocated on this path.

To compare the two enabled builds directly, a separate experiment ran
36 rounds of three fresh processes each. Each of the six build orders
ran six times. All three builds ran the same three ordinary Lisp loops,
reversing workload order every six rounds.

| Workload | Off ns/op | Previous ns/op | New ns/op | New vs previous, paired median [IQR] |
|---|---:|---:|---:|---:|
| Signal and catch | 17.199 | 18.400 | 17.210 | −7.0% [−8.5, −5.5] |
| Install and return normally | 5.589 | 5.670 | 5.747 | −0.4% [−8.3, 6.5] |
| Invoke restart | 34.927 | 32.242 | 32.141 | +0.1% [−1.7, 1.6] |

The new build caught the condition faster in 34 of 36 rounds. In this
experiment the paired gap to the disabled build fell from 7.6% to 2.1%.
The two experiments agree on the improvement, but the remaining gap
varied with the run. [Local dispatch](../../doc/internals/README.md#condition-dispatch)
now uses one fewer dynamic binding and inlines the per-cluster loop.

## Inactive stack scrubbing on Apple M3 Pro

A separate comparison ran 24 pairs of fresh processes with effects
enabled in both builds. Only the [inactive stack scrubber](../../src/runtime/gc-common.c)
changed. Build order and handler order were balanced independently.
The table shows median increases in resident memory from each pre-capture
baseline after all collections, and median times for the first young GC.

| Mode | Parked | Old RSS KiB | New RSS KiB | Old first GC µs | New first GC µs |
|---|---:|---:|---:|---:|---:|
| Shallow | 1 | 2,048 | 88 | 483 | 331.5 |
| Shallow | 8 | 16,144 | 528 | 1,500 | 336.5 |
| Shallow | 32 | 64,424 | 2,040 | 5,777 | 460 |
| Deep | 1 | 2,032 | 80 | 478 | 344.5 |
| Deep | 8 | 16,144 | 528 | 1,477.5 | 362.5 |
| Deep | 32 | 64,416 | 2,016 | 5,562.5 | 422.5 |

With 32 stacks parked, both measures improved in every pair. The median
within-pair reduction was 96.8% shallow and 96.9% deep for collected RSS,
and 93.1% in both modes for the first GC. Without parked stacks the
first GC took about 0.30–0.32 ms. With 32 stacks, subsequent young GCs
took 0.31–0.33 ms in the new build.

Each stack still reserved 4,112 KiB of virtual address space. All trials
returned to their original virtual size after cancellation and collection.
These computations use little stack. [Page-wise clearing](../../doc/internals/README.md#scrubbing-inactive-control-stacks)
avoids bringing cold pages into memory. A computation that already
touched most of its stack can see smaller savings.

## Constant-space tail resumption on Apple M3 Pro

The rerun used the same machine, feature combinations and workloads as
the original run below. The parent used the same amount of stack at
1, 8, 32, 128 and 512 requests in both modes across all 24 trials.

| Final clause at request 512 | Original driver | Iterative driver |
|---|---:|---:|
| Live driver entries | 512 | 1 |
| Parent control stack | 401,624 B | 1,136 B |
| Parent binding stack | 73,728 B | 160 B |
| Native inactive segments | 1 | 1 |

At 128 operations per handler, measured allocation fell from 160 to
144 B per shallow request and from 128 to 112 B per deep request. The
driver still creates fresh one-shot handles. The space bound applies
to the live driver state when SBCL makes tail calls. See the
[implementation notes](../../doc/internals/README.md#tail-resumption)
for cases where a caller must stay live.

A [separate 24-pair comparison](arm64-darwin-drivers.md) ran the same
handler workloads against the previous and current effects-enabled builds.
It balanced driver order independently of shallow versus deep order.
At 128 requests the paired median changes were +1.0% shallow and +0.4%
deep, with both interquartile ranges spanning zero. A single immediate
shallow resumption in a fresh handler had a larger increase of 11.1%
(middle half from +1.2% to +31.1%). These results establish the space
savings but do not show a general latency improvement.

## Original findings on Apple M3 Pro

The December 20, 2026 run used Darwin 25.6.0 and SBCL
`2.6.11.399-5da6bf1d2-WIP` with the phase 6 changes. Both builds used
`--fancy`. The generated feature configurations differed only by
`:sb-effects`. The tables cover 24 fresh process pairs and 24 separate
handler trials, with no concurrent benchmark jobs.

* **Condition dispatch showed the clearest ordinary-code regression.**
  Signaling and catching a condition took 16.28 ns with effects disabled
  and 18.32 ns enabled. The paired increase was 12.7%, with the enabled
  build slower in all 24 pairs. Installing the handler and returning
  normally had a 0.5% median difference with a wide spread. This motivated
  the condition dispatch changes above.
  Throwing through a cleanup cost 2.1% more. Calls, special bindings,
  foreign calls, allocation without GC and compilation were within 0.3%
  by paired median.
* **Starting a fresh handler was expensive in both modes.** An empty
  lifetime took about 12.3 µs. A single immediate effect took 14.07 µs
  shallow and 13.77 µs deep. With 128 requests per handler, the cost fell
  to 975 and 940 ns per request respectively. Explicit replacement
  allocated about 32 more Lisp heap bytes per request. Forwarding through
  eight intervening handlers raised the 32-request cost about tenfold.
* **Tail resumption grew the parent stack in every trial.** Both modes
  held one native inactive segment, but the Lisp driver retained one
  dynamic resumption entry per request. Each additional request used
  784 control-stack bytes and 144 binding-stack bytes in this probe.
  At 512 requests the parent used 401,624 and 73,728 bytes respectively.
  The entries disappeared on return, but long streams could exhaust the
  parent before they finished. This motivated the iterative driver above.
* **The first GC touched substantial memory.** Each segment reserved
  4,112 KiB of address space. With 32 parked, RSS grew by 2.06 MiB
  initially and about 63 MiB after collection. The first young pause
  rose from 0.28 ms to 4.72–5.14 ms. Later young pauses were about
  0.30 ms. The original scanner wrote to every unused control stack
  page up to the guard on its first scan.
  All 192 memory observations returned to their original virtual size
  after disposal and collection.

## Reproduce the comparison

Run from the repository root. The first argument is the effects-enabled
build tree, the second is the disabled tree, and the third is a new output
directory. The last argument is the number of pairs. Use a multiple of
four to balance both execution orders.

```sh
nix develop -c sh benchmarks/effects/run.sh . /path/to/disabled /tmp/effects-run 24
```

To prepare both builds from one checkout, save the disabled executable
and its matching core before rebuilding. The benchmark uses no contribs.

```sh
nix develop -c sh -c '
  set -eu
  work=$(mktemp -d)
  echo "$work"
  sh make.sh --fancy --without-sb-effects
  mkdir -p "$work/off/src/runtime" "$work/off/output"
  cp run-sbcl.sh "$work/off/"
  cp src/runtime/sbcl "$work/off/src/runtime/"
  cp output/sbcl.core "$work/off/output/"
  sh make.sh --fancy
  sh benchmarks/effects/run.sh . "$work/off" "$work/results" 24
'
```

The runner checks that the build modes, versions, machine and remaining
Lisp features match. It leaves the raw records in `samples.sexp` and the
tables in `summary.md`. Regenerate the tables with the same pair count.

```sh
nix develop -c sh run-sbcl.sh --noinform --no-sysinit --no-userinit \
  --script benchmarks/effects/report.lisp /tmp/effects-run/samples.sexp 24
```

## How to read the results

* Each pair uses fresh processes in alternating build order. Both run
  the same workload order, reversed independently of which build starts.
  The handler process alternates shallow and deep order. Startup and
  source loading are outside the measurements.
* A timed loop runs once at 5% of the iteration count for warmup, followed
  by a full GC and one measured batch. The Darwin monotonic uptime clock
  measures elapsed nanoseconds. Heap allocation uses differences in
  `get-bytes-consed`, which accounts for regions in chunks. Small
  differences in bytes per operation are approximate. Native stack
  mappings are measured separately.
* Each time is the median of the per-process means. A percentage compares
  the two observations **within each pair** before taking the median.
  It can differ from the ratio of the displayed medians. Brackets show
  the middle half of the observations, with linear interpolation.
  No sample is dropped. CPU placement and frequency are uncontrolled.
* Ordinary calls use a non-inlined function. The binding case reads the
  special in a separate function. The three `normal` rows return through
  protected code without transferring control. The other rows throw
  through a cleanup, signal a preallocated condition to a matching
  `handler-case`, or invoke a restart. Foreign calls use libc `getpid`.
  Allocation builds lists in batches of 2,048 conses, with 2 or 8 million
  conses per trial. Compilation builds and calls an anonymous byte-vector
  summation function repeatedly.
* `table-entry` and `table-stream` take the number of clauses as their
  parameter. They use 4,096 lifetimes and 640 batches of 32 operations
  respectively. The older `two-clauses` entry row uses 2,400 lifetimes.
* Entry includes installing one clause, switching stacks, returning
  normally and retiring the segment. Immediate and delayed
  rows include that entire lifetime with one operation. Delayed capture
  returns from a non-inlined function before the caller consumes the
  handle. The cold delayed rows also discard any cached Lisp boundaries
  before each entry. All cancellation rows verify one cleanup per request.
  The separate queue experiment times capture and resumption in batches,
  draining oldest first and checking that no GC occurred.
* Stream times include one handler lifetime divided by the number of
  requests. Each shallow `resume-with` installs a fresh matching clause.
  Deep `resume` reinstates its original handler. The return benchmarks
  measure one completion per handler. The other sweeps use 32
  requests per lifetime. Parameters count additional simultaneous special
  bindings, intervening nonmatching handlers, fixnum arguments summed
  by the clause or reply values summed by the child. Forwarding includes
  amortized nested entry and exit.
* Memory rows show **total** changes for a batch from a full-GC baseline.
  Darwin `task_info` reports process virtual size and resident set size
  (RSS). The initial RSS sample precedes collection. Collected RSS and
  dynamic heap usage follow the forced collections. After cancellation,
  the benchmark clears all handles, checks both registries and collects
  again. Process-level measurements can fluctuate by a few pages.
* Pause times use the change in SBCL's `*gc-real-time*` around explicit
  collections. The first generation-zero collection is measured separately
  from five more young and five full collections. Repeated pauses are
  summarized first within each process. The raw records also include
  elapsed time around the GC calls.
* The untimed tail probe measures control and binding stack pointer
  changes in the final clause relative to the parent before entry. It
  counts dynamic resumption entries and native inactive descriptors
  separately, then checks that both lists are empty on return.
