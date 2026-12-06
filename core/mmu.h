#ifndef HENGEVM_MMU_H
#define HENGEVM_MMU_H

#include <stdint.h>
#include <stdio.h>

#include "cpu.h"

struct HvRam;
struct HvMachine;

typedef enum { HV_ACC_READ = 0, HV_ACC_WRITE = 1, HV_ACC_EXEC = 2 } HvAccess;

/* Result of a stage 1 translation for the EL1&0 regime. */
typedef struct HvWalk {
    uint64_t pa;
    uint32_t fsc;        /* 0 on success, otherwise the abort's fault status code */
    int s1ptw;           /* the fault happened reading a table */
    uint64_t block_size; /* size of the mapping that was found */
    uint8_t r, w, x;     /* permissions at the EL that was asked about */
    uint8_t attr;        /* MAIR attribute byte */
} HvWalk;

/* Fault status codes (ESR ISS DFSC/IFSC). */
#define HV_FSC_ADDR_SIZE(l)   (0x00 + (l))
#define HV_FSC_TRANSLATION(l) (0x04 + (l))
#define HV_FSC_ACCESS(l)      (0x08 + (l))
#define HV_FSC_PERMISSION(l)  (0x0c + (l))
#define HV_FSC_EXTERNAL       0x10
#define HV_FSC_ALIGNMENT      0x21

/* el is the EL whose permissions apply (0 for LDTR/STTR at EL1). */
void hv_mmu_walk(HvCpu *cpu, uint64_t va, HvAccess acc, int el, HvWalk *out);

void hv_tlb_flush(HvCpu *cpu);
void hv_tlb_flush_va(HvCpu *cpu, uint64_t va);
void hv_tlb_flush_user(HvCpu *cpu);
void hv_kva_hist_dump(FILE *f); /* HV_KVA_HIST, see mmu.c */
/* A big range of kernel VAs: its kernel entries and cached branch targets, not every process's entries. */
void hv_tlb_flush_kernel_range(HvCpu *cpu, uint64_t va, uint64_t len);
void hv_tlb_flush_user_range(HvCpu *cpu, uint64_t va, uint64_t len);
void hv_tlb_switch_user(HvCpu *cpu, uint64_t old_ttbr0, uint64_t new_ttbr0); /* a process switch */
void hv_tlb_stash_drop(HvCpu *cpu, int asid); /* asid -1: all */
int hv_stash_live(struct HvMachine *m); /* stashes holding an address space (the working set) */
/* Empty the indirect-branch cache for all user (0) or for kernel (1) VAs. */
void hv_ijc_reset(HvCpu *cpu, int kernel);
/* The indirect-branch cache slot of a tag (VA ^ salt); translated code computes the same. */
/* The cache is two-way: a tag's set is two entries, this one (way 0, the one
   filled last) and the next. */
static inline uint32_t hv_ijc_index(uint64_t tag) {
    return (uint32_t)(((tag ^ tag >> 16 ^ tag >> 46) >> 2) & ((1u << (HV_IJC_BITS - 1)) - 1)) << 1;
}
static inline uint32_t hv_ijc_key(uint64_t va, uint64_t salt) {
    return (uint32_t)(((va >> 14) * 0x9e3779b97f4a7c15ull ^ (salt >> 48) * 0xc2b2ae3d27d4eb4full) >> 44);
}
/* Forget one address space's cached user targets. */
void hv_ijc_drop_asid(HvCpu *cpu, uint16_t asid);
/* TTBR0 changed: use the new address space's user entries. */
void hv_ijc_switch(HvCpu *cpu);
void hv_tlb_flush_va_asid(HvCpu *cpu, uint64_t va, int asid); /* asid -1: every address space */
void hv_tlb_flush_va_page(HvCpu *cpu, uint64_t va, int asid);
int hv_tlb_check_all(HvCpu *cpu); /* one page: stashes lose only its entries */
void hv_ijc_drop_va(HvCpu *cpu, uint64_t va, int asid);
/* Translated code's TLB miss: walk and fill without the full helper (see mmu.c). */
int hv_tlb_refill(HvCpu *cpu, uint64_t va, uint32_t flags);
struct HvBlock;
void hv_ijc_fill(HvCpu *cpu, struct HvBlock *b);
int hv_ijc_fill_checked(HvCpu *cpu, struct HvBlock *b); /* only if the TLB still maps it (0: not cached) */
void *hv_ijc_resolve(HvCpu *cpu, uint64_t va, uint32_t flags);
/* Another CPU's TLBI of one page: drop target's entries for it from here. 1 if
   that is enough (no page walk of target's raced it), 0 if target must do it
   itself and be waited for. Its branch cache is still target's own business. */
/* asid -1: all. 1: done; 0: raced the target's own page walk or cache fill
   (try again); -1: the target has to do it itself. */
int hv_tlbi_drop_remote_va(HvCpu *target, uint64_t va, int asid);       /* just the cached branch targets in the page */
/* The same for npages pages from va in one go (big range TLBIs; HV_RANGE_DROP sets how big). */
int hv_tlbi_drop_remote_range(HvCpu *target, uint64_t va, uint64_t npages, int asid);
void hv_ijc_drop_range(HvCpu *cpu, uint64_t va, uint64_t len, int asid);
void hv_ucode_add(HvCpu *cpu, uint64_t va); /* a user target was cached in this page (current address space) */
void hv_tlb_protect_code(HvCpu *cpu, const uint8_t *host_page);
void hv_tlb_protect_code_page(HvCpu *cpu, struct HvRam *ram, uint64_t pg); /* the same, through the page's write hints */

/* Translates for a C access of `len` bytes that stays inside one 16 KB page,
   filling the TLB when the page is ordinary RAM. Returns 0 and sets *pa, or the
   fault status code. */
uint32_t hv_mmu_access(HvCpu *cpu, uint64_t va, HvAccess acc, int el, uint64_t *pa);

/* For the dispatcher: host pointer to the guest instructions at va and how many
   can be read before the page ends. On a fault, the instruction abort is taken
   and NULL is returned. */
const uint32_t *hv_mmu_fetch(HvCpu *cpu, uint64_t va, uint64_t *pa, uint32_t *avail);

/* ---- HV_FASTMEM: the linear-RAM fast path on TLB misses ----
   When the guest's RAM is mapped linearly over a range of guest addresses, the
   host address of an access in that range is `va + addend`. The window is
   discovered at run time (see mmu.c) from real TLB fills, and a per-granule
   map says which pages have been verified as safe to serve from it.

   The fast path lives AFTER the software TLB has missed, in the out-of-line
   part of each translated block: on a miss the emitted cold code checks the
   map and, if the granule is verified, computes host = addr + addend and
   jumps straight to the memory instruction. Only when that fails does it
   call hv_tlb_refill (which tries the same map in C) or the helper. A guest
   that hits its TLB -- almost every access in a real macOS guest -- never
   executes any of it.

   Loads AND stores are served that way. What makes a store safe is the map:
   one byte per 16 KB granule of the window, per privilege level, saying what
   may be done with that granule (HV_FASTMEM_NONE / _LOAD / _STORE). A granule
   is verified only after a real page walk of it, so a page that is not mapped
   yet is never fast, and a store needs the granule to be writable, so a
   read-only page, a device page or a page that has become code keeps the
   software TLB -- and with it the write tag that makes the store trap.

   There is one map per privilege level, because the same guest address can be
   mapped differently for EL0 and EL1, and an EL0 block must never reach a
   window that holds kernel memory. */
#define HV_FASTMEM_SHIFT 30                          /* the window is 2^30 = 1 GB */
#define HV_FASTMEM_EL0   0                          /* the window for the accesses an EL0 block makes */
#define HV_FASTMEM_EL1   1                          /* the window for the accesses an EL1 block makes */
/* The window's first granule when there is none: kept for a CPU that has not
   been given a window yet (nothing reads it on the fast path any more). */
#define HV_FASTMEM_OFF_G14 (1ull << 40)
/* One byte per 16 KB granule of the 1 GB window. The low two bits are the
   state, the rest is the counter of the misses the granule took (the fast
   path is for the granules the software TLB keeps missing). */
#define HV_FASTMEM_MAP_BYTES (1u << (HV_FASTMEM_SHIFT - HV_TLB_PAGE_BITS)) /* 65536 */
#define HV_FASTMEM_NONE   0   /* the fast path may not be used here */
#define HV_FASTMEM_LOAD   1   /* a load may use it */
#define HV_FASTMEM_STORE  2   /* a load and a store may use it */
#define HV_FASTMEM_STATE_MASK 3u
/* How many real walks a granule must take before later misses are served from
   the map: a few genuine page-table walks are the proof that the mapping is
   linear and the permissions are what the map says. */
#define HV_FASTMEM_MISSES 4
typedef struct HvFastmemWin {
    uint64_t base[2];    /* [0] EL0, [1] EL1: the window's base VA (1 GB-aligned), 0 = none */
    int64_t  addend[2];  /* host = va + addend[el] for every va in the window */
    uint64_t hits;       /* unused: the trace counters live in HvCpu */
    uint64_t misses;     /* unused: the trace counters live in HvCpu */
} HvFastmemWin;

extern HvFastmemWin hv_fastmem_win;
extern uint64_t hv_fastmem_sites;       /* hot-path checks emitted (always 0 now) */
extern uint64_t hv_fastmem_cold_sites;  /* out-of-line checks emitted for TLB misses */
extern uint64_t hv_slow_shared_sites;   /* memory sites emitted through hv_slow_thunk (tests) */
/* 1 iff the fastmem gate is on (default). Also emits the one-line go/no-go log
   when a decision is pending (translation runs with the guest SIMD saved, so
   stdio is safe here). */
int hv_fastmem_gate(void);
/* 1 while new blocks should still contain the runtime window check: while the
   probe is running or a window is enabled, 0 after a NO-GO decision, and 0
   with HV_FASTMEM_JIT=0 (the C side still serves the window; only the
   translator's out-of-line check, twenty words in every access, is left
   out). */
int hv_fastmem_emit(void);
int hv_fastmem_trace(void);        /* 1 iff HV_FASTMEM_TRACE is set (count hits) */
void hv_fastmem_report(FILE *f);   /* the single go/no-go decision line */
void hv_fastmem_reset(void);       /* cold-boot reset: clear the immutable window for a new machine */
void hv_fastmem_attach(HvCpu *cpu); /* a CPU joins the machine: give it the window that is published */
/* The window's map state for a guest address (for the tests): 0 = the fast path
   may not be used there, 1 = a load may, 2 = a load and a store may. */
uint8_t hv_fastmem_map_state(int el, uint64_t va);
/* Clear the map's granules (keep the window): the benchmark uses it so every
   shape starts from the same state, and a machine reset uses it too. */
void hv_fastmem_map_reset(void);

#endif
