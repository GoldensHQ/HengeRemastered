/* The hot blocks put back after a full JIT flush.
   The code cache fills every ten minutes or so and the flush drops every
   translation, so the guest walks its way back through everything it runs and
   the app in front looks frozen (the device log 2026-11-13: six flushes in 26
   minutes, the display still for 10-50 s after each). HV_WARM_RECLAIM puts the
   blocks that were hot before the flush back first, so the app comes back
   before the rest of the system does.

   The list is taken at the flush, not read from the ring it is collected in:
   that ring keeps filling with the blocks the guest asks for after the flush
   (the retranslation storm's own), so without the copy the list to redo would
   be the storm's list and putting it back would be its work done twice. */
#include "harness.h"

#include <stdlib.h>

DECLARE_PROGRAM(p_loop);
DECLARE_PROGRAM(p_other);
extern const char warm_programs_begin[], warm_programs_finish[];

static HvMachine m;
static uint8_t *stack;
static int failures, checks;

/* Is there a block for this address? The flags it was translated with are not
   known here, so look through the hash. */
static int has_block(uint64_t va) {
    for (uint32_t i = 0; i <= m.hash_mask; i++)
        for (HvBlock *b = m.hash[i]; b; b = b->next)
            if (b->va == va) return 1;
    return 0;
}

static int run(const TestProgram *p, HvCpu *cpu) {
    static HvCpu init;
    memset(&init, 0, sizeof init);
    seed_cpu(&init, 5, (uint64_t)(uintptr_t)stack + 32768);
    return run_jit(&m, p, &init, cpu, NULL);
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    setenv("HV_WARM_RECLAIM", "1", 1); /* before anything asks for a hot block */
    hv_machine_init(&m, 4 << 20);
    m.stats_interval = 1; /* the counter of the blocks put back */
    stack = aligned_alloc(16384, 65536);
    hv_machine_add_ram(&m, (uint64_t)(uintptr_t)warm_programs_begin, warm_programs_finish - warm_programs_begin,
                       (void *)warm_programs_begin, 1);
    hv_machine_add_ram(&m, (uint64_t)(uintptr_t)stack, 65536, stack, 0);
    const TestProgram a = TEST_PROGRAM(p_loop), b = TEST_PROGRAM(p_other);
    static HvCpu cpu;

    /* Run it a few times: the first run translates the blocks, the later ones
       find them again, and that is what the warm list is made of (one lookup
       in sixteen is kept). */
    for (int i = 0; i < 40; i++) {
        if (run(&a, &cpu)) {
            printf("  FAIL the run %d did not finish\n", i);
            failures++;
            break;
        }
    }
    checks++;
    if (!has_block((uint64_t)(uintptr_t)p_loop)) {
        printf("  FAIL the program's own block is not there\n");
        failures++;
    }

    /* The region fills: every translation is dropped. */
    hv_flush_blocks(&m);
    checks++;
    if (has_block((uint64_t)(uintptr_t)p_loop)) {
        printf("  FAIL the flush left the block behind\n");
        failures++;
    }
    uint64_t before = m.stats.warm_blocks;

    /* Now run the other program: the guest does not touch the first one's
       code, so a block of it that is there again was put back by the warm
       reclaim. */
    for (int i = 0; i < 4; i++) {
        if (run(&b, &cpu)) {
            printf("  FAIL the run %d of the other program did not finish\n", i);
            failures++;
            break;
        }
    }
    checks++;
    if (m.stats.warm_blocks <= before) {
        printf("  FAIL no hot block was put back after the flush\n");
        failures++;
    }
    checks++;
    if (!has_block((uint64_t)(uintptr_t)p_loop)) {
        printf("  FAIL the block the guest was using was not put back\n");
        failures++;
    }

    printf("%d checks, %d failures\n", checks, failures);
    return failures != 0;
}
