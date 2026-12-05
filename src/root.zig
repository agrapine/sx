const sxlex = @import("sxlex");

pub const llvm_api = @import("llvm_api.zig");
pub const heap = @import("heap.zig");
pub const token = sxlex.token;
pub const token_list = sxlex.token_list;
pub const lexer = sxlex.lexer;
pub const lexer_tests = @import("lexer.test.zig");
pub const ast = @import("ast.zig");
pub const parser = @import("parser.zig");
pub const parser_tests = @import("parser.test.zig");
pub const print = @import("print.zig");
pub const print_tests = @import("print.test.zig");
pub const types = @import("types.zig");
pub const types_tests = @import("types.test.zig");
pub const target = @import("target.zig");
pub const target_tests = @import("target.test.zig");
pub const jit_emutls_tests = @import("jit_emutls.test.zig");
pub const contracts = @import("contracts.zig");
pub const source_site = @import("source_site.zig");
pub const source_site_tests = @import("source_site.test.zig");
pub const errors = @import("errors.zig");
pub const errors_tests = @import("errors.test.zig");
pub const trace_runtime_tests = @import("runtime_trace.test.zig");
pub const sema = @import("sema.zig");
pub const sema_tests = @import("sema.test.zig");
pub const imports = @import("imports.zig");
pub const imports_tests = @import("imports.test.zig");
pub const name_lookup_tests = @import("name_lookup.test.zig");
pub const core = @import("core.zig");
pub const core_tests = @import("core.test.zig");
pub const c_import = @import("c_import.zig");
pub const c_import_tests = @import("c_import.test.zig");
pub const run_cache = @import("run_cache.zig");
pub const cache_dir = @import("cache_dir.zig");
pub const scratch_dir = @import("scratch_dir.zig");
pub const cache_dir_tests = @import("cache_dir.test.zig");
pub const corpus_run_tests = @import("corpus_run.test.zig");
pub const cli_tests = @import("cli.test.zig");
pub const bench_report_tests = @import("bench_report.test.zig");
pub const library_xx_tests = @import("library_xx.test.zig");
pub const ir = @import("ir/ir.zig");

pub const lsp = struct {
    pub const server = @import("lsp/server.zig");
    pub const transport = @import("lsp/transport.zig");
    pub const types = @import("lsp/types.zig");
    pub const document = @import("lsp/document.zig");
    pub const document_tests = @import("lsp/document.test.zig");
};

test {
    // Discover every test in the module graph so `zig build test` actually
    // runs them. Without this, the test binary finds no `test` blocks at the
    // root and trivially "passes" while exercising nothing. Nested barrels
    // (e.g. ir/ir.zig) carry their own `test { refAllDecls }`, so this chains
    // into them.
    @import("std").testing.refAllDecls(@This());
    // refAllDecls only reaches the top-level decls; the `lsp` files live one
    // struct deeper, so reference them directly to pull in their tests.
    _ = lsp.server;
    _ = lsp.document;
    _ = lsp.document_tests;
    _ = lsp.types;
    _ = lsp.transport;
}
