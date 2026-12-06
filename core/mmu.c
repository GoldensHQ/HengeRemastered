#include "mmu.h"

#include <mach/mach_time.h>
#include <stdlib.h>
#include <string.h>

#include "exception.h"
#include "machine.h"

/* VMSAv8-64 stage 1 translation for the EL1&0 regime, 4 KB, 16 KB and 64 KB
   granules, 48-bit VA and PA. There is no stage 2: HengeVM is the hypervisor. */

#define PAGE_MASK ((1ull << HV_TLB_PAGE_BITS) - 1)
#define OA_MASK 0x0000ffffffffffffull

/* HV_FASTMEM is implemented below (near hv_kva_hist_dump). The flush functions
   defined earlier have to tell it that the guest may have changed a mapping. */
static void fm_invalidate_all(int user_wide);
static void fm_invalidate_range(uint64_t va, uint64_t len);
static const char *fm_reason(int r);
static void fm_code_page(HvRam *ram, uint64_t pg);
static void fm_set_active(int el, int on);
/* HV_FASTMEM: with the gate off, the C-side hooks in the hot refill/flush
   paths are not entered at all -- one predicted-not-taken branch instead of
   a call that would immediately return. That keeps the OFF path as close to
   a build without fastmem as it can be. */
static int fm_hooks_on;
#define FM_HOOK(call) do { if (fm_hooks_on) (call); } while (0)
static HvRam *ram_of_host(HvMachine *m, const uint8_t *host);

static int granule_bits(uint32_t tg, int ttbr1) {
    if (ttbr1) return tg == 1 ? 14 : tg == 3 ? 16 : 12; /* TG1: 01 16K, 10 4K, 11 64K */
    return tg == 2 ? 14 : tg == 1 ? 16 : 12;            /* TG0: 00 4K, 01 64K, 10 16K */
}

/* This file is built with -mgeneral-regs-only, and the walk and the TLB fill
   call nothing in libc: hv_tlb_refill runs them from translated code without
   saving the guest's SIMD registers, which libc's memory routines would use. */
static HvRam *ram_of(HvMachine *m, uint64_t pa) {
    for (int i = 0; i < m->nram; i++)
        if (pa - m->ram[i].pa < m->ram[i].size) return &m->ram[i];
    return NULL;
}

/* A descriptor: RAM, 8 bytes, aligned. Device memory as a page table is not supported. */
static int read_desc(HvMachine *m, uint64_t pa, uint64_t *out) {
    HvRam *r = ram_of(m, pa);
    if (!r || pa + 8 - r->pa > r->size) return -1;
    *out = __atomic_load_n((const uint64_t *)(const void *)(r->host + (pa - r->pa)), __ATOMIC_RELAXED);
    return 0;
}

/* ---- the walk cache ----
   crate's trick, brought over: the descriptor one level above the pages is kept
   for the regions walked last, so a walk reads one descriptor instead of four
   (crate: the refills were 15% of a compile's time, mostly the walks).

   Only a four-level walk is cached (the usual 48-bit VA with 4 KB or 16 KB
   pages), and only the level above the leaf: with 16 KB pages that is the one
   whose entries cover 32 MB, with 4 KB pages the 2 MB one (crate's level 2).
   Only table descriptors are kept, and the leaf is always read: the
   permissions live there.

   A guest changes a page table by breaking a descriptor and invalidating the
   mappings under it, so a TLBI that reaches a cached region drops it. The root
   table it was read under is part of the entry, so a process switch (a new
   TTBR0) cannot hit another address space's descriptor. */
#define WALK_CACHE_LEVEL 2

static void walk_cache_clear(HvCpu *cpu) {
    for (int i = 0; i < HV_WALK_CACHE; i++) cpu->walk_cache[i].key = 0;
    cpu->walk_shift = 0;
}

/* Where a region's descriptor goes. The same function at both ends, so a TLBI can find the entry
   that may cover its address without looking at the others. */
static inline uint32_t walk_slot(uint64_t region_index, int hi) {
    return (uint32_t)((region_index ^ (region_index >> 5) ^ (uint64_t)hi) & (HV_WALK_CACHE - 1));
}

/* Drop the descriptor of the region a TLBI names: the entry that can cover it is the one in its
   slot. half: 0 user, 1 kernel, -1 both. */
static void walk_cache_drop_va(HvCpu *cpu, uint64_t va, int half) {
    uint32_t shift = cpu->walk_shift;
    if (!shift) return;
    int hi = (int)((va >> 55) & 1);
    uint64_t region_index = (va & 0x00ffffffffffffffull) >> shift;
    HvWalkCache *wc = &cpu->walk_cache[walk_slot(region_index, hi)];
    if (!wc->key) return;
    if (half >= 0 && (int)((wc->key >> 28) & 1) != half) return;
    if (((wc->key >> 1) & 0x7ffffff) != region_index) return; /* another region took the slot */
    wc->key = 0;
}

/* Drop the cached descriptors whose region the guest may have changed. half: 0 user, 1 kernel, -1 both. */
static void walk_cache_drop(HvCpu *cpu, uint64_t va, uint64_t len, int half) {
    uint64_t lo = va & 0x00ffffffffffffffull, hi = lo + len;
    for (int i = 0; i < HV_WALK_CACHE; i++) {
        HvWalkCache *wc = &cpu->walk_cache[i];
        if (!wc->key) continue;
        if (half >= 0 && (int)((wc->key >> 28) & 1) != half) continue;
        uint64_t shift = (wc->key >> 29) & 0xff;
        if (lo < wc->region + (1ull << shift) && hi > wc->region) wc->key = 0;
    }
}

static void walk_cache_drop_half(HvCpu *cpu, int half) {
    for (int i = 0; i < HV_WALK_CACHE; i++) {
        HvWalkCache *wc = &cpu->walk_cache[i];
        if (wc->key && (int)((wc->key >> 28) & 1) == half) wc->key = 0;
    }
}

void hv_mmu_walk(HvCpu *cpu, uint64_t va, HvAccess acc, int el, HvWalk *out) {
    *out = (HvWalk){0};
    uint64_t sctlr = cpu->sctlr_el1;
    if (!(sctlr & 1)) {
        /* MMU off: flat, everything allowed. Data is Device-nGnRnE, fetches Normal. */
        out->pa = va;
        out->r = out->w = out->x = 1;
        out->block_size = 1ull << 30;
        out->attr = acc == HV_ACC_EXEC ? 0xff : 0x00;
        return;
    }

    uint64_t tcr = cpu->tcr_el1;
    int hi = (va >> 55) & 1;
    int tbi = hi ? (tcr >> 38) & 1 : (tcr >> 37) & 1;
    int tbid = hi ? (tcr >> 52) & 1 : (tcr >> 51) & 1;
    if (acc == HV_ACC_EXEC && tbid) tbi = 0;
    uint32_t tsz = hi ? (tcr >> 16) & 63 : tcr & 63;
    int epd = hi ? (tcr >> 23) & 1 : (tcr >> 7) & 1;
    int hpd = hi ? (tcr >> 42) & 1 : (tcr >> 41) & 1;
    int g = granule_bits(hi ? (tcr >> 30) & 3 : (tcr >> 14) & 3, hi);
    if (tsz < 16) tsz = 16;
    if (tsz > 39) tsz = 39;
    int inputsize = 64 - (int)tsz;

    /* Bits above the input size must all match bit 55 (or bit 63 without TBI). */
    int top = tbi ? 55 : 63;
    uint64_t mask = (top - inputsize + 1 >= 64 ? ~0ull : ((1ull << (top - inputsize + 1)) - 1)) << inputsize;
    if ((va & mask) != (hi ? mask : 0) || epd) {
        out->fsc = HV_FSC_TRANSLATION(0);
        return;
    }

    int stride = g - 3;
    int levels = (inputsize - g + stride - 1) / stride;
    int level = 4 - levels;
    uint64_t base = (hi ? cpu->ttbr1_el1 : cpu->ttbr0_el1) & OA_MASK & ~1ull;
    int ap_table = 0, pxn_table = 0, uxn_table = 0;

    /* The walk cache (see above). Three levels (a 39-bit address space, which is
       what macOS uses) or four (48-bit): the leaf is always level 3, so the
       level to keep is level 2 in both. */
    int use_cache = hv_knob[HV_K_WALKCACHE] && (levels == 3 || levels == 4);
    uint64_t wc_key = 0, wc_root = 0, wc_region = 0;
    uint32_t wc_slot = 0;
    if (use_cache) {
        int cshift = g + stride * (3 - WALK_CACHE_LEVEL);
        /* The region the descriptor belongs to: the whole index at that level, not the bits of it
           that fit the table, or two regions in different tables would share a key. */
        uint64_t region_index = (va & 0x00ffffffffffffffull) >> cshift;
        wc_root = base;
        wc_region = (va & 0x00ffffffffffffffull) & ~((1ull << cshift) - 1);
        /* The key names the region exactly: its index, the half it is in, the level's shift (the
           granule) and the size of the address space (tsz: a different one walks a different way
           down to the same index). */
        wc_key = 1ull | ((region_index & 0x7ffffff) << 1) | ((uint64_t)hi << 28) |
                 ((uint64_t)(cshift & 0xff) << 29) | ((uint64_t)(tsz & 63) << 37);
        wc_slot = walk_slot(region_index, hi);
        cpu->walk_shift = (uint32_t)cshift;
        HvWalkCache *wc = &cpu->walk_cache[wc_slot];
        if (wc->key == wc_key && wc->root == wc_root) {
            /* The cached descriptor points at the table of pages: start there. */
            if (cpu->m && cpu->m->stats_interval) cpu->m->stats.walk_cache_hits++;
            base = wc->desc & OA_MASK & ~((1ull << g) - 1);
            ap_table = wc->attrs & 3;
            pxn_table = (wc->attrs >> 2) & 1;
            uxn_table = (wc->attrs >> 3) & 1;
            level = WALK_CACHE_LEVEL + 1; /* the leaf */
        } else if (cpu->m && cpu->m->stats_interval) {
            cpu->m->stats.walk_cache_misses++;
        }
    }

    for (;; level++) {
        int shift = g + stride * (3 - level);
        int idx_bits = level == 4 - levels ? inputsize - shift : stride;
        uint64_t idx = (va >> shift) & ((1ull << idx_bits) - 1);
        uint64_t desc;
        if (read_desc(cpu->m, base + idx * 8, &desc) != 0) {
            out->fsc = 0x14 + level; /* synchronous external abort on a table walk */
            out->s1ptw = 1;
            return;
        }
        if (!(desc & 1)) {
            out->fsc = HV_FSC_TRANSLATION(level);
            return;
        }
        if (level < 3 && (desc & 2)) { /* table */
            uint64_t nbase = desc & OA_MASK & ~((1ull << g) - 1);
            uint64_t nap = ap_table, npx = pxn_table, nux = uxn_table;
            if (!hpd) {
                npx |= (desc >> 59) & 1;
                nux |= (desc >> 60) & 1;
                nap |= (desc >> 61) & 3;
            }
            if (use_cache && level == WALK_CACHE_LEVEL) {
                /* Remember it for the next walk in this region. */
                HvWalkCache *wc = &cpu->walk_cache[wc_slot];
                wc->key = wc_key;
                wc->region = wc_region;
                wc->root = wc_root;
                wc->desc = desc;
                wc->attrs = (nap & 3) | ((npx & 1) << 2) | ((nux & 1) << 3);
            }
            base = nbase;
            ap_table = nap;
            pxn_table = npx;
            uxn_table = nux;
            continue;
        }
        if (level == 3 && !(desc & 2)) {
            out->fsc = HV_FSC_TRANSLATION(level);
            return;
        }
        if (level < 3) { /* block: 4K at levels 1-2, 16K and 64K at level 2 */
            if (level == 0 || (g != 12 && level == 1)) {
                out->fsc = HV_FSC_TRANSLATION(level);
                return;
            }
        }
        uint64_t size = 1ull << shift;
        out->block_size = size;
        out->pa = (desc & OA_MASK & ~(size - 1)) | (va & (size - 1));
        out->attr = (cpu->mair_el1 >> (((desc >> 2) & 7) * 8)) & 0xff;
        if (!(desc & (1u << 10))) {
            out->fsc = HV_FSC_ACCESS(level);
            return;
        }
        int ap = (desc >> 6) & 3;
        int uxn = ((desc >> 54) & 1) | uxn_table;
        int pxn = ((desc >> 53) & 1) | pxn_table;
        int el0_access = (ap & 1) && !(ap_table & 1);
        int read_only = (ap & 2) || (ap_table & 2);
        if (el == 0) {
            out->r = el0_access;
            out->w = el0_access && !read_only;
            out->x = !uxn;
        } else {
            int pan = (cpu->pstate_extra & HV_PSTATE_PAN) && el0_access;
            out->r = !pan;
            out->w = !pan && !read_only;
            /* EL1 never executes what EL0 can write. */
            out->x = !pxn && !(el0_access && !read_only);
        }
        if ((sctlr >> 19) & 1 && !read_only && (el == 0 ? el0_access : 1)) out->x = 0; /* WXN */
        int ok = acc == HV_ACC_READ ? out->r : acc == HV_ACC_WRITE ? out->w : out->x;
        if (!ok) out->fsc = HV_FSC_PERMISSION(level);
        return;
    }
}

int hv_tlb_tmajor;

void hv_tlb_flush(HvCpu *cpu) {
    FM_HOOK(fm_invalidate_all(0)); /* a full TLBI flushes translations, not the page tables */
    walk_cache_clear(cpu); /* and the page tables they were read from may have changed */
    if (cpu->m) cpu->m->stats.tlb_flushes++;
    if (cpu->m) cpu->m->stats.reset_why[0]++;
    hv_ijc_reset(cpu, 0); /* mappings changed: branch targets cached by VA are no longer trusted */
    hv_ijc_reset(cpu, 1);
    /* Only the entries filled since the last flush can be valid (both logs, unless one ran over). */
    uint32_t nu = cpu->nuser_fills, nk = cpu->nkernel_fills;
    if (nu <= HV_USER_FILLS && nk <= HV_KERNEL_FILLS) {
        for (uint32_t k = 0; k < nu; k++) memset(&cpu->tlb[cpu->user_fills[k]], 0x80, sizeof cpu->tlb[0]);
        for (uint32_t k = 0; k < nk; k++) memset(&cpu->tlb[cpu->kernel_fills[k]], 0x80, sizeof cpu->tlb[0]);
    } else {
        memset(cpu->tlb, 0x80, sizeof cpu->tlb);
    }
    cpu->nuser_fills = 0;
    cpu->nkernel_fills = 0;
    hv_tlb_stash_drop(cpu, -1);
}

/* Clear the tables of one half (user tables are the even flags values, kernel ones odd). */
static uint32_t hint_slot(uint64_t key) {
    return (uint32_t)((key * 0x9e3779b97f4a7c15ull) >> 52);
}

static void ijc_clear(HvCpu *cpu, int kernel) {
    if (!cpu->pc_state) return;
    memset(cpu->pc_state->ijc_hint[kernel], 0, sizeof cpu->pc_state->ijc_hint[kernel]);
    for (int t = kernel; t < HV_IJC_TABLES; t += 2)
        memset(cpu->pc_state->ijc + (size_t)t * (HV_IJC_TABLE_BYTES / 8), 0, HV_IJC_TABLE_BYTES);
}

/* ASIDs live in TTBR0 unless TCR.A1 puts them in TTBR1; then every process looks alike to us. */
static int current_asid(HvCpu *cpu) {
    return (cpu->tcr_el1 >> 22) & 1 ? -1 : (int)(cpu->ttbr0_el1 >> 48);
}

/* ---- the (user id, page) set ---- */

static uint64_t ucode_key(uint32_t cid, uint64_t va) {
    return ((uint64_t)cid << 40 | ((va >> HV_TLB_PAGE_BITS) & 0xffffffffffull)) + 1; /* never 0, the empty slot */
}

static uint32_t ucode_slot(uint64_t key) {
    return (uint32_t)((key * 0x9e3779b97f4a7c15ull) >> (64 - HV_UCODE_BITS));
}

static void ucode_clear(HvPerCpu *m) {
    if (m) m->last_fill[0] = 0;
    if (m && m->ucode) memset(m->ucode, 0, (sizeof *m->ucode) << HV_UCODE_BITS);
    if (m) m->ucode_count = 0;
}

static int ucode_has(HvPerCpu *m, uint32_t cid, uint64_t va) {
    uint64_t key = ucode_key(cid, va);
    for (uint32_t i = ucode_slot(key);; i = (i + 1) & ((1u << HV_UCODE_BITS) - 1)) {
        if (m->ucode[i] == key) return 1;
        if (!m->ucode[i]) return 0;
    }
}

void hv_ucode_add(HvCpu *cpu, uint64_t va) {
    HvPerCpu *m = cpu->pc_state;
    uint32_t cid = (uint32_t)(cpu->ijc_salt[0] >> 48);
    if (!m || !cid) return;
    uint64_t key = ucode_key(cid, va);
    uint32_t i = ucode_slot(key);
    for (; m->ucode[i]; i = (i + 1) & ((1u << HV_UCODE_BITS) - 1))
        if (m->ucode[i] == key) return;
    if (m->ucode_count >= (1u << HV_UCODE_BITS) / 2) { /* half full: start the user half over */
        ucode_clear(m);
        hv_ijc_reset(cpu, 0);
        hv_ijc_switch(cpu);
        cid = (uint32_t)(cpu->ijc_salt[0] >> 48);
        key = ucode_key(cid, va);
        i = ucode_slot(key);
    }
    m->ucode[i] = key;
    m->ucode_count++;
}

/* A user id no tag in the tables uses yet; when they run out, empty the user tables and start over. */
static uint16_t fresh_cid(HvCpu *cpu) {
    if (cpu->next_cid == 0 || cpu->next_cid > 0xffff) {
        if (cpu->pc_state && cpu->pc_state->cid_chunks) memset(cpu->pc_state->cid_chunks, 0, 65536 * sizeof *cpu->pc_state->cid_chunks);
        if (cpu->pc_state) cpu->pc_state->last_fill[0] = cpu->pc_state->last_fill[1] = 0;
        ijc_clear(cpu, 0);
        ucode_clear(cpu->pc_state);
        memset(cpu->asid_cid, 0, sizeof cpu->asid_cid);
        cpu->nasid_log = 0;
        cpu->next_cid = 1;
    }
    if (cpu->pc_state && cpu->pc_state->cid_chunks) memset(cpu->pc_state->cid_chunks[cpu->next_cid], 0, sizeof cpu->pc_state->cid_chunks[0]);
    return (uint16_t)cpu->next_cid++;
}

/* Empty a half of the return tables by giving it a new salt. From the CPU's own thread;
   the salts run out here, and it is the only one that may clear the tables. */
static void ret_new(HvCpu *cpu, int kernel) {
    if (cpu->ret_salt[kernel] >> 48 >= 0xf000) {
        hv_ret_clear(cpu); /* both halves: nothing is left under any salt */
        return;
    }
    __atomic_add_fetch(&cpu->ret_salt[kernel], 1ull << 48, __ATOMIC_RELAXED);
}

/* The same from another CPU's thread. 0 if it is too near running out to do it here. */
static int ret_new_remote(HvCpu *cpu, int kernel) {
    if (__atomic_load_n(&cpu->ret_salt[kernel], __ATOMIC_RELAXED) >> 48 >= 0xff00) return 0;
    __atomic_add_fetch(&cpu->ret_salt[kernel], 1ull << 48, __ATOMIC_RELAXED);
    return 1;
}

void hv_ijc_switch(HvCpu *cpu) {
    int asid = current_asid(cpu);
    ret_new(cpu, 0); /* a switch forgets the old process's returns: its frames miss once at worst */
    if (asid < 0) { /* no ASIDs to tell processes apart: a switch forgets the old one */
        cpu->ijc_salt[0] = (uint64_t)fresh_cid(cpu) << 48;
        return;
    }
    uint64_t base = cpu->ttbr0_el1 & OA_MASK & ~1ull;
    if (!cpu->asid_cid[asid] || cpu->asid_base[asid] != base) {
        cpu->asid_cid[asid] = fresh_cid(cpu);
        cpu->asid_base[asid] = base;
        cpu->cid_asid[cpu->asid_cid[asid]] = (uint16_t)asid;
        if (cpu->nasid_log < HV_ASID_LOG) cpu->asid_log[cpu->nasid_log] = (uint16_t)asid;
        if (cpu->nasid_log <= HV_ASID_LOG) cpu->nasid_log++;
    }
    cpu->ijc_salt[0] = (uint64_t)cpu->asid_cid[asid] << 48;
}

void hv_ijc_drop_asid(HvCpu *cpu, uint16_t asid) {
    if (cpu->m) cpu->m->stats.ijc_resets++;
    cpu->asid_cid[asid] = 0;
    int cur = current_asid(cpu);
    if (cur == asid || cur < 0) hv_ijc_switch(cpu); /* without ASIDs, any drop may be about the current process */
}

void hv_ijc_reset(HvCpu *cpu, int kernel) {
    if (cpu->m && cpu->m->stats_interval) cpu->m->stats.ijc_reset_kind[kernel ? 1 : 0]++;
    ret_new(cpu, kernel);
    if (cpu->pc_state) cpu->pc_state->last_fill[0] = cpu->pc_state->last_fill[1] = 0;
    /* Every entry of the half is dead now (new ids or kernel generation): so are their hints. */
    if (cpu->pc_state) memset(cpu->pc_state->ijc_hint[kernel], 0, sizeof cpu->pc_state->ijc_hint[kernel]);
    if (cpu->m) {
        cpu->m->stats.ijc_resets++;
        memset(cpu->pc_state->ijc_pages[kernel], 0, sizeof cpu->pc_state->ijc_pages[kernel]);
    }
    if (kernel) {
        /* Kernel VAs have 0xffff in bits 63..48, so the salt must not make that 0 (the empty tag). */
        if (++cpu->kernel_gen >= 0xffff) {
            ijc_clear(cpu, 1);
            cpu->kernel_gen = 1;
        }
        cpu->ijc_salt[1] = (uint64_t)cpu->kernel_gen << 48;
        return;
    }
    /* Every process gets a new user id: clear the ids given since the last time (all, if the log ran over).
       The (id, page) set keeps the dead ids' pages (no live id matches them) until it is half full. */
    if (cpu->nasid_log <= HV_ASID_LOG)
        for (uint32_t k = 0; k < cpu->nasid_log; k++) cpu->asid_cid[cpu->asid_log[k]] = 0;
    else
        memset(cpu->asid_cid, 0, sizeof cpu->asid_cid);
    cpu->nasid_log = 0;
    if (cpu->pc_state) cpu->pc_state->last_fill[0] = 0;
    hv_ijc_switch(cpu);
}

/* TTBR0 changed or an ASID was dropped: only user-half (TTBR0) translations go;
   the kernel's TTBR1 entries stay. */
void hv_tlb_flush_user(HvCpu *cpu) {
    FM_HOOK(fm_invalidate_all(1)); /* a whole-user flush: the user address space changed */
    walk_cache_drop_half(cpu, 0); /* and the user's page tables with it */
    if (cpu->m) cpu->m->stats.tlb_flushes++;
    uint32_t n = cpu->nuser_fills;
    cpu->nuser_fills = 0;
    if (n <= HV_USER_FILLS) {
        for (uint32_t k = 0; k < n; k++) {
            HvTlbEntry *e = &cpu->tlb[0] + cpu->user_fills[k];
            uint64_t tag = e->read_tag != HV_TLB_INVALID ? e->read_tag + HV_TLB_ADJ : e->exec_tag != HV_TLB_INVALID ? hv_exec_key(e->exec_tag, e->addend) : e->write_tag + HV_TLB_ADJ;
            if (e->read_tag != HV_TLB_INVALID || e->exec_tag != HV_TLB_INVALID || e->write_tag != HV_TLB_INVALID) if (!((tag >> 55) & 1)) memset(e, 0x80, sizeof *e); /* the slot may hold a kernel page by now */
        }
        return;
    }
    for (int t = 0; t < 3; t++)
        for (uint32_t i = 0; i < HV_TLB_SIZE; i++) {
            HvTlbEntry *e = hv_tlb_ent(cpu, i, t);
            uint64_t tag = e->read_tag != HV_TLB_INVALID ? e->read_tag + HV_TLB_ADJ : e->exec_tag != HV_TLB_INVALID ? hv_exec_key(e->exec_tag, e->addend) : e->write_tag + HV_TLB_ADJ;
            if (e->read_tag != HV_TLB_INVALID || e->exec_tag != HV_TLB_INVALID || e->write_tag != HV_TLB_INVALID) if (!((tag >> 55) & 1)) memset(e, 0x80, sizeof *e);
        }
}

/* A TLBI for a big user range: only the user entries filled since the last
   flush that fall in it (all of them if there were too many to list). */
void hv_tlb_flush_user_range(HvCpu *cpu, uint64_t va, uint64_t len) {
    FM_HOOK(fm_invalidate_range(va, len)); /* a user range may cover the window */
    walk_cache_drop(cpu, va, len, 0); /* and the page tables under it */
    uint32_t n = cpu->nuser_fills;
    /* How long the guest's big user-range TLBIs cost: each one walks this CPU's
       user fills (up to HV_USER_FILLS slots, scattered over the TLB), and the
       guest issues thousands of them a second (the device log 2026-11-11: 4878
       a second). That is CPU time, and it is why the CPU that posted a TLBI
       waits so long for the others' acknowledgements. */
    uint64_t t0 = (cpu->m && cpu->m->stats_interval) ? mach_absolute_time() : 0;
    if (n > HV_USER_FILLS) {
        hv_tlb_flush_user(cpu);
        if (t0 && cpu->m) { cpu->m->stats.range_flushes++; cpu->m->stats.range_flush_ticks += mach_absolute_time() - t0; }
        return;
    }
    if (cpu->m) if (cpu->m->stats_interval) cpu->m->stats.tlb_range_flushes++;
    uint64_t lo = va & 0x00ffffffffffffffull;
    for (uint32_t k = 0; k < n; k++) {
        HvTlbEntry *e = &cpu->tlb[0] + cpu->user_fills[k];
        if (e->read_tag == HV_TLB_INVALID && e->exec_tag == HV_TLB_INVALID && e->write_tag == HV_TLB_INVALID) continue;
        uint64_t tag = e->read_tag != HV_TLB_INVALID ? e->read_tag + HV_TLB_ADJ : e->exec_tag != HV_TLB_INVALID ? hv_exec_key(e->exec_tag, e->addend) : e->write_tag + HV_TLB_ADJ;
        if ((tag >> 55) & 1) continue; /* the slot holds a kernel page by now */
        /* Any overlap (a 4 KB-granule range may start inside the page); tagged addresses: by the low 56 bits. */
        uint64_t pg = tag & 0x00ffffffffffffffull;
        if (pg < lo + len && pg + PAGE_MASK + 1 > lo) memset(e, 0x80, sizeof *e);
    }
    if (t0 && cpu->m) { cpu->m->stats.range_flushes++; cpu->m->stats.range_flush_ticks += mach_absolute_time() - t0; }
}

/* A big range of kernel VAs. A full flush here also dropped every process's entries and both halves of the branch
   caches, and macOS 27 sends ranges like this hundreds of times a second (a phone running it did 120-260 full flushes a
   second, Sequoia none). Up to 64 MB page by page, as small ranges are; past that, a scan for kernel entries in the range
   and the kernel half of the branch caches. */
void hv_tlb_flush_kernel_range(HvCpu *cpu, uint64_t va, uint64_t len) {
    FM_HOOK(fm_invalidate_range(va, len)); /* a kernel range may cover the window */
    walk_cache_drop(cpu, va, len, 1); /* and the page tables under it */
    if (cpu->m && cpu->m->stats_interval) cpu->m->stats.kernel_ranges++;
    uint64_t first = va & ~(uint64_t)PAGE_MASK;
    if (len <= (4096ull << HV_TLB_PAGE_BITS)) {
        for (uint64_t p = first; p < va + len; p += 1ull << HV_TLB_PAGE_BITS) hv_tlb_flush_va_asid(cpu, p, -1);
        return;
    }
    uint64_t lo = first & 0x00ffffffffffffffull, hi = (va + len) & 0x00ffffffffffffffull; /* tagged addresses: by the low 56 bits */
    for (int t = 0; t < 3; t++)
        for (uint32_t i = 0; i < HV_TLB_SIZE; i++) {
            HvTlbEntry *e = hv_tlb_ent(cpu, i, t);
            if (e->read_tag == HV_TLB_INVALID && e->exec_tag == HV_TLB_INVALID && e->write_tag == HV_TLB_INVALID) continue;
            uint64_t tag = e->read_tag != HV_TLB_INVALID ? e->read_tag + HV_TLB_ADJ : e->exec_tag != HV_TLB_INVALID ? hv_exec_key(e->exec_tag, e->addend) : e->write_tag + HV_TLB_ADJ;
            if (!((tag >> 55) & 1)) continue; /* a process's page */
            uint64_t pg = tag & 0x00ffffffffffffffull;
            if (pg < hi && pg + PAGE_MASK + 1 > lo) memset(e, 0x80, sizeof *e);
        }
    hv_ijc_reset(cpu, 1);
}

/* A page just got translated code: writes to it must take the slow path from now
   on, so drop just the write permission of the entries that map it. */
static int maps_writable(const HvTlbEntry *e, const uint8_t *host_page) {
    return e->write_tag != HV_TLB_INVALID && (const uint8_t *)(uintptr_t)(e->write_tag + HV_TLB_ADJ + e->addend) == host_page;
}

/* RAM page pg just became code: drop write permission from cpu's entries for it. */
void hv_tlb_protect_code_page(HvCpu *cpu, HvRam *ram, uint64_t pg) {
    /* HV_FASTMEM: the page's granule leaves the fastmem map's store
       permission: a load from code is a load from code, but a store to it
       must trap, so that the JIT invalidates the code it cached from the
       page. The window itself stays. */
    FM_HOOK(fm_code_page(ram, pg));
    uint64_t *hint = &ram->whint[(size_t)cpu->index * ram->npages + pg];
    uint64_t h = __atomic_exchange_n(hint, 0, __ATOMIC_SEQ_CST);
    const uint8_t *host_page = ram->host + (pg << HV_TLB_PAGE_BITS);
    if (cpu->m) if (cpu->m->stats_interval) cpu->m->stats.protect_kind[h & HV_WHINT_MANY ? 2 : h ? 1 : 0]++;
    if (h & HV_WHINT_MANY) {
        hv_tlb_protect_code(cpu, host_page);
        return;
    }
    for (int k = 0; k < 3; k++) {
        uint64_t c = h >> (16 * k) & 0xffff;
        if (!c) continue;
        HvTlbEntry *e = &cpu->tlb[0] + (c - 1);
        if (maps_writable(e, host_page)) e->write_tag = HV_TLB_INVALID;
    }
}

void hv_tlb_protect_code(HvCpu *cpu, const uint8_t *host_page) {
    /* HV_FASTMEM: as in hv_tlb_protect_code_page, the granule loses the fastmem
       map's store permission. */
    HvRam *r = ram_of_host(cpu->m, host_page);
    if (r) fm_code_page(r, (uint64_t)(host_page - r->host) >> HV_TLB_PAGE_BITS);
    for (int t = 0; t < 3; t++)
        for (uint32_t i = 0; i < HV_TLB_SIZE; i++) {
            HvTlbEntry *e = hv_tlb_ent(cpu, i, t);
            if (e->write_tag != HV_TLB_INVALID && (const uint8_t *)(uintptr_t)(e->write_tag + HV_TLB_ADJ + e->addend) == host_page)
                e->write_tag = HV_TLB_INVALID;
        }
}

/* Forget one salt's cached targets in one 16 KB page. A page's 4096 possible
   targets have 4096 known slots in each table, so only those are looked at. */
/* local: cpu itself (it may empty the page's hint slot afterwards). */
static void ijc_clear_page(HvCpu *cpu, uint64_t page, int kernel, uint64_t salt, int local) {
    HvPerCpu *m = cpu->pc_state;
    uint64_t key = (page ^ salt) | 1;
    __typeof__(m->ijc_hint[0][0]) *h = &m->ijc_hint[kernel][hint_slot(key)];
    uint64_t hk = __atomic_load_n(&h->key, __ATOMIC_RELAXED);
    /* Another key's slot means this one has filled nothing since its own drop or the last reset. */
    uint64_t bits = hk == key ? __atomic_load_n(&h->bits, __ATOMIC_RELAXED) : hk == ~0ull ? ~0ull : 0;
    if (!bits) return;
    for (int t = kernel; t < HV_IJC_TABLES; t += 2) {
        if (!(m->ijc_tables_used >> t & 1)) continue;
        uint64_t *tab = m->ijc + (size_t)t * (HV_IJC_TABLE_BYTES / 8);
        for (uint32_t piece = 0; piece < 64; piece++) {
            if (!(bits >> piece & 1)) continue;
            for (uint32_t o = piece * 64; o < piece * 64 + 64; o++) {
                uint64_t tag = (page | (uint64_t)o << 2) ^ salt;
                uint64_t *ent = tab + (size_t)hv_ijc_index(tag) * 2;
                if (ent[0] == tag) ent[0] = 0;
                if (ent[2] == tag) ent[2] = 0;
            }
        }
    }
    if (local && hk == key) h->key = 0, h->bits = 0;
}

/* The page may hold cached branch targets even if its TLB entry is gone: forget
   them, if the filters say it has any. */
/* remote: another CPU doing it (hv_tlbi_drop_remote_va): returns 0 instead of
   starting the user half over, which only cpu itself may do. */
static int ijc_drop_va(HvCpu *cpu, uint64_t va, int asid, int remote) {
    int kernel = (va >> 55) & 1;
    HvMachine *m = cpu->m;
    HvPerCpu *p = cpu->pc_state;
    {   /* A return may lead into the page. For the kernel only if it is code the CPU has run;
           xnu remaps data all the time and its code hardly ever. For a process only if it is the
           one running: a switch forgets the returns of the others anyway. */
        uint64_t page = va & ~((1ull << HV_TLB_PAGE_BITS) - 1);
        uint32_t sl = (uint32_t)(va >> HV_TLB_PAGE_BITS) & (HV_TLB_SIZE - 1);
        const HvTlbEntry *t1 = hv_tlb_ent(cpu, sl, 1), *t2 = hv_tlb_ent(cpu, sl, 2);
        int some = kernel ? t1->exec_tag == hv_exec_key(page, t1->addend) || t2->exec_tag == hv_exec_key(page, t2->addend) : asid < 0 || asid == current_asid(cpu) || current_asid(cpu) < 0;
        if (some) {
            if (!remote) ret_new(cpu, kernel);
            else if (!ret_new_remote(cpu, kernel)) return 0;
        }
    }
    if (m && p) {
        int drop = 0;
        if (kernel) {
            uint32_t k = hv_ijc_key(va, cpu->ijc_salt[1]);
            drop = p->ijc_keyed[k >> 6] >> (k & 63) & 1;
        } else if (asid < 0) { /* every address space: any process's targets in the page count */
            uint32_t h = (uint32_t)(va >> HV_TLB_PAGE_BITS) & 0xffff;
            drop = p->ijc_pages[0][h >> 6] >> (h & 63) & 1;
        } else {
            uint64_t salt = current_asid(cpu) < 0 ? cpu->ijc_salt[0] : (uint64_t)cpu->asid_cid[asid] << 48;
            drop = (salt >> 48) && ucode_has(p, (uint32_t)(salt >> 48), va);
        }
        if (drop) {
            if (remote && !kernel && asid < 0) return 0;
            m->stats.reset_why[kernel ? 3 : 2]++;
            uint64_t page = va & ~((1ull << HV_TLB_PAGE_BITS) - 1);
            if (kernel) ijc_clear_page(cpu, page, 1, cpu->ijc_salt[1], !remote);
            else if (asid < 0) m->stats.reset_why[5]++, hv_ijc_reset(cpu, 0); /* every address space: their slots differ, so start the user half over */
            else ijc_clear_page(cpu, page, 0, current_asid(cpu) < 0 ? cpu->ijc_salt[0] : (uint64_t)cpu->asid_cid[asid] << 48, !remote);
        }
    }
    return 1;
}

void hv_ijc_drop_va(HvCpu *cpu, uint64_t va, int asid) {
    ijc_drop_va(cpu, va, asid, 0);
}

static void stash_drop_va(HvPerCpu *p, uint64_t va, int asid);

void hv_tlb_flush_va_asid(HvCpu *cpu, uint64_t va, int asid) {
    FM_HOOK(fm_invalidate_range(va, 1)); /* a per-page TLBI under the window drops that granule */
    walk_cache_drop_va(cpu, va, -1); /* the page's table may have changed */
    /* Tagged addresses may sit in any slot's tag byte, so check by the low 56 bits. */
    uint32_t idx = (va >> HV_TLB_PAGE_BITS) & (HV_TLB_SIZE - 1);
    hv_ijc_drop_va(cpu, va, asid);
    if (!((va >> 55) & 1)) hv_tlb_stash_drop(cpu, asid);
    for (int el = 0; el < 3; el++) {
        HvTlbEntry *e = hv_tlb_ent(cpu, idx, el);
        memset(e, 0x80, sizeof *e);
    }
}

/* One page (a TLBI by VA): as hv_tlb_flush_va_asid, but in the stashes only that page's entries go,
   not every entry of the address space (macOS 27 sends tens of thousands a second, and each made a
   process refill its whole TLB the next time it ran). */
void hv_tlb_flush_va_page(HvCpu *cpu, uint64_t va, int asid) {
    FM_HOOK(fm_invalidate_range(va, 1)); /* a per-page TLBI under the window drops that granule */
    walk_cache_drop_va(cpu, va, -1); /* the page's table may have changed */
    uint32_t idx = (va >> HV_TLB_PAGE_BITS) & (HV_TLB_SIZE - 1);
    hv_ijc_drop_va(cpu, va, asid);
    if (!((va >> 55) & 1) && cpu->pc_state) stash_drop_va(cpu->pc_state, va, asid);
    for (int el = 0; el < 3; el++) {
        HvTlbEntry *e = hv_tlb_ent(cpu, idx, el);
        memset(e, 0x80, sizeof *e);
    }
}

/* A TLBI by range too big to do page by page in the TLB (which then drops its
   user half): forget cached branch targets only in the range's code pages. */
void hv_ijc_drop_range(HvCpu *cpu, uint64_t va, uint64_t len, int asid) {
    HvMachine *m = cpu->m;
    if (!m) return;
    if (asid < 0) { /* every address space */
        m->stats.reset_why[5]++;
        hv_ijc_reset(cpu, 0);
        return;
    }
    if (asid == current_asid(cpu) || current_asid(cpu) < 0) ret_new(cpu, 0);
    uint64_t salt = current_asid(cpu) < 0 ? cpu->ijc_salt[0] : (uint64_t)cpu->asid_cid[asid] << 48;
    uint32_t cid = (uint32_t)(salt >> 48);
    if (!cid) return; /* nothing cached for it */
    uint64_t first = va >> HV_TLB_PAGE_BITS, last = (va + len - 1) >> HV_TLB_PAGE_BITS;
    {   /* nothing cached in the chunks the range covers: nothing to drop */
        uint64_t c0 = va >> 25, c1 = (va + len - 1) >> 25;
        int any = c1 - c0 >= 255;
        for (uint64_t c = c0; !any && c <= c1; c++)
            any = cpu->pc_state->cid_chunks[cid][(c & 255) >> 6] >> (c & 63) & 1;
        if (!any) {
            if (m->stats_interval) m->stats.range_spared++;
            return;
        }
    }
    /* Page by page, but only in the range's 32 MB chunks that hold cached targets (a big unmapping, a heap or a
       file, mostly holds none); past 4096 such pages, scanning costs more than the cold start: drop the address space. */
    uint64_t c0 = va >> 25, c1 = (va + len - 1) >> 25, n = 0;
    int wide = c1 - c0 >= 255; /* the chunk bits wrap at 8 GB */
    for (uint64_t c = c0; !wide && c <= c1 && n < 4096; c++)
        if (cpu->pc_state->cid_chunks[cid][(c & 255) >> 6] >> (c & 63) & 1) {
            uint64_t a = c << 11 > first ? c << 11 : first, b = ((c + 1) << 11) - 1 < last ? ((c + 1) << 11) - 1 : last;
            n += b - a + 1;
        }
    if (wide || n >= 4096) {
        if (m->stats_interval) m->stats.ijc_reset_kind[3]++;
        hv_ijc_drop_asid(cpu, (uint16_t)asid);
        return;
    }
    for (uint64_t c = c0; c <= c1; c++) {
        if (!(cpu->pc_state->cid_chunks[cid][(c & 255) >> 6] >> (c & 63) & 1)) continue;
        uint64_t a = c << 11 > first ? c << 11 : first, b = ((c + 1) << 11) - 1 < last ? ((c + 1) << 11) - 1 : last;
        for (uint64_t p = a; p <= b; p++)
            if (ucode_has(cpu->pc_state, cid, p << HV_TLB_PAGE_BITS)) {
                m->stats.reset_why[2]++;
                ijc_clear_page(cpu, p << HV_TLB_PAGE_BITS, 0, salt, 1);
            }
    }
}

void hv_tlb_flush_va(HvCpu *cpu, uint64_t va) {
    hv_tlb_flush_va_asid(cpu, va, -1);
}

/* A writable entry just went into the TLB at code (slot << 2 | table) for RAM
   page pg. Another CPU may have just translated code from the page, setting
   code_pages and then dropping write tags in every TLB: if that came before
   this entry was there, it must not stay writable. */
static void stash_drop(HvPerCpu *p, int asid);

/* Say where, so that the page becoming code drops just this entry (or, if
   this CPU now maps it writable twice, makes the protector scan). The check
   that must follow, after a full fence, is write_guard's last two lines. */
static void write_hint(HvCpu *cpu, HvRam *ram, uint64_t pg, uint32_t code) {
    uint64_t *hint = &ram->whint[(size_t)cpu->index * ram->npages + pg];
    uint64_t mine = code + 1, old = __atomic_load_n(hint, __ATOMIC_RELAXED), now = old;
    const uint8_t *host_page = ram->host + (pg << HV_TLB_PAGE_BITS);
    if (!(old & HV_WHINT_MANY)) {
        /* Up to three entries: this one, in a free place or one whose entry maps
           something else by now; beyond that the protector scans. */
        int have = 0, place = -1;
        for (int k = 0; k < 3; k++) {
            uint64_t c = old >> (16 * k) & 0xffff;
            if (c == mine) have = 1;
            else if (place < 0 && (!c || !maps_writable(&cpu->tlb[0] + (c - 1), host_page))) place = k;
        }
        if (!have) now = place >= 0 ? (old & ~(0xffffull << (16 * place))) | mine << (16 * place) : HV_WHINT_MANY;
        if (now != old) __atomic_store_n(hint, now, __ATOMIC_RELAXED);
    }
}

static void write_guard(HvCpu *cpu, HvRam *ram, uint64_t pg, uint32_t code, HvTlbEntry *e) {
    write_hint(cpu, ram, pg, code);
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    if (__atomic_load_n(&ram->code_pages[pg], __ATOMIC_RELAXED)) e->write_tag = HV_TLB_INVALID;
}

/* HV_KVA_HIST (measuring, for a kernel fastmem window): which kernel VAs get TLB fills, per GB from the bottom of xnu's
   kernel VA space, and how many distinct 16 KB pages. hv_kva_hist_dump writes it out. */
#define KVA_GBS 2048 /* buckets: 2048 of 1 GB from 0xfffffe0000000000 by default; HV_KVA_BASE (hex) and HV_KVA_SHIFT move and widen them */
static uint64_t KVA_BASE = 0xfffffe0000000000ull;
static int kva_shift = 30;
static uint64_t kva_fills[KVA_GBS], kva_pages_n[KVA_GBS], kva_below, kva_above;
static uint8_t *kva_seen; /* one bit per page */
static int kva_on = -1;
static void kva_note(uint64_t va) {
    if (kva_on < 0) {
        kva_on = getenv("HV_KVA_HIST") != NULL;
        if (getenv("HV_KVA_BASE")) KVA_BASE = strtoull(getenv("HV_KVA_BASE"), NULL, 16);
        if (getenv("HV_KVA_SHIFT")) kva_shift = atoi(getenv("HV_KVA_SHIFT"));
    }
    if (!kva_on) return;
    if (!kva_seen) kva_seen = calloc((size_t)KVA_GBS << (kva_shift - HV_TLB_PAGE_BITS - 3), 1);
    if (va < KVA_BASE) { __atomic_add_fetch(&kva_below, 1, __ATOMIC_RELAXED); return; }
    uint64_t off = va - KVA_BASE, gb = off >> kva_shift;
    if (gb >= KVA_GBS) { __atomic_add_fetch(&kva_above, 1, __ATOMIC_RELAXED); return; }
    __atomic_add_fetch(&kva_fills[gb], 1, __ATOMIC_RELAXED);
    uint64_t pg = off >> HV_TLB_PAGE_BITS;
    uint8_t bit = (uint8_t)(1u << (pg & 7));
    if (!(__atomic_fetch_or(&kva_seen[pg >> 3], bit, __ATOMIC_RELAXED) & bit)) __atomic_add_fetch(&kva_pages_n[gb], 1, __ATOMIC_RELAXED);
}

void hv_kva_hist_dump(FILE *f) {
    if (kva_on <= 0) return;
    fprintf(f, "kva below %llu above %llu (outside %d buckets of 2^%d bytes from %llx)\n", (unsigned long long)kva_below, (unsigned long long)kva_above, KVA_GBS, kva_shift, (unsigned long long)KVA_BASE);
    for (int g = 0; g < KVA_GBS; g++)
        if (kva_fills[g]) fprintf(f, "kva gb %d fills %llu pages %llu\n", g, (unsigned long long)kva_fills[g], (unsigned long long)kva_pages_n[g]);
}

/* ---- HV_FASTMEM ----------------------------------------------------------
   The linear-window fast path, for loads AND stores.

   The window: a 1 GB-aligned range of guest addresses whose pages are all
   mapped to consecutive guest physical addresses, so the host address of an
   access in it is `va + addend`: no page walk, no software-TLB tag compare.
   The window is discovered at run time from real TLB fills (fm_note) and is
   immutable once published: a re-probe may only re-confirm it.

   The map: one byte per 16 KB granule of the window, per privilege level,
   saying what the fast path may do with that granule (HV_FASTMEM_NONE,
   _LOAD, _STORE). The map is what makes the fast path safe:
     - a granule is verified only by a real fill (a page walk), so a page that
       is not mapped yet is never fast: the guest still takes its page fault;
     - a store needs the granule to be writable, so a read-only page, a
       device page or a page that has become code keeps the software TLB, and
       with it the write tag that makes the store trap.
   The map is also what makes the fast path worth it: the fast path is dearer
   than a TLB hit and cheaper than a walk, so it belongs where the TLB does
   not deliver. A granule has to miss the TLB HV_FASTMEM_MISSES times before
   the fast path takes it over.

   The JIT reads the window's fields and the map at run time, so publishing a
   window (or taking it away) needs no change to any emitted code.

   What invalidates what:
     - a TLBI that covers a granule of the window: that granule's map entry
       is cleared (the guest may have changed the mapping under it). The
       window itself stays: the other granules are unaffected, and the
       cleared one is verified again by the next fill. (The old build closed
       the whole window here, which is why it never outlived the first
       translated block: macOS 27 sends hundreds of TLBI a second.)
     - a whole-user flush (a process switch): the user's address space is
       another one, so the user half of the map is cleared.
     - a page that becomes code: its granule loses the store permission (a
       load from code is a load from code).
     - a full TLBI: it flushes cached translations, it does not change the
       page tables, so nothing is invalidated.

   Why default on: the check it adds is a handful of instructions against the
   software TLB's eight, and it turns a random access into a 1.5 MB table into
   a load from one hot line and one small map. */
HvFastmemWin hv_fastmem_win;        /* the window's base and addend, per level */
uint64_t hv_fastmem_sites;          /* hot-path checks: none are emitted now */
uint64_t hv_fastmem_cold_sites;     /* out-of-line checks emitted by translate.c */
uint64_t hv_slow_shared_sites;      /* memory sites emitted through hv_slow_thunk */

#define FM_NEED_DEFAULT 64         /* consecutive clean linear fills to enable */
#define FM_SAMPLE 4096             /* fills sampled for the report's busiest-bucket list */
#define FM_MAXCHECKS 200000        /* probing fills before a forced NO-GO */
#define FM_SIZE (1ull << HV_FASTMEM_SHIFT) /* the window's size: 1 GB */
enum { FM_PROBING, FM_ENABLED, FM_DISABLED };
enum { R_NONE, R_HEADROOM, R_BUCKET, R_NONLINEAR, R_DIRTY, R_MACHINE, R_FLUSH, R_TIMEOUT };

static int fm_gate = -1, fm_trace = -1, fm_jit = -1, fm_headroom_gb, fm_need = FM_NEED_DEFAULT;
static uint32_t fm_misses_need = HV_FASTMEM_MISSES; /* the misses a granule takes before the fast path gets it */
static int fm_pick, fm_probe_bucket = -1; /* HV_FASTMEM_PICK=N: sample N fills, then only probe the busiest bucket */
static int fm_state;                       /* atomic: PROBING/ENABLED/DISABLED */
static uint64_t fm_base;                   /* the window's base; 0 = unseeded */
static uint64_t fm_locked_base;            /* the first verified window; a re-probe may only re-confirm it */
static int64_t fm_addend, fm_K;
static uint64_t fm_ram_pa;
static HvMachine *fm_machine;              /* the machine the window belongs to */
static int fm_el_live[2];                  /* the window is published for this privilege level */
static uint8_t *fm_map[2];                 /* the window's granule map, per level */
static uint32_t fm_fast_count[2];          /* how many granules of each map are fast */
static uint32_t fm_streak, fm_checks;
static uint32_t fm_lock_fills, fm_lock_mismatch, fm_lock_dirty;
static int fm_log_pending, fm_log_done, fm_decided, fm_log_go, fm_log_reason;
static uint32_t fm_log_streak;

/* Buckets that compete for the window while probing. The old code took
   whichever 1 GB window the first clean fill happened to land in and counted
   only fills inside it, so a busy window that came later never won. Every
   window now keeps its own count and the first to reach fm_need consecutive
   clean linear fills takes it: the window the guest actually leans on. */
#define FM_BUCKETS 128 /* 1 GB windows, picked by a hash of the window's GB number */
typedef struct {
    uint64_t base;   /* the window's start VA */
    int64_t addend, K;
    uint64_t ram_pa;
    uint32_t streak[2]; /* consecutive clean linear fills here, per privilege level */
    uint32_t traffic; /* fills seen during the sampling phase */
    int used;         /* seen at all */
} FmBucket;
static FmBucket fm_buckets[FM_BUCKETS];

/* Called only from translation-time / dispatcher C contexts (guest SIMD is
   saved there), never from the light refill path. */
static void fm_ensure_gate(void) {
    if (fm_gate >= 0) return;
    const char *g = getenv("HV_FASTMEM");
    /* Fastmem is on unless HV_FASTMEM=0: it turns a random access into a
       1.5 MB table into a load from one hot line and one small map, and it
       saves the walk behind every miss. The run-time probe still decides
       go/no-go from real TLB fills -- fail-closed. */
    fm_gate = (g && g[0] == '0' && g[1] == 0) ? 0 : 1;
    fm_trace = getenv("HV_FASTMEM_TRACE") != NULL ? 1 : 0;
    /* HV_FASTMEM_JIT=0: the translator emits no out-of-line window check (it
       is twenty words in the cold part of every access, and the cold part is
       most of the code). The C side (hv_tlb_refill) still serves the window
       from the same map, so a miss on a verified granule still skips the
       walk: only the helper call is back. On the iPad the window covered a
       region the guest hardly used (a handful of fills in a whole run), so
       the checks were code for nothing. */
    {
        const char *j = getenv("HV_FASTMEM_JIT");
        fm_jit = (j && j[0] == '0' && j[1] == 0) ? 0 : 1;
    }
    /* The busiest window wins: the default probe took whichever bucket filled
       first, which on this device picked a window the guest hardly used. */
    const char *p = getenv("HV_FASTMEM_PICK");
    fm_pick = p ? atoi(p) : FM_SAMPLE;
    /* Headroom in GB; Documents/henge-env.txt (or the launcher) can set it,
       otherwise host and iOS builds both default to a conservative 64. The
       real safety check is the run-time VA/PA linearity probe, not this number:
       fastmem reserves no address space, it only reuses ram->host. */
    const char *h = getenv("HV_FASTMEM_MAXWIN_GB");
    fm_headroom_gb = h ? atoi(h) : 64;
    const char *n = getenv("HV_FASTMEM_NEED"); /* verification may lower the bar */
    if (n && atoi(n) > 0) fm_need = atoi(n);
    /* How many TLB misses a granule takes before the fast path serves it: the
       fast path is dearer than a TLB hit and cheaper than a walk, so it
       belongs where the TLB does not deliver. The tests lower it to 1. */
    const char *mm = getenv("HV_FASTMEM_MISSES");
    if (mm && atoi(mm) > 0) fm_misses_need = (uint32_t)atoi(mm);
}

/* Cold-boot reset. The window base is published once and then immutable (a
   re-probe may only re-confirm the first verified base, never change it), so a
   new machine -- whose host RAM is re-allocated on boot -- must clear that
   state. Without this, a second machine in the same process (the test harness
   calls hv_machine_init many times; the app may recreate the VM without
   relaunching) would keep a window whose addend points at the previous boot's
   RAM: host-memory corruption. Called from init_rest() in machine.c, the single
   chokepoint for both hv_machine_init and hv_machine_init_jit. */
void hv_fastmem_reset(void) {
    /* The settings can change between Mac starts, and apply() writes them
       into the process environment each time. fm_ensure_gate() caches for the
       translation hot path, so force one re-read here: otherwise turning the
       fastmem switch off would need Henge quit and reopened, not just another
       Mac start. */
    fm_gate = -1;
    fm_jit = -1;
    fm_ensure_gate();
    fm_hooks_on = (fm_gate == 1);
    for (int e = 0; e < 2; e++) {
        __atomic_store_n(&hv_fastmem_win.base[e], 0, __ATOMIC_RELAXED);
        __atomic_store_n(&hv_fastmem_win.addend[e], 0, __ATOMIC_RELAXED);
    }
    __atomic_store_n(&hv_fastmem_win.hits, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&hv_fastmem_win.misses, 0, __ATOMIC_RELAXED);
    fm_base = 0;
    __atomic_store_n(&fm_locked_base, 0, __ATOMIC_RELEASE);
    fm_addend = 0, fm_K = 0, fm_ram_pa = 0, fm_streak = 0;
    fm_machine = NULL;
    fm_el_live[0] = fm_el_live[1] = 0;
    fm_checks = 0;
    __atomic_store_n(&fm_state, FM_PROBING, __ATOMIC_RELEASE);
    fm_probe_bucket = -1;
    for (int i = 0; i < FM_BUCKETS; i++) {
        fm_buckets[i].used = 0;
        fm_buckets[i].streak[0] = fm_buckets[i].streak[1] = 0;
        fm_buckets[i].traffic = 0;
    }
    fm_log_pending = 0, fm_log_done = 0, fm_decided = 0, fm_log_go = 0, fm_log_reason = 0, fm_log_streak = 0;
    fm_lock_fills = fm_lock_mismatch = fm_lock_dirty = 0;
    /* The maps: one page per level, zeroed. A zeroed map says "the fast path
       may not be used here", so a window that is not published yet is safe:
       the JIT reads the map and falls back to the software TLB. */
    for (int e = 0; e < 2; e++) {
        fm_fast_count[e] = 0;
        if (!fm_map[e]) fm_map[e] = calloc(1, HV_FASTMEM_MAP_BYTES);
        else memset(fm_map[e], 0, HV_FASTMEM_MAP_BYTES);
    }
}

/* Clear the map's granules but keep the window: used when the machine is
   reset and by the benchmark so each shape starts from the same state. No
   emitted code depends on the map, so nothing needs retranslating. */
void hv_fastmem_map_reset(void) {
    for (int e = 0; e < 2; e++) {
        if (fm_map[e]) memset(fm_map[e], 0, HV_FASTMEM_MAP_BYTES);
        fm_fast_count[e] = 0;
        fm_set_active(e, 0);
    }
}

/* Whether new blocks should get the out-of-line fastmem check. The hot path
   never gets one; this is the go/no-go state of the probe, read at translation
   time. The test harness also uses it to check the gate is re-read on reset. */
int hv_fastmem_emit(void) {
    fm_ensure_gate();
    if (!fm_gate || !fm_jit) return 0;
    return __atomic_load_n(&fm_state, __ATOMIC_RELAXED) != FM_DISABLED;
}

int hv_fastmem_gate(void) {
    fm_ensure_gate();
    if (fm_gate && __atomic_load_n(&fm_log_pending, __ATOMIC_RELAXED)) {
        __atomic_store_n(&fm_log_pending, 0, __ATOMIC_RELAXED);
        if (!__atomic_load_n(&fm_log_done, __ATOMIC_RELAXED)) {
            __atomic_store_n(&fm_log_done, 1, __ATOMIC_RELEASE); /* first decision line */
            hv_fastmem_report(stderr);
        } else {
            /* Translation-time context: stdio is safe here, unlike
               fm_decision, which runs from the light refill path with guest
               SIMD live. The window is never closed once published; a later
               log line means another privilege level was verified, or the
               probe gave up. Say which, rather than claiming a re-enable. */
            int st = __atomic_load_n(&fm_state, __ATOMIC_RELAXED);
            fprintf(stderr, "fastmem: %s reason=%s window=0x%llx%s"
                            " in-window fills %u, wrong addend %u, not clean %u\n",
                    fm_log_go ? "ENABLED (a further level)" : "DISABLED", fm_reason(fm_log_reason),
                    (unsigned long long)__atomic_load_n(&fm_base, __ATOMIC_RELAXED),
                    !fm_log_go ? (st == FM_PROBING ? " (reprobing)" : " (off for good)") : "",
                    fm_lock_fills, fm_lock_mismatch, fm_lock_dirty);
        }
    }
    return fm_gate;
}

int hv_fastmem_trace(void) {
    fm_ensure_gate();
    return fm_trace;
}

static const char *fm_reason(int r) {
    switch (r) {
    case R_HEADROOM:  return "address-space headroom below 1 GB";
    case R_BUCKET:    return "linear window is not the dominant kernel-VA bucket";
    case R_NONLINEAR: return "non-linear in-window TLB fill";
    case R_DIRTY:     return "device/readonly/code/small/watch page in window";
    case R_MACHINE:   return "more than one machine in the process";
    case R_FLUSH:     return "the guest changed the mapping under the window";
    case R_TIMEOUT:   return "could not verify a linear window in time";
    default:          return "linear RAM window verified";
    }
}

/* One line, only ever printed with the gate on. */
void hv_fastmem_report(FILE *f) {
    fm_ensure_gate();
    if (!fm_gate) return; /* default: never any new output */
    int go = __atomic_load_n(&fm_log_go, __ATOMIC_RELAXED);
    if (!__atomic_load_n(&fm_decided, __ATOMIC_RELAXED)) {
        /* A short run may not have produced enough fills to conclude. Say so
           plainly rather than printing a stale/empty "verified" decision. */
        fprintf(f, "fastmem: DISABLED reason=undecided (not enough TLB fills to validate a linear window) fills=%u sites=%llu headroom=%dGB\n",
                fm_checks, (unsigned long long)hv_fastmem_sites, fm_headroom_gb);
        return;
    }
    int dom = -1;
    uint64_t best = 0;
    if (kva_on > 0)
        for (int i = 0; i < KVA_GBS; i++) if (kva_fills[i] > best) best = kva_fills[i], dom = i;
    if (go)
        fprintf(f, "fastmem: ENABLED window 0x%llx span=%lluGB addend=0x%llx levels=%s%s fills=%u sites=%llu headroom=%dGB kva_bucket=%d reason=%s\n",
                (unsigned long long)__atomic_load_n(&fm_base, __ATOMIC_RELAXED),
                (unsigned long long)(FM_SIZE >> 30),
                (unsigned long long)__atomic_load_n(&fm_addend, __ATOMIC_RELAXED),
                fm_el_live[0] ? "el0" : "", fm_el_live[1] ? "el1" : "",
                fm_log_streak, (unsigned long long)hv_fastmem_sites, fm_headroom_gb, dom, fm_reason(fm_log_reason));
    else
        fprintf(f, "fastmem: DISABLED reason=%s fills=%u streak=%u headroom=%dGB kva_bucket=%d sites=%llu\n",
                fm_reason(fm_log_reason), fm_checks, fm_log_streak, fm_headroom_gb, dom,
                (unsigned long long)hv_fastmem_sites);
    fprintf(f, "  fastmem out-of-line sites %llu (the hot path emits none)\n",
            (unsigned long long)hv_fastmem_cold_sites);
    /* Where the fills were: the busiest buckets by clean fills, so the next run
       can tell whether the window sits where the guest spends its time. */
    {
        uint32_t top[4] = {0, 0, 0, 0};
        for (int round = 0; round < 4; round++) {
            int best_i = -1;
            uint32_t best_v = 0;
            for (int i = 0; i < FM_BUCKETS; i++) {
                int taken = 0;
                for (int k = 0; k < round; k++) if (top[k] == (uint32_t)i) taken = 1;
                if (taken) continue;
                if (fm_buckets[i].traffic > best_v) best_v = fm_buckets[i].traffic, best_i = i;
            }
            if (best_i < 0) break;
            top[round] = (uint32_t)best_i;
            fprintf(f, "  fastmem bucket %d: base 0x%llx clean fills %u\n", best_i,
                    (unsigned long long)fm_buckets[best_i].base, fm_buckets[best_i].traffic);
        }
    }
}

/* A CPU joins the machine (or is reset): give it the window that is already
   published, if any. The window's base and addend never change once
   published, so a CPU that starts late still gets the same one. The map's
   pointer is always set: the JIT reads it on every access, and a map that
   says "nothing here" is what keeps the fast path off before the window is
   published. */
void hv_fastmem_attach(HvCpu *cpu) {
    uint64_t base = __atomic_load_n(&fm_base, __ATOMIC_RELAXED);
    for (int e = 0; e < 2; e++) {
        cpu->fm_map[e] = (uint64_t)(uintptr_t)fm_map[e];
        __atomic_store_n(&cpu->fm_active[e], fm_fast_count[e] ? 1 : 0, __ATOMIC_RELEASE);
        if (!base || !fm_el_live[e]) {
            __atomic_store_n(&cpu->fm_g14[e], HV_FASTMEM_OFF_G14, __ATOMIC_RELEASE);
            cpu->fm_addend[e] = 0;
            continue;
        }
        cpu->fm_addend[e] = fm_addend;
        __atomic_store_n(&cpu->fm_g14[e], base >> HV_TLB_PAGE_BITS, __ATOMIC_RELEASE);
    }
}

/* Publish one level's window. No libc here: this runs from tlb_fill, which the
   light refill path reaches with the guest's SIMD registers live. Every CPU
   gets the window in its own HvCpu, where the JIT reads it with x28: the
   check needs neither a literal nor a register of its own. The first granule
   goes last: the JIT reads it before the map, so a racing access sees the new
   map with the old granule (the check fails, the TLB path runs) and never the
   other way round (a new granule with a stale map). */
/* The JIT's first instruction reads fm_active: while no granule is fast the
   whole window check costs two instructions. Every CPU gets the gate, so a
   block emitted under one CPU sees the same answer when it runs on another. */
static void fm_set_active(int el, int on) {
    HvMachine *m = fm_machine;
    if (!m) return;
    for (int i = 0; i < m->ncpus; i++) {
        HvCpu *c = m->cpus[i];
        if (c) __atomic_store_n(&c->fm_active[el], (uint64_t)(on != 0), __ATOMIC_RELEASE);
    }
}

static void fm_publish(HvMachine *m, int el, uint64_t base, int64_t addend) {
    if (!m) return;
    for (int i = 0; i < m->ncpus; i++) {
        HvCpu *c = m->cpus[i];
        if (!c) continue;
        c->fm_addend[el] = addend;
        c->fm_map[el] = (uint64_t)(uintptr_t)fm_map[el];
        __atomic_store_n(&c->fm_g14[el], base >> HV_TLB_PAGE_BITS, __ATOMIC_RELEASE);
    }
}

static void fm_decision(int go, int reason) {
    fm_log_go = go;
    fm_log_reason = reason;
    fm_log_streak = fm_streak;
    __atomic_store_n(&fm_decided, 1, __ATOMIC_RELEASE);
    /* Every decision, not just the first: an ENABLED -> DISABLED transition
       happens later in the session (a range TLBI under the window invalidates
       it) and used to be silent, leaving the log saying "ENABLED" for the whole
       run. */
    __atomic_store_n(&fm_log_pending, 1, __ATOMIC_RELEASE);
    __atomic_store_n(&fm_state, go ? FM_ENABLED : FM_DISABLED, __ATOMIC_RELEASE);
}

/* Which window a fill belongs to. A hash of the window number, so the windows
   the guest uses spread over the buckets instead of aliasing: the old code
   took the low bits of the GB number, so a guest running above 64 GB landed in
   the same bucket as the one below it. */
static int fm_bucket_of(uint64_t va) {
    uint64_t gb = va >> HV_FASTMEM_SHIFT;
    return (int)((gb * 0x9e3779b97f4a7c15ull) >> 56) & (FM_BUCKETS - 1);
}

/* Record one TLB fill. Runs on the light path too, so: no libc, no SIMD.
   The fill's privilege level says which window it verifies: the same guest
   address can be mapped differently for EL0 and for EL1, so a window is only
   verified for the level whose fills proved it. */
static void fm_note(HvCpu *cpu, uint64_t va, const HvWalk *w, int el) {
    if (fm_gate != 1) return; /* initialized by hv_fastmem_gate() at translation time */
    if (__atomic_load_n(&fm_state, __ATOMIC_RELAXED) == FM_DISABLED) return;
    int e = el ? HV_FASTMEM_EL1 : HV_FASTMEM_EL0;
    /* The window we already verified: a re-probe may only re-confirm it. */
    uint64_t locked = __atomic_load_n(&fm_locked_base, __ATOMIC_RELAXED);
    int live = fm_el_live[0] || fm_el_live[1];
    fm_checks++;
    /* The budget only runs while no window is live. A live window is checked
       by the fills themselves -- a fill that disagrees with it drops that
       granule out of the map -- and the probe keeps running to verify the
       other privilege level. */
    if (!live && fm_checks >= FM_MAXCHECKS) { fm_decision(0, R_TIMEOUT); return; }

    uint64_t page_va = va & ~(uint64_t)PAGE_MASK;
    uint64_t page_pa = w->pa & ~(uint64_t)PAGE_MASK;
    uint64_t bucket = va & ~(FM_SIZE - 1); /* the window this fill belongs to */
    HvRam *ram = ram_of(cpu->m, w->pa);

    /* "clean": a page the fast path may legally read. A code page is clean
       (a load from code is a load from code), and so is a read-only one. */
    int clean = ram && w->r &&
                !cpu->m->watch_va && !cpu->m->watch_pa &&
                w->block_size >= (1ull << HV_TLB_PAGE_BITS) &&
                page_pa >= ram->pa && page_pa + PAGE_MASK + 1 - ram->pa <= ram->size;
    int64_t addend = clean ? (int64_t)((uintptr_t)(ram->host + (page_pa - ram->pa)) - page_va) : 0;
    int64_t K = (int64_t)(page_pa - page_va); /* PA == VA + K */

    int bi = fm_bucket_of(va);
    /* Where the clean fills land, counted over the sampling phase: the report
       prints the busiest buckets, so a run can tell whether the window sits
       where the guest spends its time. */
    uint32_t sample = fm_pick > 0 ? (uint32_t)fm_pick : FM_SAMPLE;
    if (fm_checks <= sample && clean) fm_buckets[bi].traffic++;
    /* A re-probe may only re-confirm the window that verified before:
       - a fill outside the locked window says nothing about it, so it must
         neither count nor open a bucket. The old code only redirected the
         bucket INDEX, so the first fill after a park (any VA, the guest
         kernel's own included) stored ITS base in the locked slot; the safety
         gate then refused that kernel-VA window and the fast path died for
         good (device log 2026-11-11: "DISABLED reason=linear window is not
         the dominant kernel-VA bucket ... (off for good)").
       - the bucket starts from the PUBLISHED window's addend, so a window
         whose mapping changed (the guest remapped it) cannot win: the probe
         keeps failing and the fast path stays off. */
    if (locked) {
        if (bucket != locked) return; /* outside the verified window: not our business */
        fm_lock_fills++;
        bi = fm_bucket_of(locked);
    } else if (fm_pick > 0) {
        /* The busiest 1 GB bucket competes: the default probe took whichever
           bucket first reached fm_need consecutive clean fills, which on this
           device picked 0x40000000 while guest PCs concentrate above
           0x100000000. The traffic counts only CLEAN fills: a bucket full of
           unreadable or device pages can never open a window, so counting
           those fills could pick a bucket that can never win and the probe
           would end in R_TIMEOUT with no window at all. */
        if (fm_checks <= (uint32_t)fm_pick) return; /* the sampling fills only count traffic */
        if (fm_probe_bucket < 0) {
            uint32_t best = 0;
            for (int i = 0; i < FM_BUCKETS; i++)
                if (fm_buckets[i].traffic > best) best = fm_buckets[i].traffic, fm_probe_bucket = i;
        }
        if (fm_probe_bucket >= 0 && bi != fm_probe_bucket) return;
    }
    FmBucket *b = &fm_buckets[bi];
    if (!b->used) {
        if (!clean) return; /* only a clean, linearly mapped page may open a window */
        if (locked) b->used = 1, b->base = locked, b->addend = fm_addend, b->K = fm_K, b->ram_pa = fm_ram_pa;
        else       b->used = 1, b->base = bucket, b->addend = addend, b->K = K, b->ram_pa = ram->pa;
        b->streak[0] = b->streak[1] = 0;
    } else {
        if (b->base != bucket) return;
        if (!clean || addend != b->addend || K != b->K || ram->pa != b->ram_pa) {
            if (locked) {
                /* Which of the two: a page that is not clean (a device page, a
                   small page) or one that maps with another addend (the window
                   is not linear after all)? They need different fixes. */
                if (!clean) fm_lock_dirty++; else fm_lock_mismatch++;
                /* The guest changed the mapping under a live window: that
                   granule leaves the map (fm_note_fill drops it), the window
                   itself stays. */
                return;
            }
            b->used = 0, b->streak[0] = b->streak[1] = 0; /* this window is not linear: drop it, keep probing */
            return;
        }
    }
    b->streak[e]++;
    if (b->streak[e] < (uint32_t)fm_need) return;

    /* This window has won, for this privilege level. */
    if (fm_el_live[e]) return; /* already published */
    /* An EL0 block must never reach a window that holds kernel memory: the
       kernel's own mapping is not the user space's. */
    if (e == HV_FASTMEM_EL0 && ((b->base >> 55) & 1)) return;
    if (__atomic_load_n(&fm_base, __ATOMIC_RELAXED) == 0) {
        /* The base is fixed at the first verification: after that it is
           IMMUTABLE -- a re-probe re-asserts the guard but never changes
           base/addend. This is what stops the window from bouncing between
           buckets on re-probe (the old code rewrote fm_base on every GO, so a
           concurrent re-probe could publish a different base). */
        __atomic_store_n(&fm_base, b->base, __ATOMIC_RELAXED);
        fm_addend = b->addend, fm_K = b->K, fm_ram_pa = b->ram_pa;
        fm_machine = cpu->m;
        __atomic_store_n(&hv_fastmem_win.base[0], b->base, __ATOMIC_RELAXED);
        __atomic_store_n(&hv_fastmem_win.base[1], b->base, __ATOMIC_RELAXED);
        __atomic_store_n(&hv_fastmem_win.addend[0], b->addend, __ATOMIC_RELAXED);
        __atomic_store_n(&hv_fastmem_win.addend[1], b->addend, __ATOMIC_RELAXED);
        uint64_t lb = __atomic_load_n(&fm_locked_base, __ATOMIC_RELAXED);
        if (!lb) __atomic_store_n(&fm_locked_base, b->base, __ATOMIC_RELEASE);
        if (fm_headroom_gb < 1) { fm_decision(0, R_HEADROOM); return; }
        /* Integrate HV_KVA_HIST: when it is on, the window's GB bucket must be
           where kernel fills concentrate, else a linear window elsewhere is not
           worth trusting. */
        if ((b->base >> 55) & 1 && kva_on > 0 && b->base >= KVA_BASE) {
            uint64_t gb = (b->base - KVA_BASE) >> kva_shift;
            int dom = -1;
            uint64_t best = 0;
            for (int i = 0; i < KVA_GBS; i++) if (kva_fills[i] > best) best = kva_fills[i], dom = i;
            if (dom >= 0 && gb < KVA_GBS && kva_fills[gb] < best) { fm_decision(0, R_BUCKET); return; }
        }
        /* Safety gate: a kernel-virtual-address window (bit 55 set) is never a clean
           linear RAM map unless HV_KVA_HIST explicitly validated it. Reject it
           unconditionally otherwise -- enabling one let guest kernel loads/stores
           bypass the software TLB with a single addend and corrupt host memory. */
        if ((b->base >> 55) & 1 && kva_on <= 0) { fm_decision(0, R_BUCKET); return; }
    }
    /* Publish it for this level. The first granule goes last: the JIT reads it
       before the map, so publishing the map first means a racing access sees
       the new map with the old granule (the check fails, the TLB path runs)
       and never the other way round (a new granule with a stale map, which
       would translate to the wrong host address). */
    fm_el_live[e] = 1;
    fm_publish(fm_machine, e, fm_base, fm_addend);
    fm_streak = b->streak[e];
    fm_log_go = 1;
    fm_log_reason = R_NONE;
    fm_log_streak = b->streak[e];
    __atomic_store_n(&fm_decided, 1, __ATOMIC_RELEASE);
    __atomic_store_n(&fm_log_pending, 1, __ATOMIC_RELEASE);
    __atomic_store_n(&fm_state, FM_ENABLED, __ATOMIC_RELEASE);
}

/* The window's map state for a guest address (for the tests). */
uint8_t hv_fastmem_map_state(int el, uint64_t va) {
    if (el < 0 || el > 1) return 0;
    uint8_t *map = fm_map[el];
    uint64_t base = __atomic_load_n(&fm_base, __ATOMIC_RELAXED);
    if (!map || !base) return 0;
    uint64_t page_va = va & ~(uint64_t)PAGE_MASK;
    if (page_va < base || page_va - base >= FM_SIZE) return 0;
    return map[(page_va - base) >> HV_TLB_PAGE_BITS] & HV_FASTMEM_STATE_MASK;
}

/* The window's map, after a real fill of a granule of it (fm_note_fill). The
   fast path is dearer than a TLB hit and cheaper than a walk, so it belongs
   where the TLB does not deliver: a granule has to miss it HV_FASTMEM_MISSES
   times before the fast path takes the granule over. The state says what the
   fast path may then do with it: a load (the page is RAM and readable), or a
   load and a store (it is writable as well: not read-only, not code, not
   watched). A store to a granule that is not writable keeps the software TLB,
   and with it the write tag that makes the store trap.

   The addend has to be the window's: the fast path computes host = va + addend,
   so a page that maps elsewhere must not be fast. It is dropped from the map
   and stays on the software TLB (the fill sees the disagreement every time,
   so it never comes back into the map).

   No libc here: this runs from tlb_fill, which the light refill path reaches
   with the guest's SIMD registers live. */
static void fm_note_fill(uint64_t va, const HvTlbEntry *e, int el) {
    if (fm_gate != 1) return;
    int lv = el ? HV_FASTMEM_EL1 : HV_FASTMEM_EL0;
    uint8_t *map = fm_map[lv];
    uint64_t base = __atomic_load_n(&fm_base, __ATOMIC_RELAXED);
    if (!map || !base) return;
    uint64_t page_va = va & ~(uint64_t)PAGE_MASK;
    if (page_va < base || page_va - base >= FM_SIZE) return; /* outside the window */
    uint32_t idx = (uint32_t)((page_va - base) >> HV_TLB_PAGE_BITS);
    uint8_t st = map[idx];
    if (st & HV_FASTMEM_STATE_MASK) return; /* already fast: nothing to add */
    if (e->addend != fm_addend) {
        /* The guest mapped this page somewhere else: the window's addend is
           wrong for it, so it stays on the software TLB for good. */
        __atomic_store_n(&map[idx], HV_FASTMEM_NONE, __ATOMIC_RELAXED);
        return;
    }
    uint32_t miss = (st >> 2) + 1;
    if (miss > 63) miss = 63;
    uint8_t perm = HV_FASTMEM_NONE;
    if (e->read_tag != HV_TLB_INVALID) perm = HV_FASTMEM_LOAD;
    if (e->write_tag != HV_TLB_INVALID) perm = HV_FASTMEM_STORE;
    if (perm == HV_FASTMEM_NONE) {
        /* Not readable (an execute-only page): the fast path may not touch
           it, but the counter still runs: the page may become readable. */
        __atomic_store_n(&map[idx], (uint8_t)(miss << 2), __ATOMIC_RELAXED);
        return;
    }
    if (miss < fm_misses_need) {
        /* Not yet: the TLB may still serve this granule. */
        __atomic_store_n(&map[idx], (uint8_t)(miss << 2), __ATOMIC_RELAXED);
        return;
    }
    __atomic_store_n(&map[idx], (uint8_t)(perm | (miss << 2)), __ATOMIC_RELAXED);
    if (++fm_fast_count[lv] == 1) fm_set_active(lv, 1);
}

/* A page of the window's RAM has become code: its granule loses the store
   permission. A load from code is a load from code, but a store to it has to
   trap, so that the JIT invalidates the code it cached from the page. */
static void fm_code_page(HvRam *ram, uint64_t pg) {
    uint64_t base = __atomic_load_n(&fm_base, __ATOMIC_RELAXED);
    if (!base || !fm_map[0]) return;
    if (ram->pa != fm_ram_pa) return; /* not the window's RAM */
    uint64_t page_pa = ram->pa + (pg << HV_TLB_PAGE_BITS);
    uint64_t page_va = page_pa - (uint64_t)fm_K; /* pa == va + K */
    if (page_va < base || page_va - base >= FM_SIZE) return;
    uint32_t idx = (uint32_t)((page_va - base) >> HV_TLB_PAGE_BITS);
    for (int lv = 0; lv < 2; lv++) {
        uint8_t st = fm_map[lv][idx];
        /* The byte holds the miss counter above the state: only the state is
           compared here. */
        if ((st & HV_FASTMEM_STATE_MASK) == HV_FASTMEM_STORE)
            __atomic_store_n(&fm_map[lv][idx], (uint8_t)((st & ~HV_FASTMEM_STATE_MASK) | HV_FASTMEM_LOAD),
                             __ATOMIC_RELAXED);
    }
}

/* Clear the map's granules in a range of guest addresses: the guest may have
   changed the mapping under them. The window itself stays: the other granules
   are unaffected, and the cleared ones are verified again by the next fill
   (which is a real page walk). libc is fine here: this runs from the TLBI
   paths, not from the light refill path. */
static void fm_clear_range(int lv, uint64_t va, uint64_t len) {
    uint8_t *map = fm_map[lv];
    uint64_t base = __atomic_load_n(&fm_base, __ATOMIC_RELAXED);
    if (!map || !base || !len) return;
    if (len >= FM_SIZE || va + len < va) { /* the whole window (or a wrapped range) */
        memset(map, 0, HV_FASTMEM_MAP_BYTES);
        fm_fast_count[lv] = 0;
        fm_set_active(lv, 0);
        return;
    }
    uint64_t lo = va & ~(uint64_t)PAGE_MASK;
    uint64_t hi = (va + len - 1) & ~(uint64_t)PAGE_MASK;
    if (lo < base) lo = base;
    if (hi >= base + FM_SIZE) hi = base + FM_SIZE - 1;
    if (lo > hi) return;
    uint32_t first = (uint32_t)((lo - base) >> HV_TLB_PAGE_BITS);
    uint32_t last = (uint32_t)((hi - base) >> HV_TLB_PAGE_BITS);
    /* Only the cleared span can lose fast granules: a range TLBI is frequent
       (macOS 27 sends hundreds a second), so scanning all 64 KB here would
       cost more than the flush itself. */
    uint32_t lost = 0;
    for (uint32_t i = first; i <= last; i++)
        if (map[i] & HV_FASTMEM_STATE_MASK) lost++;
    memset(map + first, 0, last - first + 1);
    if (lost) {
        fm_fast_count[lv] -= lost;
        if (!fm_fast_count[lv]) fm_set_active(lv, 0);
    }
}

/* Invalidation. The fastmem window's correctness depends on the page tables
   under it, and the map says which granules were verified. A TLBI that covers
   a granule of the window clears that granule's entry: the guest may have
   changed the mapping under it, and the window's addend would then be wrong
   for that page. The window is NOT closed: the other granules are unaffected,
   and the cleared one is verified again by the next fill.

   A whole-user flush (a process switch: TTBR0 changed) clears the user half
   of the map: the other address space maps its pages differently. The
   kernel's own window (a kernel VA) is not affected by it.

   A full flush of everything else only drops cached translations: the mapping
   under the window did not change, so the window stays. (The old build closed
   the window here, which is why it never outlived the first translated block:
   the window died in seconds under this guest's constant flushes, which is
   what made the fast path a net loss: the check was paid on every access
   while the window was almost never open.) */
static void fm_invalidate_all(int user_wide) {
    if (fm_gate != 1) return;
    int st = __atomic_load_n(&fm_state, __ATOMIC_RELAXED);
    if (st == FM_DISABLED) return;
    uint64_t base = __atomic_load_n(&fm_base, __ATOMIC_RELAXED);
    if (!base) return; /* still probing: a flush says nothing about the buckets */
    if (!user_wide) return; /* a full flush only drops cached translations */
    if ((base >> 55) & 1) return; /* a kernel window is not affected by a user flush */
    /* The user address space changed: the window's pages belong to the old
       one, and their host addend was that space's. */
    hv_fastmem_map_reset();
}

static void fm_invalidate_range(uint64_t va, uint64_t len) {
    if (fm_gate != 1) return;
    int st = __atomic_load_n(&fm_state, __ATOMIC_RELAXED);
    if (st == FM_DISABLED) return;
    uint64_t base = __atomic_load_n(&fm_base, __ATOMIC_RELAXED);
    if (!base) {
        /* Still probing: only a window that covers this range is affected. */
        for (int i = 0; i < FM_BUCKETS; i++) {
            FmBucket *b = &fm_buckets[i];
            if (!b->used) continue;
            uint64_t lo = b->base & 0x00ffffffffffffffull;
            uint64_t hi = lo + FM_SIZE;
            uint64_t v = va & 0x00ffffffffffffffull;
            if (v < hi && v + len > lo) {
                b->used = 0;
                b->streak[0] = b->streak[1] = 0;
                b->traffic = 0;
            }
        }
        return;
    }
    /* The guest may have remapped a page under the window: that granule
       leaves the map, and the probe verifies it again on the next fill. */
    fm_clear_range(HV_FASTMEM_EL0, va, len);
    fm_clear_range(HV_FASTMEM_EL1, va, len);
}

/* The shared region: the dyld shared cache, which macOS maps into every
   process at the same place (0x180000000..0x280000000). */
#define HV_SHARED_LO 0x180000000ull
#define HV_SHARED_SIZE 0x100000000ull
#define hv_shared_va(va) ((va - HV_SHARED_LO) < HV_SHARED_SIZE)

/* Does the guest map the shared region's pages the same way in every process?
   The branch cache's salt is per address space, so its entries for the shared
   region are thrown away on every process switch and made again (the device
   log: 172K/s of the light fills are in the shared region). One salt for the
   whole region would serve them all -- but only if the region really is the
   same everywhere, or a cached target would be another process's code.
   This watches the pages as they are filled and counts how often two address
   spaces mapped the same page to the same physical page (or to different
   ones). Only the fills that walk are seen: a page that comes back from a
   stash is not walked and tells nothing. */
static void shmap_note(HvCpu *cpu, uint64_t page_va, uint64_t page_pa) {
    HvPerCpu *p = cpu->pc_state;
    if (!p) return;
    HvMachine *m = cpu->m;
    int asid = current_asid(cpu);
    uint32_t i = (uint32_t)((page_va * 0x9e3779b97f4a7c15ull) >> 54); /* 1024 slots */
    struct HvShMap *e = &p->shmap[i];
    if (m && m->stats_interval) {
        m->stats.shmap[2]++;
        if (e->used && e->va == page_va && (int)e->asid != asid)
            m->stats.shmap[e->pa == page_pa ? 0 : 1]++;
    }
    e->va = page_va, e->pa = page_pa, e->asid = (uint32_t)asid, e->used = 1;
}

static void tlb_fill(HvCpu *cpu, uint64_t va, int el, const HvWalk *w) {
    FM_HOOK(fm_note(cpu, va, w, el)); /* before any early return, so device/small pages count too */
    if ((va >> 55) & 1) kva_note(va & ~(uint64_t)PAGE_MASK);
    if (w->block_size < (1ull << HV_TLB_PAGE_BITS)) return; /* smaller guest pages: slow path only */
    HvRam *ram = ram_of(cpu->m, w->pa);
    if (!ram) return;
    uint64_t page_pa = w->pa & ~PAGE_MASK;
    if (page_pa < ram->pa || page_pa + PAGE_MASK + 1 - ram->pa > ram->size) return;
    if (el == 0 && hv_shared_va(va)) shmap_note(cpu, va & ~(uint64_t)PAGE_MASK, page_pa);
    uint64_t pg = (page_pa - ram->pa) >> HV_TLB_PAGE_BITS;
    uint64_t page_va = va & ~PAGE_MASK;
    int table = hv_tlb_table(cpu, el);
    uint32_t slot = (uint32_t)(va >> HV_TLB_PAGE_BITS) & (HV_TLB_SIZE - 1);
    HvTlbEntry *e = hv_tlb_ent(cpu, slot, table);
    if (!((page_va >> 55) & 1)) {
        if (cpu->nuser_fills < HV_USER_FILLS) cpu->user_fills[cpu->nuser_fills] = (uint16_t)hv_tlb_code(slot, table);
        if (cpu->nuser_fills <= HV_USER_FILLS) cpu->nuser_fills++;
    } else {
        if (cpu->nkernel_fills < HV_KERNEL_FILLS) cpu->kernel_fills[cpu->nkernel_fills] = (uint16_t)hv_tlb_code(slot, table);
        if (cpu->nkernel_fills <= HV_KERNEL_FILLS) cpu->nkernel_fills++;
    }
    e->addend = (int64_t)((uint64_t)(uintptr_t)(ram->host + (page_pa - ram->pa)) - page_va);
    e->read_tag = w->r ? page_va - HV_TLB_ADJ : HV_TLB_INVALID;
    /* Writes to ROM or to pages we translated from take the slow path. */
    e->write_tag = w->w && !ram->readonly && !ram->code_pages[pg] ? page_va - HV_TLB_ADJ : HV_TLB_INVALID;
    /* A watched page takes the slow path for every write. */
    if (cpu->m->watch_va && (cpu->m->watch_va & ~PAGE_MASK & 0x00ffffffffffffffull) == (page_va & 0x00ffffffffffffffull))
        e->write_tag = HV_TLB_INVALID;
    if (cpu->m->watch_pa && (cpu->m->watch_pa & ~PAGE_MASK) == page_pa) e->write_tag = HV_TLB_INVALID;
    e->exec_tag = w->x ? hv_exec_key(page_va, e->addend) : HV_TLB_INVALID;
    if (e->write_tag != HV_TLB_INVALID) write_guard(cpu, ram, pg, hv_tlb_code(slot, table), e);
    /* HV_FASTMEM: the fill is a real page walk of this granule, so it is the
       map's chance to say what the fast path may do with it (see fm_note_fill). */
    FM_HOOK(fm_note_fill(va, e, el));
}

/* Walks that may fill the TLB are bracketed by the CPU's walk_seq (odd while
   one runs), so another CPU's TLBI can drop entries here itself and know no
   fill from an old page table raced it (hv_tlbi_drop_remote_va).
   Each walk logs the page it may fill first (walk_page), so a TLBI of another page need not count it as a race.
   HV_WALK_ANY: a process switch, which saves and restores many entries and the stashes. */
#define HV_WALK_ANY (~0ull)
#define WALK_LOG 8
#define WALK_PAGE_BITS 0x00ffffffffffc000ull /* by the low 56 bits, as drops compare tagged addresses */

static void walk_begin(HvCpu *cpu, uint64_t va) {
    HvPerCpu *p = cpu->pc_state;
    if (!p) return;
    uint32_t k = p->walk_seq >> 1; /* only this CPU moves it */
    /* The entry is walk k - WALK_LOG's too: a reader that sees it rewritten must also see walk_seq at 2k or past it.
       A release store (walks_elsewhere's acquire fence pairs with it; walk_end's release does not order a later store). */
    __atomic_store_n(&p->walk_page[k & (WALK_LOG - 1)], va == HV_WALK_ANY ? HV_WALK_ANY : va & WALK_PAGE_BITS, __ATOMIC_RELEASE);
    __atomic_add_fetch(&p->walk_seq, 1, __ATOMIC_SEQ_CST); /* after the log entry, as its release */
}

static void walk_end(HvCpu *cpu) {
    if (cpu->pc_state) __atomic_add_fetch(&cpu->pc_state->walk_seq, 1, __ATOMIC_RELEASE);
}

static HvRam *ram_of_host(HvMachine *m, const uint8_t *host);

uint32_t hv_mmu_access(HvCpu *cpu, uint64_t va, HvAccess acc, int el, uint64_t *pa) {
    /* The TLB entry first, as translated code trusts it: slow paths that are slow for another reason (a page's
       last bytes, the access kind) need no walk (macOS 27: 100-250K a second). */
    if (acc != HV_ACC_EXEC && cpu->m) {
        const HvTlbEntry *e = hv_tlb_ent(cpu, (uint32_t)(va >> HV_TLB_PAGE_BITS) & (HV_TLB_SIZE - 1), hv_tlb_table(cpu, el));
        uint64_t tag = acc == HV_ACC_WRITE ? e->write_tag : e->read_tag;
        if (tag != HV_TLB_INVALID && tag + HV_TLB_ADJ == (va & ~(uint64_t)PAGE_MASK)) {
            const uint8_t *host = (const uint8_t *)(uintptr_t)(va + (uint64_t)e->addend);
            HvRam *ram = ram_of_host(cpu->m, host);
            if (ram) {
                *pa = ram->pa + (uint64_t)(host - ram->host);
                return 0;
            }
        }
    }
    HvWalk w;
    walk_begin(cpu, va);
    hv_mmu_walk(cpu, va, acc, el, &w);
    if (!w.fsc) tlb_fill(cpu, va, el, &w);
    walk_end(cpu);
    if (w.fsc) return w.fsc;
    *pa = w.pa;
    return 0;
}

/* HV_WALK_LOG: whether target's walks that ran (or were running) while walk_seq went from s1 to s2 all filled pages
   outside the npages from va, so none can have refilled one of them from the old page tables. By its log of the last
   WALK_LOG walks (a process switch counts as every page). Without the knob, only "no walk at all" passes. */
static int walks_elsewhere(HvCpu *target, uint32_t s1, uint32_t s2, uint64_t va, uint64_t npages) {
    if (s1 == s2 && !(s1 & 1)) return 1;
    if (!hv_knob[HV_K_WALKLOG]) return 0;
    HvPerCpu *p = target->pc_state;
    uint32_t k1 = s1 >> 1, k2 = (s2 + 1) >> 1; /* walks k1 .. k2 - 1 */
    if (k2 - k1 > WALK_LOG) return 0;
    uint64_t lo = va & WALK_PAGE_BITS, span = npages << HV_TLB_PAGE_BITS;
    for (uint32_t k = k1; k != k2; k++) {
        uint64_t pg = __atomic_load_n(&p->walk_page[k & (WALK_LOG - 1)], __ATOMIC_RELAXED);
        if (pg == HV_WALK_ANY || ((pg - lo) & 0x00ffffffffffffffull) < span) return 0;
    }
    /* and no later walk wrote over an entry while it was read: walk k1 + WALK_LOG writes k1's entry once walk_seq is
       2 (k1 + WALK_LOG), before it goes odd */
    __atomic_thread_fence(__ATOMIC_ACQUIRE);
    uint32_t s3 = __atomic_load_n(&p->walk_seq, __ATOMIC_SEQ_CST);
    if ((s3 >> 1) - k1 >= WALK_LOG) return 0;
    if (target->m->stats_interval) target->m->stats.race_other_page++;
    return 1;
}

int hv_tlbi_drop_remote_va(HvCpu *target, uint64_t va, int asid) {
    FM_HOOK(fm_invalidate_range(va, 1)); /* another CPU's TLBI may have changed this VA's mapping */
    walk_cache_drop_va(target, va, -1); /* and the page table under it */
    HvPerCpu *p = target->pc_state;
    uint32_t s1 = __atomic_load_n(&p->walk_seq, __ATOMIC_SEQ_CST);
    /* mid-walk: it may be about to fill from the old table, unless the walk is of another page (and not a switch's) */
    if ((s1 & 1) && !walks_elsewhere(target, s1, s1, va, 1)) { if (target->m->stats_interval) target->m->stats.race_kind[0]++; return 0; }
    uint32_t c1 = __atomic_load_n(&p->ijc_seq, __ATOMIC_SEQ_CST);
    if (c1 & 1) { if (target->m->stats_interval) target->m->stats.race_kind[1]++; return 0; } /* caching a block it may have looked up through the old mapping */
    if (!((va >> 55) & 1)) stash_drop_va(p, va, asid);
    uint32_t idx = (va >> HV_TLB_PAGE_BITS) & (HV_TLB_SIZE - 1);
    int fetched = 0; /* the target may be running code from the page: it must leave and look again */
    for (int t = 0; t < 3; t++) { /* the slot whatever its tag byte, as hv_tlb_flush_va_asid does */
        HvTlbEntry *e = hv_tlb_ent(target, idx, t);
        uint64_t x = __atomic_load_n(&e->exec_tag, __ATOMIC_RELAXED);
        if (x != HV_TLB_INVALID && ((hv_exec_key(x, e->addend) ^ va) & 0x00ffffffffffc000ull) == 0) fetched = 1;
        __atomic_store_n(&e->read_tag, HV_TLB_INVALID, __ATOMIC_RELAXED);
        __atomic_store_n(&e->write_tag, HV_TLB_INVALID, __ATOMIC_RELAXED);
        __atomic_store_n(&e->exec_tag, HV_TLB_INVALID, __ATOMIC_RELAXED);
    }
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    /* Its cached branch targets in the page too: a cache fill checks the TLB
       entry first (hv_ijc_fill_checked), so one after this sees it gone, and one
       during it changed ijc_seq. */
    if (!ijc_drop_va(target, va, asid, 1)) return -1; /* only target can do it: no use trying again */
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    int ok = walks_elsewhere(target, s1, __atomic_load_n(&p->walk_seq, __ATOMIC_SEQ_CST), va, 1) && /* no fill of it in between */
             __atomic_load_n(&p->ijc_seq, __ATOMIC_SEQ_CST) == c1;
    if (!ok) {
        if (target->m->stats_interval) target->m->stats.race_kind[2]++;
    } else if (fetched) {
        hv_cpu_kick(target);
    }
    return ok;
}

/* hv_tlbi_drop_remote_va for npages pages from va at once (big range TLBIs, HV_RANGE_DROP): one pass over the
   stashes instead of one per page, then each page's TLB slots and cached branch targets, all inside one
   walk_seq/ijc_seq window. Same answers: 1 done, 0 raced (try again), -1 only the target can do it. */
static void stash_drop_range(HvPerCpu *p, uint64_t va, uint64_t npages, int asid);

int hv_tlbi_drop_remote_range(HvCpu *target, uint64_t va, uint64_t npages, int asid) {
    /* HV_FASTMEM: a remote range TLBI can change the window's mapping. The
       single-page sibling (hv_tlbi_drop_remote_va) already closes it; this one
       did not. */
    FM_HOOK(fm_invalidate_range(va, npages << HV_TLB_PAGE_BITS));
    walk_cache_drop(target, va, npages << HV_TLB_PAGE_BITS, -1); /* and the page tables under it */
    HvPerCpu *p = target->pc_state;
    uint32_t s1 = __atomic_load_n(&p->walk_seq, __ATOMIC_SEQ_CST);
    if ((s1 & 1) && !walks_elsewhere(target, s1, s1, va, npages)) { if (target->m->stats_interval) target->m->stats.race_kind[0]++; return 0; }
    uint32_t c1 = __atomic_load_n(&p->ijc_seq, __ATOMIC_SEQ_CST);
    if (c1 & 1) { if (target->m->stats_interval) target->m->stats.race_kind[1]++; return 0; }
    if (!((va >> 55) & 1)) stash_drop_range(p, va, npages, asid);
    int fetched = 0;
    for (uint64_t i = 0; i < npages && i < HV_TLB_SIZE; i++) { /* past HV_TLB_SIZE pages the slots come round again */
        uint32_t idx = (uint32_t)((va >> HV_TLB_PAGE_BITS) + i) & (HV_TLB_SIZE - 1);
        for (int t = 0; t < 3; t++) {
            HvTlbEntry *e = hv_tlb_ent(target, idx, t);
            uint64_t x = __atomic_load_n(&e->exec_tag, __ATOMIC_RELAXED);
            /* the slot whatever its tag, as for one page; fetched if it holds code from the range */
            if (x != HV_TLB_INVALID) {
                uint64_t off = ((hv_exec_key(x, e->addend) & 0x00ffffffffffc000ull) - (va & 0x00ffffffffffc000ull)) & 0x00ffffffffffffffull;
                if (off < (npages << HV_TLB_PAGE_BITS)) fetched = 1;
            }
            __atomic_store_n(&e->read_tag, HV_TLB_INVALID, __ATOMIC_RELAXED);
            __atomic_store_n(&e->write_tag, HV_TLB_INVALID, __ATOMIC_RELAXED);
            __atomic_store_n(&e->exec_tag, HV_TLB_INVALID, __ATOMIC_RELAXED);
        }
    }
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    for (uint64_t i = 0; i < npages; i++)
        if (!ijc_drop_va(target, va + (i << HV_TLB_PAGE_BITS), asid, 1)) return -1;
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    int ok = walks_elsewhere(target, s1, __atomic_load_n(&p->walk_seq, __ATOMIC_SEQ_CST), va, npages) &&
             __atomic_load_n(&p->ijc_seq, __ATOMIC_SEQ_CST) == c1;
    if (!ok) {
        if (target->m->stats_interval) target->m->stats.race_kind[2]++;
    } else if (fetched) {
        hv_cpu_kick(target);
    }
    return ok;
}

const uint32_t *hv_mmu_fetch(HvCpu *cpu, uint64_t va, uint64_t *pa, uint32_t *avail) {
    if (va & 3) {
        hv_raise_sync(cpu, HV_EC_PC_ALIGN, 0, va, va);
        return NULL;
    }
    HvTlbEntry *t = hv_tlb_ent(cpu, (va >> HV_TLB_PAGE_BITS) & (HV_TLB_SIZE - 1), hv_tlb_table(cpu, cpu->el));
    if (t->exec_tag == hv_exec_key(va & ~PAGE_MASK, t->addend)) {
        uint8_t *host = (uint8_t *)(uintptr_t)(va + t->addend);
        for (int i = 0; i < cpu->m->nram; i++) {
            HvRam *r = &cpu->m->ram[i];
            if ((uint64_t)(host - r->host) < r->size) {
                *pa = r->pa + (uint64_t)(host - r->host);
                *avail = (uint32_t)(((1ull << HV_TLB_PAGE_BITS) - (va & PAGE_MASK)) / 4);
                return (const uint32_t *)host;
            }
        }
    }
    HvWalk w;
    cpu->m->stats.fetch_walks++;
    walk_begin(cpu, va);
    hv_mmu_walk(cpu, va, HV_ACC_EXEC, cpu->el, &w);
    if (!w.fsc) tlb_fill(cpu, va, cpu->el, &w);
    walk_end(cpu);
    if (w.fsc) {
        hv_raise_abort(cpu, 1, va, w.fsc, 0, w.s1ptw, va);
        return NULL;
    }
    uint64_t chunk = w.block_size < (1ull << HV_TLB_PAGE_BITS) ? w.block_size : 1ull << HV_TLB_PAGE_BITS;
    uint64_t left = chunk - (va & (chunk - 1));
    const uint32_t *p = hv_phys_ptr(cpu->m, w.pa, 4);
    if (!p) {
        hv_raise_abort(cpu, 1, va, HV_FSC_EXTERNAL, 0, 0, va);
        return NULL;
    }
    HvRam *ram = hv_ram_lookup(cpu->m, w.pa);
    uint64_t ram_left = ram->size - (w.pa - ram->pa);
    if (left > ram_left) left = ram_left;
    *pa = w.pa;
    *avail = (uint32_t)(left / 4);
    return p;
}

/* A TLB miss in translated code, before the full helper: walk and fill, and
   say whether the fast path will now succeed (0) or the helper must do the
   access (a fault, device memory, a write to a code page, an unusual spot in
   the page). Called by hv_helper_thunk with the guest's SIMD registers live,
   so nothing here may use them (see read_desc). flags: bit 0 write, bits 2..1
   the TLB table (0 EL0 or unprivileged, 1 EL1, 2 EL1 with PAN), bits 8..3 bytes - 1. */
/* HV_FASTMEM: on a TLB miss, a granule the map has already verified needs no
   page walk. This is the whole fast path now. The JIT's software-TLB check
   runs first, so a guest that hits its TLB -- almost every access in a real
   macOS guest -- pays nothing at all for fastmem; only a miss comes here.
   That is what makes fastmem a net win instead of a per-access tax.

   A granule becomes "fast" only after a few real walks (fm_note_fill), so
   the first misses of a page still verify the page tables; later misses are
   served from the map. A range TLBI drops the granule from the map, so the
   next miss walks again.

   No libc: hv_tlb_refill reaches this from translated code with the guest's
   SIMD registers live. */
static int fm_fast_refill(HvCpu *cpu, uint64_t va, int write, int table, uint32_t bytes) {
    if (table == 2) return 0; /* PAN: the access may be forbidden, let the walk decide */
    int lv = table ? HV_FASTMEM_EL1 : HV_FASTMEM_EL0;
    uint8_t *map = fm_map[lv];
    uint64_t base = __atomic_load_n(&fm_base, __ATOMIC_RELAXED);
    if (!map || !base) return 0;
    uint64_t page_va = va & ~(uint64_t)PAGE_MASK;
    if (page_va < base || page_va - base >= FM_SIZE) return 0;
    if ((va & PAGE_MASK) + bytes > (1ull << HV_TLB_PAGE_BITS)) return 0; /* crosses a granule */
    uint32_t idx = (uint32_t)((page_va - base) >> HV_TLB_PAGE_BITS);
    uint8_t st = map[idx] & HV_FASTMEM_STATE_MASK;
    if (st == HV_FASTMEM_NONE || (write && st != HV_FASTMEM_STORE)) return 0;
    uint64_t page_pa = page_va + (uint64_t)fm_K; /* PA == VA + K inside the window */
    HvRam *ram = ram_of(cpu->m, page_pa);
    if (!ram || ram->pa != fm_ram_pa) return 0;
    uint64_t pg = (page_pa - ram->pa) >> HV_TLB_PAGE_BITS;
    if (pg >= ram->npages) return 0;
    int64_t addend = (int64_t)((uint64_t)(uintptr_t)(ram->host + (page_pa - ram->pa)) - page_va);
    if (addend != fm_addend) return 0; /* remapped: the next real walk drops this granule */
    uint32_t slot = (uint32_t)(va >> HV_TLB_PAGE_BITS) & (HV_TLB_SIZE - 1);
    HvTlbEntry *e = hv_tlb_ent(cpu, slot, table);
    /* The flush lists are filled exactly as tlb_fill does: a whole-user flush
       has to be able to find this entry. */
    if (!((page_va >> 55) & 1)) {
        if (cpu->nuser_fills < HV_USER_FILLS) cpu->user_fills[cpu->nuser_fills] = (uint16_t)hv_tlb_code(slot, table);
        if (cpu->nuser_fills <= HV_USER_FILLS) cpu->nuser_fills++;
    } else {
        if (cpu->nkernel_fills < HV_KERNEL_FILLS) cpu->kernel_fills[cpu->nkernel_fills] = (uint16_t)hv_tlb_code(slot, table);
        if (cpu->nkernel_fills <= HV_KERNEL_FILLS) cpu->nkernel_fills++;
    }
    e->addend = addend;
    e->read_tag = page_va - HV_TLB_ADJ;
    e->write_tag = st == HV_FASTMEM_STORE ? page_va - HV_TLB_ADJ : HV_TLB_INVALID;
    e->exec_tag = HV_TLB_INVALID; /* an instruction fetch must still walk */
    if (e->write_tag != HV_TLB_INVALID) write_guard(cpu, ram, pg, hv_tlb_code(slot, table), e);
    if (fm_trace) cpu->fm_hits++;
    return 1;
}

int hv_tlb_refill(HvCpu *cpu, uint64_t va, uint32_t flags) {
    int write = flags & 1, table = (flags >> 1) & 3;
    uint32_t bytes = ((flags >> 3) & 63) + 1;
    int el = table ? 1 : 0;
    uint64_t off = va & PAGE_MASK;
    if (off + bytes > PAGE_MASK + 1) return 1; /* crosses into the next page: the helper */
    /* In the page, but where the fast check cannot pass (it allows HV_TLB_ADJ
       bytes of every access, so a small one in a page's last HV_TLB_ADJ bytes
       misses): a refill would come straight back here. */
    if (bytes <= HV_TLB_ADJ + 1 && off + HV_TLB_ADJ > PAGE_MASK) return 1;
    /* HV_FASTMEM: a verified granule needs no walk. On success the TLB entry
       is filled, so the retry below finds it and the access runs inline. */
    if (fm_hooks_on && fm_fast_refill(cpu, va, write, table, bytes)) {
        HvTlbEntry *e = hv_tlb_ent(cpu, (va >> HV_TLB_PAGE_BITS) & (HV_TLB_SIZE - 1), table);
        uint64_t tag = write ? e->write_tag : e->read_tag;
        if (cpu->m->stats_interval) cpu->m->stats.refills++;
        return tag != HV_TLB_INVALID && tag + HV_TLB_ADJ == (va & ~(uint64_t)PAGE_MASK) ? 0 : 1;
    }
    if (fm_hooks_on && fm_trace) cpu->fm_misses++;
    HvWalk w;
    walk_begin(cpu, va);
    hv_mmu_walk(cpu, va, write ? HV_ACC_WRITE : HV_ACC_READ, el, &w);
    if (!w.fsc) tlb_fill(cpu, va, el, &w);
    walk_end(cpu);
    if (w.fsc) return 1;
    HvTlbEntry *e = hv_tlb_ent(cpu, (va >> HV_TLB_PAGE_BITS) & (HV_TLB_SIZE - 1), table);
    uint64_t tag = write ? e->write_tag : e->read_tag;
    if (cpu->m->stats_interval) cpu->m->stats.refills++;
    return tag != HV_TLB_INVALID && tag + HV_TLB_ADJ == (va & ~(uint64_t)PAGE_MASK) ? 0 : 1;
}

/* Put block b in this CPU's indirect-branch cache under its VA (b->va must be in
   the half its flags say: kernel blocks, kernel VAs). */
void hv_ijc_fill(HvCpu *cpu, HvBlock *b) {
    HvMachine *m = cpu->m;
    HvPerCpu *pcs = cpu->pc_state;
    int kernel = b->flags & HV_BLOCK_EL1;
    uint64_t *t = pcs->ijc + (size_t)(b->flags & (HV_IJC_TABLES - 1)) * (HV_IJC_TABLE_BYTES / 8);
    uint64_t tag = b->va ^ cpu->ijc_salt[kernel];
    uint64_t *ent = t + (size_t)hv_ijc_index(tag) * 2;
    if (ent[0] != tag && ent[0]) ent[2] = ent[0], ent[3] = ent[1]; /* way 0's goes to way 1 (over this one's, if there) */
    ent[0] = tag;
    ent[1] = (uint64_t)(uintptr_t)b->code;
    pcs->ijc_tables_used |= 1u << (b->flags & (HV_IJC_TABLES - 1));
    {   /* the page's hint: which piece has a target now */
        uint64_t key = ((b->va & ~(uint64_t)PAGE_MASK) ^ cpu->ijc_salt[kernel]) | 1, bit = 1ull << ((b->va >> 8) & 63);
        __typeof__(pcs->ijc_hint[0][0]) *h = &pcs->ijc_hint[kernel][hint_slot(key)];
        if (h->key == key) h->bits |= bit;
        else if (!h->key) h->bits = bit, __atomic_store_n(&h->key, key, __ATOMIC_RELEASE);
        else if (h->key != ~0ull) h->bits = ~0ull, __atomic_store_n(&h->key, ~0ull, __ATOMIC_RELEASE);
    }
    /* The filters below are per page: the next fill is mostly in the same one. */
    uint64_t pkey = (b->va & ~(uint64_t)PAGE_MASK) ^ cpu->ijc_salt[kernel] ^ 1;
    if (pcs->last_fill[kernel] == pkey) return;
    if (!kernel) {
        hv_ucode_add(cpu, b->va);
        uint32_t h = (uint32_t)(b->va >> HV_TLB_PAGE_BITS) & 0xffff;
        pcs->ijc_pages[0][h >> 6] |= 1ull << (h & 63);
        uint32_t ch = (uint32_t)(b->va >> 25) & 255, cid = (uint32_t)(cpu->ijc_salt[0] >> 48); /* the id after any reset in ucode_add */
        pcs->cid_chunks[cid][ch >> 6] |= 1ull << (ch & 63);
    }
    uint32_t k = hv_ijc_key(b->va, cpu->ijc_salt[kernel]);
    if (!(pcs->ijc_keyed[k >> 6] >> (k & 63) & 1)) {
        pcs->ijc_keyed[k >> 6] |= 1ull << (k & 63);
        if (++pcs->ijc_keyed_count > (1u << 17)) { /* an eighth full: start the cache and the filter over */
            m->stats.reset_why[6]++;
            hv_ijc_reset(cpu, 0);
            hv_ijc_reset(cpu, 1);
            memset(pcs->ijc_keyed, 0, sizeof pcs->ijc_keyed);
            pcs->ijc_keyed_count = 0;
        }
    }
    pcs->last_fill[kernel] = (b->va & ~(uint64_t)PAGE_MASK) ^ cpu->ijc_salt[kernel] ^ 1; /* the salt after any reset above */
}

/* An indirect-branch cache miss in translated code, before the dispatcher: if
   the target's block already exists (found through this CPU's TLB and the
   block hash), cache it and return its code for the thunk to jump to; else 0
   and the dispatcher does it. Called by hv_ijc_thunk with the guest's SIMD
   registers live (see read_desc), so nothing that could reach libc runs: a
   fill that would reset the cache's filters goes to the dispatcher instead.
   flags: the block flags the branch was translated under (the target's too). */
/* Does this CPU's TLB (the table for flags) map b's page where b came from? */
static int tlb_maps_block(HvCpu *cpu, const HvBlock *b) {
    int table = !(b->flags & HV_BLOCK_EL1) ? 0 : (b->flags & HV_BLOCK_PAN) ? 2 : 1;
    const HvTlbEntry *e = hv_tlb_ent(cpu, (b->va >> HV_TLB_PAGE_BITS) & (HV_TLB_SIZE - 1), table);
    uint64_t page_va = b->va & ~(uint64_t)PAGE_MASK, page_pa = b->pa & ~(uint64_t)PAGE_MASK;
    return __atomic_load_n(&e->exec_tag, __ATOMIC_RELAXED) == hv_exec_key(page_va, e->addend) &&
           (uint64_t)e->addend == (uint64_t)(uintptr_t)(b->ram->host + (page_pa - b->ram->pa)) - page_va;
}

/* The dispatcher caching a block it found for va: only while the TLB still
   says va is there, inside ijc_seq, so another CPU's TLBI can drop this CPU's
   cached targets itself (hv_tlbi_drop_remote_va). */
/* Note on b's physical page the VA page it is cached under (the page's code changing then drops just those targets,
   hv_invalidate_code), then check b is still current. Both read-modify-writes and the load are sequentially
   consistent, against the generation bump and the note's exchange there: either the change sees this note, or this
   sees the new generation and caches nothing. */
static int ijc_note_page(const HvBlock *b) {
    HvRam *r = b->ram;
    if (!r || !r->ijc_va) return 1;
    uint64_t pg = (b->pa - r->pa) >> HV_TLB_PAGE_BITS, v = (b->va & ~(uint64_t)PAGE_MASK) | 2;
    uint64_t *slot = &r->ijc_va[pg];
    uint64_t old = __atomic_load_n(slot, __ATOMIC_RELAXED);
    /* Noted already (v, or ~0): what this read saw is what the next change's exchange sees first, so that change
       drops this target too (its request reaches this CPU after the fill). Else noted here, in the order. */
    while (old != v && old != ~0ull)
        if (__atomic_compare_exchange_n(slot, &old, old ? ~0ull : v, 0, __ATOMIC_SEQ_CST, __ATOMIC_RELAXED)) break;
    return __atomic_load_n(&r->page_gen[pg], __ATOMIC_SEQ_CST) == b->gen;
}

void hv_ijc_drop_code_page(HvCpu *cpu, uint64_t v) {
    ret_new(cpu, 0);
    ret_new(cpu, 1);
    if (v == 1 || !cpu->pc_state) return;
    uint64_t page = v & ~(uint64_t)PAGE_MASK;
    int kernel = (page >> 55) & 1;
    if (kernel) {
        ijc_clear_page(cpu, page, 1, cpu->ijc_salt[1], 1);
        return;
    }
    if (current_asid(cpu) < 0) {
        ijc_clear_page(cpu, page, 0, cpu->ijc_salt[0], 1);
        return;
    }
    if (cpu->nasid_log > HV_ASID_LOG) { /* the ids given out are not all known: start the user half over */
        hv_ijc_reset(cpu, 0);
        return;
    }
    /* Every live process id that cached a target in the page (the (id, page) set says which). */
    for (uint32_t k = 0; k < cpu->nasid_log; k++) {
        uint32_t cid = cpu->asid_cid[cpu->asid_log[k]];
        if (cid && ucode_has(cpu->pc_state, cid, page)) ijc_clear_page(cpu, page, 0, (uint64_t)cid << 48, 1);
    }
}

int hv_ijc_fill_checked(HvCpu *cpu, HvBlock *b) {
    HvPerCpu *p = cpu->pc_state;
    if (!p) {
        hv_ijc_fill(cpu, b);
        return 1;
    }
    if (!ijc_note_page(b)) return 0;
    __atomic_add_fetch(&p->ijc_seq, 1, __ATOMIC_SEQ_CST);
    int ok = tlb_maps_block(cpu, b);
    if (ok) hv_ijc_fill(cpu, b);
    __atomic_add_fetch(&p->ijc_seq, 1, __ATOMIC_RELEASE);
    return ok;
}

static void *ijc_resolve(HvCpu *cpu, uint64_t va, uint32_t flags);

void *hv_ijc_resolve(HvCpu *cpu, uint64_t va, uint32_t flags) {
    return ijc_resolve(cpu, va, flags);
}

static void *ijc_resolve(HvCpu *cpu, uint64_t va, uint32_t flags) {
    HvMachine *m = cpu->m;
    HvPerCpu *pcs = cpu->pc_state;
    int kernel = flags & HV_BLOCK_EL1;
#define FAIL(k) do { if (m->stats_interval) m->stats.light_fail[k]++; return 0; } while (0)
    if (!m->chain || va == m->stop_pc || va == m->stop_pc2 || (int)((va >> 55) & 1) != kernel || (va & 3)) FAIL(0);
    if (pcs->ijc_keyed_count >= (1u << 17) || pcs->ucode_count + 1 >= (1u << HV_UCODE_BITS) / 2) FAIL(1);
    int table = !kernel ? 0 : (flags & HV_BLOCK_PAN) ? 2 : 1;
    HvTlbEntry *e = hv_tlb_ent(cpu, (va >> HV_TLB_PAGE_BITS) & (HV_TLB_SIZE - 1), table);
    if (e->exec_tag != hv_exec_key(va & ~(uint64_t)PAGE_MASK, e->addend)) {
        /* Not in the TLB (a process switch, or another page took the slot):
           walk for it here, as hv_tlb_refill does for data. A fault is for the
           dispatcher to take. */
        HvWalk w;
        walk_begin(cpu, va);
        hv_mmu_walk(cpu, va, HV_ACC_EXEC, kernel ? 1 : 0, &w);
        if (!w.fsc) tlb_fill(cpu, va, kernel ? 1 : 0, &w);
        walk_end(cpu);
        if (w.fsc || e->exec_tag != hv_exec_key(va & ~(uint64_t)PAGE_MASK, e->addend)) FAIL(2);
        if (m->stats_interval) m->stats.light_walks++;
    }
    const uint8_t *host = (const uint8_t *)(uintptr_t)(va + (uint64_t)e->addend);
    HvRam *ram = NULL;
    for (int i = 0; i < m->nram; i++)
        if ((uint64_t)(host - m->ram[i].host) < m->ram[i].size) ram = &m->ram[i];
    if (!ram) return 0;
    uint64_t pa = ram->pa + (uint64_t)(host - ram->host);
    uint32_t gen = __atomic_load_n(&ram->page_gen[(pa - ram->pa) >> HV_TLB_PAGE_BITS], __ATOMIC_ACQUIRE);
    /* This CPU's small cache in front of the block hash first (as the dispatcher's lookup). */
    uint32_t j = (uint32_t)((va >> 2) ^ (va >> 18) ^ ((uint64_t)flags << 13)) & ((1u << HV_JC_BITS) - 1);
    HvBlock *b = pcs->jc[j].va == va ? pcs->jc[j].b : NULL;
    if (!(b && b->pa == pa && b->flags == flags && b->gen == gen)) {
        b = hv_block_find(m, hv_block_hash(va, pa, flags, gen, m->hash_mask), va, pa, flags, gen);
        if (!b) FAIL(3);
#undef FAIL
        pcs->jc[j].va = va, pcs->jc[j].b = b;
    }
    if (m->stats_interval) { /* what the fill replaces, as the dispatcher counts it */
        uint64_t *t = pcs->ijc + (size_t)(b->flags & (HV_IJC_TABLES - 1)) * (HV_IJC_TABLE_BYTES / 8);
        uint64_t tag = b->va ^ cpu->ijc_salt[kernel];
        uint64_t old = t[(size_t)hv_ijc_index(tag) * 2];
        int k = !old ? 0 : (old >> 48) != (tag >> 48) ? 1 : 2;
        if (k == 1) {
            uint32_t c = (uint32_t)(old >> 48);
            if (!(kernel ? (c ^ 0xffff) == cpu->kernel_gen : cpu->asid_cid[cpu->cid_asid[c]] == c)) k = 3;
        }
        m->stats.light_kind[k]++;
        m->stats.ijc_light++;
        if (!kernel) m->stats.light_region[hv_shared_va(va) ? 0 : 1]++;
    }
    /* Cached only while the TLB still maps it, inside ijc_seq (see hv_ijc_fill_checked). */
    if (!hv_ijc_fill_checked(cpu, b)) return 0;
    return b->code;
}

/* ---- user TLB entries kept across process switches (HvTlbStash) ---- */

/* The stashes holding an address space, by ASID: the guest switches address
   space tens of thousands of times a second and a TLBI names an ASID, so the
   stashes of an ASID are found through their bucket and not by looking at
   every stash. The stashes are in buckets by a hash of the ASID (each stash
   holds the address space's own TTBR0, so it knows its ASID), so the buckets
   stay even however the guest numbers its processes. An ASID can name several
   address spaces (xnu gives one hardware ASID to more than one), so a bucket
   can hold several of them. */
#define STASH_BUCKET(asid) ((((uint32_t)(asid) * 0x9E3779B1u) >> 24) & (HV_STASH_BUCKETS - 1))
#define STASH_ASID(s) ((uint32_t)((s)->ttbr0 >> 48))

/* How many stashes to use: all of them by default. HV_STASHES=N uses fewer, for
   an A/B on the device: the stash has to hold the address spaces of the
   processes the guest runs (a browser has dozens), but each one costs memory
   (a stash holds up to HV_STASH_CAP entries). */
static int stash_count(void) {
    static int n = -1;
    if (n < 0) {
        n = HV_STASHES;
        const char *s = getenv("HV_STASHES");
        if (s) {
            int v = atoi(s);
            if (v > 0 && v < HV_STASHES) n = v;
        }
    }
    return n;
}

static void stash_unlink(HvPerCpu *p, int i) {
    uint32_t b = p->stash_bucket[i];
    uint16_t prev = 0xffff;
    for (uint16_t j = p->stash_head[b], bn = 0; j != 0xffff && bn < HV_STASHES; prev = j, j = p->stash_next[j], bn++)
        if (j == (uint16_t)i) {
            if (prev == 0xffff) p->stash_head[b] = p->stash_next[j];
            else p->stash_next[prev] = p->stash_next[j];
            break;
        }
    p->stash_next[i] = 0xffff;
}

static void stash_link(HvPerCpu *p, int i, uint16_t asid) {
    stash_unlink(p, i); /* it is in one bucket at a time */
    uint32_t b = STASH_BUCKET(asid);
    p->stash_bucket[i] = (uint8_t)b;
    p->stash_next[i] = p->stash_head[b];
    p->stash_head[b] = (uint16_t)i;
}

/* Forget the stashed entries of address space asid (-1: all). Other CPUs call
   this on the target's stashes too, between reading and rechecking its
   walk_seq: saves and restores run inside walk_begin/walk_end, so a TLBI that
   races one of them falls back to waiting for the target. */
static void stash_drop(HvPerCpu *p, int asid) {
    if (asid >= 0) {
        for (uint16_t i = p->stash_head[STASH_BUCKET(asid)], bn = 0; i != 0xffff && bn < HV_STASHES; i = p->stash_next[i], bn++)
            if (STASH_ASID(&p->stash[i]) == (uint32_t)asid) __atomic_add_fetch(&p->stash[i].gen, 1, __ATOMIC_SEQ_CST);
        return;
    }
    for (int i = 0; i < stash_count(); i++) {
        uint64_t t = __atomic_load_n(&p->stash[i].ttbr0, __ATOMIC_SEQ_CST);
        if (t) __atomic_add_fetch(&p->stash[i].gen, 1, __ATOMIC_SEQ_CST);
    }
}

/* Forget the stashed entries for the pages in [lo, lo+span) of one stash. */
static void stash_drop_span(HvTlbStash *s, uint64_t lo, uint64_t span) {
    uint32_t n = __atomic_load_n(&s->n, __ATOMIC_RELAXED);
    if (n > HV_STASH_CAP) n = HV_STASH_CAP;
    for (uint32_t k = 0; k < n; k++) {
        HvTlbEntry *e = &s->ent[k];
        uint64_t rt = __atomic_load_n(&e->read_tag, __ATOMIC_RELAXED), wt = __atomic_load_n(&e->write_tag, __ATOMIC_RELAXED),
                 xt = __atomic_load_n(&e->exec_tag, __ATOMIC_RELAXED);
        if (rt == HV_TLB_INVALID && wt == HV_TLB_INVALID && xt == HV_TLB_INVALID) continue;
        uint64_t tag = rt != HV_TLB_INVALID ? rt + HV_TLB_ADJ : xt != HV_TLB_INVALID ? hv_exec_key(xt, e->addend) : wt + HV_TLB_ADJ;
        if ((((tag & 0x00ffffffffffffffull & ~(uint64_t)PAGE_MASK) - lo) & 0x00ffffffffffffffull) >= span) continue;
        __atomic_store_n(&e->read_tag, HV_TLB_INVALID, __ATOMIC_RELAXED);
        __atomic_store_n(&e->write_tag, HV_TLB_INVALID, __ATOMIC_RELAXED);
        __atomic_store_n(&e->exec_tag, HV_TLB_INVALID, __ATOMIC_RELAXED);
    }
}

/* Forget the stashed entries for va's page in address space asid (-1: all). Other CPUs do this to
   the target's stashes too, under the same walk_seq check as stash_drop; they only ever write tags
   (never an addend), so a restore racing it reads each entry whole or with a tag gone. */
static void stash_drop_va(HvPerCpu *p, uint64_t va, int asid) {
    uint64_t pg = va & 0x00ffffffffffffffull & ~(uint64_t)PAGE_MASK; /* tagged addresses: by the low 56 bits */
    if (asid >= 0) {
        /* Only the stashes of that address space: the guest sends thousands of
           these a second and each one walks a stash's entries. */
        for (uint16_t i = p->stash_head[STASH_BUCKET(asid)], bn = 0; i != 0xffff && bn < HV_STASHES; i = p->stash_next[i], bn++)
            if (STASH_ASID(&p->stash[i]) == (uint32_t)asid) stash_drop_span(&p->stash[i], pg, (uint64_t)PAGE_MASK + 1);
        return;
    }
    for (int i = 0; i < stash_count(); i++) {
        HvTlbStash *s = &p->stash[i];
        uint64_t t = __atomic_load_n(&s->ttbr0, __ATOMIC_SEQ_CST);
        if (!t) continue;
        stash_drop_span(s, pg, (uint64_t)PAGE_MASK + 1);
    }
}

/* stash_drop_va for npages pages from va, in one pass. */
static void stash_drop_range(HvPerCpu *p, uint64_t va, uint64_t npages, int asid) {
    uint64_t lo = va & 0x00ffffffffffffffull & ~(uint64_t)PAGE_MASK, span = npages << HV_TLB_PAGE_BITS;
    if (asid >= 0) {
        for (uint16_t i = p->stash_head[STASH_BUCKET(asid)], bn = 0; i != 0xffff && bn < HV_STASHES; i = p->stash_next[i], bn++)
            if (STASH_ASID(&p->stash[i]) == (uint32_t)asid) stash_drop_span(&p->stash[i], lo, span);
        return;
    }
    for (int i = 0; i < stash_count(); i++) {
        HvTlbStash *s = &p->stash[i];
        uint64_t t = __atomic_load_n(&s->ttbr0, __ATOMIC_SEQ_CST);
        if (!t) continue;
        stash_drop_span(s, lo, span);
    }
}

void hv_tlb_stash_drop(HvCpu *cpu, int asid) {
    if (cpu->pc_state) stash_drop(cpu->pc_state, asid);
}

/* How many stashes are holding an address space: the working set of processes
   whose user TLB entries are kept across a switch. It says whether there are
   enough stashes: if this is at the limit and switches are missing their
   stash, the processes are losing their TLB and walking the page tables
   again. */
int hv_stash_live(HvMachine *m) {
    int n = 0;
    for (int c = 0; c < HV_MAX_CPUS; c++)
        for (int i = 0; i < stash_count(); i++)
            if (m->percpu[c].stash[i].ttbr0) n++;
    return n;
}

static int user_entry(const HvTlbEntry *e) {
    if (e->read_tag == HV_TLB_INVALID && e->exec_tag == HV_TLB_INVALID && e->write_tag == HV_TLB_INVALID) return 0;
    uint64_t tag = e->read_tag != HV_TLB_INVALID ? e->read_tag + HV_TLB_ADJ : e->exec_tag != HV_TLB_INVALID ? hv_exec_key(e->exec_tag, e->addend) : e->write_tag + HV_TLB_ADJ;
    return !((tag >> 55) & 1);
}

static HvRam *ram_of_host(HvMachine *m, const uint8_t *host) {
    for (int i = 0; i < m->nram; i++)
        if ((uint64_t)(host - m->ram[i].host) < m->ram[i].size) return &m->ram[i];
    return NULL;
}

/* HV_SWITCH_FLUSH=2 (checking): every entry this CPU holds, in its TLB and in the stashes it would bring back, walked again
   in its own address space. Returns how many no longer match the page tables (a walk fault, or another page), so that
   a whole-TLB flush that is left out would have dropped something the guest expects gone. A cleared access flag alone
   is counted apart (stats) and not as out of date: xnu ages pages with its own TLBIs. */
int hv_tlb_check_all(HvCpu *cpu) {
    HvMachine *m = cpu->m;
    HvPerCpu *p = cpu->pc_state;
    uint64_t ttbr0 = cpu->ttbr0_el1;
    int bad = 0;
    static int told;
    for (int pass = -1; pass < (p ? HV_STASHES : 0); pass++) {
        /* The stash passes walk with cpu->ttbr0_el1 set to the stash's: inside a walk of any page, so another CPU's
           TLBI meanwhile (which reads it for the running ASID, ijc_drop_va) counts as raced and is left to this CPU. */
        if (pass == 0) walk_begin(cpu, HV_WALK_ANY);
        uint32_t n = 3 * HV_TLB_SIZE;
        const HvTlbStash *s = NULL;
        if (pass >= 0) {
            s = &p->stash[pass];
            uint64_t t = __atomic_load_n(&s->ttbr0, __ATOMIC_ACQUIRE);
            if (!t || __atomic_load_n(&s->gen, __ATOMIC_ACQUIRE) != s->saved_gen) continue; /* would not be brought back */
            n = s->n > HV_STASH_CAP ? HV_STASH_CAP : s->n;
            cpu->ttbr0_el1 = t;
        }
        for (uint32_t k = 0; k < n; k++) {
            const HvTlbEntry *e;
            int table;
            if (!s) table = (int)(k / HV_TLB_SIZE), e = hv_tlb_ent(cpu, k % HV_TLB_SIZE, table);
            else table = hv_tlb_tmajor ? s->slot[k] >> HV_TLB_BITS : s->slot[k] & 3, e = &s->ent[k];
            uint64_t rt = e->read_tag, wt = e->write_tag, xt = e->exec_tag;
            if (rt == HV_TLB_INVALID && wt == HV_TLB_INVALID && xt == HV_TLB_INVALID) continue;
            uint64_t va = rt != HV_TLB_INVALID ? rt + HV_TLB_ADJ : wt != HV_TLB_INVALID ? wt + HV_TLB_ADJ : hv_exec_key(xt, e->addend);
            if (s && (va >> 55) & 1) continue; /* stashes hold the user half only */
            HvWalk w;
            hv_mmu_walk(cpu, va, rt != HV_TLB_INVALID || wt != HV_TLB_INVALID ? HV_ACC_READ : HV_ACC_EXEC, table ? 1 : 0, &w);
            if (m->stats_interval) m->stats.flush_check_entries++;
            const char *why = NULL;
            if (w.fsc >= HV_FSC_ACCESS(0) && w.fsc <= HV_FSC_ACCESS(3)) {
                if (m->stats_interval) m->stats.flush_check_af++;
                continue;
            }
            if (w.fsc >= HV_FSC_PERMISSION(0) && w.fsc <= HV_FSC_PERMISSION(3)) continue; /* PAN or EL: not about where the page is */
            if (w.fsc) why = "no mapping";
            else {
                uint64_t page_pa = w.pa & ~(uint64_t)PAGE_MASK;
                const uint8_t *host = (const uint8_t *)(uintptr_t)(va + (uint64_t)e->addend);
                HvRam *ram = ram_of_host(m, host);
                if (!ram || ram->pa + (uint64_t)(host - ram->host) != page_pa) why = "another page";
            }
            if (why) {
                bad++;
                if (told++ < 16)
                    fprintf(stderr, "hengevm: switch-flush check: %s entry (table %d, va %llx, ttbr0 %llx) is out of date: %s (fsc %x)\n",
                            s ? "stashed" : "live", table, (unsigned long long)va, (unsigned long long)cpu->ttbr0_el1, why, w.fsc);
            }
        }
        cpu->ttbr0_el1 = ttbr0;
    }
    cpu->ttbr0_el1 = ttbr0;
    if (p) walk_end(cpu);
    if (m->stats_interval) {
        m->stats.flush_checked++;
        if (bad) m->stats.flush_check_bad++;
    }
    return bad;
}

/* TTBR0 went from old to now (a process switch): keep old's user entries
   aside, drop them from the TLB, and bring back now's if they were kept and no
   TLBI touched them since. */
void hv_tlb_switch_user(HvCpu *cpu, uint64_t old, uint64_t now) {
    FM_HOOK(fm_invalidate_all(1)); /* a TTBR0 switch re-points a user-VA fastmem window */
    HvPerCpu *p = cpu->pc_state;
    HvMachine *m = cpu->m;
    if (old == now) return; /* the same address space: a TLB tagged by ASID would keep everything too */
    if (!p || current_asid(cpu) < 0 || m->watch_va || m->watch_pa || m->no_stash) {
        hv_tlb_flush_user(cpu);
        return;
    }
    walk_begin(cpu, HV_WALK_ANY);
    m->stats.tlb_flushes++;
    uint32_t n = cpu->nuser_fills;
    cpu->nuser_fills = 0;
    HvTlbStash *s = NULL;
    if (old) {
        /* The stash for this address space, found through its bucket (the
           guest switches address space tens of thousands of times a second,
           so looking through every stash is too slow once there are many).
           An ASID can name several address spaces, so the bucket is walked
           and the TTBR0 checked. */
        uint16_t asid = (uint16_t)(old >> 48);
        for (uint16_t i = p->stash_head[STASH_BUCKET(asid)], bn = 0; i != 0xffff && bn < HV_STASHES; i = p->stash_next[i], bn++)
            if (p->stash[i].ttbr0 == old) { s = &p->stash[i]; break; }
        if (!s) {
            /* No stash for it: take an empty one, else one whose entries a
               TLBI has already invalidated, else the least recently used
               one, and give it this address space. */
            int free_i = -1;
            int ns = stash_count();
            for (int i = 0; i < ns; i++) {
                if (!p->stash[i].ttbr0) { free_i = i; break; }
            }
            if (free_i < 0) {
                /* A stale one first: its entries are already invalid, so
                   nothing is lost by giving its slot to another address
                   space. A process that exits leaves its stash behind for
                   good (nothing ever asks for it again), and those are what
                   fill the stash up: the device log 2026-11-13 had every
                   stash of every CPU full and displacing a live one 185
                   times a second. */
                for (int i = 0; i < ns; i++) {
                    if (!p->stash[i].ttbr0) continue;
                    if (__atomic_load_n(&p->stash[i].gen, __ATOMIC_RELAXED) != p->stash[i].saved_gen) { free_i = i; break; }
                }
                if (free_i >= 0 && m->stats_interval) m->stats.stash_stale_use++;
            }
            if (free_i < 0) {
                free_i = 0;
                for (int i = 1; i < ns; i++)
                    if (p->stash[i].used < p->stash[free_i].used) free_i = i;
                /* It was still holding another address space's entries: that
                   process lost its TLB and will walk the page tables again. */
                if (m->stats_interval) m->stats.stash_evict++;
            }
            s = &p->stash[free_i];
            stash_link(p, free_i, asid); /* it may have held another address space */
        }
        __atomic_store_n(&s->ttbr0, old, __ATOMIC_SEQ_CST);
        s->saved_gen = __atomic_load_n(&s->gen, __ATOMIC_SEQ_CST);
        s->used = ++p->stash_clock;
        if (m->stats_interval) m->stats.stash_saves++;
    }
    uint32_t k = 0;
    if (n <= HV_USER_FILLS) {
        /* The stash holds HV_STASH_CAP entries but the fill list can be
           longer (a browser's process touches many pages). Keep the most
           recent ones: they are the pages the process is working on now,
           and the ones it will ask for first when it comes back. All of
           them are flushed, saved or not: leaving one behind would give the
           new address space a stale translation (a page of the old process,
           read as the new one's). */
        uint32_t keep_from = n > HV_STASH_CAP ? n - HV_STASH_CAP : 0;
        for (uint32_t i = 0; i < n; i++) {
            uint16_t code = cpu->user_fills[i];
            HvTlbEntry *e = &cpu->tlb[0] + code;
            if (!user_entry(e)) continue; /* the slot may hold a kernel page by now */
            if (s && i >= keep_from && k < HV_STASH_CAP) {
                s->slot[k] = code;
                s->ent[k++] = *e;
            }
            memset(e, 0x80, sizeof *e);
        }
    } else {
        for (uint32_t i = 0; i < HV_TLB_SIZE; i++)
            for (int t = 0; t < 3; t++)
                if (user_entry(hv_tlb_ent(cpu, i, t))) memset(hv_tlb_ent(cpu, i, t), 0x80, sizeof(HvTlbEntry));
    }
    if (s) s->n = k;

    /* The stash for the address space we are switching into, found through its
       bucket (the guest switches address space tens of thousands of times a
       second, so looking through every stash is too slow once there are many). */
    uint16_t now_asid = (uint16_t)(now >> 48);
    HvTlbStash *r = NULL;
    uint16_t ridx = 0xffff;
    for (uint16_t i = p->stash_head[STASH_BUCKET(now_asid)], bn = 0; i != 0xffff && bn < HV_STASHES; i = p->stash_next[i], bn++)
        if (p->stash[i].ttbr0 == now) { r = &p->stash[i]; ridx = i; break; }
    if (r) {
        int fresh = __atomic_load_n(&r->gen, __ATOMIC_SEQ_CST) == r->saved_gen;
        /* The stash is free now: it holds nothing, so it leaves the bucket. */
        stash_unlink(p, ridx);
        __atomic_store_n(&r->ttbr0, 0, __ATOMIC_SEQ_CST); /* used up either way: the live TLB has them now */
        if (!fresh) {
            if (m->stats_interval) m->stats.stash_stale++;
        } else {
        /* Writable entries: all their hints, one fence, then each page's code check (write_guard, batched: one fence per
           switch instead of one per entry; every entry is in place before the fence and checked after it). */
        uint16_t pend[HV_STASH_CAP];
        HvRam *pend_ram[HV_STASH_CAP];
        uint32_t npend = 0;
        for (uint32_t j = 0; j < r->n; j++) {
            const HvTlbEntry *from = &r->ent[j];
            if (from->read_tag == HV_TLB_INVALID && from->write_tag == HV_TLB_INVALID && from->exec_tag == HV_TLB_INVALID)
                continue; /* its page had a TLBI while it was put aside (stash_drop_va) */
            HvTlbEntry *e = &cpu->tlb[0] + r->slot[j];
            *e = *from;
            cpu->user_fills[cpu->nuser_fills++] = r->slot[j];
            if (e->write_tag != HV_TLB_INVALID) {
                const uint8_t *host = (const uint8_t *)(uintptr_t)(from->write_tag + HV_TLB_ADJ + from->addend);
                HvRam *ram = ram_of_host(m, host);
                if (!ram) e->write_tag = HV_TLB_INVALID;
                else {
                    write_hint(cpu, ram, (uint64_t)(host - ram->host) >> HV_TLB_PAGE_BITS, r->slot[j]);
                    /* Keep the ram: the check below needs it again, and looking it
                       up is a scan over the machine's regions. */
                    pend_ram[npend] = ram;
                    pend[npend++] = (uint16_t)j;
                }
            }
        }
        if (npend) __atomic_thread_fence(__ATOMIC_SEQ_CST);
        for (uint32_t q = 0; q < npend; q++) {
            const HvTlbEntry *from = &r->ent[pend[q]];
            const uint8_t *host = (const uint8_t *)(uintptr_t)(from->write_tag + HV_TLB_ADJ + from->addend);
            HvRam *ram = pend_ram[q];
            if (ram && __atomic_load_n(&ram->code_pages[(uint64_t)(host - ram->host) >> HV_TLB_PAGE_BITS], __ATOMIC_RELAXED))
                (&cpu->tlb[0] + r->slot[pend[q]])->write_tag = HV_TLB_INVALID;
        }
        if (m->stats_interval) m->stats.stash_hits++;
        if (m->stats_interval) m->stats.stash_entries += r->n;
        }
    } else if (m->stats_interval) {
        /* No stash for this address space: it was evicted (or it was never
           switched out here), so its TLB is gone and the guest walks the
           page tables again for every page it touches. */
        m->stats.stash_miss++;
    }
    walk_end(cpu);
}
