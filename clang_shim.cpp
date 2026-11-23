#include "clang_shim.h"

// clang C++ API
#include <clang/AST/ASTConsumer.h>
#include <clang/AST/ASTContext.h>
#include <clang/AST/Decl.h>
#include <clang/Basic/DiagnosticOptions.h>
#include <clang/CodeGen/CodeGenAction.h>
#include <clang/Driver/Compilation.h>
#include <clang/Driver/Driver.h>
#include <clang/Frontend/CompilerInstance.h>
#include <clang/Frontend/CompilerInvocation.h>
#include <clang/Frontend/FrontendAction.h>

#include <llvm/ADT/SmallString.h>
#include <llvm/IR/LLVMContext.h>
#include <llvm/IR/LegacyPassManager.h>
#include <llvm/IR/Module.h>
#include <llvm/MC/TargetRegistry.h>
#include <llvm/Support/TargetSelect.h>
#include <llvm/Support/raw_ostream.h>
#include <llvm/Target/TargetMachine.h>
#include <llvm/Target/TargetOptions.h>
#include <llvm/TargetParser/Host.h>

#include <cstdlib>
#include <cstring>
#include <optional>
#include <string>
#include <vector>
#if defined(__APPLE__) || defined(__linux__)
#include <limits.h>
#include <unistd.h>
#endif
#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif

/* ------------------------------------------------------------------ */
/* Header parsing via clang C++ AST                                    */
/* ------------------------------------------------------------------ */

/// True when `T` names the target's builtin `va_list` typedef, directly or
/// through the `<stdarg.h>` alias chain. Identity is the TYPEDEF, walked before
/// canonicalization: a genuine `va_list` canonicalizes to `char *` on one target
/// and to an array of records on another, and unrelated types canonicalize to
/// the same shapes.
static bool namesBuiltinVaList(clang::ASTContext &ctx, clang::QualType T) {
    const clang::TypedefDecl *builtin = ctx.getBuiltinVaListDecl();
    if (!builtin) return false;
    const clang::Decl *want = builtin->getCanonicalDecl();
    while (const auto *TT = T->getAs<clang::TypedefType>()) {
        const clang::TypedefNameDecl *D = TT->getDecl();
        if (D->getCanonicalDecl() == want) return true;
        T = D->getUnderlyingType();
    }
    return false;
}

/// AST consumer that collects top-level function declarations.
class FunctionCollector : public clang::ASTConsumer {
public:
    std::vector<SxCFunctionInfo> &functions;
    clang::ASTContext *Ctx = nullptr;
    clang::SourceManager *SM = nullptr;
    clang::FileID mainFileID;

    FunctionCollector(std::vector<SxCFunctionInfo> &funcs) : functions(funcs) {}

    void Initialize(clang::ASTContext &ctx) override {
        Ctx = &ctx;
        SM = &ctx.getSourceManager();
        mainFileID = SM->getMainFileID();
    }

    bool HandleTopLevelDecl(clang::DeclGroupRef DG) override {
        for (auto *D : DG) {
            auto *FD = llvm::dyn_cast<clang::FunctionDecl>(D);
            if (!FD) continue;

            // Only include functions from the main file
            clang::SourceLocation loc = FD->getLocation();
            if (!SM->isInFileID(SM->getExpansionLoc(loc), mainFileID))
                continue;

            // Skip anonymous/internal functions
            std::string name = FD->getNameAsString();
            if (name.empty() || name[0] == '_') continue;

            // Return type (canonical to resolve typedefs)
            std::string ret_type = FD->getReturnType().getCanonicalType().getAsString();

            // Parameters
            unsigned num_params = FD->getNumParams();
            auto *params = num_params > 0
                ? static_cast<SxCParamInfo *>(calloc(num_params, sizeof(SxCParamInfo)))
                : nullptr;

            for (unsigned i = 0; i < num_params; i++) {
                const clang::ParmVarDecl *P = FD->getParamDecl(i);
                std::string pname = P->getNameAsString();
                std::string ptype = P->getType().getCanonicalType().getAsString();
                params[i].name = strdup(pname.c_str());
                params[i].type_spelling = strdup(ptype.c_str());
                // A SysV `va_list` is an array type, so the parameter decays;
                // getOriginalType is the written form, where the typedef lives.
                params[i].is_va_list =
                    namesBuiltinVaList(*Ctx, P->getOriginalType()) ? 1 : 0;
            }

            // Source location
            clang::PresumedLoc PLoc = SM->getPresumedLoc(loc);

            SxCFunctionInfo fi;
            fi.name = strdup(name.c_str());
            fi.return_type = strdup(ret_type.c_str());
            fi.params = params;
            fi.num_params = static_cast<int>(num_params);
            fi.source_file = PLoc.isValid() ? strdup(PLoc.getFilename()) : nullptr;
            fi.source_line = PLoc.isValid() ? PLoc.getLine() : 0;
            fi.is_variadic = FD->isVariadic() ? 1 : 0;
            functions.push_back(fi);
        }
        return true;
    }
};

/// Frontend action that creates a FunctionCollector consumer.
class CollectFunctionsAction : public clang::ASTFrontendAction {
public:
    std::vector<SxCFunctionInfo> &functions;

    CollectFunctionsAction(std::vector<SxCFunctionInfo> &funcs) : functions(funcs) {}

    std::unique_ptr<clang::ASTConsumer>
    CreateASTConsumer(clang::CompilerInstance &, llvm::StringRef) override {
        return std::make_unique<FunctionCollector>(functions);
    }
};

class CapturingDiagnosticConsumer : public clang::DiagnosticConsumer {
public:
    std::optional<std::string> first_error;

    void HandleDiagnostic(clang::DiagnosticsEngine::Level level,
                          const clang::Diagnostic &diagnostic) override {
        clang::DiagnosticConsumer::HandleDiagnostic(level, diagnostic);
        if (level >= clang::DiagnosticsEngine::Error && !first_error) {
            llvm::SmallString<128> message;
            diagnostic.FormatDiagnostic(message);
            first_error = message.str().str();
        }
    }
};

static std::string findClangResourceDir() {
    std::string exe_path;
#ifdef __APPLE__
    char raw[PATH_MAX];
    uint32_t size = sizeof(raw);
    if (_NSGetExecutablePath(raw, &size) == 0) {
        char resolved[PATH_MAX];
        exe_path = realpath(raw, resolved) ? resolved : raw;
    }
#elif defined(__linux__)
    char buf[PATH_MAX];
    ssize_t n = readlink("/proc/self/exe", buf, sizeof(buf) - 1);
    if (n > 0) {
        buf[n] = '\0';
        exe_path = buf;
    }
#endif
    if (!exe_path.empty()) {
        size_t slash = exe_path.rfind('/');
        if (slash != std::string::npos) {
            std::string bundled = exe_path.substr(0, slash) + "/../lib/clang/22";
#if defined(__APPLE__) || defined(__linux__)
            std::string probe = bundled + "/include/stddef.h";
            if (access(probe.c_str(), F_OK) == 0) {
                return bundled;
            }
#endif
        }
    }
#ifdef SX_LLVM_PREFIX
    return std::string(SX_LLVM_PREFIX) + "/lib/clang/22";
#else
    return "";
#endif
}

/// Build a CompilerInstance from user args + filename using the Driver.
/// Returns nullptr on failure (sets out_error).
static std::unique_ptr<clang::CompilerInstance>
buildCompilerInstance(const char *filename,
                      const char **args, int num_args,
                      const llvm::SmallVectorImpl<const char *> &extra_flags,
                      std::unique_ptr<clang::DiagnosticConsumer> consumer,
                      char **out_error)
{
    // LLVM 21+: DiagnosticOptions is a plain value passed by reference (no
    // longer an IntrusiveRefCntPtr). It must outlive `diags` — both are locals
    // in this scope, declared opts-before-engine, so destruction order is safe.
    clang::DiagnosticOptions diagOpts;
    auto diagIDs = new clang::DiagnosticIDs();
    clang::DiagnosticsEngine diags(diagIDs, diagOpts,
                                    new clang::IgnoringDiagConsumer());

    clang::driver::Driver drv("clang",
                               llvm::sys::getDefaultTargetTriple(), diags);
    drv.setCheckInputsExist(false);

    llvm::SmallVector<const char *, 32> driver_args;
    driver_args.push_back("clang");
    driver_args.push_back("-c");
    driver_args.push_back("-w");

    static std::string resource_dir = findClangResourceDir();
    if (!resource_dir.empty()) {
        driver_args.push_back("-resource-dir");
        driver_args.push_back(resource_dir.c_str());
    }

#ifdef __APPLE__
    driver_args.push_back("-isysroot");
    driver_args.push_back("/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk");
#endif

    for (const auto *f : extra_flags)
        driver_args.push_back(f);
    for (int i = 0; i < num_args; i++)
        driver_args.push_back(args[i]);
    driver_args.push_back(filename);

    std::unique_ptr<clang::driver::Compilation> comp(
        drv.BuildCompilation(driver_args));
    if (!comp || comp->getJobs().empty()) {
        if (out_error) *out_error = strdup("failed to build compilation");
        return nullptr;
    }

    const auto &cmd = llvm::cast<clang::driver::Command>(
        *comp->getJobs().begin());
    const auto &cc1_args = cmd.getArguments();

    auto invocation = std::make_shared<clang::CompilerInvocation>();
    bool ok = clang::CompilerInvocation::CreateFromArgs(
        *invocation, cc1_args, diags);
    if (!ok) {
        if (out_error) *out_error = strdup("failed to create compiler invocation");
        return nullptr;
    }

    // The invocation is constructor-injected.
    // createDiagnostics(DiagnosticConsumer*) is the convenience overload; it
    // builds a default VFS internally.
    auto CI = std::make_unique<clang::CompilerInstance>(std::move(invocation));
    // Clang gates its stderr diagnostic summary on ShowCarets.
    CI->getDiagnosticOpts().ShowCarets = false;
    CI->getDiagnosticOpts().VerifyDiagnostics = false;
    CI->createDiagnostics(consumer.release());
    return CI;
}

extern "C" SxCHeaderInfo *sx_clang_parse_header(
    const char *filename,
    const char **args, int num_args,
    char **out_error)
{
    // Parse with -fsyntax-only (no codegen needed)
    llvm::SmallVector<const char *, 4> extra;
    extra.push_back("-fsyntax-only");

    auto consumer = std::make_unique<CapturingDiagnosticConsumer>();
    auto *diagnostics = consumer.get();
    auto CI = buildCompilerInstance(filename, args, num_args, extra,
                                    std::move(consumer), out_error);
    if (!CI) return nullptr;

    std::vector<SxCFunctionInfo> functions;
    CollectFunctionsAction action(functions);
    if (!CI->ExecuteAction(action)) {
        if (out_error)
            *out_error = strdup(diagnostics->first_error->c_str());
        return nullptr;
    }

    // Convert to C struct
    auto *info = static_cast<SxCHeaderInfo *>(malloc(sizeof(SxCHeaderInfo)));
    info->num_functions = static_cast<int>(functions.size());
    info->functions = static_cast<SxCFunctionInfo *>(
        calloc(info->num_functions, sizeof(SxCFunctionInfo)));
    for (int i = 0; i < info->num_functions; i++) {
        info->functions[i] = functions[i];
    }
    return info;
}

extern "C" void sx_clang_free_header_info(SxCHeaderInfo *info) {
    if (!info) return;
    for (int i = 0; i < info->num_functions; i++) {
        auto &f = info->functions[i];
        free(const_cast<char *>(f.name));
        free(const_cast<char *>(f.return_type));
        if (f.source_file) free(const_cast<char *>(f.source_file));
        for (int j = 0; j < f.num_params; j++) {
            free(const_cast<char *>(f.params[j].name));
            free(const_cast<char *>(f.params[j].type_spelling));
        }
        free(f.params);
    }
    free(info->functions);
    free(info);
}

/* ------------------------------------------------------------------ */
/* C source compilation to LLVM module                                 */
/* ------------------------------------------------------------------ */

extern "C" LLVMModuleRef sx_clang_compile_to_module(
    LLVMContextRef ctx_ref,
    const char *filename,
    const char **args, int num_args,
    char **out_error)
{
    llvm::LLVMContext &ctx = *llvm::unwrap(ctx_ref);

    llvm::SmallVector<const char *, 4> extra;
    auto CI = buildCompilerInstance(filename, args, num_args, extra,
                                    std::make_unique<CapturingDiagnosticConsumer>(), out_error);
    if (!CI) return nullptr;

    clang::EmitLLVMOnlyAction action(&ctx);
    if (!CI->ExecuteAction(action)) {
        if (out_error) *out_error = strdup("clang compilation failed");
        return nullptr;
    }

    std::unique_ptr<llvm::Module> mod = action.takeModule();
    if (!mod) {
        if (out_error) *out_error = strdup("no module produced");
        return nullptr;
    }

    return llvm::wrap(mod.release());
}

/* ------------------------------------------------------------------ */
/* C source compilation to native object code                          */
/* ------------------------------------------------------------------ */

extern "C" LLVMMemoryBufferRef sx_clang_compile_to_object(
    const char *filename,
    const char **args, int num_args,
    char **out_error)
{
    // Initialize LLVM targets (idempotent)
    llvm::InitializeAllTargets();
    llvm::InitializeAllTargetMCs();
    llvm::InitializeAllAsmPrinters();
    llvm::InitializeAllAsmParsers();

    // Use a local context — the module is temporary, only .o bytes are kept
    llvm::LLVMContext ctx;

    llvm::SmallVector<const char *, 4> extra;
    extra.push_back("-fPIC");
    auto CI = buildCompilerInstance(filename, args, num_args, extra,
                                    std::make_unique<CapturingDiagnosticConsumer>(), out_error);
    if (!CI) return nullptr;

    clang::EmitLLVMOnlyAction action(&ctx);
    if (!CI->ExecuteAction(action)) {
        if (out_error) *out_error = strdup("clang compilation failed");
        return nullptr;
    }

    std::unique_ptr<llvm::Module> mod = action.takeModule();
    if (!mod) {
        if (out_error) *out_error = strdup("no module produced");
        return nullptr;
    }

    // Compile LLVM module to native object code.
    // LLVM 21+: getTargetTriple() returns a const Triple& (was std::string).
    const llvm::Triple &triple = mod->getTargetTriple();
    std::string err_str;
    const llvm::Target *target = llvm::TargetRegistry::lookupTarget(triple, err_str);
    if (!target) {
        if (out_error) *out_error = strdup(("target lookup failed: " + err_str).c_str());
        return nullptr;
    }

    llvm::TargetOptions opts;
    opts.EmulatedTLS = CI->getCodeGenOpts().EmulatedTLS;
    opts.UseInitArray = CI->getCodeGenOpts().UseInitArray;
    auto TM = std::unique_ptr<llvm::TargetMachine>(
        target->createTargetMachine(triple, "generic", "", opts,
                                     llvm::Reloc::PIC_));
    if (!TM) {
        if (out_error) *out_error = strdup("failed to create target machine");
        return nullptr;
    }

    mod->setDataLayout(TM->createDataLayout());

    llvm::SmallVector<char, 0> obj_buf;
    llvm::raw_svector_ostream OS(obj_buf);

    llvm::legacy::PassManager PM;
    if (TM->addPassesToEmitFile(PM, OS, nullptr,
                                 llvm::CodeGenFileType::ObjectFile)) {
        if (out_error) *out_error = strdup("target cannot emit object file");
        return nullptr;
    }
    PM.run(*mod);

    // Return as LLVMMemoryBufferRef
    auto buf = llvm::MemoryBuffer::getMemBufferCopy(
        llvm::StringRef(obj_buf.data(), obj_buf.size()), "c_import.o");
    return llvm::wrap(buf.release());
}

/* ------------------------------------------------------------------ */
/* Exported-symbol scan over a compiled object buffer                  */
/* ------------------------------------------------------------------ */

#include <llvm/Object/ObjectFile.h>

extern "C" SxCSymbolList *sx_clang_object_exported_symbols(
    LLVMMemoryBufferRef obj,
    char **out_error)
{
    using namespace llvm;
    MemoryBufferRef ref(
        StringRef(LLVMGetBufferStart(obj), LLVMGetBufferSize(obj)),
        "sx-c-import-object");
    auto objOrErr = object::ObjectFile::createObjectFile(ref);
    if (!objOrErr) {
        if (out_error)
            *out_error = strdup(toString(objOrErr.takeError()).c_str());
        return nullptr;
    }

    std::vector<std::string> names;
    for (const object::SymbolRef &sym : (*objOrErr)->symbols()) {
        auto flagsOrErr = sym.getFlags();
        if (!flagsOrErr) { consumeError(flagsOrErr.takeError()); continue; }
        uint32_t flags = *flagsOrErr;
        if (flags & object::SymbolRef::SF_Undefined) continue;
        if (!(flags & object::SymbolRef::SF_Global)) continue;
        if (flags & object::SymbolRef::SF_FormatSpecific) continue;
        auto nameOrErr = sym.getName();
        if (!nameOrErr) { consumeError(nameOrErr.takeError()); continue; }
        names.push_back(nameOrErr->str());
    }

    SxCSymbolList *list = (SxCSymbolList *)malloc(sizeof(SxCSymbolList));
    list->num_names = (int)names.size();
    list->names = (const char **)malloc(sizeof(char *) * (names.empty() ? 1 : names.size()));
    for (size_t i = 0; i < names.size(); i++)
        list->names[i] = strdup(names[i].c_str());
    return list;
}

extern "C" void sx_clang_free_symbol_list(SxCSymbolList *list)
{
    if (!list) return;
    for (int i = 0; i < list->num_names; i++)
        free((void *)list->names[i]);
    free(list->names);
    free(list);
}

/* ------------------------------------------------------------------ */
/* Lifecycle of JIT-linked C objects                                   */
/* ------------------------------------------------------------------ */

#include <llvm/ExecutionEngine/JITLink/JITLink.h>
#include <llvm/ExecutionEngine/Orc/LLJIT.h>
#include <llvm/ExecutionEngine/Orc/ObjectFileInterface.h>
#include <llvm/ExecutionEngine/Orc/ObjectLinkingLayer.h>
#include <llvm/ExecutionEngine/Orc/ObjectTransformLayer.h>

#include <algorithm>

namespace {

using namespace llvm;
using namespace llvm::orc;

struct ArraySection {
    bool init;
    unsigned priority;
};

std::optional<ArraySection> arraySection(StringRef name) {
    if (name.ends_with(",__mod_init_func")) return ArraySection{true, 65535};
    if (name.ends_with(",__mod_term_func")) return ArraySection{false, 65535};
    bool init;
    if (name.consume_front(".init_array")) init = true;
    else if (name.consume_front(".fini_array")) init = false;
    else return std::nullopt;
    if (name.empty()) return ArraySection{init, 65535};
    unsigned priority;
    if (!name.consume_front(".") || name.getAsInteger(10, priority)) return std::nullopt;
    return ArraySection{init, priority};
}

struct ArrayEntry {
    unsigned priority;
    ExecutorAddr fn;
};

class CObjectLifecycle : public ObjectLinkingLayer::Plugin {
public:
    explicit CObjectLifecycle(size_t count) : inits(count), finis(count) {}

    StringMap<size_t> objectIndex;
    std::vector<std::vector<ArrayEntry>> inits, finis;

    void modifyPassConfig(MaterializationResponsibility &, jitlink::LinkGraph &G,
                          jitlink::PassConfiguration &config) override {
        auto object = objectIndex.find(G.getName());
        if (object == objectIndex.end()) return;
        // Nothing references the array blocks, so pruning would drop them.
        config.PrePrunePasses.push_back([](jitlink::LinkGraph &G) {
            for (auto &sec : G.sections())
                if (arraySection(sec.getName()))
                    for (auto *b : sec.blocks())
                        G.addAnonymousSymbol(*b, 0, 0, false, true);
            return Error::success();
        });
        config.PostFixupPasses.push_back([this, i = object->second](jitlink::LinkGraph &G) {
            for (auto &sec : G.sections()) {
                auto array = arraySection(sec.getName());
                if (!array) continue;
                std::vector<std::pair<ExecutorAddr, ExecutorAddr>> slots;
                for (auto *b : sec.blocks())
                    for (auto &e : b->edges())
                        slots.push_back({b->getAddress() + e.getOffset(),
                                         e.getTarget().getAddress() + e.getAddend()});
                llvm::sort(slots);
                auto &out = array->init ? inits[i] : finis[i];
                for (auto &slot : slots) out.push_back({array->priority, slot.second});
            }
            return Error::success();
        });
    }

    Error notifyFailed(MaterializationResponsibility &) override { return Error::success(); }
    Error notifyRemovingResources(JITDylib &, ResourceKey) override { return Error::success(); }
    void notifyTransferringResources(JITDylib &, ResourceKey, ResourceKey) override {}
};

// Numbered sections by ascending priority, then the unnumbered ones in object
// order, as a static link lays them out.
std::vector<ArrayEntry> linkOrder(const std::vector<std::vector<ArrayEntry>> &perObject) {
    std::vector<ArrayEntry> entries;
    for (auto &object : perObject) entries.insert(entries.end(), object.begin(), object.end());
    std::stable_sort(entries.begin(), entries.end(),
                     [](const ArrayEntry &a, const ArrayEntry &b) { return a.priority < b.priority; });
    return entries;
}

} // namespace

extern "C" LLVMErrorRef sx_jit_add_c_objects(
    LLVMOrcLLJITRef jit, const LLVMMemoryBufferRef *objects, size_t count,
    SxJitCLifecycle **out)
{
    auto &J = *reinterpret_cast<LLJIT *>(jit);
    auto &main = J.getMainJITDylib();
    auto *layer = dyn_cast<ObjectLinkingLayer>(&J.getObjLinkingLayer());
    if (!layer)
        return wrap(make_error<StringError>("the JIT's object linker cannot run C initializers",
                                            inconvertibleErrorCode()));
    // The platform JITDylib does not export its `__cxa_atexit`, so the main
    // JITDylib would otherwise bind libc's, whose handlers outlive the JIT.
    auto cxaAtExit = J.mangleAndIntern("__cxa_atexit");
    SymbolAliasMap alias;
    alias[cxaAtExit] = {cxaAtExit, JITSymbolFlags::Exported | JITSymbolFlags::Callable};
    if (auto err = main.define(
            reexports(*J.getPlatformJITDylib(), std::move(alias), JITDylibLookupFlags::MatchAllSymbols)))
        return wrap(std::move(err));

    auto lifecycle = std::make_shared<CObjectLifecycle>(count);
    layer->addPlugin(lifecycle);
    for (size_t i = 0; i < count; i++) {
        std::unique_ptr<MemoryBuffer> object(unwrap(objects[i]));
        // ORC derives an object's initializer symbol from its buffer name, and
        // `objectIndex` keys on it, so the names must differ.
        std::string name = "c-import-" + std::to_string(i) + ".o";
        lifecycle->objectIndex[name] = i;
        auto buffer = MemoryBuffer::getMemBufferCopy(object->getBuffer(), name);
        auto interface = getObjectFileInterface(J.getExecutionSession(), buffer->getMemBufferRef());
        if (!interface) return wrap(interface.takeError());
        // `initialize` links only objects with an initializer symbol, and every
        // object links whether or not anything references it.
        if (!interface->InitSymbol) addInitSymbol(*interface, J.getExecutionSession(), name);
        if (auto err = J.getObjTransformLayer().add(main, std::move(buffer), std::move(*interface)))
            return wrap(std::move(err));
    }
    *out = reinterpret_cast<SxJitCLifecycle *>(lifecycle.get());
    return nullptr;
}

extern "C" LLVMErrorRef sx_jit_run_initializers(LLVMOrcLLJITRef jit, SxJitCLifecycle *c_lifecycle)
{
    auto &J = *reinterpret_cast<LLJIT *>(jit);
    if (auto err = J.initialize(J.getMainJITDylib())) return wrap(std::move(err));
    if (c_lifecycle)
        for (auto &entry : linkOrder(reinterpret_cast<CObjectLifecycle *>(c_lifecycle)->inits))
            entry.fn.toPtr<void (*)()>()();
    return nullptr;
}

extern "C" LLVMErrorRef sx_jit_run_finalizers(LLVMOrcLLJITRef jit, SxJitCLifecycle *c_lifecycle)
{
    auto &J = *reinterpret_cast<LLJIT *>(jit);
    if (auto err = J.deinitialize(J.getMainJITDylib())) return wrap(std::move(err));
    if (c_lifecycle) {
        auto finis = linkOrder(reinterpret_cast<CObjectLifecycle *>(c_lifecycle)->finis);
        for (auto it = finis.rbegin(); it != finis.rend(); ++it)
            it->fn.toPtr<void (*)()>()();
    }
    return nullptr;
}
