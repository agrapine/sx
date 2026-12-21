/* Lasm_saves is at a local label, after _asm_seven, whose record needs no
   DWARF. The CFI of Lasm_saves needs DWARF. It calls unwinds_to with its own
   return address. */
#if defined(__aarch64__)
        .text
        .globl _asm_seven
        .p2align 2
_asm_seven:
        .cfi_startproc
        mov x0, #7
        ret
        .cfi_endproc
Lasm_saves:
        .cfi_startproc
        stp x19, x30, [sp, #-16]!
        .cfi_adjust_cfa_offset 16
        .cfi_rel_offset x19, 0
        .cfi_rel_offset x30, 8
        mov x0, x30
        b Lcall
Lcall:
        bl _unwinds_to
        ldp x19, x30, [sp], #16
        .cfi_adjust_cfa_offset -16
        ret
        .cfi_endproc

        .globl _asm_unwinds
        .p2align 2
_asm_unwinds:
        .cfi_startproc
        stp x29, x30, [sp, #-16]!
        mov x29, sp
        .cfi_def_cfa w29, 16
        .cfi_offset w30, -8
        .cfi_offset w29, -16
        bl Lasm_saves
        ldp x29, x30, [sp], #16
        ret
        .cfi_endproc
#elif defined(__x86_64__)
        .text
        .globl _asm_seven
        .p2align 4
_asm_seven:
        .cfi_startproc
        pushq %rbp
        .cfi_def_cfa_offset 16
        .cfi_offset %rbp, -16
        movq %rsp, %rbp
        .cfi_def_cfa_register %rbp
        movl $7, %eax
        popq %rbp
        retq
        .cfi_endproc
Lasm_saves:
        .cfi_startproc
        pushq %rbx
        .cfi_adjust_cfa_offset 8
        .cfi_rel_offset %rbx, 0
        movq 8(%rsp), %rdi
        jmp Lcall
Lcall:
        callq _unwinds_to
        popq %rbx
        .cfi_adjust_cfa_offset -8
        retq
        .cfi_endproc

        .globl _asm_unwinds
        .p2align 4
_asm_unwinds:
        .cfi_startproc
        pushq %rbp
        .cfi_def_cfa_offset 16
        .cfi_offset %rbp, -16
        movq %rsp, %rbp
        .cfi_def_cfa_register %rbp
        callq Lasm_saves
        popq %rbp
        retq
        .cfi_endproc
#else
#error "unit.S has bodies for aarch64 and x86_64 only"
#endif
