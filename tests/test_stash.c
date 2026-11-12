/* The TLB stash under many address spaces, the way a browser runs.
   A browser has dozens of processes (each with its own address space) and
   switches between them tens of thousands of times a second. The stash holds
   the entries of a process that was switched out, so that when it comes back
   it does not walk the page tables again. This measures how many entries
   survive a round trip through the stash with many address spaces in play:
   with few stashes, a process is evicted before it comes back and its TLB is
   lost for good.

   Run: build/test_stash */

#include "../core/machine.h"
#include "../core/mmu.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static HvMachine m;

/* Switch out of every address space in turn, then back into each: the
   entries of a process must still be there when it comes back. */
int main(int argc, char **argv) {
    int nspaces = argc > 1 ? atoi(argv[1]) : 48;
    int rounds = argc > 2 ? atoi(argv[2]) : 200;
    if (nspaces < 2) nspaces = 2;

    if (hv_machine_init(&m, 64ull << 20) != 0) {
        printf("machine init failed\n");
        return 1;
    }
    static HvCpu cpu;
    hv_cpu_reset_index(&cpu, &m, 0);

    /* Each address space gets a page of its own, filled into the TLB. */
    uint64_t bases[256];
    if (nspaces > 256) nspaces = 256;
    for (int i = 0; i < nspaces; i++) {
        bases[i] = (uint64_t)(i + 1) << 48 | (0x100000000ull + (uint64_t)i * 0x1000000ull);
    }

    uint64_t kept_total = 0, asked_total = 0;
    /* The working set: the guest cycles through the address spaces and comes
       back to each of them, the way a browser's processes do. A space that
       is switched out and found again keeps its TLB; one that was evicted
       in between must walk the page tables again. */
    uint64_t *order = malloc(sizeof(uint64_t) * (size_t)nspaces);
    for (int r = 0; r < rounds; r++) {
        for (int i = 0; i < nspaces; i++) order[i] = bases[i];
        /* A round through the spaces: each is switched out, and the next one
           is switched in. The first one comes back only at the end of the
           round, so a space is stashed for the whole round. */
        for (int i = 0; i < nspaces; i++) {
            int j = (i + 1) % nspaces;
            uint64_t next = bases[j];
            /* Fill this space's page into the TLB, then switch away. */
            cpu.ttbr0_el1 = bases[i];
            uint32_t slot = (uint32_t)((0x100000000ull + (uint64_t)i * 0x1000000ull) >> HV_TLB_PAGE_BITS) & (HV_TLB_SIZE - 1);
            HvTlbEntry *e = hv_tlb_ent(&cpu, slot, 0);
            e->read_tag = (0x100000000ull + (uint64_t)i * 0x1000000ull) - HV_TLB_ADJ;
            e->write_tag = HV_TLB_INVALID;
            e->exec_tag = HV_TLB_INVALID;
            e->addend = 0;
            cpu.nuser_fills = 0;
            cpu.user_fills[cpu.nuser_fills++] = (uint16_t)hv_tlb_code(slot, 0);
            asked_total++;
            hv_tlb_switch_user(&cpu, bases[i], next);
        }
        /* The second round through the spaces: each comes back now. */
        for (int i = 0; i < nspaces; i++) {
            /* The entries of the space we are in now: did they come back with
               it, or were they lost (evicted) while it was away? Checked
               before switching away, since that flushes them again. */
            uint32_t slot = (uint32_t)((0x100000000ull + (uint64_t)i * 0x1000000ull) >> HV_TLB_PAGE_BITS) & (HV_TLB_SIZE - 1);
            if (hv_tlb_ent(&cpu, slot, 0)->read_tag != HV_TLB_INVALID) kept_total++;
            int j = (i + 1) % nspaces;
            hv_tlb_switch_user(&cpu, bases[i], bases[j]);
        }
    }

    double kept = (double)kept_total / (double)asked_total;
    printf("%d address spaces, %d switches each: %.1f%% of the entries came back\n", nspaces, rounds, kept * 100.0);
    printf("  (100%% is right; a lower number means a process lost its TLB and must walk the page tables again)\n");
    return kept > 0.999 ? 0 : 1;
}
