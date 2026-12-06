const std = @import("std");
const builtin = @import("builtin");
const corpus_paths = @import("corpus_paths");

// End-to-end example regression runner. For every example
// `<root>/<cat>/<name>.sx` under examples/, spawn the installed `sx` binary on
// it, capture stdout/stderr/exit, normalize, and diff against the snapshot
// stored in `<root>/<cat>/expected/`. Optional `<name>.ir` snapshots
// additionally diff `sx ir` output; a `<name>.build` sidecar carries
// per-example directives (AOT, cross-target, bundle/apk smoke tests, ...).
//
// This is the sole regression runner — `zig build test` is the only way to run
// the corpus.
//
// Each example runs in its OWN subprocess (via std.process.run), so a crashing
// example reports its exit code (or 128+signal, matching a shell's `$?`) instead
// of taking down the test binary. A per-run deadline guards against hangs. The
// `sx ir` checks and the compile of each `diagnostics` example run in a
// `sx --batch` worker of the pool thread instead: each job runs in a forked
// child of a worker that loaded LLVM and Clang and parsed the stdlib once.
//
// Execution model: the sweep first collects every runnable item (all categories,
// sequential directory walk), then runs them on a worker-thread pool
// (default `cores - 2`, override with `SX_CORPUS_JOBS=<n>`), ordering heavy
// categories (`http`, `vendor`, `ui`, `platform`) and AOT/APK builds first so
// long compiles start immediately. Socket-heavy `http` examples run inside the
// parallel pool under a concurrency cap (`httpRunSlots`) so workers stay busy on other
// categories without loopback or socket burst contention. Each item writes into
// its own preassigned result slot, and slots are reported in collection order
// after the pool drains so failure output is deterministic regardless of
// completion order. An example whose `.build` sets `"serial": true` runs
// sequentially after the pool drains — for wall-clock-sensitive tests (socket
// deadlines) and AOT exec timing (a freshly linked binary pays a one-time macOS
// code-signature/XProtect scan on first exec that inflates `run_ns` under load).
// For `"aot"` + `"serial"` examples, the compile, link, symbol/bundle checks,
// and `sx ir` capture run in the parallel pool, and only executing the linked
// binary waits for the serial tail.
//
// Timing: every run is measured. JIT examples additionally pass `--time` to
// `sx run`, whose stage table (a well-delimited stderr suffix, stripped before
// snapshot comparison) yields the true compile-vs-run split: the `jit` stage
// IS the program's run phase. AOT examples get the split for free (separate
// build/exec subprocesses). After each sweep a sorted per-example report is
// written to `.sx-tmp/corpus-timing-<root>.txt`; examples whose RUN phase
// exceeds the 1-second budget are flagged there. The report is diagnostic
// output only — it never affects pass/fail.
//
// Paths + the `sx` binary path are injected at configure time (build.zig
// `corpus_paths`); the FILE LIST is enumerated at test time, so new examples are
// covered with no edit here. The child runs with cwd = repo root and is handed a
// repo-relative path (e.g. `examples/0001-foo.sx`) — exactly the form the stored
// snapshots are normalized to, and the cwd `tests/fixtures/` imports resolve
// against.
//
// Snapshots are regenerated in-build with `zig build test -Dupdate-goldens`
// (see the update-mode branch below) — no shell script needed.

/// Per-example wall-clock cap covering compile + run — a hang backstop, not a
/// performance gate. A cold compile dominates: the costliest examples (http,
/// std/zip) take 10-15s on an idle machine with the Debug compiler, and CPU
/// contention stretches that in proportion (~100s at six busy threads per
/// core). Their run phases take under a second.
const TIMEOUT_SECS = 180;
const MAX_OUTPUT = 16 * 1024 * 1024;

/// An example's RUN phase (post-compile) must fit in 1s.
const RUN_BUDGET_NS: u64 = 1_000_000_000;

/// The one directory a corpus run owns. Everything an example's build sidecar
/// declares as an output lives here, and it is the only place the runner
/// deletes from: the repo root also holds untracked user content (`assets/`,
/// scratch trees) that no test may touch.
const SANDBOX_DIR = ".sx-tmp";

/// A repo-relative path the corpus run owns — strictly inside `SANDBOX_DIR`,
/// with no `.`/`..` hop and no absolute prefix. `remove` is reachable only
/// through this type, so a path an example authored gets to `rm -rf` only after
/// `parse` accepted it.
const SandboxPath = struct {
    rel: []const u8,

    fn parse(rel: []const u8) ?SandboxPath {
        if (std.fs.path.isAbsolute(rel)) return null;
        var it = std.mem.splitScalar(u8, rel, '/');
        if (!std.mem.eql(u8, it.next().?, SANDBOX_DIR)) return null;
        var segments: usize = 0;
        while (it.next()) |seg| {
            if (seg.len == 0) return null;
            if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return null;
            segments += 1;
        }
        return if (segments > 0) .{ .rel = rel } else null;
    }

    /// An output the RUNNER names (as opposed to one a sidecar declares),
    /// placed directly under the run directory of this process (see
    /// `RunDir`). `fmt` must not contain a path separator — that is what keeps
    /// the result inside the sandbox without re-parsing.
    fn own(a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !SandboxPath {
        return .{ .rel = try std.fmt.allocPrint(a, SANDBOX_DIR ++ "/run-{d}/" ++ fmt, .{std.c.getpid()} ++ args) };
    }

    /// A sibling named by appending `suffix` (e.g. `.stage`). `suffix` must not
    /// contain a path separator — that is what keeps the result inside the
    /// sandbox without re-parsing.
    fn suffixed(self: SandboxPath, a: std.mem.Allocator, suffix: []const u8) !SandboxPath {
        return .{ .rel = try std.fmt.allocPrint(a, "{s}{s}", .{ self.rel, suffix }) };
    }

    fn abs(self: SandboxPath, a: std.mem.Allocator, repo_root: []const u8) ![]const u8 {
        return std.fmt.allocPrint(a, "{s}/{s}", .{ repo_root, self.rel });
    }

    /// `rm -rf` the target. Best-effort: a target the build never produced is
    /// not an error.
    fn remove(self: SandboxPath, a: std.mem.Allocator, io: std.Io, repo_root: []const u8) void {
        const path = self.abs(a, repo_root) catch return;
        _ = std.process.run(a, io, .{
            .argv = &.{ "/bin/rm", "-rf", path },
            .timeout = deadline(io),
        }) catch {};
    }
};

/// `<SANDBOX_DIR>/run-<pid>`: the directory that holds every output `own`
/// names, so that concurrent runs from one checkout share no path.
const RunDir = struct {
    path: SandboxPath,

    fn prepare(a: std.mem.Allocator, io: std.Io, repo_root: []const u8) !RunDir {
        const path: SandboxPath = .{ .rel = try std.fmt.allocPrint(a, SANDBOX_DIR ++ "/run-{d}", .{std.c.getpid()}) };
        try std.Io.Dir.createDirPath(.cwd(), io, try path.abs(a, repo_root));
        return .{ .path = path };
    }

    /// Delete the directory when it is empty: a test keeps no output, but
    /// another test of the process can still use the directory.
    fn release(self: RunDir, a: std.mem.Allocator, io: std.Io, repo_root: []const u8) void {
        const abs = self.path.abs(a, repo_root) catch return;
        std.Io.Dir.deleteDir(.cwd(), io, abs) catch {};
    }
};

/// The outputs a `.build` sidecar declares, resolved against the sandbox.
/// `escaped` names the first declared path that left it; the runner reports
/// that and builds nothing, so an escaping path is never created — and never
/// deleted.
const DeclaredOutputs = struct {
    bundle_app: ?SandboxPath = null,
    escaped: ?[]const u8 = null,
};

fn declaredOutputs(cfg: BuildConfig) DeclaredOutputs {
    var res: DeclaredOutputs = .{};
    if (cfg.bundle) |bc| {
        res.bundle_app = SandboxPath.parse(bc.app) orelse return .{ .escaped = bc.app };
    }
    return res;
}

/// Wrap the live C `environ` so spawned children inherit the test process's
/// environment. `Io.Threaded`'s default `process_environ` is EMPTY, and a null
/// `environ_map` on a spawn falls back to it — so without this the child `sx`
/// runs with no PATH (and getenv-based examples like 1222 fail spuriously).
/// The slice points into the process-lifetime `environ` global; no copy needed.
fn currentEnviron() std.process.Environ {
    const raw: [*:null]const ?[*:0]const u8 = @ptrCast(std.c.environ);
    return .{ .block = .{ .slice = std.mem.span(raw) } };
}

/// Bounded concurrency gate for socket-heavy categories. `Io.Mutex` and
/// `Io.Condition` futex on shared addresses, so this synchronizes across the
/// workers' separate `Io.Threaded` instances.
const RunSlots = struct {
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    permits: usize,

    fn tryAcquire(self: *RunSlots, io: std.Io) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.permits == 0) return false;
        self.permits -= 1;
        return true;
    }

    fn acquire(self: *RunSlots, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.permits == 0) self.cond.waitUncancelable(io, &self.mutex);
        self.permits -= 1;
        if (self.permits > 0) self.cond.signal(io);
    }

    fn release(self: *RunSlots, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.permits += 1;
        self.cond.signal(io);
    }
};

/// How many `http` examples run at once: a third of the cores, from 1 to 8.
fn httpRunSlots() usize {
    const cores = std.Thread.getCpuCount() catch 4;
    return std.math.clamp(cores / 3, 1, 8);
}

fn isCappedCategory(rel_prefix: []const u8) bool {
    return std.mem.eql(u8, std.fs.path.basename(rel_prefix), "http");
}

var g_test_threaded: ?std.Io.Threaded = null;
fn test_io() std.Io {
    if (g_test_threaded == null) {
        g_test_threaded = std.Io.Threaded.init(std.heap.page_allocator, .{ .environ = currentEnviron() });
    }
    return g_test_threaded.?.io();
}

fn isLowerHex(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f');
}

/// Collapse an address to `0xADDR` so heap/fn addresses don't desync
/// snapshots. An address is `0x` and lowercase-hex digits after a character
/// that is not a letter or a digit, with `@` before it or 8 or more digits:
/// the `0x` of `1080x2400` is not one.
fn normalizeStd(arena: std.mem.Allocator, in: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < in.len) {
        const boundary = i == 0 or !std.ascii.isAlphanumeric(in[i - 1]);
        if (boundary and in[i] == '0' and i + 1 < in.len and in[i + 1] == 'x') {
            var j = i + 2;
            while (j < in.len and isLowerHex(in[j])) j += 1;
            const digits = j - (i + 2);
            const after_at = i > 0 and in[i - 1] == '@';
            if ((after_at and digits > 0) or digits >= 8) {
                try out.appendSlice(arena, "0xADDR");
                i = j;
                continue;
            }
        }
        try out.append(arena, in[i]);
        i += 1;
    }
    return out.items;
}

/// `^attributes #[0-9]+ = \{` — one of normalize_ir's line-drop patterns.
fn isAttributesLine(line: []const u8) bool {
    const pfx = "attributes #";
    if (!std.mem.startsWith(u8, line, pfx)) return false;
    var k: usize = pfx.len;
    const start = k;
    while (k < line.len and line[k] >= '0' and line[k] <= '9') k += 1;
    return k > start and std.mem.startsWith(u8, line[k..], " = {");
}

fn dropIrLine(line: []const u8) bool {
    return std.mem.startsWith(u8, line, "; ModuleID =") or
        std.mem.startsWith(u8, line, "source_filename =") or
        std.mem.startsWith(u8, line, "target datalayout =") or
        std.mem.startsWith(u8, line, "target triple =") or
        std.mem.startsWith(u8, line, "!") or
        isAttributesLine(line);
}

/// Apply `s/%([a-z]+)[0-9]+/%\1N/g` to one line — collapse LLVM's auto-suffixed
/// temporaries (`%tmp17` -> `%tmpN`) so renumbering doesn't desync snapshots.
/// O0 IR carries DWARF; remove `!dbg` attachments here so the code-shape
/// snapshots do not depend on debug metadata numbering or source locations.
fn appendIrSubst(arena: std.mem.Allocator, out: *std.ArrayList(u8), line: []const u8) !void {
    var i: usize = 0;
    while (i < line.len) {
        const dbg_prefix: ?[]const u8 = if (std.mem.startsWith(u8, line[i..], ", !dbg !"))
            ", !dbg !"
        else if (std.mem.startsWith(u8, line[i..], " !dbg !"))
            " !dbg !"
        else
            null;
        if (dbg_prefix) |prefix| {
            var j = i + prefix.len;
            const digits_start = j;
            while (j < line.len and line[j] >= '0' and line[j] <= '9') j += 1;
            if (j > digits_start) {
                i = j;
                continue;
            }
        }
        if (spanNameEnd(line[i..])) |len| {
            try out.appendSlice(arena, "$span$N_N$decl$N");
            i += len;
            continue;
        }
        if (line[i] == '%') {
            const lstart = i + 1;
            var j = lstart;
            while (j < line.len and line[j] >= 'a' and line[j] <= 'z') j += 1;
            const letters_end = j;
            const dstart = j;
            while (j < line.len and line[j] >= '0' and line[j] <= '9') j += 1;
            if (letters_end > lstart and j > dstart) {
                try out.append(arena, '%');
                try out.appendSlice(arena, line[lstart..letters_end]);
                try out.append(arena, 'N');
                i = j;
                continue;
            }
        }
        try out.append(arena, line[i]);
        i += 1;
    }
}

/// The length of the `$span$<n>_<n>$decl$<n>` that starts `s`, or null when
/// none does. The numbers are source offsets and a declaration index of the
/// library, which move with each edit of it.
fn spanNameEnd(s: []const u8) ?usize {
    var k: usize = 0;
    for ([_][]const u8{ "$span$", "_", "$decl$", "" }) |sep| {
        if (k > 0) {
            const start = k;
            while (k < s.len and std.ascii.isDigit(s[k])) k += 1;
            if (k == start) return null;
        }
        if (!std.mem.startsWith(u8, s[k..], sep)) return null;
        k += sep.len;
    }
    return k;
}

/// Normalize `sx ir` output for snapshot diffing: drop volatile module
/// header lines and collapse LLVM's auto-suffixed temporaries.
fn normalizeIr(arena: std.mem.Allocator, in: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, in, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (dropIrLine(line)) continue;
        if (!first) try out.append(arena, '\n');
        first = false;
        try appendIrSubst(arena, &out, line);
    }
    return out.items;
}

/// Match the shell runner's `$(...)` capture, which strips trailing newlines
/// from both expected and actual before comparing.
fn trimNl(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, s, "\n");
}

/// bash `$?` convention: normal exit -> code; signal-terminated -> 128+signal.
fn termCode(term: std.process.Child.Term) u32 {
    return switch (term) {
        .exited => |c| c,
        .signal, .stopped => |s| 128 + @as(u32, @intCast(@intFromEnum(s))),
        .unknown => |u| u,
    };
}

fn deadline(io: std.Io) std.Io.Timeout {
    const dur: std.Io.Clock.Duration = .{
        .raw = std.Io.Duration.fromSeconds(TIMEOUT_SECS),
        .clock = .awake,
    };
    return .{ .deadline = std.Io.Clock.Timestamp.fromNow(io, dur) };
}

fn timeoutNote(err: anyerror) []const u8 {
    return if (err == error.Timeout) std.fmt.comptimePrint(" (>{d}s)", .{TIMEOUT_SECS}) else "";
}

fn nowNs(io: std.Io) std.Io.Timestamp {
    return std.Io.Timestamp.now(io, .awake);
}

fn elapsedNs(from: std.Io.Timestamp, to: std.Io.Timestamp) u64 {
    const ns = from.durationTo(to).nanoseconds;
    return if (ns > 0) @intCast(ns) else 0;
}

fn readOptional(io: std.Io, gpa: std.mem.Allocator, abs_path: []const u8) ?[]u8 {
    return std.Io.Dir.readFileAlloc(.cwd(), io, abs_path, gpa, .limited(MAX_OUTPUT)) catch null;
}

/// True when `rel_path` (a repo-relative `.sx` path like `examples/0213-foo.sx`)
/// matches the `-Dname` filter — a comma-separated list. An entry is a full
/// `.sx` path, a directory that holds the example (`examples/std`), or a glob
/// whose `*` matches any run of characters, `/` included, and whose `?`
/// matches one. Each entry is whitespace-trimmed and a leading `./` is
/// ignored.
fn nameMatchesFilter(filter: []const u8, rel_path: []const u8) bool {
    var it = std.mem.splitScalar(u8, filter, ',');
    while (it.next()) |raw| {
        var entry = std.mem.trim(u8, raw, " \t\r\n");
        if (std.mem.startsWith(u8, entry, "./")) entry = entry[2..];
        if (entry.len == 0) continue;
        if (std.mem.indexOfAny(u8, entry, "*?") != null) {
            if (globMatch(entry, rel_path)) return true;
            continue;
        }
        if (std.mem.eql(u8, entry, rel_path)) return true;
        const dir = std.mem.trimEnd(u8, entry, "/");
        if (dir.len > 0 and rel_path.len > dir.len and std.mem.startsWith(u8, rel_path, dir) and rel_path[dir.len] == '/') return true;
    }
    return false;
}

fn globMatch(pat: []const u8, text: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star: ?struct { pi: usize, ti: usize } = null;
    while (ti < text.len) {
        if (pi < pat.len and (pat[pi] == '?' or pat[pi] == text[ti])) {
            pi += 1;
            ti += 1;
        } else if (pi < pat.len and pat[pi] == '*') {
            star = .{ .pi = pi, .ti = ti };
            pi += 1;
        } else if (star) |*s| {
            s.ti += 1;
            pi = s.pi + 1;
            ti = s.ti;
        } else return false;
    }
    while (pi < pat.len and pat[pi] == '*') pi += 1;
    return pi == pat.len;
}

/// Per-example build/run directives, parsed from an optional `<name>.build`
/// JSON sidecar. Output snapshots
/// (.exit/.stdout/.stderr/.ir) stay separate — they are regenerated data, not
/// config. An unknown key is `error.UnknownField` (std.json default
/// `ignore_unknown_fields = false`), surfaced as a loud test failure — never a
/// silent ignore. Future directives (`link`, `cwd`) are just new
/// optional fields here, no new sidecar file.
const BuildConfig = struct {
    aot: bool = false,
    target: ?[]const u8 = null,
    /// The `--cpu` of every `sx` invocation of the example (`native`, an LLVM
    /// CPU name).
    cpu: ?[]const u8 = null,
    /// The `--opt` of the example's build and run (`0`, `1`, `2`, `3`).
    opt: ?[]const u8 = null,
    /// Bundle smoke-test directive (requires `aot`). After a successful build the
    /// runner asserts each `expect` entry exists under `app` (repo-relative, and
    /// inside `SANDBOX_DIR` — the runner deletes it), then `rm -rf`s the `app`.
    /// macOS-host ONLY (the `.app` + `codesign` are Apple) —
    /// on any other host the example is SKIPPED (the bundler would take a different
    /// per-OS branch / fail codesign). With an iOS simulator `target` the bundle
    /// is built and inspected but never executed (so its exit/stdout/stderr
    /// snapshots are the build's: 0 and empty), GATED on the iPhoneSimulator SDK.
    bundle: ?BundleCheck = null,
    /// Android `.apk` bundle smoke-test directive. Cross-compiles for
    /// aarch64-linux-android (so the APK can't be executed here — build+inspect
    /// only, no exit/stdout/stderr snapshot). GATED on the Android SDK +
    /// a real JDK being available; when either is missing the example SKIPS
    /// cleanly so a plain `zig build test` on a bare host stays green.
    apk: ?ApkCheck = null,
    /// Host-OS gate (Linux CI). When set, the example runs ONLY on a host
    /// whose OS matches; on any other host it SKIPS cleanly (not a failure).
    /// For a one-off example whose runtime is host-OS-specific and that has no
    /// `target` ir-only fallback — e.g. links a libc symbol present only on one
    /// OS. Whole CATEGORIES that are inherently host-specific (e.g. `ffi-objc`,
    /// Apple's Objective-C runtime) are gated by `categoryHostOs` without a
    /// sidecar; this directive is the per-example override. Value is a
    /// `std.Target.Os.Tag` spelling (`macos` / `linux` / `windows`); `darwin`
    /// is accepted as an alias for `macos`.
    host_os: ?[]const u8 = null,
    /// Host-CPU gate: the example runs only on a host whose CPU architecture
    /// matches (`x86_64`, `aarch64`, `arm64` as an alias for `aarch64`). On
    /// any other host it skips.
    host_arch: ?[]const u8 = null,

    /// Compile-only mode: the example asserts exit code + stderr ONLY — no
    /// `.ir` snapshot exists or is compared, and it is never executed. IR text
    /// tracks LLVM's printer, so snapshotting it tests LLVM, not sx.
    ///
    /// With `target`, this is the cross-target flavour ("this compiles or
    /// diagnoses for the target"), and an example whose target matches the
    /// host still runs. Without `target`, the example compiles host-native and
    /// stops there — for programs whose run needs a display, a GPU, or another
    /// host resource the suite cannot assume.
    compile_only: bool = false,

    /// Symbols that must NOT appear in the built binary (requires `aot`).
    ///
    /// This is how "the compiler emits nothing for this" is held to its
    /// promise — a compile-time-only build callback, an injector gated off for
    /// this build. A behavioural test cannot see the difference — the program's
    /// stdout is the same either way — so assert the symbol table directly.
    ///
    /// Matched against `nm` output as a whole symbol name, allowing one leading
    /// underscore (Mach-O prefixes them). Skipped where `nm` is unavailable.
    absent_symbols: ?[]const []const u8 = null,

    /// Symbols that MUST appear in the built binary (requires `aot`), matched
    /// like `absent_symbols`. The other half of the same assertion: an injector
    /// a build opts into leaves a trace the program's stdout cannot show. Name a
    /// symbol the optimizer keeps — an internal helper gets inlined away at the
    /// corpus build's default `--opt`, the libc calls it makes do not.
    expect_symbols: ?[]const []const u8 = null,

    /// Pass `--self-contained` to `sx build` (requires `aot`). Cross-target
    /// self-contained builds link on non-matching hosts without running the
    /// output binary.
    self_contained: bool = false,

    /// The soft `RLIMIT_NOFILE` limit that `sx build` starts under (requires
    /// `aot`). The hard limit stays the runner's.
    soft_open_file_limit: ?u32 = null,

    /// Run this example sequentially after the parallel pool drains. For `"aot"`
    /// examples, compilation, linking, and static checks run in the pool and
    /// only binary execution waits for the serial tail. A JIT example is
    /// compiled into the object cache in the pool, so the tail only runs it.
    serial: bool = false,

    /// Byte strings the normalized `sx ir --opt 0` output must hold, and ones
    /// it must not hold: the code-shape facts an example pins, in place of an
    /// `.ir` snapshot of the whole module. An example with either keeps no
    /// `.ir` snapshot.
    ir_expect: ?[]const []const u8 = null,
    ir_forbid: ?[]const []const u8 = null,

    fn checksIr(cfg: BuildConfig) bool {
        return cfg.ir_expect != null or cfg.ir_forbid != null;
    }
};

const BundleCheck = struct {
    app: []const u8,
    expect: []const []const u8,
    /// Byte strings the bundle's executable must hold: what a build links into
    /// a section of the binary leaves no file in the bundle to `expect`.
    executable_holds: []const []const u8 = &.{},
    /// Byte strings a file of the bundle must hold, the file by its path under
    /// the bundle.
    holds: []const FileHolds = &.{},
};

const FileHolds = struct {
    file: []const u8,
    bytes: []const []const u8,
};

/// The runner builds the APK at `apk_<name>.apk` in its run directory and
/// deletes it, plus the bundler's intermediates beside it, after the check.
const ApkCheck = struct {
    bundle_id: []const u8,
    /// Zip entries asserted present (substring match against `unzip -l` output).
    expect: []const []const u8,
};

/// Does `nm` output name `sym` as a whole symbol? Substring matching would let
/// `build` hit `@buildOptions`, and `main` hit `domain_main` — a false pass is
/// worse than no test here.
fn nmHasSymbol(nm_out: []const u8, sym: []const u8) bool {
    var lines = std.mem.splitScalar(u8, nm_out, '\n');
    while (lines.next()) |line| {
        // `<addr> <type> <name>` — the name is the last field.
        var it = std.mem.tokenizeAny(u8, line, " \t\r");
        var last: ?[]const u8 = null;
        while (it.next()) |tok| last = tok;
        const name = last orelse continue;
        const bare = if (name.len > 0 and name[0] == '_') name[1..] else name;
        if (std.mem.eql(u8, bare, sym)) return true;
    }
    return false;
}

/// Check the built binary's symbol table against `absent_symbols` and
/// `expect_symbols`, both off one `nm`. Returns what is wrong, or null when
/// the table agrees or `nm` is unavailable.
fn symbolFailure(
    a: std.mem.Allocator,
    io: std.Io,
    repo_root: []const u8,
    name: []const u8,
    cfg: BuildConfig,
    bin_path: []const u8,
) !?[]const u8 {
    if (cfg.absent_symbols == null and cfg.expect_symbols == null) return null;
    const nm_res = std.process.run(a, io, .{
        .argv = &.{ "nm", bin_path },
        .cwd = .{ .path = repo_root },
        .timeout = deadline(io),
    }) catch return null;
    if (termCode(nm_res.term) != 0) return null;
    var wrong: std.ArrayList(u8) = .empty;
    for (cfg.absent_symbols orelse &.{}) |sym| {
        if (nmHasSymbol(nm_res.stdout, sym)) {
            try wrong.appendSlice(a, try std.fmt.allocPrint(a, "{s}: '{s}' is in the binary's symbols but must be absent\n", .{ name, sym }));
        }
    }
    for (cfg.expect_symbols orelse &.{}) |sym| {
        if (!nmHasSymbol(nm_res.stdout, sym)) {
            try wrong.appendSlice(a, try std.fmt.allocPrint(a, "{s}: '{s}' is missing from the binary's symbols\n", .{ name, sym }));
        }
    }
    return if (wrong.items.len > 0) trimNl(wrong.items) else null;
}

fn parseBuildConfig(a: std.mem.Allocator, text: []const u8) !BuildConfig {
    return std.json.parseFromSliceLeaky(BuildConfig, a, text, .{});
}

/// Expand the `sx --target` shorthands we care about to a triple whose `arch`
/// (token 0) and OS substring are stable — versions/vendors are irrelevant to
/// host matching. Mirrors the table in `main.zig`; unknown values pass through
/// (already a triple, or LLVM rejects later).
fn expandTargetShorthand(raw: []const u8) []const u8 {
    const eql = std.mem.eql;
    if (eql(u8, raw, "macos") or eql(u8, raw, "macos-arm")) return "aarch64-apple-macos";
    if (eql(u8, raw, "macos-x86")) return "x86_64-apple-macos";
    if (eql(u8, raw, "linux") or eql(u8, raw, "linux-x86")) return "x86_64-linux-gnu";
    if (eql(u8, raw, "linux-arm")) return "aarch64-linux-gnu";
    if (eql(u8, raw, "windows")) return "x86_64-windows-msvc";
    if (eql(u8, raw, "ios") or eql(u8, raw, "ios-arm")) return "aarch64-apple-ios";
    if (eql(u8, raw, "ios-sim") or eql(u8, raw, "ios-sim-arm")) return "aarch64-apple-ios-simulator";
    if (eql(u8, raw, "wasm") or eql(u8, raw, "wasm32") or eql(u8, raw, "emscripten")) return "wasm32-unknown-emscripten";
    return raw;
}

/// `arm64` and `aarch64` name the same ISA; normalize so a `.build` may spell
/// either.
fn normalizeArch(arch: []const u8) []const u8 {
    return if (std.mem.eql(u8, arch, "arm64")) "aarch64" else arch;
}

/// Canonical OS name detected from a triple by substring, mapped to the
/// `std.Target.Os.Tag` spelling used by `@tagName`. Order matters: `ios` is
/// checked before `macos`/`darwin` (Apple triples share the `apple` vendor).
fn tripleOsName(triple: []const u8) ?[]const u8 {
    const has = std.mem.indexOf;
    if (has(u8, triple, "ios") != null) return "ios";
    if (has(u8, triple, "android") != null) return "linux"; // linux-android
    if (has(u8, triple, "macos") != null or has(u8, triple, "darwin") != null) return "macos";
    if (has(u8, triple, "linux") != null) return "linux";
    if (has(u8, triple, "windows") != null) return "windows";
    if (has(u8, triple, "emscripten") != null or has(u8, triple, "wasi") != null) return "emscripten";
    return null;
}

/// True when `value` (a `.build` target shorthand or triple) names the host's
/// arch AND OS — i.e. an example built for it can actually execute here. A
/// mismatch routes the example to ir-only mode.
fn hostMatchesTarget(value: []const u8) bool {
    const triple = expandTargetShorthand(value);
    const dash = std.mem.indexOfScalar(u8, triple, '-') orelse return false;
    const arch = normalizeArch(triple[0..dash]);
    if (!std.mem.eql(u8, arch, @tagName(builtin.cpu.arch))) return false;
    const os = tripleOsName(triple) orelse return false;
    return std.mem.eql(u8, os, @tagName(builtin.os.tag));
}

/// True when the host runs a binary built for `value` through Rosetta: an
/// x86_64 macOS binary on an aarch64 macOS host with Rosetta installed.
fn rosettaRunsTarget(io: std.Io, value: []const u8) bool {
    if (builtin.os.tag != .macos or builtin.cpu.arch != .aarch64) return false;
    const triple = expandTargetShorthand(value);
    const dash = std.mem.indexOfScalar(u8, triple, '-') orelse return false;
    if (!std.mem.eql(u8, normalizeArch(triple[0..dash]), "x86_64")) return false;
    const os = tripleOsName(triple) orelse return false;
    if (!std.mem.eql(u8, os, "macos")) return false;
    std.Io.Dir.access(.cwd(), io, "/Library/Apple/usr/libexec/oah/libRosettaRuntime", .{}) catch return false;
    return true;
}

/// True when `name` (a `host_os` directive / `categoryHostOs` value) names the
/// running host's OS. `darwin` is accepted as an alias for `macos`.
fn hostOsMatches(name: []const u8) bool {
    const want = if (std.mem.eql(u8, name, "darwin")) "macos" else name;
    return std.mem.eql(u8, want, @tagName(builtin.os.tag));
}

/// True when `name` (a `host_arch` directive) names the running host's CPU
/// architecture.
fn hostArchMatches(name: []const u8) bool {
    return std.mem.eql(u8, normalizeArch(name), @tagName(builtin.cpu.arch));
}

/// The host OS a whole CATEGORY folder is pinned to, or null if the category is
/// portable. `ffi-objc` links Apple's Objective-C runtime + Foundation/AppKit,
/// which exist only on macOS — so the entire folder skips off a macOS host
/// (Linux CI), with no per-example `host_os` sidecar needed. Keep this list
/// minimal: prefer the per-example `host_os` directive for one-offs.
fn categoryHostOs(rel_prefix: []const u8) ?[]const u8 {
    const base = std.fs.path.basename(rel_prefix);
    if (std.mem.eql(u8, base, "ffi-objc")) return "macos";
    return null;
}

/// `base` with `--target <t>` and `--cpu <c>` appended for the ones `cfg`
/// sets. Both are global `sx` flags (main.zig), valid after any subcommand.
fn withTargetFlags(a: std.mem.Allocator, base: []const []const u8, cfg: BuildConfig) ![]const []const u8 {
    var v: std.ArrayList([]const u8) = .empty;
    try v.appendSlice(a, base);
    if (cfg.target) |t| try v.appendSlice(a, &.{ "--target", t });
    if (cfg.cpu) |cp| try v.appendSlice(a, &.{ "--cpu", cp });
    if (cfg.opt) |o| try v.appendSlice(a, &.{ "--opt", o });
    return v.items;
}

/// True when an Android SDK directory is discoverable: `$ANDROID_HOME`, then
/// `$ANDROID_SDK_ROOT`, then `~/Library/Android/sdk`. The first whose `dir`
/// exists wins.
fn envVar(key: []const u8) ?[]const u8 {
    return std.process.Environ.getPosix(currentEnviron(), key);
}

fn androidSdkAvailable(a: std.mem.Allocator, io: std.Io) bool {
    const env_keys = [_][]const u8{ "ANDROID_HOME", "ANDROID_SDK_ROOT" };
    for (env_keys) |key| {
        const val = envVar(key) orelse continue;
        if (val.len == 0) continue;
        if (std.Io.Dir.access(.cwd(), io, val, .{})) |_| return true else |_| {}
    }
    // Fall back to the default macOS install location under $HOME.
    const home = envVar("HOME") orelse return false;
    if (home.len == 0) return false;
    const path = std.fs.path.join(a, &.{ home, "Library/Android/sdk" }) catch return false;
    if (std.Io.Dir.access(.cwd(), io, path, .{})) |_| return true else |_| {}
    return false;
}

/// True when a real JDK `javac` is on PATH. The macOS `/usr/bin/javac` stub
/// returns non-zero ("Unable to locate a Java Runtime") when no JDK is
/// installed, so we require `javac -version` to exit 0.
fn jdkAvailable(a: std.mem.Allocator, io: std.Io) bool {
    const res = std.process.run(a, io, .{
        .argv = &.{ "javac", "-version" },
        .timeout = deadline(io),
    }) catch return false;
    return termCode(res.term) == 0;
}

/// True when `value` (a `.build` target shorthand or triple) names the iOS
/// simulator.
fn isIosSimulatorTarget(value: []const u8) bool {
    const triple = expandTargetShorthand(value);
    return std.mem.indexOf(u8, triple, "ios") != null and std.mem.indexOf(u8, triple, "simulator") != null;
}

/// True when Xcode's iPhoneSimulator SDK is installed, which an iOS simulator
/// build links against.
fn iosSimulatorSdkAvailable(a: std.mem.Allocator, io: std.Io) bool {
    const res = std.process.run(a, io, .{
        .argv = &.{ "xcrun", "--sdk", "iphonesimulator", "--show-sdk-path" },
        .timeout = deadline(io),
    }) catch return false;
    return termCode(res.term) == 0;
}

/// Check a built bundle against its directive, then `rm -rf` it. `exe_rel` is
/// the executable's path under the bundle. Returns what the bundle lacks, or
/// null when it holds everything.
fn bundleFailure(
    a: std.mem.Allocator,
    io: std.Io,
    repo_root: []const u8,
    name: []const u8,
    bc: BundleCheck,
    app_path: SandboxPath,
    exe_rel: []const u8,
) !?[]const u8 {
    defer app_path.remove(a, io, repo_root);
    const app_abs = try app_path.abs(a, repo_root);
    var missing: std.ArrayList(u8) = .empty;
    for (bc.expect) |entry| {
        const entry_abs = try std.fs.path.join(a, &.{ app_abs, entry });
        std.Io.Dir.access(.cwd(), io, entry_abs, .{}) catch {
            try missing.appendSlice(a, try std.fmt.allocPrint(a, "{s}: bundle missing '{s}' under {s}\n", .{ name, entry, bc.app }));
        };
    }
    if (bc.executable_holds.len > 0) {
        const exe_abs = try std.fs.path.join(a, &.{ app_abs, exe_rel });
        if (readOptional(io, a, exe_abs)) |exe| {
            for (bc.executable_holds) |bytes| {
                if (std.mem.indexOf(u8, exe, bytes) == null) {
                    try missing.appendSlice(a, try std.fmt.allocPrint(a, "{s}: bundle executable '{s}' does not hold '{s}'\n", .{ name, exe_rel, bytes }));
                }
            }
        } else {
            try missing.appendSlice(a, try std.fmt.allocPrint(a, "{s}: bundle executable '{s}' is unreadable under {s}\n", .{ name, exe_rel, bc.app }));
        }
    }
    for (bc.holds) |held| {
        const file_abs = try std.fs.path.join(a, &.{ app_abs, held.file });
        if (readOptional(io, a, file_abs)) |text| {
            for (held.bytes) |bytes| {
                if (std.mem.indexOf(u8, text, bytes) == null) {
                    try missing.appendSlice(a, try std.fmt.allocPrint(a, "{s}: bundle file '{s}' does not hold '{s}'\n", .{ name, held.file, bytes }));
                }
            }
        } else {
            try missing.appendSlice(a, try std.fmt.allocPrint(a, "{s}: bundle file '{s}' is unreadable under {s}\n", .{ name, held.file, bc.app }));
        }
    }
    return if (missing.items.len > 0) trimNl(missing.items) else null;
}

/// Remove the APK, the staged `.so`, and the bundler's intermediates
/// (`<apk>.stage` and `<apk>.assets` dirs, `<apk>.unaligned`/`.aligned`) so a
/// smoke test leaves no litter.
fn cleanupApk(a: std.mem.Allocator, io: std.Io, repo_root: []const u8, out_path: SandboxPath, so_path: SandboxPath) void {
    const targets = [_]SandboxPath{
        out_path,
        so_path,
        out_path.suffixed(a, ".stage") catch return,
        out_path.suffixed(a, ".assets") catch return,
        out_path.suffixed(a, ".unaligned") catch return,
        out_path.suffixed(a, ".aligned") catch return,
        out_path.suffixed(a, ".idsig") catch return, // apksigner sidecar
    };
    for (targets) |t| t.remove(a, io, repo_root);
}

/// One runnable corpus entry, fully resolved at collection time. All strings
/// live in the sweep-wide arena, so worker threads only read them.
const Item = struct {
    source_dir: []const u8, // abs dir holding `<name>.sx`
    rel_prefix: []const u8, // repo-relative dir (e.g. `examples/http`)
    exp_dir: []const u8, // abs `<source_dir>/expected`
    name: []const u8,
    /// Selected by `-Dname`: only a named example records its first snapshots.
    named: bool,
    cfg: BuildConfig,
    /// Set when the `.build` sidecar failed to parse — reported as a failure
    /// by the worker (the item still occupies its slot for determinism).
    cfg_error: ?[]const u8,
};

const Mode = enum { verify, update };

/// A worker's entire report for one item. Every string is allocated from the
/// thread-safe results allocator and owned by the sweep. Slots are written by
/// exactly one worker and read only after the pool joins.
const Outcome = struct {
    ran: bool = false,
    failure: ?[]const u8 = null,
    skip_note: ?[]const u8 = null,
    updated: bool = false,
    /// A snapshot differs from the output: `-Dupdate-goldens` can record it.
    mismatch: bool = false,
    /// Whole-item wall clock (all subprocesses for this example).
    total_ns: u64 = 0,
    /// The program's run phase: the `jit` stage for JIT examples, the exec
    /// subprocess wall for AOT. Null when there is no run phase (ir-only,
    /// compile-negative, apk) or the split was unavailable (crash before the
    /// timing table).
    run_ns: ?u64 = null,
};

/// `sx run` stderr split: everything before the `--time` stage table (the
/// program's real stderr, snapshot-compared) and the parsed `jit` stage
/// duration from the table itself. The table is a suffix — `printAll` runs
/// after the JIT'd main returns — so splitting at the LAST marker keeps any
/// program-printed lookalike in the body. No table (compile error, crash)
/// → body = whole stderr, jit_ns = null. A `jit-fail` stage names a run whose
/// JIT failed and that `sx run` fell back to an AOT build.
const TimedStderr = struct { body: []const u8, jit_ns: ?u64, jit_failed: bool };

fn splitTimedStderr(raw: []const u8) TimedStderr {
    const marker = "\n--- timing ---\n";
    const idx = std.mem.lastIndexOf(u8, raw, marker) orelse
        return .{ .body = raw, .jit_ns = null, .jit_failed = false };
    const table = raw[idx + marker.len ..];
    var jit_ns: ?u64 = null;
    var jit_failed = false;
    var lines = std.mem.splitScalar(u8, table, '\n');
    while (lines.next()) |line| {
        var it = std.mem.tokenizeAny(u8, line, " \t");
        const stage = it.next() orelse continue;
        const val = it.next() orelse continue;
        const unit = it.next() orelse continue;
        if (!std.mem.eql(u8, unit, "ms")) continue;
        if (std.mem.eql(u8, stage, "jit-fail")) jit_failed = true;
        if (std.mem.eql(u8, stage, "jit")) {
            const ms = std.fmt.parseFloat(f64, val) catch continue;
            jit_ns = @intFromFloat(@max(ms, 0.0) * 1_000_000.0);
        }
    }
    return .{ .body = raw[0..idx], .jit_ns = jit_ns, .jit_failed = jit_failed };
}

/// Collect one category's examples into `items`: every `<name>.sx` directly in
/// the category directory is an example, and the modules examples import live
/// in its subdirectories. Strings are duped into `arena` (sweep lifetime). The
/// `.build` sidecar is parsed here — cheap, and it lets the sweep partition
/// serial items before the pool starts.
fn collectCategory(
    arena: std.mem.Allocator,
    io: std.Io,
    source_dir: []const u8,
    rel_prefix: []const u8,
    filter: []const u8,
    items: *std.ArrayList(Item),
) !void {
    const exp_dir = try std.fs.path.join(arena, &.{ source_dir, "expected" });
    var dir = std.Io.Dir.openDirAbsolute(io, source_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) continue; // accept .file and .unknown d_type
        if (!std.mem.endsWith(u8, entry.name, ".sx")) continue;
        const name = try arena.dupe(u8, entry.name[0 .. entry.name.len - ".sx".len]);

        // A non-matching example is dropped silently — not counted as ran or
        // skipped.
        if (filter.len > 0) {
            const this_rel = try std.fmt.allocPrint(arena, "{s}/{s}.sx", .{ rel_prefix, name });
            if (!nameMatchesFilter(filter, this_rel)) continue;
        }

        var cfg: BuildConfig = .{};
        var cfg_error: ?[]const u8 = null;
        const build_path = try std.fmt.allocPrint(arena, "{s}/{s}.build", .{ exp_dir, name });
        if (readOptional(io, arena, build_path)) |raw| {
            cfg = parseBuildConfig(arena, raw) catch |err| blk: {
                cfg_error = @errorName(err);
                break :blk .{};
            };
        }

        try items.append(arena, .{
            .source_dir = source_dir,
            .rel_prefix = rel_prefix,
            .exp_dir = exp_dir,
            .name = name,
            .named = filter.len > 0,
            .cfg = cfg,
            .cfg_error = cfg_error,
        });
    }
}

/// Discover every runnable item under a corpus root's `<root>/<cat>/`
/// directories (see `collectCategory`). Category directories are visited in
/// sorted order so item order (and therefore all reporting) is stable across
/// filesystems.
fn collectRoot(
    arena: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    filter: []const u8,
    items: *std.ArrayList(Item),
) !void {
    const root_base = std.fs.path.basename(root_dir);

    var root = std.Io.Dir.openDirAbsolute(io, root_dir, .{ .iterate = true }) catch return;
    defer root.close(io);
    var child_names: std.ArrayList([]const u8) = .empty;
    var rit = root.iterate();
    while (try rit.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (std.mem.eql(u8, entry.name, "expected")) continue;
        try child_names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, child_names.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    for (child_names.items) |child| {
        const child_dir = try std.fs.path.join(arena, &.{ root_dir, child });
        const rel_prefix = try std.fmt.allocPrint(arena, "{s}/{s}", .{ root_base, child });
        try collectCategory(arena, io, child_dir, rel_prefix, filter, items);
    }
}

const BuiltAot = struct {
    bin_path: []const u8,
    act_ir: ?[]const u8,

    fn deinit(self: BuiltAot, gpa: std.mem.Allocator) void {
        gpa.free(self.bin_path);
        if (self.act_ir) |ir| gpa.free(ir);
    }
};

const AotBuild = union(enum) {
    done,
    ready: BuiltAot,
};

const ExpectedSnapshots = struct {
    exit_raw: ?[]const u8,
    out_raw: ?[]const u8,
    err_raw: ?[]const u8,
    ir_raw: ?[]const u8,
};

const ActualOutput = struct {
    exit: u32,
    stdout: []const u8,
    stderr: []const u8,
    ir: ?[]const u8 = null,
};

fn readExpectedSnapshots(a: std.mem.Allocator, io: std.Io, exp_dir: []const u8, name: []const u8) !ExpectedSnapshots {
    return .{
        .exit_raw = readOptional(io, a, try std.fmt.allocPrint(a, "{s}/{s}.exit", .{ exp_dir, name })),
        .out_raw = readOptional(io, a, try std.fmt.allocPrint(a, "{s}/{s}.stdout", .{ exp_dir, name })),
        .err_raw = readOptional(io, a, try std.fmt.allocPrint(a, "{s}/{s}.stderr", .{ exp_dir, name })),
        .ir_raw = readOptional(io, a, try std.fmt.allocPrint(a, "{s}/{s}.ir", .{ exp_dir, name })),
    };
}

/// A `sx --batch` worker of one pool thread. The `sx ir` checks and the
/// compile phase of the `diagnostics` examples run in it: each job runs in a
/// forked child of a worker that loaded LLVM and Clang and parsed the stdlib
/// once. Programs still run in a process of their own.
const BatchWorker = struct {
    child: ?std.process.Child = null,
    reader: std.Io.File.Reader = undefined,
    reader_buf: [64 * 1024]u8 = undefined,

    /// Runs `args` (the arguments after `sx`) in the worker. A job that the
    /// worker ended with SIGALRM ran past its deadline: `error.Timeout`. A
    /// worker that stops answering is ended, and the next job starts another.
    /// Windows has no `sx --batch`: there each job runs in a process of its own.
    fn run(self: *BatchWorker, a: std.mem.Allocator, io: std.Io, repo_root: []const u8, args: []const []const u8) !std.process.RunResult {
        if (builtin.os.tag == .windows) {
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.append(a, corpus_paths.sx_exe);
            try argv.appendSlice(a, args);
            return std.process.run(a, io, .{ .argv = argv.items, .cwd = .{ .path = repo_root }, .timeout = deadline(io) });
        }
        if (self.child == null) {
            self.child = try std.process.spawn(io, .{
                .argv = &.{ corpus_paths.sx_exe, "--batch" },
                .cwd = .{ .path = repo_root },
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .inherit,
            });
            self.reader = self.child.?.stdout.?.readerStreaming(io, &self.reader_buf);
        }
        errdefer self.kill(io);
        var record: std.ArrayList(u8) = .empty;
        try record.print(a, "{d}\x00", .{args.len});
        for (args) |arg| {
            try record.appendSlice(a, arg);
            try record.append(a, 0);
        }
        try self.child.?.stdin.?.writeStreamingAll(io, record.items);
        const r = &self.reader.interface;
        var fields = std.mem.tokenizeScalar(u8, try r.takeSentinel('\n'), ' ');
        const kind = fields.next() orelse return error.BatchProtocol;
        const value = try std.fmt.parseInt(u32, fields.next() orelse return error.BatchProtocol, 10);
        const out_len = try std.fmt.parseInt(usize, fields.next() orelse return error.BatchProtocol, 10);
        const err_len = try std.fmt.parseInt(usize, fields.next() orelse return error.BatchProtocol, 10);
        const term: std.process.Child.Term = if (std.mem.eql(u8, kind, "exit"))
            .{ .exited = @intCast(value) }
        else if (std.mem.eql(u8, kind, "signal"))
            .{ .signal = @enumFromInt(value) }
        else
            return error.BatchProtocol;
        const stdout = try r.readAlloc(a, out_len);
        const stderr = try r.readAlloc(a, err_len);
        if (term == .signal and term.signal == .ALRM) return error.Timeout;
        return .{ .term = term, .stdout = stdout, .stderr = stderr };
    }

    fn stop(self: *BatchWorker, io: std.Io) void {
        var child = self.child orelse return;
        self.child = null;
        if (child.stdin) |stdin| stdin.close(io);
        child.stdin = null;
        _ = child.wait(io) catch {};
    }

    /// Ends a worker whose answer is not read to its end: it can wait to
    /// write the rest of the answer, or still run the job.
    fn kill(self: *BatchWorker, io: std.Io) void {
        var child = self.child orelse return;
        self.child = null;
        child.kill(io);
    }
};

/// The `diagnostics` examples compile in a batch worker first: one whose
/// compile fails is checked from that compile alone.
fn compilesInBatch(rel_prefix: []const u8) bool {
    return std.mem.eql(u8, std.fs.path.basename(rel_prefix), "diagnostics");
}

fn captureIr(
    results_gpa: std.mem.Allocator,
    a: std.mem.Allocator,
    io: std.Io,
    repo_root: []const u8,
    rel_path: []const u8,
    item: *const Item,
    out: *Outcome,
    batch: *BatchWorker,
) !?[]const u8 {
    const ir_argv = try withTargetFlags(a, &.{ corpus_paths.sx_exe, "ir", rel_path, "--opt", "0" }, item.cfg);
    const ir_res = batch.run(a, io, repo_root, ir_argv[1..]) catch |err| {
        out.failure = try std.fmt.allocPrint(results_gpa, "{s}: `sx ir` {s}", .{ item.name, @errorName(err) });
        return null;
    };
    const merged = try std.fmt.allocPrint(a, "{s}{s}", .{ ir_res.stdout, ir_res.stderr });
    return trimNl(try normalizeIr(a, merged));
}

fn checkSnapshots(
    results_gpa: std.mem.Allocator,
    a: std.mem.Allocator,
    io: std.Io,
    mode: Mode,
    item: *const Item,
    no_exec: bool,
    exp: ExpectedSnapshots,
    act: ActualOutput,
    out: *Outcome,
) !void {
    const name = item.name;
    const exp_dir = item.exp_dir;
    const exit_text: ?[]const u8 = if (exp.exit_raw) |raw| std.mem.trim(u8, raw, " \t\r\n") else null;
    const exp_exit: ?u32 = if (exit_text) |t| std.fmt.parseInt(u32, t, 10) catch null else null;
    const exp_out = trimNl(try normalizeStd(a, exp.out_raw orelse ""));
    const exp_err = trimNl(try normalizeStd(a, exp.err_raw orelse ""));
    const exp_ir: ?[]const u8 = if (exp.ir_raw) |raw| trimNl(try normalizeIr(a, raw)) else null;
    const out_differs = !no_exec and !std.mem.eql(u8, act.stdout, exp_out);
    const err_differs = !std.mem.eql(u8, act.stderr, exp_err);
    const ir_differs = if (exp_ir) |e| !std.mem.eql(u8, act.ir.?, e) else false;

    var ir_wrong: std.ArrayList(u8) = .empty;
    if (item.cfg.checksIr()) {
        for (item.cfg.ir_expect orelse &.{}) |want| {
            if (std.mem.indexOf(u8, act.ir.?, want) == null)
                try ir_wrong.appendSlice(a, try std.fmt.allocPrint(a, "  IR: lacks '{s}'\n", .{want}));
        }
        for (item.cfg.ir_forbid orelse &.{}) |bad| {
            if (std.mem.indexOf(u8, act.ir.?, bad) != null)
                try ir_wrong.appendSlice(a, try std.fmt.allocPrint(a, "  IR: holds '{s}', which `ir_forbid` excludes\n", .{bad}));
        }
    }
    if (ir_wrong.items.len > 0 and mode == .update) {
        out.failure = try std.fmt.allocPrint(results_gpa, "{s}:\n{s}", .{ name, trimNl(ir_wrong.items) });
        return;
    }

    if (mode == .update) {
        const preserve_runtime_exit = no_exec and exp_err.len == 0 and act.stderr.len == 0 and act.exit == 0 and exp_exit != null;
        const write_exit = !preserve_runtime_exit and exp_exit != act.exit;
        const write_out = out_differs or (!no_exec and exp.out_raw == null);
        const write_err = err_differs or exp.err_raw == null;
        out.updated = write_exit or write_out or write_err or ir_differs;
        if (!out.updated) return;
        try std.Io.Dir.createDirPath(.cwd(), io, exp_dir);
        if (write_exit) try writeGolden(io, a, exp_dir, name, "exit", try std.fmt.allocPrint(a, "{d}", .{act.exit}));
        if (write_out) try writeGolden(io, a, exp_dir, name, "stdout", act.stdout);
        if (write_err) try writeGolden(io, a, exp_dir, name, "stderr", act.stderr);
        if (ir_differs) try writeGolden(io, a, exp_dir, name, "ir", act.ir.?);
        return;
    }

    const recorded_exit = exp_exit orelse {
        out.failure = try std.fmt.allocPrint(results_gpa, "{s}: unparseable expected exit '{s}'", .{ name, exit_text.? });
        return;
    };
    const want_exit = expectedExit(no_exec, recorded_exit, exp_err);

    var diag: std.ArrayList(u8) = .empty;
    if (act.exit != want_exit)
        try diag.appendSlice(a, try std.fmt.allocPrint(a, "  exit: expected={d} actual={d}\n", .{ want_exit, act.exit }));
    if (out_differs)
        try appendDiff(a, &diag, "stdout", exp_out, act.stdout);
    if (err_differs)
        try appendDiff(a, &diag, "stderr", exp_err, act.stderr);
    if (ir_differs)
        try appendDiff(a, &diag, "IR", exp_ir.?, act.ir.?);
    out.mismatch = diag.items.len > 0;
    try diag.appendSlice(a, ir_wrong.items);

    if (diag.items.len > 0)
        out.failure = try std.fmt.allocPrint(results_gpa, "{s}:\n{s}", .{ name, trimNl(diag.items) });
}

/// Run one corpus item and fill its outcome slot. When `deferred_aot` is
/// non-null, a host-executing AOT build stores its linked binary and captured
/// IR there and leaves binary execution and snapshot checking to `execAotPhase`.
fn runOne(
    results_gpa: std.mem.Allocator,
    io: std.Io,
    repo_root: []const u8,
    mode: Mode,
    item: *const Item,
    out: *Outcome,
    deferred_aot: ?*AotBuild,
    batch: *BatchWorker,
) !void {
    var work_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer work_state.deinit();
    const a = work_state.allocator();

    const name = item.name;
    const exp_dir = item.exp_dir;
    const started = nowNs(io);
    defer out.total_ns = elapsedNs(started, nowNs(io));

    out.ran = true;

    if (item.cfg_error) |err_name| {
        out.failure = try std.fmt.allocPrint(results_gpa, "{s}: invalid .build config ({s})", .{ name, err_name });
        return;
    }
    const cfg = item.cfg;

    // Refuse a sidecar whose declared output leaves the sandbox BEFORE the
    // build runs: the runner deletes what it declares, and outside `.sx-tmp/`
    // that is someone else's data.
    const outputs = declaredOutputs(cfg);
    if (outputs.escaped) |bad| {
        out.failure = try std.fmt.allocPrint(results_gpa, "{s}: {s}/expected/{s}.build declares the output '{s}' outside {s}/ — the runner deletes its outputs, so they must stay in the sandbox", .{ name, item.rel_prefix, name, bad, SANDBOX_DIR });
        return;
    }

    const rel_path = try std.fmt.allocPrint(a, "{s}/{s}.sx", .{ item.rel_prefix, name });
    const exp = try readExpectedSnapshots(a, io, exp_dir, name);
    if (cfg.checksIr() and exp.ir_raw != null) {
        out.failure = try std.fmt.allocPrint(results_gpa, "{s}: an example with `ir_expect` or `ir_forbid` must not keep an .ir snapshot (delete expected/{s}.ir)", .{ name, name });
        return;
    }
    if (exp.exit_raw == null and (mode == .verify or !item.named)) {
        out.failure = try std.fmt.allocPrint(results_gpa, "{s}: {s} has no snapshots — record them with `zig build test -Dupdate-goldens -Dname={s}` or delete it; a module an example imports lives in a subdirectory", .{ name, rel_path, rel_path });
        return;
    }

    // A bundle smoke test (`.app`/codesign) only makes sense on a macOS host —
    // skip it elsewhere (the bundler branches per-OS / codesign is Apple-only).
    if (cfg.bundle != null and builtin.target.os.tag != .macos) {
        out.ran = false;
        out.skip_note = try std.fmt.allocPrint(results_gpa, "skip {s} (bundle smoke test — macOS host only)", .{name});
        return;
    }
    // An Android `.apk` smoke test needs the Android SDK AND a real JDK.
    // Missing either → skip (so a bare-host `zig build test` stays green).
    if (cfg.apk != null and !(androidSdkAvailable(a, io) and jdkAvailable(a, io))) {
        out.ran = false;
        out.skip_note = try std.fmt.allocPrint(results_gpa, "skip {s} (no Android SDK/JDK)", .{name});
        return;
    }
    // Host-OS gate: the per-example `host_os` directive, else the
    // example's category gate (`ffi-objc` → macOS). On a non-matching host
    // the example SKIPS cleanly so the corpus stays green off that host
    // (e.g. Objective-C examples on a Linux CI runner).
    if (cfg.host_os orelse categoryHostOs(item.rel_prefix)) |want_os| {
        if (!hostOsMatches(want_os)) {
            out.ran = false;
            out.skip_note = try std.fmt.allocPrint(results_gpa, "skip {s} ({s}-host only)", .{ name, want_os });
            return;
        }
    }
    if (cfg.host_arch) |want_arch| {
        if (!hostArchMatches(want_arch)) {
            out.ran = false;
            out.skip_note = try std.fmt.allocPrint(results_gpa, "skip {s} ({s}-host only)", .{ name, want_arch });
            return;
        }
    }
    const is_aot = cfg.aot;
    if (cfg.self_contained and !is_aot) {
        out.failure = try std.fmt.allocPrint(results_gpa, "{s}: `self_contained` requires `aot`", .{name});
        return;
    }
    if (cfg.soft_open_file_limit != null and !is_aot) {
        out.failure = try std.fmt.allocPrint(results_gpa, "{s}: `soft_open_file_limit` requires `aot`", .{name});
        return;
    }

    // An iOS simulator bundle cannot execute here, but it builds here: the AOT
    // arm below builds and inspects it without running it.
    const simulator_bundle = cfg.bundle != null and cfg.target != null and isIosSimulatorTarget(cfg.target.?);
    if (simulator_bundle and !iosSimulatorSdkAvailable(a, io)) {
        out.ran = false;
        out.skip_note = try std.fmt.allocPrint(results_gpa, "skip {s} (no iPhoneSimulator SDK)", .{name});
        return;
    }

    // An example pinned to a non-host target cannot execute here; it routes
    // to ir-only mode (verify via `sx ir` only — see the first arm below).
    // An `aot` example for x86_64 macOS runs under Rosetta on an aarch64 Mac.
    // A `self_contained` AOT example still links on non-matching hosts without
    // executing. Without a `target`, `compile_only` routes to ir-only because
    // running it needs host resources the suite cannot assume.
    const target_runs_here = if (cfg.target) |t|
        (hostMatchesTarget(t) or (is_aot and rosettaRunsTarget(io, t)))
    else
        !cfg.compile_only;
    const cross_self_contained = cfg.self_contained and is_aot and !target_runs_here;
    const ir_only = !simulator_bundle and !cross_self_contained and !target_runs_here;

    // Android `.apk` smoke test: self-contained build+inspect branch. We
    // cross-compile for aarch64-linux-android (can't run on the host), so
    // there is NO exit/stdout/stderr/ir snapshot — this branch asserts the
    // produced APK's zip entries and then returns, never falling through
    // to the stream snapshot comparison below.
    if (cfg.apk) |ac| {
        const out_path = try SandboxPath.own(a, "apk_{s}.apk", .{name});
        const out_abs = try out_path.abs(a, repo_root);
        // Android requires the shared-lib basename to start with `lib`.
        const so_path = try SandboxPath.own(a, "libsxapk_{s}.so", .{name});
        const so_abs = try so_path.abs(a, repo_root);
        const build_res = std.process.run(a, io, .{
            .argv = &.{
                corpus_paths.sx_exe, "build",
                "--target",          "android",
                "--apk",             out_abs,
                "--bundle-id",       ac.bundle_id,
                "-o",                so_abs,
                rel_path,
            },
            .cwd = .{ .path = repo_root },
            .timeout = deadline(io),
        }) catch |err| {
            out.failure = try std.fmt.allocPrint(results_gpa, "{s}: `sx build --target android` {s}{s}", .{
                name, @errorName(err), timeoutNote(err),
            });
            return;
        };
        if (termCode(build_res.term) != 0) {
            out.failure = try std.fmt.allocPrint(results_gpa, "{s}: apk build failed (exit {d})\n{s}", .{
                name, termCode(build_res.term), trimNl(build_res.stderr),
            });
            cleanupApk(a, io, repo_root, out_path, so_path);
            return;
        }
        // Inspect the APK's zip entries via `unzip -l`; each `expect` entry
        // must appear as a substring of the listing.
        const list_res = std.process.run(a, io, .{
            .argv = &.{ "unzip", "-l", out_abs },
            .cwd = .{ .path = repo_root },
            .timeout = deadline(io),
        }) catch |err| {
            out.failure = try std.fmt.allocPrint(results_gpa, "{s}: `unzip -l` {s}", .{ name, @errorName(err) });
            cleanupApk(a, io, repo_root, out_path, so_path);
            return;
        };
        if (termCode(list_res.term) != 0) {
            out.failure = try std.fmt.allocPrint(results_gpa, "{s}: `unzip -l` failed (exit {d}) — apk not produced?\n{s}", .{
                name, termCode(list_res.term), trimNl(list_res.stderr),
            });
            cleanupApk(a, io, repo_root, out_path, so_path);
            return;
        }
        var missing: std.ArrayList(u8) = .empty;
        for (ac.expect) |entry| {
            if (std.mem.indexOf(u8, list_res.stdout, entry) == null) {
                try missing.appendSlice(a, try std.fmt.allocPrint(a, "{s}: apk missing entry '{s}' in {s}\n", .{ name, entry, out_path.rel }));
            }
        }
        if (missing.items.len > 0)
            out.failure = try results_gpa.dupe(u8, trimNl(missing.items));
        cleanupApk(a, io, repo_root, out_path, so_path);
        return;
    }

    var act_exit: u32 = undefined;
    var act_out: []const u8 = undefined;
    var act_err: []const u8 = undefined;
    var act_ir: ?[]const u8 = null;

    if (ir_only) {
        // Cannot run here. Verify via `sx ir` — exit code and diagnostics
        // (stderr), plus the IR snapshot (stdout) UNLESS the example opted
        // into `compile_only`, whose whole assertion is "compiles/diagnoses"
        // with no IR text pinned (IR snapshots test LLVM's printer, not sx).
        // A non-compile_only example still REQUIRES its .ir snapshot: its
        // absence is a loud failure, never a silent pass.
        if (exp.ir_raw == null and !cfg.compile_only and !cfg.checksIr()) {
            out.failure = try std.fmt.allocPrint(results_gpa, "{s}: cross-target example (target={s}) needs an .ir snapshot, `ir_expect` or `ir_forbid` for ir-only mode (or `compile_only`)", .{ name, cfg.target.? });
            return;
        }
        if (exp.ir_raw != null and cfg.compile_only) {
            out.failure = try std.fmt.allocPrint(results_gpa, "{s}: `compile_only` example must not keep an .ir snapshot (delete expected/{s}.ir)", .{ name, name });
            return;
        }
        const ir_argv = try withTargetFlags(a, &.{ corpus_paths.sx_exe, "ir", rel_path, "--opt", "0" }, cfg);
        const ir_res = batch.run(a, io, repo_root, ir_argv[1..]) catch |err| {
            out.failure = try std.fmt.allocPrint(results_gpa, "{s}: `sx ir` {s}{s}", .{ name, @errorName(err), timeoutNote(err) });
            return;
        };
        act_exit = termCode(ir_res.term);
        act_out = ""; // stdout carries IR (asserted via .ir when pinned), not a separate stream
        act_err = trimNl(try normalizeStd(a, ir_res.stderr));
        act_ir = if (cfg.compile_only) null else trimNl(try normalizeIr(a, ir_res.stdout));
    } else if (is_aot) {
        // Build a native executable, then run it. The build's own stderr
        // ("compiled: <path>") is intentionally discarded — only the built
        // program's streams are snapshotted. A build failure (e.g. an
        // unresolved exported symbol) surfaces as a non-zero exit with the
        // linker error on stderr.
        const bin_path = try (try SandboxPath.own(a, "aot_{s}", .{name})).abs(a, repo_root);
        var build_argv: std.ArrayList([]const u8) = .empty;
        if (cfg.soft_open_file_limit) |limit| {
            const script = try std.fmt.allocPrint(a, "ulimit -S -n {d} && exec \"$@\"", .{limit});
            try build_argv.appendSlice(a, &.{ "/bin/sh", "-c", script, "sh" });
        }
        try build_argv.appendSlice(a, try withTargetFlags(a, &.{ corpus_paths.sx_exe, "build", rel_path, "-o", bin_path }, cfg));
        if (cfg.self_contained) try build_argv.append(a, "--self-contained");
        const build_res = std.process.run(a, io, .{
            .argv = build_argv.items,
            .cwd = .{ .path = repo_root },
            .timeout = deadline(io),
        }) catch |err| {
            out.failure = try std.fmt.allocPrint(results_gpa, "{s}: `sx build` {s}{s}", .{
                name, @errorName(err), timeoutNote(err),
            });
            return;
        };
        if (termCode(build_res.term) != 0) {
            act_exit = termCode(build_res.term);
            act_out = "";
            act_err = trimNl(try normalizeStd(a, build_res.stderr));
        } else if (simulator_bundle) {
            act_exit = 0;
            act_out = "";
            act_err = "";
            if (try bundleFailure(a, io, repo_root, name, cfg.bundle.?, outputs.bundle_app.?, std.fs.path.basename(bin_path))) |lacks| {
                out.failure = try results_gpa.dupe(u8, lacks);
                return;
            }
            if (try symbolFailure(a, io, repo_root, name, cfg, bin_path)) |wrong| {
                out.failure = try results_gpa.dupe(u8, wrong);
                return;
            }
        } else if (cross_self_contained) {
            act_exit = 0;
            act_out = "";
            act_err = "";
            if (try symbolFailure(a, io, repo_root, name, cfg, bin_path)) |wrong| {
                out.failure = try results_gpa.dupe(u8, wrong);
                return;
            }
        } else {
            if (cfg.bundle) |bc| {
                const exe_rel = try std.fs.path.join(a, &.{ "Contents/MacOS", std.fs.path.basename(bin_path) });
                if (try bundleFailure(a, io, repo_root, name, bc, outputs.bundle_app.?, exe_rel)) |lacks| {
                    out.failure = try results_gpa.dupe(u8, lacks);
                    return;
                }
            }
            if (try symbolFailure(a, io, repo_root, name, cfg, bin_path)) |wrong| {
                out.failure = try results_gpa.dupe(u8, wrong);
                return;
            }
            if (deferred_aot) |slot| {
                const act_ir_copy: ?[]const u8 = if (exp.ir_raw != null or cfg.checksIr()) blk: {
                    const ir = try captureIr(results_gpa, a, io, repo_root, rel_path, item, out, batch) orelse return;
                    break :blk try results_gpa.dupe(u8, ir);
                } else null;
                errdefer if (act_ir_copy) |ir| results_gpa.free(ir);
                const bin_copy = try results_gpa.dupe(u8, bin_path);
                slot.* = .{ .ready = .{ .bin_path = bin_copy, .act_ir = act_ir_copy } };
                return;
            }

            const exec_started = nowNs(io);
            const exec_res = std.process.run(a, io, .{
                .argv = &.{bin_path},
                .cwd = .{ .path = repo_root },
                .timeout = deadline(io),
            }) catch |err| {
                out.failure = try std.fmt.allocPrint(results_gpa, "{s}: exec AOT binary {s}{s}", .{
                    name, @errorName(err), timeoutNote(err),
                });
                return;
            };
            out.run_ns = elapsedNs(exec_started, nowNs(io));
            act_exit = termCode(exec_res.term);
            act_out = trimNl(try normalizeStd(a, exec_res.stdout));
            act_err = trimNl(try normalizeStd(a, exec_res.stderr));
        }
    } else {
        // --- sx run --- (`--time` is stripped back out of stderr before the
        // snapshot comparison; it exists to source the compile-vs-run split.
        // `--cache` reuses the compiler-identity-keyed object cache: a suite
        // run after a non-compiler change skips codegen for every unchanged
        // example — the difference between a ~2min and a sub-minute suite.
        // The key hashes the compiler binary itself, so a rebuilt compiler
        // always recompiles; examples whose compilation reaches the host
        // self-exempt.)
        const compiled: ?std.process.RunResult = if (compilesInBatch(item.rel_prefix)) compile: {
            const compile_argv = try withTargetFlags(a, &.{ corpus_paths.sx_exe, "run", rel_path, "--time", "--cache", "--compile-only" }, cfg);
            const res = batch.run(a, io, repo_root, compile_argv[1..]) catch |err| {
                out.failure = try std.fmt.allocPrint(results_gpa, "{s}: `sx run --compile-only` {s}{s}", .{ name, @errorName(err), timeoutNote(err) });
                return;
            };
            break :compile if (termCode(res.term) != 0) res else null;
        } else null;
        const run_res = if (compiled) |res| res else std.process.run(a, io, .{
            .argv = try withTargetFlags(a, &.{ corpus_paths.sx_exe, "run", rel_path, "--time", "--cache" }, cfg),
            .cwd = .{ .path = repo_root },
            .timeout = deadline(io),
        }) catch |err| {
            out.failure = try std.fmt.allocPrint(results_gpa, "{s}: `sx run` {s}{s}", .{
                name,
                @errorName(err),
                timeoutNote(err),
            });
            return;
        };

        const timed = splitTimedStderr(run_res.stderr);
        if (timed.jit_failed) {
            out.failure = try std.fmt.allocPrint(results_gpa, "{s}: the JIT failed and `sx run` fell back to an AOT build\n{s}", .{ name, trimNl(timed.body) });
            return;
        }
        out.run_ns = timed.jit_ns;
        act_exit = termCode(run_res.term);
        act_out = trimNl(try normalizeStd(a, run_res.stdout));
        act_err = trimNl(try normalizeStd(a, timed.body));
    }

    if (!ir_only and (exp.ir_raw != null or cfg.checksIr())) {
        act_ir = try captureIr(results_gpa, a, io, repo_root, rel_path, item, out, batch) orelse return;
    }

    try checkSnapshots(results_gpa, a, io, mode, item, ir_only or cross_self_contained, exp, .{
        .exit = act_exit,
        .stdout = act_out,
        .stderr = act_err,
        .ir = act_ir,
    }, out);
}

fn execAotPhase(
    results_gpa: std.mem.Allocator,
    io: std.Io,
    repo_root: []const u8,
    mode: Mode,
    item: *const Item,
    built: BuiltAot,
    out: *Outcome,
) !void {
    var work_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer work_state.deinit();
    const a = work_state.allocator();

    const started = nowNs(io);
    defer out.total_ns += elapsedNs(started, nowNs(io));

    const exec_started = nowNs(io);
    const exec_res = std.process.run(a, io, .{
        .argv = &.{built.bin_path},
        .cwd = .{ .path = repo_root },
        .timeout = deadline(io),
    }) catch |err| {
        out.failure = try std.fmt.allocPrint(results_gpa, "{s}: exec AOT binary {s}{s}", .{
            item.name, @errorName(err), timeoutNote(err),
        });
        return;
    };
    out.run_ns = elapsedNs(exec_started, nowNs(io));

    const exp = try readExpectedSnapshots(a, io, item.exp_dir, item.name);
    try checkSnapshots(results_gpa, a, io, mode, item, false, exp, .{
        .exit = termCode(exec_res.term),
        .stdout = trimNl(try normalizeStd(a, exec_res.stdout)),
        .stderr = trimNl(try normalizeStd(a, exec_res.stderr)),
        .ir = built.act_ir,
    }, out);
}

/// `sx ir` compiles without running `main`, so in `ir_only` mode a valid
/// program exits 0 even when its recorded `.exit` holds a runtime exit code.
/// Negative compile-error tests carry diagnostics on stderr and match their
/// recorded exit code.
fn expectedExit(ir_only: bool, recorded_exit: u32, exp_err: []const u8) u32 {
    return if (ir_only and exp_err.len == 0) 0 else recorded_exit;
}

/// runOne with the error channel folded into the outcome slot, so a worker
/// thread never unwinds past an item.
fn runOneCaught(
    results_gpa: std.mem.Allocator,
    io: std.Io,
    repo_root: []const u8,
    mode: Mode,
    item: *const Item,
    out: *Outcome,
    deferred_aot: ?*AotBuild,
    batch: *BatchWorker,
) void {
    runOne(results_gpa, io, repo_root, mode, item, out, deferred_aot, batch) catch |err| {
        out.ran = true;
        out.failure = std.fmt.allocPrint(results_gpa, "{s}: internal runner error ({s})", .{ item.name, @errorName(err) }) catch
            "internal runner error (allocation failed formatting it)";
    };
}

fn execAotPhaseCaught(
    results_gpa: std.mem.Allocator,
    io: std.Io,
    repo_root: []const u8,
    mode: Mode,
    item: *const Item,
    built: BuiltAot,
    out: *Outcome,
) void {
    execAotPhase(results_gpa, io, repo_root, mode, item, built, out) catch |err| {
        out.ran = true;
        out.failure = std.fmt.allocPrint(results_gpa, "{s}: internal runner error ({s})", .{ item.name, @errorName(err) }) catch
            "internal runner error (allocation failed formatting it)";
    };
}

/// Pool size: `SX_CORPUS_JOBS=<n>` wins; else `cores - 2`, never below 1.
/// The subtraction leaves room for the build runner and the spawned `sx`
/// processes' own threads. `-Djobs` overrides it for a sweep.
pub fn workerCount() usize {
    if (std.c.getenv("SX_CORPUS_JOBS")) |raw| {
        const n = std.fmt.parseInt(usize, std.mem.span(raw), 10) catch 0;
        if (n > 0) return n;
    }
    const cores = std.Thread.getCpuCount() catch 4;
    return @max(1, cores -| 2);
}

fn isHeavyCategory(rel_prefix: []const u8) bool {
    const base = std.fs.path.basename(rel_prefix);
    return std.mem.eql(u8, base, "http") or
        std.mem.eql(u8, base, "vendor") or
        std.mem.eql(u8, base, "ui") or
        std.mem.eql(u8, base, "platform");
}

const ScheduleTier = enum(u8) {
    heavy_aot,
    aot,
    heavy,
    normal,
};

fn scheduleTier(item: *const Item) ScheduleTier {
    const heavy = isHeavyCategory(item.rel_prefix);
    if (item.cfg.aot or item.cfg.apk != null) return if (heavy) .heavy_aot else .aot;
    return if (heavy) .heavy else .normal;
}

const Queues = struct {
    parallel: []usize,
    capped: []usize,
    serial: []usize,
};

/// True when a serial example runs under `sx run --cache` on this host, so
/// that the pool can compile it into the object cache before the tail runs it.
fn prewarmsCache(item: *const Item) bool {
    const cfg = item.cfg;
    if (!cfg.serial or cfg.aot or item.cfg_error != null) return false;
    if (cfg.target != null or cfg.compile_only or cfg.apk != null or cfg.bundle != null) return false;
    if (cfg.host_arch) |want_arch| if (!hostArchMatches(want_arch)) return false;
    if (cfg.host_os orelse categoryHostOs(item.rel_prefix)) |want_os| return hostOsMatches(want_os);
    return true;
}

/// Compile a serial JIT example into the object cache. The tail's run of it
/// reports its outcome, a failure to compile included.
fn prewarm(io: std.Io, repo_root: []const u8, item: *const Item) void {
    var work_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer work_state.deinit();
    const a = work_state.allocator();
    const rel_path = std.fmt.allocPrint(a, "{s}/{s}.sx", .{ item.rel_prefix, item.name }) catch return;
    const argv = withTargetFlags(a, &.{ corpus_paths.sx_exe, "run", rel_path, "--cache", "--compile-only" }, item.cfg) catch return;
    _ = std.process.run(a, io, .{
        .argv = argv,
        .cwd = .{ .path = repo_root },
        .timeout = deadline(io),
    }) catch {};
}

/// Partition items into parallel, slot-capped, and serial queues. Serial AOT
/// items enter both `parallel` and `serial` so compilation, linking, and static
/// checks run in the pool while binary execution waits for the serial tail. A
/// serial JIT item that `prewarmsCache` enters both too: the pool compiles it.
/// Non-serial `http` items enter `capped` so at most `httpRunSlots()` run at
/// once while other workers keep draining `parallel`.
fn partitionQueues(a: std.mem.Allocator, items: []const Item) !Queues {
    var parallel: std.ArrayList(usize) = .empty;
    var capped: std.ArrayList(usize) = .empty;
    var serial: std.ArrayList(usize) = .empty;
    for (items, 0..) |*item, i| {
        if (item.cfg.serial) {
            try serial.append(a, i);
            if (item.cfg.aot or prewarmsCache(item)) try parallel.append(a, i);
        } else if (isCappedCategory(item.rel_prefix)) {
            try capped.append(a, i);
        } else {
            try parallel.append(a, i);
        }
    }
    const Sorter = struct {
        items: []const Item,
        fn lt(self: @This(), x: usize, y: usize) bool {
            const tx = @intFromEnum(scheduleTier(&self.items[x]));
            const ty = @intFromEnum(scheduleTier(&self.items[y]));
            if (tx != ty) return tx < ty;
            return x < y;
        }
    };
    std.mem.sort(usize, parallel.items, Sorter{ .items = items }, Sorter.lt);
    std.mem.sort(usize, capped.items, Sorter{ .items = items }, Sorter.lt);
    return .{ .parallel = parallel.items, .capped = capped.items, .serial = serial.items };
}

/// Whether a sweep prints progress lines while it runs. Only `main`, whose
/// run inherits stdio, sweeps with `.progress`: a sweep in the test binary
/// stays quiet (see `corpusVerbose`).
const Report = enum { quiet, progress };

/// A `.progress` sweep prints a line at each `PROGRESS_STEPS`-th part of its
/// examples. The build runner draws no progress on a pipe, so these lines are
/// the only output of `zig build test` on a pipe until it ends.
const PROGRESS_STEPS = 20;

/// Whether the `done`-th finished example of `total` prints a progress line:
/// the first one at or past each `PROGRESS_STEPS`-th part of `total`. The last
/// example always prints.
fn reportsAt(done: usize, total: usize) bool {
    return done * PROGRESS_STEPS / total != (done - 1) * PROGRESS_STEPS / total;
}

const Progress = struct {
    label: []const u8,
    total: usize,
    done: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(usize) = .init(0),

    /// A line names the failed count only when an example failed, so that a
    /// passing sweep prints no failure word.
    fn finished(progress: *Progress, out: *const Outcome) void {
        const failure: usize = @intFromBool(out.failure != null);
        const failed = progress.failed.fetchAdd(failure, .monotonic) + failure;
        const done = progress.done.fetchAdd(1, .monotonic) + 1;
        if (!reportsAt(done, progress.total)) return;
        if (failed == 0)
            std.debug.print("[corpus-run] {s}: {d}/{d} done\n", .{ progress.label, done, progress.total })
        else
            std.debug.print("[corpus-run] {s}: {d}/{d} done, {d} failed\n", .{ progress.label, done, progress.total, failed });
    }
};

const WorkerCtx = struct {
    results_gpa: std.mem.Allocator,
    repo_root: []const u8,
    mode: Mode,
    items: []const Item,
    outcomes: []Outcome,
    aot_builds: []AotBuild,
    queue: []const usize, // indices into items/outcomes/aot_builds
    next: *std.atomic.Value(usize),
    capped: []const usize,
    capped_next: *std.atomic.Value(usize),
    capped_slots: *RunSlots,
    progress: ?*Progress,
    fail_fast: bool,
    /// Set at the first failure of a `fail_fast` sweep: no worker claims
    /// another item.
    stop: *std.atomic.Value(bool),

    fn stopped(ctx: *const WorkerCtx) bool {
        return ctx.fail_fast and ctx.stop.load(.monotonic);
    }

    fn noteFailure(ctx: *const WorkerCtx, i: usize) void {
        if (ctx.outcomes[i].failure != null) ctx.stop.store(true, .monotonic);
    }

    fn finished(ctx: *const WorkerCtx, i: usize) void {
        ctx.noteFailure(i);
        if (ctx.progress) |progress| progress.finished(&ctx.outcomes[i]);
    }
};

/// Pool worker: claim queue slots until drained. Each worker owns a private
/// `std.Io.Threaded` so no `std.Io` state is shared across OS threads.
fn workerMain(ctx: *const WorkerCtx) void {
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{ .environ = currentEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    var batch: BatchWorker = .{};
    defer batch.stop(io);
    while (true) {
        if (ctx.stopped()) return;
        if (ctx.capped_next.load(.monotonic) < ctx.capped.len and ctx.capped_slots.tryAcquire(io)) {
            const ci = ctx.capped_next.fetchAdd(1, .monotonic);
            if (ci < ctx.capped.len) {
                defer ctx.capped_slots.release(io);
                const i = ctx.capped[ci];
                runOneCaught(ctx.results_gpa, io, ctx.repo_root, ctx.mode, &ctx.items[i], &ctx.outcomes[i], null, &batch);
                ctx.finished(i);
                continue;
            }
            ctx.capped_slots.release(io);
        }

        const qi = ctx.next.fetchAdd(1, .monotonic);
        if (qi < ctx.queue.len) {
            const i = ctx.queue[qi];
            const item = &ctx.items[i];
            if (item.cfg.serial and item.cfg.aot) {
                runOneCaught(ctx.results_gpa, io, ctx.repo_root, ctx.mode, item, &ctx.outcomes[i], &ctx.aot_builds[i], &batch);
                ctx.noteFailure(i);
            } else if (item.cfg.serial) {
                prewarm(io, ctx.repo_root, item);
            } else {
                runOneCaught(ctx.results_gpa, io, ctx.repo_root, ctx.mode, item, &ctx.outcomes[i], null, &batch);
                ctx.finished(i);
            }
            continue;
        }

        if (ctx.stopped() or ctx.capped_next.load(.monotonic) >= ctx.capped.len) return;
        ctx.capped_slots.acquire(io);
        const ci = ctx.capped_next.fetchAdd(1, .monotonic);
        if (ci >= ctx.capped.len) {
            ctx.capped_slots.release(io);
            return;
        }
        {
            defer ctx.capped_slots.release(io);
            const i = ctx.capped[ci];
            runOneCaught(ctx.results_gpa, io, ctx.repo_root, ctx.mode, &ctx.items[i], &ctx.outcomes[i], null, &batch);
            ctx.finished(i);
        }
    }
}

/// Write the sorted per-example timing report to
/// `<repo_root>/.sx-tmp/corpus-timing-<label>.txt`. Sorted by run phase
/// (descending, unknown last within their total order), with the 1s
/// run-budget offenders flagged. Best-effort — a write failure only prints a
/// note (the report is diagnostics, not a gate).
fn writeTimingReport(
    a: std.mem.Allocator,
    io: std.Io,
    repo_root: []const u8,
    label: []const u8,
    notes: []const []const u8,
    items: []const Item,
    outcomes: []const Outcome,
) !void {
    var order: std.ArrayList(usize) = .empty;
    for (outcomes, 0..) |*o, i| {
        if (o.ran) try order.append(a, i);
    }
    const Sorter = struct {
        items: []const Item,
        outcomes: []const Outcome,
        fn key(self: @This(), i: usize) u64 {
            return self.outcomes[i].run_ns orelse 0;
        }
        fn lt(self: @This(), x: usize, y: usize) bool {
            const kx = self.key(x);
            const ky = self.key(y);
            if (kx != ky) return kx > ky;
            if (self.outcomes[x].total_ns != self.outcomes[y].total_ns)
                return self.outcomes[x].total_ns > self.outcomes[y].total_ns;
            return std.mem.order(u8, self.items[x].name, self.items[y].name) == .lt;
        }
    };
    std.mem.sort(usize, order.items, Sorter{ .items = items, .outcomes = outcomes }, Sorter.lt);

    var buf: std.ArrayList(u8) = .empty;
    for (notes) |n| try buf.appendSlice(a, try std.fmt.allocPrint(a, "# {s}\n", .{n}));
    try buf.appendSlice(a, "# per-example corpus timing — sorted by run phase (desc)\n");
    try buf.appendSlice(a, "# run = jit stage (JIT) / exec wall (AOT); compile = total - run\n");
    try buf.appendSlice(a, "# budget: run <= 1000.0 ms; offenders flagged OVER\n");
    try buf.appendSlice(a, "# measured UNDER pool load — AOT exec walls especially inflate\n");
    try buf.appendSlice(a, "# with scheduler contention; re-measure a flagged example idle\n");
    try buf.appendSlice(a, "# (`sx run <ex> --time`, jit stage) before trimming it\n");
    try buf.appendSlice(a, "#   run_ms  compile_ms    total_ms  path\n");
    var over: usize = 0;
    for (order.items) |i| {
        const o = outcomes[i];
        const total_ms = @as(f64, @floatFromInt(o.total_ns)) / 1_000_000.0;
        const run_ms: ?f64 = if (o.run_ns) |r| @as(f64, @floatFromInt(r)) / 1_000_000.0 else null;
        const compile_ms: f64 = if (o.run_ns) |r| @as(f64, @floatFromInt(o.total_ns -| r)) / 1_000_000.0 else total_ms;
        const is_over = (o.run_ns orelse 0) > RUN_BUDGET_NS;
        if (is_over) over += 1;
        if (run_ms) |r| {
            try buf.appendSlice(a, try std.fmt.allocPrint(a, "{d:>10.1}{d:>12.1}{d:>12.1}  {s}/{s}.sx{s}\n", .{
                r, compile_ms, total_ms, items[i].rel_prefix, items[i].name, if (is_over) "  OVER" else "",
            }));
        } else {
            try buf.appendSlice(a, try std.fmt.allocPrint(a, "         -{d:>12.1}{d:>12.1}  {s}/{s}.sx\n", .{
                compile_ms, total_ms, items[i].rel_prefix, items[i].name,
            }));
        }
    }
    const dir_path = try std.fmt.allocPrint(a, "{s}/.sx-tmp", .{repo_root});
    std.Io.Dir.createDirPath(.cwd(), io, dir_path) catch {};
    // A concurrent sweep writes the same report: each writes its own file and
    // renames it over the report, so a reader never sees two mixed.
    const path = try std.fmt.allocPrint(a, "{s}/corpus-timing-{s}.txt", .{ dir_path, label });
    const staged = try std.fmt.allocPrint(a, "{s}.{d}", .{ path, std.c.getpid() });
    std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = staged, .data = buf.items }) catch |err| {
        std.debug.print("[corpus-run] timing report write failed: {s} ({s})\n", .{ staged, @errorName(err) });
        return;
    };
    std.Io.Dir.rename(.cwd(), staged, .cwd(), path, io) catch |err| {
        std.debug.print("[corpus-run] timing report write failed: {s} ({s})\n", .{ path, @errorName(err) });
        return;
    };
    if (over > 0 and corpusVerbose())
        std.debug.print("[corpus-run] {s}: {d} example(s) OVER the 1s run budget — see {s}\n", .{ label, over, path });
}

/// One sweep's tally: `selected` examples were collected, and `ran` of those
/// executed — a host gate skips a selected one, and a stopped `fail_fast`
/// sweep leaves `not_run` of them.
const Sweep = struct { selected: usize, ran: usize, not_run: usize = 0 };

/// Part `index` (from 1) of `count` parts of the sweep: the examples whose
/// position in the sorted selection is `index - 1` modulo `count`.
const Shard = struct {
    index: usize,
    count: usize,

    fn parse(text: []const u8) !Shard {
        const slash = std.mem.indexOfScalar(u8, text, '/') orelse return error.InvalidShard;
        const index = std.fmt.parseInt(usize, text[0..slash], 10) catch return error.InvalidShard;
        const count = std.fmt.parseInt(usize, text[slash + 1 ..], 10) catch return error.InvalidShard;
        if (index == 0 or index > count) return error.InvalidShard;
        return .{ .index = index, .count = count };
    }

    fn holds(shard: Shard, position: usize) bool {
        return position % shard.count == shard.index - 1;
    }
};

const SweepOpts = struct {
    jobs: ?usize = null,
    shard: ?Shard = null,
    fail_fast: bool = false,
    /// Print the slowest examples to stdout after the sweep.
    timings: bool = false,
    /// Receives the repo-relative path of each example whose snapshot
    /// differs, owned by the sweep's `fail_gpa`.
    mismatched: ?*std.ArrayList([]const u8) = null,
};

const TIMINGS_SHOWN = 10;

/// Run every example `filter` selects under `root_dir`: collect, run on the
/// pool (serial items afterwards), then report in collection order. Appends a
/// formatted diagnostic to `failures` (owned by `fail_gpa`) for each failing
/// example: its repo-relative path, what failed, and the command that runs it
/// again.
fn sweepRoot(
    fail_gpa: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    filter: []const u8,
    mode: Mode,
    report: Report,
    failures: *std.ArrayList([]const u8),
    sweep_opts: SweepOpts,
) !Sweep {
    // Repo root (parent of examples/) is the child's cwd: relative source
    // paths land in diagnostics already-normalized, and tests/fixtures/
    // imports resolve here.
    const repo_root = std.fs.path.dirname(root_dir) orelse ".";
    const root_base = std.fs.path.basename(root_dir);

    var arena_state = std.heap.ArenaAllocator.init(fail_gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var items: std.ArrayList(Item) = .empty;
    try collectRoot(a, io, root_dir, filter, &items);
    if (items.items.len == 0) return .{ .selected = 0, .ran = 0 };

    const run_dir = try RunDir.prepare(a, io, repo_root);
    defer run_dir.path.remove(a, io, repo_root);

    // Directory iteration order is filesystem-dependent; sort so slot order —
    // and with it failure reporting, skip notes, and the timing report — is
    // identical on every machine.
    std.mem.sort(Item, items.items, {}, struct {
        fn lt(_: void, x: Item, y: Item) bool {
            const p = std.mem.order(u8, x.rel_prefix, y.rel_prefix);
            if (p != .eq) return p == .lt;
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.lt);
    if (sweep_opts.shard) |shard| {
        var kept: usize = 0;
        for (items.items, 0..) |item, position| {
            if (!shard.holds(position)) continue;
            items.items[kept] = item;
            kept += 1;
        }
        items.shrinkRetainingCapacity(kept);
        if (kept == 0) return .{ .selected = 0, .ran = 0 };
    }

    const outcomes = try a.alloc(Outcome, items.items.len);
    for (outcomes) |*o| o.* = .{};

    const queues = try partitionQueues(a, items.items);

    const aot_builds = try a.alloc(AotBuild, items.items.len);
    for (aot_builds) |*b| b.* = .done;
    defer for (aot_builds) |*b| switch (b.*) {
        .done => {},
        .ready => |built| built.deinit(fail_gpa),
    };

    var progress: Progress = .{ .label = root_base, .total = items.items.len };
    var next = std.atomic.Value(usize).init(0);
    var capped_next = std.atomic.Value(usize).init(0);
    var capped_slots: RunSlots = .{ .permits = httpRunSlots() };
    var stop = std.atomic.Value(bool).init(false);
    var ctx = WorkerCtx{
        .results_gpa = fail_gpa,
        .repo_root = repo_root,
        .mode = mode,
        .items = items.items,
        .outcomes = outcomes,
        .aot_builds = aot_builds,
        .queue = queues.parallel,
        .next = &next,
        .capped = queues.capped,
        .capped_next = &capped_next,
        .capped_slots = &capped_slots,
        .progress = switch (report) {
            .quiet => null,
            .progress => &progress,
        },
        .fail_fast = sweep_opts.fail_fast,
        .stop = &stop,
    };
    const pool_items = queues.parallel.len + queues.capped.len;
    if (pool_items > 0) {
        const jobs = @min(sweep_opts.jobs orelse workerCount(), pool_items);
        var threads: std.ArrayList(std.Thread) = .empty;
        for (0..jobs) |_| {
            const t = std.Thread.spawn(.{}, workerMain, .{&ctx}) catch break;
            try threads.append(a, t);
        }
        if (threads.items.len == 0) {
            // Could not spawn any worker — degrade to inline execution.
            workerMain(&ctx);
        }
        for (threads.items) |t| t.join();
    }

    // Wall-clock-sensitive examples and serial AOT executions run alone on the
    // quiesced machine.
    var tail_batch: BatchWorker = .{};
    defer tail_batch.stop(io);
    for (queues.serial) |i| {
        if (ctx.stopped()) break;
        if (items.items[i].cfg.aot) {
            switch (aot_builds[i]) {
                .done => {},
                .ready => |built| execAotPhaseCaught(fail_gpa, io, repo_root, mode, &items.items[i], built, &outcomes[i]),
            }
        } else {
            runOneCaught(fail_gpa, io, repo_root, mode, &items.items[i], &outcomes[i], null, &tail_batch);
        }
        ctx.finished(i);
    }

    // Report strictly in collection order — deterministic regardless of the
    // pool's completion order.
    var ran: usize = 0;
    var skipped: usize = 0;
    var updated: usize = 0;
    var not_run: usize = 0;
    var notes: std.ArrayList([]const u8) = .empty;
    for (outcomes, items.items) |*o, *item| {
        if (o.ran) ran += 1;
        if (o.updated) updated += 1;
        if (o.skip_note) |note| {
            skipped += 1;
            try notes.append(a, try a.dupe(u8, note));
            fail_gpa.free(note);
            o.skip_note = null;
        } else if (!o.ran) not_run += 1;
        if (o.failure) |f| {
            defer fail_gpa.free(f);
            o.failure = null;
            const rel_path = try std.fmt.allocPrint(a, "{s}/{s}.sx", .{ item.rel_prefix, item.name });
            try failures.append(fail_gpa, try std.fmt.allocPrint(fail_gpa, "{s}\n{s}\n  run it again: zig build test-corpus -Dname={s}", .{ rel_path, f, rel_path }));
            if (o.mismatch) if (sweep_opts.mismatched) |list| try list.append(fail_gpa, try fail_gpa.dupe(u8, rel_path));
        }
    }
    if (skipped > 0)
        try notes.append(a, try std.fmt.allocPrint(a, "{s}: {d} example(s) skipped", .{ root_base, skipped }));
    if (not_run > 0 and (report == .progress or corpusVerbose()))
        std.debug.print("[corpus-run] {s}: {d} example(s) not run: -Dfail-fast stopped the sweep at its first failure\n", .{ root_base, not_run });
    if (sweep_opts.timings) try printSlowest(a, items.items, outcomes);
    if (mode == .update)
        try notes.append(a, try std.fmt.allocPrint(a, "{s}: {d} snapshot(s) regenerated", .{ root_base, updated }));
    if (corpusVerbose()) for (notes.items) |n| std.debug.print("[corpus-run] {s}\n", .{n});

    writeTimingReport(a, io, repo_root, root_base, notes.items, items.items, outcomes) catch |err| {
        std.debug.print("[corpus-run] timing report failed ({s})\n", .{@errorName(err)});
    };
    return .{ .selected = items.items.len, .ran = ran, .not_run = not_run };
}

/// Print the `TIMINGS_SHOWN` examples of the longest wall clock to stdout.
fn printSlowest(a: std.mem.Allocator, items: []const Item, outcomes: []const Outcome) !void {
    var order: std.ArrayList(usize) = .empty;
    for (outcomes, 0..) |o, i| if (o.ran) try order.append(a, i);
    std.mem.sort(usize, order.items, outcomes, struct {
        fn lt(os: []const Outcome, x: usize, y: usize) bool {
            return os[x].total_ns > os[y].total_ns;
        }
    }.lt);
    var buf: std.ArrayList(u8) = .empty;
    try buf.print(a, "[corpus-run] the {d} slowest examples (wall clock, run phase):\n", .{@min(TIMINGS_SHOWN, order.items.len)});
    for (order.items[0..@min(TIMINGS_SHOWN, order.items.len)]) |i| {
        const total_ms = @as(f64, @floatFromInt(outcomes[i].total_ns)) / 1_000_000.0;
        try buf.print(a, "{d:>10.1} ms", .{total_ms});
        if (outcomes[i].run_ns) |r|
            try buf.print(a, "{d:>10.1} ms", .{@as(f64, @floatFromInt(r)) / 1_000_000.0})
        else
            try buf.appendSlice(a, "         -   ");
        try buf.print(a, "  {s}/{s}.sx\n", .{ items[i].rel_prefix, items[i].name });
    }
    _ = std.c.write(1, buf.items.ptr, buf.items.len);
}

/// Overwrite `<exp_dir>/<name>.<ext>` with `content` + a trailing newline —
/// matching the shell runner's `echo "$x" > file` (command substitution strips
/// trailing newlines; echo re-adds exactly one). Update mode only.
fn writeGolden(
    io: std.Io,
    a: std.mem.Allocator,
    exp_dir: []const u8,
    name: []const u8,
    ext: []const u8,
    content: []const u8,
) !void {
    const path = try std.fmt.allocPrint(a, "{s}/{s}.{s}", .{ exp_dir, name, ext });
    const data = try std.fmt.allocPrint(a, "{s}\n", .{content});
    try std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = path, .data = data });
}

/// Lines of context around each change of a unified diff.
const DIFF_CONTEXT = 3;
/// A diff stops after this many lines and says how many it leaves out.
const DIFF_MAX_LINES = 400;
/// The largest table the line matcher fills. A larger differing middle shows
/// as all its expected lines removed and all its actual lines added.
const DIFF_MAX_CELLS = 4_000_000;

const DiffOp = enum { keep, del, add };
const DiffLine = struct { op: DiffOp, text: []const u8 };

/// The edit script from `expected` to `actual`, line by line, of the longest
/// common subsequence.
fn diffLines(a: std.mem.Allocator, expected: []const []const u8, actual: []const []const u8) ![]DiffLine {
    var head: usize = 0;
    while (head < expected.len and head < actual.len and std.mem.eql(u8, expected[head], actual[head])) head += 1;
    var tail: usize = 0;
    while (tail < expected.len - head and tail < actual.len - head and
        std.mem.eql(u8, expected[expected.len - 1 - tail], actual[actual.len - 1 - tail])) tail += 1;
    const e = expected[head .. expected.len - tail];
    const m = actual[head .. actual.len - tail];

    var ops: std.ArrayList(DiffLine) = .empty;
    for (expected[0..head]) |l| try ops.append(a, .{ .op = .keep, .text = l });
    if (e.len * m.len <= DIFF_MAX_CELLS) {
        const w = m.len + 1;
        const table = try a.alloc(u32, (e.len + 1) * w);
        defer a.free(table);
        @memset(table, 0);
        var i = e.len;
        while (i > 0) {
            i -= 1;
            var j = m.len;
            while (j > 0) {
                j -= 1;
                table[i * w + j] = if (std.mem.eql(u8, e[i], m[j]))
                    table[(i + 1) * w + j + 1] + 1
                else
                    @max(table[(i + 1) * w + j], table[i * w + j + 1]);
            }
        }
        var x: usize = 0;
        var y: usize = 0;
        while (x < e.len or y < m.len) {
            if (x < e.len and y < m.len and std.mem.eql(u8, e[x], m[y])) {
                try ops.append(a, .{ .op = .keep, .text = e[x] });
                x += 1;
                y += 1;
            } else if (y == m.len or (x < e.len and table[(x + 1) * w + y] >= table[x * w + y + 1])) {
                try ops.append(a, .{ .op = .del, .text = e[x] });
                x += 1;
            } else {
                try ops.append(a, .{ .op = .add, .text = m[y] });
                y += 1;
            }
        }
    } else {
        for (e) |l| try ops.append(a, .{ .op = .del, .text = l });
        for (m) |l| try ops.append(a, .{ .op = .add, .text = l });
    }
    for (expected[expected.len - tail ..]) |l| try ops.append(a, .{ .op = .keep, .text = l });
    return ops.items;
}

fn splitLines(a: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    if (text.len == 0) return lines.items;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| try lines.append(a, l);
    return lines.items;
}

/// A unified line diff of `expected` (`-`) against `actual` (`+`), in hunks
/// with `DIFF_CONTEXT` lines of context.
fn appendDiff(a: std.mem.Allocator, diag: *std.ArrayList(u8), label: []const u8, expected: []const u8, actual: []const u8) !void {
    const ops = try diffLines(a, try splitLines(a, expected), try splitLines(a, actual));
    const old_at = try a.alloc(usize, ops.len + 1);
    const new_at = try a.alloc(usize, ops.len + 1);
    old_at[0] = 1;
    new_at[0] = 1;
    for (ops, 0..) |op, k| {
        old_at[k + 1] = old_at[k] + @intFromBool(op.op != .add);
        new_at[k + 1] = new_at[k] + @intFromBool(op.op != .del);
    }
    try diag.print(a, "  --- {s} (expected snapshot)\n  +++ {s} (actual output)\n", .{ label, label });
    var shown: usize = 0;
    var k: usize = 0;
    while (k < ops.len) {
        while (k < ops.len and ops[k].op == .keep) k += 1;
        if (k == ops.len) break;
        const start = k -| DIFF_CONTEXT;
        var end = k;
        var j = k;
        while (j < ops.len) {
            if (ops[j].op != .keep) {
                j += 1;
                end = j;
                continue;
            }
            var run = j;
            while (run < ops.len and ops[run].op == .keep) run += 1;
            if (run == ops.len or run - j > 2 * DIFF_CONTEXT) break;
            j = run;
        }
        const stop = @min(ops.len, end + DIFF_CONTEXT);
        try diag.print(a, "  @@ -{d},{d} +{d},{d} @@\n", .{
            old_at[start], old_at[stop] - old_at[start], new_at[start], new_at[stop] - new_at[start],
        });
        for (ops[start..stop], start..) |op, at| {
            if (shown == DIFF_MAX_LINES) {
                var left: usize = 0;
                for (ops[at..]) |rest| left += @intFromBool(rest.op != .keep);
                try diag.print(a, "  … the diff stops at {d} lines: {d} more changed lines are not shown\n", .{ DIFF_MAX_LINES, left });
                return;
            }
            const mark: u8 = switch (op.op) {
                .keep => ' ',
                .del => '-',
                .add => '+',
            };
            try diag.print(a, "  {c}{s}\n", .{ mark, op.text });
            shown += 1;
        }
        k = stop;
    }
}

/// Anything a PASSING test writes to stderr makes the Zig build runner print
/// `failed command: <cmd>` even though the build exits 0 — automated verifiers
/// grep for that and read a green build as broken. So stay silent unless there
/// is something to report (or `SX_CORPUS_VERBOSE` asks).
fn corpusVerbose() bool {
    return std.c.getenv("SX_CORPUS_VERBOSE") != null;
}

/// Print the failures of a sweep, and return whether it passed. `mismatched`
/// names the examples whose snapshots differ from their output.
fn reportFailures(label: []const u8, ran: usize, mode: Mode, failures: []const []const u8, mismatched: []const []const u8) bool {
    if (failures.len > 0 or corpusVerbose())
        std.debug.print("[corpus-run] {s}: {d} ran, {d} failed\n", .{ label, ran, failures.len });
    for (failures) |f| std.debug.print("FAIL {s}\n", .{f});
    if (mismatched.len > 0 and mode != .update) {
        std.debug.print(
            \\
            \\  ── snapshot mismatch ──────────────────────────────────────────────
            \\  If the new output is CORRECT (intentional change), regenerate snapshots:
            \\      zig build test-corpus -Dupdate-goldens -Dname=
        , .{});
        for (mismatched, 0..) |m, i| std.debug.print("{s}{s}", .{ if (i > 0) "," else "", m });
        std.debug.print(
            \\
            \\      git diff examples/   # review before committing
            \\  Otherwise this is a regression — fix the code, don't update the snapshot.
            \\  ───────────────────────────────────────────────────────────────────
            \\
        , .{});
    }
    return failures.len == 0;
}

const CliOpts = struct {
    mode: Mode = .verify,
    name_filter: ?[]const u8 = null,
    sweep: SweepOpts = .{},
};

fn parseArgs(args: []const [:0]const u8) !CliOpts {
    var opts: CliOpts = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (std.mem.eql(u8, arg, "--update-goldens")) {
            opts.mode = .update;
        } else if (std.mem.eql(u8, arg, "--name")) {
            if (opts.name_filter != null) return error.DuplicateName;
            i += 1;
            if (i >= args.len or args[i].len == 0) return error.MissingNameValue;
            opts.name_filter = args[i];
        } else if (std.mem.cutPrefix(u8, arg, "--name=")) |val| {
            if (opts.name_filter != null) return error.DuplicateName;
            if (val.len == 0) return error.MissingNameValue;
            opts.name_filter = val;
        } else if (std.mem.eql(u8, arg, "--jobs")) {
            i += 1;
            if (i >= args.len) return error.MissingJobsValue;
            const n = std.fmt.parseInt(usize, args[i], 10) catch return error.InvalidJobs;
            if (n == 0) return error.InvalidJobs;
            opts.sweep.jobs = n;
        } else if (std.mem.eql(u8, arg, "--shard")) {
            i += 1;
            if (i >= args.len) return error.InvalidShard;
            opts.sweep.shard = try Shard.parse(args[i]);
        } else if (std.mem.eql(u8, arg, "--fail-fast")) {
            opts.sweep.fail_fast = true;
        } else if (std.mem.eql(u8, arg, "--timings")) {
            opts.sweep.timings = true;
        } else {
            return error.UnknownArg;
        }
    }
    return opts;
}

/// Every examples/*.sx runs and matches its snapshot. `zig build test` runs
/// this file as the `corpus` executable, whose run inherits stdio, so the
/// sweep's progress lines reach a pipe while it runs.
pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const opts = parseArgs(args) catch |err| {
        std.debug.print("[corpus-run] invalid arguments ({s})\n", .{@errorName(err)});
        return 1;
    };

    var failures: std.ArrayList([]const u8) = .empty;
    defer failures.deinit(init.gpa);
    var mismatched: std.ArrayList([]const u8) = .empty;
    defer mismatched.deinit(init.gpa);

    var sweep_opts = opts.sweep;
    sweep_opts.mismatched = &mismatched;
    const sweep = try sweepRoot(init.gpa, init.io, corpus_paths.examples_dir, opts.name_filter orelse "", opts.mode, .progress, &failures, sweep_opts);
    defer for (failures.items) |f| init.gpa.free(f);
    defer for (mismatched.items) |m| init.gpa.free(m);
    if (sweep.selected == 0) {
        std.debug.print("[corpus-run] examples: the sweep selects no example\n", .{});
        return 1;
    }
    return if (reportFailures("examples", sweep.ran, opts.mode, failures.items, mismatched.items)) 0 else 1;
}

test "parseArgs: parses --update-goldens and --name and rejects unknown, empty, incomplete, or duplicate flags" {
    const defaults = try parseArgs(&[_][:0]const u8{"corpus"});
    try std.testing.expectEqual(Mode.verify, defaults.mode);
    try std.testing.expect(defaults.name_filter == null);

    const both = try parseArgs(&[_][:0]const u8{ "corpus", "--update-goldens", "--name", "examples/a.sx,examples/b.sx" });
    try std.testing.expectEqual(Mode.update, both.mode);
    try std.testing.expectEqualStrings("examples/a.sx,examples/b.sx", both.name_filter.?);

    const inline_name = try parseArgs(&[_][:0]const u8{ "corpus", "--name=examples/a.sx" });
    try std.testing.expectEqual(Mode.verify, inline_name.mode);
    try std.testing.expectEqualStrings("examples/a.sx", inline_name.name_filter.?);

    try std.testing.expectError(error.MissingNameValue, parseArgs(&[_][:0]const u8{ "corpus", "--name" }));
    try std.testing.expectError(error.MissingNameValue, parseArgs(&[_][:0]const u8{ "corpus", "--name", "" }));
    try std.testing.expectError(error.MissingNameValue, parseArgs(&[_][:0]const u8{ "corpus", "--name=" }));
    try std.testing.expectError(error.DuplicateName, parseArgs(&[_][:0]const u8{ "corpus", "--name", "examples/a.sx", "--name=examples/b.sx" }));
    try std.testing.expectError(error.UnknownArg, parseArgs(&[_][:0]const u8{ "corpus", "--bogus" }));

    const sweep = try parseArgs(&[_][:0]const u8{ "corpus", "--jobs", "3", "--fail-fast", "--timings" });
    try std.testing.expectEqual(@as(?usize, 3), sweep.sweep.jobs);
    try std.testing.expect(sweep.sweep.fail_fast);
    try std.testing.expect(sweep.sweep.timings);
    try std.testing.expectError(error.InvalidJobs, parseArgs(&[_][:0]const u8{ "corpus", "--jobs", "0" }));
    try std.testing.expectError(error.MissingJobsValue, parseArgs(&[_][:0]const u8{ "corpus", "--jobs" }));

    const sharded = try parseArgs(&[_][:0]const u8{ "corpus", "--shard", "2/3" });
    try std.testing.expectEqual(Shard{ .index = 2, .count = 3 }, sharded.sweep.shard.?);
    for ([_][:0]const u8{ "0/3", "4/3", "3", "a/b" }) |bad|
        try std.testing.expectError(error.InvalidShard, parseArgs(&[_][:0]const u8{ "corpus", "--shard", bad }));
}

test "hostArchMatches: a host_arch of arm64 names an aarch64 host" {
    try std.testing.expect(hostArchMatches(@tagName(builtin.cpu.arch)));
    try std.testing.expectEqual(builtin.cpu.arch == .aarch64, hostArchMatches("arm64"));
}

test "Shard: the shards of a sweep hold each position once" {
    const count = 3;
    for (0..10) |position| {
        var holders: usize = 0;
        for (1..count + 1) |index| holders += @intFromBool((Shard{ .index = index, .count = count }).holds(position));
        try std.testing.expectEqual(@as(usize, 1), holders);
    }
}

test "nameMatchesFilter: an entry is a path, a directory that holds the example, or a glob" {
    const rel = "examples/std/a-fiber-reads-a-file.sx";
    try std.testing.expect(nameMatchesFilter("./examples/std/a-fiber-reads-a-file.sx", rel));
    try std.testing.expect(nameMatchesFilter("examples/std", rel));
    try std.testing.expect(nameMatchesFilter("examples/http, examples/std/", rel));
    try std.testing.expect(!nameMatchesFilter("examples/st", rel));
    try std.testing.expect(nameMatchesFilter("examples/*fiber*", rel));
    try std.testing.expect(nameMatchesFilter("examples/std/a-fiber-reads-a-fil?.sx", rel));
    try std.testing.expect(!nameMatchesFilter("examples/http/*", rel));
}

test "normalizeStd: an address follows a non-alphanumeric character and has @ before it or 8 hex digits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("1080x2400 at 0xADDR, Point@0xADDR, 0x1234", try normalizeStd(a, "1080x2400 at 0x7ffd5a3c1234, Point@0x1a2b, 0x1234"));
    try std.testing.expectEqualStrings("v0x12345678", try normalizeStd(a, "v0x12345678"));
}

test "normalizeIr: the numbers of a span name are N" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "call i32 @\"sx.volatileLoad$src$6c$span$N_N$decl$N__i32\"(ptr %loadN) ; $span$7",
        try normalizeIr(a, "call i32 @\"sx.volatileLoad$src$6c$span$26598_26610$decl$1515__i32\"(ptr %load3) ; $span$7"),
    );
}

test "appendDiff: a change past byte 2000 shows as a hunk of the lines around it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var expected: std.ArrayList(u8) = .empty;
    var actual: std.ArrayList(u8) = .empty;
    for (0..300) |i| {
        try expected.print(a, "line {d}\n", .{i});
        try actual.print(a, "line {d}\n", .{if (i == 280) 9999 else i});
    }
    var diag: std.ArrayList(u8) = .empty;
    try appendDiff(a, &diag, "stdout", trimNl(expected.items), trimNl(actual.items));
    try std.testing.expectEqualStrings(
        \\  --- stdout (expected snapshot)
        \\  +++ stdout (actual output)
        \\  @@ -278,7 +278,7 @@
        \\   line 277
        \\   line 278
        \\   line 279
        \\  -line 280
        \\  +line 9999
        \\   line 281
        \\   line 282
        \\   line 283
        \\
    , diag.items);
}

test "appendDiff: a diff longer than its line cap says how many changed lines it leaves out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var actual: std.ArrayList(u8) = .empty;
    for (0..DIFF_MAX_LINES + 50) |i| try actual.print(a, "{d}\n", .{i});
    var diag: std.ArrayList(u8) = .empty;
    try appendDiff(a, &diag, "stdout", "", trimNl(actual.items));
    try std.testing.expect(std.mem.endsWith(u8, diag.items, "  … the diff stops at 400 lines: 50 more changed lines are not shown\n"));
}

test "progress: a sweep prints a line at each twentieth of its examples and at its last, or at each example of a sweep of fewer" {
    for ([_]usize{ 7, 2913 }) |total| {
        var lines: usize = 0;
        for (1..total + 1) |done| lines += @intFromBool(reportsAt(done, total));
        try std.testing.expectEqual(@min(total, PROGRESS_STEPS), lines);
        try std.testing.expect(reportsAt(total, total));
    }
}

test "sweepRoot: a selected example that skips on this host stays selected; an unmatched filter selects none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = test_io();

    const repo_root = std.fs.path.dirname(corpus_paths.examples_dir) orelse ".";
    const run_dir = try RunDir.prepare(a, io, repo_root);
    defer run_dir.release(a, io, repo_root);
    const root = try SandboxPath.own(a, "corpus-selection-root", .{});
    const root_abs = try root.abs(a, repo_root);
    defer root.remove(a, io, repo_root);

    const corpus_abs = try std.fmt.allocPrint(a, "{s}/corpus", .{root_abs});
    const cat_abs = try std.fmt.allocPrint(a, "{s}/gated", .{corpus_abs});
    const exp_abs = try std.fmt.allocPrint(a, "{s}/expected", .{cat_abs});
    try std.Io.Dir.createDirPath(.cwd(), io, exp_abs);
    try std.Io.Dir.writeFile(.cwd(), io, .{
        .sub_path = try std.fmt.allocPrint(a, "{s}/elsewhere.sx", .{cat_abs}),
        .data = "main :: () -> i32 { 0 }\n",
    });
    try std.Io.Dir.writeFile(.cwd(), io, .{
        .sub_path = try std.fmt.allocPrint(a, "{s}/elsewhere.exit", .{exp_abs}),
        .data = "0\n",
    });
    const off_host = if (builtin.os.tag == .macos) "linux" else "macos";
    try std.Io.Dir.writeFile(.cwd(), io, .{
        .sub_path = try std.fmt.allocPrint(a, "{s}/elsewhere.build", .{exp_abs}),
        .data = try std.fmt.allocPrint(a, "{{\"host_os\": \"{s}\"}}\n", .{off_host}),
    });

    var failures: std.ArrayList([]const u8) = .empty;
    defer failures.deinit(std.testing.allocator);

    const matched = try sweepRoot(std.testing.allocator, io, corpus_abs, "corpus/gated/elsewhere.sx", .verify, .quiet, &failures, .{});
    try std.testing.expectEqual(@as(usize, 1), matched.selected);
    try std.testing.expectEqual(@as(usize, 0), matched.ran);
    try std.testing.expect(failures.items.len == 0);

    const unmatched = try sweepRoot(std.testing.allocator, io, corpus_abs, "corpus/gated/absent.sx", .verify, .quiet, &failures, .{});
    try std.testing.expectEqual(@as(usize, 0), unmatched.selected);
}

test "sweepRoot: an example with no snapshots fails a verify and an unnamed update sweep; a module in a subdirectory is not an example" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = test_io();

    const repo_root = std.fs.path.dirname(corpus_paths.examples_dir) orelse ".";
    const run_dir = try RunDir.prepare(a, io, repo_root);
    defer run_dir.release(a, io, repo_root);
    const root = try SandboxPath.own(a, "corpus-goldenless-root", .{});
    const root_abs = try root.abs(a, repo_root);
    defer root.remove(a, io, repo_root);

    const corpus_abs = try std.fmt.allocPrint(a, "{s}/corpus", .{root_abs});
    try std.Io.Dir.createDirPath(.cwd(), io, try std.fmt.allocPrint(a, "{s}/cat/expected", .{corpus_abs}));
    try std.Io.Dir.createDirPath(.cwd(), io, try std.fmt.allocPrint(a, "{s}/cat/bare", .{corpus_abs}));
    const files = [_][2][]const u8{
        .{ "cat/pinned.sx", "main :: () -> i32 { 0 }\n" },
        .{ "cat/expected/pinned.exit", "0\n" },
        .{ "cat/expected/pinned.stdout", "" },
        .{ "cat/expected/pinned.stderr", "" },
        .{ "cat/bare.sx", "main :: () -> i32 { 0 }\n" },
        .{ "cat/bare/helper.sx", "helper :: () -> i32 { 0 }\n" },
    };
    for (files) |f| try std.Io.Dir.writeFile(.cwd(), io, .{
        .sub_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ corpus_abs, f[0] }),
        .data = f[1],
    });

    for ([_]Mode{ .verify, .update }) |mode| {
        var failures: std.ArrayList([]const u8) = .empty;
        defer failures.deinit(std.testing.allocator);
        defer for (failures.items) |f| std.testing.allocator.free(f);

        const sweep = try sweepRoot(std.testing.allocator, io, corpus_abs, "", mode, .quiet, &failures, .{});
        try std.testing.expectEqual(@as(usize, 2), sweep.selected);
        try std.testing.expectEqual(@as(usize, 1), failures.items.len);
        try std.testing.expectEqualStrings("corpus/cat/bare.sx\nbare: corpus/cat/bare.sx has no snapshots — record them with `zig build test -Dupdate-goldens -Dname=corpus/cat/bare.sx` or delete it; a module an example imports lives in a subdirectory\n  run it again: zig build test-corpus -Dname=corpus/cat/bare.sx", failures.items[0]);
    }
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.access(.cwd(), io, try std.fmt.allocPrint(a, "{s}/cat/expected/bare.exit", .{corpus_abs}), .{}));
}

test "sweepRoot: an example whose JIT fails and that `sx run` builds AOT in its place fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = test_io();

    const repo_root = std.fs.path.dirname(corpus_paths.examples_dir) orelse ".";
    const run_dir = try RunDir.prepare(a, io, repo_root);
    defer run_dir.release(a, io, repo_root);
    const root = try SandboxPath.own(a, "corpus-jit-fail-root", .{});
    const root_abs = try root.abs(a, repo_root);
    defer root.remove(a, io, repo_root);

    const corpus_abs = try std.fmt.allocPrint(a, "{s}/corpus", .{root_abs});
    try std.Io.Dir.createDirPath(.cwd(), io, try std.fmt.allocPrint(a, "{s}/cat/expected", .{corpus_abs}));
    const files = [_][2][]const u8{
        .{ "cat/unresolved.sx", "libc :: @library \"c\";\nsx_corpus_symbol_no_library_holds :: () -> i32 @extern(libc);\n\nmain :: () -> i32 {\n    sx_corpus_symbol_no_library_holds()\n}\n" },
        .{ "cat/expected/unresolved.exit", "1\n" },
        .{ "cat/expected/unresolved.stdout", "" },
        .{ "cat/expected/unresolved.stderr", "" },
    };
    for (files) |f| try std.Io.Dir.writeFile(.cwd(), io, .{
        .sub_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ corpus_abs, f[0] }),
        .data = f[1],
    });

    var failures: std.ArrayList([]const u8) = .empty;
    defer failures.deinit(std.testing.allocator);
    defer for (failures.items) |f| std.testing.allocator.free(f);

    const sweep = try sweepRoot(std.testing.allocator, io, corpus_abs, "", .verify, .quiet, &failures, .{});
    try std.testing.expectEqual(@as(usize, 1), sweep.ran);
    try std.testing.expectEqual(@as(usize, 1), failures.items.len);
    try std.testing.expect(std.mem.indexOf(u8, failures.items[0], "unresolved: the JIT failed and `sx run` fell back to an AOT build\n") != null);
}

test "sweepRoot: an example whose JIT fails and whose AOT build exits non-zero fails" {
    // libc.so.6 exports pthread_atfork only as a non-default version, which
    // the JIT does not find. The link takes it from libc_nonshared.a.
    if (!@import("builtin").target.isGnuLibC()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = test_io();

    const repo_root = std.fs.path.dirname(corpus_paths.examples_dir) orelse ".";
    const run_dir = try RunDir.prepare(a, io, repo_root);
    defer run_dir.release(a, io, repo_root);
    const root = try SandboxPath.own(a, "corpus-jit-fail-exit-root", .{});
    const root_abs = try root.abs(a, repo_root);
    defer root.remove(a, io, repo_root);

    const corpus_abs = try std.fmt.allocPrint(a, "{s}/corpus", .{root_abs});
    try std.Io.Dir.createDirPath(.cwd(), io, try std.fmt.allocPrint(a, "{s}/cat/expected", .{corpus_abs}));
    const files = [_][2][]const u8{
        .{ "cat/atfork.sx", "libc :: @library \"c\";\npthread_atfork :: (prepare: *void, parent: *void, child: *void) -> i32 @extern(libc);\n\nmain :: () -> i32 {\n    _ = pthread_atfork(null, null, null);\n    3\n}\n" },
        .{ "cat/expected/atfork.exit", "3\n" },
        .{ "cat/expected/atfork.stdout", "" },
        .{ "cat/expected/atfork.stderr", "" },
    };
    for (files) |f| try std.Io.Dir.writeFile(.cwd(), io, .{
        .sub_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ corpus_abs, f[0] }),
        .data = f[1],
    });

    var failures: std.ArrayList([]const u8) = .empty;
    defer failures.deinit(std.testing.allocator);
    defer for (failures.items) |f| std.testing.allocator.free(f);

    const sweep = try sweepRoot(std.testing.allocator, io, corpus_abs, "", .verify, .quiet, &failures, .{});
    try std.testing.expectEqual(@as(usize, 1), sweep.ran);
    try std.testing.expectEqual(@as(usize, 1), failures.items.len);
    try std.testing.expect(std.mem.indexOf(u8, failures.items[0], "atfork: the JIT failed and `sx run` fell back to an AOT build\n") != null);
}

test "sweepRoot: a fail_fast sweep runs no example after its first failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = test_io();

    const repo_root = std.fs.path.dirname(corpus_paths.examples_dir) orelse ".";
    const run_dir = try RunDir.prepare(a, io, repo_root);
    defer run_dir.release(a, io, repo_root);
    const root = try SandboxPath.own(a, "corpus-fail-fast-root", .{});
    const root_abs = try root.abs(a, repo_root);
    defer root.remove(a, io, repo_root);

    const corpus_abs = try std.fmt.allocPrint(a, "{s}/corpus", .{root_abs});
    try std.Io.Dir.createDirPath(.cwd(), io, try std.fmt.allocPrint(a, "{s}/cat/expected", .{corpus_abs}));
    for ([_][]const u8{ "first", "second" }) |name| {
        const files = [_][2][]const u8{
            .{ try std.fmt.allocPrint(a, "cat/{s}.sx", .{name}), "main :: () -> i32 { 3 }\n" },
            .{ try std.fmt.allocPrint(a, "cat/expected/{s}.exit", .{name}), "0\n" },
            .{ try std.fmt.allocPrint(a, "cat/expected/{s}.stdout", .{name}), "" },
            .{ try std.fmt.allocPrint(a, "cat/expected/{s}.stderr", .{name}), "" },
        };
        for (files) |f| try std.Io.Dir.writeFile(.cwd(), io, .{
            .sub_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ corpus_abs, f[0] }),
            .data = f[1],
        });
    }

    var failures: std.ArrayList([]const u8) = .empty;
    defer failures.deinit(std.testing.allocator);
    defer for (failures.items) |f| std.testing.allocator.free(f);

    const sweep = try sweepRoot(std.testing.allocator, io, corpus_abs, "", .verify, .quiet, &failures, .{ .jobs = 1, .fail_fast = true });
    try std.testing.expectEqual(@as(usize, 1), sweep.ran);
    try std.testing.expectEqual(@as(usize, 1), sweep.not_run);
    try std.testing.expectEqual(@as(usize, 1), failures.items.len);
}

test "sweepRoot: ir_expect and ir_forbid hold the IR of an example to byte strings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = test_io();

    const repo_root = std.fs.path.dirname(corpus_paths.examples_dir) orelse ".";
    const run_dir = try RunDir.prepare(a, io, repo_root);
    defer run_dir.release(a, io, repo_root);
    const root = try SandboxPath.own(a, "corpus-ir-assert-root", .{});
    const root_abs = try root.abs(a, repo_root);
    defer root.remove(a, io, repo_root);

    const corpus_abs = try std.fmt.allocPrint(a, "{s}/corpus", .{root_abs});
    try std.Io.Dir.createDirPath(.cwd(), io, try std.fmt.allocPrint(a, "{s}/cat/expected", .{corpus_abs}));
    const files = [_][2][]const u8{
        .{ "cat/held.sx", "main :: () -> i32 { 0 }\n" },
        .{ "cat/expected/held.build", "{ \"ir_expect\": [\"define i32 @main(\"], \"ir_forbid\": [\"load volatile\"] }\n" },
        .{ "cat/expected/held.exit", "0\n" },
        .{ "cat/expected/held.stdout", "" },
        .{ "cat/expected/held.stderr", "" },
        .{ "cat/broken.sx", "main :: () -> i32 { 0 }\n" },
        .{ "cat/expected/broken.build", "{ \"ir_expect\": [\"load volatile\"], \"ir_forbid\": [\"define i32 @main(\"] }\n" },
        .{ "cat/expected/broken.exit", "0\n" },
        .{ "cat/expected/broken.stdout", "" },
        .{ "cat/expected/broken.stderr", "" },
    };
    for (files) |f| try std.Io.Dir.writeFile(.cwd(), io, .{
        .sub_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ corpus_abs, f[0] }),
        .data = f[1],
    });

    var failures: std.ArrayList([]const u8) = .empty;
    defer failures.deinit(std.testing.allocator);
    defer for (failures.items) |f| std.testing.allocator.free(f);

    const sweep = try sweepRoot(std.testing.allocator, io, corpus_abs, "", .verify, .quiet, &failures, .{});
    try std.testing.expectEqual(@as(usize, 2), sweep.ran);
    try std.testing.expectEqual(@as(usize, 1), failures.items.len);
    try std.testing.expectEqualStrings(
        \\corpus/cat/broken.sx
        \\broken:
        \\  IR: lacks 'load volatile'
        \\  IR: holds 'define i32 @main(', which `ir_forbid` excludes
        \\  run it again: zig build test-corpus -Dname=corpus/cat/broken.sx
    , failures.items[0]);
}

test "sweepRoot update: a named example with no snapshots records them; a matching snapshot keeps its bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = test_io();

    const repo_root = std.fs.path.dirname(corpus_paths.examples_dir) orelse ".";
    const run_dir = try RunDir.prepare(a, io, repo_root);
    defer run_dir.release(a, io, repo_root);
    const root = try SandboxPath.own(a, "corpus-update-root", .{});
    const root_abs = try root.abs(a, repo_root);
    defer root.remove(a, io, repo_root);

    const corpus_abs = try std.fmt.allocPrint(a, "{s}/corpus", .{root_abs});
    const pinned_exp = try std.fmt.allocPrint(a, "{s}/pinned/expected", .{corpus_abs});
    const fresh_dir = try std.fmt.allocPrint(a, "{s}/fresh", .{corpus_abs});
    try std.Io.Dir.createDirPath(.cwd(), io, pinned_exp);
    try std.Io.Dir.createDirPath(.cwd(), io, fresh_dir);
    const files = [_][2][]const u8{
        .{ "pinned/stale.sx", "main :: () -> i32 { 1 }\n" },
        .{ "pinned/expected/stale.exit", "0\n" },
        .{ "pinned/expected/stale.stdout", "" },
        .{ "pinned/expected/stale.stderr", "" },
        .{ "fresh/new.sx", "main :: () -> i32 { 3 }\n" },
    };
    for (files) |f| try std.Io.Dir.writeFile(.cwd(), io, .{
        .sub_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ corpus_abs, f[0] }),
        .data = f[1],
    });

    var failures: std.ArrayList([]const u8) = .empty;
    defer failures.deinit(std.testing.allocator);
    defer for (failures.items) |f| std.testing.allocator.free(f);

    const updated = try sweepRoot(std.testing.allocator, io, corpus_abs, "corpus/pinned/stale.sx,corpus/fresh/new.sx", .update, .quiet, &failures, .{});
    try std.testing.expectEqual(@as(usize, 2), updated.ran);
    try std.testing.expect(failures.items.len == 0);

    const snapshots = [_][2][]const u8{
        .{ "pinned/expected/stale.exit", "1\n" },
        .{ "pinned/expected/stale.stdout", "" },
        .{ "pinned/expected/stale.stderr", "" },
        .{ "fresh/expected/new.exit", "3\n" },
        .{ "fresh/expected/new.stdout", "\n" },
        .{ "fresh/expected/new.stderr", "\n" },
    };
    for (snapshots) |s| {
        const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ corpus_abs, s[0] });
        try std.testing.expectEqualStrings(s[1], try std.Io.Dir.readFileAlloc(.cwd(), io, path, a, .limited(MAX_OUTPUT)));
    }

    const verified = try sweepRoot(std.testing.allocator, io, corpus_abs, "", .verify, .quiet, &failures, .{});
    try std.testing.expectEqual(@as(usize, 2), verified.ran);
    try std.testing.expect(failures.items.len == 0);
}

test "sandbox: a declared output outside .sx-tmp is refused and never deleted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = test_io();

    // A corpus run deleted the repo root's untracked `assets/`.
    // Stand in for the repo root so the scenario is reproduced without writing
    // into the real one, and give it the same untracked content to lose.
    const repo_root = std.fs.path.dirname(corpus_paths.examples_dir) orelse ".";
    const run_dir = try RunDir.prepare(a, io, repo_root);
    defer run_dir.release(a, io, repo_root);
    const root = try SandboxPath.own(a, "sandbox-0391-root", .{});
    const root_abs = try root.abs(a, repo_root);
    defer root.remove(a, io, repo_root);
    const sentinel = "0391 untracked user content\x00\xff not a build output\n";
    const assets_abs = try std.fmt.allocPrint(a, "{s}/assets", .{root_abs});
    const canary_abs = try std.fmt.allocPrint(a, "{s}/canary.bin", .{assets_abs});
    try std.Io.Dir.createDirPath(.cwd(), io, assets_abs);
    try std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = canary_abs, .data = sentinel });

    // Every shape that resolves outside the sandbox: the repo root itself, a
    // sibling of it, an absolute path, a `..` hop back out, the sandbox root
    // (deleting it would take every other example's outputs with it), and a
    // directory whose name merely starts with the sandbox's.
    const escapes = [_][]const u8{
        "assets",
        "assets/canary.bin",
        "./assets",
        "../assets",
        "..",
        ".",
        "",
        "/",
        try std.fmt.allocPrint(a, "{s}/assets", .{root_abs}),
        ".sx-tmp/../assets",
        ".sx-tmp/./x.app",
        ".sx-tmp",
        ".sx-tmp/",
        ".sx-tmpish/x.app",
    };
    for (escapes) |bad| {
        try std.testing.expect(SandboxPath.parse(bad) == null);

        // The runner reports the sidecar and builds nothing — there is no
        // `SandboxPath` for the output, so nothing can reach `rm -rf`.
        const bundled = declaredOutputs(.{ .bundle = .{ .app = bad, .expect = &.{} } });
        try std.testing.expectEqualStrings(bad, bundled.escaped.?);
        try std.testing.expect(bundled.bundle_app == null);

        // Drive the cleanup the runner performs once a check is done. It
        // resolves to "nothing to delete" — the deletion the sidecar asked
        // for is the one that took `assets/` with it.
        if (bundled.bundle_app) |p| p.remove(a, io, root_abs);
    }

    const after = try std.Io.Dir.readFileAlloc(.cwd(), io, canary_abs, a, .limited(MAX_OUTPUT));
    try std.testing.expectEqualSlices(u8, sentinel, after);

    // A sandbox path is accepted, and the cleanup of an APK removes it — plus
    // the intermediates the APK bundler leaves beside it.
    const good = declaredOutputs(.{ .bundle = .{ .app = ".sx-tmp/x.app", .expect = &.{} } });
    try std.testing.expect(good.escaped == null);
    try std.testing.expectEqualStrings(".sx-tmp/x.app", good.bundle_app.?.rel);

    const apk = try SandboxPath.own(a, "x.apk", .{});
    const litter = [_]SandboxPath{ apk, try apk.suffixed(a, ".assets") };
    for (litter) |p| {
        const abs = try p.abs(a, root_abs);
        try std.Io.Dir.createDirPath(.cwd(), io, std.fs.path.dirname(abs).?);
        try std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = abs, .data = "apk" });
    }
    cleanupApk(a, io, root_abs, apk, try SandboxPath.own(a, "libsxapk_x.so", .{}));
    for (litter) |p| if (std.Io.Dir.access(.cwd(), io, try p.abs(a, root_abs), .{})) |_| return error.TestUnexpectedResult else |_| {};
}

test "parseBuildConfig: defaults, fields, unknown key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const empty = try parseBuildConfig(a, "{}");
    try std.testing.expect(!empty.aot);
    try std.testing.expect(empty.target == null);
    try std.testing.expect(!empty.self_contained);
    try std.testing.expect(!empty.serial);

    const aot = try parseBuildConfig(a, "{ \"aot\": true }");
    try std.testing.expect(aot.aot);
    try std.testing.expect(aot.target == null);

    const sc = try parseBuildConfig(a, "{ \"aot\": true, \"target\": \"macos\", \"self_contained\": true }");
    try std.testing.expect(sc.aot);
    try std.testing.expectEqualStrings("macos", sc.target.?);
    try std.testing.expect(sc.self_contained);

    const tgt = try parseBuildConfig(a, "{ \"target\": \"x86_64-linux\" }");
    try std.testing.expect(!tgt.aot);
    try std.testing.expectEqualStrings("x86_64-linux", tgt.target.?);

    const ser = try parseBuildConfig(a, "{ \"serial\": true }");
    try std.testing.expect(ser.serial);
    try std.testing.expect(!ser.aot);

    const bnd = try parseBuildConfig(a, "{ \"aot\": true, \"bundle\": { \"app\": \".sx-tmp/x.app\", \"expect\": [\"Contents/MacOS\", \"Contents/Info.plist\"] } }");
    try std.testing.expect(bnd.aot);
    try std.testing.expectEqualStrings(".sx-tmp/x.app", bnd.bundle.?.app);
    try std.testing.expectEqual(@as(usize, 2), bnd.bundle.?.expect.len);
    try std.testing.expectEqualStrings("Contents/Info.plist", bnd.bundle.?.expect[1]);

    const apk = try parseBuildConfig(a, "{ \"apk\": { \"bundle_id\": \"co.example.x\", \"expect\": [\"AndroidManifest.xml\", \"classes.dex\", \"lib/arm64-v8a/\"] } }");
    try std.testing.expect(apk.apk != null);
    try std.testing.expectEqualStrings("co.example.x", apk.apk.?.bundle_id);
    try std.testing.expectEqual(@as(usize, 3), apk.apk.?.expect.len);
    try std.testing.expectEqualStrings("lib/arm64-v8a/", apk.apk.?.expect[2]);

    // Unknown key is a loud error, not a silent ignore.
    try std.testing.expectError(error.UnknownField, parseBuildConfig(a, "{ \"bogus\": 1 }"));
}

test "hostMatchesTarget: host arch+os matches, cross-arch does not" {
    const arch = @tagName(builtin.cpu.arch);
    const os = @tagName(builtin.os.tag);

    // A triple built from the host's own arch + os must match.
    var buf: [64]u8 = undefined;
    const host_triple = std.fmt.bufPrint(&buf, "{s}-unknown-{s}", .{ arch, os }) catch unreachable;
    try std.testing.expect(hostMatchesTarget(host_triple));

    // A different arch never matches (same os).
    const other_arch = if (builtin.cpu.arch == .x86_64) "aarch64" else "x86_64";
    var buf2: [64]u8 = undefined;
    const cross = std.fmt.bufPrint(&buf2, "{s}-unknown-{s}", .{ other_arch, os }) catch unreachable;
    try std.testing.expect(!hostMatchesTarget(cross));

    // `arm64` normalizes to `aarch64`.
    try std.testing.expect(normalizeArch("arm64").len == "aarch64".len);
}

test "ir_only: valid cross-target example expects compile exit 0 and preserves runtime .exit" {
    try std.testing.expectEqual(@as(u32, 0), expectedExit(true, 42, ""));
    try std.testing.expectEqual(@as(u32, 1), expectedExit(true, 1, "error: bad"));
    try std.testing.expectEqual(@as(u32, 42), expectedExit(false, 42, ""));

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = test_io();

    const repo_root = std.fs.path.dirname(corpus_paths.examples_dir) orelse ".";
    const run_dir = try RunDir.prepare(a, io, repo_root);
    defer run_dir.release(a, io, repo_root);
    const root = try SandboxPath.own(a, "corpus-ironly-exit", .{});
    const root_abs = try root.abs(a, repo_root);
    defer root.remove(a, io, repo_root);

    const corpus_abs = try std.fmt.allocPrint(a, "{s}/corpus", .{root_abs});
    try std.Io.Dir.createDirPath(.cwd(), io, try std.fmt.allocPrint(a, "{s}/cat/expected", .{corpus_abs}));
    const files = [_][2][]const u8{
        .{ "cat/rt.sx", "main :: () -> i32 { 42 }\n" },
        .{ "cat/expected/rt.build", "{ \"target\": \"x86_64-windows-msvc\", \"compile_only\": true }\n" },
        .{ "cat/expected/rt.exit", "42\n" },
        .{ "cat/expected/rt.stdout", "\n" },
        .{ "cat/expected/rt.stderr", "\n" },
    };
    for (files) |f| try std.Io.Dir.writeFile(.cwd(), io, .{
        .sub_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ corpus_abs, f[0] }),
        .data = f[1],
    });

    var failures: std.ArrayList([]const u8) = .empty;
    defer failures.deinit(std.testing.allocator);
    defer for (failures.items) |f| std.testing.allocator.free(f);

    const verified = try sweepRoot(std.testing.allocator, io, corpus_abs, "", .verify, .quiet, &failures, .{});
    try std.testing.expectEqual(@as(usize, 1), verified.ran);
    try std.testing.expectEqual(@as(usize, 0), failures.items.len);

    const updated = try sweepRoot(std.testing.allocator, io, corpus_abs, "", .update, .quiet, &failures, .{});
    try std.testing.expectEqual(@as(usize, 1), updated.ran);
    try std.testing.expectEqual(@as(usize, 0), failures.items.len);

    const exit_path = try std.fmt.allocPrint(a, "{s}/cat/expected/rt.exit", .{corpus_abs});
    try std.testing.expectEqualStrings("42\n", try std.Io.Dir.readFileAlloc(.cwd(), io, exit_path, a, .limited(MAX_OUTPUT)));
}

test "self_contained: a cross-target AOT example links without executing and preserves .exit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = test_io();

    const repo_root = std.fs.path.dirname(corpus_paths.examples_dir) orelse ".";
    const run_dir = try RunDir.prepare(a, io, repo_root);
    defer run_dir.release(a, io, repo_root);
    const root = try SandboxPath.own(a, "corpus-self-contained-cross", .{});
    const root_abs = try root.abs(a, repo_root);
    defer root.remove(a, io, repo_root);

    const cross_target = if (builtin.os.tag == .macos) "x86_64-linux-musl" else "macos";
    const corpus_abs = try std.fmt.allocPrint(a, "{s}/corpus", .{root_abs});
    try std.Io.Dir.createDirPath(.cwd(), io, try std.fmt.allocPrint(a, "{s}/cat/expected", .{corpus_abs}));
    const build_json = try std.fmt.allocPrint(a, "{{ \"aot\": true, \"target\": \"{s}\", \"self_contained\": true }}\n", .{cross_target});
    const files = [_][2][]const u8{
        .{ "cat/cross.sx", "main :: () -> i32 { 42 }\n" },
        .{ "cat/expected/cross.build", build_json },
        .{ "cat/expected/cross.exit", "42\n" },
        .{ "cat/expected/cross.stdout", "runtime output\n" },
        .{ "cat/expected/cross.stderr", "\n" },
    };
    for (files) |f| try std.Io.Dir.writeFile(.cwd(), io, .{
        .sub_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ corpus_abs, f[0] }),
        .data = f[1],
    });

    var failures: std.ArrayList([]const u8) = .empty;
    defer failures.deinit(std.testing.allocator);
    defer for (failures.items) |f| std.testing.allocator.free(f);

    const verified = try sweepRoot(std.testing.allocator, io, corpus_abs, "", .verify, .quiet, &failures, .{});
    try std.testing.expectEqual(@as(usize, 1), verified.ran);
    try std.testing.expectEqual(@as(usize, 0), failures.items.len);

    const updated = try sweepRoot(std.testing.allocator, io, corpus_abs, "", .update, .quiet, &failures, .{});
    try std.testing.expectEqual(@as(usize, 1), updated.ran);
    try std.testing.expectEqual(@as(usize, 0), failures.items.len);

    const exit_path = try std.fmt.allocPrint(a, "{s}/cat/expected/cross.exit", .{corpus_abs});
    try std.testing.expectEqualStrings("42\n", try std.Io.Dir.readFileAlloc(.cwd(), io, exit_path, a, .limited(MAX_OUTPUT)));
}

/// True when the `--time` stage table at the end of `stderr_raw` contains
/// `stage` (e.g. "cache", "codegen"). Only the LAST table counts, matching
/// splitTimedStderr's split point.
fn timedStageRecorded(stderr_raw: []const u8, stage: []const u8) bool {
    const marker = "\n--- timing ---\n";
    const idx = std.mem.lastIndexOf(u8, stderr_raw, marker) orelse return false;
    var lines = std.mem.splitScalar(u8, stderr_raw[idx + marker.len ..], '\n');
    while (lines.next()) |line| {
        var it = std.mem.tokenizeAny(u8, line, " \t");
        const name = it.next() orelse continue;
        if (std.mem.eql(u8, name, stage)) return true;
    }
    return false;
}

test "an http example passes beside a concurrent run of itself" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = test_io();

    const repo_root = std.fs.path.dirname(corpus_paths.examples_dir) orelse ".";
    const run_dir = try RunDir.prepare(a, io, repo_root);
    defer run_dir.release(a, io, repo_root);
    const bin = try SandboxPath.own(a, "concurrent-http", .{});
    const bin_abs = try bin.abs(a, repo_root);
    defer bin.remove(a, io, repo_root);

    const built = try std.process.run(a, io, .{
        .argv = &.{ corpus_paths.sx_exe, "test", "--no-run", "-o", bin_abs, "library/modules/std/http/server.test.sx" },
        .cwd = .{ .path = repo_root },
        .timeout = deadline(io),
    });
    try std.testing.expectEqual(@as(u32, 0), termCode(built.term));

    var runs: [2]std.process.Child = undefined;
    for (&runs) |*r| r.* = try std.process.spawn(io, .{
        .argv = &.{ bin_abs, "--filter", "coreServer::" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    var terms: [2]std.process.Child.Term = undefined;
    for (&runs, &terms) |*r, *t| t.* = try r.wait(io);
    for (terms) |t| try std.testing.expectEqual(@as(u32, 0), termCode(t));
}

test "concurrent builds in one directory each link their own program" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = test_io();

    const repo_root = std.fs.path.dirname(corpus_paths.examples_dir) orelse ".";
    const run_dir = try RunDir.prepare(a, io, repo_root);
    defer run_dir.release(a, io, repo_root);
    var srcs: [2]SandboxPath = undefined;
    var bins: [2]SandboxPath = undefined;
    for (&srcs, &bins, 1..) |*s, *b, i| {
        s.* = try SandboxPath.own(a, "concurrent-build-{d}.sx", .{i});
        b.* = try SandboxPath.own(a, "concurrent-build-{d}", .{i});
    }
    defer for (srcs ++ bins) |p| p.remove(a, io, repo_root);

    for (srcs, 1..) |s, i| try std.Io.Dir.writeFile(.cwd(), io, .{
        .sub_path = try s.abs(a, repo_root),
        .data = try std.fmt.allocPrint(a, "main :: () -> i32 {{ return {d}; }}\n", .{i}),
    });

    var builds: [2]std.process.Child = undefined;
    for (&builds, srcs, bins) |*c, s, b| c.* = try std.process.spawn(io, .{
        .argv = &.{ corpus_paths.sx_exe, "build", s.rel, "-o", b.rel },
        .cwd = .{ .path = repo_root },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    for (&builds) |*c| try std.testing.expectEqual(@as(u32, 0), termCode(try c.wait(io)));

    for (bins, 1..) |b, i| {
        const ran = try std.process.run(a, io, .{
            .argv = &.{try b.abs(a, repo_root)},
            .timeout = deadline(io),
        });
        try std.testing.expectEqual(@as(u32, @intCast(i)), termCode(ran.term));
    }
}

test "an --emit-obj build leaves only the output and its object in the output directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = test_io();

    const repo_root = std.fs.path.dirname(corpus_paths.examples_dir) orelse ".";
    const run_dir = try RunDir.prepare(a, io, repo_root);
    defer run_dir.release(a, io, repo_root);
    const src = try SandboxPath.own(a, "emit-obj-wasm.sx", .{});
    const stub_emcc = try SandboxPath.own(a, "emit-obj-wasm-emcc", .{});
    const out_dir = try SandboxPath.own(a, "emit-obj-wasm", .{});
    defer for ([_]SandboxPath{ src, stub_emcc, out_dir }) |p| p.remove(a, io, repo_root);

    try std.Io.Dir.writeFile(.cwd(), io, .{
        .sub_path = try src.abs(a, repo_root),
        .data = "main :: () -> i32 { return 0; }\n",
    });
    try std.Io.Dir.writeFile(.cwd(), io, .{
        .sub_path = try stub_emcc.abs(a, repo_root),
        .data = "#!/bin/sh\nwhile [ \"$1\" != -o ]; do shift; done\n: > \"$2\"\n",
        .flags = .{ .permissions = .executable_file },
    });

    const out = try std.fmt.allocPrint(a, "{s}/index.html", .{out_dir.rel});
    const built = try std.process.run(a, io, .{
        .argv = &.{ corpus_paths.sx_exe, "build", "--target", "wasm", "--emit-obj", "--linker", try stub_emcc.abs(a, repo_root), src.rel, "-o", out },
        .cwd = .{ .path = repo_root },
        .timeout = deadline(io),
    });
    try std.testing.expectEqual(@as(u32, 0), termCode(built.term));

    var dir = try std.Io.Dir.openDirAbsolute(io, try out_dir.abs(a, repo_root), .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| try names.append(a, try a.dupe(u8, entry.name));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "index.html", "index.html.o" }), names.items);
}

test "object cache: second identical run hits, source edit invalidates" {
    const io = test_io();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const repo_root = std.fs.path.dirname(corpus_paths.examples_dir) orelse ".";
    const run_dir = try RunDir.prepare(a, io, repo_root);
    defer run_dir.release(a, io, repo_root);
    const fixture = try SandboxPath.own(a, "cache_mech_0336.sx", .{});
    const fixture_rel = fixture.rel;
    const fixture_abs = try fixture.abs(a, repo_root);
    defer fixture.remove(a, io, repo_root);

    const runFixture = struct {
        fn go(alloc: std.mem.Allocator, io_: std.Io, root: []const u8, rel: []const u8) !std.process.RunResult {
            return std.process.run(alloc, io_, .{
                .argv = &.{ corpus_paths.sx_exe, "run", rel, "--time", "--cache" },
                .cwd = .{ .path = root },
                .timeout = deadline(io_),
            });
        }
    }.go;

    // The fixture SOURCE embeds this process's pid: the object cache
    // (correctly) persists across suite runs, so a constant fixture would
    // hit on "run 1" — uniqueness guarantees the first run is cold.
    const pid_line = try std.fmt.allocPrint(a, "// pid {d}\n", .{std.c.getpid()});
    const src1 = try std.fmt.allocPrint(a, "{s}main :: () -> i32 {{ return 41; }}\n", .{pid_line});
    const src2 = try std.fmt.allocPrint(a, "{s}main :: () -> i32 {{ return 42; }}\n", .{pid_line});

    try std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = fixture_abs, .data = src1 });
    const r1 = try runFixture(a, io, repo_root, fixture_rel);
    try std.testing.expectEqual(@as(u32, 41), termCode(r1.term));
    try std.testing.expect(timedStageRecorded(r1.stderr, "codegen"));

    const r2 = try runFixture(a, io, repo_root, fixture_rel);
    try std.testing.expectEqual(@as(u32, 41), termCode(r2.term));
    try std.testing.expect(timedStageRecorded(r2.stderr, "cache"));
    try std.testing.expect(!timedStageRecorded(r2.stderr, "codegen"));

    // A source edit rotates the key: codegen again, and the NEW result runs.
    try std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = fixture_abs, .data = src2 });
    const r3 = try runFixture(a, io, repo_root, fixture_rel);
    try std.testing.expectEqual(@as(u32, 42), termCode(r3.term));
    try std.testing.expect(timedStageRecorded(r3.stderr, "codegen"));
}

test "object cache: a --compile-only run stores the object and runs nothing" {
    const io = test_io();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const repo_root = std.fs.path.dirname(corpus_paths.examples_dir) orelse ".";
    const run_dir = try RunDir.prepare(a, io, repo_root);
    defer run_dir.release(a, io, repo_root);
    const fixture = try SandboxPath.own(a, "compile-only-warms.sx", .{});
    defer fixture.remove(a, io, repo_root);

    // The pid makes the first compile a miss: the cache outlives the run.
    try std.Io.Dir.writeFile(.cwd(), io, .{
        .sub_path = try fixture.abs(a, repo_root),
        .data = try std.fmt.allocPrint(a, "// pid {d}\nmain :: () -> i32 {{ return 41; }}\n", .{std.c.getpid()}),
    });
    const warm = try std.process.run(a, io, .{
        .argv = &.{ corpus_paths.sx_exe, "run", fixture.rel, "--time", "--cache", "--compile-only" },
        .cwd = .{ .path = repo_root },
        .timeout = deadline(io),
    });
    try std.testing.expectEqual(@as(u32, 0), termCode(warm.term));
    try std.testing.expect(timedStageRecorded(warm.stderr, "codegen"));
    try std.testing.expect(!timedStageRecorded(warm.stderr, "jit"));

    const ran = try std.process.run(a, io, .{
        .argv = &.{ corpus_paths.sx_exe, "run", fixture.rel, "--time", "--cache" },
        .cwd = .{ .path = repo_root },
        .timeout = deadline(io),
    });
    try std.testing.expectEqual(@as(u32, 41), termCode(ran.term));
    try std.testing.expect(timedStageRecorded(ran.stderr, "cache"));
}

test "object cache: a compile that reaches the host is never served" {
    const io = test_io();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const repo_root = std.fs.path.dirname(corpus_paths.examples_dir) orelse ".";
    for (0..2) |_| {
        const r = try std.process.run(a, io, .{
            .argv = &.{ corpus_paths.sx_exe, "run", "examples/comptime/2941-comptime-type-function-output-prints-on-every-run.sx", "--time", "--cache" },
            .cwd = .{ .path = repo_root },
            .timeout = deadline(io),
        });
        try std.testing.expectEqual(@as(u32, 0), termCode(r.term));
        try std.testing.expectEqualStrings("building Boxed\n42\n", r.stdout);
        try std.testing.expect(!timedStageRecorded(r.stderr, "cache"));
    }
}

test "object cache: a hit runs the C unit and the @run of a taken module-scope inline if branch" {
    const io = test_io();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const repo_root = std.fs.path.dirname(corpus_paths.examples_dir) orelse ".";
    var r: std.process.RunResult = undefined;
    for (0..2) |_| {
        r = try std.process.run(a, io, .{
            .argv = &.{ corpus_paths.sx_exe, "run", "examples/cimport/a-cached-run-takes-the-c-unit-and-the-run-of-a-taken-inline-if-branch.sx", "--time", "--cache" },
            .cwd = .{ .path = repo_root },
            .timeout = deadline(io),
        });
        try std.testing.expectEqual(@as(u32, 0), termCode(r.term));
        try std.testing.expectEqualStrings("--- build done ---\n3\n", r.stdout);
        try std.testing.expectEqualStrings("", splitTimedStderr(r.stderr).body);
    }
    try std.testing.expect(timedStageRecorded(r.stderr, "cache"));
}

test "splitTimedStderr: table stripped, jit stage parsed, body preserved" {
    // Program stderr + timing table suffix (the `sx run --time` shape).
    const with_table = "warning: something\n\n--- timing ---\n  read          0.2 ms\n  parse         1.0 ms\n  jit          42.5 ms\n  total        43.7 ms\n";
    const split = splitTimedStderr(with_table);
    try std.testing.expectEqualStrings("warning: something\n", split.body);
    try std.testing.expectEqual(@as(?u64, 42_500_000), split.jit_ns);

    // No table (compile error / crash): whole stderr is the body.
    const plain = "error: unknown type 'x'\n";
    const none = splitTimedStderr(plain);
    try std.testing.expectEqualStrings(plain, none.body);
    try std.testing.expect(none.jit_ns == null);

    // A program-printed lookalike earlier in the stream stays in the body —
    // only the LAST marker splits.
    const tricky = "fake\n--- timing ---\nnot really\n\n--- timing ---\n  jit           1.0 ms\n  total         1.5 ms\n";
    const t = splitTimedStderr(tricky);
    try std.testing.expectEqualStrings("fake\n--- timing ---\nnot really\n", t.body);
    try std.testing.expectEqual(@as(?u64, 1_000_000), t.jit_ns);

    // The table of a JIT that failed and fell back to AOT names `jit-fail`.
    const jf = "\n--- timing ---\n  jit-fail      0.1 ms\n  total         9.9 ms\n";
    const j = splitTimedStderr(jf);
    try std.testing.expectEqualStrings("", j.body);
    try std.testing.expect(j.jit_ns == null);
    try std.testing.expect(j.jit_failed);
    try std.testing.expect(!split.jit_failed);
}

test "partitionQueues orders heavy AOT, AOT, and heavy tiers first, caps http, and puts serial AOT and JIT items in the pool too" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const items = [_]Item{
        .{ .source_dir = "", .rel_prefix = "examples/basic", .exp_dir = "", .name = "norm", .named = false, .cfg = .{}, .cfg_error = null },
        .{ .source_dir = "", .rel_prefix = "examples/ui", .exp_dir = "", .name = "heavy", .named = false, .cfg = .{}, .cfg_error = null },
        .{ .source_dir = "", .rel_prefix = "examples/http", .exp_dir = "", .name = "http_jit", .named = false, .cfg = .{}, .cfg_error = null },
        .{ .source_dir = "", .rel_prefix = "examples/std", .exp_dir = "", .name = "ser_jit", .named = false, .cfg = .{ .serial = true }, .cfg_error = null },
        .{ .source_dir = "", .rel_prefix = "examples/types", .exp_dir = "", .name = "ser_aot", .named = false, .cfg = .{ .aot = true, .serial = true }, .cfg_error = null },
        .{ .source_dir = "", .rel_prefix = "examples/http", .exp_dir = "", .name = "http_aot", .named = false, .cfg = .{ .aot = true, .serial = true }, .cfg_error = null },
    };

    const q = try partitionQueues(a, &items);
    try std.testing.expectEqualSlices(usize, &.{ 5, 4, 1, 0, 3 }, q.parallel);
    try std.testing.expectEqualSlices(usize, &.{2}, q.capped);
    try std.testing.expectEqualSlices(usize, &.{ 3, 4, 5 }, q.serial);

    const io = test_io();
    const permits = httpRunSlots();
    try std.testing.expect(permits >= 1 and permits <= 8);
    var slots: RunSlots = .{ .permits = permits };
    for (0..permits) |_| try std.testing.expect(slots.tryAcquire(io));
    try std.testing.expect(!slots.tryAcquire(io));
    slots.release(io);
    try std.testing.expect(slots.tryAcquire(io));
    for (0..permits) |_| slots.release(io);
    try std.testing.expectEqual(permits, slots.permits);
}

test "serial AOT examples build in the parallel pool and execute in the serial tail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = test_io();

    const repo_root = std.fs.path.dirname(corpus_paths.examples_dir) orelse ".";
    const run_dir = try RunDir.prepare(a, io, repo_root);
    defer run_dir.release(a, io, repo_root);
    const root = try SandboxPath.own(a, "corpus-serial-aot-root", .{});
    const root_abs = try root.abs(a, repo_root);
    defer root.remove(a, io, repo_root);

    const corpus_abs = try std.fmt.allocPrint(a, "{s}/corpus", .{root_abs});
    try std.Io.Dir.createDirPath(.cwd(), io, try std.fmt.allocPrint(a, "{s}/cat/expected", .{corpus_abs}));
    const cross_target = if (builtin.os.tag == .windows) "aarch64-apple-macos" else "x86_64-windows-msvc";
    const cross_build = try std.fmt.allocPrint(
        a,
        "{{ \"aot\": true, \"serial\": true, \"target\": \"{s}\", \"compile_only\": true }}\n",
        .{cross_target},
    );
    const files = [_][2][]const u8{
        .{ "cat/serial_aot_ok.sx", "main :: () -> i32 { 7 }\n" },
        .{ "cat/expected/serial_aot_ok.build", "{ \"aot\": true, \"serial\": true }\n" },
        .{ "cat/expected/serial_aot_ok.exit", "0\n" },
        .{ "cat/expected/serial_aot_ok.stdout", "" },
        .{ "cat/expected/serial_aot_ok.stderr", "" },
        .{ "cat/expected/serial_aot_ok.ir", "stale\n" },
        .{ "cat/serial_aot_cross.sx", "main :: () -> i32 { 42 }\n" },
        .{ "cat/expected/serial_aot_cross.build", cross_build },
        .{ "cat/expected/serial_aot_cross.exit", "42\n" },
        .{ "cat/expected/serial_aot_cross.stdout", "" },
        .{ "cat/expected/serial_aot_cross.stderr", "" },
    };
    for (files) |f| try std.Io.Dir.writeFile(.cwd(), io, .{
        .sub_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ corpus_abs, f[0] }),
        .data = f[1],
    });

    var failures: std.ArrayList([]const u8) = .empty;
    defer failures.deinit(std.testing.allocator);
    defer for (failures.items) |f| std.testing.allocator.free(f);

    const updated = try sweepRoot(std.testing.allocator, io, corpus_abs, "", .update, .quiet, &failures, .{});
    try std.testing.expectEqual(@as(usize, 2), updated.selected);
    try std.testing.expectEqual(@as(usize, 2), updated.ran);
    try std.testing.expectEqual(@as(usize, 0), failures.items.len);

    const ok_exit = try std.Io.Dir.readFileAlloc(.cwd(), io, try std.fmt.allocPrint(a, "{s}/cat/expected/serial_aot_ok.exit", .{corpus_abs}), a, .limited(MAX_OUTPUT));
    try std.testing.expectEqualStrings("7\n", ok_exit);
    const ok_ir = try std.Io.Dir.readFileAlloc(.cwd(), io, try std.fmt.allocPrint(a, "{s}/cat/expected/serial_aot_ok.ir", .{corpus_abs}), a, .limited(MAX_OUTPUT));
    try std.testing.expect(!std.mem.eql(u8, "stale\n", ok_ir));
    const cross_exit = try std.Io.Dir.readFileAlloc(.cwd(), io, try std.fmt.allocPrint(a, "{s}/cat/expected/serial_aot_cross.exit", .{corpus_abs}), a, .limited(MAX_OUTPUT));
    try std.testing.expectEqualStrings("42\n", cross_exit);

    const verified = try sweepRoot(std.testing.allocator, io, corpus_abs, "", .verify, .quiet, &failures, .{});
    try std.testing.expectEqual(@as(usize, 2), verified.selected);
    try std.testing.expectEqual(@as(usize, 2), verified.ran);
    try std.testing.expectEqual(@as(usize, 0), failures.items.len);
}
