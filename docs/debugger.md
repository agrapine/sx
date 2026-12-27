# Debugging SX programs

Use an error return trace to see where an error originated and which calls
propagated it. Use a debugger to stop at a source line and inspect the call
stack. The trace and the debugger both use source locations from the compiler.

## Source stepping

Build with the LLVM backend and keep the object file.

```sh
sx build --backend llvm --emit-obj --opt debug main.sx -o app
lldb ./app
```

Set a breakpoint on an executable line in the program.

```text
(lldb) breakpoint set --file main.sx --line 5
(lldb) run
(lldb) next
(lldb) bt
```

On macOS, the debug map in the executable points to the object file. Keep
`app.o` at its original path. To move the program or remove that file, first
collect its debug information with `dsymutil app -o app.dSYM`. On Linux,
the linker includes the debug information in the executable.

The [driver](../compiler/driver/cli.sx) compiles at `--opt debug` by default.
`--opt debug` and `--opt 1` enable debug information. The LLVM backend writes
DWARF metadata for the compilation unit, source files, functions and
instruction locations in [debug.sx](../compiler/backend/llvm/debug.sx).
The native backend does not support `--emit-obj`.

### iOS

For a simulator build use `--target ios-sim --emit-obj`. The
[stepping check](../tests/debug_stepping_smoke.sh) uses an already running
simulator. It also checks native macOS breakpoints and backtraces. Run
`SX_BIN=/path/to/sx bash tests/debug_stepping_smoke.sh` from the repository root.

For a physical device, build with `--target ios --emit-obj`. Use
`dsymutil` on the executable to make the matching dSYM before removing
the object file. Sign the app with a development provisioning profile that
permits debugging. Install it with Xcode or `xcrun devicectl device install app`.
Keep the dSYM on the development Mac for the attached debugger.

## Error return traces

Where `flags.traces` is on, the compiler records a frame at a `raise` and on
the failure path of a `try`. The flag is on for `debug` and `shield` and off
for `performance`. A `catch` handler can read the trace before it clears. The
standard library provides
[`trace.toString` and `trace.printCurrent`](../library/modules/std/trace.sx).
A failure that escapes `main` goes to `trace.reportUnhandled` of the same
module. With the flag off it prints only its first line.

```text
error return trace (most recent call last):
  parse at parse.sx:12:5
  run at main.sx:20:9
```

A ring keeps the newest 32 frames. It prints them in the order they were added
and marks a truncated trace. `context.errorFrames` points to the ring in force.
`main`, each thread of the standard library and each fiber have a ring of
their own, so a fiber keeps its trace when it moves to another thread.

An `@abi(.c)` function starts with no ring and records nothing. A callback that
needs the frames of its caller carries the context in its handle and pushes it:

```sx
onEvent :: (raw: *void) @abi(.c) {
  h := raw as *Handle;
  push h.ctx { run(h) catch { trace.printCurrent(); }; }
}
```

A thread that gets a saved context pushes it with a ring of its own. Threads
that share one ring mix their traces.

```sx
entry :: (raw: *void) -> *void @abi(.c) {
  job := raw as *Job;
  ring : trace.TaskRing = .{};
  push trace.withRing(job.ctx, *ring) {
    run(job) catch { trace.printCurrent(); };
  }
  return null;
}
```

A saved context points to the ring and the allocator of its task. Push it only
while that task runs.

### Implementation

- [Semantic analysis](../compiler/sema/decl.sx) emits the `trace_frame`
  instruction and the calls to `trace.record` and `trace.clear`. The entry of
  the program puts the ring of `main` in force.
- [LLVM lowering](../compiler/backend/llvm/ops.sx) and the
  [native backend](../compiler/backend/native/layout.sx) store the file, line,
  column, function and source line of each push site in the program. The
  program prints the trace without source files, debug symbols or a debugger.
- [Compile-time evaluation](../compiler/sema/comptime.sx) records frames with
  the flag on or off. A frame is an index into its own table.

Keep the layout in `emitTraceFrame`, `placeTraceFrames` and `trace.Frame` in
sync. The ring stores opaque frame values.
