/* Lasm_saves is at a local label, after the frameless _asm_seven, and its
   CFI needs DWARF. It calls unwinds_to with its own return address. */
#if !defined(__aarch64__)
#error "unit.S has bodies for aarch64 only"
#endif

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
