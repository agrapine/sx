# sx

A programming language with compile-time execution, generics, closures,
interfaces, and an LLVM backend — compiled to native code.

[Install SX from source](#building-sx) · [Run a program](#usage) · [Language specification](specs.md)

## At a Glance

```sx
@import "modules/std.sx";
@import "modules/std/math.sx";

Point :: struct {
    x, y: i32;
    magnitude :: (self: *@This()) -> f32 {
        x := self.x as f32;
        y := self.y as f32;
        return math.sqrt(x * x + y * y);
    }
}

main :: () {
    p := Point{ x = 3, y = 4 };
    print("point: {}, magnitude: {}\n", p, p.magnitude());
}
```

- `name :: value` constants, `name := value` variables
- LLVM native code; `@run` / `@insert` / `@error` at compile time
- Monomorphized generics, first-class closures, interface polymorphism
- Pattern matching, C interop (`@extern` / `@export` / `@import c`), inline `asm`
- Colorblind async (cooperative fibers, no function coloring)
- Targets: macOS (ARM64, x86_64), Linux (x86_64, ARM64), Windows (x86_64), WebAssembly. The compiler runs on macOS, Linux and Windows x86_64. Windows on aarch64 builds, and no check runs a program there.

## Usage

```sh
sx run file.sx           # compile and run
sx build file.sx         # compile to binary
sx build file.sx -o out  # compile with output path
sx build file.sx --opt performance  # compile for release
sx test [paths...]       # discover and run @test blocks
sx ir file.sx            # emit LLVM IR
sx lsp                   # start language server
```

```
--target <triple>   macos, linux, win64, wasm (or a full triple)
--opt <level>       debug (default), shield, performance, or 0 to 3
--flag <name>=<v>   set an @flag constant of the program to true or false
--flags             with sx build: list each @flag constant with its value and
                    its place, and write no output file
--cpu <name>        LLVM CPU name, or native for the host CPU
-o <path>           output path
```

## Building SX

The compiler lives at **`bin/sx`** and finds the standard library in
`library/` beside `bin/`. Keep both directories together. On Linux, install
the tools first. Then get the source and choose one build below.

### Tools on Linux

On Debian 12 or later, or Ubuntu 22.04 or later, run these commands as root
(`sudo -s` or `su -`). LLVM 22 comes from [apt.llvm.org](https://apt.llvm.org/).

```sh
apt-get update
apt-get install -y ca-certificates curl file git
. /etc/os-release
mkdir -p /etc/apt/keyrings
curl -fsSL https://apt.llvm.org/llvm-snapshot.gpg.key -o /etc/apt/keyrings/llvm.asc
echo "deb [signed-by=/etc/apt/keyrings/llvm.asc] https://apt.llvm.org/$VERSION_CODENAME/ llvm-toolchain-$VERSION_CODENAME-22 main" \
    > /etc/apt/sources.list.d/llvm.list
apt-get update
apt-get install -y clang-22 llvm-22
```

On another Linux, install these tools. The versions are those of a build on
Debian 13. Only LLVM needs a specific version.

| Tool | Version |
|---|---|
| Clang, and `opt` of LLVM | 22 (22.1.8) |
| C library with its headers | glibc 2.41 |
| Libraries of GCC (`libgcc`) | 14.2 |
| Linker: GNU Binutils | 2.44 |
| Bash | 5.2 |
| `cmp`: GNU Diffutils | 3.10 |
| `sha256sum`: GNU Coreutils | 9.7 |
| `awk`: mawk or GNU Awk | mawk 1.3.4 |
| `file` | 5.46 |
| Git | 2.47 |

SX and the build script look for `clang` and `opt` in
`/usr/lib/llvm-22/bin`, then for `clang-22` and `opt-22` on `PATH`. For
another place, set `CLANG` and `LLVM_OPT` to the paths of the two programs.

### Get the source

```sh
git clone https://git.swipelab.com/sx/sx.git
cd sx
```

### Linux from source

On x86_64 or ARM64, the bootstrap starts from the source in
[`bootstrap/`](bootstrap/) and compares two successive compiler builds.

```sh
bash scripts/build-selfhost.sh
```

The build uses one CPU core. On an Intel Core i9-12900K it took 3 minutes
and 40 seconds, and its largest process used 3.1 GB of memory. The same build
also completes with a memory limit of 4 GB.

### macOS from source

Install the Xcode command line tools, LLVM 22 and Docker. Run Docker with
Linux containers for your Mac's CPU. The container builds SX from source
and emits LLVM IR for macOS. Clang on your Mac builds the native compiler.

```sh
export PATH="$(brew --prefix llvm@22)/bin:$PATH"
docker build -f .forgejo/toolchain/Dockerfile -t sx-local .
mkdir -p bin .sx-tmp
docker run --rm -v "$PWD":/src -w /src sx-local sx emit-ll --flag flags.bounds=false \
    --target "$(uname -m)-apple-darwin" compiler/driver/main.sx -o .sx-tmp/driver.ll
clang -O2 .sx-tmp/driver.ll -o bin/sx
```

The first line assumes Homebrew. For another LLVM installation, put its
`bin` directory first on `PATH`. You can close Docker after the build.

### Windows

SX runs on Windows 11 x86_64 without WSL and without Visual Studio. The
release archive `sx-<version>-windows-x86_64.tar.gz` holds `bin\sx.exe`,
Clang, `opt` and the library. SX links with [Zig](https://ziglang.org/download/):
put `zig.exe` on `PATH` or set `SX_ZIG` to it. In PowerShell:

```powershell
mkdir "$HOME\sx"
tar -xzf sx-0.1.0-windows-x86_64.tar.gz --strip-components=1 -C "$HOME\sx"
$env:Path = "$HOME\sx\bin;$env:Path"
sx --version
```

To build SX, use an SX compiler for Linux, macOS or Windows, and Zig:

```sh
sx build --target win64-gnu --self-contained --opt 2 --flag flags.shield=false compiler/driver/main.sx -o bin/sx.exe
```

A compiler that runs from a checkout finds Clang 22 through `CLANG`, in
`C:\Program Files\LLVM\bin` or on `PATH`. A program that you build with
`--target win64` uses the MSVC ABI. It needs the Visual Studio build tools
and a developer prompt. A build for Linux or macOS takes the C headers and the
linker of Zig, unless `--sysroot` names those of the target.

### Rebuild with an existing SX compiler

On macOS or Linux, a verified SX compiler for your host can build the next
compiler directly. Set `SX_SEED` to its absolute path and `SX_SEED_SHA256`
to the digest from its verification run. The script checks the digest
before it runs the seed. Use `--output FILE` to select a path other than
`bin/sx`.

This build needs Clang 22, but not `opt`. On macOS, the Clang of the Xcode
command line tools also works.

```sh
bash scripts/build-selfhost.sh \
    --seed "$SX_SEED" --sha256 "$SX_SEED_SHA256"
```

### Install and verify

From the repository root, put the new compiler first on `PATH` and check
that it can find the library. The example prints `Hello`.

```sh
export PATH="$PWD/bin:$PATH"
command -v sx
sx --version
sx run examples/basic/0011-basic-stdout.sx
```

For future shells, add the same export to your shell profile with the
absolute checkout path in place of `$PWD`. Remove any earlier
`SX_STDLIB_PATH` setting that points to another checkout.

### Check a compiler change

Standalone test scripts use `bin/sx` unless you set `SX_BIN`.
`bash tests/run_all.sh --fast` builds SX and checks the compiler, tools and
library. It uses the two seed variables if set. Use `--quick` to include
the snapshots of the examples that your change since `origin/master` can
reach. Those are all examples when the change reaches the compiler, or when
a changed file has no rule in `tests/example_reach.py`. Use `--all` to check
every example. Some examples request `--self-contained` and need
an external Zig linker. Put `zig` on `PATH` for those checks. Setting
`SX_ZIG` also selects Zig for ordinary host links. Set `SX_CORPUS_REPORT`
to keep the JSON results.

On macOS the test tools, the scripts and `sx test` make no crash report of a
program that ends by a signal. `sx run` in a shell makes one as usual, and so
does a program of macOS itself, such as `/bin/sh`.

To inspect output for a new or changed example, use a new directory.
Review the files before you copy any of them to the example's `expected/`
directory. A preview gives no pass or fail verdict.

On Windows, the same tool checks the examples with `sx.exe`. On Linux,
`--wine` runs a `sx.exe` and its programs with Wine.

```sh
python3 tests/selfhost_corpus_parity.py --filter 0011-basic-stdout --preview .sx-tmp/preview
```

## Standard library guides

- [Starting an app on iOS, Android, macOS, Linux and in a browser](docs/starting-an-app.md)
- [Compression, PNG, and ZIP](docs/compression.md)
- [Images: decoders, the image view and SVG icons](docs/images.md)
- [Video and audio: the media player and its views](docs/media.md)
- [Web pages: the web view, its messages and its snapshots](docs/web.md)
- [Miniz-to-stdlib crosswalk](docs/compression-miniz-crosswalk.md)
- [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)

## Language Overview

### Types

| Type | Description |
|------|-------------|
| `i8` `i16` `i32` `i64`, `u8` `u16` `u32` `u64` | Integers (default `i64`) |
| `@int(N, .signed)` / `@int(N, .unsigned)` | The integer of width `N`, 1 to 64 — `@int(8, .signed)` is `i8` |
| `f32`, `f64` | Floats (default `f64`) |
| `bool` | `true` / `false` |
| `string` | `[]u8`, UTF-8 by convention; string literals default to it |
| `[N]T` / `[]T` | Array / slice |
| `[N:0]u8` / `[:0]u8` / `[*:0]u8` | Terminated array / slice / C `char *` |
| `*T` / `[*]T` | Single / many pointer |
| `?T` | Optional |
| `struct` / `enum` / `union` | Aggregates |
| `Closure(args) -> ret` | Erased callable — `mem.closure(\|params\|_{ caps } body)` |

`[N]T` coerces to `[]T`. A `[*]T` has no length — slice it with `ptr[0..len]`; `p[0..]` of a `[*:0]u8` scans to the terminator. A string literal takes the shape its destination names. No conversion adds a terminator: `a.cloneZ(s)` makes an owned `[:0]u8` copy of a `string` through `a`.

A typed store needs a modeled conversion; equal storage size grants none. Byte views use `@reinterpret(T, value)`. `x as T` is the explicit ladder: `1000 as i8` truncates; `dog as Speaker` builds an interface handle over `dog`. `as` never panics. On an `any`, an interface value or an open set value, `av as? i64` asks at run time and gives `?i64`; `(av as? i64)?!` stops the program on a miss. `o as ?T` converts an optional.

Limits fold: `i64.max`, `u8.min`, `f64.inf`. See specs → Numeric Limits.

### Declarations

```sx
PI :: 3.14159;
MAX : i32 : 100;
x := 42;
y : i32 = 0;
z : i32 = ---;
w : [4]u8;               // the type's default value, `= @default`

m := 1_000_000;          // 0x / 0o / 0b; `_` is grouping
c : u8 = 'A';            // code point; no `char` type
cp : u32 = '\u{1F980}';
K : [4]i64 : .[11, 22, 33, 44];
N :: K[0] + K[3];        // folds
```

`::` is the only const spelling — writes through the name are errors. A float into an integer slot must be integral at comptime (`4.0` → `4`; `1.5` errors) unless `xx` / `as i64`. Bare builtin type names are reserved; `` `i32 `` escapes one.

### Multiple return values

`-> (A, B)` or `-> (x: A, y: B)`. A multi-return is only a return signature — a parameter or field uses a named `struct { x: A; y: B }` or a positional `.{1, 2}`. Trailing `!` is the error channel: `-> (A, B, !)`.

```sx
divmod :: (a: i64, b: i64) -> (i64, i64) { return a / b, a % b; }
q, r := divmod(17, 5);

stats :: (a: i32, b: i32) -> (sum: i32, big: bool) { return sum = a + b, big = a > b; }
c := stats(40, 2);               // c.sum, c.big

classify :: (n: i32) -> (doubled: i32, big: bool, !) { … }
d, b := classify(7) catch |e| { … };

combine :: (a: i32, b: i32) -> (sum: i32 = 0, good: bool) {
    good = a > b;
    sum = a + b;                 // named slots are locals; assigning them returns
}
```

### Named arguments and trailing blocks

Positional first, then `name = value` in any order. A block after a call is the last parameter as a closure literal: `f(args) { body }` ≡ `f(args, content = || { body })`. The last parameter takes it when it is `$F/(…) -> R` or `@BuildBlock(P)`.

```sx
scaffold(content = chatList);
scaffold(topBar = toolbar) { chatList(); };
each(items) { |item| text(item.name); };
each(items) { |item|_{ pad } text(item.name, pad); };
vstack(8.0) { text("hello"); }.padded();
```

### Structs, enums, optionals

```sx
@import "modules/std.sx";
@import "modules/std/math.sx";

Vec3 :: struct {
    x, y, z: f32 = 0;
    length :: (self: *Vec3) -> f32 {
        return math.sqrt(self.x * self.x + self.y * self.y + self.z * self.z);
    }
}

Shape :: enum { circle: f32; rect: struct { w, h: f32; }; none; }
Perms :: enum flags { read; write; execute; }

area :: (s: Shape) -> f32 {
    return match s {
        case .circle: |r| 3.14159 * r * r;
        case .rect: |r| r.w * r.h;
        case .none: 0;
    };
}

main :: () {
    v := Vec3{ x = 1, y = 2, z = 2 };
    s: Shape = .circle{2.0};
    print("length {} circle {}\n", v.length(), area(s));
    s = .rect{ w = 3, h = 4 };
    s.rect.w = 9;
    print("rectangle {}\n", area(s));

    point: ?Vec3 = v;
    print("x {}\n", point?.x ?? 0);
    if p := point { print("y {}\n", p.y); }
}
```

You can also initialize the vector by position with `Vec3{ 1, 2, 2 }`.
`..Base` in a struct body splices Base’s fields. Methods live in the body.

Assign a whole variant to change an enum’s tag and payload together. You can
write a field of the active payload, as in `s.rect.w = 9`.

Use `value ?? fallback` to supply a default or `value?!` to trap on absence.
After `if value != null`, the true branch can use `value` as its payload.
If a field is already optional, `?.` keeps the field’s type.

Nested optionals can distinguish a missing key from a stored null.
For `HashMap(i64, ?i64)`, `get` returns `?(?i64)`. The outer optional
indicates whether the key exists. The inner optional holds the stored value.

An enum other than a flags enum has a default value only through `impl Default` (`default :: (self: *Mode) { self.* = .idle; }`). Empty braces carry a variant's payload default: `.circle{}` is `.circle{0.0}`, and a variant may write its own (`square: f32 = 1.0;`).

### Generics and closures

The compiler can reuse a specialization for a recursive call. If each
call needs a new type, use `inline if` to stop the expansion at compile
time. See [Generic functions](specs.md#generic-functions-monomorphization)
for the limit on recursive specialization.

```sx
max :: (a: $T, b: T) -> T { if a > b then a else b; }
areEqual :: ($T: Type/Eq, a: T, b: T) -> bool { a.eq(b); }

List :: struct ($T: Type) {
    items: []T = .[];
    cap: i64 = 0;
    allocator: Allocator = context.allocator;
    append :: (list: *List(T), item: T, site: @SourceSite = @caller) { … }
    len :: (self: *List(T)) -> i64 @get => self.items.len;
}

apply :: (f: $F/(i64) -> i64, x: i64) -> i64 { f(x) }

makeAdder :: (n: i64) -> $F/(i64) -> i64 { return |x|_{ n } x + n; }
add5 := makeAdder(5);

boxed :: (n: i64) -> Closure(i64) -> i64 { return mem.closure(|x: i64|_{ n } x + n); }
```

A `|…|` literal IS its env struct. The body sees its parameters, its locals, and module-level names; enclosing locals only through `_{ … }`, by value. `_{ *n }` captures a pointer to `n`. Copies fork; `*$F/(…) -> R` shares. `Closure` is the erased `{ fnPtr, env }`: functions and empty-env literals promote to it without an allocation, and a capturing one gets there through `mem.closure(f, alloc = context.allocator)`, which `alloc.free(cl)` releases. Only such a `Closure` owns its env: `free` on a promoted one, or on one that borrows `*f`, is undefined. A nominal is callable through `impl (i64) -> i64 for T { call :: … }`.

### Constraints and interfaces

```sx
Drawable :: interface {
    draw :: (self: *Self, x: i32, y: i32);
}
impl Drawable for Circle {
    draw :: (self: *Circle, x: i32, y: i32) { … }
}
shape : Drawable = myCircle;
shape.draw(10, 20);
```

- `constraint`: bounds only, no runtime value.
- `interface`: an erased `{ctx, typeId, vtable}` handle, dynamic dispatch. `@typeOf(shape)` is the concrete type.
- A handle borrows its referent: copies alias it, nothing owns it, and `free` refuses one.
- An interface-typed target coerces an lvalue in place, a `*T` to its pointee, or copies an existing handle; a concrete rvalue is a compile error. `mem.make(a, v)` writes the value into allocated storage.
- `Self` past the receiver belongs to a `constraint` — bind through `$T/Eq`.

### Open Sets

Members join by declaring themselves. No allocator, no registry.

```sx
View :: @OpenSet(.{ max = 256 }) { render :: (self: *Self) -> string; }
Label :: @OpenVariant(View) {
    text: string = "";
    render :: (self: *Label) -> string => self.text;
}
v: View = Label{ text = "hi" };
v.render();
match v { case Label: |l| { print("{}\n", l.text); } else: { } }
```

`max` is a payload ceiling. `$V/View` is the membership bound.

### Match and control

```sx
match shape {
    case .circle: |r| print("radius: {}\n", r);
    case .none: print("nothing\n");
}
match av {
    case i64: |v| print("int {}\n", v);
    case []u8: |b| print("{} bytes\n", b.len);
    else: print("{}\n", @typeName(@typeOf(av)));
}

if 0 <= x <= 100 { … }
while i < 10 { i += 1; }
for val in items { print("{}\n", val); }
for val, idx in items, 0.. { print("[{}] = {}\n", idx, val); }
for i in 0<..<n { }              // 1 .. n-1
defer close(f);
a, b = b, a;
```

### Compile time and C

```sx
FIBONACCI_10 :: @run fib(10);
@insert @run generateLookupTable();

libc :: @library "c";
printf :: (fmt: [*:0]u8, args: ..any) -> i32 @extern(libc);
abs       :: (x: i32) -> i32 @extern();
sx_square :: (x: i32) -> i32 @export() { x * x }
__stdinp  : *void @extern();

@import c {
    @include "vendors/mylib/api.h";
    @source "vendors/mylib/impl.c";
};
```

An `@source` compiles for the `--cpu` CPU at the `--opt` level. A `.S` source goes through the C preprocessor and then the assembler, and a `.s` source goes to the assembler. Where a build takes its libc headers from an external Zig toolchain, a C++ source also takes its libc++ headers. SX links the C++ runtime when the build includes C++ sources.

### Inline assembly

`asm { template, [name] "constraint" -> Type | = expr, clobbers(.…) }`. Zero outputs → `void` (`volatile`); one → that type; N → multi-return `-> (T0, T1, …)`. See [docs/inline-assembly.md](docs/inline-assembly.md).

```sx
add :: (a: i64, b: i64) -> i64 {
    return asm { "add %[out], %[a], %[b]", [out] "=r" -> i64, [a] "r" = a, [b] "r" = b };
}
```

### Modules

```sx
@import "modules/std.sx";              // flat — bare names
math :: @import "modules/math/vector3.sx";
r :: @import "rich.sx";
helper :: r.helper;                    // re-export
private helper :: (x: i64) -> i64 { x * 2 }
Box :: struct { private secret: i64 = 0; }
```

Visibility does not chain. Two flat imports of the same name are ambiguous; an own declaration wins. `private` is file-local on a top-level identifier or a struct field.

`@import "modules/std.sx"` is the prelude (`print`, `List`, `Context`, …) plus `mem`, `fs`, `process`, `term`, `socket`, `json`, `proto`, `cli`, `hash`, `xml`, `log`, `test`.

### Implicit Context

```sx
@import "modules/std.sx";

@context.extend label: ?string = null;

report :: (value: i64) {
    print("{} {}\n", context.label ?? "default", value);
}

main :: () {
    push .{ label = "inside" } { report(1); }
    report(2);
}
```

This prints `inside 1` and then `default 2`. Each `@context.extend` adds a
field with a compile-time default. A `push` overrides the named fields for
calls inside the block and restores the previous context on exit.

Use `push .{ allocator = myArena } { doWork(); }` to select the allocator
for new containers. A runtime `@panic(msg)` calls `context.panic`, a
`PanicFn` whose default writes `file:line: msg` to stderr and aborts.

## Quick Sort Example

```sx
@import "modules/std.sx";

quickSort :: (items: []$T) {
    partition :: (items: []T, lo: i64, hi: i64) -> i64 {
        pivot := items[hi];
        i := lo - 1;
        j := lo;
        while j < hi {
            if items[j] < pivot {
                i += 1;
                items[i], items[j] = items[j], items[i];
            }
            j += 1;
        }
        i += 1;
        items[i], items[hi] = items[hi], items[i];
        i;
    }
    sort :: (items: []T, lo: i64, hi: i64) {
        if lo < hi {
            pi := partition(items, lo, hi);
            sort(items, lo, pi - 1);
            sort(items, pi + 1, hi);
        }
    }
    sort(items, 0, items.len - 1);
}

main :: () {
    arr : []i64 = .[333, 2, 3, 5, 2, 2, 3, 4, 5, 6, 6, 1];
    quickSort(arr);
    print("{}\n", arr);
}
```

## Runtime Reflection

`Type` is a runtime tag (`@typeOf(x)`). `@sizeOf` / `@typeInfo` / field tables are emitted only if used. `any` is `{tag, pointer}` — a borrow of the referent. `is` classifies a type or a value's type — `x is int`, `t is unsigned`, `t is struct`, `h is Drawable` — while `==` / `@typeEq` ask identity.

```sx
describe :: (tp: Type) {
    print("{} (size {})\n", @typeName(tp), @sizeOf(tp));
    match @typeInfo(tp) {
        case .struct: |si| { for i, f in si.fields { print("  +{} {}\n", f.offset, f.name); } }
        else: {}
    }
}
describe(@typeOf(av));
printAny(pkt);   // walk with @field / anyElement — no copies
```

`@unbox(T, av)` is the unchecked load. `==` on `any` is an error — unbox or compare `@typeOf`.

## Standard Library

`modules/std.sx`: `print`, `List($T)`, string helpers, the `Allocator` interface, and the spread `mem` scope: `Arena`, `TrackingAllocator`, and `a.create(T)` / `a.free(x)` on any `Allocator`.

**Containers** — `List`, `HashMap` and `IndexMap` keep their allocator: the one current where the container is made, or the one its literal names (`xs : List(i64) = .{ allocator = arena };`). Their methods take none.

**Atomics** — `@import "modules/std/atomic.sx"`. `atomic.Atomic($T)` with `atomic.Ordering` (`.relaxed` … `.seqCst`). `compareExchange` returns `?T` (`null` = success).

**Audio** — `@import "modules/std/audio.sx"`. `audio.openOutput(rate, channels, fill)` opens the default output (CoreAudio on macOS, AAudio on Android from API 26) and calls `fill` for interleaved `f32` frames on the device's thread; `audio.opus.decode(bytes)` reads Ogg Opus into an `audio.Clip`. `@import "modules/std/audio/qoa.sx"` encodes and decodes QOA in sx: `qoa.decode(bytes)` and `qoa.encode(samples, channels, rate)` convert a whole stream, and `qoa.Decoder` (`read`, `seek`, `extract`) and `qoa.Encoder` (`write`, `finish`) stream it and allocate nothing after `init`. `audio.mixer.Mixer` (`modules/std/audio/mixer.sx`) mixes stream slots, clip voices and synth voices into buses in sx with no lock and no allocation in `mixIntoF32` and `mixIntoI16`, with crossfades on the beat, sidechain ducking and a seqlocked playback clock; [docs/media.md](docs/media.md) describes it.

**Secure store** — `@import "modules/platform/secure_store.sx"`. `secureStore.put(name, value)`, `secureStore.get(name)` (`?string`, null when absent) and `secureStore.delete(name)` keep named secrets in the Keychain on iOS and macOS, under an Android Keystore key on Android, in the Secret Service of the session on Linux, and in Credential Manager on Windows. The Android Activity calls `secureStore.attach(context.jni, activity)` in `onCreate`, as `ui.Activity` does. On Linux the program opens libsecret at run time, so a build does not link it. The service asks the user to unlock a locked keyring, and the call blocks until the user answers. A refusal raises `Locked`. A session with no Secret Service raises `Unavailable`, as does a static musl program, which cannot open libsecret, and no secret is written to a file. On Windows a secret is a generic credential of the current user, under the path of the executable. A value longer than 2560 bytes, the limit of a credential, raises `TooLarge`, and a failure of Credential Manager raises `CredentialManager` with the code of Windows.

**Time zone and locale** — `@import "modules/platform/locale.sx"`, through Foundation on iOS and macOS, and through `java.util`, `android.os` and `android.icu` on Android from API 24, whose Activity calls `locale.attach(context.jni)` in `onCreate`, as `ui.Activity` does. `locale.zone()` is the IANA name of the zone in force, and `locale.zoneNamed(name)` the `Zone` the host knows by that name (`?Zone`). `locale.localTime(at, zone)` is the wall clock of unix second `at` in a zone: its `civil` date and time, its `weekday` and its `offset` east of UTC. `locale.tag()` is the locale in force as a BCP 47 tag, which an app hands to `ui.UiRoot.locale`. `locale.styled(at, date, time)` writes an instant in a date style and a time style (`.none`, `.short` … `.full`), `locale.fields(at, skeleton)` writes the fields that a UTS #35 skeleton names in the order of the locale (`"EEEdMMM"` is `Fri 30 Oct` in en-GB and `Fri, Oct 30` in en-US), and `locale.relative(value, unit, numeric)` writes `in 3 hours`, or `yesterday` with `.auto`. The zone and the locale in force are the host's, and `push .{ localeZone = …, localeTag = … }` sets others, as a test does. Any other target refuses a call when it compiles.

**Starting an app** — `ui.Host.make(options, frame)` of `modules/ui.sx` opens the window, the GPU, the fonts and the keyboard of the system that the app is built for, and calls `frame` in each frame and whenever there are events. `host.events()` are the events, and `host.show(page)` builds and draws the page. It does each frame what the entries below ask of an app that runs a `Platform` itself: it hands the root the input, the drops, the appearance, the insets and the settings of the user, and it hands the platform the keyboard, the selection, what the views say and the web pages. The app has its own `AppDelegate`, `SceneDelegate` or `MainActivity` over `ui.AppDelegate`, `ui.SceneDelegate` and `ui.Activity`, or none with `modules/ui/basic_app.sx`:

```sx
start :: () -> *ui.Host @export("ui_start") {
    app := context.allocator.make(App{});
    ui.Host.make(.{ title = "Counter", size = .{ width = 420, height = 720 } }, |host: *ui.Host|_{ app } {
        push .{ app = app } { for e in host.events() { app.hear(e); } host.show(page); }
    })
}

main :: () -> i32 { ui.basicMain() }
```

`ui.post(|| { … })` runs work in the next frame, from another thread or from a method that the system calls. An app rests while nothing changes: `ui.frameNow()` and `ui.frameAt(ns)` ask for a frame, `host.wake()` ends the rest from any thread, and `host.shownFrames()` tells when each frame was shown. [The guide](docs/starting-an-app.md) has the main file of each system.

**Share, links, badges, background fetch** — on a `Platform` (`modules/platform/api.sx`). `share(items, anchor)` hands `ShareItem`s (`.text`, `.url`) to the system share sheet. `setBadge(count)` badges the app icon: iOS asks for notification permission at the first count above 0, Android launchers badge from notifications alone, and Windows shows the count over the button of the window on the taskbar, `99+` above 99. A link the app is opened with arrives as `PlatformEvent.openUrl`, for the schemes and domains `@BuildOptions.addUrlScheme` / `addLinkDomain` claim; on Android `ui.Activity` hands them on, and an Activity that does not extend it hands `onNewIntent` to `sxAndroidOpenIntent`. `scheduleBackgroundFetch(interval)` has the system run the app's fetch in the background: the option `backgroundFetch` of `ui.Host`, or `UIKitPlatform.backgroundFetch`, with `@BuildOptions.backgroundFetch` on iOS, and on Android the app's `JobService` class, named in `AndroidPlatform.backgroundFetchService`, whose `onStartJob` calls `sxAndroidStartBackgroundFetch`.

**Notifications and pushes** — on a `Platform`. `notify(.{ id, title, body, delay, data })` shows a notification now or `delay` seconds from now, whether the app runs then or not, and a later one with the same id takes its place; `cancelNotification(id)` takes it away. The first notification asks the user to let the app notify, and the ones that come meanwhile wait for the answer. iOS and macOS post through UserNotifications, which also shows a notification while the app is in front, from the app's bundle on macOS; Android posts under the app's channel, named by `AndroidPlatform.notificationChannelName`, and asks from API 33, its Activity handing `onRequestPermissionsResult` to `sxAndroidPermissionsAnswered`; a browser uses the Notification API while the page is open. On Linux, GNOME keeps the notifications of an [installed package](docs/starting-an-app.md#a-package-for-linux) (`org.gtk.Notifications`), a tap starts the app, and systemd holds a delayed one until its time or until the user logs out. Any other app, and any other desktop, shows them through `org.freedesktop.Notifications`: a delayed one shows if the app still runs at its time, and a tap reaches the app while it runs. On Windows the notification center keeps them, a tap starts the app, and Windows holds a delayed one until its time. They show the title of the window as the name of the app, with [the icon of the program](docs/starting-an-app.md#linux-and-windows). `registerForPush()` asks the push service for the token it addresses the install by, which arrives as `PlatformEvent.pushToken` (`pushTokenFailed` on a failure): APNs on iOS and macOS, with `@BuildOptions.pushNotifications`, whose entitlement the provisioning profile must grant, on macOS too, where a build without a profile claims none and gets no token; on Android the service `AndroidPlatform.pushRegistrar` names, such as `vendors/fcm`, which gets the FCM token from Google Play services with no Firebase SDK in the APK and shows a push's notification whether the app runs or not. SDL has no push service on Linux, on Windows and in a browser. `PlatformEvent.notificationTapped` says that the user tapped a notification, also when the tap starts the app, which an Android Activity hears of through the intents it hands `androidAppAttach` and `sxAndroidOpenIntent`. It carries the notification's `data`, or each key of the push that holds a string, beside `aps` or the keys FCM adds, in the order of the keys:

```sx
plat.notify(.{ id = "match-42", title = "Your move", body = "", data = .[.{ key = "page", value = "/match/42" }] });
// in a later batch
case .notificationTapped: |data| { for d in data { if d.key == "page" { open(d.value); } } }
```

**XML and property lists** — `xml.parse(src)` reads a UTF-8 XML 1.0 document into a tree of `xml.Element`s, `xml.Parser.next` hands out one tag or text at a time, and `xml.stringify(e)` and `xml.Writer` write one, indented when asked. The reader checks well-formedness, skips comments, processing instructions and the document type, and refuses an entity the document type declares. `@import "modules/std/plist.sx"` reads and writes Apple property lists in the XML format as `json` does JSON: `plist.parse(src)` gives a `plist.Value`, `plist.parse(T, src)` a `T`, and `plist.stringify(v)` the document. `plist.Date` is a `<date>` and `plist.Data` a `<data>`. A binary property list raises `ParseError.Binary`.

**Push delivery** — `@import "modules/std/pushes.sx"`. A server sends to the tokens its installs hand it: `pushes.Apns` over HTTP/2 under a provider token its `.p8` key signs, `pushes.Fcm` through FCM's HTTP v1 API under the OAuth token its service account buys. `send(token, .{ title, body, badge, id, data })` sends the alert, the icon's count, and key/value data for the app. A push with no title and no body shows no alert. It raises `Unregistered` for a token that reaches no install, `Credentials`, `Unavailable`, or `Rejected` with the status and the service's reason. Under them, `modules/std/jwt.sx` signs ES256 and RS256 tokens, and `http.H2Conn` (`modules/std/http/h2.sx`) carries HTTP/2 requests over TLS that agreed on `h2` through ALPN, which `tls.Client.init(trust, .{ alpn = .["h2"] })` offers.

**Features a host does not have** — a call of a `Platform` that its host cannot serve raises `PlatformErr.Unsupported`, and a question it cannot answer gives null:

| | iOS | Android | macOS | Linux, Windows | browser |
|---|---|---|---|---|---|
| `pickPhotos` | photo picker | photo picker | file dialog | file dialog | file picker |
| `dictate`, `dictates` | yes | yes | in a bundle | no | no |
| `focusText`, `askShortcuts` | yes | yes | yes | yes | yes |
| `takeBack` | no | yes | no | no | no |
| `offerSelection` | yes | yes | no | no | no |
| `speaking`, `publishSpoken` | VoiceOver | TalkBack | VoiceOver | AT-SPI on Linux, UI Automation on Windows | no |
| `textScale` | Dynamic Type | font size | no | no | no |
| `openWebPage`, `placeWebPages` | WKWebView | WebView | WKWebView | WebKitGTK on Linux, WebView2 on Windows | no |
| `openStoredWebPage` | no | no | no | on Windows | no |
| `showMenuBar` | no | no | yes | no | no |

**Text size** — `textScale()` on a `Platform` answers the size the user asked the system to show text at, as a factor of the system's default. iOS answers for Dynamic Type, with the factor that UIKit scales an app's own fonts by, and Android for the font size of the configuration, which the Activity takes itself when it changes. `ui.Host` reads it each frame, and a new size wakes an app at rest. The text of the toolkit and of its controls grows by it, and a row with its text. A slider, a spinner, the switch of a toggle and the box of a checkbox keep their size. For a length of its own an app takes `context.uiTextScale`: `.size(height = 44 * context.uiTextScale)`. An app with a loop of its own hands the factor to `ui.UiRoot.textScale`: `root.textScale = platform.textScale() ?? 1.0`.

**The keyboard** — `safeInsets().bottom` on a `Platform` covers the keyboard, and follows it as it moves. The UIKit host samples the keyboard as the GPU takes the frame's drawable, so an app that lays out after `gpu.beginFrame` keeps its content on the keys. The keyboard starts to move later than UIKit tells of the move, and the host moves with it from the time Core Animation starts it. In a window that floats on an iPad it covers what the keyboard covers of the window. `tests/ios_keyboard.sh` checks each frame of a chat on an iOS simulator while fingers touch it, and `tests/ios_keyboard_window.sh` one in a window on an iPad. The Android host reads the insets that the view reports.

**Keys and shortcuts** — on iOS and in a browser the system types a key into the text itself. `askShortcuts(takes)` on a `Platform` lets the host ask first whether a shortcut takes the key, so that the key types nothing. `ui.Host` calls it, and an app that has its own root does so once: `platform.askShortcuts(mem.closure(|e: ui.KeyEvent|_{ root } -> bool { root.focus.takes(e) }))`.

**Back** — on Android the user goes back by a button, or by a gesture from an edge of the screen. `ui.Host` does it by what shows: Back closes the keyboard, then the overlay on top, then moves the page of a `ui.router`. The page follows the gesture, and comes home when the user takes it back. A view that has something else to go back from says so with a dot, and the innermost one comes first:

```sx
board().onBack(stop_editing, on = app.editing)
```

With nothing to go back from, Back leaves the app, and Android shows the launcher under the app during the gesture. It has to know before the gesture, so an app with a loop of its own tells it after each frame, `platform.takeBack(root.takesBack()) catch {};`, and pushes the input `.back` into its root as any other. An app without a root says itself whether it takes Back, and reads the steps:

```sx
platform.takeBack(!at_home) catch {};
// in a later batch
case .input: |input| match input {
    case .back: |b| match b.step {
        case .moved: |far| peel(far, b.header.timeNs);   // from 0 to 1
        case .done: go_back();
        case .cancelled: peel_back();
    }
    else: {}
}
```

A view that draws itself takes the steps by `rc.backRegion(id, handler)`, as it takes a pan by `rc.panRegion`. The button, and every Back before API 34, is `.done` alone. A Back that closes the keyboard sends nothing. No other system has a Back: there `takeBack` raises `Unsupported`, and no `.back` arrives. `tests/android_back.sh` goes back in an app on an emulator, by the gesture and by the button.

**Metal and GLES on UIKit** — A `UIKitPlatform` app draws with Metal: it gives the platform's `glLayer` to `MetalGPU.init`. An app that draws with OpenGL ES imports `modules/platform/uikit_gles.sx` and sets `UIKitPlatform.gles` to an `EaglGles` before `init`. Only that module refers to EAGL and GL and links the OpenGLES framework, so an app that draws with Metal links no OpenGLES.

**Size and rotation** — `beginFrame()` on a `Platform` hands the frame's viewport, in points, and its pixel size. An app lays the frame out at the viewport and gives a changed pixel size to its GPU's `resize`. On Windows a window that moves to a display of another scale keeps its size in points. The UIKit host takes the view's bounds at each layout of the view. While UIKit rotates or resizes the window, each frame gets the size and the safe insets that the view has at the frame's target timestamp, on the clock, the duration and the curve of UIKit's animation, so the content turns and resizes with the window. The host draws into a layer of its own over the view. The layer takes each frame's pixel size in the transaction that presents the frame, shows the last frame at its own size when a frame presents nothing, and Core Animation moves its center with the view's: no composite shows a frame stretched or off the window's center. With GLES the host sizes the renderbuffer itself. `tests/ios_rotation.sh` turns an app on an iOS simulator with Metal and with GLES, checks the size of each frame of the turn, and records the screen to check each composite. The Android host draws to the screen's edges, under the system bars and, from API 28, under the display cutout, and its safe insets clear both. `tests/android_cutout.sh` checks a screenshot of an app on an emulator that shows a cutout.

**Frame rate** — `setFrameRate(range)` on a `Platform` asks the display for the rates of a `FrameRateRange` (`min`, `max`, `preferred`, in frames a second), and `null` for the display's maximum. A range with a rate that is not finite or not above 0 also asks for the maximum, and the host takes the lower end as `min`, the higher end as `max`, and clamps `preferred` between them. An app asks for a lower rate in calm frames and for `null` as a touch or an animation starts. The UIKit host gives the range to its `CADisplayLink`, and runs at the screen's maximum while the keyboard's spring runs, while a pan holds or settles the keyboard, and while a resize runs. Its frame's `deltaTime` is the time from the frame the link shows to the frame it targets. The Android host waits out a refresh at the preferred rate after each frame, where it is below `frameHz`, and its window votes for that rate from API 30. A touch, a key or an IME edit that the frame did not read ends that wait at once. The SDL host paces the frames of an app that rests to `preferred`, but for the ones that an event asks for.

**Rest** — `rest(until)` on a `Platform` says after a frame when the next one is due: `.now` at the next refresh of the display, `.at(ns)` on the clock of the frames, or `.never`, once something happens. `UiRoot.nextFrame()` answers it for what the root shows. On the SDL host the call sleeps until then, until an event, or until `wake()`, which any thread may call. While the user holds a menu of macOS open or resizes the window, AppKit runs a loop of its own inside the poll, and the frames that are due run in it. The UIKit host pauses its display link, the Android host holds its render thread, and the browser host asks for no animation frame. A window that is hidden or that others cover has no frame due by itself. An app that never calls `rest` has a frame at each refresh. `ui.Host` calls it in `host.wait()`. An app that calls it on a `Platform` of its own says by `ui.wakeHostBy(*wake)` what wakes it, a closure that calls `wake()`: an image that is decoded, a player, and a web page on Apple's systems call it.

**Reduced motion** — `reduceMotion()` on a `Platform` answers whether the user asked for less motion: Reduce Motion on iOS and macOS, Remove animations on Android (read when the view attaches and each time its window gains focus), `prefers-reduced-motion` in a browser, the animations of the desktop turned off on Linux and Windows. An app hands it to `ui.UiRoot.reduceMotion` each frame, as it does the viewport.

**Appearance** — `PlatformEvent.appearance` carries the appearance that the system shows, `.light` or `.dark`. The UIKit host reads the style of its view's traits as the scene connects and each time UIKit says that the traits changed. The first reading and each other style arrive in the next batch, and an unspecified style is light, as UIKit draws it. The Android host reads the night mode of the configuration (`uiMode & UI_MODE_NIGHT_MASK`) as `androidAppAttach` attaches the view, and of each configuration the view hears of in `onConfigurationChanged`: the Activity takes a change of `uiMode` itself, so Android does not make it again. A batch holds the appearance when it differs from the one the last batch sent, and a night mode left undefined is light. The SDL host reads the system's theme as it starts and each time SDL says that it changed, and reports none where the system names none. The browser host reports none. An app hands the appearance to `ui.UiRoot.appearance`, and until it does, views draw dark.

**Background and foreground** — `PlatformEvent.background` says that the app is no longer the one the user works in: the system shows something over it, or shows none of it. `PlatformEvent.foreground` says that the app is again the one the user works in. Thus an app can stop its audio, its sensors and its connections while Control Center, a system alert or a dialog is over it. On iOS and Android the host's frame loop pauses from `.background` to `.foreground`, and the system can suspend an app that it shows none of at any time. The UIKit host sends `.background` as the scene resigns active: as the screen locks, as Control Center, Notification Center, Siri, the app switcher or a system alert comes over the app, and before the scene enters the background. It sends the event in a frame that it runs at once. Where the app is not in the background as the scene enters the background, as after a launch that did not make the scene active, the host sends `.background` there, in a frame that it runs at once, because the system can suspend the app as soon as the move returns. The UIKit host sends `.foreground` in the next batch when the scene becomes active again. A scene that enters the foreground and does not become active, as when the app switcher shows the app, sends nothing. The scene also enters the foreground and becomes active at launch, which sends nothing. `UIKitPlatform.inBackground` is true from `.background` to `.foreground`. The UIKit host draws only while the scene is active, from `sceneDidBecomeActive:` to `sceneWillResignActive:`. While the scene is not active, the display link is paused, and the only frame that runs is the one that reads `.background`. That frame can use no GPU: the host's Metal layer gives no drawable while the scene is not active, so `MetalGPU.beginFrame` answers false, and no GLES context is current. `UIKitPlatform.active` is true while the scene is active. An app with its own scene delegate forwards `sceneDidBecomeActive:`, `sceneWillResignActive:`, `sceneDidEnterBackground:`, `sceneWillEnterForeground:` and `sceneDidDisconnect:` to `becomeActive`, `resignActive`, `enterBackground`, `enterForeground` and `disconnectScene`, as `modules/platform/uikit_app.sx` does. An Android Activity calls `sxAndroidPause` from its `onPause`, `sxAndroidResume` from its `onResume`, `sxAndroidStop` from its `onStop` and `sxAndroidStart` from its `onStart`. When the render thread sees the pause, it runs one frame that reads `.background`: into its window, or without a window where the window went first. No EGL context is current in a frame without a window, so `Gles3Gpu.beginFrame` answers false. Then no frame runs until the resume, except one frame for each `surfaceRedrawNeeded`, because Android can show the window under a dialog. The frame that reads `.background` answers no `surfaceRedrawNeeded`, so an app can draw nothing in it. From the stop to the start, the render thread holds no window. The first frame into a window after the resume reads `.foreground`, and its `deltaTime` is one refresh of the panel, not the time of the pause. The resume of a launch sends nothing. A pause and a resume that come before the render thread sees the pause also send nothing. Android lets the app run on after `onPause`, so the frame that reads `.background` runs on the render thread after the pause returns. The SDL host's app is in the background while SDL reports the app in the background, as on iOS and Android, or the window minimized or hidden. The poll that takes the first of these reports sends `.background`, and the poll that takes the end of the last one sends `.foreground`. Thus one move that SDL reports for the app and for its window sends one event, and the window that shows at launch sends none.

**Screen readers** — `speaking()` on a `Platform` answers whether a screen reader runs: VoiceOver on iOS and macOS, touch exploration, which TalkBack turns on, on Android, an assistive technology that is on or that reads the window on Linux, and a client of UI Automation, such as Narrator, that listens to events or that asked for the window on Windows. The app hands it to `ui.UiRoot.speaking` each frame, and after the frame hands what the views said back:

```sx
root.speaking = platform.speaking() ?? false;
loop.frame(time.monoNs());
platform.publishSpoken(root.snapshot.spokenScreen()) catch {};
```

The host makes what the views said into the elements the reader reads, in their order, each over its frame: its role, its label, its value, whether it is on, chosen, a heading or off, and a field with its text, a secure field none of it. An element the reader activates runs its hit region's handler in the next frame, so a field takes the focus. A step up or down moves a value that the user can change, as that of a slider. On macOS the reader goes to the control that gets the keyboard, and a control that the reader gives the keyboard to takes it: `SpokenScreen.focused` names the region that has it, and `InputEvent.focus` asks for it. VoiceOver on macOS reads a field and an editor by character, by word and by line, as the text is wrapped, with the caret and the selection, and it can move the caret; a secure field gives no text. A page the reader turns from an element reaches the top scroll region under the element. An element keeps its identity from one publication to the next as `spokenKeeps` says, so the reader's cursor stays on it, and the reader hears when an element comes, goes, moves in the list or changes what it says.

On iOS the elements are the `VoiceOverElements` of `modules/platform/uikit_voiceover.sx`, which `uikitAppRun` makes, and an app with its own scene delegate gives them to `UIKitPlatform.reader`. `tests/ios_voiceover.sh` checks an app on an iOS simulator with VoiceOver on and off. On Android they are the virtual nodes of the `TalkBackNodes` of `modules/platform/android_talkback.sx`, which `androidAppAttach` makes. Each action reaches the batch that the next publication hands on, and a touch TalkBack explores puts its cursor on the node under it. `tests/android_talkback.sh` checks an app on an emulator with TalkBack on and off, through an instrumentation of the app. On macOS they are accessibility elements of the window's content view, and the web pages that show come after them.

On Linux `modules/platform/linux_atspi.sx` serves them on the accessibility bus of the desktop, where a screen reader such as Orca reads them: an application with one window, and each element a child of it. It uses GIO through `dlopen`, and `speaking()` is null on a host without GIO or without that bus. The focus of the app is the focus of AT-SPI, and a client moves both. A press, a step, an edit of a field and a scroll to an element of a scroll region run in the next frame, and the calls that come after one are answered once that frame has published. A client reads a field by character, by word, by sentence, by paragraph and by line, as the text is wrapped, and finds the box of each range. A client reads no text of a secure field, and can set it. `tests/linux_atspi.sh` drives an app on a headless compositor with the client library of AT-SPI, and has Orca read it.

On Windows `modules/platform/windows_uia.sx` gives them to UI Automation as the elements of the window. A scroll region that says how long its content is holds its elements as a pane. The focus of the app is the focus of UI Automation, and a client moves both. A press, a step, an edit of a field and a scroll run in the next frame. A client scrolls a region by steps or to a percentage, and brings an element of one into view. It reads a field by character, by word, by line, as the text is wrapped, and by paragraph, and finds the box of each range. A client reads no text of a secure field, and can set it. A change of the focus, of a name, of a state, of a value, of a text or of the children of an element raises an event. `announce` raises a notification, which Windows has from version 1709 of Windows 10 on, and raises `Unsupported` before it.

**Scroll motion** — `@import "modules/ui/scroll.sx"` gives any app inertial scrolling and elastic edges. The app keeps its own input loop, frame clock and drawing, and one `ScrollMotion` for each region and axis:

```sx
scroll : ScrollMotion = .{};

onScroll :: (event: ScrollInput) {
    scroll.handle(event);
}

draw :: (nowNs: i64) {
    s := scroll.advance(nowNs, .{ viewport = 600.0, content = 2400.0 });
    drawContent(s.transform);
    if s.needsFrame { requestFrame(); }
}
```

The app draws the first frame after an input, and the next one while `needsFrame` is true. The times of the inputs and of the frames are nanoseconds of one monotonic clock, and lengths are points. `advance` also takes `reduceMotion`, under which every edge clamps. A `ScrollFrame` holds the `offset` within the content, which is what an app saves, the `transform` that draws the content, the `visible` range of it, and `contentPoint(p)`, the point of the content that shows at a point of the viewport.

- `axis` is `.vertical` or `.horizontal`.
- `edge` is how an end answers a pull past it. `.rubberBand` moves the content against UIScrollView's rubber band and springs it back. `.stretch` lengthens it away from the end as Android's EdgeEffect does. `.clamp` stops it. `.native`, the default, is the rubber band on iOS and macOS, the stretch on Android, and the clamp elsewhere.
- `deceleration` is what a coast keeps of its velocity per millisecond: `.normal` keeps 0.998, `.short` 0.9975 and `.custom(value)` its value. `.native`, the default, is `.normal`.
- `wheelStep` is the points of one step of a discrete wheel, 40 by default.

A `ScrollInput` carries the travel of the content on screen in its `delta`, in the direction the user's settings give, and its place in the gesture in its `phase`. Only a `.step`, a wheel that clicks, counts in steps. An `.ended` with `momentum = .system` starts no coast: the `.momentum` inputs that the system sends move the content. A `.touched` is a contact that has not scrolled yet: it holds the content still up to the `.began` or the `.cancelled` that follows. An app that taps its rows reads `scroll.moving()` before it hands on a `.touched`: where that is true, the contact stops the content, and its lift taps no row. An app that recognizes its own gesture calls `press`, `drag`, `release` and `cancel` in place of `handle`, with a positive travel toward the end of the content. A native macOS app gets its inputs from `macScrollInput(event, view)` of `modules/platform/macos_scroll.sx`, which reads an `NSEvent`.

An app that finds its ends by measuring what leads to them answers where they are in a `ScrollEnds` and calls `move` in place of `advance`.

**UI scrolls and lists** — `ui.scroll` moves what it holds, and `ui.list` is rows, nothing more. The app keeps a `ui.ScrollPosition` for each scroll and axis, a plain value that starts as `.{}`:

```sx
ui.scroll(*app.page) {
    ui.text("Work", 28, 600);
    ui.scroll(x = *app.shelf, spacing = 10) { cards(); };
    ui.list(app.tasks.items, |t| t.id) { |t| task_row(t) };
    ui.text("That is all.");
}
```

A scroll takes the room there is along the axes that it names, and across them it is as long as what it holds. Views in a scroll of `y` stand under each other, and in one of `x` alone beside each other. Where they need less room than there is they have the rest, so a `ui.spacer()` before them puts them at the end. `ui.scroll(*y, *x)` moves both ways at once. An axis that a scroll does not name, and one along which all of it shows, goes to the scroll around it: a drag across the shelf moves the shelf, and one down from there moves the page. A scroll clips nothing, so what it holds draws over the views beside it unless the box has `.clip()`.

`ui.list(rows, key, spacing) { |row| … }` builds the rows that show, wherever it is in a scroll. The key is a number or a text that no other row has. The state in a row goes with its key, and ends once the row does not show. The length of a row that was never built is supposed, and turns out as the row comes into sight; what shows does not move by it. A list outside of a scroll builds each row. The list reads `rows` until the frame is drawn, so they are those that the app keeps or in the memory of the frame, and not an array of the function that builds the page.

The position is a row and a distance from it, not a number of points, so rows that come or go before the ones that show move nothing. At the edge that `hold` names, the start or the end, a scroll stays at that edge whatever comes. A chat holds the end:

```sx
ui.scroll(*chat.scroll, hold = .end) {
    ui.spacer();
    ui.list(chat.messages.items, |m| m.id) { |m| bubble(m) };
    if chat.writing { ui.text("Ada writes …"); }
}.clip()
```

It shows the message that arrives while its user is at the end, and the line under it too, and stands still while the user reads further up. The held edge takes the content along, so a keyboard that rises carries the messages. A finger that drags the keyboard down moves them as far as it moves itself.

- `pos.reveal(key)` brings the row of a key into sight, and `pos.toStart()`, `pos.toEnd()` and `pos.scrollBy(points)` go where they say, all in the next frame.
- `pos.shows.start` and `pos.shows.end` say whether an end of the content shows. `pos.at` and `pos.after` are how much lies before and after what shows, in points.
- `pos.motion` is the `ScrollMotion`, whose `edge`, `deceleration` and `wheelStep` an app sets.
- Two scrolls with one position move together, over the range of the longer one: a ruler over a map, or a column of names beside a table.

What gets the focus comes into sight, clear of the keyboard, and stays there while the keyboard rises, while it grows and while rows come before it. The user can scroll it away; it keeps the focus. Tab goes on into rows that are not built: the list builds them one by one up to the next that takes the focus. After 100 that take none, Tab goes on behind the list.

**UI scroll areas** — a view that draws its own rows keeps a `ui.ScrollMotion` and scrolls them with `rc.scrollArea`:

```sx
area := rc.scrollArea(frame, *self.scroll, self.contentHeight());
defer area.end();
self.drawRows(rc, area.visible);
```

What the view draws and declares up to `area.end()` is in the coordinates of the content. The area clips it, moves it, takes the scroll input over `frame`, and hands each region its points in those coordinates. Content that fits `frame` takes no scroll input. An input scrolls the top area under it along whose axis it moves, so a shelf that scrolls across works in a page that scrolls down. A trackpad's gesture stays with that area to the end of its momentum. One gesture holds an area at a time: a second finger that moves along a held area scrolls nothing. A finger that lands on an area, or fingers that rest on a trackpad over it, hold it still until they lift, and the press that stops an area does not tap what is in it. A view that moves its content itself declares `rc.scrollRegion` with its motion, and then draws the content in a clip. It asks for the next frame while the motion moves: `if motion.needsFrame() { ui.frameNow(); }`. A `ui.scroll`, a `ui.textEditor` and a `ui.terminalView` move by the same `ScrollMotion`.

**UI environment** — what a UI view is built in is a set of context fields: `uiTheme`, a `ui.Theme` of a `light` and a `dark` `ui.Palette` of color roles (`background`, `surface`, `text`, `mutedText`, `accent`, `onAccent`, and `track`, a control's unfilled part), `ui.PALETTE_LIGHT` and `ui.PALETTE_DARK` by default; `uiAppearance`, which picks the palette that `ui.palette()` gives a view to draw with; `uiFontFamily`, `uiFontWeight`, `uiFontFeatures` and `uiFontSize`, the family, weight, OpenType features and size text is set in where a component names none; `uiLocale`, a BCP 47 tag; `uiSafeInsets`, the edges of the viewport the system draws over; `uiReduceMotion`; and `uiClipboard`, the clipboard a copy puts its text on and a paste reads. A component reads them where it is built, so a subtree takes values of its own by being built under a `push`, and a list builds its rows under the context it was written in:

```sx
push .{ uiAppearance = .dark } {
    ui.button("Play", play);
}
```

An app pushes its theme and font around the frame. It hands its `ui.UiRoot` the appearance as the host reports it, and the safe insets and the locale each frame, as it does the viewport.

**The pointer of an iPad** — a mouse and a trackpad move one pointer: `.pointerHover` while no button is down, `.pointerLeave` as it leaves the window, and a click with `kind = .mouse` and its `button`. A finger stays `.touch`. Two fingers on a trackpad scroll by the phases of a `ScrollInput`, and a wheel by `.moved`. iPadOS sends no momentum, so the content flings with the velocity of the fingers. `tests/ios_pointer.sh` checks a list under them on an iPad simulator.

**The touchpad of a Windows laptop** — two fingers on a precision touchpad scroll an `SdlPlatform` by the phases of a `ScrollInput`, in points at the scale of the display. The system sends the momentum after a lift, and a touch stops it. A mouse wheel turns by `.step`, and so does a touchpad whose driver is not a precision one. The `.native` edge clamps on Windows, so an app whose ends give sets `edge = .rubberBand`. Two fingers that pinch give the app no pinch.

**Keys** — a key-down names its key as a `ui.LogicalKey`, the same on each host: `.escape`, `.home`, `.pageDown`, and `.char` for the key of a letter, a digit or a sign, with the character the layout gives it without Shift. `k.header.modifiers` holds the modifiers: ⌘K is `.char('k')` under `meta`, and `?` on a US board is `.char('/')` under `shift`. A key of the keypad has the name of the main board's key for its sign, and with Num Lock off a digit has the name of the key it moves by. What a key types arrives beside it as `.text`. A key an input method composes with, a dead key and a key that Option or AltGr gives another sign are `.unknown`, and the keyboard on the screen sends text alone. An editing chord has a name of its own, and `k.chordChar()` gives the character of each chord. On iOS the keys are those of a hardware keyboard, with or without a focused field. An arrow with a modifier goes to the app and then to the focused field, which moves the caret by a word with Option and to an end of the line or the text with Command, and selects with Shift. While the user composes a word, the input method has the arrows. Of the held keys these repeat: the arrows, also with Shift and with Option or Command; `.enter` and `.tab`, also with Shift; `.backspace` with Option or Command; `.undo` and `.redo`; and `.home`, `.end`, `.pageUp` and `.pageDown` without a modifier. On Android the input method can take a key that types in a focused field, whose text then arrives alone.

**Typed text on SDL** — `SdlPlatform.showKeyboard(traits)` turns SDL's text input on for the window and `hideKeyboard` turns it off, which an app calls as `root.focus.keyboard()` changes; it pushes each `.input` event of a batch to its root's queue. While text input is on, typing arrives as `.text` and the run an IME is composing as `.composition`, and a key that edits brings its edit after it: Backspace a `.deleteBackward`, Delete a `.deleteForward`, Return a `.text` line break. The chords that select all, copy, cut, paste and undo, held under ⌘ on macOS and Ctrl elsewhere, are the logical keys `.selectAll`, `.copy`, `.cut`, `.paste` and `.undo`, and the undo chord under shift is `.redo`, as Ctrl+Y without shift is off Apple's hosts. Return with ⌘ or Ctrl breaks no line. While an IME composes a run on a Mac it has each key first, and the app gets one that the IME leaves, such as Return behind a word of Korean, after the text that the key ended. An app calls `focusText(root.focus.text())` after each frame: the IME shows its candidates at the caret of that text, and gives its run up where the app ended it. The clipboard is a `Clipboard`, which `SdlPlatform` is, and the app hands it to its `ui.UiRoot` once:

```sx
root.clipboard = (*plat) as ui.Clipboard;
```

**Cut, copy and paste on UIKit** — `UIKitPlatform` is a `Clipboard` too: it reads and writes the string of the general pasteboard, and an app hands it to its `ui.UiRoot` as an SDL app does. The view of `modules/platform/uikit_app.sx` takes the standard edit actions Cut, Copy, Paste and Select All on the text of the focused field. The system edit menu sends them, and so do ⌘X, ⌘C, ⌘V and ⌘A on a hardware keyboard. ⌘Z and ⇧⌘Z are keys of the field. The buttons over the keyboard of an iPad, a swipe of three fingers and a shake undo and redo too. The view takes cut and copy while the field has a selection and is not secure, paste while the pasteboard holds a string, and select all while the field has text that is not all selected. It takes none while the user composes a word. A tap that begins and ends on the focused field shows the edit menu at the caret, and Select All shows it again. A paste reads the pasteboard inside its action, so iOS asks the user no leave to paste.

**Typed text on iOS and Android** — the system types into the text of the focused field itself, which the app hands on after each frame with `focusText(root.focus.text())`. UIKit and an Android IME read the text around the caret and change what they typed before: a correction, a suggestion, a swiped word. A tap on the keyboard on the screen is no key: its return key breaks the line in an editor, unless `returns` names it, and its Backspace runs no shortcut. A line break goes to the app as a `.text` event, so the named return key can send. A key of a hardware keyboard is a `.keyDown` first: the arrows, Return, and Backspace with a modifier are the field's own on iOS too, and a key that a shortcut of the app takes types nothing. The IME has the key before the app while the user composes a word: Return ends a word of Japanese, and behind a word of Korean it is a Return for the app too. The system hears of each change that the app makes to the text. A platform holds the text while it edits it. `tests/ios_typing.sh` and `tests/android_typing.sh` type on a simulator and an emulator, with the keyboard on the screen and with a hardware one.

**Cut, copy and paste on Android** — `AndroidPlatform` is a `Clipboard` too: it reads and writes the primary clip of the `ClipboardManager` from any thread, and an app hands it to its `ui.UiRoot` as an SDL app does. `sxAndroidAttachTextInput` takes the manager from the application context. A touch that holds still on the focused field for half a second and lifts opens the floating text toolbar at the caret, from API 23. As on an `EditText`, the toolbar shows Cut and Copy over a selection, Paste while the clipboard holds a clip, and Select all while some of the text is not selected, and a secure field shows neither Cut, Copy nor Select all. The composed word ends as the toolbar opens. Each item reaches the field as the key of its edit, as Ctrl-X, Ctrl-C, Ctrl-V and Ctrl-A on a hardware keyboard do. Cut, Copy and Paste close the toolbar, and so do Back, a touch, typing and a focus that moves. Select all leaves it open over the selection.

**Selecting text on Android** — `AndroidPlatform.offerSelection` takes the selection of text that is not editable that a UI root offers, as `UIKitPlatform.offerSelection` does. The app hands it on after each frame, `gPlat.offerSelection(gRoot.selection.offer())`. While the offer asks for the menu and no field has the focus, the floating text toolbar shows over the selection and its handles, from API 23: Copy, and Select all while some of the text is not selected. The toolbar closes while a finger drags a handle and opens again when the finger lifts. Copy and Select all reach the root as the keys `.copy` and `.selectAll` in the next batch, so Copy puts the selected text on the clipboard. Copy and Back close the toolbar and leave the selection. A tap clears the selection and closes the toolbar.

**Selecting text on UIKit** — the view takes Copy and Select All on the selection of text that is not editable that a UI root offers, while no field has the focus. The app hands the platform what the root's selection offers after each frame, `gPlat.offerSelection(gRoot.selection.offer())`. The system edit menu shows over the selection while the offer asks for it, which a touch selection does while no finger moves it, and goes when the offer stops asking. Select All shows it again, over the selection the root offers next. Copy and Select All, from the menu or from ⌘C and ⌘A on a hardware keyboard, reach the root as the keys `.copy` and `.selectAll` in the next batch.

**Video and audio** — `AppleMediaPlayer.open(source)` of `modules/platform/apple_media.sx` plays a file or an `http` or `https` URL through AVFoundation on iOS and macOS, and is a `ui.MediaPlayer`. On Android, `AndroidMediaPlayer.open(plat, source)` of `modules/platform/android.sx` plays a file, an asset of the APK or an `http` or `https` URL through `android.media.MediaPlayer`. `ui.videoPlayer`, `ui.videoView` and `ui.audioPlayer` show a player in the layout, with the controls of an HTML media element. [docs/media.md](docs/media.md) describes the player and the views.

**Web pages** — `openWebPage(size, script)` on a `Platform` opens a `ui.WebPage`: it loads HTML from a string or from a URL, injects `script` before the scripts of each page, sends messages to the page and takes the messages that the page sends, and gives a snapshot of its pixels. It is a WKWebView on iOS and macOS, and on Android an `android.webkit.WebView` with no file access and no content access. On Linux it is WebKitGTK 4.1, whose pixels the scene draws, so the app draws over a page. On Windows it is a WebView2 of the runtime that is installed, and `openStoredWebPage(size, script, folder)` keeps the data of a page in the folder that the app gives. `ui.webView(page, pageSize)` places a page in the layout, scaled to its frame, and `platform.placeWebPages(root.snapshot.webList.items)` after each frame shows each page there. [docs/web.md](docs/web.md) describes the page, the view and the snapshots.

**A window with no title bar** — the option `titleBar = .transparent` of `ui.Host` and of an `SdlPlatform` lays a macOS window's content under a title bar that draws its buttons alone; any other host keeps the system's title bar. `windowButtons()` gives the frame those buttons cover, in the window's points from its top-left corner, for a toolbar to keep clear of, and null where the content lies under none: below the system's title bar, in full screen, on another host. From iPadOS 26 on an iPad draws the buttons over the content of a window that does not fill the screen: `safeInsets().top` ends below them, and `windowButtons()` gives their frame, so a title can stand beside them. They lie at the left, or at the right where the system reads from right to left. `dragRegion` answers whether a point of the content moves the window when dragged. The pointer over such a point is the window's, so the content receives a `.pointerLeave`; a gesture that began on the content keeps the pointer until its button is up. A Windows window has no drag region: SDL's hit test there takes the system's title bar, its buttons and the resize borders for content, so the platform sets none. Under the transparent title bar the active window moves by its drag region alone, so the content takes a press anywhere else in the title bar's strip.

```sx
inToolbar :: (point: ui.Point) -> bool => point.y < TOOLBAR_HEIGHT;

ui.Host.make(.{ title = "Patterns", titleBar = .transparent, dragRegion = inToolbar }, |host: *ui.Host| {
    if buttons := host.windowButtons() { toolbarLeading = buttons.maxX(); }
    host.show(page);
})
```

**UI fonts** — a `GlyphCache` holds the faces text is set in and packs their glyphs into one atlas: `init()` opens the atlas, and `addFace(path, family, weight)` loads a font file as the face of a family at a weight. Text names a family and a weight beside its size, as the `font` and the weight of a `ui.text`, the `family` and `weight` of a field, and as a `ui.Font` after the size given to `measureText`, `paragraphFor` and `rc.addText`. It is set in the loaded face of that family nearest the weight, in the order CSS matches weights; text that names no family, or one no face was loaded under, is set in the family of the first face loaded.

```sx
glyphs.init();
glyphs.addFace("assets/Outfit-Regular.ttf", "Outfit", 400);
glyphs.addFace("assets/Outfit-Bold.ttf", "Outfit", 700);
ui.setGlobalFont(glyphs);

ui.text("Add a stock", 16, 700);
```

On macOS and iOS, `addSystemFaces()` loads the system fonts CoreText gives: SF Pro as the family `SYSTEM_UI` (`"system-ui"`) and SF Mono as `UI_MONOSPACE` (`"ui-monospace"`), each upright and italic at the weights 100 to 900. CoreText shapes and draws the text of a system face. It sets a code point the face holds no glyph for in a font of the face's cascade list, at the face's weight and italic: an emoji in the colour emoji face, an ideograph, kana or hangul in a CJK face, a symbol in a symbol face, and bold Hebrew in a bold Hebrew face. A variation selector 16 asks for a colour face. A glyph CoreText sets in a font other than the face's is drawn in the face of that font. The cache adds that face to its fallbacks, at the weight of the font's traits, the first time CoreText uses the font. A code point no font holds draws as the box of LastResort, and a colour glyph is drawn in its own colours. Text in a font file face falls back to the system face of its weight and italic, SF Mono for a monospace face: a code point the file holds no glyph for, or one before a variation selector 16, is set in that system face, and a joiner, a variation selector, an emoji modifier or a tag stays in the face of the code point before it. A byte of the text that opens no UTF-8 sequence is U+FFFD. The Metal offscreen target opens on the same faces and falls back in the same way.

```sx
glyphs.init();
glyphs.addSystemFaces();
ui.text("Price 184.25", font = .{ family = UI_MONOSPACE });
```

On Android, `addSystemFaces()` loads the fonts that the device's `/system/etc/fonts.xml` names: the family `sans-serif` as `SYSTEM_UI` and `monospace` as `UI_MONOSPACE`, at the weights, styles and axis values that fonts.xml gives. The variable Roboto of Android 14 thus draws at the weights 100 to 900, upright and italic. `addAndroidFaces(system)` loads the same faces from an `AndroidSystem`: the files of the device, or those of an `AndroidImage`, the system image of an emulator. The families that fonts.xml gives no name are the fallback chain. A code point that a face of a font file holds no glyph for is set in the first family that holds one, in its font nearest to the face's weight and italic. A code point before a variation selector 16 tries the emoji families first, and one before a variation selector 15 tries the other families first. The cache draws the fonts of outlines, of colour bitmaps (CBDT) and of the colour layers of a version 0 `COLR` table. It passes over a font of the paints of a version 1 `COLR` alone, such as the `NotoColorEmoji.ttf` of Android 14, and sets emoji in the CBDT `NotoColorEmojiLegacy.ttf`. `addFace` takes the index of a font of a collection, such as Noto CJK's `.ttc`. The GLES3 offscreen target sets its text in the fonts of the API 34 system image of the Android SDK, as a device of that image sets it.

On Linux, `addSystemFaces()` loads the fonts of the desktop: the interface font as `SYSTEM_UI` and the monospace font as `UI_MONOSPACE`, upright and italic at the weights 100 to 900 that the fonts have. Their names are `font-name` and `monospace-font-name` of the GNOME interface settings, or the generic families `system-ui`, `sans-serif` and `monospace` of fontconfig on a host without these settings. `addDesktopFaces(interface, monospace)` loads the families that its two arguments name, each a list with commas between its names. Fontconfig finds the files, and its order for the weight and italic of a face is the fallback chain of the face. A code point that the face holds no glyph for is set in the first font of the chain that holds one. An emoji is set in a font of colour glyphs. The cache passes over a font of the paints of a version 1 `COLR` alone, and a font of CFF2 outlines. The program opens fontconfig, GIO and Pango at run time, so a build does not link them. `addSystemFaces()` is false on a host without fontconfig.

On Windows, `addSystemFaces()` loads the fonts that DirectWrite gives: the font that the settings name for message boxes, Segoe UI by default, as `SYSTEM_UI`, and Consolas as `UI_MONOSPACE`, or Courier New or Lucida Console on a system without it. Each is there at the weights and styles that the system has of it. A code point that a face holds no glyph for is set in the font that DirectWrite falls back to for the weight and italic of the face and the locale of the user. An emoji is set in Segoe UI Emoji: in colour where the font has the layers of a version 0 `COLR` table, else as its outlines. The cache passes over a fallback font whose glyph it does not draw. A system without one of these fonts sets the text in the fonts that it has. `addSystemFaces()` is false where the system has no interface font that the cache draws.

Text names the OpenType features it is shaped with the same way, as the `features` of a field and of a `ui.Font`: a set of `FontFeatures`, each member an OpenType tag. `tnum` sets every digit to one advance, so a column of numbers lines up and a price keeps its width as its digits change:

```sx
ui.text("184.25", font = .{ features = .tnum });
ui.measureText("184.25", 16.0, .{ features = .tnum });
```

**UI line height and letter spacing** — a `ui.TextStyle` has a `lineHeight` and a `tracking`, as CSS line-height and letter-spacing. `lineHeight`, in points, is the distance from one baseline to the next and the height of a line, with the glyphs centred in it; null takes the face's. `tracking`, in em of the face, is the space after each grapheme cluster: a letter with its marks, or an emoji sequence, takes one. The text measures, wraps, hits and selects with it. Text with a letter spacing sets no optional ligature, and the letters of a cursive script, such as Arabic, stay joined. `measureText`, `paragraphFor` and `layoutParagraph` take both by name:

```sx
BODY :: ui.TextStyle{ size = 13.0, lineHeight = 18.0, tracking = -0.005 };

ui.text("Body text that wraps onto a second line", style = BODY);
ui.measureText("BUY", 11.0, tracking = 0.12);
```

**UI boxes** — the dots on a view set its box: its size, what it paints and what it answers. Every builder of the library gives a `ui.View`, and every `ui.View` has them:

```sx
task_row :: (t: Task) -> ui.View =>
    ui.hstack(12) {
        status_icon(t);
        ui.text(t.title, lines = 1).wide();
        ui.button("Pin", ||_{ id = t.id } { pin(id); });
    }.pad(x = 12, y = 8).fill(paper, corner = 12, border = line)
        .onTap(||_{ id = t.id } { open(id); }, says = t.title);
```

A view has one box, and each dot sets one thing of it, so the last setting wins and their order says nothing. `.box()` starts a new box around the view: `ui.button("Save", save).pad(16)` is a button with more room in it, and `ui.button("Save", save).box().pad(16)` one with room around it. A box holds its view by a pointer, so boxes nest as deep as a program needs.

| Dot | What it sets |
|---|---|
| `.pad(8)`, `.pad(x = 12, top = 4)` | the room between the edges of the box and what it holds; a side it does not name keeps what it has |
| `.size(width = 200, height = 40)` | the size of the whole box, its padding within; an axis it does not name keeps what it has |
| `.wide()`, `.tall()` | as wide or as tall as there is room, which it shares with the others in its row or column that are |
| `.maxWidth(520)` | the most the box is wide |
| `.fill(paint, corner = 12, border = line, shadow = s)` | all the box is painted with: the paint, the corner, the border and its `borderWidth`, the shadows and the `backdropBlur`; with `covers = false` the paint lets the pointer through |
| `.clip()`, `.mask(paint)`, `.scalingText()` | how what it holds shows |
| `.opacity(0.5)` | how much of the box and what it holds shows |
| `.says("Work", heading = 1)` | what assistive technology hears for it |
| `.onTap(act)`, `.onPress(act)`, `.onDrag(act)`, `.onPinch(act)` | what a pointer on it does |
| `.fieldBox()` | the box is that of the text field in it, and takes the pointer for it |

The padding lies inside the fill, and the whole box takes the pointer. What a box holds has all the room inside the padding; in a box of a set height, what is shorter than it stands in its middle. What is taller or wider than a box of a set size starts at the top left corner of its room and runs on past the box. Nothing is cut without `.clip()` or `.mask()`. A view of an app's own takes the dots once a builder gives it back as a `ui.View`, or by `impl ui.Dots for Mine {}`.

**UI taps, presses, drags and pinches** — a box with `.onTap` is a button. A tap anywhere on it runs the handler, and so do Return and Space while it has the focus, which Tab gives it. A finger takes a control smaller than 44 by 44 points in an area of that size around its middle, up to halfway to a control beside it and inside the clip that cuts it, while a mouse and a pen take it in its frame. A ring shows the focus while the user works by keyboard, and goes at a press of the pointer. It says `says`, or else the texts in it. On a finished button `.onTap` takes the place of the button's own handler, and the button keeps its look, its focus and its name:

```sx
save_button().onTap(|| { save_as(); });

title_bar.onDrag(|d|_{ id } { move_window(id, d.by); });
map.onPinch(|p| { camera.zoomAt(p.at, camera.zoom * p.scale); });
window(w).onPress(||_{ id = w.id } { bring_to_front(id); });
```

`.onDrag` follows a pointer from the time it leaves its place, or leaves it one way with `way = .horizontal`. It gets a `ui.Drag`: the `phase` (`.began`, `.changed`, `.ended`, `.cancelled`), `by`, how far the pointer went since the step before, its `speed` in points a second, and `at`, where it is. `.onPinch` gets a `ui.Pinch`: `scale`, how many times further apart the fingers are than at the step before, `at`, halfway between them, and `by`, how far that point went. Each step is a change, so a handler keeps nothing between them. Lengths are in the points of the box, and `at` starts at its top left corner. A list, an editor or another view that scrolls in the box keeps a drag along its own direction, so a window is dragged by its bar while the list in it scrolls. A `ui.sheet` still closes by a pull down once the list in it shows its top.

The place in the source where a box gets its first handler names it, with how many boxes before it came from there; where that can change while a pointer is down, as in a loop or a helper, `ui.keyed(w.id) { … }` around it, `id =` or a helper's own `site = site` names it instead. A drag or a pinch whose box is gone from the next frame ends with `.cancelled`.

`.onPress` runs as the pointer goes down. The box is no button: it takes no focus and says nothing. A view in a box that takes the pointer itself comes first: a button in a row that takes taps, or in a window that takes presses, gets its own tap, and the box around it gets none.

What a view does not take from a pointer goes to the views that hold it, and never to a view that it covers. A box covers what lies under it where it has a paint, an `.onPress` or `.enabled(false)`. So a drag on a filled panel over a map does not move the map, and a drag on a filled pill in a list scrolls the list. A shade over the end of a list lets the pointer through with `covers = false`:

```sx
ui.zstack(ui.ALIGN_BOTTOM) {
    tasks();
    ui.vstack() {}.wide().size(height = 40).fill(fade, covers = false);
}
```

**UI shortcuts and focus** — `.onKey` gives a box a shortcut, and each one adds to those it has:

```sx
page()
    .onKey(ui.command('k'), open_search)
    .onKey(ui.command('k', shift = true), open_projects)
    .onKey(ui.key(.char('?')), show_help);
ui.textField(*find).onKey(ui.key(.down), next, repeats = true).onKey(ui.key(.enter), run);
```

`ui.command` is Command on a Mac and Control on the other systems, `ui.control` is Control on each, and `ui.key` is a key by its name or a sign by itself. `ui.key(.char('?'))` is the key that gives `?`, or Shift and `/`, as a US keyboard has it. A held key runs its handler once, and again for each repeat with `repeats = true`.

A key goes from one to the next until one takes it: the menu bar for a chord with Command, the shortcuts of the field or the button with the focus, the keys of the field itself, the menu bar for any other key, the boxes around it from the inside out, and then the other boxes of the page, wherever the focus is. A box with `.onTap` and a field have their shortcuts only while they have the focus. Where two boxes side by side have the same one, neither runs, and the key goes on to a box around both. While a field has the focus, a key that types goes to the field, so `j` can be a shortcut of the page and a letter in its search field. A key that a shortcut takes types nothing. Escape closes the top overlay where no view in it takes the key, and Tab moves the focus where none does.

A `ui.Shortcut` is a value to keep and to compare, and JSON holds it as a text: `"cmd+shift+k"`, `"ctrl+pageup"`, `"cmd+,"`. An app keeps the ones its user can change in a struct of its own, and `.onKey` takes an optional, so null is a command without a shortcut:

```sx
Keys :: struct {
    search: ?ui.Shortcut = ui.command('k');
    newTask: ?ui.Shortcut = null;
}
keys := json.parse(Keys, text) catch |e| { match e { case .Refused: |why| show(why); else: {} } Keys{} };
page().onKey(keys.search, open_search);
ui.shortcutField(*keys.newTask);
```

A text that is no shortcut is `json.ParseError.Refused` with the reason: `"cmd+shft+k": 'shft' is no modifier; cmd, ctrl, alt and shift are`. `cmd` in a text is what `ui.command` is, so one text serves each system. `shortcut.text()` writes the text, `shortcut.label()` is how a menu shows it, `⇧⌘K` on a Mac and `Ctrl+Shift+K` elsewhere, and `a.same(b)` tells whether two are one press on this system. A browser on a Mac is a Mac. `ui.shortcutField` records what its user presses while it has the focus. Backspace leaves no shortcut, and Escape and Tab leave the field.

`ui.focus` gives the focus to a field by its text, or to a view by an id that the app names. A handler can open a view and focus it at once; where the next frame does not show the view, the focus stays where it is:

```sx
ui.focus(*find);
card(n).onTap(open, id = ui.id("node", n.id));
ui.focus(ui.id("node", n.id));
```

A view of its own that takes keys is `ui.focusable(v, onKey = …)`, whose handler answers whether it took the key.

**UI room** — a build runs before the layout, so it does not know how much room a view gets. `ui.sized(build)` makes a view that takes whatever room there is, and runs its function for the size it gets:

```sx
ui.sized(|room| if room.width < 600.0 then phone() else desktop())
```

The function runs as the view is laid out, once a frame, in the context and under the key of the place it is written at, as a list builds its rows. State in it lasts as state does: a `ui.useState` that both layouts reach keeps its value, and one that only the other layout reaches is gone. Along an axis where nothing bounds the view, as the height in a scroll or in a dialog, the room is `f32.inf`, and the view is as long as what the function builds. A row that settles on another width than it asked about first runs the function for both, and only the build that shows claims state and presents overlays.

**UI scaling text** — text whose size changes from frame to frame, as in a popup an animation scales, misses the glyph cache in each frame and rasterizes its glyphs again. A box with `.scalingText()` draws the text it holds from the glyph bitmaps of the nearest of 16 size steps to an octave, each bitmap scaled to the text's size, so the frames of the animation find their bitmaps cached. A bitmap is scaled by about 3% at most, so the box turns it on only while the size changes:

```sx
popup.scalingText(grow.isAnimating());
```

Code that draws on a render context sets `rc.scalingText` while it adds such text.

**UI rich text** — a `ui.RichText` builds a paragraph a run at a time, each run in its own `ui.TextStyle`: a `size`, a `lineHeight`, a `tracking`, a `ui.Font` (a family, a weight, `italic`, `monospace` and features), a `color`, a `background`, `underline` and `strikethrough`, and the target of a link. A face is italic or monospace as its font file says. Italic text picks an italic face of its family before a nearer weight, and leans where the family has none; monospace text takes the family of the first monospace face loaded where its own has none. `ui.text` shows it, wraps it to the width it is offered and makes each piece of a link on a line a hit region: a tap hands the link's target to `onLink`, and the link says itself as a link. A run without a color has that of the palette. A line is as tall as its tallest run, and its runs share a baseline.

```sx
rich := ui.RichText{};
rich.append("Read the ");
rich.append("release notes", .{ color = ui.COLOR_BLUE, underline = true }, "https://example.com/notes");
ui.text(rich, onLink = |target| { openUrl(target); });
```

Text runs in either direction by the Unicode Bidirectional Algorithm (UAX #9). A paragraph takes the direction of its first strong letter, or the `ui.TextDirection` it names; each line shows in the order the algorithm gives, and a right-to-left paragraph aligns its lines to the right. The caret and the hit test follow the direction of the glyph under them.

**Markdown, highlighted code and ANSI text** — three modules give rich text. `markdown.parse(src, markdown.styles())` (`modules/ui/markdown.sx`) reads GitHub Flavored Markdown into a `markdown.Document` of blocks: paragraphs, headings, code, quotes, lists with task items, tables, images, HTML and rules. The text of each block is a `RichText`: emphasis is italic, strong text bold, code monospace on a background, deleted text struck through, and a link underlined in the accent colour with its target. `markdown.styles()` takes the palette, font and size in force, and `deinit` frees the document. `highlight.append(rich, src, language, base, colors)` (`modules/ui/highlight.sx`) adds source in bash, JavaScript, Markdown, Python, TypeScript or XML in the colours of its tokens, and `highlight.languageNamed` reads a code block's info word. A Markdown code block in one of these languages is highlighted. `ansi.append(rich, src, base, colors)` (`modules/ui/ansi.sx`) reads text with ANSI escape sequences: SGR sets the 16, 256 and 24-bit colours, bold, faint, italic, underline, inverse, hidden and strikethrough, OSC 8 sets links, and the other sequences show nothing. Each module has `COLORS_LIGHT`, `COLORS_DARK` and `colorsFor(appearance)`.

```sx
doc := markdown.parse("# Notes\n\nRead the [guide](https://example.com).\n", markdown.styles());
for b in doc.blocks.items {
    match b {
        case .paragraph: |r| ui.text(r);
        else: {}
    }
}
doc.deinit();
```

**UI text selection** — `ui.selectable(view)` is a selection area: each `ui.text` drawn in it declares its text to it in reading order, and a selection runs from a byte of one text to a byte of the same or a later one, over the runs of each text and the texts between. A root holds one selection, `root.selection`, and the area tints the selected text behind its glyphs.

```sx
ui.selectable(ui.vstack(8.0) {
    ui.text("Release notes");
    ui.text(rich, onLink = openLink);
});
```

A mouse press puts both ends at the pointer, and a drag takes the focus end with it. A press under shift moves the focus end alone, and a second and a third click select the word and the paragraph under the pointer. A touch that holds still on a word for `ui.LONG_PRESS_NS` selects it, where no context region opens, and once it leaves the slop its moves take the focus end with them. A touch selection shows two handles in the look of the platform the build targets, `ui.nativeHandleShape()`, or in the `ui.HandleShape` that `ui.selectable(view, handles = .drop)` names. `.knob` is UIKit's look: a bar at each end with a knob over the start and under the end. `.drop` is Android's look: a drop under the line at each end, its square corner at the end and its round body away from the selected text, in either direction of the text. A drag on a handle moves its end. A press on a link, a button or another region declared over the area selects nothing. A tap that does not begin on a handle clears the selection, after its own handler ran. With nothing focused, `.copy` puts the selected text on `uiClipboard`, the texts joined by a line break, `.selectAll` selects all the texts of the area, and Escape clears the selection. An end of a selection in a `ui.list` goes by the key of its row, so it stays with the row, also while that is not built. A copy has the text of every row between the ends, and `root.selection.read(|text| …)` hands an app that text once the frame drew. `root.selection.offer()` is what a host's copy menu serves: a `SelectionOffer` with the frame of the selected text that shows, the frame of its handles, whether the menu shows now, and whether all the text is selected.

**UI text that the user edits** — a `ui.Text` holds a text, its caret and selection, the steps of undo and the word that the user composes. The app keeps it and gives it to a view, `ui.textField` for one line and `ui.textEditor` for more:

```sx
name : ui.Text = .{};
ui.textField(*name, "Name", hint = "Ada", onSubmit = save);
ui.textEditor(*draft, "Message", hint = "Write a message", maxLines = 6, onSubmit = send);

send :: () { post(context.app.draft.take()); }      // the text, and the draft is empty after it
```

`text()` is what the user sees, the composed word too. `set` puts another text in its place, `insert` puts one at the caret, and `take` empties it. The app can call them at any time, also while the user composes a word, which then ends on the keyboard too. `text()` holds until the text changes. The app owns the `ui.Text`. It can move it, as a list that grows does, and it can give it back with `deinit()` while a field shows it or the keyboard edits it: what the user still types goes nowhere.

An editor wraps the text to its width and is as tall as its lines, between `minLines` and `maxLines`, or as the room where that is less. `.tall()` or a set height makes it taller. Text that is longer than the view scrolls in it, the one line of a field to the sides, and an edit or a move of the caret brings the caret into sight. The caret shows with the focus only. A field that loses the focus keeps the word that the user composes. The layout keeps each line that an edit did not touch, so a long text costs what a short one does.

A design draws a field in a box with padding, and often with an icon or a button in it. `.fieldBox()` on that box gives the field the presses, the drags and the scrolls of the whole box:

```sx
ui.hstack(8) {
    search_icon();
    ui.textField(*find, "Search").wide();
    ui.button("Clear", || { context.app.find.set(""); });
}.pad(12).fill(paper, corner = 8).fieldBox();
```

A press in the padding puts the caret at the nearest place in the text that shows. A button in the box keeps its own presses. Assistive technology reads the field once, with the frame of the box, before the other controls in it. A page that scrolls brings the whole box into sight when the field gets the focus. A field with `.enabled(false)` in the box takes nothing in the padding.

`onSubmit` runs on Return. In an editor that has one, Shift and Return break the line, and so does the return key of a screen keyboard, unless `returns = .send`, `.next`, `.search`, `.go` or `.done` gives that key a name. A field without `onSubmit` leaves Return to the page, and an editor without it breaks the line. `onChange` runs after the user changed the text, and not after the app did. A `secure` field shows a bullet for each character, and gives the clipboard nothing.

A mouse press puts the caret at the pointer and a drag selects; a press under shift extends the selection, and two and three clicks select the word and the line up to its breaks. A touch tap puts the caret at the touch, and a touch that holds selects the word. The arrows move the caret by a character, up and down by a line at the x it keeps. On a Mac and on iOS they move by a word with Option, and to the ends of the line and of the text with Command. Elsewhere they move by a word with Control, and Home and End with Control go to the ends of the text. Shift extends the selection with each of them, and Backspace and Delete remove as far as the arrow with the same modifier moves. A character is a grapheme cluster, such as a family emoji. An apostrophe between two letters is part of the word, and so is a point or a comma between two digits. A word of Japanese or Chinese is characters of one kind: Han characters, hiragana or katakana. A line ending that is pasted, `\r\n` or `\r`, is one line break, and a field takes the lines of a paste as one line. Each edit is a step of undo, and a run of typing with its composed words, of backspaces or of forward deletes is one step until the caret moves.

**UI terminal** — `term.Terminal` (`modules/std/term.sx`) is a terminal emulator. `feed` reads the bytes a program writes, through the VT/xterm parser `term.Parser`, into a screen of styled cells, a scrollback of the lines that leave its top, and an alternate screen. `key` and `typeText` put the bytes of keys, pastes and typed text in `output()` as the modes the program set say, and the answers to its queries go there too. `consume(n)` drops the bytes the program has read. `resize(rows, cols)` changes the screen: the rows above the caret go to the scrollback when it shrinks and come back when it grows. `ui.terminalView(*terminal, onResize)` draws it in a monospace face and the ANSI colours of the appearance. It resizes the terminal to the cells its frame holds and hands the new size to `onResize`, scroll input moves the scrollback by whole lines, and the keys and text typed while it has the focus go to the program, Tab included.

```sx
shell := term.Terminal.init(24, 80);
shell.feed(fromProgram);
ui.terminalView(*shell, |size| { resizePty(size); });
```

**Graph layout** — `graph.LayeredGraph` (`modules/ui/graph.sx`) lays out a directed graph in layers. Each connected component goes through greedy cycle breaking, network simplex layering, dummy nodes on long edges, barycenter layer sweeps and Brandes-Köpf placement, and the components stack across the layers. Each edge end gets its own point on its node's side; a node's `outs` are ports in a fixed order, and an edge names the one it leaves by. A node with outs has its sides fixed: an edge that names no out leaves by a port after the outs, and each edge into the node comes into the side before it. `layout()` gives each node its frame and each edge its points, orthogonal or polyline, in one of four directions. An edge against the direction comes back reversed, and at a node with outs it turns round the node into its side, through a dummy beside the node. With orthogonal routes, the bends between two layers take slots in the order with the fewest overlaps of two lines, and then the fewest crossings, and of two bends that would run on one line in either order, one splits round a jog. With polyline routes, a gap is the narrowest that keeps each route within `maxSlant` degrees of the direction, 70 by default, and at least `layerSpacing`. A route runs in one line between two layers next to each other, and bends at the end of its layer only when that line would run through another node. The placement across the layers is the balanced one of the four Brandes-Köpf alignments. A node shallower than its layer sits in it by the share of its ports that edges leave by, and the self loops of a node nest over it. `graph.Simulation` is d3-force-3d's force simulation: the same start spiral, cooling, velocity decay and seeded random source, with link, many-body (a Barnes-Hut octree), center, axis, radial and collide forces and fixed nodes, so a graph comes to rest at the same points as there.

```sx
g : graph.LayeredGraph = .{ options = .{ direction = .down } };
plan := g.addNode(80.0, 40.0, 2);
g.addEdge(plan, g.addNode(80.0, 40.0), 0);
g.layout();

sim : graph.Simulation = .{ link = .{}, charge = .{}, center = .{} };
for _ in 0..12 { sim.addNode(); }
sim.addLink(0, 1);
sim.run();
```

**3D graph scene** — `Scene` (`modules/gpu/scene.sx`) holds nodes as spheres and edges as tubes, and `SceneRenderer` draws it into the open frame or pass of a `GPU` with depth, one instanced draw for each, in MSL or GLSL ES. An `OrbitCamera` orbits, pans with the screen, zooms, fits the scene's bounds, projects a point to the screen and casts the ray under a screen point. `scene.pick(camera, x, y, width, height)` gives the nearest node under the point, else the nearest edge.

```sx
camera.fit(center, radius, w, h);
renderer.draw(*scene, camera, w, h);
if hit := scene.pick(camera, touch.x, touch.y, w, h, 6.0) { select(hit.kind, hit.index); }
```

**UI shadows** — a box casts a `ui.Shadow`: an `offset`, a `blur` radius, a `spread` and a `color`, each read as CSS reads them in `box-shadow`. A box's `shadow` falls around it and does not show through it; its `insetShadow` falls inside its edge, over its fill and inside its border. `.fill` takes both, and the box casts them with or without a paint:

```sx
tabs.fill(SURFACE, corner = 22,
    shadow = ui.Shadow{ offset = .{ x = 0.0, y = 12.0 }, blur = 30.0, color = ui.Color.rgba(0, 0, 0, 153) });
```

Code that draws on a render context casts them with `rc.addShadow(frame, radius, shadow)` and `rc.addInsetShadow(frame, radius, shadow)`.

**UI backdrop blur** — a box blurs what the frame has drawn under it. Its `backdropBlur` is the deviation of a Gaussian, the length CSS reads in `backdrop-filter: blur()`. The blur fills the box inside its corners, under the box's shadow and fill, so a translucent paint tints the blurred content and what the box holds draws sharp over it:

```sx
tabs.fill(ui.Color.rgba(24, 24, 28, 189), corner = 22, backdropBlur = 18);
```

Code that draws on a render context blurs with `rc.addBackdropBlur(frame, radius, blur)`.

**UI clips** — a box with `.clip()` shows what it holds inside itself only, its corners rounded by the `corner` of its fill:

```sx
photo.fill(corner = 22).clip();
```

Code that draws on a render context clips with `rc.pushClip(frame, radius)`, which cuts what is drawn until its `rc.popClip()`. A clip inside another cuts to both. A region for a tap, focus, scroll or pan declared inside a clip is bounded by the clip's `frame`, corners included. What takes the focus in a `ui.scroll` is reached by Tab out of sight too.

**UI masks** — a box with a `.mask(paint)` shows what it holds through the alpha of that paint laid over the box, as CSS's `mask-image` does: whole where the paint is opaque, gone where it is clear. The paint is a `Paint` as a fill takes, so a gradient from opaque to clear fades the content out along an edge, and a colour's alpha is one opacity for all of it. The fill of the box itself, its border and its shadows are not masked. Rows that fade out over the last fifth of their box:

```sx
FADE :: ui.LinearGradient{
    from = .{ x = 0.5, y = 0.8 },
    to = .{ x = 0.5, y = 1.0 },
    stops = .[
        .{ at = 0.0, color = .{ r = 0, g = 0, b = 0, a = 255 } },
        .{ at = 1.0, color = .{ r = 0, g = 0, b = 0, a = 0 } },
    ],
};
rows.mask(FADE);
```

Code that draws on a render context masks with `rc.pushMask(box, paint)`, which masks what is drawn until its `rc.popMask()`. What is drawn shows as one picture: where two things overlap, the one under shows no more than it would with no mask. A mask is also the clip to its `box`, for what is drawn and for the regions declared inside it.

**Water** — code that draws on a render context shows a texture, a `Bitmap` or the colour of a render target as water. A `WaterFlow` moves what the water shows across, a sine down the frame whose crests run at `speed` points a second at its `time`. Each of up to `WATER_RIPPLES` (8) rings moves it away from the ring's `center`, `amplitude` points at the ring's `radius`; a ring that grows its radius from frame to frame spreads. A reflection shows its source upside down, its top the waterline, and its alpha fades from `near` there to `far` at the bottom:

```sx
rings : [1]WaterRipple = .[.{ center = tap, radius = 60.0 * age, width = 24.0, amplitude = 6.0 * (1.0 - age) }];
flow := WaterFlow{ amplitude = 2.0, wavelength = 48.0, speed = 20.0, time = seconds };
rc.addWaterSurface(pond, .bitmap(*ripplesOnSand), .{ flow = flow, ripples = rings[..] });
rc.addWaterReflection(lake, .target(skyline), .{ flow = flow }, .{ near = 0.7, far = 0.0 });
```

Water is cut by the clips and the opacity around it.

**UI text** — `ui.text(text, size, weight, color)` is a view of text that wraps to the width it is offered. What the call does not name comes from its `style`, a `ui.TextStyle`, and without one from the app: `uiFontSize`, `uiFontFamily`, `uiFontWeight` and the palette of the context.

```sx
ui.text(title, 20, 600, lines = 1);                 // ends in "…"
ui.text("Work", style = HEADING).says(heading = 1);
ui.text(why, 13, color = look.muted, align = .center).wide();
```

Text that takes more than its `lines` is cut after a whole letter, a grapheme cluster, and an ellipsis ends it. `align` is where its lines stand. Text is as large as the user asked the system for, which `ui.Host` reads: the size and the line height grow by `uiTextScale`, and `scale = false` keeps them. A text says itself to assistive technology.

**UI controls** — each control takes the focus, answers its keys and says its name once. A control over a value the app owns takes a pointer to it, and writes it from its input:

```sx
ui.button("Save", save, icon = *SAVE, enabled = ready);
ui.toggle(*settings.sound, "Sound");                 // a tap, Return and Space flip it
ui.checkbox(*item.done, "Done");
ui.slider(*settings.volume, "Volume", 0.0, 100.0);   // a drag across it, the arrows, Home and End move it
ui.progress(done / total, "Upload");
ui.spinner("Loading");
ui.icon(*SAVE, 16);  ui.image(cache, "cat.jpg", data);  ui.divider();  ui.spacer();
ui.codeField(*code, 6);                              // a cell for each of six characters
```

A button, a toggle and a checkbox show their label, and a slider, a progress bar and a spinner only say it. A settings row that has its own text leaves the label out and names the switch: `ui.hstack(8) { ui.text("Sound").wide(); ui.toggle(*settings.sound, says = "Sound"); }`. A toggle and a checkbox with neither do not compile. `says =` gives one of the three another name than the text that shows. `enabled = false` turns a control off: it is fainter, takes no focus and no input, keeps a tap from what lies under it, and says that it is off. `.enabled(false)` does the same to any view and to all it holds.

`ui.announce("Saved")` has a screen reader say a text that no view shows. An app with a loop of its own hands `root.announced` to `Platform.announce` and calls `root.clearAnnounced()`; `ui.Host` does it.

A slider declares a `.horizontal` pan region, and the left edge of a page a `.right` one: a pointer that leaves the slop goes to the top pan region under its down point whose `PanDirection` it moved in, more along that way than across it, so a drag down a slider in a list scrolls the list. A code field holds as many characters as it has cells, and of a longer text it keeps the first ones. It asks for a number pad (`KeyboardType.number`) and for the code a message brought (`TextContentType.oneTimeCode`). A text field asks for the letters its keyboard capitalizes and for whether it corrects apart from the keyboard's layout: `ui.textField(*ticker, capitals = .all, correction = false)` is the letter keyboard with every letter a capital and nothing corrected. A field that sets neither is capitalized by sentence and corrected when it holds prose, and neither when it is secure, an email, a number, a username, a password or a one-time code.

**UI pages** — an app owns its history of pages, a `ui.Nav` of its own route type, and `ui.router` shows it. The page on top is built, and while pages move, each page that shows:

```sx
Route :: enum { list; stock: string; }

app.nav = ui.Nav(Route).init(.list);
app.nav.push(.stock("AAPL"));                        // app.nav.pop() goes back

ui.router(*app.nav, |to: Route| -> ui.View {
    match to { case .list: list(); case .stock: |s| stock(s); }
})
```

A page keeps its state, each `ui.useState` in it, for as long as it is in the history: under other pages, and while the app shows something else. As the user goes back to it, the control that had the focus before has it again, unless it is a text field, which would bring up the keyboard. A finger that starts at the left edge takes the page back with it, one point for each point, and so do two fingers on the trackpad of an iPad, and of a Mac where the user has that turned on. Let go past 34 % of the way, or at 520 points a second, the page goes on at the speed of the finger, and otherwise it comes home. A finger that comes down on a page that still moves catches it: the page stands still, goes with the finger from that point on, and goes on where it was going if the finger lifts and did not move it. What is on a page that moves is not hovered, and that finger does not press it, but it can scroll a list there. A page that has something of its own at its left edge says where a swipe starts, and the numbers are the app's to set:

```sx
ui.swipeFrom(|at: ui.Point| at.x < board.left);      // in the build of the page
app.nav.swipe.commit = 0.5;
app.nav.onStep = |s: ui.NavStep| { if s == .popped { save(); } };
```

`onStep` tells of a page that a finger takes (`.began`), that would go if it were let go now (`.ready`), that is out of the history (`.popped`), that left the screen (`.gone`), and that came home (`.kept`). `ready` taps the finger too, as `ui.haptic(.soft, 0.35)` does.

The pages slide, and with Reduce Motion they fade in their place. A router given a look draws each page by it. `p.away` is 0 for a page in its place and 1 for one that is gone, `p.covered` is how much of it the pages over it cover, and `p.above` is the route of the next page over it. A look that moves the page below does it by `p.trails`, which is `p.covered` until a finger takes that page:

```sx
ui.router(*app.nav, page, |g: *ui.Pen, p: *ui.Place(Route)| {
    g.fade(1.0 - p.away);
    g.page(p, x = 40.0 * p.away);
})
```

A text, an icon or an image that two pages both show travels from the one to the other. Each page names it by the same key, which names one view of a page, and the look asks where it is:

```sx
ui.text(level.name, 22).travels(level.id)            // in the row
ui.text(level.name, 40).travels(level.id)            // on the page

g.clip(g.travelling(card), math.lerp(g.screenCorner, 18.0, p.away));
g.move(g.travelled(level.id));
g.page(p);
```

While the pages move, the router draws the name once, over both, and each letter of it goes straight from its place on the one page to its place on the other. The clips and the opacity around it, and the mask of the name itself, go over from those of the one page to those of the other. Where a third page that shows the name moves over the two, the name goes from its place there toward where it is between them. Where the look also moves a page for another one, as the list that trails a page which leaves, the name goes to where that page shows it now. For this the router first calls the look with a `g` that draws nothing, so a look can be called more than once for a page in a frame. `g.travelled(key)` is how far it is from its place on the page that is drawn, so a page moved by it goes with the name. `g.travelling(key)` is where a box is on the way, and a page without that box counts as the box itself, so a card opens into its page. `g.screenCorner` is the radius of the corners of the screen. A name that the pages do not show alike, such as one that is cut short, stays on them. `g.travels(key)` tells whether the view is on its way at all: it is not where one of the pages has it scrolled out of sight, or where the mask of a box around it hides a part of it, as at the faded edge of a list, and with Reduce Motion nothing travels. A look can call `ui.slide(g, p)` then.

The Back of Android moves the page too, with no code of the app. What else moves a page, such as a view of the app's own, calls `nav.grab(at, travel, ns)`, `nav.drag(at, ns)`, and `nav.commit(ns)` or `nav.cancel()`. `tests/ios_pages.sh` and `tests/android_pages.sh` check each frame of such swipes on a simulator and an emulator.

**UI pinch** — `.onPinch` on a box follows a pinch. A view that draws itself declares a pinch region in its `render` as it declares a pan region, and its closure gets a `ui.PinchGesture`: the `phase` (`.began`, `.changed`, `.ended`, `.cancelled`), the `scale`, which is the fingers' distance over their distance where the pinch began, and the `midpoint`, halfway between them, with `step` and `by`, how much the two changed since the gesture before:

```sx
rc.pinchRegion(id.value, frame, mem.closure(|g: *ui.PinchGesture|_{ chart } {
    chart.zoom(g.phase, g.scale, g.midpoint)
}));
```

A finger that goes down in a pinch region while another finger lies in it makes the region's pinch with that finger. The first finger can already pan the region or drag a list that holds it: the pan ends `.cancelled` and the list's drag is cancelled, so the list stops. A lift of either finger ends the pinch, and a cancel cancels it; the finger left down does nothing more. With one finger down, a pinch region changes nothing. Outside a pinch, a region serves one finger at a time: a finger that goes down takes no button, list or pan region where another finger holds one under it, so two fingers on one button tap it once. A trackpad's pinch arrives as `InputEvent.pinch`, with its scale since it began, and reaches the pinch region under the pointer. The UIKit host hands UI each touch as a pointer of its own. An Android Activity hands each `MotionEvent` to `sxAndroidPushMotionEvent(plat, event)`, which takes every pointer the event names with its id. The SDL host hands on the trackpad's pinch at the pointer.

**UI overlays** — a dialog, a sheet, a menu, a popover, a tooltip and toasts are dots of the view they belong to. A block builds what a dialog, a sheet, a menu or a popover shows:

```sx
page().sheet(*app.editing) { form(); ui.button("Done", close); }
page().dialog(*app.searching, width = 560) { switcher(); }
label().menu() {
    ui.menuItem("New", new_file, key = ui.command('n'), icon = *PLUS);
    ui.divider();
    ui.menuItem("Grid", flip_grid, checked = app.grid);
}
task_row(t).contextMenu() { ui.menuItem("Delete", ||_{ id = t.id } { remove(id); }, key = ui.command('d')); }
info().popover(*app.info) { ui.text("Saved a minute ago"); }
icon_button().tooltip("Search");
page().toasts(*app.toasts)
```

A dialog, a sheet and a popover show while the flag is set, and closing one clears it. A dialog is 320 points wide where `width` says nothing. All but a tooltip and toasts are as tall as their content, never taller than the screen, and scroll content that is. A `.menu()` opens by a tap, Return, Space and Down, also on a finished button, and a `.contextMenu()` by a secondary click or a long press, at the pointer. SX draws both on every system. A menu item runs its action and closes the menu; the shortcut it shows runs it while the menu is open.

An overlay that takes input takes it from all that is under it, which a screen reader does not read either, and Tab stays in it. It takes the focus as it opens. As it closes, the control that opened it has the focus again, or the field that the user types in. Escape closes the overlay on top, unless a field composes a word, and so does the Back of Android. The overlays of a page of a `ui.router` wait while another page covers it.

`uiOverlayLook` of the context has the look of dialogs, sheets, menus and popovers: their `surface`, `border`, `corner`, `shadow` and `backdropBlur`, and the `shade` over what is under a dialog or a sheet. Without a `surface` they have that of the palette, and without a `corner` that of their kind:

```sx
push .{ uiOverlayLook = .{ surface = PAPER, shade = DIM, corner = 18.0 } } { page().dialog(*app.asking) { … } }
```

**UI drawing** — `ui.draw(act)` is a view that a function draws by hand, each frame. It takes the room it is offered, or the size its box sets:

```sx
ui.draw(|g| {
    g.through(*map.camera);
    g.stroke(*edge, line, .{ width = 1.3 });
    g.text("Parser", .{ x = 20, y = 8 }, 12, 600);
    for n in map.nodes { g.view(node(n), n.frame); }
}).moves(*map.camera).clip()
```

Coordinates start at the top left corner of the view, and `g.size` is its size. `g.fill` and `g.stroke` draw a `ui.Path`, `g.text` a line of text, and `g.view` places a view in a frame: its taps, its keys, its focus and its spoken name work where it shows. `g.translate`, `g.scale` and `g.rotate` change the coordinates of what is drawn after. Under a turn a text and a view stand upright. A panel that the function paints covers what lies under it where the function calls `g.rc.cover(frame)`, before it draws what the panel holds. The function runs in the context and under the key of the place where it is written, so state in it lasts as state there does.

Code that declares a region by hand, with `rc.hitRegion`, `rc.panRegion`, `rc.scrollRegion` and the like, also says where the view of that region ends. It calls `rc.endRegions` after it has drawn what the view holds:

```sx
from := rc.regionCounts();
rc.panRegion(id, frame, .down, pull);
to := rc.regionCounts();
draw_buttons(rc, frame);
rc.endRegions(from, to);
```

Without that call the view ends where it declared the region, so what it draws after lies over the region and not in it. A filled button in a panel then takes the wheel and the drag from the panel: neither reaches the panel when it starts on the button. A scroll region with a `ui.ScrollMotion`, such as that of `rc.scrollArea`, ends by itself with the clip around its content.

`g.through(camera)` shows what is drawn after as a `ui.Camera` sees it: from its `origin`, `zoom` times as large. Text, strokes, views, their corners and their shadows scale, and the border of a box keeps its width. `camera.zoomAt(point, to)` keeps what shows at the point in its place, between `camera.least` and `camera.most`; `camera.move(by)` moves the drawing, and `camera.under(point)` is the point of the drawing that shows there. With `.moves(*camera)` the user moves it: a drag and a trackpad move it, a pinch and the wheel zoom it at the pointer. A view in the drawing that answers a drag or a scroll takes it first.

**UI menu bar** — a page builds the menu bar of a Mac app with its views, in each frame, so its items are named, on and checked as the app is:

```sx
ui.menuBar() {
    ui.appMenu() { ui.menuItem("Settings…", open_settings, key = ui.command(',')); };
    ui.menu("File") {
        ui.menuItem("New canvas", new_canvas, key = ui.command('n'));
        ui.menu("Open recent") { for c in recent { ui.menuItem(c.name, ||_{ c } { open(c); }); } };
        ui.divider();
        ui.standardItem(.close);
    };
    ui.standardMenu(.edit);
    ui.standardMenu(.window);
}
```

The first menu is that of the app, with About, Hide and Quit, and `ui.appMenu` adds to it. `ui.standardItem` is an item that the system runs: Undo, Redo, Cut, Copy, Paste and Select All go to the field that has the focus, or to the web page that has the keyboard, and Quit ends the loop of the app as `.quit` does. An item runs once for a click, for its shortcut and for VoiceOver. The bar has a chord with Command before the page, which does not get it as a key too; an item that is off leaves it to the page. A shortcut without Command comes after the control that has the focus. An icon of an item shows only in a menu that SX draws.

A Mac alone shows the bar. On the other systems `Platform.showMenuBar` raises `Unsupported`, nothing shows, and the items run by their shortcuts. An app with a loop of its own hands `root.snapshot.menuBar` to `Platform.showMenuBar` after each frame; `ui.Host` does it.

**UI drag and drop** — `.draggable(items)` makes a view a drag source that carries `ui.DropItem`s (`.text`, `.url`, `.file`), and `.onDrop(act)` makes a view a drop target, whose closure gets a `ui.Drop`: the point where it lands and the items:

```sx
target := ui.elementId();
fill := if ui.isDropTargeted(target) then ui.palette().accent else ui.palette().surface;
ui.text("Done").fill(fill).onDrop(|d| { board.move(d.items); }, id = target);
```

A mouse drags a draggable view once it leaves the slop, before a list or a pan region takes the pointer. A touch or a pen lifts it once it holds still for `ui.LONG_PRESS_NS`, where no context menu opens, and a touch that moves first scrolls the list as before. While a pointer carries the view, a copy of it follows the pointer over the tree, `ui.isDragged(id)` holds for the source, and `ui.isDropTargeted(id)` for the top drop target under the pointer. The release hands the target the items the source declares in the frame of the release. A release on no target, or a cancel, drops nothing. A drag from another app reaches the same targets through the root: the app hands `PlatformEvent.dropOver`, `dropExit` and `drop` to `root.dropOver(at)`, `root.dropExit()` and `root.drop(d)`.

**File pickers, and drops from other apps** — on a `Platform`. `pickFiles(types, multiple)` shows the system's file picker for the MIME types given: a type, a family such as `image/*`, and `*/*` for any file. What the user picks arrives as `PlatformEvent.picked`, a `[]FileItem` with the `path` of a copy the app owns, the `name` the user saw and the MIME `type`, `application/octet-stream` where the host knows none. A picker the user closed, or that the system cannot show, picks no file. A drag from another app over the view or the window gives `dropOver(at)` as it moves, `dropExit` as it leaves or ends without a drop, and `drop` with its `DropItem`s once the host copied the files.

```sx
plat.pickFiles(.["image/*", "application/pdf"], true);

for e in plat.pollEvents() {
    match e {
        case .picked: |files| { for f in files { note.attach(f.path, f.name, f.type); } }
        case .dropOver: |at| { root.dropOver(at); }
        case .dropExit: { root.dropExit(); }
        case .drop: |d| { root.drop(d); }
        else: {}
    }
}
```

An `SdlPlatform` shows SDL's file dialog, which on Linux is the desktop portal's or Zenity's. The dialog lists files by the extensions that `mime.EXTENSIONS` (`modules/std/mime.sx`) has for the types, and every file where it has none for one of them. A thread copies each file into a new directory of the temporary directory. A folder is left out. A dropped text is one `text`, and SDL gives a dropped link as a text.

`pickPhotos(multiple)` on a `Platform` shows the system's photo picker, and the photos arrive as `picked` too. The SDL and browser hosts show the file picker for `image/*`. The photo picker of a `UIKitPlatform` needs no leave to read the library and gives each photo in its first image type, JPEG for a HEIC photo. The view takes a drop from another app on iPad: a link or a text as itself, and anything else as a copy of its file in the temporary directory.

On an `AndroidPlatform`, the file picker is `ACTION_OPEN_DOCUMENT`, and `pickPhotos(multiple)` shows the photo picker: the system's from API 33, which needs no leave to read the photos, and below it an app that gets content of an image type. `ui.Activity` hands what the user picked on, and an Activity that does not extend it hands `onActivityResult` to `sxAndroidActivityResult`. A thread of the host reads each `content://` URI the picker gives through the `ContentResolver` and copies its bytes into a directory of its own under the app's cache directory, with the name and the MIME type the provider gives. The view takes a drag from another app, such as a file from Files, in split screen and in a free-form window: a content URI as a copy of its file, any other URI as `url` and a text as `text`. From API 24 the drop gets the permissions to read the URIs of the other app, which go once the files are copied.

**Dictation** — on a `Platform`, on iOS, Android and macOS. `dictate(text.document())` dictates what the user says into a `ui.Text`, through the system speech recognition and the microphone:

```sx
ui.button("Dictate", || { platform.dictate(draft.document()) catch { note.say("This host does not dictate."); }; });
ui.button("Stop", || { platform.stopDictation(); });
```

The first dictation asks the user to let the app recognize speech and hear the microphone, with the reasons the build gives in `@BuildOptions.speechRecognitionUsage` and `microphoneUsage`, which the Info.plist states. An app that asks without them is stopped. While the microphone hears, each transcription shows as the composed word of the text, and the final one ends it. A space separates the dictated text from the text on each side where neither has one. `stopDictation()` stops the microphone, and the last words land when the recognizer gives its final text. `cancelDictation()` ends the dictation at once and keeps the text that shows. A keyboard edit of the text ends the dictation first, with what it heard, and so does an app that takes the text, and the microphone stops as `stopDictation()` stops it when the system shows none of the app: as the UIKit scene enters the background, or as the Android Activity stops. Each dictation ends with one `PlatformEvent.dictationEnded`: `.done`, `.denied`, `.unavailable` where the user's language has no recognizer now or the device has no microphone, or `.failed` with the reason of the system.

On an `AndroidPlatform` the dictation goes through `android.speech.SpeechRecognizer`, in free form with partial results, and the recognizer gives its final text once the user stops speaking. From API 23 the first dictation asks the user to let the app record audio. `ui.Activity` hands the answer on, and an Activity that does not extend it hands `onRequestPermissionsResult` to `sxAndroidPermissionsAnswered`:

```sx
onRequestPermissionsResult :: (self: *Self, requestCode: i32, permissions: *JObject, grantResults: *JObject) @JniMethod(descriptor = "(I[Ljava/lang/String;[I)V") {
    sxAndroidPermissionsAnswered(gPlat, context.jni, requestCode, grantResults);
}
```

With a reason in `microphoneUsage` the manifest claims `android.permission.RECORD_AUDIO`, and with one in `speechRecognitionUsage` it queries the `android.speech.RecognitionService` intent, without which an app does not see the recognizer from API 30. A device with no recognition service ends the dictation `.unavailable`. A recognizer that heard no speech, or none it matched, ends it `.done`. A stop of the Activity stops the microphone as `stopDictation()` does.

On macOS an `SdlPlatform` dictates from the app's bundle, whose Info.plist states the reasons, and a dictation outside a bundle ends `.unavailable`. What the user types into the text ends the dictation first. Linux, Windows and a browser raise `PlatformErr.Unsupported`.

**UI hover** — a build reads `ui.isHovered(id)` beside `ui.isPressed(id)`, under the id an element declares its hit region with, and styles the element by the pointer over it:

```sx
id := ui.elementId();
fill := if ui.isPressed(id) then ui.Color.rgba(255, 255, 255, 40)
    else if ui.isHovered(id) then ui.Color.rgba(255, 255, 255, 20)
    else ui.COLOR_TRANSPARENT;
row(name).fill(fill).onTap(open, id = id);
```

A mouse hovers the top hit region where its latest event put it, pressed or not, so a button inside a row takes the hover from the row, and a release leaves the hover where the button came up; a touch hovers nothing. The region is found again in each frame that commits, so rows that scroll under a mouse at rest light in turn. The SDL, browser and UIKit platforms report motion with no button down as `.pointerHover` and the mouse leaving the window as `.pointerLeave`, after which nothing is hovered, and an app pushes both to its root's queue with a batch's other `.input` events.

**What a UI view says** — a view says to assistive technology what it is, its label and its state, in facts that hold together: a button can be chosen and disabled too. A text says itself, and each control its label and its state. `.says` sets the facts that it names, and the view keeps the others:

```sx
ui.toggle(*settings.night, "Alerts").says("Night alerts")     // another label; it still says whether it is on
ui.text("Work", 27, 600).says(heading = 1)
tab.onTap(pick).says(chosen = i == at)                        // a button, chosen or not
map.says("The way home", .image)
disk.says("Disk", value = "40%", change = |by: i64| { resize(by); })    // the user moves the value by a step
back_icon().onTap(go_back, says = "Back")
dots.silent()                                                 // no element
stock_row(stock).onTap(open).saysBy(||_{ stock } -> ui.Spoken {
    .{ label = format("{}, {}", stock.symbol, stock.price) }
});
```

`saysBy` runs only while something reads the screen. The last call that names a fact wins, and a label or a value after `silent()` is heard. The roles are `text`, `button`, `link`, `image`, `toggle`, `field`, `slider` and `progress`. A field says its text, a secure field none of it, and a code field how many characters it has. `ui.draw(paint, says = "Sales in May")` makes a drawing an image of that name, and a view in it that acts says its own. On iOS a web page is read in its place among the other views, and on macOS after them.

A text and a control that are both direct children of one `ui.hstack` and have exactly the same words are read once, as the control, over both, where the text says no other fact: `ui.hstack { ui.text("Alerts").wide(); ui.toggle(*on, says = "Alerts"); }`.

A box that says something, or takes taps, says it for all in it that only reads: a row is one button, and not a button and three texts. What acts in it stays an element of its own. A box that takes no taps names the one control it holds, where it holds nothing else that is read. The one text, picture or bar in a box keeps each fact that the box leaves out: `ui.progress(0.25, "Upload").says("Files")` still says 25%. Of more of them the box has the words, and whether one is chosen or a heading. A view with a `render` of its own declares what it says with `rc.say(frame, .{ label = "Zoom", role = .button }, hit)`, beside the region it declares, and with `taps = false` where that region has no tap handler, as that of a slider; `rc.speaks()` answers whether something reads the screen.

While `ui.UiRoot.speaking` is set, which the app hands on as it does `reduceMotion`, the committed snapshot's `spokenList` holds a `SpokenRegion { frame, whole, within, what, hit, taps, enabled }` per declaration, in declaration order and bounded by the clip; with it unset the list is empty and `say` does nothing. `whole` is the frame with what the clip cut off, and null where it cut nothing. `within` is the innermost scroll region around the element. An element that acts carries its hit region's id in `hit`, and `snapshot.activate(id)` runs the tap handler the committed snapshot holds for that id. `snapshot.unsaid()` lists the hit regions with a tap handler whose id no spoken region carries. A host hands assistive technology's requests to the root's queue: `InputEvent.activate` runs the tap handler of the hit region it names, `InputEvent.change` moves the value of the element that acts through the region it names by a step, `InputEvent.focus` gives the keyboard to the element it names, and `InputEvent.page` reaches the scroll region it names, or the one under its position where it names none, as a `ScrollInput` of the phase `.page`, which moves the content by its `delta`, in points. `snapshot.spokenScreen()` is what a host publishes: the spoken, focus and scroll regions of the frame, and the region that has the keyboard. The platform modules that speak read it through `modules/ui/spoken.sx`. `spokenRead(screen, r)` answers what a host reads of the region `r`: its role, its label, its value and whether the user can move it, a switch's state, whether a choice is chosen, the level of a heading, whether the user can act on it now and whether a tap runs something, and for a field whether it is secure and its text. A secure field and an empty field read no text. `spokenScrollUnder(screen, p)` answers the top scroll region under `p`, which a page from there moves. `spokenKeeps` tells which element of the last publication each region of a new one is. A region that acts is the element of its hit region. A region that only reads is the element of the same role and label, else the element at its own place in the list when that element only reads and is of its role.

**Volatile** — `@volatileLoad(T, addr)` / `@volatileStore(T, addr, v)` from `core.sx`. Not atomic.

**Bytes** — `@memcpy(dst, src, len)`, `@memmove(dst, src, len)`, `@memset(dst, val, len)` and `@memcmp(a, b, len)` from `core.sx`, with a `len` of any integer type. `@trap()` stops the program with a trap instruction.

**C-variadic** — a trailing `..` on an `@abi(.c)` / `@extern` / `@export` signature. Read with `@VaList` / `@vaStart` / `@vaArg` / `@vaEnd` / `@vaCopy`. Promotions apply (`f32` → `f64`). See specs.

**Async**

On POSIX targets, `io.async` uses the implementation in `context.io`.
The default is `io.Threaded`. To run tasks as fibers, install `io.Evented`
for the scope of a `push` block.

```sx
@import "modules/std.sx";
..io;

main :: () -> i64 {
    ev: io.Evented = .{ threadLimit = 0 };
    ev.setup() catch { return 1; };
    defer ev.deinit();

    push .{ io = *ev } {
        f := io.async(|| -> (i64, !) {
            try io.sleep(io.ms(10));
            return 42;
        });
        value := f.await() catch { return 1; };
        print("{}\n", value);
    }
    return 0;
}
```

`setup()` makes the caller the first fiber. With `threadLimit = 0` all
fibers run on the calling thread. While the task sleeps, `await()` parks
the caller. When the task finishes, `await()` returns its result or
propagates its error to the `catch` expression.

**Windows services** — `service :: @import "modules/std/service.sx"`, for Windows only: on another target the import is a compile error. `service.run(name, body)` runs `body` as a service. `s.stopping()` tells that Windows asked for the stop, and `s.next(timeout)` waits for the stop or for a user who signs in, signs out, locks or unlocks. A program with administrator rights calls `service.install`, `start`, `stop`, `status` and `remove`, and Windows starts a service again after a crash. `service.sessions()` gives the users who are signed in. A service that runs as LocalSystem, as `install` sets it up, calls `service.spawnOnDesktop(argv, opts)` to start a program on the desktop of the user, and gets a `process.Child` with its pipes:

```sx
@import "modules/std.sx";
service :: @import "modules/std/service.sx";

main :: () -> ! {
    try service.run("clock", |s| {
        while !s.stopping() {
            log.info("tick");
            _ = s.next(io.ms(1000)) catch null;
        }
    });
}
```

**CLI** — `modules/std/cli.sx`: `cli.osArgs`, `cli.parse`, `cli.EX_OK` / `cli.EX_USAGE`.

## Cross-Compilation

```sh
sx build app.sx --target linux          # Linux x86_64 (glibc)
sx build app.sx --target linux-musl     # Linux x86_64 (musl, static)
sx build app.sx --target macos-arm      # macOS ARM64
sx build app.sx --target win64          # Windows x86_64 (MSVC)
sx build app.sx --target win64-gnu      # Windows x86_64 (MinGW)
sx build app.sx --target wasm           # Emscripten
sx build app.sx --target wasm32-none -o app.wasm  # Freestanding WebAssembly

sx build app.sx --target linux-musl --self-contained
sx build app.sx --self-contained
sx build app.sx --no-self-contained
```

`--self-contained` requires a separate Zig installation for the linker, startup files and libc. Set `SX_ZIG` to the executable or put `zig` on `PATH`. The default Linux target for this option uses static musl.

A window app gets a [package for Windows](docs/starting-an-app.md#a-package-for-windows) with `--bundle app.msi`.

### Freestanding browser apps

`wasm32-none` selects `wasm32-unknown-unknown` with `@host.arch == .wasm32` and `@host.os == .none`. Use the self-hosted SX driver, Clang 22 and `wasm-ld`. A module exports its memory and its main function when present. The browser host calls main after it loads the asset bundle. Emscripten and WASI keep their own targets.

For a static site, use the [browser packager](library/modules/platform/browser/build.mjs) with Node 22.12 or later. Set `SX_STDLIB_PATH` to the compiler's library directory. Run the following module from the app directory. The packager checks imports at link time and writes the final list to `site/imports.json`.

```js
import {pathToFileURL} from "node:url";
const {build} = await import(pathToFileURL(process.env.SX_STDLIB_PATH + "/modules/platform/browser/build.mjs"));
build({sx: process.env.SX || "sx", main: "main.sx", out: "site", assets: "assets", exclude: ["assets/source"]});
```

Serve `site` over HTTP. An app of `ui.Host` calls `ui.browserMain()` in its main, and brings its font as `assets/font.ttf`. Any other program allocates the [BrowserPlatform](library/modules/platform/browser.sx) for its lifetime and sets its `onShutdown` callback before it calls `runFrameLoop`. The loop returns immediately and invokes the frame closure on animation frames. Use WebGL 2 with ES shaders. The browser runs on one thread.

Import [browser_audio.sx](library/modules/platform/browser_audio.sx) for Web Audio output. Call `BrowserAudio.openMixer(mixer, blockFrames)` to drive a `mixer.Mixer` at `mixer.rate` Hz (default `blockFrames` is 1024), or call `BrowserAudio.open(rate, blockFrames, fill)` with a `BrowserAudioFill` callback. Only one browser audio output can be open at a time. Call `pause`, `resume`, and `close` to control playback. Keep the mixer or closure environment alive until `close` returns, and call `mixer.pump()` in the frame loop to refill stream slots.

`browser_audio.sx` declares `sx_audio_open`, `sx_audio_pause`, `sx_audio_resume`, and `sx_audio_close`, and exports `sx_audio_render(delaySeconds: f64) -> ?[*]f32`. The host starts Web Audio on the first user gesture, suspends playback while paused or hidden, and closes the context on shutdown. For each scheduled block of `blockFrames` frames, the host passes `delaySeconds`, the delay until the first frame reaches the speakers. `BrowserAudio` adds that delay to `time.monoNs()` to compute `playTimeNs` for `mixIntoF32` and `fill`, so the mixer needs no `setOutputLatency`.

`sx_audio_render` writes `blockFrames * 2` interleaved stereo `f32` samples (left then right) into the module's block buffer. It returns a pointer to that buffer, or null when audio is closed. The host reads the pointer as an unsigned 32-bit offset in current Wasm memory and copies the samples immediately into an `AudioBuffer`. `BrowserAudio` owns the buffer, reuses it on the next render call, and frees it in `close`.

The browser shows a file picker only soon after the user pressed a key or touched the page, so call `pickFiles` from the frame that reads the event. The page holds the picked and the dropped files in memory. `fs` opens, reads, moves and deletes them by the `path` of their `FileItem`, and has no other file. Delete a file once the app is done with it.

`assets.read` returns an owned copy. Import `modules/std/web.sx` to call `web.localStorage.get(key, byteLimit)` and `web.localStorage.set(key, text, byteLimit)`. The limit counts UTF-8 bytes. Free a returned string with the context allocator. If storage is unavailable or the value exceeds the limit, reads return null and writes return false.

Run `node tests/browser/runtime.mjs`, `node tests/browser/platform.mjs`, `node tests/browser/typing.mjs` and `node tests/browser/secure.mjs` with `SX` set to the compiler. The platform and typing checks use Playwright and its Chromium installation, and the check of a secret field its Firefox. Set `CHROMIUM` and `FIREFOX` to select an installed executable.

## License

MIT
