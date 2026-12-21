# Debugging SX programs

Use an error return trace to see where an error originated and which calls
propagated it. Use a debugger to stop at a source line and inspect the call
stack. The trace and the debugger both use source locations from the compiler.

## Source stepping

Build with the LLVM backend and keep the object file.

```sh
sx build --backend llvm --emit-obj --opt 0 main.sx -o app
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

The [driver](../compiler/driver/cli.sx) selects optimization level 2 for
`sx build` by default. With `--emit-obj` it selects level 0 unless you set
`--opt`. Levels 0 and 1 enable debug information. The LLVM backend writes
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

On hosted LLVM builds at optimization level 0 or 1, the compiler records
a frame at a `raise` and on the failure path of a `try`. A `catch` handler
can read the trace before it clears. The standard library provides
[`trace.toString` and `trace.printCurrent`](../library/modules/std/trace.sx).
A failure that escapes `main` goes to `sx_trace_report_unhandled` in the
[C runtime](../library/vendors/sx_trace_runtime/sx_trace.c).

```text
error return trace (most recent call last):
  parse at parse.sx:12:5
  run at main.sx:20:9
```

The runtime keeps the newest 32 frames. It prints them in the order they
were added and marks a truncated trace. Each thread has a default ring.
A scheduler can use `sx_trace_swap` to keep the ring with a fiber when
execution moves between threads.

### Implementation

- [Semantic analysis](../compiler/sema/ctx.sx) emits the `trace_frame`
  instruction and the calls that push and clear frames. The driver disables
  the trace runtime for freestanding targets and explicit native builds.
- [LLVM lowering](../compiler/backend/llvm/ops.sx) resolves the source span
  with `traceFrameInfo` and stores the file, line, column, function and
  source line in the program. The runtime can print the trace without
  source files, debug symbols or a debugger.
- [Compile-time evaluation](../compiler/sema/comptime.sx) keeps its own
  frame records and uses indices into that table. A compile-time trace
  needs no pointers into a target executable.

Keep the layout in `emitTraceFrame`, `trace.Frame` and the C runtime's
`SxFrame` in sync. The ring stores opaque frame values.
