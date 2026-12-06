# Porting crate's translator optimizations

`crate` (https://github.com/oneamendez/crate) is an arm64-to-arm64 translator in
Rust that runs a guest faster than QEMU's TCG (its README: 24.5 s against 130.5 s
for a whole benchmark pass). Its translator (`crates/crate-jit`) is worth reading
for the ways it makes the same job cheaper than Henge's (`core/translate.c`).

This is what a port looks like: what crate does, what Henge already has, what is
left, and what each piece left would cost. The numbers in crate's column are
crate's own measurements (`crates/crate-jit`, `docs/DESIGN.md`, `docs/PLAN.md`),
not estimates of what Henge would gain.

## What crate does that Henge does not

| crate's technique | crate's number | in Henge | where in Henge |
|---|---|---|---|
| The walk cache: the descriptor one level above the pages is kept for the regions walked last, so a walk reads one descriptor instead of four | refills were 15% of a compile's time | **ported** (see below) | `core/mmu.c` (`hv_mmu_walk`, `walk_cache_*`) |
| A block is translated once per *physical* page, so a library is translated once however each process maps it; the guest's addresses are computed at run time from the page's base | a spawned process does not retranslate the C library | no | the block's key holds the guest VA (`core/machine.h` `hv_block_hash`) and every PC-relative value is compiled in (`core/translate.c` `translate_pcrel`, `put_lit`) |
| A call does not end the block: the code after the call is translated with it, as an entry of its own, and a return jumps straight into it | a return was 38% of a compile's lookups | no | `core/translate.c` `put_call` ends the block; the return goes through the dispatcher |
| The guest's registers live in the host's registers of the same number, and the host's stack pointer points into the state block, so a table is one `SUB` away and a spill is one `STP` | 3.6% fewer instructions at translation time | no (Henge's x28 is the state pointer, and the guest's SP is the host's SP, which is the better trade) | `core/cpu.h`, `core/translate.c` `put_tlb_slot` |
| The software TLB is four 16-byte entries (tag and delta) per page, so the tag and the address come in one load | one load instead of two per access | no (Henge's entry is 32 bytes: read tag, write tag, exec tag, addend) | `core/cpu.h` `HvTlbEntry`, `core/translate.c` `translate_mem` |
| The indirect-branch lookup lives in a stub that the site branches to, in 32 copies, so each copy's indirect branch is predicted from the few sites that share it | a cold start of node took 8% fewer cycles, a warm one 13% | **ported behind a knob**: by default Henge still looks the target up inline at each site (better prediction, more code); `HV_INLINE_IJC=0` branches to one `hv_ijc_site_thunk` for every site | `core/translate.c` `put_ijc_jump`, `host/enter.S` `hv_ijc_site_thunk`, `hv_xjump_thunk` |
| A cross-page direct branch is chained behind a guard whose key is the target's address xor'd with the address space's number | gcc -O2: 8% fewer cycles | yes, with a different key: Henge compares the target page's mapping (`exec_key`) | `core/translate.c` `cross_addend`, `core/cpu.h` `hv_exec_key` |
| The TLB's invalidation touches the entries that may hold the address, not every entry | a boot's 140 thousand invalidations had been most of its work | yes: Henge keeps a log of the slots it filled | `core/mmu.c` `hv_tlb_flush*`, `core/cpu.h` `user_fills` |
| System registers that are plain state are read inline (the kernel reads TCR_EL1 about a million times a CPU in a compile) | part of the translator's cost | yes | `core/translate.c` `translate_sysreg_inline` |
| The code cache is 1 MB segments, hot code from the bottom and cold code from the top, and no padding after a block | 32 bytes of padding after each block made gcc 17-23% slower | yes | `core/translate.c` `chunk_take`, `HV_K1` |
| The branch cache's entries are dropped by the page they belong to, and a page no CPU translated from needs no message | part of the shootdown cost | yes | `core/mmu.c` `hv_tlb_protect_code_page` |
| The guest's memory is mapped by the host's MMU | would cut compute lines by 20-40%, but makes spawning 2-3x slower | Henge's fastmem window does the same job another way, and it measured better on macOS | `core/mmu.c` `fm_*`, `docs/fastmem.md` |

## What crate does that Henge already does

These are the ones a reader of crate's design would expect to find missing in
Henge, and are not:

- Registers in the same numbers as the host's (`core/cpu.h`: the guest's x0..x17,
  x19..x27, x29 and x30 live in the host's registers of the same number).
- Loads and stores that run at the host address with the delta as the register
  offset (`core/translate.c` `translate_mem`: `LDR Wt, [A, U]`, U the addend).
- Blocks that do not cross a page, chained to each other, with the hot part and
  the cold part of a block in different places (`core/translate.c` `put_branch_exit`,
  `chunk_take`).
- A call the host's return stack predicts, and a return that finds its own
  address in a table (`core/translate.c` `put_call`, `put_return`).
- System registers read inline (`core/translate.c` `translate_sysreg_inline`).
- The TLB's invalidation touching only the entries that may hold the address
  (`core/mmu.c` `hv_tlb_flush_va_page`, `user_fills`).
- 16 KB guest pages (`core/cpu.h` `HV_TLB_PAGE_BITS`).

## Ported: the walk cache

`core/mmu.c` keeps the descriptor one level above the pages (level 2 in a
three- or four-level walk: the one whose entries cover 32 MB with 16 KB pages,
the 2 MB one with 4 KB pages, which is crate's level 2) for the regions walked
last. macOS gives the user half 39 bits, so its walk has three levels, and the
first device run of this (with a cache written for four) never used it: the
stats said `walk cache 0/s (0% hit)`.

- Only table descriptors are kept, and the leaf is always read: the permissions
  live there.
- The key names the region exactly: its index, the half it is in, the level's
  shift and the size of the address space.
- The root table it was read under is part of the entry, so a process switch (a
  new TTBR0) cannot hit another address space's descriptor.
- A guest changes a page table by breaking a descriptor and invalidating the
  mappings under it, so a TLBI that reaches a cached region drops it. A TLBI for
  one page finds the entry in its own slot (`walk_cache_drop_va`), so the
  tens of thousands of them a second macOS sends cost one comparison each.

Measured on the Mac (2026-11-15), `tests/test_fastmem` with the fastmem window
off (so every miss is a real walk), the two settings run alternately so a
noisy machine cannot favour one (four rounds; the medians):

| shape | cache off | cache on |
|---|---|---|
| `fm_stream` (every access a new page: 16.7M walks) | 121 ms | 89 ms (**-26%**) |
| `fm_read` | 111 ms | 89 ms (**-20%**) |
| `fm_write` | 237 ms | 229 ms (within the noise) |
| `fm_mid`, `fm_hot` (few walks) | 1.66 / 0.88 ms | 1.62 / 0.88 ms (unchanged) |

On a quiet machine the same runs gave -35% and -33% for the first two.

`HV_WALK_CACHE=0` turns it off. On the phone the number of walks a macOS guest
takes is far smaller (its TLB hits almost everything, and the fastmem window
serves the misses it does take without a walk), so the gain there is smaller
than the table above; what it costs there is one comparison per TLBI.

On the iPad (iPadOS 27.0.1, the log of 2026-11-15 22:00) it works: the stats
line says `walk cache 480K-1.15M/s (83-90% hit)`, so about a million walks a
second are served from the cache instead of reading three descriptors each.
The 14-17% misses are more than the guest's ten thousand invalidations a second
can explain (each one drops one region), so they are mostly two regions landing
in the same slot: the cache holds 256 entries now (10 KB a CPU), four times the
64 it had when that log was taken.

To measure it on the device, put `HV_WALK_CACHE=0` in the app's
`Documents/henge-env.txt` and start the next Mac: the engine reads the knob
when it starts, no rebuild needed.

## The code the blocks carry

The device log says the blocks are 20 host words a guest instruction, of which
5.23 are inline and the rest is the out-of-line part (61% of the words; the
literal pool is 10%). crate's kernel code is 3.6 words. That is what the
device spends its time on: the 1.5 GB code region fills in minutes (five times
in 250 s), every translation is dropped with it, `again: va` climbs from 6% to
94%, and translating takes 5-17% of the time.

Looking at the generated code (a block's cold part, dumped and disassembled)
says where those words are:

| piece | words | one per |
|---|---|---|
| the window check (fastmem) in front of a memory slow path | ~20 | memory access |
| the memory slow path without it (the exact recheck and the refill) | ~12 | memory access |
| the indirect-branch cache lookup | ~21 | indirect branch |
| the chain thunk call | ~8 | cross-page direct branch |
| the exit stub | ~7 | exit |

With `HV_INLINE_IJC=0` the indirect-branch row shrinks to seven words a site
(three of code and the four-word site record) plus one shared stub.

So the biggest piece is the **window check**: twenty words in the cold part of
*every* memory access, and it can only ever serve the accesses inside the
fastmem window (1 GB, verified at run time). On the iPad that window sat over
a region the guest hardly used -- a few thousand fills in a whole run against
338 thousand TLB misses a second -- so the checks were code for nothing.

Measured across two device runs of the same guest (the log of 2026-11-15 with
the check in the code, the log of 2026-11-16 with it left out):

| | check in the code | check left out |
|---|---|---|
| host words a guest instruction | 20.5 | 15.9 |
| the out-of-line part of the code | 61% | 53% |
| the window check's share of the out-of-line part | (3331 sites) | 0% |

So the check was a fifth of the code, and a fifth of the code is a fifth
longer before the 1.5 GB region fills, which is what makes the guest
translate again (the run without it reached its first full flush at 75 s, the
run with it at 40 s -- different sessions, so the times are indicative, the
code sizes are not).

The C side serves the same window without the check (`hv_tlb_refill` fills the
TLB entry from the same map, so a miss on a verified granule still skips the
walk), so the check only saves a helper call. `HV_FASTMEM_JIT=0` leaves it out
of the translated code, and the app's switch (Settings > Performance) now has
it off by default; where the window covers everything (the
`tests/test_fastmem` shapes) the check is worth 3.6x, so the engine's own
default stays on.

The stats now say what fills the cold part, so this is measured rather than
counted by hand:

```
out-of-line words: exits N%, memory N%, syscalls N%, sysregs N%, group copies N%, group stubs N%, window checks N%, branch lookups N% (N K/s of N K/s)
```

The last category is new (2026-11-29): the indirect branches' lookups sit in
the cold part too, and they are nearly half of it, so the older logs' shares
were computed against a smaller denominator than the whole cold part.

On the device (the log of 2026-11-29, iPad16,2 / iPadOS 27.0.1, the window
check left out of the code): exits 13%, memory 40%, branch lookups 48%, and
nothing else. The memory slow path (the exact recheck and the refill, about
15 words a site) is the piece to attack next -- 40% of the cold part, 2.3
words a guest instruction.

That run (build `f5992ff`, the app's defaults: the window check out of the
code, the warm reclaim on, the memory slow path inline): **12.7 host words a
guest instruction** -- inline 40%, out of line 46%, literals 14% -- stable
through eight minutes of a guest at the desktop, against 15.9 in the log of
2026-11-16 (same switch, older build) and 20.5 with the check in the code.
So the two code changes since then (the window check out, and whatever the
merged upstream commits did to the shapes) are worth a fifth of the code. The
walk cache serves 0.4-1.1M walks a second at 85-96% hit, the first full flush
comes at ~58 s (1500 MB of the 1.5 GB region held), and the ones after it at
~139 s, ~98 s and ~57 s as the guest's working set moves.

What the memory slow path is made of (the cold part of one access, dumped and
disassembled):

| piece | words | note |
|---|---|---|
| the exact recheck (the access is in the last 15 bytes of a granule) | 6 | only needed for the accesses near a granule end, and it does save them: the device log has 21K of those a second |
| the refill (the helper call) | 7 | the address in x7, the guest's x30 saved, the thunk, the info in the pool, the resume |
| the join and the failure branches | ~4 | |
| the window check (only when the fastmem window is in use) | 20-36 | left out now: see above |

The recheck is 12% of the cold part (measured on the Mac with
`tests/test_fastmem`: 1364 cold words with it, 1196 without, 30 blocks) and
dropping it is not free: the accesses it saves would go through the C
emulation instead (21K a second on the device), which is about what the
smaller code would win back. So it stays.

That leaves one way to make the slow paths much smaller: **share them**,
the way crate does (its blocks are 3.6 words a guest instruction against
Henge's 12.7 on the device now). The cold part is 46% of the code, and almost
all of it is the same few pieces copied into every block: the recheck, the
refill, the exit stub, the chain call. A shared copy per shape, with the site
passing what differs (the address, the size, where to come back to), would
take the cold part from 5.8 words an instruction to a fraction of that.

The hard part is the registers: a shared stub may only use the host's x6,
x7 and x15 (the guest's own x6, x7 and x15 live in the HvCpu, so those three
are free), and the site has to hand over the address, the size and the
return point while the stub keeps the helper's two arguments (the info
pointer and the address). That is a small ABI of its own, and the return
address and the status have to travel somewhere that is not a guest
register.

### Ported: the shared memory slow path

`HV_INLINE_SLOW=0` moves the whole memory slow path -- the exact recheck,
the light TLB refill and the helper call -- into one copy in the host
(`hv_slow_thunk`), and leaves each access a site of eight words:

```
mov   x6, <the address>       only when the branch into the cold part
                              did not already land with it in x6
str   x30, [x28, #0xf0]       the guest's x30 (the BLR below writes it)
adr   x15, <the HvHelperInfo in the block's pool>
ldr   x7, [x28, #the slow thunk>
blr   x7
b     join                    the helper did the access
b     continue                the recheck passed: the access runs again, inline
b     redo                    the TLB was refilled: the access runs again, from its start
```

The stub uses x6, x7 and x15 only. The info and the refill flags travel in
the CPU's spill area (`CPU_SPILL3`, `CPU_SPILL2`), which a slow path does not
use once its registers are back. It computes the TLB entry's address itself
(table-major layout: `x28 + (slot + table << 14) * 32`) and its recheck is
exact, and touches no flag: `(addr - tag + bytes - 1 - 15) >> 14` in the page's
high bits, with the guest's NZCV read once and never written. It comes back by
branching to one of the site's three `b`s, all of them linked from the cold part
to the hot one, so the block that runs the access again is the block the guest
is in.

**AArch64's BLR writes the return address to X30 and nothing else** -- it does
not push on the stack (that is ARM32's `bl`), and the stack *is* the guest's:
`host/enter.S` runs blocks with SP the guest's SP and keeps the host's in the
HvCpu. So a stub that comes back by `br` leaves the guest's SP exactly as it
was; the first cut popped a return address that had never been pushed and moved
the guest's SP by 16 bytes a slow path, which the memory tests caught
(`tests/test_mem.c`, `pairs`, `simd_mem` and `epilogue`: an SP 16 or 32 bytes
too high, and the registers read from it wrong).

Conditions: `HV_INLINE_SLOW=0`, the table-major TLB (the default), the recheck
on, `HV_K_TEST3` off. A site whose fastmem window check sits in front of the
refill keeps the inline path -- the check has no room in the shared site -- so
with the window check in the code only some sites are shared.

Measured on the Mac (`tests/test_bench`, the same four shapes, translated host
words):

| the window check in the code | the branch lookup | inline | shared |
|---|---|---|---|
| yes | inline | 965 | 953 |
| no | inline | 877 | **833** |
| yes | shared | 845 | 833 |
| no | shared | 757 | **713** |

So the shared slow path takes 5% off the code (44 words of 877, one per access)
and 6% with the branch lookup shared too, and the device is where it decides
whether that is worth a branch and a call the CPU predicts less well: the app
has the switch (Settings > Performance > "One shared memory slow path
(experimental)", off by default) so it can be A/B'd without a file on disk.

What to expect on the device, from the log of 2026-11-29 (the inline path, the
window check left out): the memory slow path is 40% of the cold part, 2.3
words a guest instruction, at about fifteen words a site -- so sharing it
takes the cold part's memory share to a fifth and the whole block to about
11.8 words an instruction (12.7 today), and the cold part from 46% to 41%.
The same guest, the same day, the switch on: compare the two
`code words` lines, the `out-of-line words` shares, the time between the full
flushes, and the `again: va` trend (which says whether the smaller code is
enough to translate less often).

**It measured nothing.** The run of 2026-11-29 with the switch on (the app's
`HV_INLINE_SLOW=0`, printed by the app at boot and again before the Mac
started -- the same mechanism that takes `HV_FASTMEM_JIT=0`, whose window
checks are 0% in both runs) has the same code size as the run with it off:
12.7 host words a guest instruction, the same 40/46/14% split, and the same
cold-part shares sample by sample (exits 13%, memory 40%, branch lookups
47-48% at 10 s, and the same numbers at every later sample). The cold words a
translated instruction are 5.84 against 5.78, where the Mac's benchmark has
the memory category a third smaller. So the knob is set and the stub is in the
build, and the sites are not shared.

The reason is the recheck, not the knob. The shared stub asks for
`HV_K_RECHECK`, and the device's "Smaller JIT blocks" switch (the
`smallerBlocksKey` one) turns that off: the recheck is the piece the sharing
pays for, so with it off there is nothing to share. The stats' pieces line
says so: a memory slow path is 7.5 words a site on the device, where the
inline site with the exact recheck would be about fourteen and the shared one
eight. Without the recheck the inline site is already six to eight words, so
sharing it can buy nothing.

Which makes the right comparison three-way, and the bench shows it exactly
(`tests/test_bench`, translated host words):

| | recheck off | recheck on, inline | recheck on, shared |
|---|---|---|---|
| the whole block | 809 | 877 | **833** |

So the exact recheck costs 68 words of code inline and 24 with the shared
stub: the shared stub takes most of the recheck's cost away. The way to use it
is the recheck on *and* the shared stub on: a block 5% smaller than the
recheck-on inline one, with the accesses in a granule's last 15 bytes running
inline (about 21K of them a second on the device, against the helper
otherwise).

**The writeback forms do not share.** `4fb493b` also gave the sites with no
refill flags to the stub (`stp`/`ldp ... [sp,#-N]!` and the rest, whose base
register the block updates after the access, on the theory that the stub's
exact recheck could hand them back to the block as the inline recheck did --
that would have covered most of macOS's accesses and taken another ~20 words
a block). `tests/test_mem` passes every mode with it. On the iPad the macOS
guest dies before initproc starts: `undefined: pc ... insn e7ffdeff`, a pool
word reached as code. The stub takes the TLB table, the read/write tag and
the access's size from `hv_tlb_refill`'s flags, and zero there means "no
refill", not "a 1-byte EL0 read": it rechecked those sites as one byte at EL0,
so a 16-byte store in a page's last bytes ran inline across the page with the
old page's addend, and a store to a read-only page skipped its fault. macOS
then panicked at launchd with `CS_KILLED ...
CODESIGNING_EXIT_REASON_INVALID_PAGE`: code pages had been written. Nothing
local reproduces it -- test_mem, test_bench and test-engine all pass, in all
four modes, in every knob combination -- so the condition is back to `refill`
only (a site the stub can refill), and the writeback-handling half of
`hv_slow_thunk` stays unexercised by real guests. Giving the site a separate
set of recheck flags (and a bit that says "do not refill") is what would make
the others shareable. `tests/test_mem`'s writeback-only program checks that
they emit no shared sites (and a plain one still does), so the policy cannot
regress silently.

## The shared region and the branch cache's salt

The branch cache's salt is per address space, so its entries for the shared
region (the dyld shared cache, mapped into every process at the same place) are
thrown away on every process switch and made again: 172K of the 180K light
fills a second are there, and 9500 process switches a second retire the salts.
One salt for the whole region would serve them all -- but only if the guest
maps the region the same way in every process, or a cached target would be
another process's code.

**It does not.** The pages of the region are watched as they are filled, and
the stats say how often two address spaces mapped the same page to the same
physical page, and how often to another one (the device log of 2026-11-16):

```
shared region mapped by two address spaces: same physical page 51130/s, another one 7710/s (of 155188/s fills)
```

So 13% of the cross-process observations of a shared-region page found a
different physical page, and the idea is off the table: a stable salt would
hand one process another's code. (The measurement is at the TLB's 16 KB
granule, so it also catches the granules that straddle the end of the shared
cache; that is enough to say no.)

What the region can use is what it already uses: the block cache and the front
cache in front of it are keyed by the address and the physical page, so they
follow the mapping wherever it goes.

## What the device log says (iPad16,2, iPadOS 27.0.1, 2026-11-15)

A run on the iPad (the app's own `--stats` dump) is worth more than any
microbenchmark, because it says what the guest actually does:

- **The code is 19.8-26.7 host words a guest instruction** (5.23 of them
  inline; the rest is the cold part of the blocks: the slow paths, the literal
  pool, the unpatched exits). crate's kernel code is 3.6. The 1.5 GB JIT region
  fills in minutes, five times in the run, and every translation is dropped with
  it, so the guest walks its way back through everything it runs. Translating
  takes 5-17% of the time. **This, not the walk, is what the device spends its
  time on.** (The `again: va` number is a hash hit, not a retranslation: the
  bits are hashed, so a fresh address hits a set bit too. The stats print the
  floor under it now -- the share of the bits that are set -- so the device's
  88% is read as what it is.)
  Per instruction, the inline words are: copy 40% x 1.0, pcrel 5% x 1.0,
  branch 17% x 7.2, branch-reg 3% x 12.1, memory 32% x 9.9, pac 3% x 0.5.
  So the two big ones are a memory access (9.9 words) and a branch (7.2) --
  both places where crate's blocks are much thinner, and where crate's
  "the fast paths can be turned off" switch is the tool to measure with.
- **The TLB misses are mostly the kernel's**: `tlb misses K/s: el0 empty 34,
  el0 conflict 9, el1 empty 170, el1 conflict 23`. Every miss is a walk, so
  there are about 236 thousand walks a second, 193 thousand of them in the
  kernel's half, whose root table does not move: exactly what the walk cache
  is for.
- **The walk cache needs the level, not the address size**: macOS gives the
  user half 39 bits, so its walk has three levels (1, 2, 3) and not four, and
  a cache written for four levels never engages (the device log's first run
  said `walk cache 0/s (0% hit)`). The leaf is level 3 either way, so the level
  to keep is level 2 in both.
- **The slow memory path is mostly MMIO** (`slow mem causes K/s: mmio 164,
  tlb miss 50, page end 22`): the guest talks to the devices 164 thousand times
  a second, and a device access cannot be cached in the TLB (it has to run the
  device's callback), so it is a walk and a helper call each time.
- **Nine thousand process switches a second**, each saving and restoring the
  TLB entries of the address space (`process switches: 9428/s saved, 8987/s
  restored`), and 1021 stashes in use with room for 256 per CPU.
- The branch cache is healthy: its misses are 9K/s (RET 4K/s, BR/BLR 5K/s)
  against 238K fills a second, and 83% of the dispatcher entries are a chain
  fill.
- **The warm reclaim works**: 39707 hot blocks put back right after the first
  full flush in the log of 2026-11-29, and about 64000 after each later one
  (the ring is 65536 deep now; the log of 2026-11-17, with the thousand-block
  ring, put back 1020). A minute and a half and 2.5 MB of the guest's history.

## What is left, and what it would cost

Ranked by what crate measured, against what it would take here.

1. **The walk cache** — done.
2. **The indirect-branch lookup out of the hot part.** Henge looks the target
   up inline at each site (about twenty host words), crate branches to a shared
   stub in 32 copies. The gain is code size (Henge is at 16.9 host words a
   guest instruction; crate is at 3.6 words): crate's 32 copies keep branch
   prediction local, Henge's first cut has one shared stub for every site, so
   this is a size-for-speed trade rather than a free win. Both ends are now in
   the tree: `HV_INLINE_IJC=0` replaces each site's copy with seven words
   (three of code and a four-word site record) and a branch to
   `hv_ijc_site_thunk`, while the default keeps the inline lookup; the same
   trade exists between the inline lookup and `hv_xjump_thunk` for cross-page
   branches (`HV_INLINE_XJUMP=0`). Neither has been A/B'd on a device yet, so
   the default stays what the measurements so far were taken with. The engine
   benchmark's first numbers for `HV_INLINE_IJC=0`: 845 translated host words
   against 965 (12% fewer; 22% on the `BR` loop), with that loop 7-10% slower
   through the JIT and the shapes without indirect branches moving by a few
   percent either way (the runner's noise). A device run decides the default;
   crate's 32 copies, which keep each copy's indirect branch predicted from few
   sites, are the next step if one shared stub turns out to cost too much.
3. **The guest's addresses computed at run time, the block keyed by the physical
   page.** The biggest single win for a guest that runs many processes (a
   browser), and the most invasive: every PC-relative value (ADR, ADRP, literal
   addresses, link values, branch targets, the PC an exit records) becomes an
   offset from the page's base, and the dispatcher and the jump cache set that
   base on the way in. `stats.retrans_va` says how much is lost today.
4. **A call that does not end the block.** Every guest call costs a dispatcher
   round trip; crate translates the code after the call with the call, and a
   return jumps into it. Henge's return table already predicts the return, so
   what is left is the dispatcher round trip.
5. **The TLB's entries 16 bytes wide, the load and the store in separate tables,
   and a table one `SUB` away.** One load instead of two per access, and two
   instructions instead of three to find the entry. It costs memory (the tables
   double) and touches the fill, the flush, the stash (the per-address-space
   copies) and the fast path.
6. **The guard key of a cross-page chain as the branch cache's tag** (crate's
   `pc ^ context number`) instead of Henge's `exec_key`. Henge's key says
   "the mapping is what it was", crate's says "the branch cache would still
   find the block"; the second is the tighter predicate, and it needs the
   branch cache's salts to change exactly when its entries do.

## What cannot be ported

crate's translator rests on two designs Henge does not share:

- **The host's stack pointer points into the state block.** Every field is then
  an immediate offset from SP, and a table can sit right below it, so the
  index is one instruction. Henge's SP is the guest's SP (which saves the
  translator a spill of SP on every access) and x28 is the state pointer, so
  the tables cannot be one `SUB` away. Moving the state block under SP would
  undo the guest-SP-as-host-SP choice.
- **The Rust ownership of the translation buffers** (a `Spare` that is taken and
  given back, which was a fifth of the time translation took). Henge's
  thread-local `Emit` is the same idea in C.

Neither is worth the churn: Henge's translator already has the shape crate's
has, and the parts that differ are the parts crate's design made possible
rather than the parts that made it fast.
