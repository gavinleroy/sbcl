# Ordinary Lisp GC with effects enabled on ARM64 Darwin

Measured on an Apple M3 Pro running Darwin 25.6.0. All four runtime/core
pairs were threaded GENCGC builds of SBCL 2.6.11.399-5da6bf1d2-WIP with
1 GiB of dynamic space. The pre-change builds are the saved effects-off
and effects-on images. Both configurations were rebuilt from the same
sources after changing GENCGC. The switch was `--with-sb-effects` on
top of `--fancy`. No instrumentation was in the timed runtimes.

## What changed

During a nursery collection, GENCGC revisits older objects that may refer
to young objects. It tracks writes in 2 KiB units called cards. On a
64 KiB page of small mixed objects, the collector computed the end of the
dirty card, then [scanned to the end of the used page](../../src/runtime/gencgc.c#L2549).
It also included that entire suffix when deciding whether to clear the
mark. A young pointer near the end could keep earlier cards dirty.
The amount of repeated work depended on where long-lived objects landed.

The collector now limits both walks to the used part of the marked card.
Sticky marks survive as before. Small mixed objects never cross cards,
and [fillers between pinned objects](../../src/runtime/gencgc.c#L1815)
now end at card boundaries too. This preserves the exact-end check in
`heap_scavenge`. Stack scanning, effect handlers and the write barrier
are unchanged.

Separate instrumented builds counted words passed to the small mixed root
scanner. Across the six workloads at 8 MiB, the median of six rounds
fell from **14.46 million to 0.78 million words** with effects enabled
and from 13.44 million to 0.80 million with effects disabled. The vector
workload went from 1,867,814 words enabled and 1,694,140 disabled to
98,304 in both builds. Each had 23 collections and 26 generation passes.
These figures count work in this one scanner, including repeated visits.

## Before and after

In each of 24 rounds per threshold, four fresh processes ran identical
ordinary Lisp without loading the handler benchmark. Process order rotated
and reversed. Each process ran six workloads, reversing their order in
half the rounds. The numbers below compare sums within the same round.
GC time is the change in `sb-ext:*gc-real-time*`, which starts after the
world has stopped. Wall time includes GC. Percentages are medians of
paired changes. Brackets show the middle half of those changes.

| GC threshold | Build | Before GC ms | After GC ms | GC change [IQR] | Wall change |
|---|---|---:|---:|---:|---:|
| 51.2 MiB | Effects off | 28.89 | 26.71 | −10.4% [−13.4, −2.5] | −0.8% |
| 51.2 MiB | Effects on, unused | 29.11 | 26.49 | −10.4% [−16.6, −5.6] | +0.0% |
| 8 MiB | Effects off | 222.26 | 197.40 | −10.2% [−12.1, −8.4] | −6.1% |
| 8 MiB | Effects on, unused | 227.40 | 200.81 | −14.3% [−17.6, −11.0] | −8.3% |

The clearest original regression was overwriting an old vector with young
conses at 8 MiB. Enabling effects increased GC time in 22 of 24 pairs
before the fix, with a median change of +5.1% [+2.7, +7.9]. After the fix
the median was −1.6% [−4.4, +0.1], with increases in 6 of 24 pairs.
Comparing enabled builds directly, GC time fell in all 24 pairs.

| Ordinary workload | Enabled before → after GC change, default | At 8 MiB | At 8 MiB, wall change |
|---|---:|---:|---:|
| Short-lived lists | −46.8% | −54.3% | −8.9% |
| Surviving trees | −3.3% | −5.0% | −4.1% |
| Old vector writes | −9.2% | −12.5% | −7.8% |
| Byte buffers | −38.4% | −46.4% | −15.9% |
| Four allocating threads | −35.7% | −37.6% | −20.5% |
| Four compiling threads | −23.6% | −22.4% | −5.8% |

## Ordinary code with the patched collector

Each row compares the enabled build running ordinary Lisp with the
disabled build. The six-mode run also tested active and parked handlers
in other processes. At 8 MiB it loaded handler definitions in all enabled
processes. The independent control loaded identical ordinary benchmark
code on both builds without those definitions.

| GC threshold | Experiment | GC change [IQR] | Wall change |
|---|---|---:|---:|
| 51.2 MiB | Four builds | +1.9% [−3.0, +4.5] | +1.7% |
| 51.2 MiB | Six modes | −1.7% [−8.4, +4.4] | −1.5% |
| 51.2 MiB | Independent control | −1.3% [−4.6, +6.1] | +0.1% |
| 8 MiB | Four builds | −3.0% [−5.9, +0.7] | −2.0% |
| 8 MiB | Six modes | −1.3% [−5.7, +2.0] | −1.2% |
| 8 MiB | Independent control | +0.2% [−2.2, +1.4] | −0.2% |

The original slowdown under allocation pressure did not recur. The
independent control's old-vector case was within 0.2% at both thresholds.
There is no consistent overall speed advantage from enabling effects
either. The 16 pairs for the separate four-thread finalizer workload gave
+3.2% [−12.1, +10.0] GC time and less than 0.1% change in elapsed time.

## Active and parked stacks

Each row compares with ordinary Lisp on the same enabled build. Active
handlers perform and tail-resume once per chunk. Parked runs hold 32
previously captured computations while the same ordinary code runs.
These are steady-state measurements, with setup collections outside
the timing interval.

| Mode | Default GC | Default wall | 8 MiB GC | 8 MiB wall |
|---|---:|---:|---:|---:|
| Active deep | +4.8% | +6.0% | +5.3% | +5.5% |
| Active shallow | +4.3% | +6.2% | +4.7% | +6.8% |
| Parked deep | +0.9% | −0.8% | +2.8% | +1.4% |
| Parked shallow | +4.7% | +0.2% | +2.3% | +1.1% |

## Forced collections

In the six-mode suite, full collections over about 16 MiB of live trees
took a pooled median of 8.31 ms off and 8.33 ms enabled but unused. The
95th percentile was 9.10 ms in both. A separate four-build repeat compared
the median pause within each process over 24 paired rounds.

| GC request | Before, enabled µs | After, enabled µs | Enabled before → after | After, enabled vs disabled |
|---|---:|---:|---:|---:|
| First nursery | 304.5 | 170.5 | −43.6% | +3.3% |
| Repeated idle nursery | 207 | 96 | −53.1% | +7.3% |
| Idle full | 954.5 | 239 | −75.0% | +2.0% |
| Nursery with live trees | 562 | 445 | −21.3% | −0.4% |
| Full with live trees | 8,409 | 7,348 | −11.9% | −2.4% |

**Repeated idle nursery collections retain a small gap.** The new
enabled build took 96 µs versus 89 µs disabled. Instrumenting the tenth
collection showed 33 boxed cards visited versus 25. Five marked cards in
the enabled image contained pointers from the old keyword table to seven
younger symbols interned by the driver, including `:PAUSE` and `:PLAIN`.
The fresh images had seven and four free keyword slots respectively.
Only the disabled table had already resized at this point.

A further 24-round control interned 16 additional keywords in both
processes before loading the same driver, so both tables grew. The boxed
card counts became 26 and 25. The median paired idle nursery difference
fell from 8.0 to 4.25 µs (+4.6%) in that experiment. This accounts for
part of the difference. The cause of the remainder is unresolved.
With live trees the warmed nursery and full GC differences were −0.5%
and +0.2%. The warm-up also increased idle full collection time in both
images. It is a diagnostic only and is excluded from the main results.

Finally, 30 fresh enabled processes each exercised all five modes at
depths 1, 8 and 32. Each level kept 256 stack references live and checked
them after unwinding. The table shows median collector time in µs at depth 32.

| Mode | First nursery | Subsequent nursery | Full |
|---|---:|---:|---:|
| Ordinary recursion | 91 | 62.5 | 318.5 |
| 32 active deep | 189.5 | 75 | 401 |
| 32 active shallow | 187.5 | 74.5 | 397.5 |
| 32 parked deep | 143.5 | 67 | 343.5 |
| 32 parked shallow | 144 | 67 | 346 |

A nursery request can collect older generations. The procedure measures
the collector portion of each synchronous GC call. The first collection
after suspension still has extra stack work.

## Coverage

The six ordinary cases allocate approximately 1.4 GB in total per process.
They build 4,096 lists of 4,096 conses, keep the last eight of 192 binary
trees of depth 15, overwrite a 262,144-slot vector 48 times, retain the last
64 of 16,384 byte buffers of 16 KiB each, run four threads allocating lists,
and run four threads compiling and checking 144 functions each. Each case
warms up and does a full GC before timing. All natural workloads check for
a GC epoch change. Results include all timed rounds. Process scheduling,
frequency and object placement vary on this desktop.

The [regression tests](../../tests/gc-cardmark.impure.lisp#L146) check
card marks directly. They verify that a pointer moves and its raw copy
stays unchanged on ARM64, including a page with pinned objects separated
by a gap. Run them from the checkout with the current build.

```sh
nix develop -c sh -c 'cd tests && sh run-tests.sh --gc-verify gc-cardmark.impure.lisp'
```
