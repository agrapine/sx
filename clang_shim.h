#ifndef SX_CLANG_SHIM_H
#define SX_CLANG_SHIM_H

#include <llvm-c/Core.h>
#include <llvm-c/LLJIT.h>

#ifdef __cplusplus
extern "C" {
#endif

/* --- Header parsing --- */

typedef struct {
    const char *name;
    const char *type_spelling;
    /* The parameter is written as the C `va_list` typedef. Canonicalization
       erases that identity into a target-specific pointer, array or record, so
       `type_spelling` cannot answer it. */
    int is_va_list;
} SxCParamInfo;

typedef struct {
    const char *name;
    const char *return_type;
    SxCParamInfo *params;
    int num_params;
    const char *source_file;
    unsigned source_line;
    /* The prototype ends in `...`; `num_params` is then the fixed count and may
       be zero (C23). */
    int is_variadic;
} SxCFunctionInfo;

typedef struct {
    SxCFunctionInfo *functions;
    int num_functions;
} SxCHeaderInfo;

SxCHeaderInfo *sx_clang_parse_header(
    const char *filename,
    const char **args, int num_args,
    char **out_error);

void sx_clang_free_header_info(SxCHeaderInfo *info);

/* --- C source compilation to LLVM module --- */

LLVMModuleRef sx_clang_compile_to_module(
    LLVMContextRef ctx,
    const char *filename,
    const char **args, int num_args,
    char **out_error);

/* --- C or assembly source compilation to native object code --- */

/* A `.S` source is preprocessed, then assembled; a `.s` source is assembled;
   any other source compiles as C. A non-null `cpu` (an LLVM CPU name) goes to
   the driver as `-march` on x86 and as `-mcpu` elsewhere, so the driver gives
   the features of the CPU; `features` (comma-separated, `+avx2,-sse4a`) follow
   the driver's. */
LLVMMemoryBufferRef sx_clang_compile_to_object(
    const char *filename,
    const char **args, int num_args,
    const char *cpu, const char *features,
    char **out_error);

/* --- Strong definitions of an object buffer --- */

/* `global_prefix` is what the object format puts before a C name: "_" on
   Mach-O, "" elsewhere. */
typedef struct {
    const char **names;
    int num_names;
    const char *global_prefix;
} SxCSymbolList;

/* The global symbols that `obj` defines, less those whose copies in several
   objects the linker merges into one: weak symbols, and the symbols of a COFF
   COMDAT section of any selection but IMAGE_COMDAT_SELECT_NODUPLICATES. */
SxCSymbolList *sx_clang_object_strong_definitions(
    LLVMMemoryBufferRef obj,
    char **out_error);

void sx_clang_free_symbol_list(SxCSymbolList *list);

/* --- Target CPU facts from the LLVM target registry --- */

/* 1 when `cpu` names a processor of the LLVM target of `triple` (null: the
   default triple), 0 otherwise. */
int sx_llvm_cpu_is_valid(const char *triple, const char *cpu);

/* The answer of `sx_llvm_subtarget_has_features` for one feature. */
typedef enum {
    SX_FEATURE_DISABLED = 0,
    SX_FEATURE_ENABLED = 1,
    SX_FEATURE_UNKNOWN = 2, /* the target does not know the feature */
} SxFeatureState;

/* For each of the `count` LLVM features `names` (no `+`), sets `out[i]` to
   the state of the feature in the subtarget of `triple` (null: the default
   triple), `cpu` and `features` (comma-separated, `+avx2,-sse4a`). Returns 0
   when the triple has no LLVM target, 1 otherwise. */
int sx_llvm_subtarget_has_features(const char *triple, const char *cpu,
                                   const char *features, const char *const *names,
                                   int count, SxFeatureState *out);

/* --- LLVM intrinsics --- */

/* Checks that LLVM has the intrinsic `name` under exactly that name, that it
   is not overloaded, and that its signature is `ret` (`params`, `count` of
   them). Each type is a descriptor: `void`, `ptr`, `f32`, `f64`, `i<N>`, or
   `v<N>` followed by an element descriptor (`v2i64`). Sets bit `i` of
   `*imm_mask` for each parameter that LLVM marks `immarg`. Returns null when
   the declaration matches, else a message that the caller frees with
   `free`. */
char *sx_llvm_check_intrinsic(const char *name, const char *ret,
                              const char *const *params, int count,
                              unsigned long long *imm_mask);

/* --- Unwind records of the JIT --- */

/* Makes the JITLink linker of `jit` map each Mach-O compact unwind record to
   the function at its pc-begin address and to the FDE that starts there.
   Call it right after the JIT is created, before other plugins are added. */
void sx_jit_prepare_compact_unwind_by_address(LLVMOrcLLJITRef jit);

/* Links the objects for `triple` with JITLink into host memory
   that is never made executable, through the compact unwind plugin of
   `sx_jit_prepare_compact_unwind_by_address`. With `register_eh_frames`, the
   eh-frame registration plugin goes in front of it, as in the JIT of sx.
   Looks up each symbol that an object defines. Returns null when every
   object links, else a message that the caller frees with `free`. */
char *sx_jitlink_dry_run(const char *triple, const LLVMMemoryBufferRef *objects, size_t count,
                         int register_eh_frames);

/* --- Lifecycle of JIT-linked C objects --- */

typedef struct SxJitCLifecycle SxJitCLifecycle;

/* Adds the C objects, in link order, to the main JITDylib of `jit`, taking
   ownership of each buffer, and routes that JITDylib's `__cxa_atexit` to the
   JIT platform. Fails when the JIT's object linker is not JITLink. `*out`
   records the objects' init and fini arrays and lives as long as `jit`. */
LLVMErrorRef sx_jit_add_c_objects(
    LLVMOrcLLJITRef jit, const LLVMMemoryBufferRef *objects, size_t count,
    SxJitCLifecycle **out);

/* Links every added C object, runs the main JITDylib's platform
   initializers, then the recorded init arrays. */
LLVMErrorRef sx_jit_run_initializers(LLVMOrcLLJITRef jit, SxJitCLifecycle *c_lifecycle);

/* Runs the main JITDylib's atexit handlers, then the recorded fini arrays in
   reverse. */
LLVMErrorRef sx_jit_run_finalizers(LLVMOrcLLJITRef jit, SxJitCLifecycle *c_lifecycle);

#ifdef __cplusplus
}
#endif

#endif /* SX_CLANG_SHIM_H */
