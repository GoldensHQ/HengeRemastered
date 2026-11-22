// Memory-access shapes for the fastmem benchmark (test_fastmem.c).
#include "harness.h"

    .text
    .p2align 14
    .globl _fastmem_programs_begin
    .globl _fastmem_programs_finish
_fastmem_programs_begin:

// Streaming: every access is on a new page, so the software TLB misses every
// time (x0 = buffer VA, x12 = pages of 4 KB).
PROGRAM fm_stream
    mov x9, #64
2:  mov x6, x0
    mov x3, #0
3:  ldr x4, [x6]
    add x4, x4, x3
    str x4, [x6]
    add x6, x6, #16384
    add x3, x3, #1
    cmp x3, x12
    b.lo 3b
    subs x9, x9, #1
    b.ne 2b
END fm_stream

// Read-only stream: every access is on a new page, and the page is never
// written, so the software TLB misses and walks the page tables every time.
// This is the shape the fast path is for: with the window, the load needs
// neither the TLB lookup nor the walk.
PROGRAM fm_read
    mov x9, #64
2:  mov x6, x0
    mov x3, #0
3:  ldr x4, [x6]
    add x6, x6, #16384
    add x3, x3, #1
    cmp x3, x12
    b.lo 3b
    subs x9, x9, #1
    b.ne 2b
END fm_read

// Write-only stream: the store is the first touch of every page, so it is
// the store that walks the page tables.
PROGRAM fm_write
    mov x9, #64
2:  mov x6, x0
    mov x3, #0
3:  str x3, [x6]
    add x6, x6, #16384
    add x3, x3, #1
    cmp x3, x12
    b.lo 3b
    subs x9, x9, #1
    b.ne 2b
END fm_write

// Hot: the same page over and over, so the software TLB always hits.
PROGRAM fm_hot
    mov x9, #1024
2:  mov x2, #0
3:  ldr x4, [x0]
    add x4, x4, x2
    str x4, [x0]
    add x2, x2, #1
    cmp x2, x13
    b.lo 3b
    subs x9, x9, #1
    b.ne 2b
END fm_hot

// A working set that fits the software TLB (x13 pages of 16 KB) but not the
// cache: the case the TLB serves and the fast path has to beat. The window
// covers all of it, so the fast path is taken for every access.
PROGRAM fm_mid
    mov x9, #64
2:  mov x6, x0
    mov x3, #0
3:  ldr x4, [x6]
    add x4, x4, x3
    str x4, [x6]
    add x6, x6, #16384
    add x3, x3, #1
    cmp x3, x13
    b.lo 3b
    subs x9, x9, #1
    b.ne 2b
END fm_mid

// Touch the address in x14 over and over: enough TLB misses for the fast path
// to take its granule over.
PROGRAM fm_touch
    mov x9, #8
2:  ldr x4, [x14]
    subs x9, x9, #1
    b.ne 2b
END fm_touch

// One load from the address in x14: must fault when the page is not mapped.
PROGRAM fm_load1
    ldr x4, [x14]
END fm_load1

// One store to the address in x14: must fault when the page is read-only or
// has become code. The value stored is x4's.
PROGRAM fm_store1
    str x4, [x14]
END fm_store1

    .p2align 14 /* whole pages, or the TLB will not map the last one */
_fastmem_programs_finish:
