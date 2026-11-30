/* Mach-O gives a C symbol a leading underscore. */
#if defined(__APPLE__)
#define SYMBOL(name) _##name
#else
#define SYMBOL(name) name
#endif

    .text
    .globl SYMBOL(asm_sum3)
#if defined(__ELF__)
    .type SYMBOL(asm_sum3), %function
#endif
    .p2align 4
SYMBOL(asm_sum3):
#if defined(__x86_64__)
    leaq (%rdi,%rsi), %rax
    addq %rdx, %rax
    ret
#elif defined(__aarch64__)
    add x0, x0, x1
    add x0, x0, x2
    ret
#else
#error "asm_sum3 has no body for this architecture"
#endif

#if defined(__ELF__)
    .section .note.GNU-stack,"",%progbits
#endif
