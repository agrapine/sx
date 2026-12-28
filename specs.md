# sx language specification

## 1. Lexical Structure

### Comments
Line comments start with `//` and extend to end of line.
```sx
// this is a comment
```

### Identifiers
- Lowercase or mixed-case for variables, functions: `x`, `compute`, `main`
- UPPER_SNAKE_CASE for constants: `SOME_INT`, `SOME_STR`
- PascalCase for types: `Foo`

#### Reserved type names

A spelling that names a builtin type — the eight integer aliases `i8` / `i16` /
`i32` / `i64` / `u8` / `u16` / `u32` / `u64`, plus `bool`, `string`, `void`,
`f32`, `f64`, `usize`, `isize`, `any` —
is reserved: bare, it is not a value or declaration name. A value spelled as a
type parses as a *type*, not a value, so its address-of / autoref paths would
mis-lower; a declaration spelled as a builtin would shadow the builtin. The
exemptions are the backtick escape (below), `@import c` extern decls, and
member-name positions.

**Member-name positions are exempt.** A struct **field**, a union **tag**, and a
**method signature** in a `constraint` or `interface` body may be a bare
reserved spelling: a member slot is reached only via `obj.name` (or dispatched
by string), so it is never type-classified and never mis-lowers. The backtick
form is optional there and names the same member — `obj.i32` and
`` obj.`i32 `` both resolve. An `impl` method **definition** is a real
function, not a member slot, so a reserved-spelled impl method still needs the
backtick (`` `i32 :: (self) ``).

**Statement keywords are member names too.**
Every keyword except `inline` — `if`, `push`, `while`, `for`, `case`, `return`,
`f32`, `f64`, `try`, `defer`, … — may bare-name a member slot: a struct field,
method, or constant, a `constraint` or `interface` method, an enum variant
(`enum { struct: StructInfo; bool; }` — the prelude's `TypeInfo` is the
canonical case), reached bare after a dot (`q.push(…)`, `case .struct:`,
`o?.if`). A member body holds only declarations, and access is
dot-disambiguated. Unlike the type-spelling rule above, keyword names are
bare-legal in `impl` method **definitions** as well: a keyword-named interface
method must be implementable without ceremony, and a keyword has no builtin to
shadow. **`inline`** stays backtick-only (`` `inline ``); a bare `inline` in
member position rejects with a targeted escape-hint. A **literal field label**
is an identifier: in `.{ … }`
and `T { … }` a keyword label takes the backtick raw escape
(`` .{ `push = 1, `if = 2 } ``), and a bare keyword there heads a positional
expression, so `.{ if x > 1 then 10 else 20, 2 }` is an if-expression element.
Value-binding positions (locals, params, function names) reject keywords.

**`Closure(` builds a type in type position only.** The type constructor
`Closure(...) -> R` is read wherever the grammar demands a type — an
annotation, a parameter, a field, a return, a type argument — and directly
after `::`, where the exact token pair `Closure`+`(` opens a type alias
(`CB :: Closure(i32) -> i32`). Everywhere else `Closure` is an ordinary
identifier: a function named `Closure` is called as `Closure(5)` with no
escape. `Tuple` is an ordinary identifier.

```sx
i32 := 2.5;                         // ERROR: 'i32' is a reserved type name and cannot be used as an identifier
```

A width the aliases do not name is an ordinary identifier: `i2 := 42;` binds a
value, while `x : i7 = 0` is `unknown type 'i7'` — that width is spelled
`@int(7, .signed)`.

There is no exception for the stdlib. `string` is a language primitive, the
type `[]u8` under its own name — resolved by name, declared nowhere, never
re-bound.

#### The `@` namespace

A leading `@` marks a **compiler-maintained contract**: a declaration whose
shape the compiler depends on, so changing it is a coordinated compiler and
stdlib revision. The sigil grants no privilege — an `@` declaration is
ordinary, source-visible sx, and user code constructs its values like any
other type:

```sx
site := @SourceSite{ file = "fake.sx", declaration = "tests.fake", line = 1 };
```

Not every contract is a type you construct or a function you call: `@host`
(§8) is a declared struct whose single value the compiler forms per
compilation, read by field access (`@host.os`).

Which `@` names exist, and which module owns each canonical declaration, is a
compiler registry. An `@` declaration in any other file is rejected. The owning
module is the one resolved from a **library root**, matched by identity on disk
— never by a name-and-field-shape test, and never by what a path spells, so
neither a nested `…/modules/std/core.sx` nor a project-local file that shadows
the import can stand in for the canonical declaration:

```sx
@Site :: struct { … }         // ERROR: not a compiler-maintained contract
@SourceSite :: struct { … }   // ERROR: 'modules/std/core.sx' declares it
```

A contract need not be a type: an `@` name also declares a function, under the
same (module, name) identity rule. Most are a signature with no body, which the
compiler implements — `@volatileLoad` and `@volatileStore` (§Intrinsics,
Memory), `@trap`, `@memcpy`, `@memmove`, `@memset` and `@memcmp` (§Intrinsics,
Memory), `@mathSqrt` / `@mathSin` / `@mathCos` / `@mathFloor` / `@mathExp`
(wrapped by `modules/std/math.sx`), `@comptime.malloc` and `@comptime.free`
(§Compile-time Evaluation, The `@comptime` namespace).

An `@` name also declares a scope: `@comptime :: scope { … }`. In such an
`@`-rooted scope, and in each scope nested in it, a member is a contract named
by its path (`@comptime.malloc`, `@comptime.fs.open`), and a member signature
with no body is a compiler-owned function. A getter with no parameter
(`active :: () -> bool @get;`) is read without `()`. A module declares a
block of an `@`-rooted scope only when it owns a member of that scope, and
each member it declares must be its contract:

```sx
@comptime :: scope { peek :: () -> i64; }   // ERROR: 'modules/std/core.sx' and 'modules/std/fs/comptime.sx' declare it
```
`@panic` is ordinary sx: a body written in the owning module, which calls
`context.panic`. So is `castPanic`, which `(x as? T)?!` calls on a miss
(§Casts), owned by `modules/std/core.sx`, and `trace.panicUnhandled`, which
`f()!!` calls on an error (§12 Error Handling), owned by `modules/std/trace.sx`. So are
`threaded.makeThreadKey`
(`modules/std/threaded.sx`) and `dispatch.makeFiberKey`
(`modules/std/dispatch.sx`): the entry `main` calls each one of a module that
the program holds before its body. Each makes a pthread key of std, so user
code cannot take the last key of the process first. A naked `main` calls
neither: its body is its assembly alone.

`@panic(msg: string, site: @SourceSite = @caller) -> noreturn` calls
`context.panic(msg, site)`, a `PanicFn :: (msg: string, site: @SourceSite) ->
noreturn` that `modules/std/core.sx` adds to the Context
(`@context.extend panic: PanicFn = defaultPanic;`), and `push .{ panic = f }`
replaces it. `defaultPanic` writes `file:line: msg` to stderr and raises
SIGABRT. A site with `line == 0` writes bare `msg`. It renders through an
`FdWriter` and allocates nothing, so it reaches its message with a broken or
exhausted allocator behind it. On a target with no OS (`.none`, `.sox`,
`.uefi`) it calls `@trap()`. The comptime evaluator stops a `@run` panic itself: it writes
the same text to stderr, and the COMPILER exits with code 1.

A contract name resolves program-wide, and `modules/std/core.sx` is in every
program, so an `@` name needs no import. The registry admits exactly one
canonical declaration of it, so there is no second author for the
import-visibility rule to choose between: `@SourceSite` and `@VaList` are
spelled bare wherever they are written. An `@`-rooted scope resolves
program-wide too, over the blocks of it that the program loads:
`@comptime.fs.open(…)` resolves in every file once a module of the program
loads `modules/std/fs/comptime.sx` (an import of `modules/std/fs.sx` or
`modules/std.sx` loads it), and the file that calls it needs no import of that
module.

Separately, a few `@` names are **compiler-formed** — `@run`, `@insert`, `@Init(T)`,
`@BuildBlock(P)`, `@Vector(N, T)`, `@Array(N, T)`, `@Slice(T, Len)`,
`@int(N, .signed)`, `@linear(M)` and `@state`. There is
no stdlib declaration to read, and declaring the name is an error. `@run` is
the compile-time evaluation prefix (`@run expr`); `@insert` splices a
compile-time string as sx (`@insert expr`); see
[§8](#8-compile-time-evaluation). `@Init` and `@BuildBlock` are constraints,
written only as a bound on the parameter (`value: $I/@Init(T)`,
`content: $B/@BuildBlock(P)`) and never as its type — see [`@Init(T)`](#initt)
and [`@BuildBlock(P)`](#buildblockp). `@Vector(N, T)` (§Vector Types),
`@Array(N, T)` (§Array Types), `@Slice(T, Len)` (§Slice Types) and
`@int(N, .signed)` (§Primitive Types) are type constructors, written wherever a
type is. `@linear` and `@state` declare the states of a type (§Linear types).

#### Backtick raw-identifier escape

A leading backtick makes the following token a **raw identifier**: `` `name `` is
the **literal identifier** `name` — "treat this token as a plain identifier, never
the reserved keyword/type." The backtick is not part of the name's text (the text
is `name`), and the escape is usable in every identifier position, type position
included. It is the only way handwritten sx can spell a reserved name.

```sx
`i32 := 2.5;            // OK — identifier "i32", distinct from the i32 type
print("{}\n", `i32);    // 2.5  (backtick reference)
print("{}\n", i32);     // 2.5  (bare reference in value position → the binding)
x : i32 = 3;            // bare `i32` in TYPE position is still the i32 int type
```

**Type position.** A backtick in type position is the literal name used as a type
reference: it resolves to a `` `i32 ``-declared type and never the builtin; a
backtick name with no matching declaration is a normal `unknown type 'i32'`
error. A raw type reference is an ordinary type name from there on — it
parameterizes and takes wrappers:

```sx
`i32 :: struct($T: Type) { x: $T; }   // generic template with a reserved-spelled name
v : `i32(i64) = ---;                  // parameterized raw type reference
p : *`i32(i64) = *v;                  // wrappers compose over a raw type
```

**Declaration position.** In a member-name position the backtick is optional;
at every value-binding and declaration-name site — a capture included — it is
required:

```sx
`u8 :: (`i8: i64) -> i64 { `i8 }  // function name + parameter
`u16 :: enum { A; B; }            // type-declaration name
if `i16 := maybe() { }            // a capture is a binding site
```

A reserved-spelled **function** is bare-callable: `` `i32 :: (n: i64) -> i64 { … } ``
can be invoked as `i32(10)` (the bare callee spelling parses as a type but resolves
to the function when one of that name is in scope; `TypeName(val)` is not a cast).

A backtick may also escape a keyword spelling (`` `for ``, `` `struct ``), yielding
an identifier with that text.

**`@import c` exemption.** Extern declarations synthesized by an `@import c { … }`
block are treated as raw automatically: a generated C parameter or function name
that collides with a reserved type name (e.g. `i8`, `i16`) imports unedited, with no
backticks and no reserved-name error, and an extern reserved-name function is
bare-callable by its C name. The exemption is scoped to the extern decls — it does
not make an extern `i8` usable as the sx `i8` type, nor relax the rule for
hand-written sx code.

### Literals

| Kind      | Examples            | Type    |
|-----------|---------------------|---------|
| Integer   | `0`, `42`, `0xFF`, `0o755`, `0b1010` | `i64`   |
| Float     | `0.3`, `1e10`, `1.5e-3` | inferred; defaults to `f64` |
| String    | `"Hello"`, `"z: {z}"` | inferred; defaults to `string` (may span multiple lines) |
| Heredoc String | `@string END`...`END` | inferred; defaults to `string` |
| Line String | `\\raw line` | inferred; defaults to `string` |
| Boolean   | `true`, `false`     | `bool`  |
| Enum      | `.variant1`         | inferred from context |
| Undefined | `---`               | context-dependent |
| Default   | `@default`          | context-dependent |

**String literals.** A string literal is an untyped constant. It takes the
shape its destination names — `string`, the `[:0]u8` view, a `[*:0]u8`
pointer, or the `[N:0]u8` / `[N]u8` array, through `?` as well — and is
`string` wherever no shape is named: a `:=` variable, a `$T` only literals
bind, an `any`. A `::` constant bound to a literal stays untyped: `@typeOf`
reports `string`, and each use takes the shape of its own destination.
```sx
b : [3:0]u8 = "abc";   // a writable 4-byte copy; b.len is 3, b[3] is 0
s := "abc";            // string — a view of the constant bytes
X :: "abc";            // untyped; @typeOf(X) is string
puts(X);               // the terminated bytes reach a C [*:0]u8
t := X[1..];           // string "bc", a view
```
A `:=` variable is a `string`, which no conversion terminates, so
`s := "abc"; puts(s)` is refused; `s :: "abc"` keeps the literal. A literal
view owns nothing: writing through it is undefined behavior. Copies are
explicit (`b : [3:0]u8 = "abc"`, `clone`).

**Integer bases.** Integers are written in four bases: decimal (`1000`), hex
`0x`/`0X` (`0xFF`), octal `0o`/`0O` (`0o755` == 493), and binary `0b`/`0B`
(`0b1010`). Any integer base — and a float's fraction — may carry `_` digit
separators as pure visual grouping; they are stripped before the value is
computed, so `0xFF_FF` == `0xFFFF`, `1_000` == `1000`, and `3.14_159` ==
`3.14159`. Separators are permissive — repeated (`1__0`) and trailing (`1000_`)
underscores are accepted and stripped. A leading `_` before the first digit is
not a number (it lexes as an identifier).

**Decimal floats.** A decimal number is a float when it has a fraction or an
exponent: `digits ("." digits)? ([eE] [+-]? digits)?`, with at least one of
those two parts. Each `digits` starts with a decimal digit and continues with
digits or `_`; separators may repeat or trail, including in the exponent.
The fraction and exponent contain no whitespace. `1e10` is a float, `1.5E-3`
is `0.0015`, and `1e` is invalid. A dot without a following digit starts the
ordinary member, cast or range syntax.

String literals support escape sequences (`\n`, `\t`, `\r`, `\\`, `\"`, `\0`,
`\xNN` for the byte of one or two hex digits, and `\u{X}` for the UTF-8 bytes of
a Unicode scalar, as in a char literal); a backslash before any other character
is an error. String literals may span multiple lines directly:
```sx
shaderSrc := "#version 330 core
void main() {
    gl_Position = vec4(0.0);
}
";
```

**Heredoc strings** use `@string DELIMITER` syntax (inspired by Jai). Content is completely raw — no escape processing. The delimiter is any identifier. Content starts after the newline following the delimiter and ends when the delimiter appears at column 0 of a line.
```sx
vertSrc := @string GLSL
#version 330 core
void main() {
    gl_Position = vec4(aPos, 1.0);
}
GLSL;
```

**`\\` line strings.** A `\\` starts a raw line: its content runs to the end of
the line with no escape processing — a `//` there is content — and every
following line whose first non-blank text is `\\` joins it with a `\n`. There is
no trailing newline, so the statement terminator sits on the next line.
```sx
usage := \\usage: sx <file>
         \\  --time  report stage timings
;
```

### Keywords
`if`, `else`, `then`, `while`, `for`, `break`, `continue`, `true`, `false`, `enum`, `struct`, `union`, `case`, `return`, `defer`, `push`, `ufcs`, `in`, `is`, `xx`, `and`, `or`, `raise`, `try`, `catch`, `error`, `private`, `scope`, `unreachable`

> Note: `enum` is used for both payload-less and payload-bearing sum types (payload enums). `union` is reserved for C-style unions (memory overlays).

> Note: `raise`, `try`, `catch`, and `error` are the error-handling keywords. See [§12 Error Handling](#12-error-handling).

> Note: `private` is the file-local visibility modifier for module-scope
> declarations and struct fields — see
> [§9 Module-Scope Visibility](#9-modules--imports). `` `private `` (backtick
> raw identifier) and the `.private` member spelling remain legal.

### Operators

| Operator | Meaning          |
|----------|------------------|
| `+`      | addition         |
| `-`      | subtraction / negation |
| `*`      | multiplication   |
| `/`      | division         |
| `%`      | remainder        |
| `==`     | equality         |
| `!=`     | inequality       |
| `<`      | less than        |
| `>`      | greater than     |
| `<=`     | less or equal    |
| `>=`     | greater or equal |
| `&`      | bitwise AND      |
| `\|`     | bitwise OR       |
| `^`      | bitwise XOR      |
| `~`      | bitwise NOT (unary) |
| `<<`     | left shift       |
| `>>`     | right shift (arithmetic for signed, logical for unsigned) |
| `and`    | logical AND (short-circuit) |
| `or`     | logical OR (short-circuit)  |
| `??`     | default: optional payload |
| `?!`     | force-unwrap optional |
| `!!`     | value of a failable, or stop the program (§12 Error Handling) |
| `as`     | cast to a written type (§Casts) |
| `as?`    | checked query of an erased value (§Casts) |
| `catch`  | fallback of a failable (§12 Error Handling) |
| `!`      | logical NOT (prefix) |
| `in`     | membership test (tuples)    |
| `is`     | type classification (§The `is` Operator) |
| `+=`     | add-assign       |
| `-=`     | sub-assign       |
| `*=`     | mul-assign       |
| `/=`     | div-assign       |
| `%=`     | remainder-assign |
| `&=`     | bitwise AND assign |
| `\|=`    | bitwise OR assign  |
| `^=`     | bitwise XOR assign |
| `<<=`    | left shift assign  |
| `>>=`    | right shift assign |

**Float comparison and NaN.** Float `==` is *ordered* and `!=` is *unordered*,
matching IEEE 754: `==` is false whenever either operand is NaN (`nan == x` is
false for every `x`, including `nan`), and `!=` is true whenever either operand
is NaN (`nan != x` is true for every `x`, including `nan`). So `!=` is the exact
complement of `==` for all float inputs, and the canonical NaN test `x != x` is
true exactly when `x` is NaN. The ordered relations `<`, `<=`, `>`, `>=` are all
false when either operand is NaN. For all non-NaN operands these reduce to the
ordinary comparisons. Native codegen and the comptime interpreter agree on this.

### Delimiters and Punctuation

| Token  | Meaning                              |
|--------|--------------------------------------|
| `::`   | constant binding / definition        |
| `:=`   | variable binding (mutable, inferred) |
| `:`    | type annotation                      |
| `=`    | assignment (in typed var decl)       |
| `;`    | statement terminator                 |
| `,`    | separator (trailing commas allowed)   |
| `.`    | field access / enum literal prefix   |
| `->`   | return type annotation               |
| `=>`   | expression body of a function declaration |
| `$`    | generic type parameter introduction   |
| `---`  | undefined value                      |
| `...`  | C-variadic tail                      |
| `()`   | grouping / params                    |
| `\|…\|` | closure literal parameters           |
| `_{}`  | closure literal captures             |
| `{}`   | blocks / bodies                      |

### Spacing and terminators

A line break is ordinary space; `;` is what ends a statement.

Three glyph pairs are one token each: `_{`, the closure-literal env — `_ {` with
a space is an identifier and a brace instead —, `?!`, the postfix force-unwrap,
which `? !` does not spell, and `!!` after a completed operand, which `! !` does
not spell. Three dots are one token, `...`, so a spread of a dot-led literal
takes a space: `.. .{ a = 1 }`.

**Position — `-` and `*` are infix wherever a left operand is complete.** Both
glyphs also have a prefix reading (negation, address-of), and position decides
between the two: after a completed operand the glyph is infix, and a slot with
no left operand takes the prefix reading:

```sx
a - b       // infix subtraction
-b          // prefix negation
g();
-b          // the `;` cut the operand — a prefix `-b`
```

`--` is a lexeme of its own with one reading, the prefix pre-decrement: `--b`
decrements `b` and yields the new value, while `a--b` has no reading at all —
the operand `a` is complete and `--` is no infix operator.

**Postfix — `?!` is force-unwrap, and `!!` gives the value of a failable.** They
bind wherever the statement is still open; the `;` is what cuts. Prefix `!` is
`not`, and in front of an operand `!!` is two times `not`:

```sx
print("{}\n", maybe?!);
print("{}\n", parse(s)!!);
!ready;                       // prefix `not`
!!ready;                      // `not` two times
ready()!!==b;                 // `ready()!!`, `==`, `b`
```

A `{` juxtaposes with the expression before it wherever that statement is still
open; the `;` is what cuts:

```sx
p := Pair{ a = 1, b = 2 };    // the juxtaposed aggregate

Pair;
{ setup() }                   // the `;` cut — an expression and a block
```

**Terminators — one rule, applied wherever a statement or a declaration ENDS.**
Top-level and local bindings, expression statements (a jump among them),
assignments, `defer`, `@import` / `@insert` / `@error` and
the other directive forms, and a function's `@extern(…)` / `=> expr`
body all take the `;`. A `return` with nothing to return takes it the same way:

```sx
counter : i64 = 0;
bump :: (by: i64) -> void {
    counter = counter + by;
    return;
}
```

The end of the file ends the declaration it lands on, so a file's last
declaration needs no terminator. Neither does the last statement before a `}`
(see below). A `match` arm body is an ordinary statement list, so every
statement in it takes its `;` — `case` and `else:` are statement heads, not
terminators — and only the last statement of the last arm sits before the
match's `}`:

```sx
match c {
    case .a:
        setup();
        report();
    case .b:
        if ready {
            report();
        }             // a statement that is a block ended at its `}`
    case .c: break;
    else:
        done()        // the match's `}` ends it
}
```

In a statement, `else` reads two ways and a following `:` is what tells them
apart: `else:` heads the default arm, while every other `else` — before a
block, an `if`, or an expression — chains the `if` above it.

A statement whose last token is a `}` that closes a block form takes no
terminator: a statement that IS a block (`if`, `while`, `for`, `match`, a
`push` body, a bare scope), and a declaration whose INITIALIZER is one of those.
A statement ending in a juxtaposition — `expr { … }` — takes its `;` after the
`}` like any other expression statement.

```sx
kind := if c { "hot" } else { "cold" }   // block-form initializer — no `;`
row  := vstack(8.0) {
    body();
};                                       // a juxtaposition takes the `;`
n    := compute(3);                      // any other initializer takes the `;`
```

**`;` is a pure separator.** Ending a statement is all it does. It carries no
other meaning anywhere in the language: it never discards a value, never decides
what a block's value is, and never decides whether a build body's child
publishes. Wherever a value can flow, it flows the same with the `;` written and
with it left out — see [Block values](#block-values) and
[`@BuildBlock(P)`](#buildblockp).

An expression or a declaration written last before a `}` may leave its
terminator out; every other statement form takes its `;` there as anywhere
else. When that last statement is an expression it is the block's value, written
either way (see [Block values](#block-values)):

```sx
tight  :: () -> i64 { 41 }
spread :: () -> i64 {
    n := 41;
    n                         // no terminator — the block's value, as above
}
ended  :: () -> i64 { 41; }   // the `;` separates; the value is still 41
```

The rule does not reach inside a fixed form's own list — a runtime class's
members and the entries of `@import c { … }` each keep the `;` their grammar
asks for, in every position.

**Statements break, expressions chain.** Whether a `}` can be continued is
decided by what it closes. A statement that IS a block — `if`, `while`, `for`,
`match`, a `push` body, a bare scope `{ … }` — ends at its `}`, so what follows
starts a new statement. An expression that merely ENDS in a block — a
trailing-block call, an aggregate literal, a self-trailing `.{ }` — is still an
expression, and its postfix chain reads on:

```sx
{
    setup();
}
.unknown;                     // the scope ended; this is the next statement

if ready {
    setup();
}
else { … }                    // `else` continues the `if` above it

c := vstack(1.0) {
    body();
}
    .doubled()                // the call is an expression — the chain goes on
    .show();
```

---

## 2. Type System

### Primitive Types
- `i8` / `i16` / `i32` / `i64` — signed integers. `i64` is the default for integer literals.
- `u8` / `u16` / `u32` / `u64` — unsigned integers.
- `@int(N, .signed)` / `@int(N, .unsigned)` — the integer type of width `N`, for
  `N` in 1..=64. `N` is any compile-time integer. The constructor and the
  spelling name one type: `@int(8, .signed)` IS `i8`.
- `f32` — 32-bit floating point
- `f64` — 64-bit floating point
- `bool` — boolean (`true` / `false`)
- `string` — the text type: `[]u8`, under its name (§Slice Types)
- `any` — type-erased BORROW, represented as `{ data: pointer, typeId: i64 }` — the data word (word 0) is the ADDRESS of the value, the typeId word (word 1) its runtime type tag (Odin `Raw_Any` `{data, id}`, same order; the `{pointer, typeId}` prefix is shared with interface handles — see Constraints and Interfaces), never a copy of its bits. Used for variadic arguments, runtime type dispatch, and reflection views. Boxing an addressable lvalue points at its storage (zero copy — mutations of the source stay visible through a live view); boxing an rvalue materializes a temporary scoped to the enclosing frame. An `any` is valid only while the referenced value lives: do not store an `any` beyond its referent. `xx` and `as` do not read an `any`: the query `av as? T` (and `(av as? T)?!`) checks the boxed type, and `@unbox(T, av)` is the UNCHECKED typed load through the view — the target must be the boxed type (`data` covers exactly `@sizeOf(tag)` bytes; a wider target overreads). `==`/`!=` are NOT defined on `any` (compile error): unbox first, or compare `@typeOf(av)`. The one exception is `null`: `null` and `@default` at an `any` are the `any` that views no value, `{ data = null, typeId = void }`, the view a boxed `void` also is, and `av == null` / `av != null` test whether `@typeOf(av)` is `void`.
- `Type` — compile-time type value. At runtime, represented as an `i64` type tag (same tag space as `any`).

### Char Literals

A `'...'` char literal decodes to its integer code point and behaves exactly
like an integer literal — default type `i64`, coerces to any int/float type in
context. There is no `char` type; storage is whatever the surrounding context
demands (`u8`, `u32`, `i64`, …). The body is a single Unicode scalar: either
one raw source character (UTF-8 decoded, so `'é'` and `'🦀'` work), or one
escape:

| Escape | Value |
|--------|-------|
| `\n` `\t` `\r` `\\` `\'` `\0` | the obvious control / punctuator |
| `\xNN` | one byte, `NN` is 1–2 hex digits (0x00–0xFF) |
| `\u{XXXX}` | a Unicode scalar, 1–6 hex digits, max `U+10FFFF` (surrogates `U+D800`–`U+DFFF` rejected) |

`''` (empty), `'ab'` (two scalars), a malformed escape, or an overlong
`\u{...}` value is a parse error. A char literal whose code point is too wide
for its target type is a compile error (not a silent truncate) — including in a
typed module-level `::` const: the diagnostic names it as a char literal and
suggests a wider storage type (`u32` holds any Unicode scalar), rather than
truncation.

### Numeric Limits

`T.min` / `T.max` on a builtin **integer** type fold, at compile time, to the
type's smallest and largest representable value, as a constant of the queried
type:

```sx
maxS64 := i64.max;                // 9223372036854775807
minS32 := i32.min;                // -2147483648
m3     := @int(3, .signed).max;   // 3   (arbitrary width)
n      := u64.max;                // 18446744073709551615 (all-ones)
```

- **Receiver.** Any builtin integer type: one of the eight aliases, the
  constructor `@int(N, .signed)` / `@int(N, .unsigned)`, plus `usize`/`isize`
  (target-width).
- **Value.** Pure `(width, signedness)` arithmetic — never a per-name table:
  signed `N` has `min = -(2^(N-1))`, `max = 2^(N-1) - 1`; unsigned `N` has
  `min = 0`, `max = 2^N - 1`.
- The default integer formatter is signedness-aware, so
  `print("{}", u64.max)` renders `18446744073709551615`.
- `.min` / `.max` on a non-numeric type (`bool`, `string`, a pointer, a
  `struct`, `void`, an `enum`) is a compile error.

The **float** types `f32` and `f64` expose `.min` / `.max` plus a set of
float-only accessors, each folding to a constant of the queried float type:

```sx
hi  := f64.max;           // largest finite double
lo  := f64.min;           // most-negative finite = -max
eps := f64.epsilon;       // ULP of 1.0  (f64 = 2^-52, f32 = 2^-23)
mp  := f64.minPositive;   // smallest positive NORMAL  (f64 = 2^-1022, f32 = 2^-126)
tm  := f64.trueMin;       // smallest positive SUBNORMAL  (f64 = 2^-1074, f32 = 2^-149)
pin := f64.inf;           // +infinity
qn  := f64.nan;           // a quiet NaN
```

- `.min` is the most-negative finite value, `-max`, consistent with the integer
  `.min`; the smallest positive normal is `.minPositive`.
- `.epsilon` is the machine epsilon: `1.0 + epsilon != 1.0` while
  `1.0 + epsilon/2.0 == 1.0`.
- `.trueMin` carries the exact subnormal bit pattern; under a flush-to-zero CPU
  mode it can flush to `0.0` on the first arithmetic operation that touches it.
- `.nan` pins no mantissa bits; its one guaranteed property is `nan != nan`
  (native float `!=` lowers unordered).
- A float-only accessor on an integer type (`i32.epsilon`, `u8.inf`) is a
  compile error.

A limit folds only when the receiver is a builtin numeric **type** — a name,
the `@int` constructor, or a type parameter bound to one (`T.max` with `T = u16`). A backtick raw identifier binding a *value* under a
type's spelling is an ordinary value: `` `f64.epsilon `` reads that value's
`epsilon` field at runtime and never folds to the limit.

### Enum Types
User-defined sum types with named variants. Variants may optionally carry typed data. One layout rule: the tag sits in its tag type at its offset, followed by a payload area sized by the widest payload — empty when every variant is void, so a payload-free enum is its tag word alone.

#### Declaration
```sx
// Payload-less enum
Color :: enum {
  red;
  green;
  blue;
}

// Enum with payloads
Shape :: enum {
    circle: f32;        // typed variant; payload default 0.0
    square: f32 = 1.0;  // payload default 1.0
    raw: [64]u8 = ---;  // payload default undefined
    rect: Rect;         // payload default Rect{}
    none;               // void variant
}
```
A variant is named `.circle` where its enum is known from context, or
`Shape.circle` anywhere; the two spellings mean one thing.

A payload variant's default is written as a struct field's is: `= expr` or
`= ---` after its type, else the default of the payload type — for a struct
payload, the literal `T{}`. An `=` before the `:` is the variant's tag
([Enum Definition](#enum-definition)), never its payload default.

#### Construction
```sx
c := Color.red;                  // payload-less
s : Shape = .circle{3.14};       // inferred from context
s = .none;                       // void variant
s = Shape.square{2.0};           // explicit prefix
s = .square{};                   // the payload default, 1.0
s = .rect{ w = 3 };              // Rect{ w = 3 }
```
A variant with a payload carries it in a brace group; a void variant takes
none, so `.none{}` is a compile error. `.circle` without braces builds no
value (§Equality). Empty braces carry the variant's
payload default, whatever the payload type, and are a compile error where the
variant writes no default and its payload type has none. A struct payload's
non-empty brace group is a literal of that struct. An error member's braces
follow [§12 Payloads](#payloads).

#### Default value
An enum other than a flags enum has no default value of its own: tag 0 names a
variant like any other. It has one through
[`impl Default`](#41-the-default-constraint), which picks the value.

#### Payload Access
```sx
r := s.circle;   // load payload as f32 (undefined behavior if wrong variant active)
```

#### Setting a Variant
A variant is set by construction — `s = .rect{payload}` — which writes both the
tag and the payload together. Direct member assignment to a variant
(`s.rect = payload`) is **rejected at compile time**: it would store the payload
but not the tag, leaving the two desynced so a later `match` takes the wrong arm.
Mutating a sub-field of the *active* variant's payload in place is allowed
(`s.rect.w = 9.0`).

#### Pattern Matching
```sx
match s {
    case .circle: print("circle\n");
    case .rect: print("rect\n");
    case .none: print("none\n");
}
```

#### Payload Capture
Match arms can capture the variant's payload into a local variable:
```sx
match s {
    case .circle: |radius| { print("radius: {}\n", radius); }
    case .rect: |size| print("size: {}\n", size);
}
```
The `|name|` after the colon binds the payload; an arm with no payload
carries no pipes (`case .none: 0`). The body that follows is a block
(`case .variant: |name| { body }`) or an expression
(`case .variant: |name| expr;`).

#### Equality
```sx
Shape.rect{1} == Shape.rect{1}   // true
Shape.rect{1} == Shape.rect{2}   // false
s == .rect                       // the tag alone
```
Two enum values are equal iff they hold one variant with `==`-equal payloads,
the payload compared by its own type's rule. A variant spelled without its
payload names the tag alone. `==` on two values is a compile error when a
variant's payload has no value-equality.

#### Enum Interpolation
Payload-less enums print as `.variant`. Enums with payloads print as `.variant(value)` or `<TypeName tag=N>`:
```sx
print("{}", s);  // .circle(3.14)
```

### Union Types
C-style unions for zero-cost memory overlays (type punning). All fields share the same memory — no tag, no runtime overhead. A union is laid out as C lays it out: it aligns to its largest member alignment, and its size is its largest member size rounded up to that alignment.

#### Declaration
```sx
Overlay :: union {
    f: f32;
    i: i32;
}
```
All fields must have types (unlike enums, which may have void variants).

#### Anonymous Struct Fields (Member Promotion)
Anonymous `struct` fields inside a union have their members promoted to the union namespace:
```sx
Vec2 :: union {
    data: [2]f32;
    struct { x, y: f32; };
}
```
Access promoted members directly: `v.x`, `v.y` — these are zero-cost GEPs into the same underlying memory as `v.data[0]`, `v.data[1]`.

#### Initialization
A union may be initialized either with `---` (undefined) then assigned
per-field, or with a struct literal that sets a **single arm**:
```sx
o :Overlay = ---;            // undefined, then set a member
o.f = 3.14;
print("{}\n", o.i);          // reinterpret bits as i32

p :Overlay = .{ f = 3.14 };  // equivalent single-member literal
```
Because a union's members overlay the same storage, a literal may name **only
one member** — or, for a union with an anonymous-struct arm, several members of
the *same* arm (they do not overlap each other):
```sx
v :Vec2 = .{ x = 1.0, y = 2.0 };   // OK — both belong to the { x, y } arm
```
Naming two overlapping members (`.{ f = 3.14, i = 7 }`) or members from
different arms (`.{ data = ..., x = ... }`) is a compile error — the literal
would otherwise silently let a later store clobber an earlier one. An empty
`.{}` yields an undefined union (same as `---`). A positional union literal
(`.{ 3.14 }`) is rejected as ambiguous.

#### Restrictions
- Pattern matching (`match x { case ... }`) is not supported on unions.
- Unions cannot be printed directly via `print("{}", unionVal)` — access individual fields instead.

### Struct Types
User-defined product types with named fields.
```sx
Vec4 :: struct {
  x, y, z, w: f32;
}
```
Fields are declared as `name1, name2: type` (comma-separated names sharing a type; members are `;`-separated, trailing `;` optional).

#### Layout
A struct lays out its fields in declaration order, as C does. Each field lies
at the next offset that is a multiple of its own alignment. The alignment of
the struct is the largest alignment of its fields, and its size is padded to a
multiple of that alignment. A struct that C code reads or writes thus needs no
attribute: declare its fields in the order of the C struct. `@typeInfo(T)`
gives each field's offset, so a `@run` can pin the layout at compile time:
```sx
Header :: struct { tag: u8; length: u32; flags: u16; base: u64; }

pinHeader :: () {
  offsets :: .[0, 4, 8, 16];
  inline for field in @typeInfo(Header).struct.fields {
    if field.offset != offsets[field.index] { @panic("Header is not at its C layout"); }
  }
  if @sizeOf(Header) != 24 { @panic("Header is not 24 bytes"); }
}
@run pinHeader();
```

#### Linear types
`@linear(M)` after `struct`, with `@abi` and `@extern` and before the type
parameters, declares a linear type. `M` is a member of an enum with no payload.
The members of the enum are the states of the type, and `M` is its inactive
state. Only a named struct is linear.
```sx
SocketState :: enum { closed; listening; connected; }
Socket :: struct @linear(SocketState.closed) {
    rawHandle: ?i64 = null;

    close :: (self: *Socket/@state(.connected | .listening | .closed)) {
        self.rawHandle = null;
        self.@state = .closed;
    }
}
```

`/@state(.a | .b)` after the type of a parameter names the states that the
parameter accepts. The type is `T` or `*T` with a linear `T`. The states are not
a part of the function type.

`place.@state = .x;` sets the state of a place of a linear type, in its methods
and outside them. A state has no value at run time: a read of `@state` is an
error, and the forms add no code and no byte to a value. The statement sets one
state: `@state` is not a target of a multiple assignment. The place is not in a
module constant.

The compiler checks that each name is a state of the type. It also follows the
state of each value through a function and the functions that it calls. A value
is active when its state is not the inactive state. The compiler gives a warning
when code copies an active value, writes over it, leaves its scope, or drops it
as the result of a call. It gives a warning when a call needs a state that the
value cannot have, and when a deferred call closes a returned value. A call
through an interface, a `Closure` or a function pointer has no check of the
states.

The first use of a local in a returned value hands the value over. A copy with
`s.@state = .x;` directly after it, where `.x` is the inactive state, also hands
it over. So does a copy in a statement that then writes another value over the
source, as in `a, b = b, a;`. None of these gives a warning. A `panic` and a call
that does not return are not exits. The compiler gives no warning about a state
that it does not know.

A variable with a linear type and no initial value has the inactive state.

#### Field Defaults
Fields may have default values. A field without an explicit default takes
[`@default`](#default) of its type. `---` marks a field as explicitly undefined.
```sx
Foo :: struct {
  a : u32;         // default is 0
  b : u8 = 42;     // default is 42
  c : u8 = ---;    // default is undefined
}
Bar :: struct {
  foo : Foo;       // default is Foo{}: a = 0, b = 42
}
```

A default is evaluated where a value takes it, and reads the names in scope
where its struct is written, as a struct constant and an enum's payload
default do: `context` is the context current where the value is made, and no
local of the function making it is in scope. A struct declared inside a
function body reads that body's locals.
```sx
N :: 5;
Slot :: struct { n : i64 = N; allocator : Allocator = context.allocator; }

fill :: (context: []i64) -> Slot {
  N := 7;
  return .{};      // n is 5; allocator is the current context's
}
```

A field written `name := value;` takes its type from its default, the type
`name := value;` gives a local, and `value` is its default. The form declares
one field:
```sx
Container :: struct {
  allocator := context.allocator;   // Allocator
  count := 0;                       // i64
}
```
A default with no type of its own (`null`) is a compile error that asks for
the field's type: `field 'next' has no type: its default has none of its own`.
A default may read a global that takes its type from `context`. An array
dimension that measures the struct (`[@sizeOf(Container)]u8`) is then a compile
error, as the field's type is not known where the dimension folds: `the layout
of 'Container' is not final here: its field 'allocator' has no type yet`.

A field without an explicit default whose type has no default value has no
default either: a literal that leaves it out, and `@default` of its struct, is
a compile error; a literal that supplies it, and a field declared `= ---` or
with a default, is not. A struct that implements
[`Default`](#41-the-default-constraint) has the default its impl sets
whatever its fields, and a literal still builds from the field defaults:
```sx
Store :: struct { gpa: Allocator; count: i64; }
a := Store{ gpa = context.allocator };   // ok
b := Store{};                            // error: field 'gpa' of 'Store' is typed 'Allocator', which has no default value
```

#### Struct Literals
```sx
// Positional (with type annotation — type inferred from annotation)
v1 : Vec4 = .{ 1, 2, 3, 0 };

// Positional (with type prefix)
v2 := Vec4{4, 1, 1, 3 };

// Named fields (any order)
v3 := Vec4{w=0, x=2, y=3, z=4 };

// Mixed named + shorthand (bare identifier = field name matches variable name)
z: f32 = 5.0;
w: f32 = 6.0;
v4 := Vec4{y=3, x=9, w, z };

// Trailing commas are allowed in all comma-separated lists
v5 := Vec4{x = 1.0,
    y = 2.0,
    z = 3.0,
    w = 4.0,
};
```

`.{}` with no field builds a struct from its field defaults, or an undefined
union (§Union Types). At any other type — an array, a slice, a string, a
scalar — it is a compile error: [`@default`](#default) is the type's default
value, `.[]` an empty array or slice, `""` an empty string.

A named field must name a **declared field** of the struct. An explicit
`name = expr` that names no field is a compile error (`field 'X' not found on
type 'T'`) — it is never silently dropped, so a typo or a field removed by an
`inline if @host.os` branch is caught. (Bare-identifier shorthand that happens
to match no field is instead read as a *positional* element, not an error.)

`..value` contributes a struct value's fields as initializers. Every contributed
field must exist in the target and fit through ordinary implicit initialization
(see [Type Conversions](#type-conversions)),
even if a later initializer overwrites it. Overlap involving a spread is
last-wins. Two plain names for one field, or a plain name for a field
initialized by a directly written unnamed value, are errors. Expressions
and spread operands evaluate once, left to right. Uncovered fields take their
default. A struct containing a private field cannot be
spread, including in its declaring file.

```sx
Position :: struct { x: i32; y: i32; }
Sprite :: struct { x: i32; y: i32; scale: i32 = 1; }
pos := Position{x = 3, y = 4};
a := Sprite{..pos, scale = 2};
b: Sprite = .{scale = 5, ..a};
```

The operand's fields determine named versus unnamed contributions. Packs,
positional products and fixed-length arrays contribute unnamed values. In a
typed literal (`T{…}` or contextual `.{…}` with a known type), unnamed
contributions precede named ones and fill fields from the left in declaration
order without skipping:

```sx
coords := .{3 as i32, 4 as i32};
c := Sprite{..coords, y = 9};  // x=3, y=9, scale=1
d := Sprite{3, 4, scale = 2}; // x=3, y=4, scale=2
```

A literal of a [linear type](#linear-types) takes `@state = .x` one time. A
spread of the same type gives its state, and the last of the two wins. A literal
with neither has the inactive state. A value `---` has no state.
```sx
open :: () -> Socket { return Socket{ rawHandle = 7, @state = .connected }; }
```

Named aggregates place `{` directly after the type designator: `Point{ x = 1 }`,
`List(i64){}`, `mod.Config{ port = 80 }`. The separator-dot form `Type.{…}`
is a hard error with a fix-it to the compact spelling. Contextual `.{…}` keeps
its leading-dot form.

A **dot-led** block after a value stores the value, binds a pointer to it,
runs the block, and yields the (possibly mutated) value. The value is any
postfix expression.

```sx
b := Button{ label = "Play" }.{
    self.label = "Go";
};
c := make_button().{ self.label = "Go"; };

// A `|name|` header names that pointer instead of `self`; it binds exactly
// one name, and `*T` is its type.
b1 := Button{ label = "Play" }.{ |btn|
    btn.label = "Go";
};

// A bare second brace group is a scope of its own — the `;` ends the
// construction.
b2 := Button{ label = "Play" };
{
    print("built\n");
}
```

`push` context expressions may be named aggregates; the body brace is the push
scope (not a second competing trailing form):

```sx
push .{ allocator = a } { … }              // idiomatic
push Context{ allocator = a } { … }        // explicit Context literal
```

#### Anonymous Structs

A bare `.{ … }` literal without a target self-types as an *anonymous structural
struct*: named contributions come first, in order of first occurrence; each
takes the last contributed type and value, with initializers typed independently.
Unnamed contributions follow in their contribution order, regardless of written
order, and receive their whole-struct index as a name (`"0"`, `"1"`, …). Fields
are accessed through `@field`.
`.{x}` shorthand is named; `.{ (x) }` is the unnamed escape.
For a bare literal whose anonymous target contains index-named fields, named
contributions match fields by name, unnamed contributions fill only index-named
slots in order, and target fields supply the initializer types.

```sx
A :: struct { px: i16; py: i32; }
B :: struct { py: i32; px: i64; }
a := A{px = 3, py = 4};
b := B{py = 8, px = 70000};
ab := .{..a, ..b};              // struct { px: i64; py: i32; }
ba := .{..b, ..a};              // struct { py: i32; px: i16; }
mixed := .{7, ..a, px = 70000}; // struct { px: i64; py: i32; <7>; }
```

Inline anonymous type **annotations** (`struct { x: i64; }`, `union { … }`,
`enum { S: T; … }`) produce the same kind of type, in any type position —
including a function's return type (`make :: () -> struct { x: i64; } {
.{ x = 3 } }`; a bodyless `F :: () -> struct { … };` stays a function-type
alias).

Anonymous type equality is by **shape**, never by name: two anonymous types
with the same canonical field sequence (names + types, in order) are the SAME
type — across literal and annotation sites — and differently-shaped ones are
always distinct types. Each anonymous struct annotation keeps its own field
defaults; defaults affect construction, not type equality or assignability:

```sx
a : struct { x: i64; } = .{ x = 1 };
b : struct { y: f64; } = .{ y = 2.5 };   // distinct type from a's — fine
@typeEq(@typeOf(a), @typeOf(.{ x = 3 }))  // true — same shape, same type
```

#### Field Access and Assignment
```sx
v1.x        // read field x of struct v1
v1.x = 3.0; // assign to field x of struct v1
```

#### Struct Value Equality

`==` and `!=` on two struct values are **field-wise**: two structs are equal iff
every field is equal (the same element-wise policy as tuples, which share the
struct layout). Each field is compared against its own type — an `f64` field uses
the ordered IEEE compare (NaN semantics per §Operators — consequently a struct
containing a NaN field is NOT equal to itself), an array, slice or `string`
field uses content equality (§Array Types), a nested struct/tuple field
recurses, a pointer field compares by identity, and an `?T` field
compares by the optional value-equality rule (§Optional Types — both-null
equal, one-null unequal, both-present → payload compare). Because the comparison walks named
fields, **padding bytes are never read** — a byte-wise compare would be
non-deterministic for a struct with alignment gaps, which is precisely why the
compare is field-wise.

A struct is **not comparable** — the whole `==` / `!=` is a compile error — when
any field has no defined value-equality: a `union` field, whose
inactive-variant bytes are unspecified. That mirrors the rejection of a bare
`union` top-level `==` operand. `<`, `<=`, `>`, `>=` are not defined on
structs.

#### Struct Member Spread
`..X` in a struct body splices the operand's members at that position: a pack
supplies positional fields, and a struct type supplies its named fields and
types. Other operand kinds are compile errors. A struct operand containing a
private field cannot be spread, including in its declaring file. Spread fields
receive no base defaults; explicit fields keep their declared defaults.

```sx
UBase :: struct { x: i32; y: i32; }
UExt :: struct { ..UBase; z: i32 = 3; }
e := UExt{x = 1, y = 2};
print("{}\n", e.z);  // 3
```

The operand's layout is resolved on demand, including for a struct declared
later in the file. Member spread is a compile-time expansion with no runtime
overhead.

#### Struct Interpolation
Struct values in string interpolation print their fields with no type-name
prefix (`Type` values keep their names):
```sx
print("{}", v1);  // {x: 1.0, y: 2.0, z: 3.0, w: 0.0}
```

### Struct Methods
Functions declared inside a struct body become methods, registered as `StructName.method`:
```sx
Point :: struct {
    x, y: i32;

    sum :: (self: *Point) -> i32 { self.x + self.y; }
}

p := Point{x = 3, y = 4 };
print("{}\n", p.sum());  // 7
```

Methods receive the struct (typically as a pointer) as their first parameter. Dot-call syntax `obj.method(args)` resolves struct methods — it is **not** UFCS for arbitrary free functions. A free function becomes dot-callable only by opting in with `ufcs`.

A method of a generic struct reads the struct's parameters as the instance it
is called on binds them: a type parameter is that type, and an integer
parameter is a constant of its declared type.
```sx
Buf :: struct ($N: u32) {
    data: [N]u8;
    cap :: (self: *@This()) -> u32 { N }
}

b : Buf(4) = ---;
print("{}\n", b.cap());  // 4
```

A struct body declares fields, methods and value constants; a constant whose
value is a type (`Inner :: Mode;`) is refused where it is declared.

### Constraints and Interfaces

A **constraint** and an **interface** each name a set of method
signatures. A type conforms by providing those methods in an `impl`
block. A constraint bounds generic binders and has no runtime values; an
interface is additionally a runtime handle with dynamic dispatch.

```
decl := Name '::' ( 'constraint' | 'interface' ) [ '(' params ')' ] '{' body '}'
```

Both head words are contextual: ordinary identifiers everywhere else,
read as declaration heads only in this `::`-head slot. `protocol` is an
ordinary identifier.

#### 1. The two declarations

| declaration | runtime values | dispatch | conformance |
|---|---|---|---|
| `constraint` | none | monomorphized per use site | `impl` |
| `interface` | erased handle, 3 words, borrow-only | vtable pointer | `impl` |

```sx
Ord   :: constraint { less :: (self: *Self, other: Self) -> bool; }
Into  :: constraint(Target: Type) {
    convert :: (self: *Self, alloc: Allocator) -> Target;
}
Show      :: interface { fmt :: (self: *Self) -> string; }
Hasher    :: interface {
    put :: (self: *Self, bytes: []u8);
    sum :: (self: *Self) -> u64;
}
Allocator :: interface {
    allocBytes   :: (self: *Self, size: i64, align: i64) -> *void;
    deallocBytes :: (self: *Self, ptr: *void);
}
View      :: interface {
    fit    :: (self: *Self, proposal: ProposedSize) -> Size;
    layout :: (self: *Self, bounds: Frame);
    render :: (self: *Self, ctx: *RenderContext, frame: Frame);
}
Series    :: interface(T: Type) {
    count :: (self: *Self) -> i64;
    at    :: (self: *Self, i: i64) -> T;
}
```

The examples throughout describe one notional program built from the
declarations above; every snippet restates the declarations it touches,
so each reads in place.

#### 2. Declaration

**Body.** A body holds method signatures and default-method bodies —
nothing else (no fields, no constants).

**Receiver.** Every method declares its receiver explicitly as the first
parameter, `self: *Self` or `self: Self`. A first parameter of any other
shape is a parse error. An impl's receiver spelling must match the
declaration. Dispatch passes the receiver as the context pointer in the
ABI regardless of spelling; a `self: Self` receiver reached through
dynamic dispatch receives a **copy** of the referent (made by the
dispatch thunk or switch arm before the body runs), so mutations of a
by-value receiver are never visible through the handle, matching the
concrete call.

**`Self`.** A contextual keyword naming the conforming type. A
constraint method may mention it at any depth in later parameters and
returns (`Self`, `*Self`, `?Self`, `[]Self`, `Buffer(Self)`). An
**interface** body refuses such a signature at the declaration.

```sx
Eq :: interface { eq :: (self: *Self, other: Self) -> bool; }
```
```
error: 'eq' mentions 'Self' past the receiver, so an interface cannot
       carry it — declare 'Eq' as a constraint and bind through it
       ('$T/Eq')
```

An interface with an empty body is legal and erases with an empty
vtable. Slots index the methods in declaration order. Non-receiver
parameters keep their declared concrete types; only the receiver erases.

**Keyword member names.** Every reserved word except `inline` is a legal
*bare* method name — including the keyword-classified type names (`f32`,
`f64`); `inline` alone is spellable only in backtick form
(`` `inline ``).

**Default methods.** A method with a body is a default; impls may omit
it (or override it by providing their own). Default bodies are compiled
**per conformer**, against the concrete `Self`, so a call
`self.method(…)` inside a default body resolves statically against the
conformer, and a by-value receiver or return spelled `Self` is the
conformer's value (`padded :: (self: Self, p: f32) -> Self { b := self; …; b }`).
Dynamic dispatch happens at the outer call site only — the vtable slot
for a defaulted method points at that conformer's compiled instance.

**Parameter defaults.** A constraint method's parameter may carry a
default (`rounded :: (self: Self, r: f32 = 4.0) -> Self`), written on the
declaration alone: a call that omits the argument fills it from there,
whether the conformer answers with the default body or with its own
method, and an impl method that writes a default is refused. An interface
or open-set method takes none — its calls dispatch without the
declaration.

**Parameters.** The head may declare type and value parameters, exactly
as generic structs do (`constraint(T: Type) …`, `interface(N: u32) …`).
Parameters are in scope throughout the body. A parameterized declaration
is a *family*; each canonical argument tuple names one constraint or one
interface. Canonicalization resolves type aliases and folds value
arguments to comparable constants.

#### 3. Conformance — `impl`

```sx
Point   :: struct { x, y: f64; }
Sine    :: struct { freq: f32; }
Counter :: struct { n: i64; }
Buffer  :: struct($T: Type) { items: []T; }

impl Show for Point {
    fmt :: (self: *Point) -> string { … }
}

impl Series(f32) for Sine {                // conformance to one instantiation
    count :: (self: *Sine) -> i64 { 64 }
    at    :: (self: *Sine, i: i64) -> f32 { self.freq * xx i }
}
impl Series(i64) for Counter {
    count :: (self: *Counter) -> i64 { self.n }
    at    :: (self: *Counter, i: i64) -> i64 { i }
}
impl Series($T) for Buffer(T) {            // blanket: one impl, a family of conformances
    count :: (self: *Buffer(T)) -> i64 { self.items.len }
    at    :: (self: *Buffer(T), i: i64) -> T { self.items[i] }
}
```

- `impl` blocks are declarations at file top level or inside a scope (§9).
  Conformance is retroactive:
  any module may implement any constraint or interface for any type with
  canonical identity. Conformer identity is canonical type identity;
  structural types canonicalize structurally.
- A **constraint** head takes structs, unions, enums, builtins,
  structural composites (`[]T`, `[N]T`, fn types), **and interface
  types** as conformers.
- An **interface** head takes concrete conformers. `impl Q for I` with
  both `Q` and `I` interfaces is refused — an interface handle is not a
  concrete type, and re-erasure (§6.4) is the conversion between them.
- A **function-type** head — `impl (i64) -> i64 for Accumulator` — makes a
  nominal callable, requires `call`, and is limited to one per conformer; see
  [Generic bounds](#generic-bounds).
- In a blanket impl, `$T` introduces the parameter at its first mention;
  later mentions are bare references.
- Impl methods also register as ordinary methods of the type
  (`Point.fmt`), so concrete calls never pay dispatch. If the type
  already declares a member (method or field) with the same name: a
  method with the exact signature satisfies conformance and the impl may
  omit it (providing it anyway is a duplicate definition error); any
  other same-name member is a compile error at the impl — sx does not
  build overload sets across impl registration.
- An impl must provide every non-default method not already satisfied by
  an exact-signature existing method.
- **Coherence.** Duplicate `(instantiation, conformer)` pairs follow
  import-scoped visibility: a duplicate within one compilation unit is
  an error at the impls, naming both; duplicates across modules are
  diagnosed at a use site that sees both. Colliding blankets are not
  diagnosed (nothing exists to collide at).

**An interface type as a conformer.** An interface's own methods are
members, so exact-signature satisfaction covers them: where the
constraint's signatures are the interface's, the impl body is empty.

```sx
Sized :: constraint { size :: (self: *Self) -> i64; }
Boxed :: interface { size :: (self: *Self) -> i64; }

impl Sized for Boxed { }                   // 'size' is already a member
```

A constraint method mentioning `Self` past the receiver is not an
interface member, so it needs a real body in the impl:

```sx
impl Ord for Boxed {
    less :: (self: *Boxed, other: Boxed) -> bool { self.size() < other.size() }
}
```

**Comptime-expanded conformance.** `impl` blocks participate in the
ordinary top-level comptime declaration forms. An `inline if` gates
conformance on comptime facts — the dead branch's impl never exists,
joins no set, and emits nothing:

```sx
inline if @host.os == .ios {
    impl View for CameraButton { … }
}
```

A top-level `inline for` unrolls one declaration group per comptime
element — enumerated conformance over a curated list, with the
reflection builtins supplying field-wise bodies. The iterable here is a
comptime array of types; the capture binds each element as a comptime
`Type` constant, usable in type position (the impl head, the receiver
spelling) exactly like a `$T: Type` binding:

```sx
Point  :: struct { x, y: f64; }
Rect   :: struct { origin: Point; w, h: f64; }
Color  :: struct { r, g, b, a: f32; }
Widget :: struct { value: i64; }

Buf :: struct { … }
writeField :: (out: *Buf, name: string, v: any) { … }

Serialize :: interface {
    write :: (self: *Self, out: *Buf);
}

SERIALIZABLE :: .[Point, Rect, Color, Widget];

inline for T in SERIALIZABLE {
    impl Serialize for T {
        write :: (self: *T, out: *Buf) {
            inline for f in @typeInfo(T).struct.fields {
                writeField(out, f.name, @field(self.*, f.index));
            }
        }
    }
}
```

Each unrolled iteration is an ordinary impl with a concrete `T`:
membership, coherence (two iterations landing on one pair are the
ordinary duplicate error, naming the unrolled sites), and every
downstream rule apply to the expanded program unchanged. The list's
elements are concrete types; a `@run`-computed list is legal and
expansion-driving (§6.9). A duplicate element or a nested unroll
diagnoses with cursor provenance ("T = Point, i = 1"). A type declared
inside the body flattens to module scope, so declaring it per iteration
is the duplicate-declaration error — parameterize it instead
(`Vec :: struct($N: u32)`). The bound-blanket (`impl Show for $T/Ord`)
is not a supported form — the `for` target names a type constructor.

**Expansion is monotone and deterministic.** Expansion only *adds*
conformances — nothing retracts. Expansion-driving comptime may consult
per-pair conformance facts (a probe, `T is C`, a conversion), under the
scheduling discipline of §6.9: positive facts answer immediately,
negative answers wait for the impls that could answer them to be final,
and an expansion that depends negatively on a fact it can still feed is
the expansion-deadlock error. No reflection enumerates a conformer set,
at comptime or runtime — conformances are unobservable as collections.

#### 4. Constraints

A constraint has **no runtime values**. It bounds generics and serves as
a compiler-recognized customization point.

```sx
Ord :: constraint {
    less :: (self: *Self, other: Self) -> bool;
}
impl Ord for i64 {
    less :: (self: *i64, other: i64) -> bool { self.* < other }
}

largest :: (xs: []$T/Ord) -> T { … }          // bound: any T conforming to Ord

// Into, restated from §1:
Into :: constraint(Target: Type) {
    convert :: (self: *Self, alloc: Allocator) -> Target;
}
// `@convert(T, val, alloc = context.allocator)` is the one entry to an
// `impl Into(T) for Source`: the compiler monomorphizes `convert` for the
// (Source, T) pair and emits a direct call. `xx` and `as` never reach
// `Into`.
```

**A constraint makes no value.** Every value spelling — a
constraint-typed position, `xx`, `as C` — is a compile error:

```sx
o : Ord = 5;      // i64 conforms — but Ord has no values to make
```
```
error: cannot make a value of 'Ord' — a constraint has no runtime
       values; use the concrete type, a generic bound ('$T/Ord'), or an
       interface where a handle is needed
```

**Emission: none.** A constraint produces no vtables, no tables, no
metadata. Its methods exist only as monomorphized direct calls at use
sites. Default methods are shared code in source only; each bound
instantiation compiles them against the concrete `Self`.

A marker constraint (empty body) is legal; it partitions types for
overload/bound purposes and costs nothing.

##### 4.1 The `Default` constraint

`std/core.sx` declares the constraint a type sets its own default value
through:

```sx
Default :: constraint {
    default :: (self: *Self);
}
```

A struct, enum or union the program declares implements it to set its own
default. `@default`, `x : T;`, a field of type `T` a struct literal leaves out
and each element of a default `[N]T` call `T.default` on the slot they
initialize, which arrives uninitialized — at run time, in a compile-time
evaluation, and in a module global, which is built in its own storage, so a
default that keeps `self` keeps the global's address. A struct, union, array
or variant literal and `@default` that initialize a variable, a global, a
field, a union member, an element, or the payload of an optional or a
variant, as written or as a declared default, are built in it, so the
defaults they reach run there; a self block on a literal that reaches one
runs there as well. It gives a struct a default whatever its fields; `T{}`
stays the literal, built from the field defaults:

```sx
Color :: enum { red; green; blue; }
impl Default for Color {
    default :: (self: *Color) { self.* = .red; }
}

Store :: struct { gpa: Allocator; count: i64; }
impl Default for Store {
    default :: (self: *Store) { self.* = .{ gpa = context.allocator }; }
}

c : Color;      // .red
s : Store;      // gpa = context.allocator, count = 0
```

No other type implements it: a primitive, pointer, slice, optional, array or
vector keeps its built-in default — `impl Default for i64` is a compile error —
and a type declared for the purpose gives another.

`$T/Default` and `T is Default` accept every type that has a default value
(§[`@default`](#default)), an impl or not: `i64 is Default` is true, and so is
a struct whose every field has a default. `Color is Default` is true only
through the impl above. The method itself is an impl's: `T.default` names one
only where `T` implements `Default`.

#### 5. Interfaces

##### 5.1 Handle layout

```
interface:  { ctx: *void, typeId: Type, vtable: *Vtable }    3 words

            ┌──────────┬────────────┬───────────┐
Show handle │ ctx *────┼─►referent  │ vtable *──┼─► global constant,
            │          │  typeId    │           │    one per pair
            └──────────┴────────────┴───────────┘
```

Slot 0 is the referent's address; slot 1 is the referent's concrete type
id, stamped where the handle is built. The first two words are
byte-identical to an `any` `{data, typeId}` — an interface handle *is*
an `any` of its referent, extended with dispatch information. `@typeOf`,
the downcast, the type switch, and `@Interface` all read this prefix.

A handle **borrows**. The referent lives outside the handle, the handle
carries no allocator and no ownership word, and copying a handle — `q :=
p`, argument passing, returning, struct/array copying, storing into and
reading out of containers — copies the three words and aliases the same
referent. Nothing owns an interface value: no spelling allocates one,
and `mem.free` refuses one (§5.3).

Vtables are global constants, one per `(instantiation, concrete type,
impl)` — a parameterized interface gets distinct vtables per
instantiation, and distinct impls of the same pair in
visibility-disjoint modules (§3) each get their own. Within any one
import scope exactly one impl is visible, so every coercion site selects
one vtable deterministically. They emit on first use of a pair and are
never allocated or freed at runtime.

##### 5.2 View coercion

An interface-typed **target position** — any slot of type `I`, the operand
of a `?I` wrap included — coerces its operand into a handle over the
operand's own storage.

| operand | result |
|---|---|
| lvalue of a conforming concrete type | handle borrowing that storage in place |
| `*T`, `T` conforming | handle borrowing the pointee |
| `*I` | loads the handle out of the pointee |
| a value already of type `I` | the handle, copied |

There is no rvalue arm. An I-typed target never invents a temp: a
concrete rvalue has no storage of its own to borrow, so it is a compile
error.

The `*I` arm is read before the pointer arm, so a `*I` operand yields
the stored handle rather than a handle over the pointer.

```sx
Widget  :: struct { value: i64; }
Sizable :: interface { size :: (self: *Self) -> i64; }
impl Sizable for Widget {
    size :: (self: *Widget) -> i64 { self.value }
}

measure :: (v: Sizable) -> i64 { v.size() }
pretty  :: (v: $T/Sizable) -> i64 { v.size() }

w  := Widget{ value = 7 };
s : Sizable = w;                    // borrows w in place
measure(w);                         // same coercion at the argument
measure(*w);                        // a pointer borrows its pointee
u : Sizable = s;                    // the handle, copied — one referent
pretty(Widget{ value = 8 });        // $T/I is not an I-typed target
p := mem.make(a, Widget{ value = 9 });   // @Init argument, *T result
measure(p);                         // *T arm
```

```sx
measure(Widget{ value = 8 });               // error — a concrete rvalue at an I target
```
```
error: cannot borrow a temporary into a 'Sizable' handle — bind the
       value where it lives, or write it through 'mem.make' and
       use the handle over that
```

**Explicit coercion.** `x as I` states the same coercion, over the same
arms, at any expression position. There is no allocating form. The cast
is optional when the destination is already I-typed: `measure(w)` and `measure(w as Sizable)` are the same
coercion.

**`.{ }` is a struct literal.** It never forms a handle and is never
`?T` absence: `x : ?I = .{}` is a compile error.

**`?T` none is `null`.** Absence of `?I` is spelled `null`, the same as
`?i32` and `?Closure`. `null` does not type at a non-optional slot
(`x : I = null` is a compile error naming `?I`); `*T = null` is the null
pointer.

**`---` is uninit.** A non-optional I slot may be `---` (LLVM undef, no
handle). `parentAllocator: Allocator = ---` is the glyph cache's: `init`
writes the field.

##### 5.3 `mem.free`

`mem.free` handles closures and slices. An interface handle owns nothing, so
`mem.free` refuses one, as it refuses a constraint-typed anything (there are
no values at all) and any other argument kind.

##### 5.4 Dangling borrows

A handle borrows under the ordinary pointer doctrine: unchecked, valid
while the referent lives. A handle that outlives its referent dangles.

```sx
collect :: (out: *List(View)) {
    b := Button{ label = "ok" };
    out.append(b);       // the handle borrows `b`, which dies at the return
}
```

A `$T/I` callee that stores `v` as `I` borrows the parameter slot, which
dies at callee return — not policed.

Struct fields, containers, and the Context snapshot a thread or fiber
inherits all carry handles this way; keeping the referent alive is the
program's job.

#### 6. Semantics

##### 6.1 RTTI: `@typeOf`, downcast, type switch

Every handle answers `@typeOf` with its referent's concrete type id,
read from slot 1. The downcast `(p as? T)?!` and the type switch on a handle
subject follow the same source: a runtime typeId compare. There is no
implicit opening of a handle; the type switch is the opening construct.

##### 6.2 `@Interface`

```sx
@Interface :: struct { ctx: *void; typeId: Type; }
```

`p as @Interface` (and `xx p` at an `@Interface` target) builds the pair
**field-wise per the operand's layout — never a bit reinterpret**: a
prefix copy of the handle.

##### 6.3 The `any` bridge

Boxing a handle into `any` yields a view of the **referent**: `{data =
ctx, typeId = concrete}` — the handle's byte prefix. The reverse
direction is refused: `av as? I` with an *interface* target on an `any`
receiver is a compile error (an `any`'s tag is always a concrete type, so
the query could only ever answer null) — ask for the concrete type or use a
type switch.

##### 6.4 Re-erasure — `p as? Q` between interfaces

Re-erasure to a different interface is a direct query, never a manual
downcast-then-erase — the
concrete type behind `p` is not statically known, so only the compiler
can perform it.

The conformance check and the result's vtable word are one runtime read
of a link-time `(typeId, Q) → vtable-or-null` table over the pairs with
a **program-unique** impl. The result handle reuses `p`'s ctx and
typeId and takes the table's vtable-or-null (same referent, new
dispatch word). A pair with visibility-disjoint duplicate impls (§3) is
absent from the table and reads null: the site-local visibility that
arbitrates an ordinary coercion does not exist at a dynamic conversion.
The table is built per `Q` when a re-erasure to `Q`, a runtime
conformance `is` against `Q` exists; construction waits on the impl facts
of §6.9.

Both forms read the same null: `(p as? Q)?!` panics, `p as? Q` answers
null. `Q == I` is the identity handle copy of §5.2.

##### 6.5 Equality

`==`/`!=` are not defined on interface handles (compile error, as on
`any`): two handles may reference one referent, equal bytes may be
distinct referents. Compare `@typeOf`, downcast and compare concretely,
or define an interface method. Map keys follow from `==`: refused.

##### 6.6 Interfaces in aggregates, generics, statics, and the Context

Interface types are ordinary storable types: struct fields, array
elements, returns, and **generic type arguments** — `List(Show)` and
`List(Hasher)` are both lists of 3-word handles, and `@sizeOf` answers
per §5.1. An interface type may itself be an instantiation argument of
another (`Series(View)`).

**Static positions.** Four positions build their handle before `main`
runs: a module-scope global's initializer, an `@context.extend` default,
an interface-typed struct-field default, and a field or element of a
statically-constructed value. In each of them the one operand that
coerces names a **module-scope global**:

```sx
kAllocator : SystemAllocator = .{};
@context.extend allocator: Allocator = kAllocator;    // bare global
fallback : Allocator = mem.kAllocator;                // module-qualified
```

The initializer is a bare or module-qualified path whose **root** is a
module namespace, with `xx` recursing into it. A path rooted at a global
*value* (`g.field`) is refused — the coercion needs the global's own
symbol. Every other operand refuses, `@run` included: the position is
judged on the written shape. `---` leaves the handle undefined, as it
leaves any value. A read of `context` copies the default context's handle
([`context` in a static initializer](#context-in-a-static-initializer)).

`push .{ allocator = arena }` is not a static position: a `push` field
is an ordinary interface-typed target over a frame-scoped Context.

**Context.** Context defaults are mandatory and comptime-evaluable, and
an interface-typed default folds to the handle over the named global — a
borrow, never null (a null ctx is exclusively the `?I` absent
sentinel). Threads and fibers inherit the context by snapshot; a
snapshot copies handles, not referents (§5.4). `context.allocator` rides
the same snapshot, so the spawning container — not the language — is
responsible for pushing an allocator that outlives the spawned fiber or
thread when the ambient one does not.

##### 6.7 Packs and variadics

- `..xs: []I` (runtime variadic, erased element): each trailing argument
  coerces per §5.2 and packs into a runtime `[N]I`;
  `xs[i].method()` dispatches dynamically. The array is call-scoped; the
  handles do not invent referents — each element is already an lvalue, a
  `*T`, or a handle.
- `..$xs/I` and `..$xs/C` (comptime heterogeneous pack): each element
  keeps its concrete type and calls monomorphize. A pack head may be
  either declaration. An element already typed as the head interface
  copies (identity); it does not require `impl I for I`.

##### 6.8 UFCS

An interface-typed receiver dispatches its own members first and falls
through to `ufcs` functions only for **non-members**
(`context.allocator.create(Session)` after `..mem;` — `create` takes the handle as its
first parameter). Constraint-bound receivers resolve at
monomorphization.

##### 6.9 Compile-time execution

Comptime handles are **symbolic**: the VM carries `{ctx, concrete type,
impl}` — the **impl selected at the coercion site**, since
visibility-disjoint duplicate impls (§3) make "the concrete type's impl"
ambiguous without it. Vtable addresses are link-time artifacts that do
not exist during compilation. Coercion at comptime is legal under the
rules of §5.2; dispatch resolves directly against the carried impl — the
VM devirtualizes, exactly as constraint resolution does — including
through Context fields such as the ambient allocator.

Comptime execution is **per-evaluation**: each evaluation (a driver, an
ordinary `@run`) owns its VM, heap, and **VM-local Context**; suspension
parks and resumes *that* evaluation — its VM state is never shared with
or visible to another evaluation, so scheduler order cannot leak through
Context or heap state. The Context's interface-typed fields reference
VM-owned instances, whose mutations (an allocator's bookkeeping, an
arena's cursor) are execution-local and discarded when the evaluation
completes — comptime code cannot mutate globals: the VM reads globals
into VM-local copies and never writes back. A VM object **corresponds**
to a declared global by provenance: it is the object the VM created to
represent that global when first referenced (the context-default fold
included), holding the value the global's initializer gives it;
correspondence survives borrows, not copies — a struct copy is a new
object and escapes through the temporary path. An initializer that runs
at compile time — a `@run`, a default an `impl Default` sets (§4.1) —
runs once in each evaluation that reads or writes its global; taking the
global's address runs nothing. One that reads or writes a global whose
own initializer is still running is a compile error, unless it is that
global's default building the global in its own storage.

**Scheduling.** Comptime entangled with conformance — the conditions and
iterables of top-level `inline if`/`inline for`, any `@run` they
transitively reference, and body-level comptime reached by
monomorphizing an impl — evaluates under one dataflow discipline:

- **Impl presence only grows**, so a *positive* fact — a probe answering
  true, a `T is C` hit — is readable the moment it exists and can never
  be invalidated. A *negative* answer — a soft probe yielding null — is
  utterable only once the impls that could answer it are **final**: no
  unexpanded `inline if`/`inline for` branch can still contribute one.
  Contribution is judged syntactically and conservatively: an unexpanded
  body mentioning `impl P for …` contributes to `P`, and one holding an
  `@import` contributes the whole surface of the module it names — the
  impls, declaration names and `@context.extend`s that module authors,
  transitively through its own imports and branches — because selecting
  the branch is what brings them in.
- **Re-erasure facts depend on impl multiplicity** (the program-unique
  rule, §6.4), and uniqueness is not monotone — a later impl destroys
  it. A re-erasure therefore gates on finality of the target interface's
  pairs in **both** polarities.
- **The declaration namespace follows the same rule**: a name-lookup hit
  is monotone-safe (declarations are never removed); a miss in code
  under this discipline suspends until the scope is final — no
  unexpanded branch can still declare the name.
- **The program Context is a single layout**, so an evaluation that
  reads it waits for that layout to settle: while any unexpanded branch
  could still declare a `@context.extend` or the `Context` struct
  itself, the Context is not final, and the evaluation suspends against
  Context-ready exactly as it suspends against an open conformer set.
  Contribution is judged syntactically, like an `impl`'s. Once nothing
  can contribute, the decided declaration space settles whether the
  program has a Context and registers, the deterministic layout
  assembles, and the default context is built from the selected
  branches' defaults — an untaken branch contributes no field.
- An evaluation needing a not-yet-utterable answer **suspends** — its VM
  state parks as a bookmark against the facts it awaits (presence of a
  pair or name, finality of a set or scope) — and the scheduler
  proceeds; the bookmark resumes when a fact fires. Every instruction
  runs exactly once: nothing is speculative, nothing re-runs, no
  evaluation ever observes a fact that later changes.
- **Quiescence is the error**: if the scheduler stops with parked
  evaluations remaining — whether the wait runs through one expansion or
  several — the program is refused, naming every parked evaluation and
  the facts it awaits. The self-feeding expansion is the simplest
  instance; a parked state admitting more than one consistent outcome is
  genuinely ambiguous, and sx refuses rather than electing a fixpoint.

  ```sx
  GPA :: struct { … }
  Serialize :: interface { write :: (self: *Self, out: *Buf); }
  HAS :: @run { g := GPA{… }; g is Serialize };
  inline if !HAS { impl Serialize for GPA { … } }
  ```
  ```
  error: expansion deadlock — nothing can run: every compile-time
         unit still waiting needs a fact only another waiting unit
         could publish, so the expansion depends negatively on a set
         it feeds
  ```

- A suspended **hard** operation — a dispatch, an unconsumed conversion,
  a coercion — whose awaited fact never arrives diagnoses at finality
  with the ordinary error at the operation's site. A suspended **soft**
  probe answers null.

**The probe.** `gpa is Serialize` on a *concrete* value answers
conformance directly, no value ceremony.
What it answers is **site-local impl visibility** — the same static fact
that decides whether the site could coerce, and a different question
from the dynamic re-erasure check, which consults program-wide
uniqueness (§6.4). Under the discipline, a negative gates on
declaration-space finality — impls are declarations. A probe is not a
value use: it arms the coherence diagnostics of the instantiation it
queries (§3) and reaches nothing for emission.

**The phase law.** All comptime execution not under the discipline runs
**after the declaration space is final**, so every such `@run` sees the
same world and **cannot enlarge it**: an operation requiring a
conformance no impl provides is a compile error at the operation's site
rather than a fact the run publishes. Post-fixpoint code may instantiate
types freely for every other purpose. Conformances remain unobservable
as *collections* at every phase (no enumeration reflection exists, §3);
the granted facility is per-pair facts — a probe, `T is C`, a conversion
— under the discipline above.

**Escape.** A comptime result carries a handle into the runtime image at
a `::` comptime constant, and at an interface-typed field inside an
escaping comptime aggregate. A `:` global's own initializer, and an array
constant's, is the static position of §6.6, and runs this path only where
it holds a part no constant holds — a default an `impl Default` sets
(§4.1), a variant with a payload, or a union literal — when it is built in
its own storage. The values such a literal holds, a variant's payload and a union's
member, are compile-time constants, as a struct literal's fields are. The
escape resolves per the referent:

- a referent that *is* a declared global — a named instance, the object
  behind a context default — relocates `ctx` to that global's symbol:
  nothing is copied, mutability is preserved, and the global's runtime
  bytes are its declared initializer (comptime-era mutations were
  execution-local and vanish; two evaluations whose instances diverged
  both relocate to the one global, and neither state wins). An interior
  pointer *into* such an instance's VM state, a slice's or string's data
  included, refuses to escape ("points
  into a global's compile-time state, which is discarded"), except into
  a global built in its own storage: its runtime bytes are the ones
  built, so the pointer lands at the same offset in the global;
- a comptime **temporary** referent materializes as an anonymous image
  global in writable data, deduplicated by comptime object identity
  *within the evaluation* (cross-evaluation temporaries are distinct
  objects and never deduplicate) — two handles that shared one object
  share one global, so borrow semantics survive the escape. Escaped
  temporaries are literal-class static data: they belong to no
  allocator, and freeing one through any allocator is the ordinary
  mispairing hazard. Materialization is **type-directed**: the
  referent's bytes are walked by its concrete layout; nested handles
  recurse (their referents materialize and all of their words resolve),
  interior pointers recurse, function references resolve to their
  symbols, and a union is its bytes, since its value does not say which
  member is live — one with a member that may hold an address cannot be
  walked, nor, for a target whose pointer width is not the compiler's,
  one with a member that width lays out (a `usize` or `isize` at any
  depth); an escape whose carried value cannot be walked is refused;
- the handle's third word resolves at link to the `(interface, type,
  impl)` vtable of the impl carried from its coercion site;
- an escape is a **value use** of its instantiation (§6.6).

#### 7. Reflection

- A directly reified `Type` may name an **interface or a constraint**:
  `tv : Type = Show;` and `cv : Type = Ord;` are both valid. A `Type`
  derived from a value (`@typeOf`) always tags the concrete referent.
- A reified constraint answers `@typeName`. `C is interface` is false,
  `C is struct` is false, and it matches no category.
- Composites *containing* an interface type (`*Show`, `[]View`) are
  concrete types and get tags like any other composite.

#### 8. Internals walkthrough

**Symbols.** Vtables: one global constant per `(instantiation, concrete
type, impl)`, every identity spelled in full — `Conv(f32)`/`Conv(i64)`
never share a vtable symbol (their slot types differ), and neither do
two visibility-disjoint impls of one pair (their bodies differ; the
impl's declaring module is part of the symbol). Canonical identity is
structural on the argument tuple after alias resolution — no
display-name truncation participates in any symbol or cache key.

**Emission points.** Vtables emit on first use of a pair. Marker/empty
vtables are emitted like any other. A slot holds its method's thunk only
when a call in the program dispatches that slot of the interface. Every
other slot is null, and its method is compiled only if code calls it
directly. The `(typeId, Q) → vtable-or-null`
re-erasure table of §6.4 emits per target interface when a re-erasure
to `Q`, a runtime conformance `is` against `Q`, or a `p as? Q` probe on
an erased receiver exists. The result handle reuses `p`'s ctx and
typeId and takes the table's vtable-or-null (same referent, new
dispatch word).

Coherence (§3) is diagnosed before codegen, so every conformance
diagnostic is an ordinary compile error, never a link error.

**Dispatch call sequence** (backend pseudocode, not sx syntax):

```
load p.vtable → load slot k → indirect call(ctx, args…)
```

**The standard `Allocator` is stdlib-owned.** Its declaration — the
head word and the method set — belongs to `std/core.sx`, not to the
compiler. The compiler-driven paths (the implicit-context allocation,
the Obj-C `+alloc`/`-dealloc` IMPs) find the allocator by NAME on the
assembled `Context` and go through ordinary dispatch, so the library
owns the declaration and no compiler change follows an edit to it.

Design notes and rejected directions: `design/protocols.md` (appendix).

### Anonymous products

A positional anonymous product is the type of `.{1, 2}`: an anonymous
structural struct whose fields are named `"0"`, `"1"`, …. Fields are accessed
through `@field` (see Reflection). `@typeInfo` on it is `.struct`. There is no
writable type spelling for a positional product other than `struct { ..P(Ts) }` (a pack
spread as the struct's one field — see "Variadic Heterogeneous Type Packs").
Named products are ordinary structs: `struct { x: A; y: B }`. Named fields
also have `.name` access.

`.{ … }` is the one aggregate literal. Untyped `.{1, 2}` infers the positional
product. Named `.{x = 10, y = 20}` against `struct { x: i64; y: i64 }` is a
named-struct value. Bare parentheses `(...)` are grouping only — a comma
inside bare parens is a hard error.

```sx
pair := .{40, 2};
@field(pair, 0);     // 40
@field(pair, 1) = 3;

named : struct { x: i64; y: i64 } = .{x = 10, y = 20};
named.x;             // 10

zeroed : struct { a: i32; b: i32 } = ---;
```

Equality on a positional product is field-wise `==` / `!=` (same as a struct).
There is no product concatenation, repetition, lexicographic compare, or
membership operator.

Bare parentheses are grouping:
```sx
(i64)            // grouping: resolves to i64
(i64) -> i64     // function type: takes i64, returns i64
(i64, i64) -> i64  // function type: takes two i64, returns i64
?(?i64)          // grouping → a genuine nested optional
[1](Closure(i64,i64) -> i64)  // grouping → array of one closure
```

#### Multiple Return Values (bare-paren return signature)

A function may return **multiple values** with a bare-paren return signature
(≥2 value slots) — positional `-> (A, B)` or named `-> (x: A, y: B)`, with an
optional trailing `!` error channel as the **last** slot (`-> (A, B, !)`). The
empty `-> ()` is `void`. A multi-return is interned as an anonymous structural
struct (fields `"0"` / `"1"`, or the named slots). It is valid ONLY as a
function/closure return type — a parameter, field, or variable annotation
`x: (A, B)` is rejected. A single-value `-> (T, !)` (one value + error) is NOT
a multi-return; it is the failable `-> (T, !)`, a dedicated kind, not a product
whose last field is an error set.

```sx
divmod :: (a: i64, b: i64) -> (i64, i64) { return a / b, a % b; }
stats  :: (a: i32, b: i32) -> (sum: i32, big: bool) { return sum = a + b, big = a > b; }
```

- **`return` forms.** Bare comma list — `return a, b` (positional) or
  `return x = a, y = b` (named, **in slot order**); no `.( … )` literal. A single
  positional `return v` is the ordinary single-value return. The list arity must
  match the value-slot count, and named elements must agree with the slots; a
  mismatch is a compile error (never a silent wrong result).
- **Consumption.** Destructure (`q, r := divmod(…)`) or single-bind + field
  access (`c := stats(…); c.sum`). For a failable multi-return the error rides
  the separate `!` channel — a bound value (`c := f() catch … `) holds only the
  value slots, never the error.
- **Optional.** `-> ?(A, B)` returns null or the tuple of the value slots
  (`return null`, `return .{ a, b }`). It returns one value, the optional, so
  it takes no `!` slot and no bare comma list `return a, b`.
- **Named returns as locals.** Named slots are in-scope assignable locals;
  assigning them all *is* the implicit return (no explicit `return` needed). A
  slot may carry a default (`(sum: i32 = 0, good: bool)`), which seeds the local
  and exempts it from the must-set rule. A slot that is not assigned on every
  non-diverging path and has no default is a compile error (definite assignment),
  and a slot name may not collide with a parameter name.

A multi-return is represented as an anonymous LLVM struct (same layout as a
named struct). `-> (i64, i64)` has LLVM type `{ i64, i64 }`. A value-carrying
failable `-> (T, !)` is a dedicated `{ value-slots…, u32 tag }` layout.

### Array Types
Fixed-size arrays with element type and length.
```sx
buffer : [5]f32 = .[0, 2, 3.5, 4, 0];
val := buffer[2];  // 3.5
buffer.len         // 5 (compile-time constant, i64)
```

`[N:X]T` is a **terminated** array: N elements followed by the terminator `X`.
Its `.len` is N and its storage is N+1 elements, the last holding `X`. An
index stays below `.len`, so a program reads the terminator through `.ptr`,
a many-pointer.
```sx
key : [3:0]u8 = .[65, 66, 67];
key.len            // 3
key.ptr[key.len]   // 0 — the terminator
@sizeOf([3:0]u8)   // 4
```
`X` is a value of the element type, so the element is an integer or float
type and `X` lies in its range; `[2:300]u8` and `[2:1]Point` are compile
errors.

A terminated value converts wherever the destination names the same terminator
or drops it — `[N:X]T` → `[:X]T` / `[*:X]T` / `[]T` / `[N]T`, `[:X]T` →
`[*:X]T` / `[]T`, `[*:X]T` → `[*]T`. Nothing implicitly ADDS one.

`==` / `!=` on two arrays or two slices compares **content**: the lengths,
then every element by its own type's rule — an `f64` element is the ordered
IEEE compare, so `nan != nan` and `0.0 == -0.0` where the bytes say otherwise.
An element type with no value-equality — a `union` — refuses the whole
comparison. `[N:X]T` compares its N elements; the terminator is the type's
guarantee, not part of the value. The two operands need one element type, and
an array meets the slice, so `[3]i64` and `[]i64` compare. A thin pointer
carries no length and compares its address instead.
```sx
a : [3]i64 = .[1, 2, 3];
b : [3]i64 = .[1, 2, 3];
a == b             // true — distinct storage, equal elements
a[0..3] == b[0..2] // false — lengths differ
```

A `.[ … ]` literal takes its element type from the annotation or target
(`x : [3]i16 = .[1, 2, 3]`). A bare literal's elements bind it as arguments
bind one binder ([Generic Functions](#generic-functions-monomorphization)):
`.[1, 2, 3]` is `[3]i64`, and with `x : i32`, `.[1, x]` and `.[x, 1]` are both
`[2]i32`. A bare `.[]` with no target is `[0]void`. A bare literal with no
target whose elements give no type (`.[null, null]`) is a compile error asking
for the annotation. A type prefix on the literal names the **aggregate** type
— `@Vector(3, f32).[…]`, `([2]?i64).[…]`, or an alias of an array type —
never the element type: a prefix that resolves to a non-array/vector/slice
type (`i16.[…]`, `Point.[…]`) is a compile error pointing at the annotated
form.

`@Array(N, T)` is the named form of the same type, written wherever `[N]T` is:
```sx
MyArr :: @Array(5, i32);         // equivalent to [5]i32
grid : @Array(2, [3]f32) = ---;  // equivalent to [2][3]f32
```

A **count** is a compile-time integer used as an array dimension, a `@Vector`
lane count, or a generic value-param count. A count is an integer-typed slot
under the narrowing rule of "Implicit float → integer" (§2 Type Conversions):
an integral compile-time float folds (`[4.0]i64` ≡ `[4]i64`) and a non-integral
one is rejected ("array dimension must be an integer, but '4.5' is a
non-integral float"). A count has no `xx` / `as T` escape.
The accepted *range* of a count is **context-dependent** — zero is legal for
some counts and not others:

- **Array dimension** — any compile-time integer ≥ 0. `[0]T` is a valid empty
  (zero-length) array; a negative dimension is rejected ("array dimension must
  be non-negative").
- **Generic value-param count** — bounded by the parameter's declared integer
  type. Zero is allowed (`Box(0)`, for `Box :: struct($N: u32)`, is a length-0
  instantiation); a value outside that type's range is rejected (`-1` or
  `5_000_000_000` for a `u32` param). A negative count is therefore accepted
  only when the declared type is signed.
- **`@Vector` lane count** — any compile-time integer ≥ 1 (strictly positive). A
  zero-lane or negative vector (`@Vector(0, f32)`) is rejected ("@Vector lane
  count must be a positive compile-time integer constant").

A **range bound** — the start/end of an `inline for` or `for` range — is a
range *endpoint*, not a count, so the count rules above do not apply. A bound
accepts any compile-time **integer**, including a negative one: `inline for
-2..1` iterates `-2, -1, 0`. An empty or inverted range (start ≥ end) runs zero
iterations rather than being an error.

### Slice Types
A slice `[]T` is a fat pointer `{ptr, i64}` referencing a contiguous sequence of `T` elements. `string` is `[]u8`: one type, which `@typeName` and `@typeInfo` report as `string` and `.slice`.

`[:X]T` is a **terminated** slice: the same `{ptr, i64}` fat pointer, whose
element one past `.len` is `X`, and a type of its own, distinct from `[]T`. A
`[:X]T` comes from a string literal (`[:0]u8`), a terminated array, an
open-ended subslice of a terminated value (§Subslicing), or a `.{ptr, len}`
literal, whose author asserts `ptr[len] == X` unchecked. `s.ptr[s.len]` reads
the terminator.
```sx
@typeName([]u8)    // "string"
@typeName([:0]u8)  // "[:0]u8"
s : [:0]u8 = "abc";
s.ptr[s.len]       // 0 — the terminator
```

`==` on two slices compares content (§Array Types), and a `HashMap` slice key
hashes its elements to agree with it.
```sx
// Arrays implicitly coerce to slices at call sites
arr : [5]i32 = .[3, 1, 4, 1, 5];
sortSlice(arr);   // [5]i32 → []i32 coercion

// Slice operations
items[i]           // read element at index
items[i] = val;    // write element at index
*items[i]          // address of element at index
items.len          // length (i64)
items.ptr          // raw pointer
```

The index of an array, a slice, a string or a vector is in `0..len`, for a
read, a write and an address. Where `flags.bounds` is on, another index
panics with `index out of bounds`, also a constant one. Where it is off, the
program has no check, and the optimizer may assume that the check would have
passed. A many-pointer has no length, so its index has no check.

`{}` prints a slice of `u8`, whatever its terminator or length word, and a
terminated `[N:X]u8` array as text. A plain `[N]u8`, and a sequence of any
other element type, prints as a list of its elements.

`.len` and `.ptr` name the fat pointer's own slots, and are places like struct
fields.

A `.{ … }` literal against a slice target reads its field names: `ptr` and
`len` write the fat pointer's own slots, and any other non-empty field list is
a list of ELEMENTS, coerced to `T` over a backing array exactly as `.[ … ]` is.
```sx
row  : []any = .{ a, t };                    // two elements, each boxed into `any`
view : []i64 = .{ ptr = nums.ptr, len = 2 }; // the header itself
```

Slices support generic type parameters: `[]$T` introduces type parameter `T` inferred from the element type of the argument (array or slice).

`@Slice(T, Len)` names the same shape with the length word spelled out: `Len`
is an integer type and the fat pointer is `{ptr, Len}`. `@Slice(T, i64)` and
`[]T` are one type; any other `Len` is a distinct type with its own ABI, and
`.len` reads as that `Len`.
```sx
Bytes :: @Slice(u8, u32);      // {ptr, u32}; `.len` is a u32
Plain :: @Slice(i32, i64);     // the same type as []i32
```
Indexing, `.len`, `.ptr`, subslicing and array→slice coercion read the same on
every `Len`; a subslice keeps its base's length word. A length that does not
fit the destination's `Len` is refused at every header formation. Widening
the length word (`@Slice(T, u32)` → `[]T`) is implicit; implicit narrowing of
a non-constant length is not.

### Subslicing
Arrays, slices, strings and many-pointers support subslice syntax to create zero-copy views:
```sx
arr : [5]i32 = .[3, 1, 4, 1, 5];
sub := arr[1..4];    // []i32 → [1, 4, 1]
head := arr[..3];    // []i32 → [3, 1, 4]
tail := arr[2..];    // []i32 → [4, 1, 5]

msg := "hello world";
word := msg[6..11];  // string → "world"
```
- `expr[start..end]` — elements from `start` (inclusive) to `end` (exclusive)
- `expr[start..]` — elements from `start` to end
- `expr[..end]` — elements from beginning to `end`
- `expr[..]` — the whole collection as a slice
- Result type: `[]T` for arrays, slices and many-pointers, `string` for strings
- No memory allocation — the result points into the original backing storage
- `0 <= start <= end <= len`, so `xs[xs.len..]` is the empty slice at the end
  of `xs`. Where `flags.bounds` is on, other bounds panic with `slice out of
  bounds`. Where it is off, the program has no check, and the optimizer may
  assume that the check would have passed. A subslice of a many-pointer has
  no check.

An open-ended `expr[start..]` of a terminated `[N:X]T`, `[:X]T` or `[*:X]T`
runs to its terminator and keeps it: the result is `[:X]T`. A `[*:X]T` has no
length, so its end is the first `X` at or after `start`, found by a scan. An
unterminated `[*]T` has neither, and slices only with an explicit `end`.
```sx
c : [:0]u8 = "hello";
c[1..]         // [:0]u8 → "ello"
c[1..3]        // string → "el"
p : [*:0]u8 = "world";
p[2..]         // [:0]u8 → "rld", length 3
```

Slicing an array is a **zero-copy view**: for an *addressable* array (a
local, a global, a struct field, or a `*[N]T` dereference) the slice
aliases the array's live storage, so a write through the slice is visible
in the array and vice versa. Slicing a **temporary** array — the result of
a call returning `[N]T`, an array literal, or any other rvalue with no
persistent storage — is a **compile error** (`cannot slice a temporary
array …`): a slice of it would be a dangling view the moment the statement
ends. Bind the temporary to a local first (`a := makeArr(); a[..]`). (Zig
rejects slicing an rvalue array for the same reason.)

A view is valid only while its backing storage lives. Returning a slice of
a **local** array escapes a dangling view into the callee's dead frame —
this is *not* rejected (sx has no escape analysis, like Zig); the caller
must not outlive the array. Slicing a **by-value array parameter** aliases
the callee's own copy of the argument (parameters are pass-by-value), so a
write through such a slice is not visible to the caller.

**Implicit array→slice coercion** (passing a `[N]T` where a `[]T` is
expected — `fill(arr)` with `fill :: (s: []T)`, spreading `sum(..arr)`, or
binding `s : []T = arr`) follows the SAME aliasing rule as the explicit
`arr[0..]` subslice, so `fill(arr)` and `fill(arr[0..])` behave identically:
an *addressable* array coerces to a zero-copy VIEW over its storage, and a
write through the slice param lands in the caller's array. A
*non-addressable rvalue* array — a call result or an array literal — differs
by context:

- As a call ARGUMENT (`fill(makeArr())`, `sum(..makeArr())`) or as a
  slice-typed BINDING (`s : []T = makeArr()`, `s : []T = .[a, b]`), the
  coercion COPIES the array into fresh storage that lives at least as long
  as the slice (a call-duration temporary for an argument; a function-entry
  slot for a binding). The copy is sound — nothing else aliases it, and it
  is never dangling. This is why the ubiquitous `argv : []string = .[…]`
  form is accepted, unlike the *subslice* of a temporary above: a subslice
  aliases the temp directly (dangling), whereas the coercion materializes a
  persistent copy first.

- In a module or struct-scoped constant's value or a module global's
  initializer, an array literal of compile-time constants written at a
  `[]T` or a `?[]T` — a field, payload or element reached through struct
  and array literals alone, or a slice global's whole initializer — is
  static data the slice views for the life of the program: immutable in a
  constant, and the global's own writable array in a `:` global.

  ```sx
  Ramp :: struct { stops: []i64; }
  GOLD :: Ramp{ stops = .[246, 227, 187] };   // GOLD.stops views immutable data
  ramp : Ramp = Ramp{ stops = .[1, 2, 3] };   // ramp.stops[0] = 9 writes ramp's own array
  ```

A `::` **const** array coerces to a *mutable* `[]T` as a view exactly like
the explicit `constArr[0..]` subslice; a write through such a slice, or
through a constant's slice of an array literal, is not diagnosed (there is
no `[]const T` slice type). The direct `constArr[i] = …` write IS rejected.

Slice ranges take the same bound markers as for-header ranges — `=`
inclusive / `<` exclusive on either side of `..`, defaulting to
start-inclusive, end-exclusive:
```sx
arr[1..=3]    // elements 1, 2, 3
arr[0<..<4]   // elements 1, 2, 3
arr[..=2]     // elements 0, 1, 2 (prefix form takes markers too)
arr[2<..]     // elements 3 .. len-1
```
An explicit end marker (`..=` / `..<`) requires an end expression. Bounds
are arbitrary expressions (`arr[x-1..=x+1]`).

### Pointer Types

| Syntax | Meaning | `.len` | `[i]` |
|--------|---------|--------|-------|
| `*T` | pointer to one T | no | no |
| `[*]T` | many-pointer (buffer) | no | yes |
| `[*:X]T` | many-pointer whose buffer ends with `X` | no | yes |
| `*[N]T` | pointer to array of N T | yes | yes |
| `*[]T` | pointer to slice | yes | yes |

**Address-of**: `*x` returns a pointer to the variable. One glyph, three
positions: prefix `*` TAKES a pointer, postfix `.*` FOLLOWS one, and in a
type position `*T` is the pointer type. In the value grammar a prefix `*`
resolves by the KIND of its operand: a value operand is address-of; an
operand that denotes a type yields the pointer TYPE as a Type value
(`@sizeOf(*T)`, generic `Type` arguments, `**T` nested inside-out). A
local or global VALUE shadowing a type name stays a value — taking an
address never silently becomes a type. Infix `*` (multiplication) is
untouched: after an operand `*` is binary, at expression head it is
address-of (`a * *b` multiplies `a` by the address of `b`).
```sx
v := Vec2{1.0, 2.0 };
ptr := *v;             // *Vec2
```

The operand of address-of is a place: a variable, a field, an element, a
dereference, or a force-unwrapped optional place (§Force Unwrap). A value
that names no storage, such as a call's result, has no address: taking it
is a compile error, and binding the value to a variable first gives it one.

The name of a function names code, not storage. `*next` is the function
value itself, of the function type `F`, and a call through it calls the
function. A variable or a field that holds a function is storage: `*fp` is
a `*F`, the address of the slot. A call through a `*F` reads the function
that the slot holds when the call runs, and calls it with the signature, the
convention and the context of `F`. `p.*` reads that function as a value. A
function value is not a pointer, so `.*` of it is a compile error.
```sx
next :: (n: i32) -> i32 { n + 1 }
g := *next;            // (i32) -> i32, the function
fp : (i32) -> i32 = next;
p := *fp;              // *(i32) -> i32, the slot
p(1);                  // 2: calls the function fp holds now
g.*;                   // error: a function value is not a pointer
```

An indexed-element address `*buf[i]` has type `[*]T`. Addressing the
whole array retains `*[N]T`; addressing a single object retains `*T`.

**Dereference**: `p.*` loads the value through the pointer.
```sx
copy := ptr.*;          // Vec2
```

**Auto-deref**: `p.field` is sugar for `p.*.field`.
```sx
setX :: (p: *Vec2, val: f32) {
    p.x = val;          // auto-deref: p.*.x = val
}
setX(*v, 99.0);
```

**Null**: Pointer types are nullable by default — permanently; this is part
of the pointer contract, not a transitional state. `null` is the null pointer
literal and any `*T` may hold it. The compiler does not police it: like
writes, null-ness is unchecked — dereferencing a null pointer is a runtime
crash, never a compile error. Nullability **checking is opt-in** via the
optional spelling `?*T`: same bare-pointer representation (see Optional
Types), but use-sites must prove presence (`?!`, `??`, `if v := p`,
flow-sensitive narrowing) before touching the payload. Pick `*T` when null is
a normal, locally handled sentinel; pick `?*T` when the type should force
every consumer to handle absence.
```sx
np : *Vec2 = null;     // fine — nullable, unchecked
op : ?*Vec2 = null;    // same layout; deref demands proof of presence
```

**Many-pointer**: `[*]T` supports indexing for buffers of unknown size. An
index is the only way to step a pointer — `+` / `-` have no pointer form, and
`.*` does not apply: `mp[0]` reads or writes the first element.
`mp[lo..hi]` views `hi - lo` elements as a slice; a `[*:X]T` also slices
open-ended (§Subslicing). A many-pointer has no length, so an index and a
subslice of it have no check.
```sx
arr : [5]i32 = .[10, 20, 30, 40, 50];
mp : [*]i32 = *arr[0];
val := mp[2];             // 30
```

**Implicit conversions**:
- `[*]T` → `*T` (the first element)
- `*[N]T` → `[*]T` (pointer to array → many-pointer)
- `[N]T` → `[*]T` at call sites (array decays to many-pointer)
- `[]T` → `[*]T` (slice decays to many-pointer, extracts `.ptr`)
- `T` → `*T` at call sites (implicit address-of)
- `*T` / `[*]T` → `*void`
- a function value → `*void`
- `*void` → `*T` or unterminated `[*]T`
- `[*:X]T` → `[*]T` (drop the terminator guarantee)
- An ObjC or JNI class pointer → a pointer to a class, interface, or protocol
  its `extends =` and `implements =` declarations reach

`*T` → `[*]T` requires `as [*]T`. Recovering a C-convention function
from `*void` requires `as (Args) -> Result @abi(.c)` (or `@abi(.win64)`). Other code-pointer
reads and ObjC downcasts use `@reinterpret`. No conversion adds a
terminator guarantee.

**Unchecked writes (the pointer contract)**: pointers carry no
read-only qualifier — there is no `const` pointer type in sx (`const` is
not a keyword). Taking the address of constant storage yields a plain
pointer: `*K` on an array constant `K : [4]i64 : .[...]` is `*[4]i64`.
Reads through it are fine; **writes through any pointer are unchecked**,
and writing into constant storage through a pointer is undefined behavior
(the storage is marked constant in the emitted binary). The compile-time
guard on constants protects their *name* — every assignment whose target
chain is rooted at a constant is rejected (see
[Constant-Write Rejection](#constant-write-rejection)); a dereference in
the chain leaves the checked zone.

**Fat pointer layout**: `string`, `[]T` and `[:X]T` are `{ptr, i64}` structs. The raw pointer is always the first field at offset 0.

### C strings and terminated bytes

`[:0]u8` is the `{ptr, i64}` slice whose bytes end in a terminator. `.len`
counts the bytes before it, indexing, iteration and content `==` are the
slice's own (§Slice Types, §Array Types), and `?[:0]u8` is the slice's 16
bytes, as every optional slice is (§Optional Types). A fixed buffer is
`[N:0]u8` (§Array Types).

C's `char *` is `[*:0]u8`: ONE pointer to a null-terminated u8 buffer,
carrying no length (`p[0..]` walks to the terminator, O(n)) and
crossing `extern` boundaries verbatim in BOTH directions. `?[*:0]u8` is
the nullable case and lowers to the same bare pointer (null = absent) —
the type for `getenv`-style returns and optional `char *` parameters.
`*[*:0]u8` is C's `char**`.

Conversion discipline:

- The terminator is the TYPE's, so a terminated value reaches `[:0]u8`
  and `[*:0]u8` on its own — a string literal, and a `::` constant bound
  to one, takes either shape.
- A value whose type carries no terminator does NOT coerce to either,
  whatever its bytes hold — a `string` window, a plain `[N]T`, a `[*]T`.
  `mem.cloneZ(a, s)` makes an owned `[:0]T` copy, which `mem.free(a, z)`
  releases. Library APIs take `string` and terminate at their own C calls:
  `z := mem.cloneZ(context.allocator, s); defer mem.free(context.allocator, z);`.
- Dropping the guarantee is implicit: `[:0]u8` → `string` is the
  `[:X]T` → `[]T` arm, so `string` methods take a `[:0]u8` receiver.
- `[*:0]u8` does not coerce to `[:0]u8` implicitly — the length is an
  O(n) strlen the code must ask for. `p[0..]` is the zero-copy
  view (shares C's buffer); a copy must be made for it to outlive C's
  buffer.

### Optional Types

Optional types represent values that may or may not be present.

#### Type Syntax
```sx
x: ?i32 = 42;        // optional i32, has value
y: ?i32 = null;      // optional i32, no value
```

Any type `T` can be made optional: `?i32`, `?string`, `?Point`, `?*T`, `?[]T`.

#### LLVM Representation
An optional takes one of five shapes:
- `{ T, i1 }` — payload plus a presence flag, for a `T` with no spare null state (`?i32`, `?Point`).
- One pointer word, null when absent (`?*T`, `?[*:X]T`, `?((i64) -> i64)`).
- The child's own bytes, whose LEADING pointer word is null when absent (`?Closure`, `?I`).
- The slice's own bytes (`?[]T`, `?string`, `?[:X]T`, `?@Slice(T, Len)`). Absent is a null pointer with a length whose high bit alone is set, and presence tests the pointer and that bit. No slice holds that state, as a slice with no storage has length 0. So an empty slice with a null pointer is present, and zeroed storage reads as a present empty slice. `@sizeOf(?[]T)` is `@sizeOf([]T)`, so an optional slice costs nothing beside the slice.
- The storage word of an integer narrower than that word, signed or unsigned (`?u63` / `?@int(63, .unsigned)`, `?@int(7, .signed)`). A present word holds the payload's own bits with every spare bit clear, null is the word with its high bit alone set, and presence tests that bit alone. `@sizeOf(?@int(63, .signed))` is 8 and `@sizeOf(?u7)` is 1.

#### Implicit Wrapping
A value of type `T` converts implicitly to a present `?T`, even when `T` is
itself optional. A bare `null` makes the destination absent.

```sx
item: ?i64 = null;
entry: ?(?i64) = item;   // present, with a null payload
miss: ?(?i64) = null;    // absent
```

This rule takes precedence when the source type matches the destination's
payload type exactly. Other conversions between optionals preserve absence
and convert only a present payload. For example, widening a null `?i32` to
`?i64` gives null.

An arithmetic, bitwise or shift operator computes a `T` that a `?T`
destination wraps, so the destination types the operator's operands as `T`:
`p : ?Perms = .read | .write;` combines two `Perms` variants.

The reverse is **not** implicit: a `?T` never silently unwraps to its payload
`T` in a value position (call argument, field initializer, `return`, assignment).
Such a use is a compile error — extract the payload explicitly with `?!` / `??` /
a binding (`if v := opt`) / a `case` match, or rely on flow-sensitive narrowing
after a `!= null` guard (below). Unwrapping a null optional implicitly would
yield its zero payload with no diagnostic, so the conversion is rejected rather
than allowed.

#### Value Equality

`==` / `!=` are defined on optionals whenever the payload type has
value-equality. Equality extracts nothing — null is a legitimate
comparison value — so this is not an exception to the no-implicit-unwrap rule,
and arithmetic / ordering on un-narrowed optionals stay rejected.

- `?T == ?T`: equal iff both are null, or both are present with `==`-equal
  payloads. The payload compares by its own type's rule (a float payload uses
  the IEEE ordered compare — a present NaN is not equal to itself; a string
  payload compares by content; a struct payload recurses field-wise). A null
  payload is never read.
- `?T == T` (either order): false when the optional is null, otherwise the
  payload compare. A literal on the concrete side types at the payload
  (`optWidth == 40.0` against a `?f32`).
- `?T == null` keeps its meaning as the presence test (subsumed by the
  general rule).
- Two distinct optional types (`?f32` vs `?f64`) do not compare, and a payload
  without value-equality (a `union`) keeps the usual rejection.

```sx
a : ?f32 = 1.5;
b : ?f32 = null;
a == b        // false — present vs null
b == null     // true
a == 1.5      // true — mixed compare, no unwrap spelling needed
```

#### Force Unwrap (`?!`)
Extracts the payload, traps at runtime if null. The operand is an optional: a
failable gives its value with `!!` ([§12 Error Handling](#12-error-handling)).
```sx
x: ?i32 = 42;
val := x?!;            // val : i32 = 42
```
On a binding that flow-sensitive narrowing proves present, `?!` is a compile
error naming the binding: there the bare name is the payload, and its only
spelling.
```sx
if x == null { return; }
print("{}\n", x?!);    // error: 'x' is already proven present here
```
As the whole initializer of a declaration without a type annotation
(`y := x?!`), it is a warning instead.

When `x` is a place, `x?!` is a place too: the payload inside `x`'s own
storage, reached past the same trap, so writing it or through its address
changes `x`.
```sx
conn: ?Conn = Conn{};
c := *conn?!;          // *Conn into conn's payload
```

#### Default (`??`)
Returns the payload if present, otherwise evaluates the right-hand side:
```sx
x: ?i32 = 42;
y: ?i32 = null;
a := x ?? 0;           // 42
b := y ?? 99;          // 99
```
A default may diverge (`y ?? { return; }`, `y ?? @panic("no y")`,
`y ?? unreachable`); the result is then the payload. The left operand is an
optional: a failable takes its default with `catch`
([§12 Error Handling](#12-error-handling)).

`??` binds tighter than the arithmetic, bitwise, comparison and logical
operators, and looser than `as`, `as?`, `catch` and the unary `try`. A
computed default goes in parentheses:
```sx
c := x ?? 1 + 2;       // (x ?? 1) + 2 = 44
d := y ?? (b + 1);     // a computed default: 100
```

#### Safe Unwrap (`if val := expr`)
Binds the payload to a variable if present:
```sx
x: ?i32 = 42;
if val := x {
    print("{}\n", val);     // val : i32 = 42
} else {
    print("none\n");
}
```
`val` is in scope in the then-branch alone; the else-branch and the code after
the `if` see what the name means outside it.

#### While-Optional Binding
```sx
while val := getNext() {
    // val is the unwrapped value
}
```
`val` is in scope in the loop body alone.

#### Pattern Matching
Optionals support `.some` and `.none` virtual enum variants:
```sx
result := match opt {
    case .some: |val| { val * 2; }
    case .none: { 0; }
};
```
An arm that names anything else is an error.

#### Optional Chaining (`?.`)
Short-circuits field access on optionals:
```sx
x: ?Point = Point{x = 1, y = 2 };
y: ?Point = null;
a := x?.x ?? 0;       // 1
b := y?.x ?? 0;       // 0
```

If the field has an optional type, `x?.field` keeps that type. Otherwise
the result has type `?FieldType`. For a field `age: ?i64`, `user?.age`
gives a null `?i64` if either the user or the age is absent.

#### Flow-Sensitive Narrowing
The compiler narrows `?T` to `T` in control flow branches:
```sx
x: ?i32 = 42;
if x != null {
    print("{}\n", x);       // x is i32 here (narrowed)
}
if x == null { return; }
print("{}\n", x);           // x is i32 here (guard narrowing)
```

Compound conditions:
```sx
if a != null and b != null {
    // both a and b are narrowed to their inner types
}
if a == null or b == null { return; }
// both a and b are narrowed after the guard
```

The right operand of `and` sees what its left operand proves when true, and
the right operand of `or` what its left operand proves when false. With
`c: ?Cell` and `got: ?[]T`:
```sx
c != null and c.n > 0
got == null or got.len != want.len
```

A narrowed binding reads as its payload: a declaration without a type
annotation that copies it (`y := x`) takes the payload type, and `?!` on it is
refused (§Force Unwrap). A field of its payload is a place in the binding's own
storage, so `c.n = 7` writes `c`.

Reassignment kills narrowing.

Taking a binding's address lets a write through that address clear it: from
then on, every call and every store to anything but a bare name kills its
narrowing, and a fresh guard narrows it again. A field's address (`*c.n`) is
not the binding's address and leaves its narrowing alone. Neither is the
payload's address (`*c?!`), unless the payload is the pointer word that marks
the optional null (`?*T`, `?[]T`): storing a null payload through it clears
the binding.

No proof of the forming frame narrows a binding in a build block's body, so a
call the body makes that passes one of the frame's bindings by name, as an
argument or as a method's receiver, counts as taking that binding's address.

A loop holds no proof from before it, in the loop or after it, of a binding it
reassigns anywhere in its condition or body, or of one whose address is taken
before the loop or within it. Within a loop, a call whose callee is, or is
reached through, a name the loop declares counts as taking the address of each
binding it passes by name.

A guard proves the *binding* it names, so a declaration shadowing a narrowed
name starts with no proof of presence.

A proof made inside one argument of a call does not reach the call's other
arguments, whose evaluation order is unspecified (§Function Call). With
`x: ?Cell`:
```sx
pick(x.value, { if x == null { return -1; } Cell{ value = 1 } });  // error at `x.value`: `x` may be null
```

#### Struct Field Defaults
Optional fields in structs default to `null`:
```sx
Node :: struct { value: i32; next: ?i32; }
n := Node{value = 10 };    // n.next is null
```

#### Printing
`print("{}", opt)` prints the payload value if present, or `"null"`.

#### Comptime
Optionals work in `@run` blocks — `??`, `?!`, `if val :=`, null checks all supported.

### C Interop

C linkage is expressed with the attributes `@extern(…)` (import) and
`@export(…)` (define + expose). `@extern` declares a symbol defined elsewhere — a
C function or data global resolved at link time; `@export` is its dual —
**define** a symbol in sx and expose it under the C ABI so C (or asm, or another
language) can call it. Both imply `@abi(.c)`, carry external linkage, and
suppress the implicit sx context parameter. A function's attributes follow its
return type in any order, each at most once: `@abi(…)`, `@align(N)`,
`@section("…")`, `@extern(…)` or `@export(…)`, `@intrinsic(…)`,
`@cpu.require(…)` and `@cpu.enable(…)`. An attribute keeps its parentheses
with no argument (`@extern()`, `@export()`). `abi`, `extern` and `export` are
ordinary names.

```sx
// Declare a named library constant
libc :: @library "c";
sdl  :: @library "SDL3";

// Functions — `@extern` imports, `@export` defines + exposes
socket    :: (domain: i32, type: i32, protocol: i32) -> i32 @extern(libc);
SDL_Init  :: (flags: u32) -> bool @extern(sdl);
abs       :: (x: i32) -> i32 @extern();          // no LIB: resolves from a framework / auto-linked lib
writeFd   :: (fd: i32, buf: [*]u8, n: u64) -> i64 @extern(libc, "write");  // (LIB, "csym") rename
sx_square :: (x: i32) -> i32 @export() { x * x }   // define; C can call `sx_square`
tripleC   :: (x: i32) -> i32 @export("triple_c") { x * 3 }  // export under a C name

// Data globals — `@extern` imports an external global, `@export` defines one
__stdinp  : *void @extern();
sx_ticks  : u64 @export() = 0;                    // C reads and writes `sx_ticks`
SX_ABI    : u32 @export("sx_abi_version") : 3;    // immutable storage under `sx_abi_version`

// Aggregates (Obj-C / JNI runtime classes) — after the directive
NSObject  :: @ObjcClass("NSObject") @extern() { alloc :: () -> *NSObject; }  // reference
SxFoo     :: @ObjcClass("SxFoo")    @export() { counter: i32; bump :: (self: *Self) { … } }  // define
```

- `@library "name"` must be assigned to a named constant. The library is passed
  to the linker (`-lname` on Unix, `name.lib` on Windows).
- `@framework "Name"` passes `-framework Name` to the linker of an Apple target.
  On a macOS host, `sx run` loads each framework that the program declares
  before `main` starts, so the Objective-C runtime finds the classes of a
  framework that no C symbol of the program names. A framework that the host
  does not have (UIKit on macOS) is skipped.
- `@extern(lib_ref)` declares a function (or `<name> : <type> @extern(lib_ref);`
  a data global) as an external C symbol. The library reference is optional: when present
  it is passed to the linker (`-lname` on Unix); when omitted, the symbol must
  resolve at link time from a framework or an already-linked / auto-detected
  library. The `@library` declaration + build-flag linking mechanism is a separate
  axis — `@extern` *references* a library, it does not declare one. `lib_ref` is
  the constant's name or a dotted path through the scopes that declare it:
  `@extern(c.libc)` names the `libc` declared in `c :: scope { … }`.
- `@extern(lib_ref, "c_symbol")`, `@extern("c_symbol")` and `@export("c_symbol")`
  rename the binding: the sx name differs from the C symbol. An `@export` names
  no library: it defines its symbol. This avoids name collisions (e.g. POSIX
  `write` vs an sx builtin) and gives an export a stable C-visible name.
- An `@export` global has external linkage under its exact symbol, and the
  binary keeps it whether or not sx code reads it. One declaration exports a
  symbol, and the entry point `main` exports its name: a second global or
  function that exports it is a compile error. LLVM reserves the symbols that
  start with `llvm.`, so an export of one is a compile error. A typed constant
  `NAME : T @export(…) : value;` is immutable storage, and its value is a
  compile-time constant.
- An `@extern` imports no symbol that the program exports, except that an
  `@extern` function with the signature of an `@export` function names that
  function. Any other such pair is a compile error.
- An `@ObjcClass` has the class methods and the instance methods that it or
  an ancestor on its `extends =` chain declares. `Sub.alloc()` sends `alloc`
  to the class `Sub`, and `Self` in the signature of `alloc` is `Sub`. A
  `@JniClass` takes only the instance methods of its ancestors.
- `extends =` names a class of the same runtime, also by a dotted path through a
  module prefix: `extends = ui.AppDelegate`. Any other name is a compile error.
- The runtime name identifies an `@export` class: classes with one sx name in two
  scopes are two classes, and two classes with one runtime name are a compile
  error.
- In a method of an `@export` class, `super.method(args)` calls the method of the
  class that `extends =` names, also where the class overrides it. A class with
  no `extends =` has no `super`, a compile error.
- The Java class of a `@JniClass` that the program defines gives each method with a body
  `@Override`. A method with `@JniMethod(annotation = "pkg.Name")` after its
  return type carries `@pkg.Name` in its place and is a method of its own:
  `postMessage :: (self: *Self, m: *JString) @JniMethod(annotation = "android.webkit.JavascriptInterface") { … }`.
  A method with `@JniMethod(descriptor = "(…)R")` takes its Java parameter
  and return types from the descriptor, so it overrides a method that takes
  an array: `onBufferReceived :: (self: *Self, b: *JObject) @JniMethod(descriptor = "([B)V") { … }`
  is `void onBufferReceived(byte[] b)`. The descriptor names, for each
  parameter and for the result, the Java type that the sx type passes as: the
  primitive of an sx primitive (`I` for `i32`), an object or an array for a
  pointer, and `V` for a method that gives no result. A descriptor that does
  not is a compile error.

### Alignment and Sections

`@align(N)` and `@section("name")` place storage and code. A typed binding
takes them after its type, in any order with its `@export(…)`, each at most
once, and then `= value`, `: value` or `;`. An inferred binding
(`name := value`) takes no attribute. A function takes them among the
attributes after its return type. An `@extern` binding or function imports
its symbol from another object, so it takes neither.
```sx
page_table : [512]u64 @align(4096) @section(".bss.boot");
boot_info  : BootInfo @section(".data.boot") @export("boot_info") = @run probe();

vectors :: () @abi(.naked) @align(2048) @section(".text.vectors") { … }   // VBAR_EL1 table

copyBlock :: (src: [*]u8) {
  buf : [64]u8 @align(16);
  …
}
```

- `N` is a compile-time integer, a power of two, and at least `@alignOf(T)` of
  the binding's type. Any other `N` is a compile error. The storage, the stack
  slot or the function's code starts at a multiple of `N`.
- `@section` puts a module-scope binding or a function into the named section
  of the object file. An Apple target names a Mach-O section
  `segment,section` (`"__DATA,__boot"`): one `,` between a segment and a
  section of 1 to 16 characters each, neither of which starts or ends with a
  blank. Any other name, a section type after a second `,` included, is a
  compile error.
  A local lives on the stack and takes no section, and a local constant
  `name : T : value` has no storage, so it takes no attribute.
- One section holds one kind of item: code, constant data or mutable data. A
  section that two kinds share is a compile error.
- The binary drops a `@section` item that nothing uses and nothing exports, and
  the compiler gives a warning for it. An `@export` item in a section is kept
  through every pass of the compiler: it enters `@llvm.used`.

### C Interop Type Mapping

| C type | sx type | Notes |
|--------|---------|-------|
| `const char*` (input) | `[*:0]u8` | the pointer, verbatim; a terminated value reaches it |
| `const char*` (return) | `[*:0]u8` | the pointer, verbatim; `p[0..]` to view |
| nullable `const char*` (both directions) | `?[*:0]u8` | null pointer = `null` |
| `char*` (output buffer) | `[*]u8` | raw buffer, no length |
| `int*` (single out) | `*i32` | |
| `unsigned*` (single out) | `*u32` | |
| `float*` (buffer) | `[*]f32` | |
| `void*` (generic) | `*void` | only for truly opaque/generic data |
| `va_list` | `@VaList` | the C-variadic boundary, place-only |

### Vector Types (SIMD)
LLVM SIMD vectors, written `@Vector(N, T)` — `N` lanes of element type `T`. The
compiler forms the type, so the name carries its `@` (§Lexical Structure, The
`@` namespace) and a bare `Vector` is an ordinary identifier.
```sx
a : @Vector(3, f32) = .[1.0, 3.0, 2.0];
v := vec3(1, 3, 2);  // @Vector(3, f32)
```

**Arithmetic**: Element-wise `+`, `-`, `*`, `/` on vectors of same dimensions.
```sx
add := v1 + v2;     // element-wise addition
```

**Scalar broadcast**: Scalar operands are broadcast to match the vector.
```sx
scaled := v * 2.0;  // [2.0, 6.0, 4.0]
```

**Negation**: Unary `-` negates each element.
```sx
neg := -v;           // [-1.0, -3.0, -2.0]
```

**Comparison**: `==`, `!=`, `<`, `<=`, `>` and `>=` on two vectors of one type compare lane by lane. The value is a `@Vector(N, bool)` with one bool for each lane, never one `bool`. A scalar operand converts to the lane type and is broadcast, as in arithmetic. A chain (`lo <= v <= hi`) ands its comparisons lane by lane. Unsigned lanes compare unsigned, float lanes compare as floats. The comparison lowers to one `icmp` or `fcmp` on the LLVM vector. A `@Vector(N, bool)` holds one byte for each lane in memory, 0 or 1, as a `bool` does, and `&`, `|`, `^` and `~` on it work lane by lane. `simd.mask` (`modules/std/simd.sx`) turns it into an integer with one bit for each lane (§Vectors, builtins).
```sx
bytes : @Vector(4, u8) = .[0x41, 0xc3, 0x3a, 0xa9];
high := bytes >= 0x80;   // [false, true, false, true]
simd.mask(high)          // 0b1010, an @int(4, .unsigned)
```

**Element access**: `.x`, `.y`, `.z`, `.w` (aliases `.r`, `.g`, `.b`, `.a`) extract single components. A string of those letters is a shuffle: one letter is a scalar; two or more letters on a `@Vector` yield `@Vector(N, T)` in letter order. Position letters (`xyzw`) and colour letters (`rgba`) are two sets — a name uses one set (`v.xy`, `v.rgba`; not `v.xr`). Letters may repeat on a read (`v.xx`). A letter past the receiver's length is a compile error.
```sx
v.x     // first element
v.z     // third element
v.xy    // @Vector(2, T) { v.x, v.y }
v.yx    // @Vector(2, T) { v.y, v.x }
```

The same shuffle names work on `[N]T` and `[]T`. One letter is the element; two or more yield `[N]T` in letter order. Letters name the first four elements (`x`/`r` is `[0]`, `w`/`a` is `[3]`). A slice shuffle does not check length at compile time: its highest letter is an index of the slice, with the check of one (§Slice Types).

**Element assignment**: the same names are assignable l-values. A one-letter write stores a scalar. A multi-letter write stores a `@Vector(N, T)` or `[N]T` of matching shape; each letter on the left must be unique (`v.xy = u` is fine, `v.xx = u` is not). Compound assignment applies per element. Address-of is only a one-letter shuffle (`*v.x`); `*v.xy` is an error.
```sx
v.x = 1.0;    // write the first lane
v.y += 2.0;   // compound assignment to a lane
v.xy = .[3.0, 4.0];
```

**Index access**: `v[i]` extracts by index. `i` is in `0..N`, with the check of a slice index (§Slice Types).
```sx
v[0]    // first element
```

**Vector math**: `modules/std/math.sx` intrinsics (`math.sqrt`, `math.abs`, `math.floor`, `math.ceil`, `math.trunc`, `math.round`, `math.fma`, `math.sin`, `math.cos`, `math.exp`, `math.log`, `math.pow`, …) also operate lane-wise on `@Vector(N, f32)` and `@Vector(N, f64)` via LLVM vector intrinsics.
```sx
@import "modules/std/math.sx";
s := math.sqrt(9.0);     // 3.0
```

### Function Types
Expressed as `(param_types) -> return_type`.
A function with no return type annotation returns what its body's `return`
values hand back — nothing (`void`), one value, or the positional product of
several — typed under its own parameters, never under its caller's names. An
arrow body's value is its return. The values meet at one type as an `if`'s
results do ([§If Expression](#if-expression)); a value no type can be given to
(a lone `null`) is refused: annotate the return type. A callable handed back
keeps its own type: a lambda literal that writes its env is that env's unique
type ([§Unique Lambda Types](#unique-lambda-types)), another literal its
`Closure`, a function named as a value its signature. A return binder no call
binds is answered the same way: a `-> $R` with no function-type head is the
type of the value the body hands back — with no `return` value, its tail — and
`void` when it hands back none; a binder nested in the return type, `-> ?$R`,
is what matching the return type against that value binds it to; a
`-> $F/(…) -> R` takes each value typed under the bound's signature.
```sx
// type is (i32) -> i32
compute :: (x: i32) -> i32 { x * x; }

// type is () -> void
main :: () { }
```

The convention is part of the type. An `@abi(.c)`, `@extern` or `@export` or
`@abi(.naked)` function takes its arguments by the C convention with no implicit
sx context, so its type states `@abi(.c)`. An `@abi(.win64)` function takes its
arguments by the Microsoft x64 convention on every x86-64 target, with no
implicit sx context, so its type states `@abi(.win64)`. This is how a System V
kernel (`x86_64-none`) calls a UEFI Runtime Service. On a target that is not
x86-64, `@abi(.win64)` is a compile error, and a C-variadic `...` tail and a
struct layout refuse it. The body of an `@abi(.c)`, `@abi(.win64)` or `@export`
function runs under `kDefaultContext`. The body of an `@abi(.naked)` function is
its assembly alone: it has no frame and no context. An `@extern` takes a slice parameter
or result as one C pointer, but a call through a function pointer passes the
whole slice. Such an extern thus has no function-pointer value: call it by its
name, or from a lambda.

Under the Microsoft x64 convention (`@abi(.win64)`, and the C convention of a
Windows or UEFI target), an aggregate of 1, 2, 4 or 8 bytes crosses as the
integer of its size. An aggregate of any other size crosses as a pointer to a
copy that the caller owns, and a result of such a size returns through a
pointer that the caller passes.

```sx
Guid :: struct { data1: u32; data2: u16; data3: u16; data4: [8]u8; }
Lookup :: (guid: Guid) -> *void @abi(.win64);   // `guid` crosses as a pointer
```

### Type Aliases
A name bound to an existing type.
```sx
SOME_TYPE :: f64;
```

A generic struct HEAD can be aliased too — the alias binds to the same
template, so instantiation, methods, annotations, and alias chains resolve
through it:

```sx
Box :: struct ($T: Type) { item: T; }
BoxAlias :: Box;                          // same template
b := BoxAlias(i64){ item = 3 };
b2 : BoxAlias(string) = .{ item = "x" };  // annotation head too
```

The RHS may be a namespace member (`Box :: r.Box;`) — the alias is an
ordinary OWN declaration of the aliasing file, so it is visible to that
file's direct flat importers like any other declaration (this is how a
facade re-exports another module's generic struct). Each hop of an alias
chain resolves with the visibility of the file that declares THAT hop,
not the use site's. A qualified head whose namespace member is itself an
alias (`ns.BoxAlias(..)`) is unsupported.

### Function Aliases

Functions alias the same way — bare, namespace-member, or a plain struct's
method (`make :: Point.make;`) as RHS, renamed or same-name — and the alias
dispatches exactly like the target. This covers
every fn kind: plain, runtime-generic (`[]$T` / `$T: Type`), and
comptime-pack (`..$args`, e.g. `print` / `format`):

```sx
s :: @import "modules/std.sx";
myPrint  :: s.print;          // comptime-pack fn through a namespace
helper2  :: r.helper;         // renamed plain fn
myPrint("x = {}\n", helper2());
```

(For making an alias *dot-callable*, see `name :: ufcs target;` in the
UFCS section — that is a separate, explicit opt-in.)

### Generic Functions (Monomorphization)
Functions can be parameterized over types using `$T` syntax. The `$` prefix introduces a type parameter; subsequent uses of the name reference it.
```sx
sum :: (a: $T, b: T) -> T {
    return a + b;
}
```
- `$T` in a parameter type **introduces** type parameter `T`
- Bare `T` (without `$`) **references** the introduced type parameter
- A binder introduced in a parameter type is **inferred** at each call site from the actual argument:
  ```sx
  sum(40, 2)       // T = i64
  sum(1.5, 2.5)    // T = f64
  ```
- An argument at a binder is typed with no target: where the call's result goes is not
  the argument's type, so `show(.{ x = 1 })` binds `T` to `struct { x: i64; }`. An
  argument left untyped by a value whose type is its target's (`xx v`, `null`, `---`),
  such as `-(xx v)` or `.{ x = null }`, binds nothing, so the call is refused unless
  another argument binds `T`.
- An untyped argument carries no type of its own: a literal, an unannotated
  `::` constant, arithmetic over them, or a bare `.[…]` of them. The arguments
  that do have a type bind the binder first, whichever order they are written
  in, and the untyped argument fits itself to what they bound. A binder only
  untyped arguments speak for takes their defaults — `i64`, `f64`, `string`.
  ```sx
  x : i32 = 7;
  sum(1, x)        // T = i32
  sum(x, 1)        // T = i32
  sum(1, 2)        // T = i64
  ```
- A function-type bound written as the function's **return** type introduces the binder there:
  `makeAdder :: (n: i64) -> $F/(i64) -> i64`. The body fixes F — F is the returned value's
  type, which must satisfy the head. The call supplies no type argument for F.
- Any other binder written only in the **return** type is fixed by the body too, in a plain
  function or a method as in a generic one. A bare `idr :: (v: $T) -> $R` is the type of the
  value the body hands back, and `void` when it hands back none
  ([Function Types](#function-types)). A binder nested in the return type is what matching
  the return type against that value binds it to: `maybe :: () -> ?$R { 0 }` returns
  `?i64`, its `i64` wrapping, and `-> (i64, $R)` over `return 1, "s"` binds R to `string`.
  A return takes no address of its value, so `-> *$R` matches only a pointer.
  Each binder must satisfy its bounds. A nested binder no value binds — the body hands
  back none, or one the return type cannot match — is refused at the return type, and so
  is any return binder on an `@extern`, which has no body.
- A binder the return writes names a type in the body once the return is
  answered: `twice :: (x: i64) -> $R { print("{}", @typeName(R)); return x * 2; }`
  prints `i64`. The body may also read it to type a value it hands back, when another
  value it hands back types `R` without reading it: in
  `pick :: (n: i64) -> $R { if n > 5 { return n; } x : R = n + 1; return x; }`,
  `return n` makes `R` `i64`, and `x` is checked against it. When each value the body
  hands back reads `R` for its type, as in `x : R = n; return x;`, no value types `R`,
  and the function is an error.
- Each distinct set of concrete types produces a **separate specialized
  function** (monomorphization). A recursive call can reuse an existing
  specialization, even while the compiler checks its body.
  The compiler permits up to 1024 nested recursive specializations per
  declaration: each new specialization counts toward its declaration's
  depth on the active chain. Unrelated nested recursions do not share a
  limit, while unbounded direct or mutual recursion reaches it as each
  cycle enters the same declaration again. A call such as `loop(*x)` that
  adds another pointer at each step eventually exceeds it.
- Multiple type parameters are supported: `(a: $T, b: $U) -> T`
- A type parameter declared as a parameter, `$T: Type`, takes the type argument written at
  its position. It may carry a default, `$T: Type = D`. A call whose argument at that
  position is not a type leaves the type argument out: its arguments fill the parameters
  after it, and `T` binds to `D`, read where the function is declared, unless the arguments
  bind it.
  ```sx
  parse :: ($T: Type = Value, src: string, opt: Options = .{}) -> (T, !ParseError) { … }
  parse(src)            // T = Value
  parse(Config, src)    // T = Config
  ```
- A binder written under `*` takes a `[*]U` argument as the `*U` it converts to: `p: *$T`
  given `*xs[i]` binds `T` to the element type.

#### A generic function as a value

A generic function named as a value, `f := id`, is its declaration and the
environment it is declared in, at compile time. Its type is a type of its own,
and it takes no storage. A declaration at module level has one such type in
every scope and module that names it. A local `:=` binding, an alias
(`same :: id;`), a comptime argument (`pass(id)` with
`pass :: ($f) -> $R { return f; }`), a returned value and a forwarded one keep
the declaration, and each call through them specializes it at the call's own
types:

```sx
id    :: (x: $T) -> T { x }
pass  :: ($f) -> $R { return f; }
apply :: ($f, x: $T) -> $R { return f(x); }

f := id;
g := pass(f);
print("{} {} {}\n", f(42), g("hi"), apply(g, true));   // 42 hi true
```

A generic function declared in a function body has one such type for each
specialization of that body. Its calls read the types and comptime values of
that specialization, also after the body returns it:

```sx
nameOf :: (x: $S) -> $F {
    name :: (v: $T) -> string { @typeName(S) }
    return name;
}

print("{} {}\n", apply(nameOf(1), 0), apply(nameOf(true), 0));   // i64 bool
```

A use that needs a runtime value of one is an error, at the value: a slot of
another type, `any`, a pack argument, an array element, an address (`*f`), or
a runtime choice between two of them (`if c then id else twice`).
A function that is not generic keeps its function-pointer value.

#### Generic bounds

A binder carries zero or more **bounds**, each introduced by `/`:

```
Bound        := '/' BoundHead [ '(' TypeExpr { ',' TypeExpr } ')' ]
BoundHead    := identifier | at_identifier | QualifiedHead | FnType
QualifiedHead:= identifier { '.' identifier }
FnType       := '(' [ TypeExpr { ',' TypeExpr } ] ')' '->' TypeExpr
```

```sx
largest   :: (xs: []$T/Ord) -> T { … }                  // one bound
areEqual  :: (a: $T/Eq/Hashable, b: T) -> bool { … }    // several
lift      :: ($T: Type/Ord, x: T) -> T { … }            // explicit form
apply     :: (f: $F/(i64) -> i64, x: i64) -> i64 { f(x) }   // function-type head
```

A head names what is required of the binder: a declared **constraint**, a
declared **interface**, an **open set** — where the requirement is MEMBERSHIP
rather than conformance (see Open Sets) — an enclosing type parameter, a
compiler-owned `@` contract (`@Init`, `@BuildBlock`), or a **function type**,
which asks that the binder be CALLABLE at that signature. A parameterized head
takes its type arguments in the bound — `$B/@BuildBlock(View)`,
`$I/@Init(Button)`. An argument is an ordinary type expression, so it may
introduce a binder of its own, with its own bounds: `$I/@Init($V/Drawable)`.

`is` is not bound-head grammar: a bound is written with `/`.

**Alternatives.** A bound may list alternatives with `|`:
`$F/void | $R | () -> R | (R, !$E)`. An alternative is a type, a shape that
captures binders, or a bare binder, and the binder satisfies the bound when its
type matches one of them. The alternatives constrain one specialization: a
concrete alternative is tried before a structural capture, and a capture before
a bare binder; alternatives of one rank are tried in written order. A name
introduced in any alternative may be written bare in another (`R` in
`() -> R`), and the selected alternative binds each name it holds from its
place in the binder's type: `() -> R` binds `R` to the result of a callable. A
name written twice binds one type, and a failed alternative binds nothing. A
type that matches no alternative is an error at the bound. A name that only an
alternative which was not selected binds names no type, and a use of it on the
path the body lowers is an error. In a parameter (`x: $T/i64 | []$E`) no
argument binds `E`: the selected alternative does. A match on a binder of the
function's own return selects its arm at compile time:

```sx
shape :: (x: $T) -> $F/void | $R | () -> R | (R, !$E) {
    s := match F {
        case void: "void";
        case R: @typeName(R);
        case () -> R: @typeName(R);
        else: @typeName(E);
    };
    return x;
}
shape(42);     // F = i64: `$R` binds R = i64, and `case R:` is selected
shape(seven);  // F = () -> i64: `() -> R` binds R = i64
```

Such a match that gives a value (an initializer, a returned value, an
argument) has an arm for each alternative, also where the call selects another
alternative. An arm covers an alternative when it selects each type of that
alternative: `case R:` covers `$R` but not `void`, which binds no `R`, and the
exact `case (bool, !Oops):` covers only that type, not `(R, !$E)`. An
alternative that no arm covers is a compile error at the subject,
`non-exhaustive match on 'F'`, which names each missing alternative. A
statement match has no such error: where no arm matches, it does nothing.

`|` after a bound opens an alternative except in a closure literal's
parameter list, where it closes the list.

**A function-type head is `/` plus a function type.** The `->` belongs to the
head, so `$F/(i64)` is an error naming `$F/(i64) -> void`, and no extra
parentheses wrap it. The return is an ordinary type expression, so a failable
callable is `$F/(i64) -> (i64, !)`. A function-type head takes no argument list
of its own; a later `/` opens the binder's next bound (`$F/(i64) -> i64/Ord`).
`$` **introduces** inside the head and a bare name **refers**, exactly as in a
parameter list — `$F/(..$A) -> $R` introduces the pack `A` and the return `R`,
and `Closure(..A) -> R` elsewhere in the same signature names them.

Four kinds of type satisfy it: a `|…|` literal's own [unique type](#closures), a
function pointer of that signature, a `Closure` of that signature, and a nominal
type carrying a matching `impl`.

```sx
Accumulator :: struct { total: i64; }

impl (i64) -> i64 for Accumulator {
    call :: (self: *Accumulator, x: i64) -> i64 { self.total += x; self.total }
}

acc := Accumulator{ total = 0 };
acc(5);                      // ≡ call(*acc, 5)
p := *acc;
p(5);                        // a *Accumulator calls the same way
```

`call` is the impl's one required method, and the call is global: any expression
whose type is `Accumulator` or `*Accumulator` is callable. Coherence keys on the
pair `(function type, conformer)`, and a nominal carries **at most one**
function-type impl — a second `impl (…) -> … for Accumulator`, at any signature,
is an error at the impls. Conformers are nominal — a struct, a union,
or an enum. `impl (i64) -> i64 for i64`, an interface head
(`impl (i64) -> i64 for Show`), and an unconstrained blanket
(`impl (i64) -> i64 for $T`) are refused. A callable nominal does not coerce to
a function pointer; it satisfies the bound and nothing else.

A head may be **qualified** by the module that owns it — `$V/compose.View`,
`$T/geometry.Ord` — naming a declaration a module reached by name makes. What
the bound asks is the DECLARATION's question, so a member joins the set it was
declared into however the head that names it is spelled.

Bounds belong to the binder, not to the type built around it, so a type
constructor may wrap a bound binder: `*$S/@BuildSink(P)` is a pointer to some
`S` conforming to `@BuildSink(P)`.

A `/` with no head, and an empty argument list (`$T/Eq()`), are errors.

**A bound constrains.** Each bound is checked per monomorphized instance,
against the concrete type that instance binds — the template itself constrains
nothing, so one call may satisfy a bound and another fail it. A head that names
nothing in scope is an unknown-name error, whichever way it is spelled.

Where the check lands depends on what the head names:

| Head | Satisfied when |
|---|---|
| a declared constraint or interface | the binding implements every method |
| a parameterized one (`Into(i32)`) | a visible `impl Into(i32) for <binding>` exists, or a **blanket** impl covers it |
| the declaration's own type parameter (`$V/P`) | deferred — asked again wherever `P` is bound: as **conformance** when `P` is a constraint or an interface, as **identity** when `P` is a concrete type |
| `@Init(T)`, `@Init(T, !$E)` | the binder holds an initializer the compiler formed for `T`, with its errors in `E` — see [`@Init(T)`](#initt) |
| `@BuildBlock(P)` | the binder holds a build block the compiler formed for `P` — see [`@BuildBlock(P)`](#buildblockp) |
| a function type (`(i64) -> i64`) | the binding is a unique lambda, a function pointer, or a `Closure` of that signature, or a nominal with `impl (i64) -> i64 for <binding>` |

**An interface head asks conformance, and the interface satisfies it.** `$V/View`
binds `View` itself by TypeId identity — the short-circuit that also makes
`View is View` true — so a parameter may be written `v: $T/View` or `v: View`
and both are legal. A bound carrying more than one head (`$T/View/Other`) has no
identity case: only a concrete conformer satisfies it.

**Inference never erases.** A concrete argument binds `T` to that concrete type;
a handle argument of type `I` binds `T = I`. Once `T` is bound, the parameter's
slot is `T` and the coercion rules of §5.2 apply to it.

A cross-interface failure diagnoses **at the bound**:

```sx
draw :: (v: $T/View) { … }
h : Show = widget;
draw(h);
```
```
error: 'Show' does not conform to the bound 'View' — a handle conforms
       through 'impl View for Show', and none is visible here
```

A sibling head bound to a **concrete** type collapses the bound's family to that
one member: `$V/P` with `P = i64` admits `i64` and nothing else. A bound's
type-argument list is validated against the arity of whatever the sibling landed
on, before the binding is considered.

**Blanket impls.** An impl may write the head's type arguments as its own
binders — `impl Series($T) for Buffer($T)` covers every instantiation of
`Buffer` at the matching argument. Such an impl has no concrete argument tuple
to be keyed by, so it is matched at the use site against the request's arguments
and the carrier's own instantiation. The binder is matched by POSITION, not by
name: `impl Series($U) for Buffer($U)` works without knowing what the template
calls its parameter. A carrier may mix binders with CONCRETE arguments, and each
constrains coverage equally — `impl Series($W) for Map2(i64, $W)` covers
`Map2(i64, W)` for any `W` and nothing whose first argument differs.

**One carrier, one impl.** A carrier covered by both a blanket impl and a
concrete impl of the same head at the same arguments is an error at the
overlap — nothing in either declaration says which body applies. Drop one.

An impl that could never be selected is refused where it is written. A binder in
the head's arguments needs a carrier instantiation to bind it from
(`impl P($T) for Plain` has none), and every such binder must appear among the
carrier's arguments to have a position to resolve through. A generic carrier
whose binder the head's arguments never mention (`impl P(i64) for Carrier($T)`)
is refused for a **constraint**, and is ordinary for an **interface** family,
which erases one conformance per instantiated carrier.

### Variadic Functions
Functions can accept a variable number of arguments using `..name: []Type` syntax:
```sx
print :: (fmt: string, ..args: []any) { ... }
pathJoin :: (..parts: []string) -> string { ... }
```
- The leading `..` marks the parameter as variadic; the declared type is the
  slice the body sees (so `..parts: []string` makes `parts` a `[]string` inside).
- The variadic parameter must be the last positional parameter.
- For homogeneous element types (`[]i32`, `[]string`, ...), the call site packs the
  trailing args into a stack-allocated `[N x T]` and passes a slice over it.
- For `[]any`, each trailing arg is boxed into an `any` view (type tag +
  pointer; an lvalue arg is borrowed, an rvalue spills to a call-scoped temp)
  before packing; `args[i]` reads back the view.
- For `[]I` (the element type is an interface, e.g. `..xs: []Show`), each
  trailing arg coerces to a handle per the view-coercion arms (see Constraints
  and Interfaces §5.2; a concrete rvalue is refused — the `[N]I` array does
  not invent referents — and a constraint element type is refused as a
  storable position) and is packed into a runtime `[N]I`.
  `xs[runtimeI].method()` then dispatches through the handle — this is the
  **runtime** counterpart to the comptime heterogeneous pack `..$xs/I`. A
  `..` spread of an existing slice into `[]I` coerces per element the same
  way.
- A `..` spread at the call site unpacks an existing slice/array into the variadic
  tail: `sum(..arr)`.
- The heterogeneous comptime-pack form `..$args: []Type` binds per-position
  comptime types — see "Variadic Heterogeneous Type Packs" below.

### The C-Variadic Tail

A parameter list may end in `...`, C's variadic tail:

```sx
printf :: (fmt: [*:0]u8, ...) -> i32 @extern();
tally  :: (n: i32, ...) -> i64 @abi(.c) { ... }
```

The tail binds no name and no type, so it is a property of the signature rather
than a parameter, and the **fixed count** is the number of entries before it —
zero when the list is just `(...)`. It is legal on an **effective-C signature**
only: a definition carrying `@abi(.c)` or `@export`, an `@extern` declaration, or an
`@abi(.c)` function type. Each states the C shape with no implicit sx context, so
the LLVM type is exactly what a C compiler builds for the same prototype.
`@abi(.naked)` and a `Closure` literal carry no such shape and refuse the tail.

A C prototype imported by `@import c { @include … }` keeps its tail: a
declaration ending in `...` synthesizes an `@extern` ending in `...`, over the
fixed parameters C wrote — none of them where C23 states no named parameter
before the tail.

Every argument at or past the fixed count crosses under the **C default argument
promotions**: `f32` widens to `f64`, and a `bool` or an integer narrower than 32
bits widens to `i32` — every width, not just the builtin ones. `isize` and `usize` are the
target's address width and take the promotions at it. Past the promotions, a
tail argument must be something a C ABI can pass through `va_arg`: a 32- or
64-bit integer, `f64`, the pointer family or its nullable forms, or a function
value carrying the C convention. Anything else — an aggregate, a `string` or
slice (two words), a width C has no variadic slot for — is refused at the call,
naming the argument.

An `@extern` declaration may instead end in `..name: []T`, the **homogeneous
constraint** over the tail: the author asserts every tail argument is a `T`.
Each argument at or past the fixed count takes the ordinary implicit conversion
to `T` — the one any typed parameter of `T` performs, so a string literal reaches
a `[][*:0]u8` tail as its data pointer — and then the promotions above. The
emitted operand carries `T`'s width rather than the argument's written one, and
each crosses its own C variadic slot; nothing is packed into an sx slice.

The tail is part of a symbol's signature. Two declarations of one C symbol share
a registration only when their signatures match, the tail included: a fixed
prototype and a variadic one over the same fixed parameters state different ABIs
and are refused where the second is written.

#### A C-variadic function type

A function TYPE takes the same tail, and `@abi(.c)` is the only spelling that
gives it its C signature — a type carries no linkage slot:

```sx
Callback :: (fixed: i32, ...) -> i64 @abi(.c);
Zero     :: (...) -> i64 @abi(.c);
```

A signature with a body is a definition and a bodyless one is a function-type
alias. `@abi(...)` states a convention rather than a body, so it appears on
both.

The tail joins the type's identity. `(fixed: i32) -> i64 @abi(.c)` and
`(fixed: i32, ...) -> i64 @abi(.c)` are different types, and so are
`() -> i64 @abi(.c)` and `(...) -> i64 @abi(.c)`; a function binds only to the one
that states its own tail. A call through such a value states the fixed arguments
and then as many tail arguments as it likes, each crossing under the promotions
and the admissibility rule above. Every other function type is exact-arity.

#### Reading a tail: the `@VaList` cursor

A definition reads its own tail through a cursor. `@VaList` and the four
operations that walk it are compiler-maintained contracts declared by
`modules/std/core.sx` (§Lexical Structure, The `@` namespace):

```sx
@VaList :: struct { }

@vaStart :: (list: *@VaList);
@vaArg   :: ($T: Type, list: *@VaList) -> T;
@vaCopy  :: (dst: *@VaList, src: *@VaList);
@vaEnd   :: (list: *@VaList);
```

```sx
sum :: (n: i32, ...) -> i64 @abi(.c) {
    ap: @VaList = ---;
    @vaStart(*ap);
    defer @vaEnd(*ap);
    total: i64 = 0;
    for i in 0..n { total += xx @vaArg(i32, *ap); }
    return total;
}
```

`@vaStart` opens a cursor over the arguments past the fixed count; it is legal
only inside a definition whose parameter list ends in `...`. `@vaArg` reads the
next argument and advances, `@vaCopy` forks a second cursor at the first's
position, and `@vaEnd` closes one. Every cursor a `@vaStart` or a `@vaCopy`
opens is closed exactly once.

`@vaArg` asks for the type the promotions LEAVE in the slot, so a type they
widen is refused where it is written: `@vaArg(f64, …)` is how an `f32` argument
reads back, and `@vaArg(i32, …)` how a `u8` or a `bool` does. The tail admissibility rule above applies unchanged.

`@VaList` is **opaque**. Its storage is the target's `va_list` and it has no
value form, so it cannot be constructed, inspected, measured (`@sizeOf` /
`@alignOf` / the reflection builtins), or copied by assignment. A local
declaration and an incoming C parameter are the only things that give a cursor
storage, and `*name` is the only way to reach one.

The cursor is **owned by the function that declares it**: `@vaStart`,
`@vaEnd`, and `@vaCopy`'s destination each take the address of a local. A
`*@VaList` handed to another function is a **borrow** — it reads with `@vaArg`
and leaves the closing to the owner. A cursor cannot escape the frame whose tail
it reads: neither `@VaList` nor `*@VaList` may be returned, stored in a field or
a global, captured by a closure, or passed through a C-variadic tail.

Both rules follow the cursor into whatever carries it. A type whose own bytes
hold a list — `[1]@VaList`, `?@VaList`, a struct or tuple with such a field — is
the list's storage and is refused everywhere the bare spelling is; one that
addresses another frame's — `[]*@VaList`, a struct of borrows — is refused
everywhere the borrow is. A function type is a code address, so a parameter of
its own signature is the callee's storage and carries nothing.

#### Crossing the C boundary: a `va_list` parameter

C's own tail readers take the list as a parameter — `vprintf`, `vsnprintf`,
`sqlite3_vmprintf`. That parameter is written **by value** as `ap: @VaList`, and
only in an effective-C signature. The rule is independent of a `...` tail —
a signature that takes a list needs none of its own:

```sx
vmprintf :: (fmt: [*:0]u8, ap: @VaList) -> ?[*:0]u8 @extern();

sx_vsum :: (n: i32, ap: @VaList) -> i64 @export() {
    total: i64 = 0;
    for i in 0..n { total += xx @vaArg(i32, *ap); }
    return total;
}
```

An imported `va_list` parameter arrives as this one. The typedef names it, not
what it canonicalizes to — that is a pointer on one target and an array of
records on another, and neither shape is the boundary on its own.

Forwarding a list **inside sx** is `ap: *@VaList`, the same borrow a helper
reads through. Neither spelling stands in for the other: an ordinary non-C
`@VaList` parameter and a C-boundary `*@VaList` parameter are both refused.

The boundary parameter is **place-only**. A call names a live list — `f(fmt, ap)`
from an `ap: @VaList` local or parameter, `f(fmt, ap.*)` from an internal
`ap: *@VaList` — and the place crosses under the target's C ABI with no sx
value copy:

```sx
relay :: (fmt: [*:0]u8, ...) -> i32 @abi(.c) {
    ap: @VaList = ---;
    @vaStart(*ap);
    defer @vaEnd(*ap);
    return c_vformat(fmt, ap);
}

forward :: (fmt: [*:0]u8, ap: *@VaList) -> i32 {
    return c_vformat(fmt, ap.*);
}
```

An incoming list is **borrowed and already open**. The callee never calls
`@vaStart` or `@vaEnd` on it — both belong to the frame that owns the list —
but reads it with `@vaArg` and forks it with `@vaCopy`. A traversal may move
the caller-visible position, as C specifies, so a caller that needs a second
traversal copies first.

### Variadic Heterogeneous Type Packs

A **pack** is a comptime sequence of per-position-typed arguments. Unlike a
slice variadic (`..xs: []T`, one uniform element type, a runtime slice), a pack
binds a *distinct* type to each position and exists only at compile time.

The full family of variadic/pack forms and how they differ:

| Form | Element types | Lives at | `xs[i]` index | `xs[i]` yields | `xs.len` |
|---|---|---|---|---|---|
| `..xs: []T` | one uniform `T` | **runtime** (slice) | runtime or comptime | `T` | runtime |
| `..xs: []any` | mixed, **boxed** to `any` | **runtime** (slice) | runtime or comptime | `any` (match/unwrap to use) | runtime |
| `..xs: []I` *(I an interface)* | mixed, **erased** to the `I` handle | **runtime** (slice) | runtime or comptime | `I` (call interface methods) | runtime |
| `..$xs/P` *(pack)* | per-position **concrete**, each conforms to `P` — a constraint or an interface | **comptime** (no runtime value) | comptime only (literal / `inline for` cursor) | the concrete element, **viewed through `P`** | comptime int |
| `..$args` / `..$xs: []Type` | per-position comptime **types** | **comptime** | comptime only | element value/type (reflection) | comptime int |
| `...` *(the C tail)* | none — the C ABI's variadic slots | **runtime** (the callee's frame) | no index | `@vaArg(T, *ap)` reads the next | no length |

Key axis — **concrete vs erased, comptime vs runtime**:
- `..$xs/P` (pack) keeps each element's *concrete* type but is **comptime-only**:
  `xs[i]` needs a compile-time index (a literal or an `inline for` cursor); a
  runtime index is an error (a pack has no runtime representation). Use it when
  you need per-position types (monomorphization, `xs.T` / `xs.value` projection).
- `..xs: []I` (slice of interface) **erases** each element to a handle but is
  **runtime**: `xs[runtimeI].method()` works in an ordinary loop. Use it when
  you need to iterate the args at runtime and only the interface matters. It is
  the runtime counterpart to the pack.

The heterogeneous pack (`..$xs/P`) is what powers `map :: (mapper: …,
..$sources/ValueListenable) -> …`: it accepts any number of trailing args,
each some `ValueListenable(T)` for a possibly-different `T`.

A pack is **not a runtime value** — it lowers to N typed positional parameters
(zero overhead). The body refers to elements only through the comptime forms
below; using the pack name where a runtime value is required is an error (see
"Pack as value").

**Element access is through the pack head, not the concrete type.** Although the
pack monomorphizes per call shape and each element has a known concrete type,
`xs[i]` is viewed **through the head**: only the head's own methods and the
projections `xs.T` / `xs.value` are accessible. Reaching a concrete member the
head does not declare — e.g. `xs[i].v` where `v` is a field of the concrete
`IntBox` but not declared on `Show` — is an error, exactly as it would be for a
bound generic `$T/Show`. The head is enforced (each trailing arg must conform;
an element already typed as the head interface copies (identity); it does not
require `impl I for I`) and bounds what the body may do, regardless of the
concrete arg types at any particular call site.

#### Pack operations

| Use | Spelling | Meaning |
|---|---|---|
| Length | `xs.len` | comptime int (field-style, not `len(xs)`) |
| Index | `xs[i]` | i-th element; `i` must be comptime |
| Comptime unroll (index) | `inline for i in 0..xs.len { ... }` | unrolled loop; cursor `i` is a comptime constant per iteration; not `#for` |
| Comptime unroll (element) | `inline for x in xs { ... }` | unrolled loop; `x` is the concrete i-th element, viewed through the pack head (≡ `xs[i]`) |
| Comptime unroll (element + index) | `inline for x, i in xs, 0.. { ... }` | multi-iterable parity with the runtime `for`: position 0 drives the count, a trailing open range pairs the cursor |
| Projection | `xs.field` | see "Pack projection" |
| Spread → call args | `..xs` / `..xs.field` | expands to N positional args |
| Spread → aggregate value | `.{..xs}` / `.{..xs.field}` | materializes the pack as an anonymous positional struct |
| Spread → struct type | `struct { ..F(Ts) }` / `struct { ..F(Ts.Arg) }` | splices the pack elements as positional fields |
| Spread → callable sig | `Closure(..Ts) -> R` / `Closure(..Ts.Arg) -> R` | positional params of the callable |

#### Pack projection

`xs.field` projects the same member out of every element, preserving order.
Resolution is **position-driven** (no cross-namespace shadowing):

- In **type** position, `..xs.field` looks `field` up in the pack head's
  **type-arg** namespace. `ValueListenable :: constraint($T: Type) { ... }`
  declares type-arg `T`, so `..xs.T` is the pack of element value-types.
- In **value** position, `xs.field` looks `field` up among the head's
  **methods** and yields a positional product of the projected values
  (e.g. `xs.value` → `.{xs[0].value(), xs[1].value(), ...}`).

A head that declares a type-arg and a method with the **same name** compiles,
but emits a soft warning at the declaration (the human is alerted; resolution
still proceeds by position).

#### Product parallels

The same spread/projection syntax applies to a **positional product** whose
source is a materialized pack rather than the pack itself:

- `..stored` / `..stored.field` spreads the product's fields into call args.
- `stored.field` projects `field` out of every element (when all elements have
  a same-named field), returning a positional product of the projected values.

This lets a pack be materialized once (`stored := .{..xs}`) and later re-spread
(`f(..stored)`) or re-projected (`stored.value`).

#### Pack of zero (N = 0)

`xs.len == 0` is valid: `inline for` over an empty range doesn't execute, spreads
are no-ops, and `.{..xs}` is the empty aggregate. A library built on packs (e.g.
`map`) must handle N=0 — typically by producing a constant result that never
changes.

#### Pack as value

Because a pack has no runtime representation, using the **bare pack name** where
a runtime value is required is a compile error with a context-tailored
suggestion:

- storing/binding it (`x := xs;`, `self.f = xs;`) → materialize it (`.{..xs}`);
- passing it to a runtime call (`f(xs)`) → declare the parameter as a *slice*
  variadic `..xs: []I` (a runtime slice) instead of a pack `..$xs/P`;
- returning it (`return xs;`) → return a materialized `.{..xs}` (and make the
  return a multi-return of those slots, or a `struct { ..P(Ts) }` field);
- iterating it (`for x in xs`, `xs[runtimeI]`) → `inline for x in xs` (or
  `inline for i in 0..xs.len` for the index) for a comptime unroll, or take
  `..xs: []I` for a runtime loop.

The recurring runtime escape hatch is the **slice-of-interface variadic**
`..xs: []I` (see "Variadic Functions"): it is the runtime, erased counterpart to
the comptime pack. A pack indexed/iterated/forwarded at runtime is almost always
better expressed by declaring `xs` as `..xs: []I` in the first place.

#### Storage and conformance

To **store** a pack, put it in one ordinary field whose type is an anonymous
struct of the spread: `sources: struct { ..ValueListenable(Ts) }`, assigned
`self.sources = .{..sources}`. A struct reaches an interface-typed slot through
an explicit impl (conformance is impl-driven, not structural) — e.g.
`impl ValueListenable($R) for Combined($R, ..$Ts) { ... }`.

#### Canonical example

```sx
Combined :: struct($R: Type, ..$Ts: []Type) {
  sources:       struct { ..ValueListenable(Ts) };   // one field; pack-spread product
  mapper:        Closure(..Ts) -> $R;       // pack-spread in callable sig
  value:         $R;
  ownAllocator: Allocator;

  recompute :: (self: *Combined) {
    newVal := self.mapper(..self.sources.value);  // product projection + spread
    if newVal == self.value  return;
    self.value = newVal;
  }
}

map :: (mapper: Closure(..sources.T) -> $R, ..$sources/ValueListenable)
       -> ValueListenable($R) {
  c := mem.create(context.allocator, Combined($R, ..sources.T));
  c.ownAllocator = context.allocator;
  c.mapper        = mapper;
  c.sources       = .{..sources};           // pack-to-tuple materialization
  inline for i in 0..sources.len {          // comptime unroll over the pack
    sources[i].addListener(|_| c.recompute());
  }
  c.value = mapper(..sources.value);        // pack spread + projection in a call
  return xx c;                              // needs impl ValueListenable for Combined
}

isReady : ValueListenable(bool) = map(
  |va, vb, vc| va and vb > 10 and vc == "cool",
  a, b, c);                                 // a,b,c : ValueListenable(bool/i32/string)
```

### Type Inference
- `::` bindings infer type from the right-hand side
- `:=` bindings infer type from the right-hand side
- Explicit annotation overrides inference: `NAME : f64 : 0.9;`
- Integer literals default to `i64`
- Untyped integer expressions — integer literals, unannotated integer
  constants, and every integer operator over them (`+ - * / %`, unary `-`,
  `& | ^ ~`, and `<< >>` with an untyped left operand) — fold exactly at
  compile time, in 128-bit arithmetic. Only the folded value takes a type, and
  it must fit it: its destination's type, through `?` as well, or its typed
  peer's type, and `i64` without either. An explicit cast (`as T`, `xx`)
  converts it, truncating; within a larger operand the cast is no destination,
  so `({ 300 }) as u8` converts the block's `i64` `300` to `44`.
  `f : u64 = 0xFFFF_FFFF_FFFF_FFFF / 2` is `9223372036854775807`,
  `d : i8 = 100 + 100` is refused because `200` does not fit `i8`, and
  `m : u8 = ~0` is refused because `-1` does not fit `u8`. A value outside 128
  bits and a division by zero are located compile errors. An untyped shift by
  a runtime amount does not fold and computes in the type it takes (see
  [Arithmetic](#arithmetic)).
- String literals, and `::` constants bound to them, take the shape their
  destination names and default to `string` (see [Literals](#literals))
- Untyped float expressions comprise numeric literals, unannotated numeric
  constants and their aliases, unary negation, and `+ - * / %`, with at least
  one float-producing component. They evaluate in `f64`, preserving integer
  semantics in integer-only subexpressions, then adopt a contextual float type
  by rounding the complete result once to nearest, ties to even. A typed float
  peer supplies that context before an enclosing destination; an integer peer
  supplies no float width. Without context the type is `f64`. Overflow is a
  located compile error; underflow may produce signed zero, and decimal digit
  count imposes no restriction. Explicit annotations, conversions, stored values,
  runtime results, and ordinary field values retain their types. Generic
  inference binds arguments with their own types before adaptable arguments;
  `@typeOf` observes the default type without fixing later constant uses.
- Enum literals (`.variant`) infer their enum type from context (expected type)

```sx
s: f32 = 1.5;
adapted := 0.0 - s;
pair := 0.0 - 1.0;
```
`adapted` is `f32`, `pair` is `f64`, and `1e39 - s` is an overflow error at
`1e39`.

### Type Conversions

**Implicit (widening)** — allowed without annotation:
- Integer to equal-width or wider integer of the same signedness; widths follow the target (`i64` → `isize` on a 64-bit target)
- Unsigned to strictly wider signed (`u8` → `i16`)
- Any integer to any float (`u8` → `f32`, `i32` → `f64`)
- Float to wider float (`f32` → `f64`)
- Integer literals can convert to any numeric type implicitly
- Pointer conversions follow §Pointer Types.

**Implicit float → integer** — a float flowing into an integer-typed slot
without `xx` / `as T`:

- An **integral** compile-time float **folds** to its integer, whether written
  as a literal or as a const expression: `y : i64 = 4.0` ≡ `y : i64 = 4`,
  `y : i64 = M + 2.0` → 4 (`M :: 2`). The compile-time float evaluator folds
  every leaf and operator the integer evaluator does (literal, named const,
  numeric-limit accessor, `+ - * / %`, unary negate). A float `/` is always
  FLOAT division even when both operands are integral — `6.0 / 2.0` is `3.0`
  (folds), `5.0 / 2.0` is `2.5` (errors) — never integer truncating division.
- A **non-integral** compile-time float — literal or const expression — is a
  **compile error**: `y : i64 = 1.5` → "cannot implicitly narrow non-integral
  float '1.5' to 'i64'; use an explicit cast (`as i64`)". A count slot has
  no cast escape and phrases its rejection as "array dimension must be an
  integer, but '…' is a non-integral float".
- A **runtime** float (one with no compile-time value) is unaffected — narrow
  it explicitly with `xx` / `as T`.

**Explicit (narrowing)** — requires `xx` prefix (or `x as T`):
- Integer to narrower integer (`i32` → `u8`)
- Signed to unsigned (`i32` → `u32`)
- Float to narrower float (`f64` → `f32`)
- Float to any integer (`f64` → `u16`) — always **truncates**, integral or not
  (`y : i64 = xx 1.5` → 1); this is the escape hatch from the implicit rule above.
  A NaN, or a value whose truncation is outside the integer type, is a compile
  error where the conversion is evaluated at compile time (`1e30 as i32`, or
  inside a `@run`); at run time the language does not define its result
- Unsigned to signed of same or narrower width (`u8` → `i8`)

`bool` is not numeric: it converts to and from integers and floats only
explicitly. `b as T` is `1` for `true` and `0` for `false`; `n as bool` is
`n != 0`, so `2 as bool` is `true`.

Function values carry their parameter types, return type, calling convention and
C-variadic tail. A matching function slot takes the value unchanged. Raw function
addresses use `@reinterpret(T, function)` with a pointer-sized destination.

An error value's `as T` conversion to an integer reads its `i32` discriminant,
then applies the integer conversion to `T`; a member's payload is not read.

The three explicit integer operations have distinct contracts:

| Operation | Result |
|---|---|
| `value as T` | Converts silently, truncating excess bits; `300 as u8` is `44`. |
| `math.checkedCast(T, value)` | Preserves the mathematical value or raises `math.MathError.OutOfRange`. |
| `@reinterpret(T, value)` | Reads the same bytes as `T`; source and destination must have equal, non-zero size. |

`math.checkedCast :: ($T: Type, v: $S) -> (T, !MathError)`
(`modules/std/math.sx`) takes an integer destination type and an integer
value, `@int` widths included. Any other type is a compile error. It raises
`.OutOfRange` when `v` is outside `[T.min, T.max]`, and otherwise returns
`v as T`. It is an ordinary generic function: the result uses ordinary error
handling (`try`, `catch`, or destructuring), and an out-of-range constant
raises `.OutOfRange` when the call runs, at run time or under `@run`. For
`byte :: (n: i64) -> (u8, !math.MathError) { return try math.checkedCast(u8, n); }`,
`VALUE :: @run byte(300) catch { 7 };` evaluates to `7`.

The `xx` prefix operator marks an expression for auto-conversion to the type its context expects:
```sx
large: f64 = 5999.5;
x : u16 = xx large;       // f64 → u16
d : u8 = @run xx resolve(5); // i32 → u8 at compile time
```

Using `xx` outside a typed context (where the target type is known) is a compile error.

Comparisons (`== != < <= > >=`) meet at a **comparison type**. They are not
stores: neither operand has to already be that type, and the converted values
are not written onward.

| Pair | Comparison type |
|---|---|
| Both numeric, same signedness or int↔float | the arithmetic common type (widen; int+float → float) |
| Signed vs unsigned with no common type | none — exact ([§Arithmetic](#arithmetic)) |
| Two sequences of one element type (`[N]T`, `[N:X]T`, `[]T`, `[:X]T`, `string`) | their content (§Array Types); an array meets the slice |
| Two pointers, any pointees (`*T`, `*void`, `[*]T`, `[*:X]T`, fn-ptr) | address bits / address order |
| Pointer vs integer | error; compare an address read with `@reinterpret(isize, p)` or compare the pointer with `null` |
| `?T == T` / `?T == null` | unchanged |
| Two error values, or an error against a `.Member` | no conversion — comparable iff one channel ⊆ the other ([§12 Comparison](#comparison)) |

`any`, interface handles against a foreign type, distinct structs, and a
sequence against a non-sequence are refused.

An explicit `xx` in a comparison still takes its target from the OTHER operand:
`a == xx b` converts `b` to `a`'s type, reading exactly as the hoisted
`t : <type of a> = xx b; a == t`. A comparison yields `bool`; the surrounding
context is never the target of an operand.

Only a modeled conversion converts, implicitly or through `as T`. A pair the
built-in ladder does not convert is a compile error
(`no conversion from 'A' to 'B'`). Equal storage size grants no conversion.
Dest-inferred `xx` is also an error when the value is already the slot type
(`already 'i64'`) or an implicit conversion already applies
(`already converts to '*void'`).

`@reinterpret(T, value)` reads bytes independently of conversions (§Builtins).
For example, `@reinterpret(@Slice, s)` reads a raw slice header. Raw `@Slice` is
the layout struct; `@Slice(T, Len)` is the parameterized slice type constructor.
Address reads use a pointer-sized integer; a different integer width requires
a separate integer conversion.

### Casts `x as T` and `x as? T`

`x as T` converts `x` to the written compile-time type `T`. It is the
explicit-target form of `xx` and uses the same coercion ladder. It is
static: it never panics, never reads an `any` and never calls `Into`.
"Safe" means **well-defined**, not value-preserving: `1000 as i8`
truncates by definition.

`x as? T` asks an ERASED value at run time — an `any`, an interface value
or an `@OpenSet` value — whether it holds a `T`. Its type is `?T`: the
value on a match, `null` otherwise. The target always takes one optional
level and never flattens, so `av as? ?i64` is `??i64`.

`as` and `as?` bind tighter than every other binary operator, `catch` and
`??` included, and looser than the unary operators and the postfix
operators. They chain left to right. A `?` glued to `as` makes the query, and
a spaced `?` opens an optional target.

```sx
b := a as i8;               // narrow (truncates)
v := f as i64;              // float → int
p := raw as *Point;         // pointer bitcast
o := 5 as ?i64;             // optional wrap
s := dog as Speaker;        // handle over dog's own storage
x as u8 as i64              // (x as u8) as i64
-x as i8                    // (-x) as i8
(p as *i64).*               // a postfix operator needs the parentheses
n := av as? i64 ?? 0;       // the query, with a default
w := (av as? Widget)?!;     // the query, or stop the program
```

The target is exactly one **compile-time** type. A cast of a compile-time
constant is a compile-time constant with the value the run-time cast
computes, so `G : u8 = K as u8;` initializes a global. `x as T` where `x`
already is `T` warns in code that is not generic, unless `x` is an untyped
literal.

An INTERFACE target `x as I` is the explicit view coercion (see
Constraints and Interfaces §5.2): a conforming lvalue borrows in place, a
`*Concrete` receiver borrows its pointee, a `*I` receiver loads the stored
handle, an `I` receiver copies the handle. A concrete rvalue is a compile
error — the target never invents a temp. There is no allocating form. A
CONSTRAINT target refuses (no runtime values).

**What `as` takes from an erased value.** From an `any`, `as` gives only
`any` and the raw view `@Any` (`{data, typeId}`, built field-wise). From an
interface value, it gives `*void` (the raw ctx), `@Interface`
(`{ctx, typeId}`) and `any` (a handle boxes as its referent). From an open
set value, it gives `any`. Each converts to an optional as it converts to
the payload: to its own type (`s as ?Speaker`) or to one of these targets
(`s as ?*void`). An optional receiver converts to `any` or to an optional
under the [wrapping rule](#implicit-wrapping). Every other target of an
erased value is a compile error that names
the `as?` of the payload (`av as ?i64` names `as? i64`).

**The queries.** `as?` takes only an erased receiver; a concrete receiver
is a compile error, also in a generic body (branch with `inline if T is P`
there), and so is an optional receiver (unwrap it first):

1. `av as? T` — an `any`: an exact `TypeId` compare, a copy on a match. An
   interface or an open set target is refused, since a box always holds a
   concrete value.
2. `s as? Dog` — an interface value: a copy of its concrete value.
3. `s as? *Dog` — an interface value: its ctx as a `*Dog`, a checked borrow.
   `*void` and a pointer to an interface are refused.
4. `r as? Seeker` — an interface value: re-erasure, one runtime read of the
   conformance table of `Seeker`.
5. `v as? Label` — an open set value: a tag compare, a copy of the member.

`(x as? T)?!` gives the value or stops the program through `@panic`
(SIGABRT): `type assertion failed: expected T, got U`, with the site, the
written target and the type the value holds, a failed re-erasure included.
A match is the answer, also when it is a null pointer or an empty slice.
`@unbox(T, av)` is the unchecked read of a box, and `xx av` is refused.

---

## 3. Declarations

### Constant Binding (immutable)

```sx
// inferred type
NAME :: value;

// explicit type
NAME : type : value;
```

The `::` operator creates an immutable binding. The value is evaluated at
compile time when possible.

`::` is the one and only constant spelling in sx. `const` is not a keyword
and is not reserved — it is an ordinary identifier.

Examples:
```sx
SOME_INT    :: 0;           // i64
SOME_STR    :: "Hello";     // string
SOME_FLOAT  :: 0.3;         // f64
SOME_DOUBLE : f64 : 0.9;   // f64 (explicit)
SOME_FUNC   :: () => 42;    // () -> i64
SOME_TYPE   :: f64;         // type alias
SOME_ALIAS  :: SOME_INT;    // const alias — the target's type and value
```

A constant may alias another constant by bare name (`B :: A`), in any
declaration order and to any chain depth; the alias carries the target's type
and folds everywhere the target folds (values, `if` conditions, array
dimensions, `inline if` branch elimination). A cyclic alias never resolves and
diagnoses at the use site.

With an explicit annotation, the initializer must be compatible with the
annotated type, or the declaration is a compile-time `type mismatch` error: an
integer fits any integer or float type (`W : f32 : 800`), a float a float type, a
boolean `bool`, a string literal or a constant bound to one any shape the
literal takes (`T : [:0]u8 : X`), `null` a pointer, an optional or an `any`,
and `---` any type. The check is type-based: `N : string : M + 2` (with `M :: 2`) is
rejected at the declaration and registers no usable constant. A constant expression's
type is its promoted result type (see [Arithmetic](#arithmetic)): `C : i64 : M +
0.5` is rejected and `F : f64 : M + 0.5` folds to `2.5`.

#### Array Constants

An array-typed `::` constant is an **immutable global**: one storage,
registered once, marked constant in the emitted binary. Indexed reads GEP
into that storage directly — no per-use copies. Unused array constants are
dropped by dead-global elimination.

```sx
K : [4]i64 : .[11, 22, 33, 44];   // typed
A :: .[1, 2, 3];                  // untyped — infers [3]i64
M :: .[1, 2.2, 3];                // untyped — infers [3]f64

x := K[i];      // GEP into the global — no copy
y := K;         // by-value copy (normal array-value semantics);
                // mutating y does not touch K
f(K);           // by-value param — copy at the call
p := *K;        // *[4]i64 — address of the const storage (reads)
```

An untyped array constant has the type its literal has written inline
([Array Types](#array-types)): with `A : i32 : 5`, `.[1, A]` is `[2]i32`.
Element shapes may nest (array-of-structs, array-of-arrays,
struct-containing-array). The length comes from the element count.

An element may hold a part no constant holds — a variant with a payload, a
union literal, or a default an `impl Default` sets — when the values it holds
are compile-time constants: the constant is then built at compile time in its
own storage, as such a `:` global is (§6.9), and stays immutable.

```sx
Kind :: enum { flag; count: i64; }
KINDS : [2]Kind : .[.flag, .count{2}];
```

Diagnostics (each rejects the declaration):
- A runtime element (a call, a variable read):
  `constant 'X' must be initialized by compile-time constant elements`.
- A typed declaration whose length disagrees with the initializer:
  `constant 'X' declares [3] elements but its initializer has 2`.

#### Struct Constants

A struct-typed constant whose every field **serializes** — literals, enum
literals, bools, strings, nested aggregates, a slice written as an array
literal of them, named-const leaves, constant expressions (`K + 1`), another
constant's field (`LIT.r`), a const array's element (`A[1]`) — becomes an
immutable global exactly like an array constant: one storage, field reads
GEP it, `*LIT` is addressable, copies are independent. The same
constant-expression forms are accepted as elements of array constants.

```sx
Color :: struct { r, g, b: i64; }
LIT  :: Color{r = 255, g = 0, b = 0 };        // one global; uses GEP it
EXPR :: Color{r = K + 1, g = K * 2, b = 0 };  // folds, also one global
W : Color : Color{r = 1, g = 2, b = 3 };      // typed form, same storage
```

A struct constant with a **non-serializable** initializer field (a call, a
runtime-global read, `*x`, `context`) keeps **inline re-lowering**
semantics: the initializer is evaluated **at each use**. This is the
documented contract for this class — side effects run per use and the
value may differ between reads:

```sx
counter : i64 = 0;
bump :: () -> i64 { counter += 1; counter }
CALL :: Color{r = bump(), g = 0, b = 0 };

print("{} {}\n", CALL.r, CALL.r);   // prints '1 2'; counter is now 2
```

For evaluate-once semantics use `NAME :: @run f();` (see
[Compile-time Evaluation](#8-compile-time-evaluation)).

#### Constant Folding over Aggregates

An array constant's `.len` and `K[<const idx>]` element reads, and a
struct constant's field (`LIT.r`), are compile-time integer leaves —
usable in array dimensions and in other constants' initializers,
source-aware like every const fold:

```sx
N :: K[0] + K[3];    // 55 — folds
L :: K.len;          // 4
D : [K[1]]u8 = ---;  // [22]u8 — const-index read in a dimension
E : [K[9]]u8 = ---;  // error: index 9 is out of bounds for constant 'K'
                     //        (4 elements) — diagnosed at fold time
```

#### Constant-Write Rejection

An assignment or compound assignment whose target chain is **rooted at a
constant** is a compile error — scalar consts, array-const elements, and
struct-const fields alike:

```sx
N = 9;          // error: cannot assign through constant 'N' —
K[0] = 5;       //   constants are immutable (use a '=' global or a
K[1] += 2;      //   local copy for mutable data)
WHITE.r = 0;    // same — struct field
```

Two boundaries:
- A **local that shadows** the constant's name is an ordinary variable and
  stays writable.
- A **dereference along the chain breaks the root**: `p.*` writes through a
  pointer, and pointer writes are unchecked (see
  [Pointer Types](#pointer-types) — writing into constant storage through
  a pointer is undefined behavior).

### Variable Binding (mutable)

```sx
// inferred type
name := value;

// explicit type
name : type = value;

// the type's default value (type required)
name : type;

// undefined (type required)
name : type = ---;
```

The `:=` operator creates a mutable binding. The type is inferred unless explicitly annotated.

A `void` value binds no name: `x := f()` over a `-> void` `f` is a compile
error, and so is a parameter written `void`. A `void` value whose written type
is a type parameter bound to `void` is a value of that parameter's type: the
result of a call whose callee is written `-> R` or `-> (R, !E)` with `R` a type
parameter, a field written `value: T`, or a name bound by this rule. `:=`, `::`
and a declaration annotated with the parameter bind it with no storage, and `=`
of such a value writes a `:=` name. A parameter of type `void` that is not
written `void`, such as `v: T` or a lambda parameter with no written type, holds
the `void` value with no storage, as a `:=` name does:

```sx
twice :: ($R: Type, job: Closure() -> (R, !E)) -> (R, !E) {
  v := try job();   // R = void: `v` holds the void value
  v = try job();
  return v;
}
```

`name : type;` is `name : type = @default;`, in a body and at module scope:
the binding holds [`@default`](#default) of its type, and a type with no
default value is refused as `@default` refuses it. A module global's default
is a compile-time constant, apart from what an `impl Default` sets: a field
default it reaches that does not fold, such as a call, is a compile error. A
function parameter takes no such default: a call supplies its argument unless
the parameter writes one ([Default Parameter Values](#default-parameter-values)).

`name : type = ---;` leaves the value undefined (uninitialized memory). Reading before writing is undefined behavior.

Examples:
```sx
x := 42;              // i32, mutable
x := if true then 1 else 2;
z : Foo = .variant2;  // Foo, mutable, explicit type
a : Foo;              // Foo, per-field defaults (a=0, b=42, c=undef)
b : Foo = ---;        // Foo, entirely undefined
```

#### `@default`

`@default` is the default value of the type its destination names. It names
no type of its own and takes no argument naming one: `x := @default` and
`@default(i64)` are compile errors.

| Type | `@default` |
|---|---|
| a type with an `impl Default` | what its `default` sets on the slot |
| integer, float, `bool` | `0`, `0.0`, `false` |
| `*T`, `[*]T`, `[*:X]T`, `?T` | `null` |
| `[]T`, `[:X]T`, `string` | the empty view `{ ptr = null, len = 0 }` |
| `any` | `null` |
| `Type` | `void` |
| struct | its field defaults, as `T{}` |
| `[N]T`, `[N:X]T` | `T`'s default in each of the `N` elements, then `X` |
| flags enum | the empty set |
| `@Vector(N, T)` | zero lanes |
| every other type | its zero value |

```sx
Pair :: struct { a: i64 = 5; b: i64 = 6; }
Reader :: struct { bytes: [256]u8 = @default; len: i64 = 0; }  // zeroed bytes
pairs : [2]Pair = @default;                                    // Pair{}, Pair{}
```

A non-optional interface handle, function, closure or open set has no default
value: each of its values names what it refers to, and `?T`'s default is
`null`. An enum has none of its own ([Enum Types](#default-value)).
`@VaList` has none either: it has no value form.

### Function Definition

```sx
name :: (params) -> return_type {
  body
}
```

- Parameters: `name: type` separated by commas
- Return type: `-> type`; omitted, the function returns what its `return`
  values hand back ([Function Types](#function-types)). A multi-value return is `-> (T1, T2)`.
- Body: a block whose **value** is its last statement when that statement is an
  expression (see [Block values](#block-values)). That value is the implicit
  return; an explicit `return` works too.

A trailing `!` in the return type marks the function **failable** — it adds a
separate error channel alongside the normal returns. The `!` sits **outside**
the tuple: `-> (T, !)` (one value), `-> (T1, T2, !)` (multi value), `-> !`
(void). The `!` is not a wrapper around the value; it is one more return slot.
See [§12 Error Handling](#12-error-handling).

Examples:
```sx
compute :: (x: i32) -> i32 {
  x * x          // trailing expression → the return value
}

square :: (x: i32) -> i32 {
  return x * x;  // explicit return is equivalent
}

main :: () {
  // void return, no -> annotation
}
```

#### Block values

A block's **value** is its last statement, whenever that statement is an
expression (`a := { f(); g() };` is `g()`). A last statement that is a
declaration — or an empty block — leaves the block with no value.

**The value flows to whatever the position demands.** A `-> T` function body,
a value position (`x := { … }`, an `if` used as a value, a `catch` body, an
argument), and a build body's statement position (see
[`@BuildBlock(P)`](#buildblockp)) each demand it. Where nothing demands a
value — a `-> void` body, a loop body, a statement `if` — the expression still
runs and its value is discarded.

```sx
double :: (n: i32) -> i32 {
  n * 2;   // the return value
}

logSize :: () {
  measure();   // nothing demands the value — discarded
}
```

A **pure failable** (`-> !` / `-> !Named`) has no success value — its whole
return is the error channel — so only a trailing ERROR value is demanded there.
A tail of any other type is discarded like any other undemanded expression, and
the function takes the ordinary success exit. Because nothing in such a body is
in return position, the return-position restrictions do not reach its tail.
Where the tail is an `if` or a `match`, each arm is its own tail: an error arm
returns, any other arm discards and reaches the success exit.

```sx
check :: (n: i32) -> !ParseErr {
  if n < 0 { raise ParseErr.BadDigit; }
  measure();               // undemanded — discarded, then the success exit
}

fail :: () -> !ParseErr {
  ParseErr.BadDigit;       // an ERROR tail IS the return
}

pick :: (b: bool) -> !ParseErr {
  if b { fail() } else { measure() }   // error arm returns; value arm discards
}
```

A block in **value position** that produces no value is a compile error (rather
than silently returning a zero default):

```sx
double :: (n: i32) -> i32 {
  total := n * 2;   // error: the body produces no value — end it with a
}                   //        trailing expression, or use `return`
```

An EMPTY block is exempt — `{}` is how the void value itself is written, as in
`.{ {}, 9 }` for a positional product of `void` and `i32`.

An arm's last expression is the arm's value:

```sx
classify :: (n: i32) -> i32 {
  match n {
    case 0: 100;            // arm value is 100
    case 1: { x: i32 = 5; x*2 } // braced block → value 10
    else:   7
  }
}
```

#### Default Parameter Values

A parameter can declare a default value with `name: type = expr`. When a
caller omits the trailing positional argument, the compiler substitutes
the default expression at the call site:

```sx
greet :: (name: string, prefix: string = "Hello") {
    print("{} {}!\n", prefix, name);
}

greet("world");                 // prints "Hello world!"
greet("world", "Good morning"); // prints "Good morning world!"
```

The default expression is captured as an AST node at parse time and
re-lowered fresh at each call site, so runtime expressions like
`context.allocator` resolve in the **caller's** scope, not the callee's
definition site: `@convert(T, v)` is funded from the allocator current where
it is called.

A trailing `site: @SourceSite = @caller` rides the same mechanism:

```sx
// In modules/std/list.sx:
List :: struct ($T: Type) {
    append :: (list: *List(T), item: T, site: @SourceSite = @caller) {
        list.growTo(list.items.len + 1, site);
        // ... stores `item` ...
    }
}
```

A growth that cannot allocate panics at the call site that asked for it, not
inside `list.sx`.

Defaults are only consulted for **trailing** missing positional args; once
a position is provided, all earlier positions must also be provided. There
is no named-argument syntax for skipping middle defaults.

#### `@This()`

`@This()` is the type whose body it is written in — a struct, union, enum, or
`@OpenVariant` member — legal in any type position of that body: a receiver,
a parameter, a return, a field. Inside a generic body it is the instantiation
that body is compiled for.

```sx
Node :: struct {
    value: i64 = 0;
    next: ?*@This() = null;
    with :: (self: @This(), v: i64) -> @This() { n := self; n.value = v; n }
}

Box :: struct ($T: Type) {
    item: T;
    twice :: (self: @This()) -> @This() { b := self; b.item = self.item * 2; b }
}
```

Outside a type body it names nothing and is refused. `Self` is a different
word: it is the conformer in a constraint, an interface, or an open set's
declaration, and the class in a runtime-class declaration; written in a
struct body it is refused, naming `@This()`.

#### `@caller`

`@caller` is a compiler-provided value legal **only inside a parameter's
default expression**, where it resolves to the CALL site's `@SourceSite`.
Written anywhere else there is no caller to name, and it is refused.

```sx
report :: (message: string, site: @SourceSite = @caller) {
    print("{}:{}:{}: {}\n", site.file, site.line, site.column, message);
}

report("invalid width");        // site = this line, in this declaration
```

A caller may pass the parameter explicitly, which is how a wrapper forwards
its own site inward and how a test supplies a fixed one:

```sx
report("from a test", @SourceSite{ file = "test.sx", declaration = "tests.report", line = 20 });
```

The fields the compiler fills:

| Field | Value |
|---|---|
| `file` | the call's module path, independent of the working directory: a library module's import path (`modules/std/core.sx`), and any other module's path from the directory of the main file (`../shared/where.sx` for a module in a sibling directory) |
| `declaration` | fully qualified nearest named declaration containing the call; a generic specialization reports its **template**'s path |
| `line`, `column` | the call's one-based source position |
| `ordinal` | zero-based lexical occurrence within that declaration |
| `id` | compile-time fingerprint of (`file`, `declaration`, `ordinal`) |

`ordinal` and `id` are **lexical**, so a call in a loop reports one site
however many times it runs, and they are unchanged by instantiation order,
optimization level, or edits to unrelated declarations. A library that needs
per-iteration identity combines the site with an occurrence count or an
explicit key. `id` is exactly `source_site.keyId(source_site.key(site))` —
`modules/std/source_site.sx` states that computation in ordinary sx, and the
compiler must agree with it.

Compile-time code opens the file of a site outside the library at
`pathJoin(@buildOptions().mainDir, site.file)`, whatever directory `sx` runs in:

```sx
firstLine :: (site: @SourceSite = @caller) -> ?string {
    text := fs.readFile(pathJoin(@buildOptions().mainDir, site.file)) ?? { return null; };
    end := 0;
    while end < text.len and text[end] != '\n' { end += 1; }
    text[0 .. end]
}

HEADER :: @run firstLine();
```

#### `@Init(T)`

`@Init(T)` is a compiler-maintained **constraint**: an initializer for `T`, a
recipe that fills a destination the receiver chooses. It is not a type, so it is
never a variable, field, or return type — a parameter accepts an initializer by
carrying it as a **bound**:

```sx
store :: (value: $I/@Init($T)) -> *T {
    dest := mem.create(context.allocator, T);
    value.write(dest);
    dest
}

button := store(Button{ label = "Play" });
```

`mem.make` supplies that shape over `Allocator`:

```sx
mem :: scope {
    make   :: ufcs (a: Allocator, value: $I/@Init($T)) -> *T;
    create :: ufcs (a: Allocator, $T: Type) -> *T;
    free   :: ufcs (a: Allocator, x: $T);
}
```

`make` allocates and writes in one step, so it is the spelling that gives an
rvalue a lifetime past the frame that wrote it. `create` hands back
uninitialised storage. Passing a type to `make` fails the `@Init` bound:

```sx
p := mem.make(a, Session);
```
```
error: 'Session' is a type, and 'make' takes an initializer — use
       'create' for uninitialised storage
```

The argument is **not evaluated at the call**. The compiler forms an initializer
from the expression and binds `$I` to it; the expression runs when — and each
time — the receiver calls `write`. A receiver that never writes never evaluates
it at all. The expression reads and writes the variables of the caller, not
copies, so each `write` sees their value at that time. An initializer is valid
while the frame that formed it runs; the compiler does not check this. A
`return`, `break` or `continue` that leaves the argument is an error. A `ufcs`
first parameter carrying the bound is reached the same way through a dot-call:
the receiver **is** that first argument, and it forms exactly as it would spelled
as one (`v.publish()` and `publish(v)` form the same initializer).

The bound's type argument is what a `write` fills. It may be **fixed**
(`$I/@Init(Button)`) or left open, inferred from the argument's own type
(`$I/@Init($T)`, `$I/@Init($V/View)` when the type must also satisfy `View`).

A bound may name an error channel after the type: `$I/@Init($T, !$E)`. The
argument is then an error boundary, as `try { … }` is: a failable argument, and
each `try` and `raise` in it, give their errors to `E`, and `write` returns `!E`.
An argument that cannot fail binds `E` to the empty set. With `$I/@Init(T)`, the
argument must handle its errors.

```sx
once :: (value: $I/@Init($T, !$E)) -> (T, !E) {
    out : T = ---;
    try value.write(*out);
    return out;
}
```

An argument that is **already** an initializer for the same type passes through
unchanged: a helper taking `$I/@Init($T)` may hand its own `value` to another
such parameter, which hands over the single write rather than wrapping it. Passed
to `$I/@Init($T, !$E)`, an initializer without errors binds `E` to the empty set.
An initializer with errors does not pass to `$I/@Init(T)`. A binder bounded by
`@Init` can hold nothing else — a binding that is not a formed initializer fails
the bound.

The source expression is an ordinary expression. Every conversion the language
models composes on the way to the target exactly as it does at any other store —
a member into its set, a value under an optional, anything into `any` — and
formation decides only where the composition runs out, at a target no modeled
conversion reaches.

There, the source decides. An open-set value carries its member inline, so a
target that declares membership in that set is a tag check over storage the value
already holds: `write` compares the slot tag and copies the payload on a match.
The target's own shape says what another tag answers — a member panics, an
optional of a member answers null — the same distinction `(v as? Label)?!` and
`v as? Label` spell explicitly.

An **interface** target is one of the modeled conversions: the source coerces to
a handle per §5.2 and `write` fills the three words.

After ordinary modeled conversions, an interface-typed source that reaches an
unmodeled concrete leaf is refused. It is a handle to its referent, not the
referent's value, so no concrete value is available for the formation write. The
refusal is located where the expression is written, in both argument and
dot-receiver spellings. The explicit downcast reads the referent out
(`(h as? Round)?!`, `h as? Round`), and what it yields forms like any other value.

A set target answers in the terms it decides by whatever the source is: a type
that never declared itself into the set is refused as a non-member.

Neither rule reaches inside the source. A conversion performed while evaluating
it — an argument of a call it makes — and a conversion of a part the write
structurally decomposes — an element of a tuple target — are ordinary
conversions, refused and performed as they are anywhere else.

The operations:

| Operation | Meaning |
|---|---|
| `write(destination: *T)` | evaluate the expression into `destination`, which is **exactly** `*T`; the result is `!E` for `@Init(T, !$E)` |
| `site() -> ?@SourceSite` | the source site of the expression the initializer was formed from |

`write` may be called zero, one, or many times: each call re-evaluates the
expression, side effects included. The compiler does not count writes, does not
require one, and does not check that a receiver publishes only what it wrote —
that convention belongs to the library that accepts the initializer.

Each formation site is its own implementor type, so `write` and `site` are
resolved per site with nothing dispatched at runtime and no storage beyond the
expression's own captures. `site()` reports the site the way `@caller` does: a
lexical position, with a generic specialization reporting its **template**'s
declaration path.

#### `@BuildBlock(P)`

`@BuildBlock(P)` is a compiler-maintained **constraint**: a block of statements
the receiving call may **replay**, offering each statement whose type conforms to
`P` to a sink it chooses. Like `@Init`, it is not a type — a parameter accepts a
build block by carrying it as a **bound**, and it is the callee's **last**
parameter:

```sx
collect :: (content: $B/@BuildBlock(View)) -> List(View) {
    sink := Sink(View){ children = .{} };
    content.run(*sink);
    sink.children
}

rows := collect() {
    Label{ text = "Status" };
    for item in items { Row{ value = item }; }
};
```

The parameter is satisfied in **exactly one** of two ways per call:

1. **the call's trailing block** — the compiler forms a block from that body and
   binds `$B` to it; or
2. **a build block the caller already received** — passed as an ordinary
   argument, which is how a container forwards its own block inward.

Supplying both at once is the duplicate-binding error, and an ordinary value is
neither.

The operations:

| Operation | Meaning |
|---|---|
| `run(sink: *S)` | replay the body once, offering each conforming statement to `sink.expression` |
| `shape() -> @BuildShape` | side-effect-free static facts about the body |
| `site() -> ?@SourceSite` | where the block was written |

`run` may be called more than once: each call replays the body, so its side
effects repeat. Replay is ordinary code — an `if` or `for` in the body is a
runtime `if` or `for` wherever the block is replayed, and no part of it is
deferred to run time in the compiler.

**What publishes.** Only a standalone expression **statement** is offered to the
sink, and only when its type answers to `P`:

- `P` a **constraint** or an **interface**: the statement's type implements it —
  or **is** it, which is the identity case. A value that already is a `P` is
  written into the sink's slot as itself: no second formation, no re-erasure.
- `P` an **open set**: its **members** publish too. A set carries its member inside
  the slot, so a member statement type-checked at the expected `P` is a complete
  `P` value — the same allocator-free formation the expected type performs at a
  local, an argument, or a return, decided by membership rather than by shape.
- `P` any other type: the statement's type **is** `P`. A type that merely converts
  to `P` does not publish.

So `P` is not restricted to a constraint, an interface, or a set —
`$B/@BuildBlock(i64)` is a general list builder whose children are `i64`
statements. Everything else in the body is
ordinary code: a binding, an assignment, a call whose value is discarded, and a
statement of any other type all run where they are written and are not published.
A subexpression never publishes, whatever its type.

**A nested statement publishes too.** Publishing keys off statement POSITION and
type acceptance, never off a terminator. A statement-position block — an
`if`/`else` branch, a loop body, bare braces — is a statement, so its trailing
child publishes exactly like a child written at the body's own top level, with
or without a `;`:

```sx
collect() {
    if show { Label{ text = "in a branch" } }        // publishes
    for row in rows { Label{ text = row } }          // publishes, once per row
    { Label{ text = "in bare braces" }; }            // publishes; the `;` only separates
    Label{ text = "at the top level" }               // publishes
};
```

A statement `if` or `match` is control flow, never the published expression
itself: each arm is a statement position, a bare result (`if c then A{} else
B{};`) as much as a block. The arm that runs publishes every child it reaches,
so the arms need not agree — one may publish a `Label`, another an `Icon`,
another nothing.

Three shapes mark the rule's edges. A void trailing expression has no child to
publish. A value-**position** block's tail is its value rather than a statement,
so it goes to the binding (`x := if c { … } else { … };`) and it is `x`, in
statement position, that publishes. And a value in statement position whose type
`P` does not accept is discarded like any other unused value.

**A build block is frame-bound.** What the value carries is the environment of
the frame that formed it, captured **by reference**: forming allocates nothing,
a replay further down the call chain reads those locals live, and a second `run`
observes what the first one changed. It is therefore valid only within the call
that received it — binding it to a local, capturing it in an env, and returning
it are all refused. Take a `$F/() -> void` parameter instead when the body must
be stored or run later: its env is a copy of what the block named, and
`mem.closure(f)` gives it a home that outlives the frame.

**A block's names are asked of the file that wrote it.** A replay lowers in the
receiving function's instruction stream, but the body is resolved where it was
written: a block does not inherit the collector's namespace, and a collector does
not inherit the block's. That is what lets a collector live in its own module —
it accepts bodies naming types it has never heard of, and its own signature keeps
naming its own.

`P` is the type the body's statements are intercepted at, and the sink is not
part of the block's type: `run` takes any `*S` implementing `@BuildSink(P)`, so
one block can be replayed into two different sinks.

A type implements `@BuildSink(P)` in either of two ways, and `run` accepts both
by the same question:

- it **declares** `expression` itself, on the struct; or
- an `impl @BuildSink(P) for S` supplies it — including a **blanket** impl
  (`impl @BuildSink($T) for S($T)`), whose method spells the impl's own binder
  and is monomorphized with what the carrier's instantiation bound it to.

A method inherited from an impl of some OTHER head does not answer for this
one; the refusal names the requirement and the sink as the source spells it.
**The initializer's target — two shapes.** `expression` takes the published child as
an initializer, and the target that initializer names is what `write` fills. Which
shape a sink may spell follows from what `P` can carry:

- `$I/@Init(P)` — the **fixed** target — where `P` is a **by-value carrier**: it
  holds the value itself, so a complete `P` is what the initializer writes. An open
  set holds its member inline; a plain data type IS the value. `write` fills a `*P`
  and the sink keeps what it wrote.
- `$I/@Init($V/P)` — the **open** target — where `P` cannot carry the value: an
  interface handle's referent lives outside it, so the sink is told the member `V`
  the block reached and decides where that lives (`modules/std/build_block.sx` funds it from
  `context.allocator`, which is why its elements outlive the call). A
  **constraint** has no runtime values at all, so no `*P` exists for a write to
  fill — the fixed shape names a target that cannot exist and is refused, naming
  that fact.

A statement that can fail is an error when the sink takes it with
`$I/@Init(T, !$E)`: `run` returns no errors.

`modules/std/build_block.sx` ships `Sink($T)` with a blanket impl covering both. Its
interface arm splits on whether the published value already IS the slot type:

```sx
inline match T {
    case interface: {
        inline if V == T { self.children.append(value); }
        else             { self.children.append(mem.make(context.allocator, value)); }
    }
    else: { self.children.append(value); }
}
```

`V == T` is type identity. A `V is T` selector would route every conforming
concrete into the verbatim arm, storing handles over the block's frame; `==`
keeps that arm for values that are already handles the caller owns the lifetime
of, and funds every concrete through `make`.

### Open Sets

```sx
View :: @OpenSet(.{ max = 256, align = 8 }) {
    render :: (self: *Self) -> string;
}

Label :: @OpenVariant(View) {
    text: string = "";
    render :: (self: *Label) -> string => self.text;
}
```

An **open set** is an inline tagged slot whose members declare **themselves** into
it. It is neither a constraint nor an interface: `@OpenSet` states a payload
**ceiling** and the methods
every member must have, and `@OpenVariant(P)` is how a type joins `P`. There is no
registry API and no enrollment statement — the declarations are the registry, so a
plain `struct` stays out.

A set is its DECLARATION, so two modules may each declare one of the same name and
they are two sets: each is laid out on its own members, a member joins the one its
head reached, and a value of one is not a value of the other. Where a spelling has
more than one author, a diagnostic names the module that declares the one it means.

`P` is a **path**: a name the member's own module can see, or one **qualified** by
the module that declares the set — `Label :: @OpenVariant(compose.View) { … }`, so
a package's members live in their own modules. What a head reaches is a
DECLARATION, and that is what membership is: a member joins the set its head
reached, and whether a type is a member is asked about that declaration rather
than about the spelling either side wrote. A head that reaches nothing, or reaches
something that is not a set, is refused where the member is written — and a bare
head is an ordinary bare name: it reaches what the file that wrote it can SEE, so a
module that imported no such set is told so rather than handed one, and one that can
see two is asked which.

Every position that names a type asks that same question. A module that declares
a name of its own reaches its own — asking `v as? Panel` where this module declares
`Panel` is asking about this module's, whatever other modules spell it — and a
qualified target reaches the module it names (`v as? compose.Row`).

A member is an ordinary standalone type: constructible (`Label{ text = "x" }`),
with its own `@sizeOf`, its own methods, and no wrapper around it. `Self` inside
the set declaration denotes the member type; each required method is monomorphized
per member, and a member spells its own concrete receiver (`self: *Label`, or
`self: *@This()`).

#### Declaring a set and its members

**Options.** `max` is the largest admitted member payload, in bytes, and has no
default. `align` is the payload's alignment and defaults to `8` — what ordinary
allocators guarantee, and therefore what a `List(P)` can honour. Raising `align`
above 8 is only safe if every storage path for those values honours it.

**Layout** is a function of the members the program declares, not of `max`:

```text
payload    = max(@sizeOf(member))              // ≤ max; a ceiling, not a reservation
alignment  = max(declared align, @alignOf(tag))  // not a max over members
@sizeOf(P) = alignUp(alignUp(@sizeOf(tag), alignment) + payload, alignment)
```

The tag's own alignment is a **floor**: it lives in the same value, so a set
declared `align = 4` is laid out at 8. Above the floor the declared alignment is
delivered — `@alignOf(P)` is that value, and an array of `P` keeps every element's
payload on it.

So a set declared `max = 256` whose largest member is 24 bytes is 32 bytes, not
264, and a set with **no members** is just its tag word. Because layout follows the
declared members, **importing a module that declares a larger member grows the
set** — an accepted cost, stated here because it is observable in `@sizeOf(P)` and
in every `List(P)`.

Growth is **transitive**: a member of one set may hold another set by value, so
growing the held set grows that member and re-lays-out the set it belongs to. A
member that outgrows its own ceiling that way is refused at its declaration,
naming the set whose growth exceeded it. (Two sets that each hold the
other by value have no finite layout and are refused.)

**Admission is checked at the member's declaration**, so a type that cannot be
represented is never a member and no conversion site needs a second check:

| Requirement | Refused when |
|---|---|
| `@sizeOf(V) ≤ max` | the member is larger than the ceiling — the diagnostic names the field that accounts for it |
| `@alignOf(V) ≤ alignment` | the member needs more alignment than the payload has (the effective value above, not the raw option) |
| finite size | the member contains the set **by value** at any depth (a field, a nested struct, an array, an optional) |
| every required method | the member does not declare one |
| every required method's SIGNATURE | the member answers one at other types — arity, a parameter type, or the return type. The set's declaration states them once, and `Self` there denotes the member (`(self: *Self, other: Self) -> Self` is answered by `(self: *Ok, other: Ok) -> Ok`) |
| one set per type | a type is already a member of another set |

A member may hold the set behind a **pointer** (`child: *View`) or in a list whose
elements live outside the value (`kids: List(View)`) — neither embeds the set in
the member's own layout. Nothing is spilled to heap to make an oversize type fit:
either restructure it so the value is small and the bulk is borrowed, or raise
`max` on the set.

A **generic** member (`Padded :: @OpenVariant(View) ($T: Type) { … }`) is a
separate member per instantiation, and the checks run per instantiation — reported
at the instantiation site, since another instantiation may be admissible. An
instantiation the program never materializes is not a member: membership follows
what the program builds.

Every refusal a set earns inside a **generic body** reads the same way: the body is
written once and refused per instantiation, so it names the instantiation as the
program spells it and carries a note at the call that forced this one — the
OUTERMOST call, which for a caller in another module is the only span it can act on.

**When the layout is final.** Because growth follows the declarations, a set's last
member can arrive at any point up to the **freeze** — the point after every body
is lowered, since the same monomorphization that lowers a body can instantiate a
generic member. The
freeze also numbers each set's members densely from 0 in the set's **own** tag space
and writes its `tag → member Type` table.

So `@sizeOf(P)` is **not a literal baked where it is written**. Wherever it is a
value — a body, a `@run`, an argument — it is answered from the frozen layout, and
one program therefore has **one** answer for it everywhere: a body lowered before a
generic member's instantiation and a body lowered after it agree.

A position the compiler must fold **earlier** than the freeze is **refused** rather
than answered:

```sx
Slot :: struct {
    bytes: [@sizeOf(View)]u8 = ---;   // error: the layout of the open set 'View'
}                                     //        is not final here
```

An array dimension is fixed where it is written, and the struct that carries it is
registered on the spot — a member declared later in the program (or in a module the
program imports) would contradict the number, in a layout that cannot be measured
again. Read the size where it is a value, or bind it with `@run @sizeOf(P)`. A set
that **no generic member can reach** settles as soon as the declarations are
admitted, and a dimension over that set inside a body folds normally.

A compile-time evaluation that runs **during** lowering — `@insert`, a comptime type
construction — may ask for a set's size, and **waits** when nothing can answer yet
(§6.9). It is answered the moment nothing can grow the set. If the answer needs the
freeze and the freeze needs the program that evaluation is still writing, the drain
goes quiet with a bookmark down: that is the expansion deadlock, and sx refuses it
instead of electing one of the outcomes.

#### Forming a set value

**A member value becomes a set value.** Formation is **type-directed** and
allocator-free. Writing a member where the set is expected forms the slot: the
member's frozen tag in the tag word, a **copy** of its bytes in the payload. It is
an ordinary by-value formation — the source is untouched, and neither one's later
writes reach the other:

```sx
source := Label{ text = "label" };
v: View = source;   // an independent slot carrying Label
```

The same coercion applies wherever a set is the expected type: an assignment, an
argument, a `return`, a field initializer. `value as P` is the **explicit** spelling
of that same conversion — never required where the expected type already supplies
`P`, and accepting exactly what formation accepts.

A set value is an ordinary value of its size, so **copying one copies the slot**.
`b := a` is an independent set value; passing one by value hands the callee its own
slot. Two set values never share the member they carry, and a dispatched method that
writes through `self` writes the slot it was called on:

```sx
a: View = Label{ n = 1 };
b := a;            // an independent slot
_ = a.bump(10);    // writes a's payload
                   // b is untouched
```

What formation **refuses**:

| Spelling | Why |
|---|---|
| `v: View = .{ … }` | a contextual literal names no type, so there is no member to lift |
| `v: View = Plain{}` | `Plain` never declared itself into `View`; no conversion stands in for a declaration |
| `v: View = Alien{}` | `Alien` is a member of another set, and a type belongs to one |
| `v: View = xx Plain{}` | a cast asks for the same conversion, and is not a way past a declaration |
| `@convert(View, value)` | not a conversion that allocates — the active member lives **inline** in the slot, so there is no allocator to pass and none is invented |

An open set sits outside interface coercion entirely: there is no `xx`-style
erasure, no heap box, and no compiler-selected storage anywhere in formation.

What may fill a set slot is decided by **membership, never by width**: a non-member
the size of the slot is still not the slot, and is refused wherever the value is
going rather than reinterpreted into one.

#### Consuming a set value

**Dispatch.** Calling a required method on a set value dispatches on the tag word.
Each `(set, method)` pair gets one outlined routine whose switch is **total** over
the frozen tag space — there is no default arm, because the tags *are* the frozen
members — and whose arms call each member's own method directly, handing it the
payload's address as its `*Member`:

```sx
v: View = Panel{ title = "panel" };
v.render();       // the Panel arm
v.bump(10);       // writes through `self` into v's own slot
```

There is no vtable, no boxing, and no indirection through a function pointer. A
`*P` receiver dispatches through the same routine — it already is the slot's
address. Because the arm receives that address, a method that writes through `self`
writes the **receiver's** storage.

A set with exactly **one** member has one tag, so its routine loads no tag and
branches nowhere: dispatch devirtualizes completely. A set **nothing** is a member
of has no values at all, so a required-method call on one is refused.

Every member must answer a required method at the types the **set's declaration**
states — one switch returns through one slot. A member answering at its own types
is refused where its implementation is written. A required method whose signature
mentions `Self` past the receiver has no caller-side type on a set value (`Self`
denotes the member, and a set value is not any one member); call it through the
membership bound instead.

**What a set value answers about itself.** A slot is declared as the set and
carries a member, so `@typeOf` answers the **member**: the tag word names it, and
the set's own numbering turns that tag into the member's type. Writing another
member into the same slot changes the answer — the answer was never the
declaration.

```sx
v: View = Label{ text = "label" };
@typeOf(v);        // Label
v = Panel{ title = "panel" };
@typeOf(v);        // Panel
```

`v as any` is the raw polymorphic view a set has: the member's address **inside the
slot**, and the member's own type. Nothing allocates and no payload is copied — the
view borrows the slot, so it answers for the member carried there and is valid
exactly as long as that slot is. Every boxing position agrees with that spelling —
an `any` local, an `any` argument, a formatted value — so a set value is never seen
as the set anywhere `any` is. A set value is not an interface handle: it has no
`@Interface` view, and `any` is the one it has.

Because a box holds the member, **no `any` holds a set value**, so
`av as? View` could only answer null. It is refused where it is written, also
through a type parameter instantiated at a set. An **optional** of a set is an
ordinary value — a box of `?View` holds what it was given, and `av as? ?View`
recovers it as that.

The numbering is written at the freeze, so a compile-time evaluation that asks
what a set value is **waits** for it (§6.9) and reads the same answer the running
program reads.

**Reading a member back out.** A slot carries one member and its tag says which, so
asking a set value for a member is one compare against that member's tag, and the
answer is the member's own value — a **copy** read out of the payload, with its own
fields and its own methods. The two spellings are the ones every query
has: `(v as? Label)?!` **states** that the slot carries a `Label` and panics on
another member, naming the member actually carried; `v as? Label` **asks**, and
answers `null` on another member.

```sx
v: View = Panel{ title = "panel" };
p := (v as? Panel)?!;        // the Panel it carries
v as? Label;            // null — it carries a Panel
(v as? Label)?!;             // panics: expected Label, got Panel
```

A target that never declared itself into the set is refused: membership is a
declaration, so no tag ever selects that type and no value of the set is ever one.
Neither `xx` nor `as` spells this conversion — reading a member out can fail —
so the refusal names `as?`.

The downcast is also how a method the set cannot dispatch is reached: a required
method mentioning `Self` past the receiver has no caller-side type on a set value,
and on the member a downcast produced it is an ordinary call on a concrete type —
the second route alongside the membership bound.

**Switching on the member.** A type switch over a set subject opens the member its
tag names: the arms name members, a capture binds that member's own value, and the
arms are read first-wins exactly as they are over an `any`. An **`else:` arm is
required** — a set is open, so a member declared elsewhere in the program carries a
tag no arm here names, and the arms are never the whole of it.

```sx
match v {
    case Label: |l| { print("{}\n", l.text); }
    case Panel: |p| { print("{}\n", p.title); }
    else: { … }                  // a member beyond these arms may reach it
}
```

An arm naming a type that never declared itself into the set is refused, and so is
one naming a **set** — a set is what a slot is declared as, never what it holds,
the subject's own set included. Over an `any` subject a set arm is refused for the
same reason from the other side: a box holds the member.

A capture is a **copy**. Dispatch writes through the slot it was called on, so a
method that mutates `self` mutates the receiver; the value an arm binds was read out
of the slot and is unmoved by that.

**Unwritten slots.** A set-typed location left `---` has an undefined tag until
formation or an `@Init.write` fills it, and consulting that tag — dispatch,
`@typeOf`, a type switch, a downcast, `as any` — is **undefined behavior**. There is
no poison tag, no default-arm trap, and no dispatch-time check; writing before
publishing is the discipline. The other way to reach a tag that means nothing is a
wrong `xx` force from an `any` (`xx a : ?View` where the box holds something else),
which reinterprets whatever the box points at — the `xx` forms that could produce
one out of a set value itself are refused.

**`mem.free` is not part of a set's story.** The active member lives **inline** in the
slot: the payload IS the value, not a handle to an allocation, so there is nothing
for `mem.free` to release and it refuses a set value. What a member's fields point at —
a `List`'s backing, a string buffer — is ordinary field data with ordinary
lifetimes; reclaim it by resetting the allocator or arena those allocations came
from, not through the set value.

#### Sets in signatures

**The membership bound `$V/P`.** A set carries no impls, so a bound whose head
names a set asks the set's own question: **is the binding a member?** This is the
one head in the bound grammar that is not a conformance question.

```sx
show :: (v: $V/View) -> string => v.render();

show(Label{ text = "label" });   // a member — resolves on Label, monomorphically
show(slot);                      // the set satisfies its own bound; this dispatches
```

Inside the body the parameter is the **concrete member**, so calls on it resolve
monomorphically and the bound is what guarantees the method is there. Membership is
the member's own declaration, so the answer never depends on when it is asked, and
a generic member's instantiation carries its template's declaration. A type that
declares itself into no set fails the bound — and so does a member of a *different*
set, since a type belongs to one. A set takes no type arguments, so a head spelled
with any names no set.

**`@Init(P)` into a set slot.** A `$I/@Init(T)` parameter accepts an initializer
whose `write` fills exactly `*T`. Both ways of naming `T` reach a set:

```sx
store :: (value: $I/@Init(View)) {        // FIXED target: T is the set
    slot: View = ---;
    value.write(*slot);                   // a complete slot, either way
}

store(Label{ text = "x" });               // the member is typed at expected View
already: View = Panel{};
store(already);                           // already a View — a plain slot copy
```

At a **fixed** `@Init(P)` the expression is type-checked at expected `P`, so the
allocator-free lift is part of giving it that type and the initializer's target is
`P` — not the member's. When the expression's type already **is** `P`, `write` is a
plain slot copy of a complete value: no tag recomputation and no size check.

An **open** type argument takes the expression's own type instead, and the set is
reached afterwards by ordinary expected-type formation:

```sx
storeAsView :: (value: $I/@Init($V/View)) -> View {
    item: V = ---;
    value.write(*item);   // writes exactly *V
    item                  // returned at expected View: lift + slot copy
}
```

There is **no widening arm**: `write` takes exactly `*T` for the init's own type
argument, so an `@Init(Label)` writes `*Label` and never a `*View`. A set slot is
written through the set's own initializer.

### Enum Definition

```sx
Name :: enum {
  variant1;
  variant2;
}
```

Defines a new enum type with the given variants. A trailing `;` before the
closing brace is optional.

A member's tag is the constant after `=`. An unstated tag is the previous
member's tag plus one, and a bare first member is 0: `enum { a; b = 10; c; }`
is 0, 10, 11. Two members with one tag are an error.

### Enum Backing Type

An optional backing type can be specified after the `enum` keyword (Jai-style):

```sx
Color :: enum u8 { red; green; blue; }
Status :: enum i16 { ok; error; timeout; }
```

Syntax: `Name :: enum [flags] [type] { ... }`

The backing type must be an integer type (`u8`, `u16`, `u32`, `i8`, `i16`, `i32`, `i64`, etc.). When omitted, the default is `i64`. This is useful for C interop (matching C enum sizes) and memory efficiency.

A payload-less enum is its backing integer, so the two convert implicitly in
both directions through the integer ladder: `c : Color = 2` and `n : u8 = c`
need no cast.

### Enum Layout Struct

For C interop with payload enums (e.g. SDL_Event), a struct can be used as the backing type to specify the exact memory layout:

```sx
// Inline layout
SDL_Event :: enum struct { tag: u32; _: u32; payload: [30]u32; } {
    quit = 0x100;
    keyDown = 0x300 : SDL_KeyData;
    keyUp = 0x301 : SDL_KeyData;
}

// Named layout
EventLayout :: struct { tag: u32; _: u32; payload: [30]u32; }
SDL_Event :: enum EventLayout {
    quit = 0x100;
    keyDown = 0x300 : SDL_KeyData;
}
```

The layout struct must have:
- A field named `tag` — integer type, the discriminant. Its type becomes the enum's backing type.
- A field named `payload` — array type, the variant data area. Its size determines the maximum payload capacity.
- Any other fields are treated as padding/reserved and positioned by the struct layout.

This gives explicit control over the memory layout instead of relying on automatic alignment. The total size equals the struct size. Without a layout struct, a payload enum is its tag followed by an area the size of its largest payload, the whole rounded up to the tag's alignment.

### The `else` Member

An integer-backed enum may name the rest of its backing type:

```sx
Fd :: enum i32 { stdin = 0; stdout = 1; stderr = 2; raw = else; }
```

Every value of the backing integer is then a value of the enum. The named
members cover their tags; every other value reaches the `else` member, whose
name is the declaration's. The type is exactly its backing integer — no tag
word, no payload area — so `@sizeOf(Fd)` is 4 and `@tag(fd)` is the word.

`Fd.raw(7)` is the value 7 in the type; the argument converts through the
integer ladder. `Fd.raw(1)` is the same word as `Fd.stdout`, so it is
`Fd.stdout`: a named member is never shadowed. The member has no value of its
own, so `Fd.raw` without an argument is an error.

In a `match`, the arm naming the else member — `case .raw:` or
`case Fd.raw:` — is the default arm, and its capture binds the word in the
backing type: `case .raw: |n|`. A match over such an enum is exhaustive only
with that arm or an `else:` arm; a match with neither is an error, and one
with both is an error (two arms catch the rest).

The `else` member is not a reflected member: `@typeInfo(Fd).enum.fields` and
`@len(Fd)` see the named members only, and a value no named member covers
prints as `.(7)`. An `else` member on a payload enum, on an enum with a stated
layout or a non-integer backing type, a second one, or one whose name a
variant spells, is an error.

### Enum Flags

```sx
Perms :: enum flags {
    read;       // 1
    write;      // 2
    execute;    // 4
}
```

Flags can also specify a backing type:

```sx
SDL_InitFlags :: enum flags u32 {
    video = 0x20;
    audio = 0x10;
}
```

In a flags enum an unstated tag is the bit above the previous tag, and a bare first member is 1: `flags { p; q = 64; r; }` is 1, 64, 128. Flags can be combined with `|` and tested with `&`:

```sx
p :Perms = .read | .write;
if p & .execute { ... }
print("{}\n", p);   // .read | .write
```

A stated value follows `=`:

```sx
WindowFlags :: enum flags {
    vsync     = 64;
    resizable = 4;
    hidden    = 128;
}
```

Restrictions:
- Flags enum variants cannot have payloads
- `flags` is a contextual identifier, not a keyword

### Bitwise Operators

All bitwise operators work on integer types, and `&`, `|` and `^` also on two
`bool` operands. `>>` is arithmetic (sign-extending) for signed types and logical (zero-filling) for unsigned types.

A shift happens in the LEFT operand's own width — there is no promotion to a
wider type — so the amount must be less than that width. A constant amount that
is negative or at least the width is refused where it is written; widen the
operand first (`x as u32 << 16`) to shift further.

```sx
x := 0xFF & 0x0F;   // 15  — AND
y := 1 | 2 | 4;     // 7   — OR
z := 0xFF ^ 0x0F;   // 240 — XOR
w := ~0;             // -1  — NOT
a := 1 << 4;         // 16  — left shift
b := 256 >> 4;       // 16  — right shift
```

Compound assignment forms: `&=`, `|=`, `^=`, `<<=`, `>>=`.

```sx
x := 0xFF;
x &= 0x0F;   // 15
x |= 0xF0;   // 255
x ^= 0x0F;   // 240
y := 1;
y <<= 8;     // 256
y >>= 4;     // 16
```

---

## 4. Expressions

Everything in `sx` is expression-oriented where possible.

### Operator Precedence

| Prec | Operators | Notes |
|------|-----------|-------|
| 12 (highest) | `as`, `as?` | cast and checked query ([§Casts](#casts-x-as-t-and-x-as-t)), left-associative |
| 11 | `catch` | fallback of a failable (`x catch \|e\| fallback`, §12), right-associative |
| 10 | `??` | default: optional payload (§2), right-associative |
| 9 | `*`, `/`, `%` | multiplication, division, remainder |
| 8 | `+`, `-` | addition, subtraction |
| 7 | `<<`, `>>` | shifts |
| 6 | `&` | bitwise AND |
| 5 | `^` | bitwise XOR |
| 4 | `\|` | bitwise OR |
| 3 | `<`, `<=`, `>`, `>=`, `==`, `!=` | comparisons (chainable) |
| 3 | `is`, `in` | type classification / membership, non-chaining |
| 2 | `and` | logical AND (short-circuit) |
| 1 (lowest) | `or` | logical OR (short-circuit) |

Tiers 9 to 4, 2 and 1 are left-associative, and tier 3 chains its
comparisons ([§Chained Comparisons](#chained-comparisons)). The unary
prefixes `-`, `--`, `*`, `!`, `~`, `xx` and `try` bind tighter than every
binary operator. A jump ([§Jumps](#jumps)) stands at unary position on the
right of a binary operator, and the operand of `return` or `raise` is a whole
expression. The postfix forms (a call, an index, a `.field`, the force-unwrap
`?!`, the `!!` of a failable) bind tighter than a prefix. So `try find(k) ?? 0` is
`(try find(k)) ?? 0`, `x & mask == 0` is `(x & mask) == 0`, and `a ?? b + c`
is `(a ?? b) + c`.

`is` and `in` chain with no operator of their tier: `a is T == b`,
`a == b is T` and `a in b in c` are parse errors, and parentheses give the
grouping (`(a is T) == b`). The right of `is` is a type, so an operator of
tiers 4 to 12 directly after it is a parse error as well: `a is T & b` is
written `(a is T) & b`. See [§12 Error Handling](#12-error-handling) for
`catch`.

### Arithmetic
Standard infix: `+`, `-`, `*`, `/` with usual precedence (`*`/`/` before `+`/`-`).
```sx
x * x
x + 2
```

**Numeric promotion.** When the two operands of an arithmetic op have different
numeric types, the result is the promoted type: an integer operand combined with
a floating-point operand yields the **float**, regardless of operand order
(`n + 0.5` and `0.5 + n` both produce an `f64`). This holds for the expression's
static type as well as its value, so `print("{}", n + 0.5)` formats a float and a
typed binding `x : f64 = n + 0.5` is exact (not truncated). A mixed-numeric
expression therefore does not satisfy an integer annotation — `C : i64 : n + 0.5`
is a `type mismatch` in either operand order.

**Common type.** The operands of an arithmetic or bitwise operator meet at a
common type. Two integers of one signedness meet at the wider, and an unsigned
integer meets a strictly wider signed one at the signed type: with `x : i32`
and `w : i64`, `x + w` and `w + x` are both `i64`. Integers of opposite
signedness with no common type (`i32` and `u32`) are refused; an explicit cast
on one side chooses. An untyped operand takes its typed peer's type, so
`1 + x` is `i32`. A scalar meets a vector at the vector when it converts
implicitly to the lane type, and is refused otherwise: `x` enters `i64` lanes,
`w` does not enter `i32` lanes. An untyped operand beside a vector takes the
lane type. A shift keeps its left operand's type. A shift whose left operand is
untyped is itself untyped: it takes a typed peer's type, an integer
destination's type or an explicit cast's type (`as T`, `xx`), and is `i64`
otherwise. With `n : u8`, `z : u16 = (1 << n) + 1` shifts in `u16`, and
`((1 << n) >> 2) as u8` in `u8`.

**Opposite signedness.** A comparison of integers of opposite signedness with
no common type is exact: a negative signed operand is less than every unsigned
value, and otherwise both compare as unsigned. With `a : i64 = -1` and
`b : u64 = 0`, `a < b` is `true`.

### Chained Comparisons
Comparison operators can be chained. Each operand is evaluated exactly once.
```sx
0 <= x <= 100          // equivalent to: 0 <= x and x <= 100
1000 > x >= -100       // equivalent to: 1000 > x and x >= -100
a == b == c            // equivalent to: a == b and b == c
```
Mixed operators are allowed: `a < b <= c > d` means `a < b and b <= c and c > d`.

### The `is` Operator

`is` asks whether the left operand's type satisfies the static description on
the right. It is a reserved infix keyword at comparison precedence, and it does
**not** chain: `a is int is bool` and `a is int == true` are parse errors.

```sx
n : i64 = 5;
n is int          // true
n is unsigned     // false
i64 is signed     // true
[]u8 is slice     // true
Wrap(i64) is Wrap(i64)   // true
```

**The right operand is a type.** It is read by the type parser: a type name, a
composite (`?T`, `[]u8`, `*T`, `[N]T`), a parameterized head (`Wrap(i64)`), or a
category word. The keyword categories `struct` / `enum` / `union` are admitted
there by the same special case that admits them as match-arm patterns; `type` is
an ordinary identifier and already in the category vocabulary. A category word
wins over a same-spelled type name — `x is int` asks the category. The right
operand is never a runtime `Type` value (`@typeEq(t1, t2)` asks that question)
and never a value expression.

**`is` classifies; `==` and `@typeEq` identify.** They are distinct questions.
Over the slice of right operands that are concrete descriptions they answer
alike — there is no subtyping and no fits-rule — and that coincidence is a
theorem about those operands, not the definition of either. Nothing is refused
for the overlap. `t1 == t2` over two `Type` values is the type equality comparison `@typeEq`
spells, and it folds when both operands are static.

#### Left operands

**A type expression or a type binder** folds at compile time. The fold covers
identity (`i64 is i64`), conformance (`Point is Ord`, and `I is I` for an
interface `I`), open-set membership (`Label is View`), and category
(`Point is struct`). A constraint is a legal comptime left operand:
`Ord is interface` is false.

**A statically-typed value** folds through its static type: `5 is unsigned` is
false, because an integer literal defaults to `i64`. The operand is still
evaluated, so its side effects happen.

**An `any`** reads its runtime TAG: tag identity, category, per-pair
conformance, and membership all answer from the tag. An `any` holding a `Type`
answers `at is type` — the tag is `Type`, and `is` does not peel it. Classifying
the held type unboxes first: `at as? Type` is the total form, and `(av as? Type)?!`
panics on a value-holding `any`. (`@typeName` peels a `Type`-holding `any`; `is`
reads the tag.)

**An interface handle** answers from its **static** type. With `h : I = w`,
`h is I` is true, and `h is Q` and `h is Concrete` are false — all three fold.
`@typeOf(h)` is the door to the referent: it is a runtime `Type`, and asking it
classifies the concrete value behind the handle. `h is C` for a constraint `C`
asks whether the handle's own interface conforms — true exactly when the bridge
`impl C for I` is visible — and folds like the rest of the family.

**An open-set value** follows the static-left-operand rule; `@typeOf(v)` reports
the member the slot carries.

**A runtime `Type`** takes every description: tag identity (a concrete right
operand — the same answer `@typeEq` gives, and both spellings are legal),
interface conformance through the per-pair table of §6.4, constraint conformance
through a per-constraint conformer-tag set emitted only for constraints a
runtime `is` reaches, set membership, and categories. `is interface` is true for
a directly reified interface tag and false for a tag derived from an instance.

**Phase and evidence.** A static ask answers site-local impl visibility (§6.9); a
runtime ask reads program-unique pairs (§6.4), so a duplicated pair answers
false. The two differ only under the visibility-disjoint duplicate impls of §3.
With `impl C for W` duplicated that way, `h : I = w` and `av : any = w`:

```sx
W is C            // true  — site-local visibility
@typeOf(h) is C   // false — the pair is not program-unique
av is C           // false — same table
```

`h is C` sits outside that split: it asks `I`'s conformance, not `W`'s, and
answers from site-local visibility at either phase.

#### Categories

| category | matches |
|---|---|
| `int` | every integer type, both signednesses, every width, `isize`/`usize` included |
| `signed` | the signed integers |
| `unsigned` | the unsigned integers |
| `float` | `f32`, `f64` |
| `struct` | struct and tuple types |
| `enum` | enums, with or without payloads |
| `union` | unions |
| `slice` | `[]T` |
| `array` | `[N]T` |
| `pointer` | `*T`, `[*]T`, function pointers |
| `vector` | `@Vector(N, T)` |
| `optional` | `?T` |
| `error` | declared and inferred errors |
| `closure` | `Closure(…) -> R` — the erased form only; a unique lambda is its env, so it answers `struct` |
| `type` | `Type` |
| `interface` | interface types |

`signed` and `unsigned` partition `int`: they are disjoint, their union is
`int`, and both are integer-only — `f64 is signed` is false.

`bool`, `string`, and `void` are single types; a right operand naming one asks
identity, not a category.

Refinements and the umbrella compose by first-wins, so `case unsigned:` before
`case int:` splits the integers and the reverse order leaves the second arm with
no tags (the armless-arm error).

`interface` and `struct` are **disjoint**: `T is struct` is false for every
interface and every constraint, at both phases. A constraint matches no
category, and there is no `constraint` category word. Flags-ness is
`@isFlags(T)`, not a category; set membership is asked with the set's own type
as the right operand.

### Logical Operators
`and` and `or` are short-circuit boolean operators. The right operand is not evaluated if the left operand determines the result. Each operand is a condition — a bool, an integer or integer-backed value (`!= 0`), a pointer (`!= null`), or an optional (present) — and the result is always a `bool`.
```sx
if 0 <= x <= 100 and 0 <= y <= 100 {
    print("contained");
}
```

### If Expression
```sx
if condition result else result
```
`condition` is a header expression and each result is an expression — a block
among them, whose last expression is that branch's value. The whole form produces
a value; without `else` it is a statement. In statement position nothing takes
the value of an `if` or a `match`: each result is evaluated as a statement, and
the results need not meet at one type.

```sx
x := if true 1 else 2;
if i == 2 continue;
y := x + if false { 7 } else { 12 };
```

The results of an `if`, the arms of a value `match`, and the values a body
without a return annotation returns, meet at one type. An untyped result takes
its typed peer's type, as an untyped operand does in
[§Arithmetic](#arithmetic); with no typed result the untyped default applies.
A `null` result beside a `T` result makes the value `?T`.
With `v : u8`, `if c then v else 0` is `u8`, and `if c then 1 else 2` is `i64`.
A result that leaves (`return`, `raise`, `break`, `continue`, `unreachable`, a
`noreturn` call) takes no part in the meet. An `if` or a `match` whose every path
leaves is `noreturn`. A `match` with no `else:` arm has one more path, for a subject
value that no arm names, unless its arms name both values of a `bool` or an
optional, every variant of an enum, or every member of a closed error channel.
A statement `match` does nothing on that path. A `match` that must give a
value has no value on that path, so it is a compile error, which names the
variants or members that no arm covers.

`then` is an optional delimiter between the condition and the result. It is
**required** where the result's first token can continue the condition — `(`,
`[`, `.`, `{`, `*`, `-`, or a binary operator:

```sx
v := if a < b then *a else null;   // without `then`, `b * a` reads as one operand
```

A `{` immediately after the condition opens a block body, so a result that is a
named aggregate literal takes `then`.

An optional binding (`if val := expr { … }`) is a condition form — see
[§2 Safe Unwrap](#safe-unwrap-if-val--expr).

### Pattern Matching
```sx
match subject {
  case pattern: body
  case pattern: body
  else: body          // optional default arm
}
```
Matches `subject` against each `case`. Patterns can be:
- **Enum literals**: `.variant` — matches a specific enum variant.
- **Integer/bool literals**: `42`, `true` — matches a specific value.
- **Type categories**: `struct`, `enum`, `union` — matches all types in that category (used with `@typeOf` values).

`break` exits a case arm without producing a value. The optional `else:` arm matches when no `case` pattern matches — its `:` is what separates it from an `else` that chains an `if`.
```sx
match z {
  case .variant1: break;
  case .variant2:
    print("z: {z}");
  else:
    print("unknown")
}
```

#### Type Category Matching
When switching on a `Type` value (from `@typeOf`), category keywords match all registered types of that category:
```sx
type := @typeOf(val);
match type {
    case unsigned: result = uintToString(xx val);
    case int:      result = intToString(xx val);
    case struct:   result = structToStringOverViews(type, val);
    case enum:     result = enumWalkOverTables(type, val);
}
```
Available categories: `int`, `signed`, `unsigned`, `float`, `bool`, `string`, `void`, `struct`, `enum`, `union`, `vector`, `array`, `slice`, `pointer`, `optional`, `error`, `closure`, `type`, `interface`. `string` is `[]u8`, so it is in `slice` as well as in its own category, and `case string:` stands above `case slice:`. `signed` and `unsigned` are the disjoint integer-only refinements of `int` (§The `is` Operator), so `case unsigned:` above `case int:` splits the integers by signedness — unsigned types reach the unsigned-decimal formatter and `u64.max` prints as `18446744073709551615` rather than `-1`. Reversing that order leaves `case unsigned:` with no tags, which is the armless-arm error.

> Note: `case enum:` matches every enum, with or without payloads;
> `case union:` matches unions — the same split as the static
> `inline match T` classifier, arm for arm. Arms claim tags **first-wins with the loud
> unreachable-arm error**, exactly like the type switch: overlapping
> categories resolve by order, a specific type — user-named
> (`case Point:`), builtin (`case i64:`), or a composite type expression
> (`case ?i64:`, `case []u8:`) — must come before the category that
> contains it, and an arm left with no tags is a compile error, never a
> silently dead arm. Unknown names and value patterns are pointed
> compile errors.

Inside a category arm the subject stays an `any` and the matched `type` a runtime `Type` — arms handle the value through the runtime reflection surface (the table-backed builtins, `any` views like `@field` / `@anyElement`, `@rawMakeAny`) with ONE compiled body per arm. An EXACT-tag walk asserts with `(val as? T)?!`.

#### Type Switch (`any` subjects)

Matching directly on an **`any`** value dispatches on its runtime type
TAG — never the payload (Go's `switch v := x.(type)` / Odin's
`switch v in x` parity):

```sx
match av {
    case i64: |v|    { print("int {}\n", v + 1); }     // v: i64 — the typed value
    case Point: |p|  { plot(p); }                      // named types
    case []u8: |b|   { print("{} bytes\n", b.len); }   // composite types are real tags
    case ?i64: |o|   { print("{}\n", o ?? 0); }        // tags are EXACT — no flattening
    case signed: |n| { print("{}\n", n + 1); }         // categories widen: n is i64
    case struct: |s| { walkFields(s); }                // other kinds bind the `any` view
    else:            { print("{}\n", @typeName(@typeOf(av))); }  // av stays `any`
}
```

- **Concrete arms** name one type — named, builtin, or a composite type
  expression — resolved by the same resolver every type position uses
  (aliases are transparent). An optional `|v|` capture binds exactly what
  `v := (av as? T)?!` produces, with the tag pre-proven by the switch: no panic
  path. Works in value position.
- **Category arms** (`int`, `signed`, `unsigned`, `float`, `struct`, `enum`,
  `union`, `slice`, `array`, `pointer`, `vector`, `optional`, `error`,
  `closure`, `type`) are tag SETS, and a `|v|` capture binds the reading the
  whole set shares: `signed` an `i64` sign-extended from each tag,
  `unsigned` a `u64` zero-extended from each tag, `float` an `f64`,
  `pointer` a `*void`. Every other category binds the subject's own `any`
  view, read through the reflection builtins. `string`/`bool`/`void` are
  single types and take the concrete path.
- **Arms overlap first-wins, loudly**: a tag belongs to the first arm that
  names it, so a concrete arm must come BEFORE the category that contains
  it (`case i64:` above `case int:`). An arm left with no tags — the
  reverse order, or a duplicate — is a compile error, never a silently
  dead arm. Value patterns (`case 5:`) are a compile error: the payload is
  never the scrutinee.
- **Subjects**: `any`, INTERFACE handles, and OPEN SET values. A handle
  subject switches through its `{ctx, typeId}` prefix view; a
  set subject switches on the member its
  tag names, and its arms name members with an `else:` arm REQUIRED
  (see Open Sets) — same arms, same captures, over the concrete value
  behind the subject. A `?any` composes through the optional match
  (`case .some: |av| { … }`).
- **`case interface:` by subject**: over an `any` or a handle subject it is a
  pointed compile error — those tags name the referent's concrete type and never
  an interface. Over a runtime `Type` subject it is an ordinary category arm,
  claiming the directly reified interface tags under the same first-wins rule.
- Division of labor: the type switch dispatches on CONCRETE types and
  binds typed values; kind-only dispatch also exists as the category match
  on `@typeOf(av)` and as the static `inline match T { … }` fold in
  generic bodies.

#### Inline Type Match (static pruning)

`inline match T { case <category|Type>: … else: … }` over a **bound generic
type param** selects its arm at lower time — the siblings are dropped
whole, exactly like `inline if` branch elimination. Each kind arm may
therefore use kind-specific operations that would not type-check for other
kinds (`x.len` in a slice arm, `x as @Interface` in an interface arm):

```sx
free :: ufcs (a: Allocator, x: $T) {
    inline match T {
        case closure:  { env := @reinterpret(@Closure, x).env; if env != null { a.deallocBytes(env); } }
        case slice:    a.deallocBytes(x.ptr);
        case pointer:  a.deallocBytes(x);
        else:          @error("free expects a closure, a slice or a pointer");
    }
}
```

Arms select in order (a specific type — a name or a composite type expression,
`case ?i64:` — may precede its category);
`else:` matches when nothing else does; with no match and no `else:` a
statement match lowers to nothing (the runtime form's skip-to-merge,
statically), and a match that gives a value is a compile error,
`non-exhaustive match on 'T'`, which names the type no arm matches. A
`@error(…)` arm fires only when SELECTED — the un-selected case is
the target-match discipline. The static classifier mirrors the runtime tag
switch arm for arm, and `case interface:` claims the interface types.
A constraint matches no arm of either classifier. An `inline match` is also
an expression: `s := inline match T { case i64: "int"; else: "other"; };`
takes the value of the selected arm, and only that arm types the match. A
NON-inline type match keeps its runtime tag-switch semantics, except a match
on a binder of the function's own return (see Generic Functions), which
selects its arm as `inline match` does.

A type pattern that writes a binder is a **structural pattern**: it selects
when `T` has the shape it spells, and each binder captures what `T` holds at
its place. `case []$E:` takes a slice and binds its element, `case [3]$E:` an
array of three, `case ?$O:` an optional and its payload, `case *$P:` a pointer
and its pointee, `case Box($B):` an instance of `Box` and its type argument,
`case (R, !$E):` a result list and its error set, and `case $S:` any type. A
capture names a type only in the body of its arm. A name written twice binds
one type: `case ($A) -> A:` takes a callable whose result is its argument's
type. A failed pattern binds nothing, and the next arm is tried. A binder in a pattern takes no bound (`case []$E/Ord:` is an error),
and a pattern that captures through no shape (`case !$E:`) is an error.

A function-type pattern that writes a binder is a **callable pattern**.
`case () -> $U:` selects when `T` satisfies the callable bound
`$F/() -> $U`: `T` is a named function, a lambda (capturing or not), a
`Closure`, or a nominal with a function-type impl. It takes as many arguments
as the pattern passes, each of the type the pattern passes. Each binder takes
its type from `T` as it does from a call argument, so a failable result binds
whole with its channel: `() -> (i64, !E)` binds `U` to `(i64, !E)`, and
`() -> ($U, !$Err)` binds `U` to `i64` and `Err` to `E`. A callable of another
arity or other parameter types does not match. A function-type pattern that
writes no binder (`case () -> i64:`) names one type.

A function whose return is inferred (`-> $R`) takes it from the arm the match
selects. A `return` in an arm that is not selected has no effect on the type:

```sx
resolve :: (x: $T) -> $R {
    inline match T {
        case () -> $U: return x();
        else: return x;
    }
}
resolve(42);       // 42
resolve(|| "hi");  // "hi": R is string, not the lambda
```

### While Loop
```sx
while condition {
  body
}
```
Repeats `body` as long as `condition` is true. `break;` exits the loop. `continue;` skips to the next iteration.
```sx
i := 0;
while i < 10 {
    i += 1;
    if i == 5 { continue; }
    if i == 8 { break; }
    print("{i}\n");
}
```

### For Loop

```sx
for c1, c2, ... in it1, it2, ... { }        // parallel iteration, one capture per iterable
for c1, c2, ... in it1, it2, ... => stmt;   // arrow body — a single statement
```

A `for` header is an optional comma-separated list of **captures**, `in`, and
a comma-separated list of **iterables**, then the body. Each iterable is a
collection (array, slice, string, `List(T)`-like struct) or a range:

```sx
for x in xs { }                     // collection, element capture
for i in 0..n { }                   // range, `end` exclusive; cursor i (i64)
for a in 1..=5 { }                  // `..=` — end inclusive: 1 2 3 4 5
for 0..5 { }                        // no captures — body runs 5 times
for xs { }                          // no captures — body runs xs.len times
for x, i in xs, 0.. { }             // THE index idiom: open range follows along
for x, y in xs, ys { }              // parallel (zip) iteration
for a, b in 1..=5, 0.. { }          // a: 1..5, b: 0..4 (end inferred)
for p, q, k in a4, b4, 100.. { }    // any number of positions
for x in xs => sum += x;            // arrow body
for x in f(n) { }                   // a call iterable is an ordinary call
inline for i in 0..n { }            // comptime unroll; first range bounded
inline for x, i in xs, 0.. { }      // comptime unroll over a PACK: x = the
                                    // concrete i-th element (see "Variadic
                                    // Heterogeneous Type Packs")
inline for T in TYPES { }           // comptime unroll over a `[N]Type` list:
                                    // T is a comptime Type, legal in type
                                    // position (see "Constraints and
                                    // Interfaces" §3)
inline for f in @typeInfo(T).struct.fields { }
                                    // comptime unroll over a type's reflected
                                    // members (`.struct` / `.enum`): f is the
                                    // member record, and `f.type` (a variant's
                                    // `f.payload`) is legal in type position
```

**Range bound markers.** Each side of `..` takes an optional marker — `=`
inclusive, `<` exclusive — with defaults start-inclusive, end-exclusive
(`a..b` ≡ `a=..<b`; `a..=b` is the short end-inclusive spelling):

```sx
for i in 0<..<5 { }       // 1 2 3 4      — both ends exclusive
for i in 0=..=5 { }       // 0 1 2 3 4 5  — both ends inclusive
for i in 0<..=5 { }       // 1 2 3 4 5
for i in 0=..<5 { }       // 0 1 2 3 4    — explicit spelling of `0..5`
for i in 0..<5 { }        // 0 1 2 3 4    — explicit spelling of `0..5`
for x, i in xs, 2<.. { }  // open range with an exclusive start: i = 3, 4, …
```

A marker after the dots (`..=` / `..<`) makes the end expression mandatory;
the open form is `a..` (or `a<..` / `a=..`). The lexemes are single tokens —
no whitespace inside (`0 <..< N` is fine, `0 < ..` is not a range).

**First-iterable-wins.** The FIRST iterable's length drives the loop: a
bounded range runs `end - start` times (`..=`: `end - start + 1`), a
collection runs `len` times. The first iterable must be bounded — an open
range `a..` may only follow it. Every other position simply follows along by
its own cursor; consequences:
- a non-first range's end is **not consulted** (and not evaluated — write
  `start..` for clarity);
- a non-first collection shorter than the first is read **past its length**
  on mismatch — the first iterable is the authoritative one.

**Captures are positional**: they bind one name per iterable, in
order — range positions bind the cursor value (i64), collection positions
bind the element. With nothing to bind, both the captures and `in` are
omitted. Capture names shadow outer bindings, like any inner declaration.
Use `_` to discard a position. An index alongside the elements is written
`for x, i in xs, 0..`.

**A capture may write its type**, `for x: T in xs`. `T` is the ELEMENT
type — what the position yields — and `*` is orthogonal to it:

```sx
for c: View in children { }      // c : View
for *c: View in children { }     // c : *View — the element type is still View
for x, i: i64 in xs, 0.. { }     // a range cursor is i64
for x: struct { a: i64; } in items { }  // a brace group belongs to the type
```

The type is an ordinary `type`, so a brace group in it (`struct { a: i64; }`,
`Pair(struct { a: i64; }, i64)`) belongs to the annotation, not the body.
The annotation restates the type; it never converts. It must name the
element type exactly — a range cursor is `i64` whatever its bounds are
spelled as, and an `inline for` over a pack checks the annotation against
every unrolled element. An `inline for` cursor over a type list binds a
type rather than a value, so it takes no annotation, at module scope as in
a function body.

**The iterables are ordinary expressions.** Nothing in the header is
reserved for captures, so a call iterable is written as it is anywhere else
(`for x in f(n) { }`, `for x, y in zip(a, b) { }`) — no parenthesizing and
no intermediate binding.

**By-value captures are immutable.** This rule is not
specific to for-loop element captures — it holds for *every* by-value
capture binding: the for-loop element and the paired range index
(`for x, i in xs, 0..` — both `x` and `i`), a match-arm payload capture
(`case .circle: |r|`), a `catch` error binding
(`f() catch |e|`), and an `inline for` pack-element alias
(`inline for x in xs`). A capture is a read-only alias into storage the
loop/match/error machinery owns, not a fresh mutable local; a write into
it — the binding itself (`x = v`, `i = 99`, `r = 5.0`, `e = ParseErr.Bad`)
or a member/element of it (`x.n = v`, `x.tags[0] = v`, `--x.n`,
`h.p.n = v`) — is a compile error rather than a silent no-op.
Auto-deref through a pointer field of the copy (`h.p.n`) is refused
with them: the copy has no address to GEP, so it is a member write
through the capture like any other and the recovery is the by-ref
capture (`for *h in holders`). A write that crosses into
pointee memory through the capture reaches the storage BEHIND the copy,
not the copy, and stays allowed: a pointer element (`for p in ptrs
{ p.n = v }`), a deref of a pointer field (`h.p.*.n`), an element of a
slice the capture views (`r[0] = v`). To mutate, copy the capture into a
`:=` local (`v := x; v += 100;`) — the copy is yours to change and
cannot accidentally look like it writes back. To write *through* into
the container, use a for-loop **by-reference** capture (`for *x in xs`,
below) and store via the pointer (`x.* = v`); range positions and
match/catch payloads have no container storage to write back into, so
they are copy-into-a-local only. The diagnostic is shape-aware: only the
for-loop element form suggests `*x`; the storage-less shapes get the
copy-into-a-`:=`-local advice alone. A **function-local `::` constant**
(`c :: 5`) is enforced by the same mechanism — assigning to it is a
compile error with the constant-family message, mirroring module-level
`::` consts. (Rationale: mutating a per-iteration
copy that vanishes at the next iteration is almost always a bug — the
author meant `*x`. This also matches the copy-semantics chosen for the
`xx`-erasure materialization, where a by-value capture is
likewise snapshotted into a fresh temp rather than written back.)

**By-reference capture (`*elem`)** binds the element to a *pointer* into the collection (`*T`) instead of a value — no per-element copy. It GEPs straight into the array/slice backing, so:
- Passing it onward is zero-copy — `f(elem)` where `f` takes `*T` hands over the pointer, not a copy.
- Writes through it land in the original: `elem.* = v` (or `elem.field = v`).
- In a value position the pointer auto-derefs to the element: `elem + 1` reads the value, and `match elem { … }` matches the pointee (a pointer subject matches through the deref). Where a `*T` is expected, the pointer is passed as-is.
- Range positions have no storage — `*` on a range capture is a compile error.
- A fixed-size array is iterated in the storage its expression names: `for *b in h.boxes` writes into `h`'s field. A constant and a by-value capture name no storage a write may reach, so the loop over an array one holds iterates a copy.

```sx
events := plat.pollEvents();        // []Event
for *ev in events {                  // ev : *Event — no copy
    pipeline.dispatchEvent(ev);      // passes the pointer
}
```

The `inline` variant requires a single bounded range with comptime-known
bounds and unrolls the body once per value, binding the cursor as a
compile-time constant (so it can index a pack:
`inline for i in 0..xs.len { xs[i].m() }`).

`break;` exits the loop. `continue;` skips to the next iteration. Both run
the iteration's pending `defer`s first (see Defer).
```sx
arr : [5]i32 = .[1, 2, 3, 4, 5];
for val, ix in arr, 0.. {
    if ix == 2 { continue; }
    print("{}\n", val);
}
```

### Jumps

`return`, `break`, `continue` and `raise` are expressions that produce no
value. A jump stands wherever a value is expected and fits the type expected of
it; a block stays for a branch that does more than jump.

```sx
p    := positive(n) ?? continue;
v    := parse(s) catch |e| return;
size := if known then n else return;    // `size` has the type of `n`
```

The operand of `return` and of `raise` is a whole expression, so
`a ?? return b ?? c` returns `b ?? c`. `return` has no operand where the
expression it stands in ends: before `;`, `,`, `)`, `]`, `}`, a `then`, an
`else`, a range operator, or the `=>` or `{` of a header's body.

The comma list of a multi-return (`return a, b`,
[§Multiple Return Values](#multiple-return-values-bare-paren-return-signature))
belongs to a `return` that opens a statement. Elsewhere a `,` after the operand
belongs to what the `return` stands in, and several values are returned as one
aggregate: `d := divisor(b) ?? return .{ 0, 0 };`.

What an expression would evaluate after a jump in it is not lowered, as the
statements after a jump in a block are not.

### Unreachable

`unreachable` is an expression of the type `noreturn`. The author says that the
program never reaches the place. It stands wherever an expression stands.

```sx
x     := parse("42") catch unreachable;
first := list.first() ?? unreachable;
name  := match k { case .up: "up"; case .down: "down"; else: unreachable; };
```

Where `flags.shield` is on, a program that reaches the place panics there. The
message is `reached unreachable`. With `unreachable` as the right operand of `??`
it is `reached unreachable: null`. As the body of `catch` it is
`reached unreachable: ` and the name of the error, after the trace of the error
where `flags.traces` is on.

Where `flags.shield` is off, the place has no code, and the optimizer takes it as
never reached. What a program does that reaches it all the same is not defined.

A `@run` that reaches the place is a compile error for each value of the flag.

### Closure Literal
```sx
|params| expr
|params| { body }
|params| -> return_type expr
|params|_{ captures } expr
```
Anonymous function — a **lambda**. `|` opens a closure literal
only where a primary starts; after a completed operand it is bitwise OR. `||`
is two `|` tokens around an empty parameter list. A parameter default is an
ordinary expression except that the first `|` on that default's own value spine
closes the parameter list. The value spine is the default's operator spine
together with the trailing expression of an inline `if`, a `catch` body, a
nested `|params| expr` body, `@run`, and `return`. Inside `(…)`, `[…]`, `{…}`,
or an `if` / `while` / `for` / `match` header, `|` is bitwise OR — so a
bitwise-OR default is parenthesized (`|x: i64 = (a | b)|`), while
`|x: i64 = mask(a | b)|` and `|x: i64 = if a | b { 1 } else { 0 }|` need
nothing. Parameters take the same
forms a named function's do — `$` generic type params, `..` variadic params —
and the return type annotation is optional. A closure literal may not open an
expression statement: bind it, pass it, or `return` it. In a value position — a
block tail, an `if` branch, a `match` arm — it is parenthesized.

**A body is sealed, and `_{ … }` is what it captures.** The body reads its own
parameters, its own locals, and module-level names; an enclosing function's
local, parameter, or local `::` const it reaches only through an **env** written
directly after the parameter list — `_{ field, *field, field = expr, … }`, before the
optional `-> R` and before the body. `_{` is one token, legal in that position only:
`_ {` with a space is an identifier and a brace, and `.{ … }` is a struct
literal. Every field is named — `n` alone is the copy `n = n`, exactly as a
struct literal's shorthand field, `*n` is the pointer `n = *n`, which takes one
name only, and there are no positional fields. Each holds
the expression evaluated where the literal is written, and the body names the
field. A pack is spread explicitly — `_{ args = .{..args} }` binds a tuple,
while `_{ args = args }` is an error.

```sx
n := 5;
inc := |x: i64|_{ n } x + n;                  // env field `n`, a copy of `n`
mul := |x: i64|_{ k = n * 2 } -> i64 x * k;   // env, then the return type
mix := |x: i64|_{ n, k = n * 2 } x + n + k;   // both forms in one env
ref := |x: i64|_{ *n } x + n.*;               // `n = *n`: field `n` is `*i64`
odd := |x: i64|_{ x + 1 } x;                  // error: a field is `n`, `*n` or `n = expr`
bad := |x: i64| x + n;                        // error: 'n' is not in scope
```

A nested literal is sealed against its enclosing literal the same way — the
inner env reads the outer one's field, and each level names what it takes:

```sx
outer := |x: i64|_{ n } {
    step := |y: i64|_{ n } y + n;
    step(x);
};
```

Two brace forms carry the same `|…|` spelling as a **header** right after their
`{`: a call's [trailing block](#trailing-blocks), whose header is its parameter
list, and a [self-trailing](#struct-literals) `.{ … }`, whose header names the
value pointer. No other `{` takes a header — there a `|` opens a statement and
is refused.

```sx
pump := || { print("tick\n"); };                // empty env
add : Closure(i64, i64) -> i64 = |a, b| a + b;  // params typed from the target
```

With a return type annotation the body follows the type directly, so a bare
body that opens with `.` continues the type's qualified path (`-> Pol .a`
reads the type `Pol.a`): write such a body as a block (`-> Pol { .a }`).

### Closures

A lambda's value is the env struct it named, and nothing
else. That type is **unique** to the literal, is written only through a binder —
`$F/(…) -> R` in a parameter or a return — or returned by a function with no
return annotation, and carries no pointer: an empty env is a zero-sized value,
and a two-field env is those two fields.

`Closure(…) -> R` is the **erased** form of a callable — a fat pointer
`{ fnPtr, env }` (16 bytes), against a bare function pointer's 8. A unique
lambda becomes one through [`mem.closure`](#persisting--memclosure), which is where the
env's storage is decided.

#### Closure Type
```sx
Closure(param_types) -> R     // e.g. Closure(i32, i32) -> i32
Closure(param_types)          // void return: Closure(i64) -> void
?Closure(i32) -> i32          // optional closure (null = none)
Closure(..Ts) -> R            // pack-expanded params (see Variadic Heterogeneous Type Packs)
```

`closure` is an ordinary identifier, and `Closure(` is a type constructor in type
position only.

#### Unique Lambda Types
```sx
offset := 50;
f := |x: i32|_{ offset } -> i32 x + offset;   // env field `offset`
g := |x: i32|_{ offset } -> i32 {
    if x < 0 { return 0; }
    return x + offset;
};

run :: (h: $F/(i32) -> i32, x: i32) -> i32 { h(x) }
run(f, 10);
```

A unique lambda is storage like any other value, so a **copy forks**: the copy
carries its own env fields and the two run independently. Sharing one env is a
pointer — `*$F/(i32) -> i32`. An erased `Closure` is the other way round: its
`{ fnPtr, env }` copies **alias** the one env the pointer names.

**Captures are by value.** A field holds the value the capture expression had
where the literal is written; assigning the outer name afterwards changes
nothing.
```sx
n := 10;
f := |x: i64|_{ n } -> i64 x + n;
n = 999;
print("{}\n", f(5));  // 15
```
A pointer field reaches the outer name itself:
```sx
bump := ||_{ *n } { n.* += 1; };
bump();
print("{}\n", n);     // 1000
```

#### Calling Closures
Every callable is called with the same syntax:
```sx
result := f(10);
```
A unique lambda is monomorphized with its env as the receiver, a function pointer
calls directly, a `Closure` prepends the env pointer and calls indirectly through
`fnPtr`, and a callable nominal calls its `impl`'s `call`.

#### Auto-Promotion
A **function** and an **empty-env** lambda promote to `Closure` where one is
expected and the signatures agree. Neither allocates. A function the source names
there gets a static thunk that ignores the env parameter, and the env word is
null. A function-pointer value is its own env word: the thunk of its signature
calls the pointer the env holds.
```sx
double :: (x: i32) -> i32 { return x * 2; }
apply :: (f: Closure(i32) -> i32, x: i32) -> i32 { return f(x); }
via :: (f: $F/(i32) -> i32, x: i32) -> i32 { return apply(f, x); }
apply(double, 10);          // static thunk, null env
via(double, 10);            // F is '(i32) -> i32': the pointer is the env word
apply(|x: i32| x * 3, 10);  // empty env — same thunk shape as 'double'
```

A **capturing** lambda does not promote. Its env has to live somewhere and a
`Closure` slot does not say where, so the store is an error that names the fix:
```sx
h : Closure(i64) -> i64 = |x|_{ n } x + n;
```
```
error: a capturing lambda does not erase to 'Closure(i64) -> i64' — its
       environment has no home here
help: persist it with 'mem.closure(f)', or 'mem.closure(f, alloc)' to choose the
      allocator; a pointer to it ('*f') erases by borrowing
```

A **pointer** to a capturing lambda does erase: `*f` is the env's address, so
the pair is `{ fnPtr, *f }` and nothing is allocated. Taking the address is
what states that the referent outlives the `Closure`; the signatures must
agree, and the lambda value itself still does not promote.
```sx
n := 41;
f := ||_{ n } print("{}\n", n + 1);
keep :: (h: Closure()) -> Closure() => h;
h := keep(*f);      // borrows f's env; valid while f is
```

#### Persisting — `mem.closure`
`mem.closure` is an ordinary `std/mem.sx` function over a callable-bound binder:
```sx
mem :: scope {
    closure :: (f: $F/(..$A) -> $R, alloc: Allocator = context.allocator) -> Closure(..A) -> R {
        inline match F {
            case closure: return f;
            else: {
                p := mem.make(alloc, @envOf(f));
                return .{ fnPtr = @callPtr(F), env = p };
            }
        }
    }
}
```

- `@envType(F)` is the env type, `@envOf(f)` the `@Init` `make` writes, and
  `@callPtr(F)` the trampoline `(env: *void, params…) -> R`. A callable value
  IS its env — a unique lambda is its env struct, an `impl (sig) for T` nominal
  its own state, a bare function its pointer word — so `@envType(F)` is `F` and
  a nominal and a bare function get a trampoline synthesized around it. All
  three refuse a `Closure`, which carries an env rather than being one.
- A `Closure` argument is returned unchanged, so `mem.closure` composes.
- An empty env is zero-sized. `make`/`create` of a 0-sized T return null
  without calling the allocator; `make` does not write a null dest;
  `deallocBytes(null)` is a no-op.
  `p := mem.make(alloc, @envOf(f))` is null for a 0-sized env, so an erased empty
  lambda carries a null env word and funds nothing.
- `mem.free(alloc, cl)` releases the env through the allocator that funded it.
  It is only for a `Closure` whose env `mem.closure` allocated (see Memory).

#### Factory Functions
A factory either returns the unique lambda or erases it, and the return type says
which:
```sx
makeAdder :: (n: i64) -> $F/(i64) -> i64 { return |x|_{ n } x + n; }
add5 := makeAdder(5);                  // the env itself — no heap
print("{}\n", add5(100));              // 105

makeHandler :: (n: i64) -> Closure(i64) -> i64 {
    return mem.closure(|x: i64|_{ n } x + n);   // env on context.allocator
}
```

`$F` on `makeAdder` is the return binder in Generic Functions: the body fixes F
(here the literal's unique type). A body returns one type — one literal on two
paths is one type; two literals are two types and cannot both be the return. The
caller binds the value (`add5 := makeAdder(5)`) and does not spell F; a later
signature names the unique by introducing its own binder (`apply(add5, 1)`,
`mem.closure(add5)`).

A slot written with no binder — a field, an array element, an interface method's
parameter — is a `Closure`, so anything capturing that reaches it goes through
`mem.closure` first.

#### Optional Closures
`?Closure` is supported for nullable callbacks. Uses `fnPtr == null` as the none sentinel (zero overhead — same layout as `Closure`).
```sx
Button :: struct {
    label: string;
    onClick: ?Closure(i64) -> void;
}
btn := Button{label = "OK", onClick = null };
btnId := 7;
btn.onClick = mem.closure(|x: i64|_{ id = btnId } print("{} {}\n", id, x));
if handler := btn.onClick {
    handler(1);
}
```

#### Memory
A `|…|` literal allocates nothing: its env is the value, living wherever the
binding, parameter, or temporary lives. Heap enters at `mem.closure(f, alloc)` and
only there, defaulting to `context.allocator` — the compiler initializes
`context` with the default `mem.SystemAllocator` (malloc/free wrapper) at the start of `main()`, and
`push Context` overrides it. An auto-promoted function or empty lambda funds
nothing.
```sx
base  := 10;
arena := mem.Arena.init(4096);
f  := |x: i64|_{ base } -> i64 x + base;   // env in f's storage
cb := mem.closure(f, arena);                   // env copied into the arena
```

A `Closure` owns its env only when `mem.closure` allocated it, from a callable
that was not a `Closure`. `mem.free` is for that `Closure` alone. Any other
`Closure` owns no env: the env word of a promoted function or empty lambda is
null, the env word of a promoted function-pointer value is the code address, and
the env word of `*f` is the address of `f`. `mem.free` on such a `Closure`, also
after `mem.closure` passed it through, is undefined behavior.

### Function Call
```sx
callee(args)
```
```sx
compute(6)
print("hello")
```
A call evaluates its callee before its arguments, and its arguments in an
unspecified order.

### Named Arguments
```sx
callee(positional..., name = value, ...)
```
Call-site sugar over positional parameters. Names are **not** part of a
function's identity (no Swift-style labels, nothing to overload on); a named
argument binds a value to a declared parameter name, and the spelling matches
struct literals exactly (`name = value` — the argument slot is free because
assignment is statement-only).

```sx
scaffold :: (topBar: ?Closure() = null, fab: ?Closure() = null, content: $F/() -> void) { ... }

scaffold(content = chatList);                         // reach past defaults by name
scaffold(topBar = toolbar, content = chatList);       // any order among named
scaffold(chatListClosure, fab = fabButton);           // positional, then named
```

- **Order**: positional arguments first, then named ones. A positional
  argument after a named one is an error ("positional argument after a named
  argument — name it or move it before the named arguments").
- **Binding**: a named argument binds by the callee's declared parameter
  name; named arguments may appear in any order among themselves. Each
  parameter binds **at most once** — naming a parameter a positional argument
  already filled is the duplicate-binding error.
- **Defaults become reachable anywhere**: a named argument can skip any
  defaulted parameter, including ones in the middle of the list. Purely
  positional calls keep the existing rule — only a *trailing* run of
  defaulted parameters may be omitted.
- **Positional-only zones**: three parameter kinds never bind by name —
  closure-typed *values'* parameters (`Closure(i64) -> i64` declares types,
  not names), variadic tails, and comptime `$` parameters (bound by the
  type/value argument machinery). Naming one is an error.
- **Unknown / missing names**: an unknown argument name is an error with a
  did-you-mean suggestion; missing required parameters are reported by name.

UFCS calls compose: the receiver binds the FIRST parameter positionally, and
named arguments may bind the rest (`buf.writeAll(data, flush = true)`). A
ufcs **alias** resolves names against the *target* function's declared
parameter names. Extern functions accept named arguments when their
declaration declares parameter names.

Parameter names are **public API** under this feature: renaming a parameter
breaks named call sites. Treat parameter renames in published modules as
breaking changes.

### Trailing Blocks
```sx
callee(args) { body }
```
A block after a call's closing `)` passes the block as a **closure literal
bound to the callee's last declared parameter**. The equivalence is
definitional — every other rule (duplicates, defaults, evaluation order)
follows from it; the block is not a special argument kind:

```sx
vstack :: (gap: f32, content: $F/() -> void) { … }

vstack(8.0) { text("a"); text("b"); };
// ≡
vstack(8.0, content = || { text("a"); text("b"); });

each(items) { |x| print("{}\n", x); };
// ≡
each(items, |x| { print("{}\n", x); });

scaffold(topBar = toolbar) { chatList(); };    // named slots + trailing block
scaffold() { chatList(); };                    // defaults skipped, block binds `content`
```

- **Binding**: the block binds the last declared parameter, which must be
  non-variadic and carry either a **function-type bound** (`$F/(…) -> R`) or a
  **build block** bound, which gives the same source block a second meaning (see
  [`@BuildBlock(P)`](#buildblockp)). A `Closure` parameter takes no trailing
  block — erasing one is an allocation, and it is written where it is paid, as
  `f(mem.closure(|…| …))`. Otherwise a targeted error names the parameter ("'f'
  cannot take a trailing block — its last parameter 'x' is neither
  `$F/(…) -> R` nor `@BuildBlock`", or "… its last parameter '..xs' is
  variadic").
- **One block**: at most one trailing block per call. Other closure
  arguments are named args or ordinary positional slots.
- **Header**: a `|params|` header directly after the `{` declares the closure's
  parameters, spelled exactly as a `|…|` closure literal spells them
  (annotations and defaults included), and an `_{ … }` env follows the header the
  same way. Without a header the block is `|| { body }`. An empty `| |` is a
  header with zero parameters. The header's arity must match the parameter's
  function type, and a build block takes no header — it is replayed against a
  sink, never called.
- **Sealed like any literal**: the body reads an enclosing local only through its
  env, so capturing means writing the header —
  `each(items) { |x|_{ n } print("{}\n", x + n); };`, and
  `vstack(8.0) { | |_{ n } text(n); };` where there are no parameters.
- **Juxtaposition**: `expr { … }` is two adjacent expressions, and one node
  carries both readings until **types** settle it. A head that names a type —
  a bare or qualified name, a type application, a generic type constructor, a
  `-> Type` function — constructs (`Label { text = "x" }`, `List(Move){}`,
  `Buf(16){}`, `p.Slot(i64){}`); every other call fuses its block onto the last
  declared parameter (`vstack(8.0) { … }`, `run(2) {}`, `render(*screen) {}`).
  Body shape decides nothing. Anything else takes no block at all.
- **Header on a construction**: a construction takes no `|…|` header — that
  header belongs to a block that becomes a closure. A positional aggregate
  element that is a closure is parenthesized: `Box(Closure(i64)){ (|x| x), }`.
- **Does not stack**: a juxtaposition is not itself a head, so
  `T { fields } { stmts }` is not one form. Written with the `;` it is the
  construction and then an ordinary scope; written without, the report names
  the missing terminator.
- **Header position**: a statement header — `if`, `while`, `for`, `match`,
  `push` — reserves the brace group written at its own `{` `(` `[` depth, so
  there `{` terminates the header and opens the statement body; bind the
  closure explicitly. Inside a group opened after the header began, the form
  is ordinary: `push .{ b = Box(i64){ 1 } } { … }`,
  `for x in .[ Label { text = "a" } ] { … }`.
- **Named aggregates in headers**: a named aggregate that ends a header
  expression must be parenthesized so the statement body keeps its `{`:
  `if (Button{ label = "x" }.ready) { … }`. A tail written on the header spine
  is at the header's own depth and takes the same parentheses — after `try`,
  `catch`, `@run`, or a bare closure body:
  `if (mk() catch |e| Pt { x = 0 }).x == 1 { … }`. Push is different — named
  aggregates are legal in the context expr and the following brace is the push
  body: `push Context{ io = myIo } { … }`. Idiomatic: `push .{ … } { … }`.
- **`return` is local**: a `return` inside the block returns from the
  closure, never from the enclosing function (no non-local return).
- **Chain continuation**: after the block's closing `}`, **dot-led** postfix
  continues the chain — member access, UFCS call, and `as T` cast all apply to
  the call's result: `f(x) { … }.modifier()`, `emit.column(4) { … }.emit();`.
  The `.` may sit on the next line. Only `.` continues the postfix chain; infix
  reads on past the `}` like after any other value (`f() { … } + x` is an add).
  A chained call may take its own block, each one re-applying this rule:
  `f() { … }.map() { … }`.
- **Duplicate with a named argument**: a trailing block binds the last
  parameter, so also naming that parameter is the duplicate-binding error
  ("parameter 'content' is bound both by a named argument and by the
  trailing block").

No `inline` keyword exists or is needed: neither parameter kind allocates. A
block bound through a function-type bound passes its env by value, monomorphized
into the callee; a block bound to a **build block** parameter carries the frame
by reference and is replayed against a sink — that is the difference the two
parameter kinds buy ([`@BuildBlock(P)`](#buildblockp)).

### UFCS (Uniform Function Call Syntax)
```sx
object.func(args)    // equivalent to func(object, args) — for OPT-IN functions
```
Free-function dot-calls are **opt-in**: a plain function never dispatches
via dot. The `ufcs` keyword opts a function in, with two spellings —
marking the function itself, or declaring a (renaming) alias:

```sx
create  :: (x: i32) -> void {}        // plain — NOT dot-callable
create2 :: ufcs (x: i32) -> void {}   // ufcs-marked — dot-callable
create3 :: ufcs create;               // ufcs alias — dot-callable

f : i32 = 4;
f.create();    // error: 'create' is not a ufcs function (help: call it
               //   directly, or declare it `create :: ufcs (...)`)
f.create2();   // works — calls create2(f)
f.create3();   // works — calls create(f) through the alias
create2(f);    // a ufcs fn is still an ordinary fn: direct calls work
create(f);     // a plain fn is callable only this way
```

When `object.func(args)` names an opted-in function and `func` is not a
field or method of `object`'s type, the compiler rewrites the call to
`func(object, args)`. Fields and methods take priority over ufcs
functions; an interface-typed receiver dispatches its own MEMBERS first and
falls through to ufcs functions only for non-members
(`context.allocator.create(Session)` after `..mem;` — `create` takes the
handle as its first parameter).

UFCS works with pointer receivers (auto-deref, and auto address-of when
the first param is `*T` and the receiver is a value; a receiver rooted at a
`::` constant is refused there) and with **generic** functions — the receiver
participates in `$T` binding and the call monomorphizes exactly like the
direct spelling:

```sx
firstOf :: ufcs (xs: []$T) -> T { xs[0] }

xs.firstOf();       // dot — binds $T from the receiver
firstOf(xs);        // direct
```

#### UFCS Aliases
The alias form decouples the method name from the function name —
useful when the bare name reads poorly in dot position:
```sx
arenaAlloc :: (arena: *mem.Arena, size: i64) -> *void { ... }
alloc :: ufcs arenaAlloc;

myArena.alloc(42);        // calls arenaAlloc(myArena, 42)
alloc(myArena, 42);       // also works as a direct call
```

This avoids the naming redundancy of `myArena.arenaAlloc(42)`.

### Field Access
```sx
object.field
```
Used for module access (`std.print`) and struct member access.

### Enum Literal
```sx
.variantName
```
The enum type is inferred from context (expected type from declaration or parameter).

---

## 5. Statements

Statements are terminated by `;` (§1
[Spacing and terminators](#spacing-and-terminators)). A statement that IS a block ends
at its `}` instead, and the last expression or declaration before a `}` may drop
its terminator.

- **Declaration**: `name :: value;` / `name := value;`
- **Assignment**: `name = value;` / `name += value;` (and other compound assignments). Also supports field targets: `obj.field = value;`. A compound assignment `x op= v` converts `v` to `x`'s type as `x = v` does, a scalar `v` to a vector `x`'s lane type, then applies `op`: with `x : i64`, `x += 2.0` adds `2` and `x += 2.5` is refused.
- **Multi-target assignment**: `a, b = b, a;` — all RHS values are evaluated before any stores, enabling swaps without temporaries. Target count must equal value count. Only plain `=` is supported (no compound operators). Each target must be a valid lvalue (variable, field, index, dereference).
- **Expression statement**: `expr;` — evaluates the expression (last in a block = return value). A value that goes nowhere has no target: the type the enclosing block hands back types nothing in it. In a function or a closure that returns an open set `S`, `?S` or `(S, !E)`, an expression statement of type `S` or of a member of `S` is a compile error: only the last expression is returned, so the value is lost. `_ = expr;` drops it. A statement of a [build block](#buildblockp) and `try expr;` are not such a statement.
- **Jump**: a jump ([§Jumps](#jumps)) as an expression statement. `return expr;` returns from the enclosing function with the given value, and `return;` returns void. `break;` exits a match arm or a loop. `continue;` skips to the next iteration of a loop. `raise expr;` fails the enclosing failable body ([§12](#raise)).
- **Defer**: `defer expr;` — defers execution of `expr` until the enclosing block exits (LIFO order)
- **Push**: `push expr { body }` — scoped context override (see below)

### `push` Statement and Implicit `context`

The `push` statement installs a new implicit context for the duration of a block. The context is CALL-CARRIED (a hidden `*Context` parameter threaded through every sx call, never a global): `push` allocates the new Context on the pushing frame's stack, and the body — including every function it calls — reads through it. On exit the previous context is back in force.

```sx
push .{ allocator = arena.allocator(), logger = *myLogger } {
    handle(client);   // inside here, `context` has the new value
}
// context is restored to its previous value here
```

A `push .{ ... }` literal is spread+patch: fields the literal does NOT name are inherited from the ambient context (never zero-initialized); the named fields are overwritten. Pushing a whole `Context` VALUE (`push someCtx { … }`) stores it as-is — seed it from `context` first to inherit.

**`Context` struct** — assembled PER PROGRAM, 100% from `@context.extend` declarations. The struct itself is declared EMPTY in `modules/std/core.sx` (the declaration doubles as the implicit-context mode marker); the stdlib's own capabilities are ordinary declarations in their owning modules:
```sx
// std/mem.sx
mem :: scope {
    kAllocator : SystemAllocator = .{};
    @context.extend allocator: Allocator = kAllocator;
}

// std/io.sx: a hosted target. A target with no OS (`.none`, `.sox`, `.uefi`)
// has `kIo : SystemIo`, whose slots panic.
io :: scope {
    threaded : Threaded = .{};
    @context.extend io: Io = threaded;
}

// std/core.sx
@context.extend panic: PanicFn = defaultPanic;

// std/trace.sx: the frames of an error on its way up (§12 Return traces)
trace :: scope {
    @context.extend errorFrames: ?*Ring = null;
}
```
Before any `push`, code runs under `kDefaultContext`, a static constant holding every field's folded default. An interface-typed default like the two above is the handle over the named instance global — a BORROW: the constant's ctx word is the global's real address, never null (null ctx is the `?I` absent sentinel). The same fold works for any user global (`fallback : Allocator = myImplGlobal;` — no `xx` needed, the declared type states the coercion), and a module-scope global is the only operand it accepts (see Constraints and Interfaces §6.6). Threads and fibers inherit by snapshotting the spawner's whole context value, with an `errorFrames` ring of their own.

`push` and `context` require the `Context` type to be declared (import `std.sx` or any module that imports it). In a build without it, both error — and the diagnostic enumerates the program's registered `@context.extend` fields with their declaring modules, so the demand is traceable.

#### `context` in a static initializer

A module-scope global's initializer and an `@context.extend` default are evaluated before `main` runs, where no `push` is in force: `context` there is the default context, and a read of it is the compile-time constant its field's default folds to. A field default is evaluated where its struct is instantiated, so a struct that defaults a field from `context` is a module-scope value:

```sx
Container :: struct {
    allocator: Allocator = context.allocator;
}

cache : Container = .{};   // the default context's allocator, whatever is pushed where `cache` is used

main :: () {
    scratch : Container = .{};   // the allocator in force here
}
```

An `@context.extend` default whose value depends on itself through `context` is a compile error: `the default of context field 'x' depends on itself`. A `::` constant's initializer is not a static initializer: `context` in it is a runtime read ([Struct Constants](#struct-constants), [Array Constants](#array-constants)).

### `@context.extend` — extending the Context

Any module — stdlib or user — can declare a field the program's Context carries:

```sx
@context.extend ui: *Ui = null;      // bare nullable pointer — the default idiom
@context.extend frameStats: FrameStats = .{};
```

`?*Ui` works too and opts the field into checked nullability (consumers must
prove presence before use); the bare spelling keeps null as an unchecked
sentinel, per the pointer contract.

- **Placement**: `@context.extend <name> : <type> = <default> ;` is a file-top-level or scope-body declaration (§9). A branch that is not selected declares no field; while such a driver is undecided the Context is not final, and comptime that reads it waits (§6.9 scheduling).
- **Assembly**: the compiler assembles the program's `Context` from every declaration in the compilation — there is no builtin prefix — in a deterministic order (sorted by declaring module path, then field name). Field offsets are program-specific — never rely on them across programs.
- **Access is global and unconditional**: after assembly, `context.field` works in ANY module of the program with no import requirement. Imports gate existence only (an uncompiled module contributes nothing); there is no per-source scoping of context fields.
- **One flat namespace, loud collisions**: two declarations with the same field name (or colliding with a builtin field) are a hard compile error naming both declaration sites.
- **Defaults are mandatory and comptime-evaluable**: a declaration without a default — or with one that doesn't fold to a compile-time constant — is a compile error; the default context must be constructible before `main` runs. Defaults fold into `kDefaultContext`. An interface-typed field's default folds to the handle over a named module-scope global; any other initializer is refused there (see Constraints and Interfaces §6.6). A function-typed field's default can name a function of that signature, and folds to its address. `*T = null` is the idiom for pointer fields (`?*T = null` where checked absence is wanted); the root `push` in `main` is the idiom for wiring real values.
- **`push` semantics**: added fields patch exactly like builtin ones.
- **Comptime**: `@run` bodies execute under a VM-LOCAL copy of the assembled default context (see Constraints and Interfaces, compile-time execution): an added field's default is readable at comptime; interface-typed fields reference VM-owned instances whose mutations are execution-local and discarded — comptime code cannot mutate globals (the VM reads globals into VM-local copies and never writes back).
- **Cost guideline** (not enforced): reads are a constant-offset load and calls share the pusher's slot — the only growth cost is the spread-copy at `push` (and the per-fiber snapshot). Prefer one POINTER per concern (`*Ui`, `*Logger`) over fat inline values; a 2 KB inline field makes every push a 2 KB memcpy. Small inline value fields are fine.

There is no untyped escape slot: a module that wants to carry a payload declares its own typed field (`@context.extend logger: *Logger = null;`).

---

## 6. Blocks, Scoping, and Implicit Returns

A block `{ ... }` contains zero or more statements. The last expression in a block is its value (implicit return).

In function bodies, the last expression becomes the return value:
```sx
compute :: (x: i32) -> i32 {
  x * x;   // this is returned
}
```

### Scope Blocks

Bare blocks can be used as statements to introduce a new lexical scope. Variables declared inside a scope block are local to that block. No trailing `;` is required.

```sx
main :: () {
  x := 42;
  {
    x := 6;                        // shadows outer x
    print("inner: {x}"); // prints 6
  }
  print("outer: {x}");   // prints 42
}
```

### Variable Shadowing

A variable declaration (`name :=`) inside an inner scope shadows any variable with the same name from outer scopes. The outer variable is restored when the inner scope exits.

### Defer

`defer expr;` schedules `expr` to execute when the enclosing scope block exits. Multiple defers in the same scope execute in reverse order (LIFO).

```sx
{
  defer print("second");
  defer print("first");
}
// prints: first, then second
```

`break` and `continue` exit the loop body's scope: the iteration's pending
defers run (LIFO, including entries from nested blocks between the loop and
the jump) before control transfers — exactly as on the fall-through end of an
iteration. `return` runs all pending defers of the function. A `break` or
`continue` outside a loop is a compile-time error.

---

## 7. Intrinsics

An **intrinsic** is a declaration whose implementation lives in the compiler.

An intrinsic is an `@` name written as its signature alone; the sigil is the
marker:

```sx
@buildOptions :: () -> *@BuildOptions;
@volatileLoad :: ($T: Type, address: *T) -> T;
```

The declaration takes no body — no brace block, no `=> expr` — and no `abi`,
linkage, `ufcs`, or accessor modifier.

A bodyless signature inside the body of an `@` struct declares an intrinsic
**method**. The type's sigil covers its members: the registry identity is
`@Type.member`, and a call addresses the member by name (`handle.member(…)`).

An intrinsic binds to the compiler's registry by **(module, name)** — the
declaring module is part of its identity. `@sizeOf` is an intrinsic because
`modules/std/core.sx` declares it, not because the name is magic; the same
spelling in another module names an ordinary function and is rejected:

```sx
@sizeOf :: ($T: Type) -> i64;   // ERROR outside std/core.sx: '@sizeOf' is
                                // declared by modules/std/core.sx
```

An `@` name is gated twice over — the intrinsic registry answers for the
implementation, the `@` namespace (§Lexical Structure) for the sigil — so a
misplaced declaration draws one diagnostic from each.

A name the registry does not carry (`unknown intrinsic 'foo'`) or a wrong
parameter count is a compile-time error at the declaration itself — never a
fallback to a runtime symbol lookup.

Each intrinsic is dispatched one of three ways. Most are handled at **lowering** —
folded to a constant (`@sizeOf`, `@alignOf`), or lowered to dedicated IR ops
(the atomics). Two — `@typeName` and `@typeInfo` — are
**dual**: folded at lowering when the type argument is statically resolvable, and
serviced by the comptime evaluator when it is only known at evaluation time. The
compiler-API surface (`@rawIntern`, `@rawFindType`, `@buildOptions`, `@onBuild`, …) is
**evaluate**: the comptime evaluator services it and there is no runtime form at
all. Calling one from the runtime call graph is a compile-time error that prints
the path from the root that reached it.

Dispatch is not the same as stage-availability. `@mathSqrt` and `@atomicLoad` are both
lowered. The evaluator interprets the atomic ops, and evaluates the `call_builtin`
that `@mathSqrt` lowers to, so `@run math.sqrt(x)` is a compile-time constant.

Language primitives are **not** intrinsics: `string`, `@Vector`, `@Array` and
`@Slice` are resolved by name by the type system like `int` / `bool` / `f64`.

### Staging: functions belong to no stage

An ordinary sx function is **stage-polymorphic**. Nothing in a declaration says
whether it runs at compile time or at runtime; what decides is **reachability**.

- **Compile-time roots**: `@run`, type construction, `@insert`, module-scope
  `inline if` / `inline match` / `inline for`, and a build callback registered
  with `@onBuild`. A `::` whose initializer is a call is not a compile-time
  root.
- **Runtime roots**: `main`, exported definitions, and anything named by global
  data (an interface vtable, an open set's tag table, the default `Context`).
  Comptime not entangled with conformance runs after the declaration space is
  final (see Constraints and Interfaces, compile-time execution).

A function reached from the compile-time roots is evaluated by the comptime
evaluator. A function reached from the runtime roots is emitted into the binary.
A function reached from **both** does both, and must agree with itself:

```sx
shared :: (n: i64) -> i64 { return n * 2 + @sizeOf(P); }

CT :: @run shared(10);          // evaluated by the comptime evaluator
main :: () { rt := shared(10); } // and emitted into the binary
```

Two consequences follow, and neither needs an annotation:

- A function nothing runtime-reachable calls is **not emitted**. This is what
  keeps a build callback out of the binary — not its signature, and not an
  ABI marker.
- Calling an `evaluate`-only intrinsic from the runtime graph is an error,
  reported with the path from the root that reached it:

```
error: 'intern' runs only at compile time — it cannot be called from the
       runtime call graph (use it inside @run or a comptime '::')
  reached from the runtime graph:
    main
    -> alpha
    -> beta
    -> intern   (compile-time only)
```

### I/O
- `print(fmt: string, ..args: []any)` — formatted print. Parses `{}` and `{:spec}` placeholders in the format string and substitutes arguments (`format` uses the same placeholders and returns an owned string from `context.allocator`). When all argument types are statically known, the compiler specializes the call at compile time (no `any` boxing).
- `{}` writes a float as the fewest digits that read back as it, an `f32` among the `f32`s: `2.0`, `0.1`, `123.45`, and `1e30` or `1.2e-7` for an integer of more than seventeen digits or a value below `0.000001`. A NaN is `nan` and an infinity `inf` or `-inf`. `json` writes a finite float as the same text.
- `{:spec}` formats numeric arguments with grammar `[,][.N][f|%]` (`{:}` is `{}`). `,` inserts thousands commas in the integer part (`{:,}` keeps the default rendering). `f` writes fixed decimal places with exact round-half-to-even rounding from the binary value (`N` defaults to 6, up to 1,000,000, and `.N` requires `f` or `%`). `%` multiplies a float by `100.0` in `f64` (widening `f32` first) and an integer by 100 exactly, formats the result with `f` rules, and appends `%` (an overflowing float product writes `inf%` or `-inf%`, and a NaN writes `nan%`). A malformed specifier or a non-numeric static argument is a compile error, and a non-numeric `any` panics at runtime. `Writer` exposes the same renderers as `writeGrouped(w, val)`, `writeFixed(w, val, prec, grouped = false)`, and `writePercent(w, val, prec, grouped = false)`.

### Math
- `modules/std/math.sx` (`math :: scope`, explicit import) provides scalar/vector math and 3D linear algebra:
  - Hardware-backed LLVM intrinsics (`f32`, `f64`, and float `@Vector`; `math.abs` also accepts signed integers and signed-int vectors via `llvm.abs`; matching `@run` comptime evaluation for scalars and vectors): `math.sqrt`, `math.abs`, `math.floor`, `math.ceil`, `math.trunc`, `math.round`, `math.copySign`, `math.fma`.
  - Overflow-detecting, checked, and saturating integer arithmetic (hardware LLVM intrinsics `llvm.{s,u}{add,sub,mul}.with.overflow` and `llvm.{s,u}{add,sub}.sat`, with matching `@run` comptime evaluation for scalars and vectors): `math.addOverflow`, `math.subOverflow`, `math.mulOverflow` (return `(T, bool)` wrapping result + overflow flag), `math.checkedAdd`, `math.checkedSub`, `math.checkedMul` (return `(T, !MathError)`, raising `.Overflow` on overflow), `math.saturatingAdd`, `math.saturatingSub` (clamp to `[T.min, T.max]`; accept scalar integers and integer `@Vector(N, T)`), and `math.saturatingMul` (scalar integers).
  - Checked integer conversion: `math.checkedCast` ([§Type Conversions](#type-conversions)). `math.MathError :: error { Overflow; OutOfRange }` is the error set of the checked operations.
  - Transcendentals: `math.sin`, `math.cos`, `math.tan`, `math.asin`, `math.acos`, `math.atan`, `math.atan2`, `math.exp`, `math.exp2`, `math.log`, `math.log2`, `math.log10`, `math.pow`, `math.hypot`, `math.toRadians`, `math.toDegrees`.
  - IEEE-754 classification & generic helpers: `math.isNaN`, `math.isInf`, `math.isFinite`, `math.min`, `math.max`, `math.clamp`, `math.lerp`, `math.sign`, plus untyped constants `math.PI`, `math.TAU`, `math.E`, `math.SQRT2`, `math.DEG2RAD`, `math.RAD2DEG`.
  - Linear algebra: `math.Vec2`, `math.Vec3`, `math.Vec4`, `math.Quat`, `math.Mat4` (with `at`/`set`/`row`/`col`/`fromRows`/`fromCols`/`transpose`/`toRowMajor`/`fromRowMajor`, SIMD `mul`, `lookAt`), and `math.ClipSpace` (`OPENGL`, `ZERO_TO_ONE`, `REVERSE_Z`, `VULKAN`) passed to `Mat4.ortho` and `Mat4.perspective`.

### Memory
- `modules/std/c.sx` provides the raw libc symbols `c.malloc`, `c.free`, `c.memcpy`, `c.memmove`, `c.memset`, `c.memcmp`, and `c.posix_memalign` (`c._aligned_malloc` and `c._aligned_free` on Windows). Sx code copies, fills and compares bytes with `@memcpy`, `@memmove`, `@memset` and `@memcmp`.
- `modules/std/mem.sx` (`mem :: scope`) provides allocators (`SystemAllocator` and its global `kAllocator`, `Arena`, `LocalArena`, `BufAlloc`, `TrackingAllocator`, `create`, `make`, `alloc`, `free`, `clone`, `cloneZ`, `resize`, `realloc`, `closure`), typed memory operations (`mem.copy`, `mem.move`, `mem.fill`, `mem.zero`, `mem.zeroValue`, `mem.equal`, `mem.swap`), power-of-two alignment helpers (`mem.alignUp`, `mem.alignDown`, `mem.isAligned`), and typed volatile access (`mem.volatileLoad`, `mem.volatileStore`, `mem.Volatile($T)`).
- `Allocator.allocBytes(size, align)` gives `size` bytes at a multiple of `align`. The caller gives a positive power of two as `align` (`@alignOf(T)` for storage of `T`), and an allocator's fast path does not check it. Null answers a negative size or out of memory. `deallocBytes(ptr)` takes the pointer alone. `create`, `make`, `alloc`, `allocSlice`, `clone`, `cloneZ` and `resize` give `@alignOf(T)`, and `realloc` gives its `align`.
- `@sizeOf($T: Type) -> i64` — size of type `T` in bytes
- `@alignOf($T: Type) -> i64` — alignment of type `T` in bytes
- `@volatileLoad($T: Type, address: *T) -> T` / `@volatileStore($T: Type, address: *T, value: T)` — compiler-maintained volatile intrinsics declared by `modules/std/mem.sx` (wrapped by `mem.volatileLoad(ptr: *$T) -> T`, `mem.volatileStore(ptr: *$T, value: T)`, and `mem.Volatile($T)`). One typed access emitted exactly as written: the optimizer may not elide it, duplicate it, fuse it with a neighbour, or move it across another volatile access. For storage whose reads and writes are themselves observable — a memory-mapped device register, a buffer a signal handler touches, memory another process maps. **Volatile is not atomic**: the access carries no memory ordering, orders nothing between threads, and is not guaranteed indivisible; sharing data between threads is `atomic.Atomic($T)`'s job (`modules/std/atomic.sx`). `T` is any type with storage — integer, float, bool, pointer, enum, vector, or an aggregate, which moves as a whole rather than field by field. A valueless `T` is a compile error.
- `@atomicLoad`, `@atomicStore`, `@atomicFetchAdd` / `Sub` / `And` / `Or` / `Xor` / `Min` / `Max`, `@atomicSwap`, `@atomicCmpxchg` / `@atomicCmpxchgWeak` and `@atomicFence` — the atomic intrinsics declared by `modules/std/atomic.sx` and wrapped by `atomic.Atomic($T)`. Each op is indivisible and carries the ordering it names, a constant `atomic.Ordering`. `T` is an integer, a float, `bool`, a pointer, an optional pointer, an enum or a vector of 1, 2, 4, 8 or 16 bytes. A read-modify-write takes an integer, a swap also a pointer or an optional pointer, and a compare-exchange an integer or an optional pointer. An integer narrower than its storage, such as `@int(7, .unsigned)`, is valid: the op acts on its whole storage word, a new value wraps to the width of `T` as the arithmetic of `T` does, and every spare bit of the word stays clear. `fetchAdd(1, .seqCst)` on a 7-bit 127 gives back 127 and leaves 0.

- `@trap() -> noreturn` — stops the program with the target's trap instruction (`llvm.trap`). A `@run` that reaches it is a compile-time error.
- `@memcpy(dst: *void, src: *void, len: $T)` / `@memmove(dst: *void, src: *void, len: $T)` / `@memset(dst: *void, val: u8, len: $T)` / `@memcmp(a: *void, b: *void, len: $T) -> i32` — copy, fill and compare `len` bytes, declared by `modules/std/core.sx`. `len` is an integer of any type, and a call makes no monomorph. The compiler widens `len` to the target's `size_t`: a signed one sign-extends, an unsigned one zero-extends. `@memcpy` needs two ranges that do not overlap. `@memmove` permits overlap. `@memcmp` compares unsigned bytes: its result is less than 0, 0, or more than 0. The copy and fill forms are `llvm.memcpy`, `llvm.memmove` and `llvm.memset` with no test of `len`, so a constant length folds to plain loads and stores. `@memcmp` is a libc `memcmp` call: a constant `len` of 0 is the result 0 with no call, and any other `len` that is not a positive constant gets a `len == 0` test first. A `len` of 0 reads and writes no byte, so its pointers can be null. All five run under `@run`, where a negative `len`, or bytes that run past the end of the address space, is a compile-time error.
- `@vaStart(list: *@VaList)` / `@vaArg($T: Type, list: *@VaList) -> T` / `@vaCopy(dst: *@VaList, src: *@VaList)` / `@vaEnd(list: *@VaList)` — the C-variadic cursor: `@vaStart` opens one over the tail arguments of the definition being lowered, `@vaArg` reads the next and advances, `@vaCopy` forks a second cursor at the first's position, and `@vaEnd` closes one. `@VaList` is opaque, owned by the function that declares it, and cannot escape the frame whose tail it reads; `T` is the type the C default argument promotions leave in the slot. A C `va_list` parameter is written by value as `ap: @VaList` in an effective-C signature and passed as the place it names; sx-internal forwarding is `ap: *@VaList`. Full rules under §Variadic Functions, The C-Variadic Tail. All five carry the `@` sigil: they are compiler-maintained contracts (§Lexical Structure, The `@` namespace) declared by `modules/std/core.sx`.

### Type Introspection
- `@typeOf(val: $T) -> Type` — returns the runtime type tag of a value
- `@typeName($T: Type) -> string` — returns the name of type `T` as a string (e.g., `"Point"`)
- `@typeInfo(T).struct.fields` / `@typeInfo(T).enum.fields` — a type's reflected members. `.struct` lists a struct's, tuple's, or union's fields as the prelude's `FieldInfo` (`.name` — `""` for a positional tuple element —, `.type`, `.offset`, `.index`); `.enum` lists an enum's variants as `VariantInfo` (`.name`, `.payload`, `.value`). The projected variant must be the one `@typeInfo` reflects `T` into. `.len` is the member count, and over a spelled type it is a compile-time integer.
- `@typeInfo(T).struct.fields[i].type` / `@typeInfo(T).enum.fields[i].payload` — the reflected member's type, itself a type (`@typeInfo(@pointeeType(@typeInfo(T).struct.fields[i].type))`). A tagless variant's payload is `void`.
- `@typeInfo(T).struct.fields[i].index` / `.offset` and `@typeInfo(T).enum.fields[i].value` — over a spelled type, compile-time integers, read off the projection or an `inline for` cursor over the list: `@field(v, f.index)` is the typed field.
- `@typeInfo(T).slice.sentinel` / `.array.sentinel` / `.manyPointer.sentinel` — the terminator `X` of `[:X]T`, `[N:X]T` and `[*:X]T` as a `?i64`, null for an unterminated shape; a single pointer's `.pointer.sentinel` is null.
- `@typeInfo(tp)` accepts a **runtime `Type` value**: it loads the type's constant record from `__sx_type_infos` (one record per type, bytes matching the `TypeInfo` layout), so kind-first dispatch (`match @typeInfo(tp) { case .struct: |si| { … } }`) and every member read answer identically on compile-time and runtime `Type`s.
- `@anyElement(elem: Type, av: any, idx: i64) -> any` — element view into an array/vector held by `av`: pure stride math, `{elem, @rawAnyData(av) + idx * @sizeOf(elem)}`. `elem` may be a compile-time type (the size folds to a constant) or a runtime `Type` (the size reads the runtime table). Bounds are the caller's responsibility (same OOB rule as the member views); vector lanes are packed, so the same stride walks both arrays and vectors.
- `@rawAnyData(av: any) -> *void` / `@rawMakeAny(tp: Type, data: *void) -> any` — the raw layer over the `any` view's two words. The `{tag, data}` layout itself stays private; these are the stable contract, and `av as @Any` retrieves both words as one `{data, typeId}` pair (§Casts). `@rawMakeAny` is UNCHECKED at runtime — the caller asserts `data` points at a live, aligned value of `tp` covering `@sizeOf(tp)` bytes — but a non-pointer `data` argument is a compile error. Three sharp edges: **tags are per-build values** (a serializer writes type names and re-resolves on load — never raw tags); **byte copies through the data pointer are shallow** (interior pointers — string/slice data, nested views — are not followed; a deep copy walks `@typeInfo`); **a view carries no lifetime** (assembling or copying a view never transfers or extends ownership of the referent).
- `@errorName(e: $T) -> string` — `Owner.Member` for the member an error value carries (`"FooError.D"`) — the composition `e.set.name`, `"."`, and `e.name` spell out. Reads the always-linked qualified-name table at the value's member id.
- `@errorPayload(e: $T) -> any` — the live member's payload as an `any` VIEW of the channel's payload area (same borrow rules as the boxed-view family). A payload-free member views as `void`.
- `@isFlags($T: Type) -> bool` — returns `true` if `T` is a flags enum (declared with `@flags`)
- `@typeEq($A: Type, $B: Type) -> bool` — type equality (`@typeEq(i64, i64)` is `true`, distinct shapes are `false`); folds at compile time, so `inline if @typeEq(...)` is comptime-decidable
- `@unbox($T: Type, v: any) -> T` — the boxed storage read AS `T`: an unchecked typed load through the view, with no tag check, so `T` must be the boxed type and a wider one overreads. The checked form is the query `v as? T` (and `(v as? T)?!`).
- A boxed part view is an `any` value holding `{the part's type, a pointer to it inside the receiver}`. An addressable receiver is borrowed (mutations of it stay visible through a live view) and an rvalue receiver spills to a frame temp first, so a view is valid only while the storage it names lives. A wrong-kind tag or an index past the count is **undefined behavior** (in-bounds GEP — the caller gates on `@len`).
- `@len(v: any) -> i64` — the receiver's part count: struct and union fields, enum variants, array elements, vector lanes, and the count a slice's or string's header carries. A `Type` receiver — spelled, or a runtime `Type` value — answers that type's part count (`@len(@Vector(3, f32))` is `3`, the one vector length the size tables cannot answer, since a vector's ABI size is pow2-rounded); a spelled type with no parts is a compile error, a runtime tag of such a kind answers 0.
- `@field(v, idx)` selects a field by its index in the whole struct. For a statically typed struct and a compile-time integer index, the result has the field's own type and denotes its storage when the receiver is addressable; ordinary mutability checks apply. Out-of-range constant indices diagnose. Otherwise it returns an `any` view of the `idx`-th part `@len` counts: a member at its layout offset — a payload enum's members share the PAYLOAD offset (the header size, the same for every variant), a union's arms all sit at 0 — or an array, vector, slice, or string element, striding by the element size from the in-place storage or from the buffer a fat pointer names. Nested access chains by repeated calls with no copies. An arbitrary-width int member views under its TRUE (non-builtin) tag — dispatch consumers (`x as f.type`) monomorphize exactly; the `{}` formatter's builtin-width int arm does not match such a tag and prints `<?>`.
- `@inner(v: any) -> ?any` — an optional's payload, `null` when it is absent.

Signedness is asked with `type is unsigned` (§The `is` Operator), which the `{}`
formatter reads to print unsigned integers as unsigned decimal; it lowers to
`__sx_type_is_unsigned` over a runtime `Type` and folds outright over a static
one.

The type-only builtins — `@sizeOf`, `@alignOf`, `@typeName`, `@typeEq`, `@isFlags` — strictly require a **type** argument. A spelled type (`i64`, `*u8`, `Point`) or a generic type parameter (`T`) is accepted by all of them. A runtime `Type` value (`@typeOf(x)`, a `[]Type` element, a `Type`-typed local) is supported by the whole scalar family: `@typeName`, plus `@sizeOf`, `@alignOf`, and `@isFlags` — each reads a lazily-emitted, tag-indexed table (`__sx_type_sizes` / `_aligns` / `_flag_bits`; built only when a dynamic call site exists, so programs without runtime reflection carry no tables) — and `@typeEq`, which compares the canonical types read from the lazily-emitted, tag-indexed `__sx_canonical_types` table. Passing a non-Type VALUE (`@sizeOf(6)`, `@isFlags(true)`) is a compile-time error — `<builtin> expects a type, got '<type>'` — never a silent reinterpretation of the value's bits as a type.

An `any` is accepted because it can hold either a value or a `Type`. `@typeName` consults the `any`'s runtime type-tag, not its payload: an `any` holding a *value* reports the type **of that value** (`av : any = 6` → `@typeName(av)` is `"i64"`), while an `any` holding a *`Type` value* (e.g. `@typeOf(x)` stored in an `any`) names the **held type**. This is the same tag the `{}` formatter reads, so `print(av)` and `@typeName(av)` agree on what `av` is. `is` reads that tag rather than peeling it: `at is type` is true for a `Type`-holding `any`, and classifying the held type unboxes first (`at as? Type`).

### Type Conversion
- Conversions are implicit, or they name the type with `expr as T`. Dest-inferred `xx expr` is the same classifier for application code; the stdlib never writes `xx`. After the classifier's special arms, a remaining conversion is the compiler's conversion ladder. Runtime-typed data travels as `any` and comes back through the assertion forms.
- `@tag(v: $T)` — an enum value's tag: a typed enum's tag in its tag type; a boxed one as an `any` view typed by its tag type.
- `@variant($E: Type, index: i64, payload: $P) -> E` — the `E` holding the variant `@typeInfo(E).enum.fields[index]` names, built as its construction `.name{payload}` builds it: the tag is the variant's value and `payload` converts to the variant's payload type. `index` is a compile-time integer, and a payload-free variant takes `{}` — so a variant chosen by reflection is built without spelling its name.
- `variantIndex(av: any) -> ?i64` — the sequential ordinal of a boxed enum value's variant, null when its tag names none.
- `enumTagBits(av: any) -> i64` — the tag of a boxed enum value as an `i64`: a signed tag widens, an unsigned one converts.
- `@convert($T: Type, v: $S/Into(T), alloc: Allocator = context.allocator) -> T` — the `impl Into(T) for S` conversion, funded from `alloc`: `convert` runs with `context.allocator` bound to `alloc`. A context with no `allocator` field is not changed.
- `@reinterpret($T: Type, v: $S) -> T` — `v`'s bytes read as a `T`. No conversion runs on either side: the value's storage is the result, byte for byte. `T` is a type known at compile time, and the pairing is admitted when `@sizeOf(T)` equals `@sizeOf(S)` and that size is not zero — any other pair is a compile-time error naming both sizes. The evaluator reads the same bytes, so a `@run` call folds to the same value compiled code computes.
- `@assert(ok: bool, msg: ?string = null, site: @SourceSite = @caller)` — stops the program at `site` through `@panic` unless `ok`.

### Vectors
- `@Vector($N: int, $T: Type) -> Type` — returns an LLVM vector type of `N` elements of type `T`
- `modules/std/simd.sx` (`simd :: scope`, explicit import) provides SIMD helpers over `@Vector(N, T)` and LLVM vector intrinsics: `simd.load($V, ptr)` / `simd.store(ptr, v)` (unaligned vector memory access), `simd.splat($V, value)` (broadcast scalar across all lanes), `simd.mask(lanes)` (`@Vector(N, bool)` of 1..64 lanes to `@int(N, .unsigned)` where bit `i` is lane `i`), `simd.any` / `simd.none` / `simd.all` / `simd.countTrue` / `simd.firstTrue` / `simd.lastTrue`, `simd.select(cond, a, b)` (lane-wise select), `simd.min` / `simd.max` (lane-wise min/max on numeric vectors), and `simd.reduceAdd` / `simd.reduceMin` / `simd.reduceMax` (horizontal reductions). Invalid vector or lane types are compile-time errors.

### Arrays
- `@Array($N: int, $T: Type) -> Type` — returns the fixed array type `[N]T`

### Slices
- `@Slice($T: Type, $Len: Type) -> Type` — returns the fat-pointer type `{ptr, Len}`; `@Slice(T, i64)` is `[]T`
- `modules/std/slice.sx` (`slice :: scope`, explicit import) provides generic sequence, search, trimming, splitting, transformation, and sorting algorithms over `[]$T` (and therefore `string`, since `string` is `[]u8`):
  - Access & compare: `slice.first`, `slice.last`, `slice.equal`, `slice.compare` (lexicographical `< 0`/`0`/`> 0`, `c.memcmp` fast path for `u8`/`string`), `slice.startsWith`, `slice.endsWith`.
  - Search & count: `slice.indexOf`, `slice.lastIndexOf` (16-byte SIMD fast paths for `u8`/`string`), `slice.indexOfSlice`, `slice.lastIndexOfSlice`, `slice.contains`, `slice.containsSlice`, `slice.count`, `slice.countSlice`.
  - Zero-allocation trimming & splitting: `slice.trim`, `slice.trimLeft`, `slice.trimRight`, `slice.trimPrefix`, `slice.trimSuffix`, `slice.split` (`SplitIter`), `slice.splitScalar` (`SplitScalarIter`).
  - Allocating builders (`context.allocator`): `slice.join`, `slice.concat`, `slice.repeat`, `slice.replace`.
  - In-place transforms & sorting: `slice.reverse`, `slice.rotateLeft`, `slice.rotateRight`, `slice.isSorted`, `slice.isSortedBy`, `slice.sort` (in-place introsort: $O(n \log n)$ worst-case, $O(1)$ space, handles numeric types and `string`), `slice.sortBy`, `slice.binarySearch`, `slice.binarySearchBy`, `slice.lowerBound`, `slice.upperBound`, `slice.partitionPoint`.
- `modules/std/ascii.sx` (`ascii :: scope`, explicit import) provides zero-table ASCII byte predicates (`ascii.isAscii`, `isSpace`, `isDigit`, `isHexDigit`, `isAlpha`, `isAlnum`, `isUpper`, `isLower`, `isPrintable`, `isControl`, `toLowerByte`, `toUpperByte`) and text helpers (`ascii.trimSpace`, `trimSpaceLeft`, `trimSpaceRight`, `lines` zero-alloc `\n`/`\r\n` iterator, `equalIgnoreCase`, `toLower`, `toUpper`, `toLowerInPlace`, `toUpperInPlace`).
- `modules/std/strconv.sx` (`strconv :: scope`, explicit import) provides zero-allocation string ↔ number/bool conversion with typed `strconv.ParseError` (`.Empty`, `.InvalidSyntax`, `.Overflow`, `.InvalidBase`):
  - Parsing: `strconv.parseInt($T, s, base = 10)` and `parseIntPrefix` (all 1..=64-bit signed/unsigned integers, bases `2..=36` or `0` for `0x`/`0b`/`0o` auto-detection, hardware overflow detection), `strconv.parseFloat($T, s)` and `parseFloatPrefix` (exact round-to-nearest-even `f32`/`f64` with Clinger fast path, zero-double-rounding `decimal.toF32`/`toF64` fallback, C99 hex floats `0x1.8p+3`, and case-insensitive `inf`/`infinity`/`nan`; saturates past `T.max` to `±inf`), and `strconv.parseBool(s)`.
  - Buffer formatting: `strconv.formatInt(buf, value, base = 10) -> ?string`, `strconv.formatFloat(buf, value) -> ?string` (shortest round-trip decimal), `strconv.formatBool(buf, value) -> ?string`.
- `modules/std/unicode.sx` (`unicode :: scope`, explicit import) provides Unicode 16.0.0 support:
  - `unicode.utf8`: `REPLACEMENT`, `Decoded`, `isValidScalar`, `byteLen`, `seqLen`, `isCharBoundary`, `floorCharBoundary`, `ceilCharBoundary`, `encode`, `decode`, `decodeLossy`, `decodeLast`, `decodeLastLossy`, `valid` (16-byte SIMD ASCII fast path), `count` (16-byte SIMD non-continuation byte count), `nthByteIndex`, zero-alloc iterators `codePoints` (`CodePointIter` with `.next`/`nextStrict`/`nextBack`) and `slices` (`SliceIter`), plus predicate helpers `trimFunc`, `trimLeftFunc`, `trimRightFunc`, `indexFunc`, `lastIndexFunc`.
  - `unicode.utf16`: `lenFromUtf8`, `utf8Len`, `encode`, `encodeAlloc`, `decode`, `decodeLossy`, `decodeAlloc`, `decodeLossyAlloc` (full surrogate-pair handling).
  - Compact binary-searched Unicode 16.0.0 scalar properties & simple 1:1 case mapping/folding (inline ASCII fast path): `unicode.isValidScalar`, `isSurrogate`, `isWhitespace`, `isControl`, `isLetter`, `isDigit`, `isNumber`, `isUpper`, `isLower`, `isTitle`, `isMark`, `isPunctuation`, `isSymbol`, `toLowerChar`, `toUpperChar`, `foldChar`, `charWidth`, `displayWidth`, plus UTF-8 string helpers `unicode.trimSpace`, `trimSpaceLeft`, `trimSpaceRight`, `toLower`, `toUpper`, `equalFold`.

### Integers
- `@int($N: int, .signed | .unsigned) -> Type` — returns the integer type of width `N` (1 to 64); `@int(8, .signed)` is `i8`
- `u7`, `u15`, `u31`, `u63` — narrow unsigned aliases in `modules/std/core.sx` (re-exported by `modules/std.sx`) for `@int(7, .unsigned)`, `@int(15, .unsigned)`, `@int(31, .unsigned)`, and `@int(63, .unsigned)`.
- `modules/std/bits.sx` (`bits :: scope`, explicit import) provides bit manipulation over the compiler's `@bit*` intrinsics (`llvm.ctlz`, `llvm.cttz`, `llvm.ctpop`, `llvm.bswap`, `llvm.bitreverse`, `llvm.fshl`, `llvm.fshr`, with matching comptime evaluation): `bits.leadingZeros`, `bits.trailingZeros`, `bits.leadingOnes`, `bits.trailingOnes`, `bits.countOnes`, `bits.countZeros`, `bits.bitLength`, `bits.byteSwap`, `bits.reverse`, `bits.rotateLeft`, `bits.rotateRight`, `bits.clearLowestOne`, and `bits.isPowerOfTwo`. Every operation works within the width of its integer argument `T` (`bits.leadingZeros(0x10 as u8)` is 3; a negative value operates on its two's-complement bits; zero has as many leading and trailing zero bits as `T` is wide, and `bitLength` 0). `bits.byteSwap` accepts 8, 16, 32, and 64-bit integers (8-bit is identity); `bits.rotateLeft` / `bits.rotateRight` accept any integer count reduced modulo `T`'s width. A non-integer argument (or an unsupported width for `bits.byteSwap`) is a compile-time error.
- `modules/std/endian.sx` (`endian :: scope`, explicit import) provides byte-order conversion (`endian.Order` `.little`/`.big`, `endian.native`, `endian.toOrder`/`fromOrder`, `endian.toLittle`/`fromLittle`, `endian.toBig`/`fromBig`), unaligned slice reads/writes (`endian.read($T, src, $order)`, `endian.write(dst, value, $order)`), fixed-size byte encoding (`endian.bytes(value, $order)`), and `Writer` streaming (`endian.writeEndian` / UFCS `w.writeEndian(value, $order)`) for 8/16/32/64-bit integers and IEEE-754 floats (`f32`, `f64`).

---

## 8. Compile-time Evaluation

### `@run` Directive

`@run expr` evaluates `expr` at compile time using lazy JIT execution, wherever it is written. Its two uses:

**Compile-time constants** — bind a compile-time value to a name:
```sx
compute :: (x: i32) -> i32 { x * x; }
x :: @run compute(5);   // x = 25, evaluated at compile time
```

Comptime globals are resolved lazily: the JIT executes only when the value is first referenced during code generation. Chained dependencies are resolved automatically.

**Side effects** — execute code at compile time for its side effects:
```sx
@run print("compiling...");
```

The value the evaluator produces is the program's value (a struct, array, or
optional is baked the same way a scalar is). If the evaluator cannot complete
it, or the result
cannot be serialized as a constant, the compile fails
(`error: comptime init of '…' failed: …`). There is no runtime-call
consolation. An operation the evaluator does not implement is named
(`the compile-time evaluator has no implementation of '…'`).

### `@error`

`@error("message");` emits `message` as a compile-time error and halts
compilation. It is valid as a top-level item or a statement, and it is the
compile-time rejection spelling — a compiler-maintained contract, sibling of
`@panic`.

The directive fires only when it is reached in **live** code, at every
level where code goes dead:

- Module-scope expansion drops non-taken `inline if` arms before the
  directive can fire — the idiomatic way to reject an unsupported target in
  an exhaustive `inline match @host.os` without a silent fallback:

```sx
inline match @host.os {
    case .macos: errnoLocation :: () -> *i32 @extern(libc, "__error");
    case .linux: errnoLocation :: () -> *i32 @extern(libc, "__errno_location");
    else:        @error("errnoLocation: unsupported target — add its libc symbol.");
}
```

- Monomorphization prunes non-taken `inline match T` arms per instance —
  the same discipline rejects an unsupported TYPE in generic code, firing
  only for the instantiations that actually select the arm:

```sx
free :: ufcs (a: Allocator, x: $T) {
    inline match T {
        case closure:  { ... }
        case slice:    a.deallocBytes(x.ptr);
        case pointer:  a.deallocBytes(x);
        else:          @error("free expects a closure, a slice or a pointer");
    }
}
```

- A bare top-level `@error("...");` always fires.

When a surviving `@error` fires inside a monomorphized body, the diagnostic
anchors at the OUTERMOST instantiation call site — the user call that
forced the instantiation — with the directive's own location attached as a
note. A library-internal anchor would read like a run-time panic's stack
bottom; the offending code is the caller's.

The message must be a string literal (it is consumed at compile time).

### `@insert` Directive

`@insert expr;` evaluates `expr` at compile time to obtain a string, then parses and compiles that string as inline code at the insertion point.

```sx
generate :: () -> string {
    return "print(\"hello from the other side\");";
}

main :: () {
    @insert @run generate();
    // equivalent to: print("hello from the other side");
}
```

The expression must evaluate to a string of valid `sx` statements (including
semicolons). If the evaluator cannot produce a string, the result is not a
string, or the string is not valid sx, the compile fails at the `@insert`.
The statements are parsed and compiled in the same scope as the `@insert`
site. Variables created by one `@insert` are visible to subsequent `@insert`
directives in the same function.

A `::` whose initializer is a call is an immutable runtime binding. Compile-time evaluation of a call is `@run`:

```sx
response :: format(...);       // immutable, runtime
response :: @run format(...);  // compile time
response := format(...);       // mutable, runtime
```

### The `@comptime` namespace

`@comptime` is the `@`-rooted scope of the compiler's services to code that
runs at compile time (§Lexical Structure, The `@` namespace).
`modules/std/core.sx` declares its block, and `modules/std/fs/comptime.sx`
declares the nested `fs` scope in a block of its own:

```sx
@comptime :: scope {
    active :: () -> bool @get;
    malloc :: (size: i64, align: i64) -> *void;
    free :: (ptr: *void);
}
```

- `@comptime.active` is a `bool` that answers which machine runs the code:
  `true` under the comptime evaluator, `false` in compiled code. It needs no
  import. One lowered body serves both stages, so the answer is the backend's
  rather than a fold: in the binary it folds to `false`. The arm of
  `if @comptime.active { … }` is not compiled into the binary, and a function
  that only such an arm calls is not in the runtime call graph, so the arm can
  call a compile-time-only intrinsic.
- `@comptime.malloc(size: i64, align: i64) -> *void` and
  `@comptime.free(ptr: *void)` give and take back memory of the evaluator,
  declared by `modules/std/core.sx`. A block lives until the evaluation ends.
  `malloc` gives a block at a multiple of `align`, and null for a negative
  size or an `align` that is not a positive power of two.
  `mem.SystemAllocator` calls them in its `if @comptime.active` arm, so a
  `@run` allocates on every target, `.none`, `.sox` and `.uefi` included.
- `@comptime.fs.open`, `close`, `read`, `write`, `seek`, `setLength`,
  `modifiedSeconds`, `access`, `createDir`, `deleteFile`, `deleteDir`,
  `rename`, `setMode`, `setModifiedSeconds`, `realPath`, `symLink`, `readLink`,
  `openDir`, `readDir` and `closeDir` reach the file system of the machine that
  runs the compiler, declared by `modules/std/fs/comptime.sx`
  (§`fs.sx` and `process.sx` stdlib modules).

Every member other than `active` is compile-time-only: a call that compiled
code can reach is an error.

### Build Configuration

`@BuildOptions` (from `modules/build.sx`) is the build configuration: a struct
whose fields are the state and whose methods are ordinary sx. `@buildOptions()`
hands out the one instance for the current compilation, and a `@run` block
writes it:

```sx
@import "modules/build.sx";

configureBuild :: () {
    opts := @buildOptions();
    opts.addLinkFlag("-lm");
    opts.outputPath = "out/my_program";

    inline if @host.os == .wasm {
        opts.outputPath = "sx-out/wasm/app.html";
        opts.addLinkFlag("-sUSE_SDL=3");
        opts.addLinkFlag("-sALLOW_MEMORY_GROWTH=1");
    }
}
@run configureBuild();
```

| Surface | Description |
|---------|-------------|
| `@buildOptions() -> *@BuildOptions` | The instance for the current compilation |
| `opts.addLinkFlag(flag)` | Appends a linker flag (merged with CLI flags) |
| `opts.outputPath` | The output binary path (overridden by CLI `-o`) |

Build flags from `linkFlags` are merged with any flags passed on the command line. Duplicate library flags (e.g., `-lSDL3` from multiple imports) are automatically deduplicated.

### The Target Facts — `@host`

`@host` is the target fact. `modules/std/target.sx` declares it in its
`target` scope, and the compiler forms its single value per compilation from
the build target. Read it by field access; the read resolves by name, so no
import is needed — in an `inline if` or in a value position. Import
`modules/std/target.sx` to name the `target.OperatingSystem` /
`target.Architecture` type, or to read `@host` whole. Using `@host` as a type
is an ordinary type reference to that declaration.

| Field | Type | Value |
|-------|------|-------|
| `@host.os` | `target.OperatingSystem` | `.macos`, `.linux`, `.win64`, `.wasm`, `.ios`, `.android`, `.none`, `.sox`, `.uefi`, `.unknown` |
| `@host.arch` | `target.Architecture` | `.aarch64`, `.x86_64`, `.wasm32`, `.wasm64`, `.unknown` |
| `@host.pointerSize` | `i64` | Pointer width in bytes (8 for 64-bit, 4 for wasm32) |
| `@host.isSimulator` | `bool` | `true` on an iOS Simulator target |
| `@host.isTest` | `bool` | `true` during `sx test` builds, `false` for `sx build` / `sx run` |
| `@host.opt` | `target.OptLevel` | The level that `--opt` names: `.debug`, `.o1`, `.o2`, `.shield`, `.performance` |
| `@host.cpu` | `target.CpuFeatures` | The features of the target CPU, per architecture (see below) |

These are used with `inline if` for compile-time conditional compilation:

```sx
inline if @host.os == .wasm {
    // Only compiled when targeting wasm
}
inline if @host.pointerSize == 8 {
    // Only compiled on 64-bit platforms
}
```

An `inline match` arm on `@host.os` or `@host.arch` names a variant as `.macos`
or as `target.OperatingSystem.macos`; the qualified spelling needs no import.
An arm spelled any other way names no variant of the field's enum and is an
error.

```sx
inline match @host.os {
    case target.OperatingSystem.win64: PATH_SEPARATOR :: "\\";
    else: PATH_SEPARATOR :: "/";
}
```

A statically-dead `inline if` branch is dropped **whole**: its statements are
not lowered and its type annotations are not resolved, so a type that exists
only on another target (or behind a disabled feature const) never errors from
a pruned branch (`inline if @host.os == .ios { u : *UIKitPlatform = …; }`
compiles for every target). The condition folds for comparisons, an `is`
over a static type, `and` / `or`, `not`, bool literals, module consts with a
bool-literal value (`ENABLED :: false`), and a field read of a comptime
struct; an unfoldable condition falls back to a runtime `if`, where both
branches are checked as usual. Each `else if` of an `inline if` is an `inline
if` too, so `inline if A { … } else if B { … } else { @error("…"); }` lowers
the one arm its host selects.

### Build Flags — `@flag`

`X :: @flag(<default>)` declares a constant of type `bool` that the command
line can set. It is a constant of a file or of a `scope`, and `@flag(…)` is its
whole value. `@flag` in any other place is an error.

```sx
search :: scope {
    sorted :: @flag(@host.opt == .debug);
}
inline if search.sorted { @import "sorted.sx"; }
```

The value of a flag is the value that `--flag <name>=<true|false>` gives.
Without that option it is the default. The default is a compile-time expression
of type `bool`, and it can read other flags. The types in a default are
checked, and a default that is not a `bool` is an error, also when `--flag`
sets the flag. The default of a flag that `--flag` sets does not run.

The name of a flag is its path in the file that declares it: the scopes that
hold it and its own name, for example `search.sorted`. The name under which
another file imports it is not part of the path. A `--flag` name that matches
the flags of two declarations is an error that names both. A name that matches
no flag is an error.

A flag can decide an `inline if` or an `inline match`. The branch that is off
is dropped whole, and its imports are not opened. The default of a flag that
decides an import holds `@host`, constants, other flags and operators. A
function call there is an error, in each operand and branch, and so is a
function that runs to give a struct field its default value.

A flag that depends on itself is an error that names the chain, also when the
chain goes through an import that the flag decides.

### The Flags of std — `flags`

`modules/std/flags.sx` declares the flags of std in the scope `flags`. Each
program contains them. A file that imports `modules/std.sx` can read them.

| Flag | Default | Effect when on |
|------|---------|----------------|
| `flags.shield` | `@host.opt != .performance` | std keeps its cheap runtime safety checks, and a program that reaches an `unreachable` panics |
| `flags.bounds` | `flags.shield` | an index is less than `len`, and a slice `xs[a..b]` has `a <= b <= len`, else the program panics |
| `flags.traces` | `flags.shield` | the program records the path an error took on its way up |

### Target CPU features — `@host.cpu`, `@cpu.has`, `@cpu.enable`, `@intrinsic`

The target CPU is `--cpu`. With no `--cpu` it is `apple-m1`
on macOS `aarch64` and `generic` on every other target; `--cpu generic` is the
`generic` CPU on every target, macOS `aarch64` included. A `--cpu` name that
the LLVM target of the triple does not know is an error.

`@host.cpu` holds the features of the target CPU, per architecture:
`@host.cpu.x86.<feature>`, `@host.cpu.aarch64.<feature>` and
`@host.cpu.wasm.<feature>` are `bool` constants. A field of another
architecture than the target's is `false`. The features are the ones of the
LLVM backends (`modules/std/target/cpu.sx` lists them); a feature named
`a-b.c` in LLVM is the field `aB_c`. A read of one field needs no import, like
every scalar `@host` field; reading `@host.cpu` or `@host.cpu.x86` whole needs
`modules/std/target.sx`, which declares the struct types. A field that does not
exist is an error at its read, also in an operand of `and` or `or` that the
condition does not evaluate.

```sx
HAS_PCLMUL :: @host.cpu.x86.pclmul;   // a `bool` constant
inline if @host.cpu.aarch64.crc { … }  // the target CPU has CRC-32
```

`@cpu.has(.arch.feature, …)` is a runtime `bool`: true when the CPU that runs
the program has every feature. One `@cpu.has` names features of one
architecture, each once. A feature of the target CPU folds to `true`, and a
feature of another architecture, or one that the target OS gives no way to
probe, folds to `false`. A feature that a process cannot use (a privileged
one) is an error. `@cpu.has(f)` is true only when the CPU also has each
feature that LLVM enables with `f` and that the OS can probe. `@cpu.has` is
`false` at compile time (`@run`). It is a runtime test, so
`inline if @cpu.has(…)` is an error.

`@cpu.enable(.arch.feature, …)` after a function's return type lets its body
use the features: the function is compiled for the target CPU plus them. A
`@cpu.enable` function of another architecture than the target's compiles to
a stub. `@cpu.enable` is not allowed where no SX caller proves the features:
on `main`, on an OS entry point, on an `@extern` or `@export` function, on a
`@get` or `@set` accessor, on a function with a compile-time value
parameter, on an `impl` method, on a method of an `@OpenVariant`, on an
inherent method that an `impl` adopts, on a method of an `@ObjcClass` or a
`@JniClass`, and on an `@abi(.c)` function that takes or returns a vector
wider than the target CPU's vector registers.

On x86-64, the default SX convention passes a value that holds a vector wider
than the vector registers of the target CPU (16 bytes, 32 with AVX, 64 with
AVX-512F) by address, and returns it through a hidden pointer. A
`@cpu.enable` function and its caller then agree on where the value is. The C
convention (`@abi(.c)`, `@extern`) is the platform's.

`@intrinsic("llvm.…")` declares, in `modules/std/arch`, a bodyless function
that is the LLVM intrinsic of that exact name. Its parameters and result are
integers, floats, pointers, or `@Vector`s of integers or floats, and its
signature is the intrinsic's. A parameter that LLVM takes as an immediate is a
compile-time `$` parameter, and only such a parameter is. `@cpu.require(…)`
names the features that a call needs. An `@extern` that names an `llvm.*`
symbol is an error. An `@intrinsic` does not run at compile time: a `@run`
that reaches one is an error at the call.

A call of an `@intrinsic`, and a call, a reference or a `Closure` of a
`@cpu.enable` function, needs each of its features to be proven on every path
that reaches it: the target CPU has it, the calling function has `@cpu.enable`
of it, or each path to the code passes a branch on a condition that holds only
when `@cpu.has` of it is true (through `!`, `and`, `or`, and a comparison with
`true` or `false`). In `a and b` the operand `b` has the proof of `a`, and in
`a or b` the proof of `!a`. After `if !@cpu.has(f) { return; }` the feature
`f` is proven. A proof does not leave the paths that it guards: after a loop,
a `match`, a `??` fallback or an inlined body, the code has only what every
path to it proves. A global's initializer and a `@run` build constant data,
so they have only the target CPU's features. An `@intrinsic` has no address: a
reference of it, and its promotion to a `Closure`, is an error.

Code that runs only when `@cpu.has` of a feature of another architecture than
the target's is true does not run, and it is not compiled: on x86-64, the code
after `if !ready or !@cpu.has(.aarch64.crc) { return; }` is not compiled. A
condition that is a `bool` literal, or a `@cpu.has` of another architecture
through `!`, `and`, `or` and a comparison with `true` or `false`, decides its
branch before the program runs: every check (typing, error inference, the
assignment of a named return) sees only the branch that runs.

```sx
@import "modules/std/arch/x86.sx";

fold :: (x: @Vector(2, i64), k: @Vector(2, i64)) -> @Vector(2, i64) @cpu.enable(.x86.pclmul) {
    x86.pclmulqdq(x, k, 0x00) ^ x86.pclmulqdq(x, k, 0x11)
}

step :: (x: @Vector(2, i64), k: @Vector(2, i64)) -> @Vector(2, i64) {
    if @cpu.has(.x86.pclmul) { return fold(x, k); }
    x
}
```

In value position a folded `inline if` produces its taken arm's value:

```sx
w := { inline if @host.pointerSize == 8 { 64 } else { 32 } };   // 64 on a 64-bit target
```

---

## 9. Modules / Imports

### Scope Namespaces

`ident :: scope { … }` declares a namespace. `scope` is a reserved keyword;
`` `scope `` is a raw identifier, and `.scope` is legal after a dot.
A scope is declared at file top level or inside another scope. An `inline if`
branch or `inline for` body at either level has that level's placement rules.

A scope body accepts any declaration or directive accepted at file top level.

```sx
geo :: scope {
    Vec2 :: struct { x, y: f64; }
    axes :: scope { X :: 0; }
}
```

A scope is not a value: `x := geo` is an error. A binding such as
`ui :: gfx.widgets.ui;` aliases a scope. `impl` heads accept qualified paths:
`impl http.TlsAcceptor for MyServer` and `impl P for geo.Vec2`.

Scope qualification does not enter link or runtime symbol names. A function has
its bare name, or the name it gives, as its symbol when it is `@extern` or
`@export`, or when the OS or a runtime calls it: `main`, `JNI_OnLoad`, a
`Java_…` JNI method, and the implementation of an Objective-C method. The
symbol of any other function is `sx.` followed by its name. No C symbol has
that name, so no C function and no runtime call that LLVM emits by name
(`round` for `llvm.round`, `memcpy`) binds to it. Entry-point selection and
export collisions follow the program's ordinary rules. `@typeName` and
diagnostics use the bare declared name, and every registered type participates
in the runtime type tables. An `impl` is visible by reachability of its
declaring file. `@context.extend` contributes to the program-wide Context (§5).

### Identity and Scope Views

A declaration's identity is its source file, enclosing scope path, and name:
`x` and `geo.x` in one file are different declarations. Externs are declarations,
whether hand-written or generated by `@import c`; matching external symbol
names do not make them one declaration.

An alias is a `::` binding whose right side names an existing entity: a path,
a type expression (`Cb :: (x: i64) -> i64`), or a generic instance
(`IB :: Box(i64)`). Its identity is its final target, so aliases to the same
target are not distinct candidates in lookup. `N :: 16` is a declaration.
Alias targets resolve in the alias author's file and scope.

A scope's identity is its path. All blocks with that path form one scope,
within a file or across files. A scope block is carried like a declaration:
one level to direct plain importers, plus explicit spreads. A named import
(`n :: @import`) adds no blocks to the importing file's bare scopes.

Each lookup uses its own file's view: its own blocks plus blocks carried to
that file. An importing program does not change what code in an imported
file means. `ns.geo` is the imported file's view of `geo`, separate from the
current file's bare `geo`. A scope alias exposes its author file's view.

### `@import` Directive

The `@import` directive brings names from another `.sx` file or directory
into lookup.

**Plain import** — makes the imported file's pass-on set available for lookup
in this file. Inside a scope block, it applies only to lookups in that block
and scopes nested in it:
```sx
@import "modules/std/fs.sx";
```

**Named import** — declares a namespace handle whose members are the imported
file's pass-on set:
```sx
std :: @import "modules/std.sx";
```

**Directory import** — performs one import per `.sx` file in the directory,
for plain, named, and spread imports. Each file retains its identity:
```sx
@import "modules/math";
```

A named directory import declares its handle once per member file. With more
than one `.sx` file, those declarations violate the duplicate-name rule.

Directory imports scan only the top level of the specified directory (non-recursive). Files are processed in alphabetical order for deterministic builds. Files within the directory may `@import` each other or external files.

If an extensionless path matches both a file and a sibling directory of the same name (`modules/std.sx` next to `modules/std/`), the import is an error — write the `.sx` path to import the file. Exception: a file importing its own companion directory (`X.sx` importing `X/`) is not ambiguous; the directory is the only sensible target.

Namespaced declarations are accessed with dot notation:
```sx
std.print("hello");
```

### Spreads and Pass-on Sets

The pass-on set of a file or scope contains its own declarations (including
aliases, named import handles, and scope blocks) plus its spreads. It is
layered: own declarations hide spread contents. Plain imports contribute
only to lookup, not to the pass-on set. Visibility is subject to `private`
below.

`..@import "x";` and `..@import c { … }` make the imported names available
for lookup and pass them on. `..path;` spreads an existing scope or named
import handle; given `n :: @import "x";`, `..n;` has the effect of
`..@import "x";`. A spread declares nothing; it extends lookup. At file
level it passes names to importers; inside a scope it contributes to the
whole scope, across all blocks visible to the file doing the lookup.

Qualification and spreading use the same layered surface: `n.x`, `geo.x`,
and `..geo; x` select through the target's pass-on set. Names after `..`
and alias targets resolve in written order; only earlier spreads in the
same file contribute to that resolution. If an earlier spread and another
route supply different declarations of a name, the use is ambiguous unless
the name is declared locally.
A spread cannot supply its own name. A scope may spread itself or a parent:
with a parent spread inside `a.b`, `a.b.b.x` denotes the same `x` as `a.b.x`.

A private handle gives a facade qualified access for a local alias while
spreading the dependency's surface:

```sx
private source :: @import "widgets.sx";
..source;
Widget :: source.Control;
```

`Widget` exposes `Control` under an additional name; spreading does not
subtract `Control`. Collisions use the name rules below.

Spreads in undecided `inline if` branches participate in finality like
imports in branches (§2, Constraints and Interfaces, compile-time
evaluation). A top-level `inline if` whose condition reads a name declared
by its branch follows that scheduling discipline.

### Lookup and Name Rules

For a bare name inside a block of scope `S`, the first step (or sub-step,
where specified) with a hit wins:

1. `S`'s own declarations, in two successive sub-steps: first this
   file's blocks; only if those have no hit, other reachable files' blocks.
2. `S`'s spreads from all reachable blocks.
3. Plain imports written in this block.
4. Enclosing scopes, repeating steps 1–3.
5. The file's own top-level declarations.
6. The file's imports and spreads.

`geo.x` uses only steps 1–2 of `geo`. Inside a scope block, scope members
take precedence over an enclosing `inline for` variable of the same name.
UFCS dot-calls use bare lookup; a qualified call uses a self-trailing block,
such as `n.{ self.* = math.max(self.*, 0); }`.

The following name rules apply to every identifier:

1. **Duplicate:** two declarations of one name in the same file and namespace
   are an error at the second. Scope blocks merge by path as defined above.
2. **Hiding:** an earlier lookup step or sub-step silently wins over a later one.
3. **Ambiguity:** two or more distinct declarations found together in the
   winning step (or its winning sub-step) are an error only when the name is
   used. Candidate identity follows Identity and Scope Views.

### Visibility: `private`

`private` is a prefix that restricts a name to its declaring **source file**:

```sx
private Helper :: (x: i64) -> i64 { return x * 2; }
private State  :: struct { n: i64; }
private LIMIT  :: 21;
private counter : i64 = 0;
private dep    :: @import "dependency.sx";
File    :: struct { private fd: i64 = -1; }
```

It applies to functions and type functions, structs/enums/unions/error sets,
constraints and interfaces, constants and globals, aliases (including UFCS
aliases), named
imports, `@library` handles, runtime classes, `extern`/`export` declarations,
and `main`.

Semantics:

- **Authority is the declaring source file.** Within that file, a private
  name follows ordinary lookup rules. For another file it does not exist
  in lookup, including hiding and ambiguity checks. Qualified traversal
  retains the original requester's authority.
- **A public same-file alias may expose a private declaration**
  (`Public :: PrivateImpl;`) — resolution follows the alias in its author
  file, where the private name is legal.
- **A private field is a name.** `private fd: i64 = -1;` on a struct field is
  file-local. Another file cannot mention it (`x.fd`, `x.fd = …`,
  `File{ fd = 3 }`, `.{ fd = 3 }`, `.variant{ fd = 3 }`, `[File_const.fd]T`),
  and a mention includes `x.fd(…)` when `fd` is a callable field. Another file
  can still produce a value without naming the field: a positional init
  (`File{ 3 }`), `File{}` defaults, `File{ --- }` / `---`, and copy assignment.
  A call-argument spread (`f(..x)`), an index (`x[0]`), and reflection
  (`print("{}", x)`, `@field`) read the layout rather than the name, so none
  is a mention.
  Same-file methods, free functions, and literals may name the field.
  A method whose name matches a private field still dispatches: `x.fd(…)` is a
  mention only when `fd` resolves to a field.
  Authority is the source file that declares the struct type.
- **A promoted union member answers to its payload's file.** A union whose
  variant is a named struct promotes that struct's members; a private one is
  nameable only from the file declaring the payload.

Placement rules — `private` is allowed on identifier-headed file-top-level
and scope-body declarations and on the fields of a NAMED struct declaration
(a generic template included). It is rejected on: anonymous struct fields (a field's
inline `struct { … }`, a type function's returned `struct { … }`), locals,
parameters, union and runtime-class fields, enum cases and error tags,
struct / `constraint` / `interface` / `impl` methods and requirements, plain
`@import`, scope blocks, `..@import`, `..path;`, `impl` blocks,
`@context.extend`, struct spread members, standalone `@run`, global `asm`,
and `@framework`.

`` `private `` (backtick raw identifier) is a legal name, and the
`.private` member spelling remains legal after a dot.

### Import Resolution

- Imports are resolved after parsing and before code generation.
- Paths are resolved in three tiers, first hit wins:
  1. relative to the directory of the file containing the `@import`;
  2. relative to the working directory (cwd);
  3. relative to each stdlib search path — the `library/` directory discovered
     from the compiler binary's location (dev: `zig-out/bin/sx` →
     `<repo>/library`; install: `<prefix>/library`), overridable with the
     `SX_STDLIB_PATH` environment variable. This is how
     `@import "modules/std.sx"` resolves from any project.
- Nested imports are supported (imported files may themselves contain `@import`).
- Circular imports are detected and silently skipped (each file is imported at most once).
- Generic functions in namespaced imports are supported (e.g., `std.mul(5, 2)` where `mul` is generic).

**Example:** Given this project layout:
```
project/
  modules/std.sx
  modules/math/
    math.sx
    vector3.sx    ← contains: @import "modules/std.sx";
  main.sx         ← contains: @import "modules/std.sx";
```
When compiling from `project/`, both `main.sx` and `modules/math/vector3.sx` can use `@import "modules/std.sx"` — the root file resolves it relative to its own directory, and the nested file falls back to resolving relative to cwd.

### Example

```sx
// modules/std/json.sx
json :: scope {
    parse :: ($T: Type = Value, src: string, opt: Options = .{}) -> (T, !ParseError) { ... }
}

// main.sx
std :: @import "modules/std.sx";
@import "modules/std/json.sx";

main :: () -> i32 {
    std.print("hello there\n");
    v, e := json.parse("{}");
    0
}
```

### Standard Library Layout

```
modules/std.sx        the prelude — print/format, string ops (concat,
                      pathJoin, ...), List(T), Context + push, the Allocator
                      interface; spreads c / mem / io / fs / assets / process /
                      encoding / json / xml / cli / hash / random / log / test /
                      time / posix / thread / socket / event / compress /
                      deflate / zlib / gzip / png / zip / flags scopes and
                      names the remaining module imports
modules/std/          mem.sx (SystemAllocator, Arena, LocalArena, TrackingAllocator),
                      fs.sx, assets.sx, process.sx, socket.sx, json.sx, cli.sx, hash.sx,
                      password.sx (a second block of the hash scope),
                      random.sx, xml.sx, log.sx, trace.sx, test.sx,
                      bits.sx, simd.sx, endian.sx, math.sx (and math/ submodules),
                      slice.sx, ascii.sx, strconv.sx, unicode.sx (and unicode/ submodules),
                      flags.sx (the build flags of std)
modules/ffi/          objc.sx, objc_block.sx, opengl.sx, quartzcore.sx,
                      raylib.sx, sdl3.sx
modules/build.sx      @BuildOptions — compile-time build configuration (§10.5)
modules/platform/     bundle.sx, uikit.sx, android.sx, sdl3.sx, ... —
                      windowing/bundling backends
modules/gpu/, modules/ui/   GPU layer + retained UI toolkit
vendors/              vendored C libraries; the bindings sqlite, mbedtls,
                      opus, stb_image, stb_truetype and kb_text_shape
                      (vendors/V/V.sx) are each self-scoped and imported
                      explicitly: @import "vendors/sqlite/sqlite.sx";
                      gives sqlite.Sqlite
```

`@import "modules/std.sx"` gives every prelude name bare, plus `json.parse`,
`fs.exists`, `hash.sha256Hex`, `log.warn`, ... through the carried namespace
tail. std.sx spreads the `mem` scope (`..mem;`), so its surface carries `mem`
and each of its members bare (`Arena`, `create`, `free`, ...). A
self-scoped file supplies its scope on direct import:
`@import "modules/std/mem.sx";` exposes `mem.Arena`. Unscoped files provide bare
access, such as `List` from `modules/std/list.sx`.

A `ufcs` function of `mem` that allocates or frees takes the allocator as its
first parameter, with no default, so its dot spelling is a call on the
allocator wherever mem is spread, std.sx included; a caller wanting the current
one passes `context.allocator`:

```sx
mem :: scope {
    create  :: ufcs (a: Allocator, $T: Type) -> *T;
    make    :: ufcs (a: Allocator, value: $I/@Init($T)) -> *T;
    alloc   :: ufcs (a: Allocator, $T: Type, count: i64) -> []T;
    free    :: ufcs (a: Allocator, x: $T);
    clone   :: ufcs (a: Allocator, src: []$T) -> []T;
    cloneZ  :: ufcs (a: Allocator, src: []$T) -> [:0]T;
    resize  :: ufcs (a: Allocator, slice: []$T, newCount: i64) -> ?[]T;
    realloc :: ufcs (a: Allocator, ptr: *void, old: i64, new: i64, align: i64) -> *void;
}

xs := context.allocator.alloc(i64, 4);
ys := context.allocator.clone(xs);
context.allocator.free(ys);
```

`free` releases one item from `create` or `make` (a pointer), a slice, or a
closure's environment. `allocStringZ :: (size: i64) -> [:0]u8` takes `size`
zeroed bytes from `context.allocator`.

`List(T)`, `HashMap(K, V)` and `IndexMap(K, V)` each keep their allocator in a
field, and no method of theirs takes one: a container grows and frees through
the allocator it kept. The field's default is read where the container is
instantiated ([`context` in a static initializer](#context-in-a-static-initializer)):

```sx
List :: struct ($T: Type) {
    items: []T = .[];
    cap: i64 = 0;
    allocator: Allocator = context.allocator;
}

xs : List(i64) = .{};                       // the allocator of the context it is made in
ys : List(i64) = .{ allocator = arena };    // the one its literal names
```

A copy made by `clone` keeps the allocator current where `clone` is called. A
container in storage no literal wrote (zeroed memory, a `---` field) has no
allocator, and its first growth is undefined. A `List(string)` the compiler
instantiates (a list of `@BuildOptions`, the result of a build query) holds
the field's default as a static initializer reads it.

`HashMap(K, V)` and `IndexMap(K, V)` hash a key to agree with `==`, so two
equal keys have one hash. A slice or array key hashes its elements, a struct
its fields, an optional its presence and payload, and an enum its tag and the
payload of its live variant. A float hashes `-0.0` as `0.0`.

`json` reads and writes JSON, either through the `json.Value` tree or
straight between text and a typed value:

```sx
json :: scope {
    UnknownFieldPolicy :: enum { ignore; fail; }
    Options  :: struct { unknownFields: UnknownFieldPolicy = .ignore; }
    ToJson   :: constraint { toJson :: (self: *Self, w: *Writer) -> !Error; }
    FromJson :: constraint { fromJson :: (self: *Self, p: *Parser, opt: Options) -> !ParseError; }

    parse     :: ($T: Type = Value, src: string, opt: Options = .{}) -> (T, !ParseError);
    stringify :: (v: $T) -> (string, !Error);
    // Writer.write   :: (self: *Writer, v: $T) -> !Error   — a document, then a flush
    // Writer.value   :: (self: *Writer, v: $T) -> !Error   — one value
    // Parser.readInto  :: (self: *Parser, out: *$T, opt: Options = .{}) -> !ParseError
    // Parser.skipValue :: (self: *Parser) -> !ParseError
}
```

A value is written by its type: `bool`; an integer or a float as a number (a
NaN or an infinity raises `Error.NonFinite`); `string` and `[:0]u8` as a
string; `?U` as `null` or the `U`; `[N]U`, `[]U` and `List(U)` as an array; a
struct as an object of its fields in declaration order; a payload-free variant
as its name, `"none"`, and a variant with a payload as `{"circle": 1.5}`; an
`any` by the type its tag names; `json.Value` and `json.Object` as the tree. A
type conforming to `ToJson` writes itself, and a type with no JSON form is a
compile error at the instantiation. `json.parse(T, src)` reads the same
mapping back. Its result starts as `@default` (uninitialized when `T` conforms
to `FromJson`) and each member the document carries is read into its field in
place, so a member the document leaves out keeps its default at any depth. A
key no field names is skipped without allocating, or raises `UnknownField`
under `.{ unknownFields = .fail }`. A well-formed document that does not fit
`T` raises `TypeMismatch` (a fraction or an exponent read into an integer among
them), `NumberOutOfRange`, `LengthMismatch` (an array of other than `[N]U`'s
length) or `UnknownVariant`. A `FromJson` type that does not take a value says
why with `Refused`, whose payload is the reason, in the parser's allocator.
Slices, lists and `[:0]u8` strings come from the
parser's allocator, the `context.allocator` current at the call, as does the
string `json.stringify` returns; an unescaped `string` is a view into `src`.
`json.parse(src)` is `json.parse(json.Value, src)`.

`modules/std/http.sx` is a scope facade:

```sx
http :: scope {
    ..@import "modules/std/http/types.sx";
    ..@import "modules/std/http/tls.sx";
    ..@import "modules/std/http/router.sx";
    ..@import "modules/std/http/server.sx";
    ..@import "modules/std/http/client.sx";
    ..@import "modules/std/http/h2.sx";
}
```

Part-files declare their surface at top level. Single-file helpers are
`private`; shared helpers live in a plain-imported `http/wire.sx`. The
facade has no part-file namespaces such as `http.tls`; direct part-file
imports are legal. `std.sx` does not contain `http`: programs import
`modules/std/http.sx` explicitly. `modules/ui.sx` uses this scope-facade shape.

---

## 10. CLI & Cross-Compilation

### Commands

```
sx run <file.sx>             Compile and run
sx build <file.sx>           Compile to binary
sx test [options] [paths...] Discover and run `@test` blocks
sx lsp                       Start language server (LSP)
sx --batch                   Run sx commands that stdin gives, one after the other
```

`sx --batch` reads jobs on stdin. A job is the argument count, then each
argument after `sx`, each ended by a NUL byte. The answer to a job on stdout
is the line `exit <code> <stdout length> <stderr length>` (or `signal
<number> ...` when the job ended on a signal), then the job's stdout and its
stderr. The worker parses the files that `modules/std.sx` reaches once, and
runs each job in a forked process: a job sees no state of an earlier job. A
job that runs longer than 180 seconds ends on SIGALRM. Windows has no fork,
so `sx --batch` exits 1 there.

### Testing (`@test` and `sx test`)

Tests are first-class declarations with an implicit inferred error channel
(`-> !`) and zero runtime cost in normal builds (`sx build` / `sx run` prune
all `@test` bodies before lowering and set `@host.isTest == false`).

```sx
@import "modules/std.sx";

@test("addition", stage = .both) {
    try test.expectEqual(2 + 2, 4);
}

@test("opt out of leak check", checkLeaks = false, serial = true) { ... }
@test("planned work", skip = "tracked in issue #42") { ... }
```

`@test("name", ...)` is legal at file top level, inside `scope { ... }` (where
it has access to file-local `private` declarations), and inside module-scope
`inline if` / `inline match` / `inline for`. `private @test(...)` is a parse
error. Named options (all optional, at most once each):

- `stage = .runtime` (default) | `.comptime` | `.both` — controls whether the
  test runs in native AOT workers, in the compiler's comptime VM, or both.
- `checkLeaks = true` (default) | `false` — wraps each runtime test in a
  `TrackingAllocator` (`context.allocator`) and fails on any unfreed allocation.
- `serial = false` (default) | `true` — runs exclusively after the parallel
  worker pool drains.
- `skip = ?string` (default `null`) — statically skips the test with a reason.

`sx test [options] [paths...]` defaults to `.`, walks directories recursively
(unless `--shallow`), skips hidden/build directories and files containing no
`@test`, and executes only tests authored in targeted files (imported
dependencies do not contribute tests). Composable flags:

- `path.sx::pattern` — target a file and add a filter pattern
- `--filter <pattern>` (repeatable, OR'd), `--exclude <pattern>`, `--exact`, `--list`, `--allow-empty`
- `--jobs <N>` (default: the CPU count, at most 16), `--timeout <secs>`, `--fail-fast`, `--update-goldens`, `--verbose`, `--nocapture`, `--direct`, `--slowest [N]` (default 10)
- `--no-run`, `-o <path>`, `--opt <level>` (defaults to `debug`), `--flag <name>=<true|false>` (repeatable), `--emit-obj`, `--no-cache`, `--time`, `--progress-interval <secs>`
- `--self-contained` links the test binary with the C library that `zig` carries, as `sx build` does. With `--target` and `--no-run` it builds a test binary for another system.

A `--filter` that matches no test exits 1 with an error that names the
filters. `--allow-empty` makes such a run exit 0. A failed test names the
command that runs it alone: `sx test '<file>::<name>' --exact`. `--direct`
names each test before it runs it, so a crash shows which test it is in.
`--slowest [N]` lists the N runtime tests of the longest run after the
summary. `--time` also names the decision about the cached test binary: a
hit, a miss, or why the cache is off or does not store the binary. A test
binary that ends on a signal gives the name of the signal.

The test files of one directory are a package. When the targeted files are
in more than one directory, `sx test` compiles each package into a test
binary of its own, under its own cache key. It does not do this with `-o`,
`--emit-obj` or `--no-run`. The compiles run in `sx test` processes, up to
the CPU count at one time. As the compile of a package ends, `sx test`
prints its output and runs its binary. The binaries run one after the
other. At the end, `sx test` prints the sum of the packages: `✓  <N>
packages: <passed> passed · <failed> failed · <skipped> skipped`, and `<K>
not compiled` for each package whose compile failed. The mark is `✗` when a
package failed, also when its binary ended on a signal. A filter that
matches no test in any package exits 1, also with `--list`.

A `--flag` name sets the flag in each package that has it. A name that no
package has is an error, and no test runs.

On a terminal, `sx test` shows the compile as one transient `Compiling` line.
Elsewhere it writes a `⋯ Compiling <files>... (<N>s)` line each
`--progress-interval` seconds (default 30) until the compile completes. A
compile that ends within the interval writes no such line. The run of the
tests then writes a `⋯ Testing <done>/<total> done (<N>s)` line each
interval in the same way.

Assertion, allocation-stats, temporary-directory, golden-file, and formatting
helpers live in `modules/std/test.sx` (`test.expect`, `test.expectEqual`,
`test.expectNotEqual`, `test.expectApproxEqual`, `test.expectError`,
`test.expectNull`, `test.expectNonNull`, `test.fail`, `test.skip`,
`test.allocStats`, `test.tmpDir`, `test.expectGolden`, `test.expectGoldenBytes`,
`test.printTo`). `test.printTo(out, fmt, ..args)` formats like `print` into the
`StringBuilder` at `out`. `test.tmpDir()` makes its directory in
`process.tempDir()`: `$TMPDIR`, else `/tmp`.
Compiler contracts `@TestEntry` and `@tests() -> []@TestEntry` expose the
compiled test table to `modules/test_runner.sx`.

Warnings are reported on a **successful** compile too, before the program runs;
a warnings-only build still exits 0.

### Options

| Flag | Description |
|------|-------------|
| `--target <target>` | Target triple or shorthand (default: host) |
| `--cpu <name>` | LLVM CPU name for the sx code and the `@import c` sources (default: `apple-m1` on macOS `aarch64`, `generic` on other targets). `native` gives the name and the features of the host CPU, and is an error with a `--target` of another architecture. A name that the LLVM target does not know is an error |
| `--features <list>` | LLVM target features of the sx code and the `@import c` sources (`+lse,-neon`). With `--cpu native` the list follows the host features and wins |
| `--opt <level>` | Optimization: `debug`/`0`, `1`, `2`, `shield`, `performance`/`3` (default: `debug`). `shield` optimizes as `performance` does |
| `--flag <name>=<true\|false>` | Sets the `@flag` constant `<name>` (repeatable). One name given two times is an error |
| `--flags` | `sx build <file> --flags` lists each flag of the program with its value and its place (`search.sorted=true  app.sx:3`) and writes no output file. The values obey `--opt`, `--flag` and `--target`. With another command it is an error |
| `--code-model <model>` | `default`, `tiny`, `small`, `kernel` or `large` (default: `default`, the choice of the target). A model that LLVM does not compile the target with is an error: AArch64 has no `kernel` model and has `tiny` on ELF alone, and x86-64 has no `tiny` model. `large` on AArch64 ELF takes `--reloc-model static` |
| `--reloc-model <model>` | `static` or `pic` (default: `pic`). `static` compiles the `@import c` sources with `-fno-pic` |
| `--no-builtins` | LLVM takes no call as a call of a C library function that it knows: it does not fold, replace or form such calls (`"no-builtins"` on each function, `-fno-builtin` for the `@import c` sources) |
| `-o <path>` | Output path (overrides `outputPath`) |
| `--compile-only` | `sx build` writes the object of the program (`<name>.o`, or `-o`) at the `--opt` level and links nothing. The build driver does not run. A program that compiles C sources is an error. `sx run` compiles the program and does not run it: with `--cache` it stores the object in the cache, so a later `sx run --cache` of the same program skips the compile |
| `--linker-script <path>` | The linker script of a `.none` or `.sox` link (`linkerScript`). On another target it is an error at the link |
| `--entry <symbol>` | The entry symbol of the link (`entry`): `-e <symbol>` to `ld.lld` on a `.none` or `.sox` target, `/entry:<symbol>` to `lld-link` on a `.uefi` target and to `link.exe` or `lld-link` on Windows. On another link it is an error |
| `--linker <cmd>` | The linker command (default: `cc`; `link.exe` on Windows; the `ld.lld` of a found `zig`, else `ld.lld`, on a `.none` or `.sox` target; the `lld-link` of a found `zig`, else `lld-link`, on a `.uefi` target) |

### Cache

`sx` keeps compiled artifacts in `.sx-cache` in the working directory:

- `c/<hh>/<key>.o`: the object of each `@import c` source. It does not depend on the `sx` compiler. A linked build gives the linker each such object at this path. The key of an object includes the content of the source, of the headers of its unit, and of each file that the source reaches.
- `sx-<compiler>/<hh>/<key>.run` and `<key>.test`: the `sx run --cache` objects and the `sx test` binaries of one compiler. The key of a `.test` binary includes the content of the headers and the sources of each `@import c` unit, and of each file that they reach. The key of a `.run` object includes the content of the headers and of the files that they reach: `sx run` compiles the sources through `c/` on each run.
- `sx-<compiler>/<hh>/<key>.test-comptime`: the counts of the compile-time tests of a run whose compile-time tests all passed. Its key is the key of the test binary and the `--filter`, `--exclude` and `--exact` of the run. A later run with the same key takes the counts and does not lower the program to run these tests again. A run that also selects runtime tests takes the counts only when its test binary is in the cache. A `--verbose` or `--nocapture` run does not use the record.
- `sx-<compiler>/used`: its modification time is the last use of the generation of that compiler.

A C file reaches the files of its `#include` directives and the files that those files reach. A quoted `#include "x"` resolves in the directory of the file that holds it, then in the directories of the `@include` headers of the unit. An angle `#include <x>` resolves in the directories of the `@include` headers only. An `#include` that resolves in none of these directories, such as `<stdio.h>`, reaches no file.

`<hh>` is the first two hex digits of the key. When more than one `@import c` source misses the cache, at most 16 `sx` worker processes (and at most the CPU count minus 2) compile them.

At most once a minute, `sx run`, `sx build` or `sx test` removes from `.sx-cache` the generations of other compilers, the files at its top, stale lock and staging files, and the least recently used entries while the cache is larger than `SX_CACHE_MAX_MB` MiB (default 2048, also when the variable is empty). It keeps each file and generation used in the last 10 minutes, and each lock file that a build holds.

### Target Shorthands

The `--target` flag accepts shorthand aliases for common targets:

| Shorthand | Expands to |
|-----------|-----------|
| `wasm`, `emscripten` | `wasm32-unknown-emscripten` |
| `macos`, `macos-arm` | `aarch64-apple-macos` |
| `macos-x86` | `x86_64-apple-macos` |
| `linux`, `linux-x86` | `x86_64-unknown-linux-gnu` |
| `linux-arm` | `aarch64-unknown-linux-gnu` |
| `win64` | `x86_64-windows-msvc` |
| `win64-gnu` | `x86_64-windows-gnu` |
| `aarch64-none`, `aarch64-sox` | `aarch64-unknown-none-elf` |
| `x86_64-none`, `x86_64-sox` | `x86_64-unknown-none-elf` |
| `x86_64-uefi` | `x86_64-unknown-uefi` |

Full triples are also accepted and passed through as-is.

The architecture of a Windows triple is `x86_64` or `aarch64`. A 32-bit triple
is an unsupported target, on Windows as on Linux.

A `*-none` target is a bare-metal EL1 kernel (`@host.os == .none`). A `*-sox`
target is an EL0 program on sox (`@host.os == .sox`). The two have the same
LLVM triple, and neither has the error-trace runtime. Neither runs a CPU probe:
`@cpu.has` of a feature that the baseline CPU does not have is `false`. Each
function of an x86-64 `.none` kernel has `noredzone`, and its `@import c`
sources compile with `-mno-red-zone`.

The link of a `.none` or `.sox` target is
`ld.lld -static --nostdlib -z max-page-size=4096`, then `-T <linkerScript>` and
`-e <entry>` when they are set, the objects, the `-L` paths, the libraries and
the `--lflags`. The output is a static ELF executable with no C library.

An `x86_64-uefi` target is a UEFI application (`@host.os == .uefi`): a PE32+
image that the firmware loads. Its C convention is Microsoft x64, and it has
no C library, no error-trace runtime and no CPU probe. No function calls
`__chkstk`: each sx function has `"no-stack-arg-probe"`, and its `@import c`
sources compile with `-mno-stack-arg-probe`. The link is
`lld-link /subsystem:efi_application /nodefaultlib`, then `/entry:<entry>` when
it is set, `/out:<output>`, the objects, the `/libpath:` paths, the libraries
and the `--lflags`. `sx build` names the output `<name>.efi` when no `-o` is
given.

```sx
efi_main :: (image: *void, system: *SystemTable) -> u64 @export("efi_main") { … }
```
```
sx build boot.sx --target x86_64-uefi --entry efi_main -o EFI/BOOT/BOOTX64.EFI
```

---

## 10.5 Bundling and Post-Link Callbacks

Platform-specific bundling (Apple `.app`, Android `.apk`, a Linux folder, a
Windows `.msi`) lives in
[library/modules/platform/bundle.sx](library/modules/platform/bundle.sx).
The compiler shrinks to: parse → IR → codegen → link → invoke a sx
function. Bundling, codesigning, manifest generation, Java compilation
(via `javac` + `d8`), etc. are all sx code running in the IR
interpreter post-link.

### Discovery

Users opt in **explicitly** from their own `@run` block:

```sx
@import "modules/build.sx";
@import "modules/platform/bundle.sx";

@run {
    opts := @buildOptions();
    opts.bundlePath = "MyApp.app";
    opts.bundleId = "com.example.app";
    @onBuild(bundleMain);
}
```

Programs that don't register a callback simply don't bundle — the
linked binary is produced and nothing further runs. There is no
stdlib default and no implicit prelude.

`@onBuild(cb: (opt: *@BuildOptions) -> bool)` registers the callback; the
last registration wins, and a `false` return fails the build. The CLI bundle
flags (`--bundle <path>` / `--apk <path>`, `--bundle-id`, `--app-version`,
`--build-number`, `--uses-non-exempt-encryption <true|false>`,
`--codesign-identity`, `--provisioning-profile`, `--manifest`, `--keystore`)
set the matching `@BuildOptions` field, so the bundler reads one state whichever
way it was set.

### @BuildOptions surface

`@BuildOptions` is a struct in [library/modules/build.sx](library/modules/build.sx)
whose fields are the build state. The compiler keeps one snapshot of the
instance between comptime evaluations: `@buildOptions()` materializes it into
the evaluation that asks, the build callback receives it as its argument, and
what an evaluation wrote is what the next one reads. The compiler reads and
writes fields by name (the linker takes `linkFlags`; the compiler fills
`mainDir` before the first `@buildOptions()`, and the driver fills
`binaryPath`, `targetTriple` and the target lists before the callback runs);
the field order is the `@BuildOptions` contract. Before the callback runs, a
build flag (`-o`, `--bundle`, `--keystore`, `--linker-script`, …) sets its field
over the value that `@run` wrote; a field whose flag is not given keeps the
`@run` value.

The callback itself is an ordinary sx function — default ABI, implicit Context —
registered with `@onBuild`. Nothing marks it compile-time: it stays out of the
binary because no runtime root reaches it.

| Field | Written by | Purpose |
|-------|------------|---------|
| `linkFlags: List(string)` | `addLinkFlag(flag)` | extra linker flags |
| `frameworks: List(string)` | `addFramework(name)` | `-framework <name>` (Apple) |
| `assetDirs: List(AssetDir)` | `addAssetDir(src, dest)` | directories of runtime assets to bundle: the contents of `src` go at `dest` under the bundle's asset root, where [`assets.read`](#assetssx-stdlib-module) reads them |
| `outputPath: string` | `@run` | linked binary path |
| `wasmShell: string` | `@run` | custom WASM shell template |
| `linkerScript: ?string`, `entry: ?string` | `@run` or CLI | the linker script of a `.none` or `.sox` link, and the entry symbol of a `.none`, `.sox`, `.uefi` or Windows link; `null` leaves them to the linker |
| `mainDir: string` | compiler | the directory that holds the main file, spelled as the compiler opens that file: from the working directory of `sx`, or absolute when the main file is outside it. The `file` of a source site outside the library is relative to it, so `pathJoin(mainDir, site.file)` is a path `fs` opens |
| `binaryPath: string` | compiler | path of the freshly-linked binary |
| `compilerPath: ?string`, `compilerOnWindows: bool` | compiler | the path of the compiler that runs the build, `null` where the host does not tell it, and whether it runs on Windows; `@host.os` is the system of the target here |
| `bundlePath: string`, `bundleId: string` | `@run` or CLI | `.app` / `.apk` / `.msi` output, or the folder of a Linux package; iOS `CFBundleIdentifier` / Android package / the name of the folder that an installed Linux or Windows app has |
| `appVersion: ?string`, `buildNumber: ?string` | `@run` or CLI | the app's version and build number: `CFBundleShortVersionString` and `CFBundleVersion` on macOS and iOS (`0.1` and `1` when null), `android:versionName` and `android:versionCode` (`1.0` and `1` in a synthesized manifest), which a supplied manifest's own give way to, where the build number is an integer; on Windows a version that starts with up to three numbers, no higher than 255.255.65535 (`0.1` when null), and the fourth number of the version that the program shows |
| `usesNonExemptEncryption: ?bool` | `@run` or CLI | `ITSAppUsesNonExemptEncryption` in a macOS and an iOS `Info.plist`, which App Store Connect otherwise asks of each build it takes; `null` writes no key |
| `automaticGraphicsSwitching: ?bool`, `applicationCategory: ?string`, `copyright: ?string` | `@run` | macOS `Info.plist`: `NSSupportsAutomaticGraphicsSwitching`, `LSApplicationCategoryType` (`public.app-category.developer-tools`) and `NSHumanReadableCopyright`; `null` writes no key. The version of a Windows program has the copyright too |
| `icon: ?string` | `@run` | the app's icon: a square image `sips` reads (a PNG, an SVG), which the bundler scales to what the target takes, on a host that has `sips`. A Linux and a Windows package take a square PNG or SVG and need no tool: the first holds the file, and the program of the second has the sizes that Windows shows. `null` bundles none |
| `codesignIdentity: string`, `provisioningProfile: string` | `@run` or CLI | Apple signing identity (`-` = ad-hoc); the provisioning profile, which an iOS device build needs and a macOS build takes: `.mobileprovision` or `.provisionprofile` |
| `publisher: ?string` | `@run` | Windows: the publisher that the list of installed apps shows, the bundle id when null |
| `windowsSignCommand: ?string` | `@run` | Windows: the command of the shell that signs a file in place, run for the program and then for its package, with the quoted path of the file for each `{file}`; `null` signs nothing |
| `targetTriple: string` | compiler | canonicalized target triple |
| `targetFrameworks`, `targetFrameworkPaths: List(string)` | compiler | linker `-framework` names and `-F` search paths (for `Frameworks/` embed) |
| `manifestPath: string`, `keystorePath: string` | `@run` or CLI | Android AndroidManifest.xml and keystore overrides |
| `androidSigningKey: ?AndroidSigningKey` | `@run` | Android: the key in the keystore that signs the APK, `.{ alias, storePassword, keyPassword }`. Each password is a source apksigner reads, `pass:<password>`, `env:<variable>` or `file:<path>`; a null `alias` takes the keystore's one key, and a null `keyPassword` the keystore's password. Null signs with the debug key |
| `androidLabel: ?string`, `androidTheme: ?string` | `@run` | Android: the app's name, `android:label` in a synthesized manifest (the library's name when null), and the style resource of its main class's Activity (`@android:style/Theme.DeviceDefault.NoActionBar` when null) |
| `androidMinSdk: ?i64`, `androidTargetSdk: ?i64` | `@run` | Android: the API levels of a synthesized manifest's `<uses-sdk>` (`21` and `34` when null) |
| `urlSchemes`, `linkDomains: List(string)` | `addUrlScheme(scheme)`, `addLinkDomain(domain)` | the URL schemes the app opens, and the domains whose https links it opens |
| `backgroundFetch: bool` | `@run` | iOS: the app runs a background fetch, whose task identifier is the bundle identifier with `BACKGROUND_FETCH_TASK_SUFFIX` (`.backgroundFetch`) |
| `pushNotifications: bool` | `@run` | iOS and macOS: the app registers for pushes, so it claims the `aps-environment` entitlement, on macOS `com.apple.developer.aps-environment` and only with a provisioning profile that grants it |
| `iosDeviceFamilies: IosDeviceFamilies` | `@run` | iOS: the device families the app runs on at the device's own size, `.iphone` (the default), `.ipad` or `.iphoneAndIpad`; an iPad runs an app whose families leave it out in an iPhone-sized window |
| `iphoneOrientations: ?IosOrientations` | `@run` | iOS: the interface orientations the app supports on the iPhone, a set of the `IosOrientations` flags `.portrait`, `.portraitUpsideDown`, `.landscapeLeft` and `.landscapeRight`; null (the default) declares none, and the iPhone takes UIKit's default |
| `androidPermissions: List(string)` | `addAndroidPermission(name)` | Android: permissions the app takes beyond the platform's |
| `androidReceivers: List(AndroidReceiver)` | `addAndroidReceiver(.{ path, action, permission })` | Android: sx receivers exported to the senders of `action` that hold `permission` |
| `jniClassRuntimePaths`, `jniClassJavaSources`, `jniClassSuperclasses: List(string)` | compiler | every sx-defined `@JniClass`'s Java source and fully-qualified superclass for the APK bundler, by runtime path |
| `jniMainRuntimePaths: List(string)` | compiler | the `main = true` classes among them; the manifest launches the first |

`isMacos()`, `isIos()`, `isIosDevice()`, `isIosSimulator()` and `isAndroid()`
are the per-target predicates over `targetTriple`. Strings are `""` when unset.

### `fs.sx` and `process.sx` stdlib modules

The bundler is implemented in sx; its calls into `fs.sx` / `process.sx`
work both at runtime through the dynamic linker and at `@run` / post-link
on the machine that runs the compiler. At compile time each `fs` function and
`fs.File` method takes its `if @comptime.active` arm, which calls the
`@comptime.fs` intrinsics of
[library/modules/std/fs/comptime.sx](library/modules/std/fs/comptime.sx). The
comptime evaluator services them on the libc of that machine, with its flags,
layouts and errno, whatever the target of the build: a `@run` of an Android or
Windows build on a macOS host reads and writes the macOS files as a macOS
build does. A host error becomes the member of the same name of the
intrinsic's error set, else its `Unexpected` member with the host errno. Any other
extern call at compile time goes through the host-FFI dispatch in
[src/ir/host_ffi.zig](src/ir/host_ffi.zig) (a `dlsym(RTLD_DEFAULT)` +
arity-switched cdecl trampoline).

[library/modules/std/fs.sx](library/modules/std/fs.sx) works on POSIX systems
and on 64-bit Windows. A path is UTF-8 on each of them:

| Function | Purpose |
|----------|---------|
| `fs.openFile(path, mode) -> (fs.File, !OpErr)` | open a handle |
| `fs.readFile(path) -> (string, !OpErr)` | the whole content |
| `fs.writeFile(path, data) -> !OpErr` | create / truncate / write |
| `fs.appendFile(path, data) -> !OpErr` | append |
| `fs.copyFile(src, dst) -> !OpErr` | the bytes of `src` in `dst`, which it creates or truncates |
| `fs.deleteFile(path) -> !OpErr` | remove a file |
| `fs.deleteDir(path) -> !OpErr` | remove an empty directory |
| `fs.createDir(path) -> !OpErr` / `fs.createDirAll(path) -> !OpErr` | one directory / each missing directory of the path |
| `fs.move(old, new) -> !OpErr` | rename |
| `fs.setMode(path, mode) -> !OpErr` | the permission bits. Windows keeps one of them: a mode with no write bit is a read-only file |
| `fs.exists(path) -> (bool, !OpErr.Canceled)` | false where the path names nothing |
| `fs.basename(p) -> string` / `fs.dirname(p) -> string` | text-only path split |
| `fs.realPath(path) -> (string, !OpErr)` | absolute, with `.`, `..` and symlinks resolved |
| `fs.listDir(path) -> ([]string, !OpErr)` | the names of a directory's entries without `.` and `..` |
| `fs.symlink(target, path) -> !OpErr` | a link at `path` holding `target` as given |
| `fs.readLink(path) -> (string, !OpErr)` | the target a link holds, as stored |

`fs.File` is a small value-typed handle: `handle: ?i64`, null when the file
is closed, with methods `isOpen / open / close / read / write / seekTo`. `open`
gives the handle of an open file and raises `InvalidArgument` for a closed one.
`fs.Dir` holds `handle: ?i64`, where null is the current working directory:
`fs.cwd()` is `Dir{}`, and its `close` closes nothing. The directory slots of
`Io` take the `?i64` of a `Dir`, and the POSIX code gives AT_FDCWD for null.

[library/modules/std/process.sx](library/modules/std/process.sx):

| Function | Purpose |
|----------|---------|
| `process.run(cmd: string) -> (process.ProcessResult, !ProcErr)` | runs `cmd` in `/bin/sh`, or in `cmd.exe` on Windows, and captures stdout + exit |
| `process.env(name: string) -> ?string` | the value of the variable, null if unset. On Windows it is UTF-8 |
| `process.findExecutable(name) -> (string, !OpErr)` | the first directory of `PATH` that holds `name`. Windows adds `.exe` to a name with no extension |

Every path, command and name is a `string`. A returned `string` is the
caller's to free, but the ones of `fs.basename` and `fs.dirname`, which borrow
from the path. The slice `fs.listDir` returns and each name in it are the
caller's too.

`process.ProcessResult` is `{ exitCode: i32, stdout: string }`. The post-link
bundler invokes `codesign`, `plutil`, `security`, `aapt2`, `javac`,
`d8`, `keytool`, `apksigner`, etc. through `process.run`.

### `assets.sx` stdlib module

[library/modules/std/assets.sx](library/modules/std/assets.sx) reads the assets
a build bundles with `addAssetDir(src, dest)`:

```sx
icon := assets.read("art/icon.png") ?? { return; };   // opts.addAssetDir("app/art", "art")
defer context.allocator.free(icon);
```

`assets.read(path) -> ?string` gives the bytes of the asset at `path`, owned,
from `context.allocator`; null when the bundle holds none there. `path` is
relative to the bundle's asset root: `dest`, then the file's path under `src`.

| Target | Asset root | Read |
|--------|------------|------|
| macOS `.app` | `<bundle>/Contents/Resources/` | `fs.readFile`: the SDL platform starts a bundled app in the root |
| iOS `.app` | `<bundle>/` | `fs.readFile`: the UIKit platform starts the app in the root |
| Android `.apk` | `assets/` in the archive | the Activity's `AAssetManager`, which `sxAndroidForwardAssets(env, activity)` hands to `assets.installAndroidManager` from `onCreate`; null before it has |
| Linux package | `<app>/resources/` | `fs.readFile`: the app starts in the root |
| Windows `.msi` | `<app>\resources\` | `fs.readFile`: the app starts in the root |
| unbundled | the directory the program starts in | `fs.readFile` |

`GlyphCache.addFace(path, …)` reads a relative `path` as an asset and an
absolute one as a file of the device.

### Apple `.app` flow (`bundle.sx::bundleMain`)

`bundleMain` branches on `opts.isAndroid()` first; the remaining body is
the Apple path. Per target:

| Step | macOS | iOS sim | iOS device |
|------|-------|---------|------------|
| Stage `<bundle>` (rm-rf + mkdir + copy binary + set exe bit) | ✓ | ✓ | ✓ |
| Write `Info.plist` | minimal `CFBundle*` + `LSMinimumSystemVersion`, the version the executable is linked for + `NSHighResolutionCapable` + `NSPrincipalClass` `NSApplication` | + `MinimumOSVersion` 15.0, the deployment target the binary and the C objects are built for + `LSRequiresIPhoneOS` + `UIApplicationSupportsIndirectInputEvents`, so that UIKit gives a click of a mouse as one + `UILaunchScreen` + `UIApplicationSceneManifest` + what the bundle is built with, which App Store Connect validates: `CFBundleSupportedPlatforms` (`iPhoneSimulator`), `DTPlatformName` (`iphonesimulator`), `DTPlatformVersion`, `DTPlatformBuild`, `DTSDKName`, `DTSDKBuild` (`xcrun --sdk <sdk> --show-sdk-version` / `--show-sdk-build-version`), `DTXcode` (the `xcodebuild -version` in four digits, `26.0.1` as `2601`), `DTXcodeBuild`, `DTCompiler`, `BuildMachineOSBuild` (`sw_vers -buildVersion`) | + same with `iPhoneOS` / `iphoneos`, and `UIRequiredDeviceCapabilities` `arm64` |
| List `iosDeviceFamilies` in `Info.plist` | — | `UIDeviceFamily` holds 1 for the iPhone and 2 for the iPad; with the iPhone, `UISupportedInterfaceOrientations` holds the `iphoneOrientations` the app states; with the iPad, `UISupportedInterfaceOrientations~ipad` holds the four orientations, which iPadOS requires, with the launch screen, of an app it resizes in Split View | same |
| Claim the app's links and fetch in `Info.plist` | `CFBundleURLTypes` for `urlSchemes` | + `UIBackgroundModes` `fetch` and `BGTaskSchedulerPermittedIdentifiers` for `backgroundFetch` | same |
| Bundle `icon`, staged in `<bundle>.icon` | the ten sizes of an iconset (`sips`), packed by `iconutil` into `Contents/Resources/AppIcon.icns`, which `CFBundleIconFile` names | the `AppIcon` set of an asset catalog holding the icon at 1024 pixels, compiled by `xcrun actool` for the devices of `iosDeviceFamilies` into `Assets.car` and the loose `AppIcon60x60@2x.png` and `AppIcon76x76@2x~ipad.png`; the `CFBundleIcons` `actool` reports (the loose files and `CFBundleIconName`) goes into `Info.plist`, and with the iPad its `CFBundleIcons~ipad` | same, with a warning when the scaled icon has an alpha channel, which App Store Connect refuses |
| Embed provisioning profile to `<bundle>/embedded.mobileprovision` | — | — | when `opts.provisioningProfile` set |
| Embed `Frameworks/<Name>.framework/` (recursive `cp -R` per `-F` search path) | — | when present | when present |
| Extract entitlements (`security cms -D` + `plutil -extract Entitlements` + `plutil -extract ApplicationIdentifierPrefix.0` + `plutil -replace application-identifier` resolving `<TEAM>.*` → `<TEAM>.<bundleId>`) | — | — | when `opts.provisioningProfile` set |
| Claim `linkDomains` as `applinks:<domain>` in `com.apple.developer.associated-domains`, which the profile must grant | — | — | when `linkDomains` is set |
| Name the app in `application-identifier`, under which the keychain keeps its items | — | the bundle id, linked into the binary's `__TEXT,__entitlements` section from `<output>.entitlements.plist`, which the bundler removes after the link | the extracted `<TEAM>.<bundleId>` |
| Claim pushes in `aps-environment` | — | `development`, in the same section | the profile's, which it must grant |
| Codesign | ad-hoc (`-`) | ad-hoc | `--sign <identity> --entitlements <ent>` |

### Android `.apk` flow (`bundle.sx::androidBundleMain`)

The Android branch:

1. **Discover SDK** — `$ANDROID_HOME` → `$ANDROID_SDK_ROOT` → `$HOME/Library/Android/sdk`.
2. **Find highest `build-tools` / `platforms` subdir** — `process.run("ls -1 <parent> | sort -V | tail -1")`. The classes of `modules/platform/android_app.sx` need the platform of API 34 or newer to compile.
3. **Stage `<apk>.stage/lib/arm64-v8a/<libfoo.so>`** — `fs.copyFile` from the linked output.
4. **Manifest** — user-supplied via `opts.manifestPath`, or synthesized:
   - `NativeActivity` shape when no `main = true` is declared.
   - `main = true` Activity shape with `android:name="<runtime_path_with_dots>"` + `android:hasCode="true"` otherwise. The Activity is `singleTask`, so a link reaches the running instance through `onNewIntent`; a `VIEW` intent filter opens the `urlSchemes`, and an `autoVerify` one the https links of the `linkDomains`. Each class whose superclass is `android.app.job.JobService` is a `<service>` bound by `BIND_JOB_SERVICE`, with the `RECEIVE_BOOT_COMPLETED` and `INTERNET` permissions, and each whose superclass is `android.content.BroadcastReceiver` a `<receiver>`: one `androidReceivers` claims (`addAndroidReceiver`) is exported to the senders holding its `permission` and filters its `action`, any other is unexported. The app takes each permission `androidPermissions` claims (`addAndroidPermission`): an app that notifies claims `POST_NOTIFICATIONS`, which `vendors/fcm` claims. The `<application>` opts in to `enableOnBackInvokedCallback`, and the Activity takes `androidTheme`.
   - Either shape takes `androidLabel`, `androidMinSdk` and `androidTargetSdk`, names the app's `icon` on its `<application>`, `android:icon="@mipmap/ic_launcher"`, and sets `android:extractNativeLibs="false"`, so from API 23 the library maps from the APK.
5. **Compile the sx-defined classes' Java sources** — each loads the app's library in its static initializer, since the system can start a service in a process no Activity ran in. Write each entry's `javaSource` to `<stage>/java/<pkg>/<Cls>.java`, run `javac --release 11 -classpath <android.jar>` to `<stage>/classes/`, run `d8 --release --lib <android.jar> --output <stage>` to produce `<stage>/classes.dex`. `javac` discovered via `$JAVA_HOME/bin/javac` then `command -v javac`.
6. **`aapt2 link -I <android.jar> --manifest <m> -o <unaligned>`**. With an `icon`, `sips` scales it to `<stage>/res/mipmap-<density>/ic_launcher.png` (48, 72, 96, 144 and 192 pixels from `mdpi` to `xxxhdpi`), `aapt2 compile --dir <stage>/res -o <stage>/res.zip` compiles them, and the link takes `res.zip`. With a supplied manifest, the link takes `--version-name <appVersion> --version-code <buildNumber> --replace-version` for those that are set.
7. **Append archives** — `zip -q -r -0 <unaligned> lib/`, which stores the library uncompressed, then `zip -q <unaligned> classes.dex` (if dex was produced), then `zip` each registered asset dir at `assets/<dest>`.
8. **`zipalign -P 16 -f 4 <unaligned> <aligned>`**, which puts the stored library at a 16 KB page (build-tools 35 on). The NDK link gives the library's segments 16 KB alignment (`-Wl,-z,max-page-size=16384`), so a device with 16 KB pages (Android 15 on) loads it.
9. **Debug keystore** — without `androidSigningKey`, `keytool -genkeypair -keystore <path>` on first use; defaults match Android Studio (`androiddebugkey` alias, password `android`).
10. **`apksigner sign --ks <ks> --ks-pass <storePassword> [--key-pass <keyPassword>] [--ks-key-alias <alias>] --out <apk> <aligned>`**, with `androidSigningKey`, else with the debug key (`pass:android` for both passwords, alias `androiddebugkey`). Each value is single-quoted for `/bin/sh`.
11. Clean intermediates (keep `<apk>.stage/` for inspection if it lasts the build).

### Linux package flow (`linux_package.sx::linuxBundleMain`)

The package is a folder with the app, its assets, the shared libraries that it
needs, and the scripts `install` and `uninstall`. `install` puts the app in
`~/.local/lib/<bundleId>` and its icon and desktop entry, which claims the
`urlSchemes`, in `~/.local/share`, for the user that runs it. The libraries come
from the folders of `-L`, then from those of `--sysroot` or the system. glibc, the
runtimes of C and C++, and the libraries of the display server and of the GPU
driver stay the system's.

### Windows `.msi` flow (`windows_package.sx::windowsBundleMain`)

The bundler draws the icon and writes the installer itself, on any host. It runs
that part as a program of the host, with the compiler at `compilerPath`.

1. **Resources**, linked into the program: the icon in its sizes, the version, and
   a manifest that gives the app the pixels of each display. The program opens no
   console.
2. **Libraries**: each `.dll` that the program needs, and that those need, from the
   folders of `-L` and the folder `bin` beside each of them. One that is in none of
   them has to be a library of Windows, else the build fails.
3. **Installer**: it holds the program, the libraries and the assets. It installs
   for the current user, without the rights of an administrator, to
   `%LOCALAPPDATA%\Programs\<bundleId>`, replaces any other version, adds the app
   to the Start menu and claims the `urlSchemes`. Its removal takes all of this
   away.

A `windowsSignCommand` runs on the program before step 3 and on the installer
after it. The build fails at a file name, an app name or a bundle id that Windows
cannot have, and at an SVG icon that the bundler cannot draw.

A packaged app of Linux or Windows runs one time for each user. A link, or another
start, goes to the app that runs, which hears `.openUrl`.

---

## 11. Program Structure

A program is a sequence of top-level declarations and `@import` directives. Execution begins at `main`.

```sx
main :: () {
  // entry point
}
```

`main` takes no arguments. Its return type may be any of: void (`()`,
`-> ()`, `-> void`, or no annotation), an integer type (POSIX exit code),
`-> !` (pure failable), or `-> (int_type, !)` (value-carrying failable).
The exit code is `0` for void / `-> !` success, the integer return
truncated to `u8` otherwise. An error that escapes a failable `main`
prints the unhandled-error header to stderr, then the return trace where
`flags.traces` is true, and exits `1`.
On a `.none`, `.sox` or `.uefi` target, `main` returns `1` and prints nothing.
See [§12 Error Handling](#12-error-handling).

---

## 12. Error Handling

sx models recoverable errors as a **separate return channel**, not a wrapped
result type. A `!` as the **last slot** of the parenthesized result list adds one
extra return slot — the error — alongside the normal value slots. This keeps
sx's native multi-return ergonomics: `-> (i32, i64, !)` is a function returning
two values *and* an error, with no tuple-in-a-wrapper. A single-value failable is
`-> (T, !)`; an error-only failable is `-> !`. The error channel always rides
inside the `(…, !)` list — there is no bare `-> T !` spelling.

A `void` value fills no slot, so `(void, !E)` is the error-only `!E`, and in it
`return EXPR;` of a `void` value is the success, as `return;` is:

```sx
run :: ($R: Type, job: Closure() -> (R, !DbErr)) -> (R, !DbErr) {
  return try job();   // R = void: `run` is `-> !DbErr`
}
```

This section is the canonical surface reference.

### Error sets

An error set lists its members with the enum member grammar: `;`-separated, each
member optionally carrying a payload type.

```sx
FooError :: error {
    A;                              // void member
    B: i32;                         // scalar payload
    C: struct { v: i32; at: i64 };  // struct payload — its fields are `;`-separated too
}
```

A member's identity is the pair `(set, tag)`, so `FooError.A` and `BooError.A`
are different members. `error {}` is the empty set: it interns no member, so
every `error {}` is one type. The prelude names it `Infallible`.

An inline `error { … }` is legal in a declaration — standalone or as an operand
of `|`. A channel spelling takes no inline set but the empty one: `-> !error {}`.

```sx
Extended :: FooError | error { Extra: string };
```

### Composition

`A | B` composes whole sets and qualified members into one set:

```sx
Both      :: FooError | BooError;
IoOrOther :: IoErr.Failed | Other.Failure;
```

Named compositions compare by interned member set: `FooError | BooError` and
`BooError | FooError` are one type. A composition that names every member of a
set is that set (`IoErr.Failed | IoErr.Canceled` is `IoErr` when those are its
only members). Two inline `error { … }` operands that list the same tags are
distinct — each interns its own members. A member introduced by an inline operand
belongs to the composition that names it (`Extended.Extra`).

### Channels

`!` takes a type expression: a named set — bare or reached through a namespace
— a qualified member, or a parenthesized composition.

```sx
divide :: (a: i32, b: i32) -> (i32, !MathErr);   // named set
sleep  :: () -> !IoErr.Canceled;                 // one member
mix    :: () -> !(IoErr.Failed | Other.Failure); // composition
quick  :: () -> (i32, !);                        // inferred
```

`IoErr.Failed` in type position is the singleton channel; in value position it is
the member.

Bare `!` spells a channel in a named function declaration and in a function
type — a `Closure`, a function pointer, a lambda annotation.

### Inferred channels

An inferred channel — a named function's bare `!`, or a `try { block }` — is the
flatten-merge of the static channel types of the `try`s, `raise`s, and forwarded
calls — a `return`ed call and the body's tail call — that reach it (§`raise`,
§`try`). Every member comes from a declared set; a `raise` never mints one.

```sx
inner :: () -> (i32, !) {
  try foo();                 // foo is `-> (i32, !FooError)` → merges FooError
  if bad raise BooError.X;   // static type BooError        → merges BooError
  try bar() catch { 0 }      // reaches the catch, not inner → merges nothing
}                            // inner's channel is FooError | BooError
```

The contribution is the **static type** of the tried or raised value, so
`raise FooError.X` merges all of `FooError`, not just `X`. Mutually recursive
inferred channels converge by fix-point over the call graph; callers see the
merged set, never a bare `!`.

A function type's bare `!` converges by **shape** rather than by declaration:
the param types plus the value part of the return, with `Closure` and
function-pointer spellings of one signature sharing a node. Every bare-`!`
closure literal of that shape merges the members escaping its body into that
one program-wide node, and a `try` through any slot of the shape widens
against it. A shape whose literals raise nothing carries the empty set.

```sx
run :: (h: Closure(i32) -> (i32, !), x: i32) -> (i32, !Both) {
  return try h(x);                                            // widens against the node
}
run(|x: i32| -> (i32, !) { if x < 0 { raise FooError.A; } x }, 1);   // merges FooError
run(|x: i32| -> (i32, !) { if x == 0 { raise BooError.A; } x }, 0);  // merges BooError
```

### Members as values

A member is written qualified, or with the `.X` shorthand wherever the
destination supplies a channel — construction, `==`, and `case`.

```sx
t := IoErr.Failed;   // singleton channel {intern(IoErr, Failed)}
e : IoErr = t;       // the whole set — a binding is never narrowed
```

`.X` resolves when exactly one member named `X` is live in the destination
channel. Two live members of that spelling refuse the shorthand — `'X' names
more than one member` — and the qualified form picks one (`case FooError.A:`,
`case png.Error.X:`).

`raise .X` resolves against a channel **already in hand** — a channel written on
the enclosing function (`!ParseErr`, `!(IoErr.Failed | Other.Failure)`). An
inferred `!` is not in hand: a named function's bare `!`, or a `try { block }`.
`raise .X` is illegal there; qualify. A partial merge does not resolve it
(`try foo(); raise .B` is still illegal).

```sx
mix :: () -> !(IoErr.Failed | Other.Failure) {
  raise .Failed;      // OK — the channel is in hand
}

helper :: () -> (i32, !) {
  try foo();
  raise .B;           // ERROR — inferred channel; write `raise FooError.B`
}
```

### Payloads

`.Tag` alone is a void member. A member with a payload is constructed with a
brace group holding it:

```sx
raise FooError.A;            // void
raise .B{42};                // scalar payload
raise .C{ v = 1, at = 0 };   // struct payload — literal fields are `,`-separated
raise .C{};                  // struct payload — each field takes its default
```

- `.Tag` without braces is illegal when the member carries a payload.
- `.Tag{}` is illegal when the member is void or its payload is a scalar.
- A struct payload's brace group is a literal of that struct, so `.Tag{}`
  fills every field from its default (`=` or `---`, else the default of the
  field's type), exactly as `T{}` does.

The brace group **juxtaposes** the member (§Trailing Blocks); no glue or
adjacency rule applies. A payload travels as a by-value copy, and a static string
inside one stays live. Enum variants construct the same way, except that their
empty braces carry the variant's payload default at any payload type (§Enum
Types).

### `raise`

A jump ([§Jumps](#jumps)). Terminates the immediately enclosing failable body — a function
or a `try { }` block — setting the error channel; value slots are left undefined.

```sx
if bad raise FooError.B{42};

v := foo() catch |e| {
  if e == .A return default;
  raise e;                     // forward
};
```

A constructor into a **named** destination is legal iff `intern(owner, tag)` is a
live member of that channel: `mix` above may `raise IoErr.Failed`. `raise EXPR`
of a live error follows the subset rule below. A closure body
is its own boundary: `raise` there terminates the *closure*.

### `try`

Expression form. `try X` requires `X` to be failable. Its value is what `X`
succeeds with. On `X`'s failure it routes control to the nearest enclosing
fallback target:

- directly under a `catch` → that handler;
- otherwise → the enclosing failable boundary (propagation).

A `??` is never that target: in `try find(k) ?? 0` the failure of `find`
propagates, and `??` defaults the optional `find` succeeds with.

```sx
v       := try parseDigit(s);           // propagate on failure
v2, n   := try parse(s);                // multi-value
try mustInit();                         // statement form, discard values
return try transform(try parse(s));     // nests in any value position
```

Evaluation is left-to-right (a call's arguments aside, §Function Call) and
short-circuits on the first failure, so no partial aggregate is ever built.
`try` never binds the error — that is `catch`'s job.

### `try { block }`

`try` in front of a block makes that block an error boundary carrying its own
inferred channel. The block's last expression is its success value.

```sx
v := try {
  h := try open(path);
  defer close(h);
  try readAll(h)
} catch |e| {
  log.warn("load failed: {}", e);
  default
};
```

### `catch`

Expression form — the fallback of a failable. It handles the
error inline. `catch` is followed by an optional binding in **pipes**
(`catch |e|`) — like a match-arm payload capture — and then the fallback: a
value, a jump, a `match` or a block.

```sx
conn := dial(addr) catch fallback_conn;
conn := dial(addr) catch return;
conn := dial(addr) catch |e| return;
conn := dial(addr) catch |e| match e {  // dispatch on the member
  case .Refused: fallback_conn;
  else:          return
};
conn := dial(addr) catch |e| {
  log.warn("dial failed: {}", e);
  fallback_conn
};
```

`catch` is a binary operator at tier 11
([§Operator Precedence](#operator-precedence)), and it is right-associative. It
binds tighter than `??` and the arithmetic, bitwise, comparison and logical
operators, and looser than `as`, `as?` and the unary `try`. So
`open(4) catch 1 + 2` is `(open(4) catch 1) + 2`, and a computed fallback goes
in parentheses or a block: `open(4) catch (1 + 2)`.

After `catch`, a leading `|` opens the binding: `f() catch |x| x` binds the
error to `x`. A closure literal used as the fallback is parenthesized —
`handler() catch (|x| x)`.

A `try` sitting directly under a `catch` lands in that `catch`:
`try foo() catch 0` and `foo() catch 0` are the same expression.
`foo() catch {}` absorbs.

```sx
v, n := parse(s) catch |e| {
  log.warn("parse failed: {}", e);
  .{0, 0}                               // tuple body for a multi-value failable
};
```

**Body type rule.** The body must produce the failable's success tuple type,
or be `noreturn` (the `noreturn` arm subsumes `return` /
`raise` / `break` / `continue` / [`unreachable`](#unreachable) / noreturn calls). For a
multi-value failable the body must produce a tuple of matching arity and
element types. A non-diverging body that produces no value is a compile error.

**Pure-failable result.** A pure failable (`-> !E`) has no value channel, so
its `catch` yields nothing: it stands as a statement, and binding it is a
compile error whatever its body — there is nothing to bind. The result cannot
initialize `:=`, a typed mutable declaration (`name: T =`), or a body-local
constant declaration (`name ::` or `name: T :`). A callee written
`-> (R, !E)` keeps its value channel in an instance at `R = void`: its `catch`
gives the `void` value of `R` ([§Variable Binding](#variable-binding-mutable)).

```sx
mustInit() catch |e| { log.warn("{}", e); };  // OK — statement
x := mustInit() catch |e| { 0 };              // ERROR: nothing to bind
```

Give the callee a value channel (`-> (T, !E)`) where the handled expression
must produce a result.

**Chains.** `catch` is right-associative, so a `catch` after a fallback takes
that fallback as its attempt: `a() catch b() catch 0` is
`a() catch (b() catch 0)`. Attempts run
left to right and stop at the first success. A bare attempt in a body
hands its failure to the `catch` after it, and the chain ends in a value, a
jump, or a `try`, which propagates the last failure. A binding takes the error
of the attempt on its left: in `a() catch b() catch |e| 0`, `e` is the error of
`b()`.

```sx
v := foo() catch try boo();          // foo fails → try boo; boo fails → propagate
v := foo() catch boo() catch 0;      // foo, then boo; 0 absorbs both
mustInit() catch try mustOther();    // a pure failable falls back to another attempt
```

A handler runs with the frames of its attempt still in the return trace, so a
chain that propagates keeps the frame of each failed attempt
(§Return traces).

**Failable optionals.** `??` defaults an optional only (§2 Optional Types). A
failable whose value is an optional takes each default with its own operator:
`try find(k) ?? continue` propagates the error and defaults `null`, and
`find(k) catch null ?? continue` turns the error into `null` first.

`or` / `and` are logical operators over booleans; a failable operand is a type
error there (`parse(s) or 0` names no bool).

### `!!`

`X!!` gives what the failable `X` succeeds with, or stops the program: nothing
for `-> !E`, a tuple for `-> (A, B, !E)`. It is a postfix operator with the
binding of `?!`, and `f()!!;` is a statement.

```sx
n := parse(s)!!;
size := fs.readFile(path)!!.len;
item := find(k)!!?!;                  // an error channel around an optional
```

It is for errors what `?!` is for optionals:

| | Optional | Error |
|---|---|---|
| A default instead | `x ?? 0` | `f() catch 0` |
| The value, or the program stops | `x?!` | `f()!!` |

On an error it calls `context.panic` in every build, with the name of the error
and the place of the `!!`. Where `flags.traces` is true, the return trace goes to
stderr first, with a frame for the `!!`. An error in a `@run` stops the compile.

`!!` handles the error as a `catch` does: it is a marker on the error path, a
function that uses only `!!` has no error channel because of it, and a `try`
directly under it lands in it. On a channel whose set is empty it emits no code.

### Path-marker rule

A failable expression `X` may appear **bare** (no `try`) iff its error path
passes through at least one explicit marker before reaching the enclosing
boundary. The markers are: a `try` keyword, a `catch` handler, a `!!`, a
destructure binding (`v, err := X`), or forwarding the expression as the
enclosing body's own result. Otherwise `try` (or one of the other markers directly on `X`) is
required. A pure failable has only its error result, so binding it to a name
(`err := check()`) counts as a destructure. A direct condition such as
`if check() { … }` requires `catch`.

```sx
a := parse(s) catch |e| {...}; // OK — catch marks
v, err := failable();        // OK — destructure marks
a := foo() catch try boo();  // OK — catch marks foo, try marks boo

a := foo() catch boo();      // ERROR — no marker on boo's way to the boundary
a := foo();                  // ERROR — bare, no marker downstream
```

### Subset

`A ⊆ B` when every member of `A` is live in `B`: `FooError ⊆ Both`,
`IoErr.Canceled ⊆ IoErr`.

**Values follow ⊆.** `try`, `raise`, and `return` of a live failable widen into
any destination channel that holds their members — a tag copy plus the live
payload, with no translation table.

- `!E` into a bare `!` merges, and a bare `!` into `!B` is legal iff the merged
  set ⊆ `B` (`Both ⊈ IoErr` rejects `return inner()`);
- `!A` into `!B` is legal iff `A ⊆ B`; each escaping member is diagnosed
  otherwise;
- value-slot arity must match, counting a pure failable as 0 value slots:
  `(T, !E)` cannot forward through `(T, U, !)`, `!E` cannot forward through
  `(T, !)` (nothing to fill the value slot), and `(T, !E)` cannot forward
  through a pure `!` (the value slot has nowhere to go) — each diagnosed.

**Slots are exact.** A `Closure` or function-pointer slot compares channels by
identity, named functions included:

```sx
slot    : Closure(() -> (i32, !Both))  = ---;
ioSlot  : Closure(() -> (i32, !IoErr)) = ---;

slot    = foo;     // ERROR — `!FooError` is not `!Both`, though FooError ⊆ Both
slot    = inner;   // OK — inner's inferred channel IS Both
slot    = ok;      // ERROR — a non-failable function is not a failable slot
ioSlot  = inner;   // ERROR — Both is not IoErr
```

No dest-typed thunk, environment stash, or hidden allocation stands behind a slot
assignment: the channel matches or the assignment is rejected. An interface or
protocol method keeps the channel it is written with — `Io.suspendRaw` is
`!IoErr.Canceled`, not `!IoErr`.

A generic callability bound `$F/() -> ($R, !)` accepts any failable channel,
named or inferred, and does not stamp `!` onto a lambda. Naming the set
(`$F/() -> (T, !E)`) is exact, like a slot. In a parameter type, `!$E`
introduces a binder that takes the callable's channel. Against `($R, !$E)`, a
pure failable `() -> !X` binds `R` to `void` and `E` to `X`. A callable with no
channel binds `E` to the empty set. A lambda with no written return takes the
channel `!error {}` (`|| 7` is `() -> (i64, !error {})`). The call passes any
other such callable inside a unique lambda that holds it and gives its result
as the success of `(R, !error {})`: `seven :: () -> i64` binds `R` to `i64`.
In a bound, a lambda's bare `!` gives `E` the set its shape converges to. A
`Closure` or function-pointer slot takes the lambda's own `!`. `!E` names the
error set that a type parameter `E` holds, and an instance that binds `E` to a
type that is not an error set is an error:

```sx
run :: (w: $F/() -> ($R, !$E)) -> (R, !E) { return try w(); }
```

When `E` holds a channel with no static member set, `!(E | IoErr)` is that
channel.

**Arity tie-break.** A bang-less tuple whose last field is an error set
(`(T, ErrSet)`) is structurally identical to a failable result, so a returned
tuple is ambiguous between "my value list" and "a forwarded failable". The
VALUE interpretation wins when the tuple's field count matches the caller's
value arity AND each element fits its slot (per-slot error-set-ness matches
— an error-set element in a non-error-set slot has no implicit conversion,
and vice versa). So `return v, e` into `-> (i64, MyErr, !)` is the
two-value list; `return inner(x)` (an `(i64, !MyErr)` result) into
`-> (i64, i64, !)` is a forward and is diagnosed as a 1-vs-2 arity error.

A forward hop pushes **no** return-trace frame: it is a plain data return, so the
trace records the raise site and any `try` propagation hops, not intermediate
forwards.

### Comparison

Two live errors compare when one channel is ⊆ the other; otherwise the
comparison is a type error rather than a constant `false`.

```sx
if e1 == e2 { ... }         // tag AND payload
if e == .D  { ... }         // tag only — `.D` resolves in e's channel
hit := e == .D{42};         // tag AND payload
bad := e == 42;             // ERROR — never a raw integer
```

A `{` directly after an `if` / `match` header condition opens the body, so a
payload construction in that position is parenthesized (`if e == (.D{42}) { … }`).

### `.set` and `.name`

An error value carries its member: `.set` is the error that declares it and
`.name` that member's spelling. A `Type` answers `.name` with its own.

```sx
v := FooError.D{42};
v.set.name;         // "FooError"
v.name;             // "D"
@errorName(v);      // "FooError.D" — the composition of the two
@errorPayload(v);   // the payload as an `any` view; `void` for a void member
```

Both read through the live member, so an `any` viewing the value answers the
same way, and a member introduced by an inline `error { … }` operand answers
with the composition that names it. Classify the value first —
`match @typeOf(v) { case error: … }`.

### Reflection

`@typeInfo` of an error is `.error`, carrying one of the prelude's `MemberInfo`
per member.

```sx
name := match @typeInfo(FooError) {
  case .error: |ei| ei.members[1].name;   // "B" — members in declaration order
  else:             "";
};
```

`MemberInfo.tag` is the interned `(owner, name)` pair and **is** the member's
identity, so the member a composition holds carries the tag its declaring set
interned — `Both`'s `D` and `FooError`'s `D` are one tag. `owner`, `name`, and
`payload` are lookups through it, and a void member's `payload` is `void`.

### Matching

`match` over an error value dispatches on the member. Covering every member is
exhaustive; an `else` arm is allowed. The subject binding is not narrowed inside
an arm.

```sx
match e {
  case FooError.A: 0;      // qualified — required where `.A` is ambiguous
  case .B: |v| v;          // payload capture
  else:    -1;
}
```

### Interpolation

`{}` on an error prints the interning owner, the member, and the payload
(`FooError.D{42}`). The payload renders as it constructs — nothing for a void
member, braces around a scalar, the struct's own braces for a struct
(`FooError.C{v: 1, at: 7}`). A member introduced by an inline `error { … }`
operand prints under the composition that names it. The import binding a set was
reached through never appears. The name table is **always linked, release
builds included**.

The rendering is the prelude's one `@typeInfo` walk written to a `Writer`; an
error is its `.error` arm.

### Cleanup

`defer` runs on every exit of its block — success or failure (§Defer). A
conditional cleanup is a `defer` in front of an `if`, not a form of its own:

```sx
makeHandle :: () -> (Handle, !) {
  h := try sysOpen();
  keep := false;
  defer if !keep sysClose(h);   // close unless the handle is handed out

  try configure(h);
  try register(h);
  keep = true;
  return h;
}
```

To act on the error itself, destructure it and read the snapshot at exit:

```sx
v, e := attempt();
defer if e != null log.warn("attempt failed: {}", e);
```

**Restrictions.** `raise` / `try` / `return` / `break` / `continue` are rejected
inside a `defer` body — a cleanup body has no control-transfer target. A failable
call in cleanup is absorbed locally (`close(h) catch {};` or `flush(buf) catch 0`).

### Discard rejection & flow-check

Dropping the error slot is a compile error:

```sx
v, _ := failable();   // ERROR: the error slot cannot be dropped — handle it
```

Value slots may be discarded (`_, n := parse(s) catch |e| { return; }`). The
statement form `try foo();` is the explicit "propagate, use no value." On a
value-carrying failable, the value slot is live only where the compiler can
prove the error slot is null (path-sensitive flow-check).

### Return traces

A failable that reaches the function boundary unhandled carries a **return
trace** — the chain of `raise` / `try` sites the error passed through.

- **Storage:** a fixed-cap ring (32 frames; newest survive on overflow).
  `raise`, each failing `try` and each failing `!!` push a frame; every absorbing site (a `catch`
  whose handler completes, a destructure) clears the buffer. The ring is
  reached through `context.errorFrames : ?*trace.Ring`; where it is null,
  nothing is recorded. `main`, each pool thread and each fiber have their own
  ring, so a fiber keeps its trace while other fibers run and on the thread
  that resumes it. An `@abi(.c)` function starts with no ring: a callback that
  carries its caller's context in its handle and pushes it records there. A
  thread pushes a saved context with a ring of its own (`trace.withRing`).
- **Resolution is in-process — no DWARF, no OS symbolizer.** A runtime frame is
  a pointer to a compile-time-interned `Frame { file, line, col, func, lineText }`
  stamped at the push site; the formatter reads it directly (deterministic,
  identical across OS/target, works under the JIT and a signed iOS `.app`). A
  comptime frame is `(func_id, ir_offset)` resolved via the interpreter's
  in-memory IR/source tables.
- **Mode.** Recorded where `flags.traces` is true; elsewhere no push is
  compiled in. **Comptime (`@run`) is always traced.** An unhandled error of
  `main` prints its first line in each mode. On `.none`, `.sox` and `.uefi`
  it prints nothing, and `main` returns 1.
- **Formatting** lives in `library/modules/std/trace.sx` (`trace.printCurrent()`),
  rendering `func at file:line:col` per frame plus the source line and a `^`
  caret. DWARF line-info is emitted (debug, strippable) so `lldb` / `gdb`
  can step sx source — that is a debugger artifact, separate from trace
  resolution.

### I/O channels

```sx
IoErr :: error { Failed; Canceled; ConcurrencyUnavailable }
```

`Io.futexWait` is `-> !IoErr.Canceled`. `io.concurrent` raises
`ConcurrencyUnavailable` where `context.io` cannot run the task at the same
time as its caller. An async worker is a failable nullary
callable (`io.async(|| -> (i64, !IoErr) try compute(a, b))`), and
`Future.await` is `-> ($R, !E)` over the worker's own channel `E`: it waits until
the worker ends and gives back its value or the error it raised. The return
trace of that error starts with the worker's frames, then the frame of the
`raise` in `await`. A cancel is seen at the worker's next suspend, which raises
`IoErr.Canceled` in the worker.

### ABI

The error rides the last slot of the multi-return tuple as
`{ qualified_tag: u32, payload }`, in both register- and stack-return
conventions. `0` in the tag means "no error"; non-zero is the interned
`(set, tag)` id (pool capacity ~4.3 billion; fixed 32-bit, no dynamic
widening across builds). The payload area is sized by the channel's widest
member, so a channel's size is a property of that channel. Errors are a pure
value channel: only the return trace goes through the implicit `context`.

---

## 13. Grammar (informal)

```
program         = top_level*
end             = ';' | EOF   // §1 Spacing and terminators: EOF ends the last
                  // declaration of a file
top_level       = decl | import_decl | context_extend
import_decl     = '@import' STRING end
                | IDENT '::' '@import' STRING end
context_extend  = '@context.extend' IDENT ':' type '=' expr end
decl            = const_decl | var_decl | fn_decl | at_fn_decl | enum_decl | struct_decl | union_decl | error_decl
error_decl      = IDENT '::' set_operand ('|' set_operand)* end
set_ref         = IDENT ('.' IDENT)*          // a named set or a qualified member; each
                  // leading IDENT may be an import binding (`png.Error.Bad`)
set_operand     = set_ref
                | 'error' '{' set_members? '}'
const_decl      = IDENT '::' expr end
                | IDENT ':' type ':' expr end
at_fn_decl      = AT_IDENT '::' '(' params? ')' ('->' ret_type)? end
                  // a compiler-implemented function; the sigil is the marker,
                  // so no keyword, body, ABI, or linkage follows
var_decl        = IDENT ':=' expr end
                | IDENT ':' type ('=' expr)? end
                  // no `= expr` is `= @default`
                | IDENT ':' type extern_attr end
fn_decl         = IDENT '::' '(' params? ')' ('->' ret_type)? fn_attr* block
                | IDENT '::' '(' params? ')' ('->' ret_type)? fn_attr* end
                  // the bodyless form carries `@extern(…)` or `@intrinsic(…)`
                | IDENT '::' block
fn_attr         = abi_attr | extern_attr | export_attr
                  // in any order with `@intrinsic(…)`, `@cpu.require(…)` and
                  // `@cpu.enable(…)`, each at most once; never both
                  // `@extern` and `@export`
abi_attr        = '@abi' '(' '.' ('c' | 'win64' | 'naked') ')'
extern_attr     = '@extern' '(' (lib_ref (',' STRING)? | STRING)? ')'
export_attr     = '@export' '(' STRING? ')'
lib_ref         = IDENT ('.' IDENT)*
ret_type        = type      // the multi-return signature `(A, B)`, alone or under `?`, is a return type only
chan            = set_ref
                | '(' set_ref ('|' set_ref)+ ')'   // a composition is parenthesized under `!`
                | 'error' '{' '}'                  // the empty set
enum_decl       = IDENT '::' 'enum' '{' set_members '}'
set_members     = set_member (';' set_member)* ';'?
set_member      = IDENT ('=' (expr | 'else'))? (':' type ('=' expr)?)?
                  // the first `=` part is an enum member's stated tag, or
                  // `else` for the member the rest of the backing integer
                  // reaches; the type is the member's payload, and the `=`
                  // after it an enum variant's payload default
struct_decl     = IDENT '::' 'struct' linear? '{' struct_members '}'
linear          = '@linear' '(' IDENT ('.' IDENT)+ ')'
struct_members  = (struct_member (';' struct_member)* ';'? )?
                  // members are `;`-separated; a trailing `;` before `}` is optional
struct_member   = field_group | '..' type
field_group     = IDENT (',' IDENT)* ':' type ('=' expr)?
union_decl      = IDENT '::' 'union' '{' union_members '}'
union_members   = (union_member (';' union_member)* ';'? )?
union_member    = IDENT ':' type | 'struct' '{' struct_members '}'
params          = param (',' param)* (',' c_tail)? ','?
                | c_tail ','?
c_tail          = '...'             // the C-variadic tail; binds no name and no
                                    // type, is the last entry, and needs an
                                    // effective-C signature (`@abi(.c)`,
                                    // `@export`, or `@extern`)
param           = IDENT ':' type state_set? ('=' expr)?
state_set       = '/' '@state' '(' '.' IDENT ('|' '.' IDENT)* ')'
block           = '{' stmt* '}'     // the LAST expr may drop `end`; written or
                  // not, that expr is the block's value — `;` only separates
stmt            = decl | assignment end | multi_assign end | return_list | defer_stmt | insert_stmt
                | push_stmt | scope_stmt | expr end
scope_stmt      = block             // a statement, so it never continues a postfix chain
return_list     = 'return' return_value (',' return_value)* end
                  // a multi-return's values; one unnamed value is the jump
return_value    = (IDENT '=')? expr
defer_stmt      = 'defer' expr end
insert_stmt     = '@insert' expr end
push_stmt       = 'push' expr block
assignment      = lvalue ('=' | '+=' | '-=' | '*=' | '/=') expr
                | postfix '.' '@state' '=' '.' IDENT
multi_assign    = lvalue (',' lvalue)+ '=' expr (',' expr)+
lvalue          = IDENT | postfix '.' IDENT
expr            = if_expr | match_expr | while_expr | for_expr | closure | binary
while_expr      = 'while' expr block
for_expr        = 'for' [for_capture (',' for_capture)* 'in'] for_iter (',' for_iter)* (block | '=>' stmt)
for_iter        = expr [range_op [expr]]
range_op        = '..' | '..=' | '..<' | '<..' | '<..=' | '<..<' | '=..' | '=..=' | '=..<'
for_capture     = ['*'] IDENT [':' type]   // the type is the ELEMENT type
binary          = and_expr ('or' and_expr)*        // the tiers of §Operator Precedence
and_expr        = cmp_expr ('and' cmp_expr)*
cmp_expr        = bor_expr (cmp_op bor_expr (cmp_op bor_expr)* | 'is' type | 'in' bor_expr)?
                  // a comparison chain is one expression. `is` and `in` chain with nothing
cmp_op          = '==' | '!=' | '<' | '<=' | '>' | '>='
bor_expr        = bxor_expr ('|' bxor_expr)*
bxor_expr       = band_expr ('^' band_expr)*
band_expr       = shift_expr ('&' shift_expr)*
shift_expr      = add_expr (('<<' | '>>') add_expr)*
add_expr        = mul_expr (('+' | '-') mul_expr)*
mul_expr        = coalesce (('*' | '/' | '%') coalesce)*
coalesce        = catch_expr ('??' coalesce)?      // right-associative
catch_expr      = cast_expr ('catch' ('|' IDENT '|')? catch_expr)?   // right-associative
                  // after `catch` a `|` opens the binding, never a closure
cast_expr       = unary ('as' '?'? type)*          // a `?` glued to `as` makes the query
unary           = ('-' | '--' | '*' | '!' | '~' | 'xx' | 'try') unary | jump | postfix
                  // right-recursive, so prefixes stack (`xx try f()`, `!!ok`)
jump            = 'return' expr? | 'raise' expr | 'break' | 'continue'
                  // `return` has no operand where the expression it stands in ends
postfix         = primary ('(' args? ')' | '[' expr ']' | '.' IDENT | '?!' | '!!')* juxt? self_block?
juxt            = brace_group       // `expr { … }` — two adjacent expressions;
                  // types settle construction vs trailing block. An if / match /
                  // for / while value, a block, a `.{ … }` primary, and a
                  // juxtaposition itself never take one, and it does not stack
self_block      = '.' '{' ('|' IDENT '|')? stmt* '}'   // writes into the value
brace_group     = '{' ('|' params? '|' env?)? brace_item* '}'
brace_item      = IDENT '=' expr (';' | ',' | &'}')    // a field init or a store
                | state_init (';' | ',' | &'}')
                | stmt                                 // `,` ends an item here too
                  // the label is an IDENT — a keyword label is backticked
                  // (`` `push = 7 ``), bare it heads the stmt alternative
primary         = INT | HEX_INT | OCT_INT | BIN_INT | FLOAT | STRING | BOOL | IDENT | '---'
                | 'unreachable'
                | '.' IDENT | '.' '{' field_init_list '}'
                | '(' expr ')' | block | '@run' expr    // bare parens = grouping ONLY
field_init_list = field_init (',' field_init)* ','?
field_init      = IDENT '=' expr | IDENT | '..' expr | expr | state_init
state_init      = '@state' '=' '.' IDENT
                  // the label is an IDENT — a keyword label is backticked
                  // (`` `if = 2 ``), bare it heads the expr alternative
if_expr         = 'if' expr 'then'? expr ('else' expr)?
                  // `then` is required where the result's first token can continue
                  // the condition; a '{' right after the condition opens a block body
                  // the 'else' of an if is any 'else' NOT followed by a ':' —
                  // one token of lookahead separates it from an else_arm head
match_expr      = 'match' expr '{' case_arm* else_arm? '}'
                  // the subject is a header expression: the `{` that closes it
                  // opens the arm list, so a named aggregate there is parenthesized
case_arm        = 'case' pattern ':' arm_capture? arm_body
arm_capture     = '|' IDENT '|'         // payload binding — a LONE identifier
arm_body        = 'break' end
                | '=>' expr end         // the last arm's expr may drop `end`
                | stmt*                 // every form ends as a statement does
else_arm        = 'else' ':' stmt*
pattern         = '.' IDENT | INT | BOOL | set_ref
closure         = '|' params? '|' env? ('->' ret_type)? (expr | block)
env             = '_{' (env_field (',' env_field)* ','?)? '}'
                  // one token '_{': `_ {` with a space is not it
env_field       = IDENT ('=' expr)?           // bare IDENT is `n = n`
                | '*' IDENT                   // `*n` is `n = *n`
args            = expr (',' expr)* ','?
type            = '$' IDENT | 'i32' | 'f32' | 'f64' | 'bool' | 'string'
                | 'any' | 'Type' | '..' type | '[' expr ']' type | IDENT
                | '(' ')'                                    // the void type
                | '(' type ')'                               // grouping (bare parens never form a product)
                | '(' fn_type_list? ')' '->' ret_type abi_attr?  // function type (params optional)
                | result_list
                | '!' chan?                                  // pure failable (`!` / `!Chan`)
fn_type_list    = type (',' type)* (',' c_tail)? ','?
                | c_tail ','?       // a C-variadic function type needs `@abi(.c)`
result_list     = '(' tuple_type_elem ',' '!' chan? ','? ')'                            // one value + channel
                | '(' tuple_type_elem (',' tuple_type_elem)+ (',' '!' chan?)? ','? ')'  // multi-return signature
                  // `!` is the last slot, never an interior one
tuple_type_elem = (IDENT ':')? type ('=' expr)? | '..' type
```

---

## 14. Open Questions

- **Nested functions**: Yes — a `f :: (…) { … }` declared inside another
  function is a *static* nested function (a plain top-level function, name-scoped
  to its enclosing block). It has NO environment, so it may reference: its own
  params/locals, SIBLING nested fns, itself (recursion), enclosing local *types*
  (`P :: struct {…}`), module-level consts/globals, and comptime constants. It
  may **not** reference an enclosing function's local, parameter, or local `::`
  const — a static fn has no captured frame to read it from, and doing so is a
  compile error ("a nested function cannot reference the enclosing local 'x' —
  only a closure reaches it, by naming it in its env (`|…|_{ x = x } …`)").
  Carrying enclosing locals is the LAMBDA's job — one env field per name, by
  value. (Enclosing local consts are rejected too rather than comptime-folded: a
  static nested fn's frame cannot carry them, and the env spelling carries them
  uniformly.)
- **Operator overloading**: Not shown — presumably no.
- **Top-level expressions**: Are bare expressions allowed at the top level or only declarations?
