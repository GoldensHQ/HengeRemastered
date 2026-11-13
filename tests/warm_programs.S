#include "harness.h"

    .arch armv8.4-a
    .text
    .p2align 14
    .globl _warm_programs_begin
    .globl _warm_programs_finish
_warm_programs_begin:

// A loop the guest keeps running, so its blocks are looked up again and again:
// the ones the warm list is made of are the ones the guest keeps using.
PROGRAM p_loop
    mov x5, #0
1:  add x5, x5, #1
    cmp x5, #2000
    b.lt 1b
    mov x1, x20
    mov x2, x22
    adr x3, 1b
END p_loop

// Another one, for after the flush: the guest does not touch the first one's
// code, so a block of it that is there again was put back by the warm reclaim.
PROGRAM p_other
    mov x6, #0
1:  sub x6, x6, #3
    cmp x6, #2000
    b.gt 1b
    mov x1, x20
    mov x2, x22
    adr x3, 1b
END p_other

    .p2align 14
_warm_programs_finish:
