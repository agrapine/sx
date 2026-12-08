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
#include <clang/Frontend/Utils.h>
#include <clang/Options/Options.h>

#include <llvm/ADT/SmallString.h>
#include <llvm/ADT/StringExtras.h>
#include <llvm/ADT/StringSwitch.h>
#include <llvm/IR/Attributes.h>
#include <llvm/IR/DerivedTypes.h>
#include <llvm/IR/Intrinsics.h>
#include <llvm/IR/LLVMContext.h>
#include <llvm/IR/LegacyPassManager.h>
#include <llvm/IR/Module.h>
#include <llvm/MC/MCAsmBackend.h>
#include <llvm/MC/MCAsmInfo.h>
#include <llvm/MC/MCCodeEmitter.h>
#include <llvm/MC/MCContext.h>
#include <llvm/MC/MCInstrInfo.h>
#include <llvm/MC/MCObjectFileInfo.h>
#include <llvm/MC/MCObjectWriter.h>
#include <llvm/MC/MCParser/MCAsmParser.h>
#include <llvm/MC/MCParser/MCTargetAsmParser.h>
#include <llvm/MC/MCRegisterInfo.h>
#include <llvm/MC/MCStreamer.h>
#include <llvm/MC/MCSubtargetInfo.h>
#include <llvm/MC/MCTargetOptions.h>
#include <llvm/MC/TargetRegistry.h>
#include <llvm/Support/CodeGen.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>
#include <llvm/Support/SourceMgr.h>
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

/// The driver's compilation of one input. The compilation refers to the
/// driver and the driver to the diagnostics engine, so the three live together.
struct DriverJobs {
    clang::DiagnosticOptions diagOpts;
    clang::DiagnosticsEngine diags;
    clang::driver::Driver drv;
    std::unique_ptr<clang::driver::Compilation> comp;

    DriverJobs()
        : diags(new clang::DiagnosticIDs(), diagOpts, new clang::IgnoringDiagConsumer()),
          drv("clang", llvm::sys::getDefaultTargetTriple(), diags) {}
};

/// The driver flag that selects `cpu` for the `-target` of `args`: `-march`
/// on x86, where `-mcpu` only tunes, and `-mcpu` elsewhere. A CPU that the
/// driver selects brings its features to the `-cc1` and `-cc1as` jobs, which
/// a CPU set on a job after the driver does not.
static std::string cpuFlag(const clang::driver::Driver &drv,
                           const char **args, int num_args, const char *cpu)
{
    bool contains_error = false;
    llvm::opt::InputArgList parsed = drv.ParseArgStrings(
        llvm::ArrayRef<const char *>(args, num_args), /*UseDriverMode=*/false,
        contains_error);
    llvm::Triple triple(llvm::Triple::normalize(
        parsed.getLastArgValue(clang::options::OPT_target, drv.getTargetTriple())));
    if (!triple.isX86()) return "-mcpu=" + std::string(cpu);
    // `-march=generic` is no x86 architecture: the baseline is `x86-64`.
    if (std::strcmp(cpu, "generic") == 0) return "-march=x86-64";
    return "-march=" + std::string(cpu);
}

/// The MC subtarget of `triple` (null: the default triple), `cpu` and
/// `features`, or nullptr when LLVM has no target for the triple.
static std::unique_ptr<llvm::MCSubtargetInfo>
subtargetInfo(const char *triple, const char *cpu, const char *features)
{
    llvm::InitializeAllTargetInfos();
    llvm::InitializeAllTargetMCs();
    const std::string normalized = llvm::Triple::normalize(
        triple ? std::string(triple) : llvm::sys::getDefaultTargetTriple());
    const llvm::Triple tt(normalized);
    std::string err;
    const llvm::Target *target = llvm::TargetRegistry::lookupTarget(tt, err);
    if (!target) return nullptr;
    return std::unique_ptr<llvm::MCSubtargetInfo>(
        target->createMCSubtargetInfo(tt, cpu ? cpu : "", features ? features : ""));
}

extern "C" int sx_llvm_cpu_is_valid(const char *triple, const char *cpu)
{
    auto sti = subtargetInfo(triple, "", "");
    return sti && sti->isCPUStringValid(cpu) ? 1 : 0;
}

extern "C" int sx_llvm_subtarget_has_features(const char *triple, const char *cpu,
                                              const char *features, const char *const *names,
                                              int count, SxFeatureState *out)
{
    auto sti = subtargetInfo(triple, cpu, features);
    if (!sti) return 0;
    const auto all = sti->getAllProcessorFeatures();
    for (int i = 0; i < count; i++) {
        bool known = false;
        for (const llvm::SubtargetFeatureKV &kv : all)
            if (std::strcmp(kv.Key, names[i]) == 0) known = true;
        out[i] = !known                                             ? SX_FEATURE_UNKNOWN
                 : sti->checkFeatures("+" + std::string(names[i])) ? SX_FEATURE_ENABLED
                                                                   : SX_FEATURE_DISABLED;
    }
    return 1;
}

/// The LLVM type of a descriptor of `sx_llvm_check_intrinsic`, or nullptr.
static llvm::Type *descriptorType(llvm::LLVMContext &ctx, llvm::StringRef d)
{
    if (d == "void") return llvm::Type::getVoidTy(ctx);
    if (d == "ptr") return llvm::PointerType::get(ctx, 0);
    if (d == "f32") return llvm::Type::getFloatTy(ctx);
    if (d == "f64") return llvm::Type::getDoubleTy(ctx);
    if (d.consume_front("i")) {
        unsigned bits = 0;
        if (d.getAsInteger(10, bits) || bits == 0) return nullptr;
        return llvm::IntegerType::get(ctx, bits);
    }
    if (d.consume_front("v")) {
        size_t digits = 0;
        while (digits < d.size() && d[digits] >= '0' && d[digits] <= '9') digits++;
        unsigned lanes = 0;
        if (digits == 0 || d.take_front(digits).getAsInteger(10, lanes) || lanes == 0) return nullptr;
        llvm::Type *elem = descriptorType(ctx, d.drop_front(digits));
        if (!elem || elem->isVoidTy() || elem->isVectorTy()) return nullptr;
        return llvm::FixedVectorType::get(elem, lanes);
    }
    return nullptr;
}

static char *dupMessage(const std::string &msg)
{
    return strdup(msg.c_str());
}

static std::string printType(llvm::Type *ty)
{
    std::string out;
    llvm::raw_string_ostream os(out);
    ty->print(os);
    return out;
}

extern "C" char *sx_llvm_check_intrinsic(const char *name, const char *ret,
                                         const char *const *params, int count,
                                         unsigned long long *imm_mask)
{
    *imm_mask = 0;
    llvm::LLVMContext ctx;
    const llvm::Intrinsic::ID id = llvm::Intrinsic::lookupIntrinsicID(name);
    if (id == llvm::Intrinsic::not_intrinsic)
        return dupMessage("LLVM has no intrinsic '" + std::string(name) + "'");
    if (llvm::Intrinsic::isOverloaded(id))
        return dupMessage("'" + std::string(name) + "' is an overloaded LLVM intrinsic; '@intrinsic' binds an intrinsic of one signature");
    if (llvm::Intrinsic::getName(id) != name)
        return dupMessage("LLVM names this intrinsic '" + llvm::Intrinsic::getName(id).str() + "'");
    llvm::FunctionType *want = llvm::Intrinsic::getType(ctx, id);
    llvm::Type *ret_ty = descriptorType(ctx, ret);
    std::vector<llvm::Type *> param_tys;
    bool known = ret_ty != nullptr;
    for (int i = 0; i < count && known; i++) {
        llvm::Type *t = descriptorType(ctx, params[i]);
        if (!t) known = false;
        param_tys.push_back(t);
    }
    if (!known || want != llvm::FunctionType::get(ret_ty, param_tys, false))
        return dupMessage("'" + std::string(name) + "' has the LLVM signature '" + printType(want) + "'");
    const llvm::AttributeList attrs = llvm::Intrinsic::getAttributes(ctx, id, want);
    for (int i = 0; i < count && i < 64; i++)
        if (attrs.hasParamAttr(i, llvm::Attribute::ImmArg)) *imm_mask |= 1ull << i;
    return nullptr;
}

/// Runs the clang driver over `filename` with `-c`, the user args and
/// `extra_flags`, without executing its jobs. A non-null `cpu` goes to the
/// driver as `cpuFlag` gives it. Returns nullptr on failure (sets out_error).
static std::unique_ptr<DriverJobs>
buildDriverJobs(const char *filename,
                const char **args, int num_args,
                const llvm::SmallVectorImpl<const char *> &extra_flags,
                const char *cpu,
                char **out_error)
{
    auto jobs = std::make_unique<DriverJobs>();
    jobs->drv.setCheckInputsExist(false);
    std::optional<std::string> cpu_flag;
    if (cpu) cpu_flag = cpuFlag(jobs->drv, args, num_args, cpu);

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
    if (cpu_flag) driver_args.push_back(cpu_flag->c_str());
    for (int i = 0; i < num_args; i++)
        driver_args.push_back(args[i]);
    driver_args.push_back(filename);

    jobs->comp.reset(jobs->drv.BuildCompilation(driver_args));
    if (!jobs->comp || jobs->comp->getJobs().empty()) {
        if (out_error) *out_error = strdup("failed to build compilation");
        return nullptr;
    }
    return jobs;
}

/// The comma-separated `features` as target features (`+avx2`, `-sse4a`).
static std::vector<std::string> splitFeatures(const char *features) {
    std::vector<std::string> out;
    if (!features) return out;
    llvm::SmallVector<llvm::StringRef, 64> parts;
    llvm::StringRef(features).split(parts, ',', -1, false);
    for (llvm::StringRef part : parts) out.push_back(part.str());
    return out;
}

/// A CompilerInstance for one cc1 job. `features` follow the driver's, so
/// they win.
static std::unique_ptr<clang::CompilerInstance>
createCompilerInstance(const llvm::opt::ArgStringList &cc1_args,
                       clang::DiagnosticsEngine &diags,
                       const char *features,
                       std::unique_ptr<clang::DiagnosticConsumer> consumer,
                       char **out_error)
{
    auto invocation = std::make_shared<clang::CompilerInvocation>();
    bool ok = clang::CompilerInvocation::CreateFromArgs(
        *invocation, cc1_args, diags);
    if (!ok) {
        if (out_error) *out_error = strdup("failed to create compiler invocation");
        return nullptr;
    }

    clang::TargetOptions &target_opts = invocation->getTargetOpts();
    for (std::string &feature : splitFeatures(features))
        target_opts.FeaturesAsWritten.push_back(std::move(feature));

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

/// Build a CompilerInstance from user args + filename using the Driver.
/// Returns nullptr on failure (sets out_error).
static std::unique_ptr<clang::CompilerInstance>
buildCompilerInstance(const char *filename,
                      const char **args, int num_args,
                      const llvm::SmallVectorImpl<const char *> &extra_flags,
                      const char *cpu, const char *features,
                      std::unique_ptr<clang::DiagnosticConsumer> consumer,
                      char **out_error)
{
    auto jobs = buildDriverJobs(filename, args, num_args, extra_flags, cpu, out_error);
    if (!jobs) return nullptr;
    const auto &cmd = llvm::cast<clang::driver::Command>(
        *jobs->comp->getJobs().begin());
    return createCompilerInstance(cmd.getArguments(), jobs->diags, features,
                                  std::move(consumer), out_error);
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
    auto CI = buildCompilerInstance(filename, args, num_args, extra, nullptr, nullptr,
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
    auto CI = buildCompilerInstance(filename, args, num_args, extra, nullptr, nullptr,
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

static void initializeAllTargets() {
    llvm::InitializeAllTargets();
    llvm::InitializeAllTargetMCs();
    llvm::InitializeAllAsmPrinters();
    llvm::InitializeAllAsmParsers();
}

static LLVMMemoryBufferRef objectBuffer(const llvm::SmallVectorImpl<char> &obj) {
    auto buf = llvm::MemoryBuffer::getMemBufferCopy(
        llvm::StringRef(obj.data(), obj.size()), "c_import.o");
    return llvm::wrap(buf.release());
}

static LLVMMemoryBufferRef compileCToObject(const char *filename,
                                            const char **args, int num_args,
                                            const char *cpu, const char *features,
                                            char **out_error)
{
    // Use a local context — the module is temporary, only .o bytes are kept
    llvm::LLVMContext ctx;

    llvm::SmallVector<const char *, 4> extra;
    extra.push_back("-fPIC");
    auto consumer = std::make_unique<CapturingDiagnosticConsumer>();
    auto *diagnostics = consumer.get();
    auto CI = buildCompilerInstance(filename, args, num_args, extra, cpu, features,
                                    std::move(consumer), out_error);
    if (!CI) return nullptr;

    clang::EmitLLVMOnlyAction action(&ctx);
    if (!CI->ExecuteAction(action)) {
        if (out_error)
            *out_error = strdup(
                diagnostics->first_error.value_or("clang compilation failed").c_str());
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

    // The CPU, the features, the optimization level, the relocation model
    // and the code model of the invocation, as Clang's own backend takes
    // them. Creating the target filled `Features`.
    const clang::TargetOptions &target_opts = CI->getTargetOpts();
    const clang::CodeGenOptions &codegen_opts = CI->getCodeGenOpts();
    llvm::CodeGenOptLevel opt_level =
        llvm::CodeGenOpt::getLevel(codegen_opts.OptimizationLevel)
            .value_or(llvm::CodeGenOptLevel::Default);
    std::optional<llvm::CodeModel::Model> code_model =
        llvm::StringSwitch<std::optional<llvm::CodeModel::Model>>(codegen_opts.CodeModel)
            .Case("tiny", llvm::CodeModel::Tiny)
            .Case("small", llvm::CodeModel::Small)
            .Case("kernel", llvm::CodeModel::Kernel)
            .Case("medium", llvm::CodeModel::Medium)
            .Case("large", llvm::CodeModel::Large)
            .Default(std::nullopt);
    llvm::TargetOptions opts;
    opts.EmulatedTLS = codegen_opts.EmulatedTLS;
    opts.UseInitArray = codegen_opts.UseInitArray;
    auto TM = std::unique_ptr<llvm::TargetMachine>(
        target->createTargetMachine(triple, target_opts.CPU,
                                    llvm::join(target_opts.Features, ","), opts,
                                    codegen_opts.RelocationModel, code_model, opt_level));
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

    return objectBuffer(obj_buf);
}

/* ------------------------------------------------------------------ */
/* Assembly source compilation to native object code                   */
/* ------------------------------------------------------------------ */

/// Writes the preprocessed text of the input into `out`, as `-E` does.
class PreprocessToStringAction : public clang::PreprocessorFrontendAction {
    std::string &out;

public:
    explicit PreprocessToStringAction(std::string &out) : out(out) {}

protected:
    void ExecuteAction() override {
        clang::CompilerInstance &CI = getCompilerInstance();
        llvm::raw_string_ostream os(out);
        clang::DoPrintPreprocessedInput(CI.getPreprocessor(), &os,
                                        CI.getPreprocessorOutputOpts());
    }
};

/// What the cc1as job of the driver gives the assembler.
struct AssemblerArgs {
    std::string triple;
    std::string cpu;
    std::vector<std::string> features;
    std::vector<std::string> include_dirs;
    bool no_exec_stack = false;
};

static AssemblerArgs parseAssemblerArgs(const llvm::opt::ArgStringList &cc1as_args) {
    AssemblerArgs out;
    for (size_t i = 0; i < cc1as_args.size(); i++) {
        llvm::StringRef arg = cc1as_args[i];
        bool has_value = i + 1 < cc1as_args.size();
        if (arg == "-triple" && has_value) out.triple = cc1as_args[++i];
        else if (arg == "-target-cpu" && has_value) out.cpu = cc1as_args[++i];
        else if (arg == "-target-feature" && has_value) out.features.push_back(cc1as_args[++i]);
        else if (arg == "-I" && has_value) out.include_dirs.push_back(cc1as_args[++i]);
        else if (arg.starts_with("-I")) out.include_dirs.push_back(arg.drop_front(2).str());
        else if (arg == "-mnoexecstack") out.no_exec_stack = true;
    }
    return out;
}

/// The first error of an assembly, as `<file>:<line>: <message>`.
struct FirstAsmError {
    std::optional<std::string> message;

    void note(const llvm::SMDiagnostic &diag) {
        if (diag.getKind() != llvm::SourceMgr::DK_Error || message) return;
        message = (diag.getFilename() + ":" + llvm::Twine(diag.getLineNo()) + ": " +
                   diag.getMessage()).str();
    }
};

/// Assembles `source` with LLVM MC for `as`, as the cc1as job would.
static LLVMMemoryBufferRef assembleToObject(std::unique_ptr<llvm::MemoryBuffer> source,
                                            const AssemblerArgs &as,
                                            char **out_error)
{
    llvm::Triple triple(as.triple);
    std::string err_str;
    const llvm::Target *target = llvm::TargetRegistry::lookupTarget(triple, err_str);
    if (!target) {
        if (out_error) *out_error = strdup(("target lookup failed: " + err_str).c_str());
        return nullptr;
    }

    FirstAsmError first_error;
    llvm::SourceMgr src_mgr;
    src_mgr.AddNewSourceBuffer(std::move(source), llvm::SMLoc());
    src_mgr.setIncludeDirs(as.include_dirs);

    llvm::MCTargetOptions mc_options;
    mc_options.MCNoExecStack = as.no_exec_stack;
    std::unique_ptr<llvm::MCRegisterInfo> mri(target->createMCRegInfo(triple));
    std::unique_ptr<llvm::MCAsmInfo> mai(target->createMCAsmInfo(*mri, triple, mc_options));
    std::unique_ptr<llvm::MCSubtargetInfo> sti(
        target->createMCSubtargetInfo(triple, as.cpu, llvm::join(as.features, ",")));
    std::unique_ptr<llvm::MCInstrInfo> mcii(target->createMCInstrInfo());
    if (!mri || !mai || !sti || !mcii) {
        if (out_error) *out_error = strdup("the target has no assembler");
        return nullptr;
    }

    // The context points to the object file info, so the info outlives it.
    std::unique_ptr<llvm::MCObjectFileInfo> mofi;
    llvm::MCContext mc_ctx(triple, mai.get(), mri.get(), sti.get(), &src_mgr, &mc_options);
    mc_ctx.setDiagnosticHandler(
        [&first_error](const llvm::SMDiagnostic &diag, bool, const llvm::SourceMgr &,
                       std::vector<const llvm::MDNode *> &) { first_error.note(diag); });
    mofi.reset(target->createMCObjectFileInfo(mc_ctx, /*PIC=*/true));
    mc_ctx.setObjectFileInfo(mofi.get());

    llvm::SmallVector<char, 0> obj_buf;
    llvm::raw_svector_ostream os(obj_buf);
    std::unique_ptr<llvm::MCAsmBackend> mab(
        target->createMCAsmBackend(*sti, *mri, mc_options));
    std::unique_ptr<llvm::MCCodeEmitter> emitter(target->createMCCodeEmitter(*mcii, mc_ctx));
    if (!mab || !emitter) {
        if (out_error) *out_error = strdup("the target has no assembler");
        return nullptr;
    }
    std::unique_ptr<llvm::MCObjectWriter> writer = mab->createObjectWriter(os);
    std::unique_ptr<llvm::MCStreamer> streamer(target->createMCObjectStreamer(
        triple, mc_ctx, std::move(mab), std::move(writer), std::move(emitter), *sti));
    // A Mach-O object without a build version makes ld64 warn and guess the
    // platform.
    if (triple.isOSBinFormatMachO() && triple.isOSDarwin())
        streamer->emitVersionForTarget(triple, llvm::VersionTuple(), nullptr,
                                       llvm::VersionTuple());

    std::unique_ptr<llvm::MCAsmParser> parser(
        llvm::createMCAsmParser(src_mgr, mc_ctx, *streamer, *mai));
    std::unique_ptr<llvm::MCTargetAsmParser> target_parser(
        target->createMCAsmParser(*sti, *parser, *mcii, mc_options));
    if (!target_parser) {
        if (out_error) *out_error = strdup("the target has no assembly parser");
        return nullptr;
    }
    parser->setTargetParser(*target_parser);
    bool failed = parser->Run(/*NoInitialTextSection=*/false);
    if (failed || first_error.message) {
        if (out_error)
            *out_error = strdup(first_error.message.value_or("assembly failed").c_str());
        return nullptr;
    }
    return objectBuffer(obj_buf);
}

/// A `.S` source goes through the preprocessor job of the driver, then the
/// assembler. A `.s` source goes to the assembler as it is.
static LLVMMemoryBufferRef compileAssemblyToObject(const char *filename,
                                                   const char **args, int num_args,
                                                   const char *cpu, const char *features,
                                                   char **out_error)
{
    llvm::SmallVector<const char *, 4> extra;
    extra.push_back("-fPIC");
    auto jobs = buildDriverJobs(filename, args, num_args, extra, cpu, out_error);
    if (!jobs) return nullptr;

    const clang::driver::Command *preprocess = nullptr;
    const clang::driver::Command *assemble = nullptr;
    for (const clang::driver::Command &job : jobs->comp->getJobs()) {
        const auto &job_args = job.getArguments();
        if (job_args.empty()) continue;
        llvm::StringRef mode = job_args.front();
        if (mode == "-cc1") preprocess = &job;
        else if (mode == "-cc1as") assemble = &job;
    }
    if (!assemble) {
        if (out_error) *out_error = strdup("the driver made no assembler job");
        return nullptr;
    }

    AssemblerArgs as = parseAssemblerArgs(assemble->getArguments());
    for (std::string &feature : splitFeatures(features))
        as.features.push_back(std::move(feature));

    std::unique_ptr<llvm::MemoryBuffer> source;
    if (preprocess) {
        auto consumer = std::make_unique<CapturingDiagnosticConsumer>();
        auto *diagnostics = consumer.get();
        auto CI = createCompilerInstance(preprocess->getArguments(), jobs->diags,
                                         features, std::move(consumer), out_error);
        if (!CI) return nullptr;
        std::string text;
        PreprocessToStringAction action(text);
        if (!CI->ExecuteAction(action)) {
            if (out_error)
                *out_error = strdup(
                    diagnostics->first_error.value_or("preprocessing failed").c_str());
            return nullptr;
        }
        source = llvm::MemoryBuffer::getMemBufferCopy(text, filename);
    } else {
        auto file = llvm::MemoryBuffer::getFile(filename);
        if (!file) {
            if (out_error)
                *out_error = strdup(("cannot read: " + file.getError().message()).c_str());
            return nullptr;
        }
        source = std::move(*file);
    }
    return assembleToObject(std::move(source), as, out_error);
}

extern "C" LLVMMemoryBufferRef sx_clang_compile_to_object(
    const char *filename,
    const char **args, int num_args,
    const char *cpu, const char *features,
    char **out_error)
{
    initializeAllTargets();
    llvm::StringRef ext = llvm::sys::path::extension(filename);
    if (ext == ".S" || ext == ".s")
        return compileAssemblyToObject(filename, args, num_args, cpu, features, out_error);
    return compileCToObject(filename, args, num_args, cpu, features, out_error);
}

/* ------------------------------------------------------------------ */
/* Strong-definition scan over a compiled object buffer                */
/* ------------------------------------------------------------------ */

#include <llvm/ADT/DenseSet.h>
#include <llvm/Object/COFF.h>
#include <llvm/Object/ObjectFile.h>

/* A COFF object marks an inline C++ function or a template instance with
   COMDAT selection IMAGE_COMDAT_SELECT_ANY, not as a weak symbol. */
static llvm::DenseSet<int32_t> coffMergedComdatSections(const llvm::object::COFFObjectFile &coff)
{
    using namespace llvm;
    DenseSet<int32_t> merged;
    for (const object::SymbolRef &sym : coff.symbols()) {
        object::COFFSymbolRef cs = coff.getCOFFSymbol(sym);
        if (!cs.isSectionDefinition()) continue;
        const object::coff_aux_section_definition *def = cs.getSectionDefinition();
        if (!def) continue;
        auto secOrErr = coff.getSection(cs.getSectionNumber());
        if (!secOrErr) { consumeError(secOrErr.takeError()); continue; }
        const object::coff_section *sec = *secOrErr;
        if (!sec || !(sec->Characteristics & COFF::IMAGE_SCN_LNK_COMDAT)) continue;
        if (def->Selection == COFF::IMAGE_COMDAT_SELECT_NODUPLICATES) continue;
        merged.insert(cs.getSectionNumber());
    }
    return merged;
}

extern "C" SxCSymbolList *sx_clang_object_strong_definitions(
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
    const object::ObjectFile &file = **objOrErr;
    const auto *coff = dyn_cast<object::COFFObjectFile>(&file);
    const DenseSet<int32_t> comdats = coff ? coffMergedComdatSections(*coff) : DenseSet<int32_t>();

    std::vector<std::string> names;
    for (const object::SymbolRef &sym : file.symbols()) {
        auto flagsOrErr = sym.getFlags();
        if (!flagsOrErr) { consumeError(flagsOrErr.takeError()); continue; }
        uint32_t flags = *flagsOrErr;
        if (flags & object::SymbolRef::SF_Undefined) continue;
        if (!(flags & object::SymbolRef::SF_Global)) continue;
        if (flags & object::SymbolRef::SF_FormatSpecific) continue;
        if (flags & object::SymbolRef::SF_Weak) continue;
        if (coff && comdats.contains(coff->getCOFFSymbol(sym).getSectionNumber())) continue;
        auto nameOrErr = sym.getName();
        if (!nameOrErr) { consumeError(nameOrErr.takeError()); continue; }
        names.push_back(nameOrErr->str());
    }

    SxCSymbolList *list = (SxCSymbolList *)malloc(sizeof(SxCSymbolList));
    list->num_names = (int)names.size();
    list->names = (const char **)malloc(sizeof(char *) * (names.empty() ? 1 : names.size()));
    for (size_t i = 0; i < names.size(); i++)
        list->names[i] = strdup(names[i].c_str());
    list->global_prefix = file.isMachO() ? "_" : "";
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
/* JIT linking: unwind records, lifecycle of C objects                 */
/* ------------------------------------------------------------------ */

#include <llvm/ExecutionEngine/JITLink/JITLink.h>
#include <llvm/ExecutionEngine/Orc/LLJIT.h>
#include <llvm/ExecutionEngine/Orc/ObjectFileInterface.h>
#include <llvm/ExecutionEngine/Orc/ObjectLinkingLayer.h>
#include <llvm/ExecutionEngine/Orc/ObjectTransformLayer.h>
#include <llvm/ExecutionEngine/Orc/Shared/MachOObjectFormat.h>
#include <llvm/Support/Endian.h>
#include <llvm/Support/FormatVariadic.h>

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

/* LLVM prepares a `__LD,__compact_unwind` record by the block of its function.
   The record takes the first FDE keep-alive edge of that block. A pc-begin of
   symbol + addend counts as the symbol. An object without
   `.subsections_via_symbols` keeps `__text` as one block, where an assembly
   function at a local label has no symbol. Its record then takes the FDE or
   the start of another function. This plugin takes the records out of that
   pass and prepares each record by the address of its function. */
class CompactUnwindByAddress : public ObjectLinkingLayer::Plugin {
public:
    void modifyPassConfig(MaterializationResponsibility &, jitlink::LinkGraph &G,
                          jitlink::PassConfiguration &config) override {
        const Triple &triple = G.getTargetTriple();
        if (!triple.isOSBinFormatMachO() || !G.findSectionByName(MachOCompactUnwindSectionName))
            return;
        uint32_t dwarfMode;
        switch (triple.getArch()) {
        case Triple::aarch64: dwarfMode = 0x03000000; break;
        case Triple::x86_64: dwarfMode = 0x04000000; break;
        default: return;
        }
        // The layer appends the pass that makes a weak definition external
        // when another object defines it first, and then asks the plugins.
        // The pairing goes after the eh-frame passes and in front of that
        // pass: an FDE whose pc-begin is that symbol plus an offset has no
        // start after it.
        config.PrePrunePasses.insert(std::prev(config.PrePrunePasses.end()),
                                     [dwarfMode](jitlink::LinkGraph &G) { return pairRecords(G, dwarfMode); });
        // First of all: the compact unwind pass of LLVM then finds no
        // records, and the eh-frame passes find a symbol at the start of
        // each function that has a record.
        config.PrePrunePasses.insert(config.PrePrunePasses.begin(), takeRecords);
    }

    Error notifyFailed(MaterializationResponsibility &) override { return Error::success(); }
    Error notifyRemovingResources(JITDylib &, ResourceKey) override { return Error::success(); }
    void notifyTransferringResources(JITDylib &, ResourceKey, ResourceKey) override {}

private:
    static constexpr const char *heldRecords = "sx,__compact_unwind";

    // A record is pc-begin, pc-range, encoding, personality and LSDA.
    static size_t recordSize(const jitlink::LinkGraph &G) { return 3 * G.getPointerSize() + 2 * 4; }

    static uint32_t recordField(const jitlink::LinkGraph &G, const jitlink::Block &record, size_t offset) {
        return support::endian::read32(record.getContent().data() + offset, G.getEndianness());
    }

    static Error recordError(const jitlink::LinkGraph &G, const jitlink::Block &record,
                             const Twine &what) {
        return make_error<jitlink::JITLinkError>("In " + G.getName() + ", compact unwind record at " +
                                                 formatv("{0:x}", record.getAddress()) + " " + what);
    }

    // Splits the records into a held section and points the pc-begin of each
    // record at a new symbol at the start of its function.
    static Error takeRecords(jitlink::LinkGraph &G) {
        using namespace jitlink;
        auto &held = G.createSection(heldRecords, MemProt::Read);
        G.mergeSections(held, *G.findSectionByName(MachOCompactUnwindSectionName),
                        /*PreserveSrcSection=*/true);

        struct Function {
            Edge *pcBegin;
            Block *code;
            ExecutorAddrDiff start;
        };
        std::vector<Function> functions;
        DenseMap<Block *, ExecutorAddrDiff> lastEnd;
        const size_t size = recordSize(G);
        std::vector<Block *> whole(held.blocks().begin(), held.blocks().end());
        for (Block *block : whole) {
            if (block->getSize() == 0) continue;
            if (block->getSize() % size)
                return recordError(G, *block, "has a size that is not a multiple of " + Twine(size));
            SmallVector<Edge::OffsetT> splits;
            for (size_t at = size; at < block->getSize(); at += size) splits.push_back(at);
            for (Block *record : G.splitBlock(*block, splits)) {
                auto atStart = record->edges_at(0);
                if (atStart.begin() == atStart.end()) return recordError(G, *record, "has no pc-begin edge");
                Edge &pcBegin = *atStart.begin();
                Symbol &target = pcBegin.getTarget();
                if (!target.isDefined())
                    return recordError(G, *record, "points at external symbol " + *target.getName());
                Block &code = target.getBlock();
                ExecutorAddr start = target.getAddress() + pcBegin.getAddend();
                uint32_t range = recordField(G, *record, G.getPointerSize());
                if (start < code.getAddress() || start + range > code.getRange().End)
                    return recordError(G, *record, "covers addresses outside the block of its function");
                ExecutorAddrDiff offset = start - code.getAddress();
                functions.push_back({&pcBegin, &code, offset});
                auto &end = lastEnd[&code];
                end = std::max(end, offset + range);
            }
        }
        // LLVM merges records of equal encoding, and its unwind index ends
        // where the symbol of the last record that it keeps ends. Thus each
        // symbol ends where the last record function of its block ends.
        for (Function &f : functions) {
            f.pcBegin->setTarget(G.addAnonymousSymbol(*f.code, f.start, lastEnd[f.code] - f.start, false, false));
            f.pcBegin->setAddend(0);
        }
        return Error::success();
    }

    // The start of the function an FDE covers, from the pc-begin edge the
    // eh-frame pass made, when this graph defines that function.
    static std::optional<ExecutorAddr> fdeStart(const jitlink::LinkGraph &G, const jitlink::Block &fde) {
        uint32_t length = support::endian::read32(fde.getContent().data(), G.getEndianness());
        jitlink::Edge::OffsetT pcBegin = (length == 0xffffffff ? 12 : 4) + 4;
        for (const jitlink::Edge &e : fde.edges_at(pcBegin))
            if (e.getTarget().isDefined()) return e.getTarget().getAddress() + e.getAddend();
        return std::nullopt;
    }

    // The function keeps its record alive, and a record whose encoding names
    // DWARF keeps the FDE that starts at its function alive. Then the records
    // go back to `__LD,__compact_unwind`.
    static Error pairRecords(jitlink::LinkGraph &G, uint32_t dwarfMode) {
        using namespace jitlink;
        Section &held = *G.findSectionByName(heldRecords);
        Section *records = G.findSectionByName(MachOCompactUnwindSectionName);
        // The eh-frame registration plugin of LLVM removes the records, and
        // the FDEs alone then describe the functions.
        if (!records) {
            G.removeSection(held);
            return Error::success();
        }
        Section *ehFrame = G.findSectionByName(MachOEHFrameSectionName);
        const size_t size = recordSize(G);
        for (Block *record : held.blocks()) {
            if (record->getSize() == 0) continue;
            Symbol &function = record->edges_at(0).begin()->getTarget();
            Block &code = function.getBlock();
            Symbol &recordSym = G.addAnonymousSymbol(*record, 0, size, false, false);
            Symbol *fde = nullptr;
            if (ehFrame)
                for (Edge &e : code.edges_at(0))
                    if (e.getKind() == Edge::KeepAlive && e.getTarget().isDefined() &&
                        &e.getTarget().getSection() == ehFrame &&
                        fdeStart(G, e.getTarget().getBlock()) == function.getAddress()) {
                        fde = &e.getTarget();
                        e.setTarget(recordSym);
                        break;
                    }
            if (!fde) code.addEdge(Edge::KeepAlive, 0, recordSym, 0);
            if ((recordField(G, *record, G.getPointerSize() + 4) & 0x0f000000) == dwarfMode) {
                if (!fde)
                    return recordError(G, *record,
                                       formatv("needs DWARF, but no FDE starts at {0:x}", function.getAddress()));
                record->addEdge(Edge::KeepAlive, 0, *fde, 0);
            }
        }
        G.mergeSections(*records, held);
        return Error::success();
    }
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

extern "C" void sx_jit_prepare_compact_unwind_by_address(LLVMOrcLLJITRef jit)
{
    auto &J = *reinterpret_cast<LLJIT *>(jit);
    if (auto *layer = dyn_cast<ObjectLinkingLayer>(&J.getObjLinkingLayer()))
        layer->addPlugin(std::make_shared<CompactUnwindByAddress>());
}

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

/* ------------------------------------------------------------------ */
/* JITLink dry run                                                     */
/* ------------------------------------------------------------------ */

#include <llvm/ExecutionEngine/Orc/EHFrameRegistrationPlugin.h>
#include <llvm/ExecutionEngine/Orc/ExecutorProcessControl.h>
#include <llvm/ExecutionEngine/Orc/TaskDispatch.h>

#include <map>
#include <mutex>

namespace {

using namespace llvm;
using namespace llvm::orc;

/* Lays each graph out in host memory at its host address. It sets no page
   protection and runs no finalize action, so the code never executes. */
class DryRunMemoryManager : public jitlink::JITLinkMemoryManager {
public:
    explicit DryRunMemoryManager(unsigned pageSize) : pageSize(pageSize) {}

    void allocate(const jitlink::JITLinkDylib *, jitlink::LinkGraph &G, OnAllocatedFunction onAllocated) override {
        jitlink::BasicLayout layout(G);
        auto sizes = layout.getContiguousPageBasedLayoutSizes(pageSize);
        if (!sizes) return onAllocated(sizes.takeError());
        auto memory = std::make_unique<std::vector<char>>(sizes->total() + pageSize);
        char *base = reinterpret_cast<char *>(alignAddr(memory->data(), Align(pageSize)));
        char *nextStandard = base;
        char *nextFinalize = base + sizes->StandardSegs;
        for (auto &kv : layout.segments()) {
            auto &segment = kv.second;
            char *&next = kv.first.getMemLifetime() == MemLifetime::Standard ? nextStandard : nextFinalize;
            segment.WorkingMem = next;
            segment.Addr = ExecutorAddr::fromPtr(next);
            next += alignTo(segment.ContentSize + segment.ZeroFillSize, pageSize);
        }
        if (auto err = layout.apply()) return onAllocated(std::move(err));
        onAllocated(std::make_unique<Alloc>(*this, std::move(memory)));
    }

    void deallocate(std::vector<FinalizedAlloc> allocs, OnDeallocatedFunction onDeallocated) override {
        {
            std::lock_guard<std::mutex> lock(mutex);
            for (auto &alloc : allocs) live.erase(alloc.release().getValue());
        }
        onDeallocated(Error::success());
    }

private:
    class Alloc : public InFlightAlloc {
    public:
        Alloc(DryRunMemoryManager &owner, std::unique_ptr<std::vector<char>> memory)
            : owner(owner), memory(std::move(memory)) {}

        void finalize(OnFinalizedFunction onFinalized) override {
            uint64_t key = ExecutorAddr::fromPtr(memory->data()).getValue();
            {
                std::lock_guard<std::mutex> lock(owner.mutex);
                owner.live[key] = std::move(memory);
            }
            onFinalized(FinalizedAlloc(ExecutorAddr(key)));
        }

        void abandon(OnAbandonedFunction onAbandoned) override { onAbandoned(Error::success()); }

    private:
        DryRunMemoryManager &owner;
        std::unique_ptr<std::vector<char>> memory;
    };

    unsigned pageSize;
    std::mutex mutex;
    std::map<uint64_t, std::unique_ptr<std::vector<char>>> live;
};

/* An executor for `triple` that runs nothing. */
class DryRunExecutor : public ExecutorProcessControl {
public:
    DryRunExecutor(const Triple &triple, unsigned pageSize, jitlink::JITLinkMemoryManager &memMgr)
        : ExecutorProcessControl(std::make_shared<SymbolStringPool>(), std::make_unique<InPlaceTaskDispatcher>()) {
        TargetTriple = triple;
        PageSize = pageSize;
        MemMgr = &memMgr;
    }

    Expected<int32_t> runAsMain(ExecutorAddr, ArrayRef<std::string>) override { return refusal(); }
    Expected<int32_t> runAsVoidFunction(ExecutorAddr) override { return refusal(); }
    Expected<int32_t> runAsIntFunction(ExecutorAddr, int) override { return refusal(); }
    void callWrapperAsync(ExecutorAddr, IncomingWFRHandler onComplete, ArrayRef<char>) override {
        onComplete(shared::WrapperFunctionBuffer::createOutOfBandError("a JITLink dry run executes nothing"));
    }
    Error disconnect() override { return Error::success(); }

private:
    static Error refusal() {
        return make_error<StringError>("a JITLink dry run executes nothing", inconvertibleErrorCode());
    }
};

} // namespace

extern "C" char *sx_jitlink_dry_run(const char *triple, const LLVMMemoryBufferRef *objects, size_t count,
                                    int register_eh_frames)
{
    Triple target(triple);
    unsigned pageSize = target.isAArch64() ? 16384 : 4096;
    DryRunMemoryManager memMgr(pageSize);
    std::string failures;
    {
        ExecutionSession ES(std::make_unique<DryRunExecutor>(target, pageSize, memMgr));
        ES.setErrorReporter([&](Error err) { failures += toString(std::move(err)) + "\n"; });
        auto &main = ES.createBareJITDylib("main");
        ObjectLinkingLayer layer(ES, memMgr);
        // In the JIT of sx, the layer comes with the eh-frame plugin, and the
        // compact unwind plugin goes after it.
        if (register_eh_frames)
            layer.addPlugin(std::make_shared<EHFrameRegistrationPlugin>(ExecutorAddr(1), ExecutorAddr(2)));
        layer.addPlugin(std::make_shared<CompactUnwindByAddress>());

        SymbolLookupSet names;
        DenseSet<SymbolStringPtr> seen;
        for (size_t i = 0; i < count && failures.empty(); i++) {
            auto buffer = MemoryBuffer::getMemBufferCopy(unwrap(objects[i])->getBuffer(),
                                                         "dry-run-" + std::to_string(i) + ".o");
            auto interface = getObjectFileInterface(ES, buffer->getMemBufferRef());
            if (!interface) {
                failures += toString(interface.takeError()) + "\n";
                break;
            }
            for (auto &kv : interface->SymbolFlags)
                if (seen.insert(kv.first).second) names.add(kv.first);
            if (auto err = layer.add(main, std::move(buffer))) failures += toString(std::move(err)) + "\n";
        }
        if (failures.empty()) {
            auto found = ES.lookup(makeJITDylibSearchOrder(&main), std::move(names));
            if (!found) failures += toString(found.takeError()) + "\n";
        }
        if (auto err = ES.endSession()) failures += toString(std::move(err)) + "\n";
    }
    return failures.empty() ? nullptr : strdup(failures.c_str());
}
