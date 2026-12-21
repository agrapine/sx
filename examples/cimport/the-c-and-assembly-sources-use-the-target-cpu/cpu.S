#ifdef __APPLE__
#define NAME _asm_crc
#else
#define NAME asm_crc
#endif

#if defined(__ARM_FEATURE_CRC32) || defined(__SSE4_2__)
#define HAS_CRC 1
#else
#define HAS_CRC 0
#endif

    .text
    .globl NAME
    .p2align 2
NAME:
#if defined(__aarch64__)
    mov w0, #HAS_CRC
    ret
#elif defined(__x86_64__)
    movl $HAS_CRC, %eax
    ret
#else
#error "cpu.S requires aarch64 or x86_64"
#endif
#ifdef __ELF__
    .section .note.GNU-stack,"",%progbits
#endif
