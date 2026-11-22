# Fastmem: findings and the rewrite

`core/mmu.c` keeps a runtime-verified **linear RAM window**: a 1 GB-aligned
guest VA range whose pages all map to consecutive guest PAs, so
`host = va + addend` for every address in it. The window is discovered at run
time from real TLB fills.

The key design decision, after three rounds of device measurements, is **where
the fast path sits**. It is now in `hv_tlb_refill` — *after* the software TLB
has missed. The translator emits no window check at all.

## Why the original implementation was a *negative* optimization

Measured with `tests/test_fastmem.c` (MMU on, the buffer mapped linearly, so
the window covers 100% of the accesses):

| | without fastmem | with the old fast path |
|---|---|---|
| `fm_stream` (a new page per access) | 3.98 ms | 3.87 ms (+3%) |
| `fm_hot` (the same page over and over) | 0.88 ms | 1.15 ms (**-31%**) |

Three causes:

1. **Only loads took the fast path.** A store kept the software TLB, so a
   mixed load+store workload still paid the page walk — on the store, whose
   first touch is dearer than a load's. With the window live the load no longer
   filled the TLB, so the store had to walk. Measured before the rewrite:
   `fm_stream` 74–93 ms without fastmem versus 101–133 ms with it (**-30%**),
   while `fm_read` went 80–100 ms to 7.6 ms. A decisive experiment — let
   stores take the fast path too — took `fm_stream` from 115 ms to 12 ms.
2. **The window check cost more than the lookup it replaced** (10 emitted
   instructions against the TLB path's 8, plus a taken branch).
3. **The window died within milliseconds.** A full TLBI, a page becoming code,
   or a range TLBI covering a window page closed the whole window. macOS 27
   sends hundreds of TLBI a second, so the check was emitted into every block
   but almost never hit. The device log was `ENABLED` followed at once by
   `DISABLED reason=mapping/permission invalidation`.

## Why the second attempt still lost on the device

The first rewrite fixed all three: loads *and* stores used the fast path, the
window survived TLB invalidations (invalidation became per granule), and a
per-granule map made it safe. Locally it looked excellent — 7–12x on streaming
shapes — but `henge 40.log` showed only "a little better, still a touch slower
than fastmem off".

The device stats explain why:

```
blocks 0.12–0.23M/s, slow mem 53–239K/s
tlb misses K/s: el0 empty 4-11  el0 conflict 1-17  el1 empty 1-3  el1 conflict 1-5
```

Almost every guest access **hits** the software TLB. A check emitted in front
of that check is pure overhead on 99%+ of accesses, and there is no page walk
to save. The local harness had already predicted it: `fm_hot` (TLB always
hits) was **0.77x** and `fm_mid` (a working set the TLB serves) only **1.12x**,
while `fm_stream` (every access misses) was 7–12x. A real macOS guest looks
much more like `fm_hot`/`fm_mid` than `fm_stream`.

Adding a runtime gate (`fm_active`) reduced the cost to two instructions, but
two instructions in a ten-instruction hot loop is still a ~25% tax.

## The final architecture: TLB first, fastmem only on a miss

The JIT's software-TLB check is the primary path and its **hot** code is
unchanged. There is no window check in front of it. The fast path is emitted
in the **out-of-line (cold)** part of the block, in front of the TLB miss
handler:

1. On a TLB miss, the cold code checks `cpu->fm_active` (is any granule of
   this level fast?), the window range, the granule's map state, the store's
   write permission and the access's granule crossing. If all pass it loads
   the window's addend into the register the memory instruction expects and
   jumps straight to that instruction — no call, no page walk.
2. If any check fails, it falls through to `hv_tlb_refill`, which tries the
   same map in C and fills the TLB entry directly (avoiding the walk), or to
   the ordinary helper.

Consequences:

* **A TLB hit executes exactly the code a build without fastmem emits.**
  With the earlier C-only version the *whole* JIT cache was byte-for-byte
  identical with the gate on and off (`HV_FM_DUMP`, SHA-256 match). The cold
  inline version adds out-of-line code, so the cache differs, but that code
  is never reached on a hit: measured `fm_hot` is 1.0x. The report now prints
  `sites=0` for hot-path checks and `out-of-line sites N` separately, so the
  two are not confused.
* **A TLB miss on a verified granule skips both the page-table walk and the
  helper call.** Streaming shapes are back to 7–13x.
* A miss on an unverified granule falls back through the C refill, which may
  still save the walk, and finally the helper. The map is only trusted after
  `HV_FASTMEM_MISSES` real walks have proved the mapping and permissions.

No libc is used on the C path: `hv_tlb_refill` runs with the guest's SIMD
registers live. The cold inline code uses only loads, ALU operations and
branches, and leaves the address register intact. It is emitted only for a
plain scalar access of at most 8 bytes, not for RMW, pairs, vectors,
unprivileged or PAN accesses.

### Safety

The window's **map** is one byte per 16 KB granule of the 1 GB window, per
privilege level (64 KB per level). The low two bits are the state, the upper
bits a counter of real walks:

| state | meaning |
|---|---|
| `HV_FASTMEM_NONE` (0) | the fast path may not be used here |
| `HV_FASTMEM_LOAD` (1) | a load may use it |
| `HV_FASTMEM_STORE` (2) | a load and a store may use it |

* A granule is verified only by **real TLB fills** (real page walks), so a page
  that is not mapped yet is never fast: the guest still takes its page fault
  and demand paging keeps working. `HV_FASTMEM_MISSES` (default 4) real walks
  are required before later misses are served from the map.
* A store needs `HV_FASTMEM_STORE`, which the fill grants only when the write
  tag is valid. A read-only page, a device page, a watched page or a page that
  has become code therefore keeps the software TLB — and with it the write tag
  that traps the store so the JIT invalidates cached code.
* An instruction fetch always walks: `exec_tag` is left invalid by a fast
  refill.
* PAN accesses (TLB table 2) never take the fast refill; the walk checks PAN.
* The page's host addend must equal the window's, or the granule is dropped.
* The whole access must stay inside one granule.

There is one map per privilege level, because the same guest address can be
mapped differently for EL0 and EL1, and an EL0 block must never reach a window
that holds kernel memory.

### Invalidation is per granule, not per window

A TLBI flushes cached translations; it does not change the page tables.

| event | what happens |
|---|---|
| TLBI covering a range inside the window | those granules leave the map; the window stays live, other granules are unaffected, and the cleared ones are verified again on their next walk |
| full TLBI | nothing: the page tables did not change |
| whole-user flush (TTBR0 / process switch) | the user half of the map is cleared |
| a page becomes code | its granule drops from `STORE` to `LOAD` |
| a fill whose addend disagrees with the window | that granule leaves the map permanently |

A range TLBI only rescans the granules it covers, not the whole 64 KB map —
the guest sends hundreds a second.

### The OFF path

With `HV_FASTMEM=0` the translator emits no hot-path check (it emits none
either way) and no out-of-line check (that one is gated at translation time
by `hv_fastmem_emit()`). All twelve C-side hook sites (TLB fills, TLBI
flushes, code-page protects) are gated by a single `fm_hooks_on` flag set at
machine init. A/B — hooks present but gated off versus hook calls compiled out
entirely — differed by -4.5% to +0.5% across the five shapes, i.e. within
noise.

## Device-log traps found on the way

* **`fastmem 0K/s hit 0%` was a reporting bug.** `dispatch.c` read
  `hv_fastmem_win.hits`/`.misses`, but the JIT counted into
  `cpu->fm_hits`/`.fm_misses`; nothing wrote the window's fields, so every
  device log showed 0% forever. The stats line now sums the per-CPU counters,
  which the C refill path updates on a miss. Note that `EngineTuning.swift`
  defaults `HV_FASTMEM_TRACE=1` and the settings screen warns it "adds a few
  instructions to every memory access, so turn it off before judging speed".
* **The fastmem switch did not switch off.** `henge 39.log` has two tuning
  blocks: at boot `HV_FASTMEM=1`, at the Mac start 20.8 s later that key is
  **gone** (the setting had been turned off), yet line 135 still logs
  `fastmem: ENABLED ... sites=3331`. `EngineTuning.apply()` only did
  `if on { env["HV_FASTMEM"] = "1" }`; with the switch off it neither wrote
  `"0"` nor cleared the key, and `apply()` only `setenv()`s the keys in `env`
  — so the boot value stayed in the process environment, and the engine's own
  default when the variable is absent is **on**. It now writes `"1"` or `"0"`
  explicitly. `fm_ensure_gate()` also caches the gate for the translation hot
  path, so `hv_fastmem_reset()` forces one re-read; the harness has a
  regression check for that. Verified: `HV_FASTMEM=0` gives `window off`,
  `sites=0`, `fastmem: DISABLED ... fills=0`.

`henge 35.log` (build `a102dcf`) and `henge 39/40.log` (build `536c7c9`) have
only two commits between them, neither performance-related. 35 ends in
`undefined: pc fffffe0015ef9828 insn e7ffdeff` with `GPU frames/10s 0`, no
network and ~790 blocks/s, while the later logs reach the desktop with GPU
frames, network and DNS traffic and 25K–221K blocks/s: their `blocks/s` is not
a like-for-like comparison.

## The measurement harness

`tests/test_fastmem.c` runs the guest with the MMU on and its 512 MB buffer
mapped linearly, so a window can be verified and covers every access. Every
shape starts from the same map state (`hv_fastmem_map_reset()`). Five shapes:

| shape | what it does |
|---|---|
| `fm_stream` | load + store, a new 16 KB page per access (TLB always misses) |
| `fm_read` / `fm_write` | the same, loads / stores only |
| `fm_mid` | 4096 pages cycling: fits the TLB, not the cache |
| `fm_hot` | one page over and over (TLB always hits) |

Correctness checks: an unmapped page inside the window must still fault, a
store to a read-only page must still fault, a page that becomes code must lose
its store permission, and the fastmem switch must be re-read between Mac
starts. `HV_FM_ONLY=<name>` times one shape, `HV_FM_CHECKS_ONLY=1` runs only
the checks, `HV_FASTMEM_MISSES=1` verifies a granule after one walk,
`HV_FM_DUMP=file` writes the emitted JIT cache.

## Results

Best of four runs, on a quiet machine (ms; smaller is better). The figures
move with machine load — a busy run doubled every absolute number — so the
ratio is the useful part.

| shape | without fastmem | with fastmem | speedup |
|---|---|---|---|
| `fm_stream` | 80–134 | 12–16 | **6.7–7.1x** |
| `fm_read` | 78–108 | 10–12 | **7.9–8.9x** |
| `fm_write` | 103–132 | 10–11 | **11.4–12.9x** |
| `fm_mid` | 1.6 | 1.6 | **~1.0x** (within noise) |
| `fm_hot` | 0.94–0.97 | 0.93–0.99 | **~1.0x** (within noise) |

The important property is that `fm_hot` is **1.0x**: the "a touch slower than
off" case is gone, because a TLB hit runs no fastmem code. At the same time
the streaming win is back to 7–13x, because a miss now avoids both the walk
and the helper call. The intermediate C-only version (fast path in
`hv_tlb_refill`) gave ~2x on streaming and 1.0x on `fm_hot`.

Correctness of the cold inline path is checked beyond the fault tests: the
register results of all five shapes are compared between the gate on and off
and are identical, so it is not silently writing to the wrong host address.

## Device confirmation: `henge 41.log`

`henge 41.log` is the first device run of this architecture. The reliable
version fingerprint is the log's behaviour, not its build string:
`fastmem: ENABLED ... sites=0` (JIT emits no checks) versus `sites=3331` in
`henge 40.log` (old architecture). The gate was on in both tuning blocks.

Medians over all stats/perf samples, 40 → 41:

| metric | 40 (checks in front) | 41 (fast path on miss) | change |
|---|---|---|---|
| host words per guest insn (`insns Nx`) | 20.10 | **16.90** | **-16%** |
| blocks/s (perf) | 24,288 | **72,824** | **+200%** |
| GPU frames/10s | 43 | **92** | **+114%** (peak 469) |
| chained exits/s | 18,598 | 61,551 | +231% |
| exceptions/s | 32,317 | 28,347 | -12% |

`insns Nx` is the load-independent one: it is a code-generation measurement,
so the 16% drop is directly the removed per-access check (about 3 host words
per guest instruction, with ~34% of guest instructions being memory
accesses). The throughput and frame-rate numbers also depend on what the guest
was doing in each run, so treat them as consistent with, not proof of, the
change.

41 ran the **C-only** refill version: its miss path still called the helper,
so it is the ~2x-streaming / 1.0x-hot point above. The cold inline version is
newer and has not yet been built for the device; expect `sites=0` plus a new
`fastmem out-of-line sites N` line in its report.

`fastmem 0K/s hit 0%` in 41 is expected: `HV_FASTMEM_TRACE` is off in that run
(neither tuning block lists it), so the counters are not touched. Turn the
trace on to see how many TLB misses the refill path serves.

The old `RE-ENABLED` line was misleading: this design never closes a published
window; a second line just means another privilege level was verified. It now
reads `ENABLED (a further level)`.

## Knobs

| variable | meaning |
|---|---|
| `HV_FASTMEM=0` | disable the fast path entirely |
| `HV_FASTMEM_TRACE=1` | count fast refills / fallbacks in `HvCpu` (default on in the app) |
| `HV_FASTMEM_MISSES=N` | real walks before a granule is trusted (default 4) |
| `HV_FASTMEM_NEED=N` | consecutive clean fills needed to verify a window |
| `HV_FASTMEM_PICK=N` | fills sampled before choosing the busiest 1 GB bucket |
| `HV_FASTMEM_MAXWIN_GB=N` | address-space headroom gate |
