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

/* ---- HV_FASTMEM: experimental linear-RAM fast path (DEFAULT ON) ----
   Enabled unless HV_FASTMEM=0; the runtime probe still decides go/no-go from
   real TLB fills and disables the window fail-closed on any doubt.
   Translated plain scalar load/stores whose guest VA lies
   in a runtime-validated, 1 GB-aligned, linearly mapped RAM window compute the
   host address as `va + addend` directly, skipping the inline software-TLB tag
   compare. The window is published here and read by JIT code at runtime, so a
   single store of `active = 0` (fail-closed) makes every already-emitted fast
   path fall back to the original TLB path without invalidating any JIT code.

   Offsets 0/8/16/24 below are the byte offsets the JIT's LDR uses (LDR_X scales
   by 8). Keep the first four fields in this order. */
#define HV_FASTMEM_SHIFT 30 /* window is 2^30 = 1 GB; the JIT range-checks with a shift */
typedef struct HvFastmemWin {
    uint64_t active;   /* 0 = gate closed / invalidated; 1 = fast path allowed */
    uint64_t base;     /* guest VA base of the linear window (1 GB-aligned) */
    int64_t  addend;   /* host = va + addend for every va in [base, base+2^SHIFT) */
    uint64_t hits;     /* HV_FASTMEM_TRACE: JIT fast-path hits (for verification) */
    uint64_t misses;   /* HV_FASTMEM_TRACE: window checks that fell back to the software TLB */
} HvFastmemWin;

extern HvFastmemWin hv_fastmem_win;
extern uint64_t hv_fastmem_sites;  /* fastmem checks emitted by the translator */
/* 1 iff the fastmem gate is on (default). Also emits the one-line go/no-go log
   when a decision is pending (translation runs with the guest SIMD saved, so
   stdio is safe here). */
int hv_fastmem_gate(void);
/* 1 while new blocks should still contain the runtime window check: while the
   probe is running or a window is enabled, 0 after a NO-GO decision. */
int hv_fastmem_emit(void);
int hv_fastmem_trace(void);        /* 1 iff HV_FASTMEM_TRACE is set (count hits) */
void hv_fastmem_report(FILE *f);   /* the single go/no-go decision line */
void hv_fastmem_reset(void);       /* cold-boot reset: clear the immutable window for a new machine */

#endif
