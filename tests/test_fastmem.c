/* The fastmem benchmark and its correctness checks: does the linear-RAM fast
   path make the guest's memory accesses faster or slower, and does it stay
   correct?

   The guest runs with the MMU on and its data buffer mapped *linearly*: the
   guest VA and the guest PA of the buffer differ by a constant, so one 1 GB
   window covers the whole buffer and a fastmem window can be verified at
   runtime. That is the best case for the fast path: every access is inside
   the window.

   The shapes timed:
     fm_stream: every access is on a new page, so the software TLB misses
                every time (the case a window is meant to win);
     fm_read:   the same, loads only;
     fm_write:  the same, stores only;
     fm_mid:    a working set that fits the software TLB but not the cache
                (the case the TLB serves);
     fm_hot:    the same page over and over (the case a window can only tie).

   Run it twice to compare: with and without HV_FASTMEM=1. The correctness
   checks need the fast path to have taken a granule over, so they want
   HV_FASTMEM_MISSES=1 (the granule is fast after one miss).
*/
#include "harness.h"

#include <mach/mach_time.h>
#include <execinfo.h>
#include <signal.h>
#include <sys/ucontext.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "mmu.h"

static HvMachine *g_m;
static HvCpu *g_cpu;
static void dump_jit(void);
static void dump_bt(void);

static void on_bus(int sig, siginfo_t *si, void *uc) {
    (void)sig;
    ucontext_t *ucp = (ucontext_t *)uc;
    uintptr_t pc = (uintptr_t)ucp->uc_mcontext->__ss.__pc;
    char buf[512];
    int n = snprintf(buf, sizeof buf, "\nSIGBUS at host address %p, pc %p\n", si->si_addr, (void *)pc);
    write(2, buf, n);
    if (g_m)
        for (int i = 0; i < g_m->nblocks; i++) {
            HvBlock *b = &g_m->blocks[i];
            uint32_t *end = i + 1 < g_m->nblocks ? g_m->blocks[i + 1].code : g_m->jit.base + g_m->jit.used;
            if ((uint32_t *)pc >= b->code && (uint32_t *)pc < end) {
                n = snprintf(buf, sizeof buf, "  in block guest va %llx, %u insns, host words %zu, offset %zu\n",
                             (unsigned long long)b->va, b->ninsns, (size_t)(end - b->code),
                             (size_t)((uint32_t *)pc - b->code));
                write(2, buf, n);
                break;
            }
        }
    if (g_cpu) {
        char b2[256];
        int k = snprintf(b2, sizeof b2, "  guest pc %llx exit insn %08x sp %llx x0 %llx x6 %llx\n",
                         (unsigned long long)g_cpu->pc, g_cpu->exit_insn, (unsigned long long)g_cpu->sp,
                         (unsigned long long)g_cpu->x[0], (unsigned long long)g_cpu->x[6]);
        write(2, b2, k);
    }
    dump_jit();
    dump_bt();
    _exit(3);
}

static void dump_jit(void) {
    if (!g_m) return;
    FILE *f = fopen("jit.bin", "wb");
    if (!f) return;
    fwrite(g_m->jit.base, 1, g_m->jit.used, f);
    fclose(f);
    char buf[256];
    int n = snprintf(buf, sizeof buf, "  jit base %p used %zu\n", (void *)g_m->jit.base, g_m->jit.used);
    write(2, buf, n);
}

static void dump_bt(void) {
    void *bt[32];
    int n = backtrace(bt, 32);
    char **syms = backtrace_symbols(bt, n);
    for (int i = 0; i < n && syms; i++) {
        char buf[512];
        int k = snprintf(buf, sizeof buf, "  bt %d %s\n", i, syms[i]);
        write(2, buf, k);
    }
}

DECLARE_PROGRAM(fm_stream);
DECLARE_PROGRAM(fm_read);
DECLARE_PROGRAM(fm_write);
DECLARE_PROGRAM(fm_mid);
DECLARE_PROGRAM(fm_hot);
DECLARE_PROGRAM(fm_touch);
DECLARE_PROGRAM(fm_load1);
DECLARE_PROGRAM(fm_store1);
extern const char fastmem_programs_begin[], fastmem_programs_finish[];

static const TestProgram programs[] = {TEST_PROGRAM(fm_stream), TEST_PROGRAM(fm_read), TEST_PROGRAM(fm_write),
                                       TEST_PROGRAM(fm_mid), TEST_PROGRAM(fm_hot)};

#define DATA_SIZE (512u << 20) /* 512 MB: one 1 GB window covers all of it, and
                                   the software TLB (16384 entries of 16 KB) cannot
                                   hold it, so every access misses and walks */
#define STACK_SIZE 65536
#define PT_SIZE (4 * 1024 * 1024)
#define DATA_PA 0x200000000ull   /* the buffer's guest PA (away from the host addresses) */
#define DATA_VA 0x40000000ull    /* and its guest VA: 1 GB-aligned, so a window can start here */
#define PT_PA 0x30000000ull
/* Pages inside the window that the correctness checks use: far enough from the
   buffer's start that the timing shapes do not touch them. */
#define TEST_VA (DATA_VA + (256ull << 20))

static uint8_t *data, *stack, *pt;
static uint64_t ttbr0, pt_next;

static uint64_t *pt_host(uint64_t pa) { return (uint64_t *)(pt + (pa - PT_PA)); }

static uint64_t pt_alloc(void) {
    uint64_t pa = PT_PA + pt_next;
    pt_next += 16384;
    memset(pt_host(pa), 0, 16384);
    return pa;
}

/* Map the page at va; ro = 0 gives EL1 read-write, ro = 1 EL1 read-only (the
   AP bits are 10, so a store to it must fault). */
static void map_page_ro(uint64_t va, uint64_t pa, int ro) {
    uint64_t table = ttbr0;
    for (int level = 0; level < 3; level++) {
        int shift = 14 + 11 * (3 - level);
        uint64_t *e = &pt_host(table)[(va >> shift) & 0x7ff];
        if (!(*e & 1)) *e = pt_alloc() | 3;
        table = *e & 0x0000ffffffffc000ull;
    }
    /* page, AttrIndx 0 (normal), AP=00 (EL1 RW) or AP=10 (EL1 RO), inner
       shareable, AF */
    pt_host(table)[(va >> 14) & 0x7ff] = pa | 3 | 3u << 8 | 1u << 10 | (ro ? 2u << 6 : 0);
}

static void map_page(uint64_t va, uint64_t pa) { map_page_ro(va, pa, 0); }

/* Take the page at va out of the page tables (the guest's munmap). */
static void unmap_page(uint64_t va) {
    uint64_t table = ttbr0;
    for (int level = 0; level < 3; level++) {
        int shift = 14 + 11 * (3 - level);
        uint64_t *e = &pt_host(table)[(va >> shift) & 0x7ff];
        if (!(*e & 1)) return;
        table = *e & 0x0000ffffffffc000ull;
    }
    pt_host(table)[(va >> 14) & 0x7ff] = 0;
}

static void map_range(uint64_t va, uint64_t pa, uint64_t size) {
    for (uint64_t off = 0; off < size; off += 16384) map_page(va + off, pa + off);
}

static void build_page_tables(void) {
    pt_next = 0;
    ttbr0 = pt_alloc();
    uint64_t code = (uint64_t)(uintptr_t)fastmem_programs_begin;
    map_range(code, code, fastmem_programs_finish - fastmem_programs_begin);
    map_range((uint64_t)(uintptr_t)stack, (uint64_t)(uintptr_t)stack, STACK_SIZE);
    map_range(DATA_VA, DATA_PA, DATA_SIZE); /* the buffer: linear, PA - VA is constant */
}

static void mmu_on(HvCpu *cpu) {
    cpu->mair_el1 = 0xff;
    cpu->tcr_el1 = 16 | 2u << 14 | 1u << 23 | 5ull << 32; /* T0SZ 16, TG0 16K, EPD1, IPS 48 bits */
    cpu->ttbr0_el1 = ttbr0;
    cpu->sctlr_el1 |= 1 | 1u << 2 | 1u << 12;            /* M, C, I */
    static int done;
    if (!done) done = 1, hv_tlb_flush(cpu); /* a flush invalidates the window: do it once */
}

static double now_ms(void) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * tb.numer / tb.denom / 1e6;
}

/* ---- the correctness checks ----------------------------------------------
   The fast path computes host = va + addend for an access in the window, so
   it must never serve an access the guest may not make: a page that is not
   mapped, a read-only page the guest writes to, a page that has become code.
   Each check maps a page inside the window, lets the fast path take its
   granule over (a real page walk, then a miss), breaks the mapping the way
   the guest would, and touches the page again: the check must still hold. */

static const TestProgram touch_program = TEST_PROGRAM(fm_touch);
static const TestProgram load1_program = TEST_PROGRAM(fm_load1);
static const TestProgram store1_program = TEST_PROGRAM(fm_store1);

/* Run a program with x14 = addr. Returns the exit reason. */
static int run_at(const TestProgram *p, uint64_t addr, uint64_t x4, HvCpu *jit) {
    static HvCpu init;
    memset(&init, 0, sizeof init);
    seed_cpu(&init, addr, (uint64_t)(uintptr_t)stack + STACK_SIZE / 2);
    init.x[0] = DATA_VA;
    init.x[12] = DATA_SIZE / 16384;
    init.x[13] = 1024;
    init.x[14] = addr;
    init.x[4] = x4;
    g_cpu = jit;
    if (run_jit(g_m, p, &init, jit, mmu_on) == 0) return HV_EXIT_HALT;
    return (int)jit->exit_reason;
}

/* Let the fast path take the granule of va over: every run misses the TLB
   (it is flushed in between), and after HV_FASTMEM_MISSES misses the granule
   is fast. Returns the map's state for it. */
static int promote(uint64_t va, HvCpu *jit) {
    /* The window itself is published after a run of clean fills (FM_NEED of
       them), so the loop goes on until the map says the granule is fast. */
    for (int i = 0; i < 5000; i++) {
        run_at(&touch_program, va, 0, jit);
        hv_tlb_flush(jit); /* so the next run misses too */
        int st = hv_fastmem_map_state(HV_FASTMEM_EL1, va);
        if (st) return st;
    }
    return 0;
}

static int fails;

static void check(const char *name, int ok, const char *detail) {
    printf("  %-34s %s%s%s\n", name, ok ? "ok" : "FAILED", ok ? "" : ": ", ok ? "" : detail);
    if (!ok) fails++;
}

static void correctness(HvCpu *jit) {
    char detail[128];
    /* The map's state itself only exists with the fast path on; the faults
       the guest must take hold either way. */
    const char *gate = getenv("HV_FASTMEM");
    int fm_on = !(gate && strcmp(gate, "0") == 0);

    /* A page inside the window that the guest takes away: the fast path must
       not serve it any more, so the access faults as it should. */
    uint64_t va = TEST_VA;
    map_page(va, DATA_PA + (va - DATA_VA));
    int st = promote(va, jit);
    snprintf(detail, sizeof detail, "the map's state is %d", st);
    if (fm_on) check("the granule became fast", st != 0, detail);
    unmap_page(va);
    hv_tlb_flush_va_page(jit, va, -1); /* the guest invalidates the mapping it changed */
    int lr = run_at(&load1_program, va, 0, jit);
    snprintf(detail, sizeof detail, "the exit reason is %d", lr);
    check("an unmapped page faults", lr == HV_EXIT_EXCEPTION, detail);

    /* A read-only page: a store to it must fault, so the fast path must not
       serve stores to it. */
    va = TEST_VA + 16384;
    map_page_ro(va, DATA_PA + (va - DATA_VA), 1);
    hv_tlb_flush_va_page(jit, va, -1);
    st = promote(va, jit);
    snprintf(detail, sizeof detail, "the map's state is %d", st);
    if (fm_on) check("the read-only granule is load-only", st == HV_FASTMEM_LOAD, detail);
    int sr = run_at(&store1_program, va, 0, jit);
    snprintf(detail, sizeof detail, "the exit reason is %d", sr);
    check("a store to a read-only page faults", sr == HV_EXIT_EXCEPTION, detail);

    /* A page that has become code: a store to it must not take the fast
       path, or the JIT would not invalidate the code it cached from the page.
       The emulator marks the page as code when it translates from it; the
       test does the same through the emulator's own entry point. */
    va = TEST_VA + 32768;
    map_page(va, DATA_PA + (va - DATA_VA));
    hv_tlb_flush_va_page(jit, va, -1);
    promote(va, jit);
    snprintf(detail, sizeof detail, "the map's state is %d", hv_fastmem_map_state(HV_FASTMEM_EL1, va));
    if (fm_on) check("the granule is writable", hv_fastmem_map_state(HV_FASTMEM_EL1, va) == HV_FASTMEM_STORE, detail);
    for (int i = 0; i < g_m->nram; i++)
        if (g_m->ram[i].pa == DATA_PA)
            hv_tlb_protect_code_page(jit, &g_m->ram[i], (va - DATA_VA) >> HV_TLB_PAGE_BITS);
    st = hv_fastmem_map_state(HV_FASTMEM_EL1, va);
    snprintf(detail, sizeof detail, "the map's state is %d", st);
    if (fm_on) check("a code page loses the store permission", st == HV_FASTMEM_LOAD, detail);
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    struct sigaction sa = {0};
    sa.sa_sigaction = on_bus;
    sa.sa_flags = SA_SIGINFO;
    sigaction(SIGBUS, &sa, NULL);
    sigaction(SIGSEGV, &sa, NULL);
    static HvMachine m;
    g_m = &m;
    if (hv_machine_init(&m, 64 << 20) != 0) return 1;
    data = aligned_alloc(16384, DATA_SIZE);
    stack = aligned_alloc(16384, STACK_SIZE);
    pt = aligned_alloc(16384, PT_SIZE);
    if (!data || !stack || !pt) return 1;
    memset(data, 0, DATA_SIZE);
    uint64_t code = (uint64_t)(uintptr_t)fastmem_programs_begin;
    hv_machine_add_ram(&m, code, fastmem_programs_finish - fastmem_programs_begin, (void *)fastmem_programs_begin, 0);
    hv_machine_add_ram(&m, (uint64_t)(uintptr_t)stack, STACK_SIZE, stack, 0);
    hv_machine_add_ram(&m, DATA_PA, DATA_SIZE, data, 0);
    hv_machine_add_ram(&m, PT_PA, PT_SIZE, pt, 0);
    build_page_tables();
    m.chain = 1;
    m.stats_interval = 1;
    fprintf(stderr, "data %p stack %p pt %p code %p len %zu jit %p\n", (void *)data, (void *)stack, (void *)pt,
            (void *)fastmem_programs_begin, (size_t)(fastmem_programs_finish - fastmem_programs_begin),
            (void *)m.jit.base);

    static HvCpu init, jit;
    const char *only = getenv("HV_FM_ONLY");

    for (size_t i = 0; !getenv("HV_FM_CHECKS_ONLY") && i < sizeof programs / sizeof programs[0]; i++) {
        const TestProgram *p = &programs[i];
        if (only && strcmp(only, p->name) != 0) continue;
        /* Each shape starts from the same map state: otherwise the later
           shapes would inherit the granules the earlier ones made fast. */
        hv_fastmem_map_reset();
        memset(&init, 0, sizeof init);
        seed_cpu(&init, i + 3, (uint64_t)(uintptr_t)stack + STACK_SIZE / 2);
        init.x[0] = DATA_VA;
        init.x[12] = DATA_SIZE / 16384; /* the 16 KB granules the programs stride over */
        init.x[13] = strcmp(p->name, "fm_mid") == 0 ? 4096 : 1024;
        double best = 1e9;
        uint64_t r0 = m.stats.refills;
        uint64_t hits = 0, misses = 0;
        for (int k = 0; k < 9; k++) {
            double t0 = now_ms();
            if (run_jit(&m, p, &init, &jit, mmu_on)) return 1;
            double t = now_ms() - t0;
            if (t < best) best = t;
            hits = jit.fm_hits;
            misses = jit.fm_misses;
            if (k == 0) r0 = m.stats.refills;
        }
        printf("   refills %llu\n", (unsigned long long)(m.stats.refills - r0));
        printf("%-12s %8.3f ms  window %s  hits %llu misses %llu  (x2=%llu x3=%llu x9=%llu)\n", p->name, best,
               jit.fm_g14[1] != HV_FASTMEM_OFF_G14 ? "el1" : jit.fm_g14[0] != HV_FASTMEM_OFF_G14 ? "el0" : "off",
               (unsigned long long)hits, (unsigned long long)misses,
               (unsigned long long)jit.x[2], (unsigned long long)jit.x[3], (unsigned long long)jit.x[9]);
        fflush(stdout);
    }
    if (!only) {
        printf("correctness (the dispatcher lines below are the expected faults):\n");
        correctness(&jit);
    }
    /* The fastmem switch has to take effect on the next Mac start: the engine
       caches the gate for the translation hot path, and EngineTuning.apply()
       rewrites the environment before each start. */
    {
        setenv("HV_FASTMEM", "0", 1);
        hv_fastmem_reset();
        int off = hv_fastmem_emit();
        setenv("HV_FASTMEM", "1", 1);
        hv_fastmem_reset();
        int on = hv_fastmem_emit();
        char detail[64];
        snprintf(detail, sizeof detail, "off %d, on %d", off, on);
        check("the fastmem switch is re-read", off == 0 && on == 1, detail);
    }
    hv_fastmem_report(stderr);
    /* HV_FM_DUMP: the emitted code itself. With the fast path in the refill
       handler, ON and OFF must produce byte-for-byte identical JIT output. */
    if (getenv("HV_FM_DUMP")) {
        FILE *f = fopen(getenv("HV_FM_DUMP"), "wb");
        if (f) { fwrite(m.jit.base, 1, m.jit.used, f); fclose(f); }
    }
    return fails ? 1 : 0;
}
