<p align="center">
  <img
    src="assets/branding/LogoBanner_Kyn_1.png"
    alt="Kyn logo banner"
    width="100%"
  />
</p>
<div align="center">

# ⚡ Kyn

### **Explicit Control. Verifiable Safety. Predictable Performance.**

*A systems programming language for kernels, drivers, embedded systems, runtimes, and high-performance native software.*

[![License](https://img.shields.io/badge/license-MIT-3DA639?style=for-the-badge&logo=opensourceinitiative&logoColor=white)](LICENSE)
[![Status](https://img.shields.io/badge/status-alpha-critical?style=for-the-badge)](#-current-limitations)
[![Version](https://img.shields.io/badge/version-0.1.0--alpha.6-blue?style=for-the-badge)](#)
[![Zig](https://img.shields.io/badge/Zig-0.17.0-F7A41D?style=for-the-badge&logo=zig&logoColor=white)](https://ziglang.org)
[![PRs](https://img.shields.io/badge/PRs-welcome-brightgreen?style=for-the-badge)](https://github.com/Hardion-Labs/Kyn/pulls)

---

> 🧪 **Status:** `v0.1.0-alpha.6` — *published preview, actively developed.*  
> See the [release](https://github.com/Hardion-Labs/Kyn/releases/tag/v0.1.0-alpha.6).  
> Features listed under [Current Limitations](#-current-limitations) are **not implemented**.

</div>

---

## 📑 Table of Contents

- [Philosophy](#-philosophy)
- [Quick Start](#-quick-start)
- [A First Look](#-a-first-look)
- [Toolchain](#-toolchain)
- [Safety Profiles](#-safety-profiles)
- [Current Limitations](#-current-limitations)
- [Documentation](#-documentation)
- [Building & Testing](#-building--testing)
- [Repository Layout](#-repository-layout)
- [Roadmap](#-roadmap)
- [License](#-license)

---

## 🎯 Philosophy

**Kyn is C 2.0** — a modern, safe and explicit evolution of C, inspired by
Zig, for low-level systems programming. It keeps C's directness and control
and Zig's explicitness and compile-time rigor, with a practical safety model
that does **not** impose Rust's ownership philosophy. The binding identity
document is [docs/language/design-principles.md](docs/language/design-principles.md).

Kyn favors **explicitness over inference**, **provable correctness over convenience**, and **predictable code generation over hidden runtime machinery**.

| Principle | What it means |
|:---|:---|
| 🎛️ **Explicit Control** | Allocation, pointers, mutability and conversions are written in the source. No hidden allocations or control flow. |
| 🛡️ **Verifiable Safety** | Compile-time checks for what can be proven. Runtime checks, when added, will **never** be silently removed. |
| ⚙️ **Predictable Performance** | No GC, no ownership inference, no implicit reference counting. Source carries predictable machine costs. |

---

## 🚀 Quick Start

### Requirements

| Tool | Version |
|:---|:---|
| **Zig** | `0.17.0` |
| **Clang** | Recent, with opaque-pointer LLVM IR support |
| **ar + POSIX shell** | Available on PATH |

### Install & Build

```bash
git clone https://github.com/Hardion-Labs/Kyn.git
cd Kyn
zig build
```

### Install from a release archive

Prebuilt toolchain archives are produced by [`packaging/make-dist.sh`](packaging/README.md):

```bash
# Linux
tar -xzf kyn-0.1.0-alpha.6-linux-x86_64.tar.gz
cd kyn-0.1.0-alpha.6-linux-x86_64 && ./install.sh   # /usr/local as root, else ~/.local

# Windows (PowerShell)
Expand-Archive kyn-0.1.0-alpha.6-windows-x86_64.zip -DestinationPath .
cd kyn-0.1.0-alpha.6-windows-x86_64; .\install.ps1
```

Both installers copy `kyn`, `kync`, `kyn-build` and `kyn-elf` to a `bin` directory, put it on
your `PATH` (Windows, user scope), verify the installed binaries with
`--version`, and support uninstalling. See
[`packaging/INSTALL.md`](packaging/INSTALL.md) for requirements (Linux: clang
for `kync build`/`run`; Windows: native build path is not part of the tested
release surface) and manual installation.

### Try It

Kyn projects are driven by one command, `kyn`:

```bash
kyn new hello        # writes hello/kyn.build and hello/src/main.kyn
cd hello
kyn build            # build the project
kyn run              # build and run it
kyn verify           # type-check every listed source
kyn inspect          # sections, symbols and sizes of the binary
kyn clean            # remove the build directory
```

`kyn --help` lists everything, and `kyn help all` lists every command and
option, including the low-level compiler commands.

Working from a single file is also supported:

```bash
kyn check examples/hello.kyn       # parse and type-check
kyn run examples/hello.kyn         # compile and execute (no project needed)
```

If you built the toolchain from source, the binaries are in `zig-out/bin`, so
run `./zig-out/bin/kyn` (or add that directory to `PATH`) instead of `kyn`.

---

## 👀 A First Look

```kyn
extern fn puts(s: *const u8) i32;

struct Point {
    x: i32,
    y: i32,
}

fn sum(p: *Point) i32 {
    return p->x + p->y;
}

fn main() i32 {
    var p: Point = Point { x: 10, y: 20 };
    let q: *Point = &p;
    q->x += 5;
    puts("explicit, checked, native");
    return sum(q) - 30;
}
```

### Design choices visible here

- `let` is immutable; `var` is mutable.
- Pointers are always explicit: `*T` and `*const T`.
- Field access through pointers uses `->`; field access on values uses `.`.
- Conditions must be `bool`.
- Numeric conversions require `as`.
- Files compose through deterministic relative imports. Optional aliases enable
  qualified references; each file has its own top-level namespace, while
  unaliased imports open public names transitively and diagnose ambiguity.
  `private` declarations are enforced.
- Kyn and C can call each other through the C ABI on `x86_64` Linux: scalar types, supported integer-class aggregates (including float/integer fields merged within one eightbyte), one-field `f32`/`f64` structs as scalar SSE values, two-adjacent-`f32` structs as `<2 x float>` SSE/SSEUP values, three-adjacent-`f32` structs as `<2 x float>, float`, four-adjacent-`f32` structs as `<2 x float>, <2 x float>`, two-direct-`f64` structs in two SSE argument registers, direct `{ f32, f64 }` and `{ f64, f32 }` structs in their two SSE argument registers, direct `{ f32, i64 }` / `{ f32, u64 }` and `{ f64, i64 }` / `{ f64, u64 }` structs in one SSE and one INTEGER argument register, direct `{ i8/u8, f64 }` / `{ i16/u16, f64 }` and the reverse `{ f64, i8/u8 }` / `{ f64, i16/u16 }` structs in one exact-width INTEGER and one SSE argument register, direct `{ bool, f64 }` and `{ f64, bool }` structs in one `i8` and one SSE argument register, direct singleton `enum`-member structs with `i8`/`i16`/`i32`/`i64` backings in one exact-width INTEGER and one SSE argument register, aggregates with two or more smaller-INTEGER members packed into one eightbyte followed by a single `f32`/`f64` in one `i64` and one SSE argument register, singleton `i8`/`i16`/`i32`/`i64` aggregates in one exact-width INTEGER argument register, exact multi-member `SSE`/`INTEGER`-split layouts such as `{ f32, f32, i32 }`, `{ f32, f32, i64 }`, `{ i32, f32, f32 }`, `{ f64, f32, f32 }`, the reverse `{ f32, f32, f64 }` and `{ f32, i32, f32, f32 }` layouts, and sub-32-bit or `bool` integer members inside merged `INTEGER` eightbytes, direct `{ f64, i32 }` and `{ i32, f64 }` structs in their SSE/INTEGER registers, two-eightbyte structs whose registers are decided per leaf — pointer members keep a full-width `ptr` register (`{ *u8, i64 }`, `{ i8, *u8 }`, `{ f32, *u8 }`) and a 12-byte aggregate with a sub-register second leaf transports only that width (`{ f32, f32, i16 }` → `<2 x float>, i16`), larger supported structs via `sret`/`byval`, and slices (`struct { T *ptr; size_t len; }`). Variadic `extern` declarations and variadic `export` definitions (with context-typed `va_arg()`) are supported; other unsupported small mixed-class layouts remain unsupported.

---

## 🛠️ Toolchain

### `kyn` — Project Entry Point

| Command | What it does |
|:---|:---|
| `kyn new <name>` | Create `./<name>` with `kyn.build` and `src/main.kyn` |
| `kyn build` | Build the project in the current directory |
| `kyn run [-- args]` | Build and run it, forwarding arguments after `--` |
| `kyn verify` | Type-check every Kyn source the project lists |
| `kyn inspect` | Report the built binary's sections, symbols and sizes |
| `kyn clean` | Remove the project's `build/` directory |
| `kyn help [command]` | Help for one command, or `help all` for everything |

The project is found by searching upwards from the current directory, so these
commands work from anywhere inside it. Every one of them delegates to the tool
that already implements the behaviour — `kyn build` runs `kyn-build`, `kyn
inspect` runs `kyn-elf` — so there is one implementation per behaviour and the
friendly commands have no semantics of their own to drift. The delegate is
looked up next to the `kyn` binary, and `KYNC`, `KYN_BUILD` and `KYN_ELF`
override it. Output is inherited rather than captured, so `kyn run -- args`
behaves like running the program directly, and the exit status is the program's
own.

### `kync` — Compiler Driver

The compiler is what `kyn build` calls. It stays available for one-file work
and for diagnostics; `kyn check`, `kyn emit-llvm` and `kyn emit-obj` pass
through to it unchanged.

```bash
kync check <file.kyn>          # Parse + type-check
kync emit-llvm <file.kyn>      # Emit LLVM IR
kync emit-obj <file.kyn>       # Emit a native object file
kync build <file.kyn> -o out   # Build native executable
kync run <file.kyn>            # Build and execute
```

`kync` performs lexing, parsing, name resolution, type checking and static
analysis before emitting LLVM IR. Clang is used to assemble and link that IR;
Kyn semantics are implemented in this repository, not by Clang.

Both tools share one option parser (`compiler/cli.zig`), so they accept and
reject arguments the same way, and a usage failure always names the offending
argument before printing the usage text:

```
$ kync build main.kyn --profile
kyn: option '--profile' needs a value
$ kync build main.kyn --profile turbo
kyn: unknown profile 'turbo'; expected debug, safe, release or fast
```

For `kync run`, everything after `--` is the program's own argument vector and
is passed through untouched.

### `kyn-elf` — Object Inspector

Reads an ELF64 object or executable and reports what is in it. No external tool
(`readelf`, `objdump`) is needed, and it is the base a size report is built on.

```bash
kyn-elf build/hello.o            # header, sections, symbols and a size summary
kyn-elf sections build/hello.o   # one view only
kyn-elf symbols build/hello.o    # the symbol table
kyn-elf -w symbols build/hello.o # do not truncate long names
```

```
[Summary]
  file bytes                       1040
  elf header                         64
  section contents                  389
  section headers                   576
  alignment and gaps                 11
  code (symbols typed FUNC)          17
  data (symbols typed OBJECT)        16
  uninitialized (NOBITS)              0
```

Every byte of the file is accounted for: the ELF header, the section contents,
the section header table, and the alignment padding that is left. `NOBITS`
(`.bss`) has a size but occupies no file bytes, so it is reported on its own
line instead of being folded into the contents total. Exit status is `0` on
success, `1` for an unreadable or malformed file, and `2` for a usage error.
See [docs/tools/elf.md](docs/tools/elf.md).

### `kyn-build` — Project System

Supports mixed Kyn + C + Zig projects with content-addressed incremental builds.

```kyn
project "hybrid"

target "hybrid" {
    kind: "exe"
    sources: ["src/main.kyn"]
    c_sources: ["src/math.c"]
    zig_sources: ["zig/math.zig"]
    profile: "safe"
}
```

Example:

```bash
./zig-out/bin/kyn-build --file examples/hybrid/kyn.build
./examples/hybrid/build/hybrid/hybrid
```

---

## 🧬 Safety Profiles

| Profile | Native Optimization | Static Analyzer | Runtime Checks |
|:---:|:---:|:---:|:---:|
| 🔵 `debug` | `-O0 -g` | ✅ Always on | ✅ Always on |
| 🟢 `safe` | `-O2` | ✅ Always on | ✅ Always on |
| 🟡 `release` | `-O3` | ✅ Always on | ✅ Always on |
| 🟠 `fast` | `-O3` | ✅ Always on | ✅ Always on |

> ⚠️ Profiles currently affect native optimization only.  
> No implemented check is removed silently.

---

## ⚠️ Current Limitations

Kyn v0.1 deliberately implements a small, verified core. The following are **available with limits**:

| Limitation | Status |
|:---|:---|
| 🟡 Relative-path imports | Aliases, module namespaces and `private` supported; packages/re-exports pending |
| ✅ Slices (`[]T`, `[]const T`) | `&array as []T`, `slice[a..b]`, `.len`, runtime bounds |
| ❌ Generics or traits | Planned |
| ✅ `match` over integers, `bool`, enums and tagged unions, with an exhaustive arm list | Implemented |
| ✅ `defer` | Body runs on every way out of its block, in reverse order; `return`/`break`/`continue` inside one is `E0511` |
| ✅ Explicit error propagation (`throws`/`raise`/`try`/`catch`) and `errdefer` | Error type in the signature, `try`/`catch` mandatory per call, cleanup on error exits only; no C ABI representation yet |
| ❌ Closures or exceptions | Planned; errors are explicit return values, not exceptions |
| ✅ `for` loops | C-style `for (init; cond; step)`, every clause optional, init scoped to the loop |
| ✅ Variadic `extern` and `export` functions | C default promotions out; context-typed `va_arg()` in |
| ✅ Unions and packed structs | Overlapping members, no tag; `packed` removes padding and forces the memory class at the C ABI |
| ✅ Bitfields | Width in the type (`u3`), packed storage units, C-compatible subset stated in `abi.md` §11 |
| ✅ Anonymous members | Inline `struct`/`union` with no name; its field names promote, transitively |
| ✅ Explicit alignment | `align(N)` raises an aggregate's alignment, rounds its size, composes with `packed`, and crosses the C ABI by value |
| ✅ Indirect calls and first-class function values | `fn(..)..` values, a function name in value position is its address |
| ✅ Fixed-array dynamic indexes | Bounds-checked at runtime; trap on out-of-range |
| ✅ Integer division and remainder | Zero divisor traps; signed `INT_MIN / -1` traps |
| ✅ Integer arithmetic | `+`, `-`, `*`, unary `-`, shifts and division traps on overflow/out-of-range or zero |
| ❌ Casts remain explicit and unchecked | No range/provenance validation |
| ✅ Null pointer dereference | Exact `null` traps on `*p`, `p->field`, `p[index]` |
| ❌ Invalid non-null pointers | Not checked by design; no ownership/provenance tracking |
| ❌ Runtime checks for raw pointers and arbitrary indexing | No bounds metadata |
| ❌ Standard library and runtime | Planned |

Aggregate by-value support across the C ABI is limited:

- Struct and array parameters/returns inside Kyn: ✅
- Aggregate assignment and copies inside Kyn: ✅
- `INTEGER`-class aggregates ≤16 bytes across `extern`/`export`: ✅ (includes float/integer members merged within one eightbyte; `x86_64` Linux)
- Classification by leaf: the register of each eightbyte follows the scalar leaves it carries (integer at leaf width, pointer as `ptr`, several leaves as packed `i64`, one `f32`/`f64` as that scalar, two `f32` as `<2 x float>`), with nested structs flattened exactly as Clang does: ✅ (`x86_64` Linux)
- Larger supported aggregates via `sret`/`byval`: ✅
- One-field `f32`/`f64` structs via scalar SSE coercion: ✅ (`x86_64` Linux)
- Exactly two direct `f32` fields via one SSE/SSEUP vector: ✅ (`x86_64` Linux)
- Exactly three adjacent direct `f32` fields via `<2 x float>, float`: ✅ (`x86_64` Linux)
- Exactly four adjacent direct `f32` fields via `<2 x float>, <2 x float>`: ✅ (`x86_64` Linux)
- Direct `{ f32, f64 }` / `{ f64, f32 }` at offsets 0/8 via two SSE registers: ✅ (`x86_64` Linux)
- Direct `{ f32, i64 }` / `{ f32, u64 }` and `{ f64, i64 }` / `{ f64, u64 }` at offsets 0/8 via SSE + INTEGER: ✅ (`x86_64` Linux)
- Direct `{ i8/u8, f64 }` / `{ i16/u16, f64 }` and reverse `{ f64, i8/u8 }` / `{ f64, i16/u16 }` at offsets 0/8 via exact-width INTEGER + SSE: ✅ (`x86_64` Linux)
- Direct `{ bool, f64 }` / `{ f64, bool }` via full `i8` + SSE registers: ✅ (`x86_64` Linux)
- Direct singleton `enum` members with `i8`/`i16`/`i32`/`i64` backings via member-width INTEGER + SSE: ✅ (`x86_64` Linux)
- Singleton `i8`/`i16`/`i32`/`i64` aggregate passed as a single `i8`/`i16`/`i32`/`i64` register (exact member width): ✅ (`x86_64` Linux)
- Two or more smaller-INTEGER members packed into one eightbyte followed by a single `f32`/`f64` (only scalar next) as `(i64, float)` or `(i64, double)`: ✅ (`x86_64` Linux)
- Singleton `i8`/`i16`/`i32`/`i64` aggregate passed as a single exact-width register (member-width integer): ✅ (`x86_64` Linux)
- Direct `{ enum:u8, f64 }` / `{ f64, enum:u8 }` and `{ enum:u16, f64 }` / `{ f64, enum:u16 }` via exact-width INTEGER + SSE: ✅ (`x86_64` Linux)
- Multi-member `SSE`/`INTEGER`-split layouts (12/16 bytes): `{ f32, f32, i32 }`, `{ f32, f32, i64 }`, `{ i32, f32, f32 }`, `{ f32, i32, f32 }`, `{ f64, i32, f32 }`, `{ i64, f32, f32 }`, `{ f64, f32, f32 }`, `{ f32, f32, f64 }`, `{ i32, f32, f64 }`, `{ f32, f32, i32, f32 }`, `{ i32, f32, f32, f32 }`: ✅ (`x86_64` Linux)
- Exactly two direct `f64` fields via two SSE registers: ✅ (`x86_64` Linux)
- Direct `{ f64, i32 }` / `{ i32, f64 }` at offsets 0/8 via SSE + INTEGER: ✅ (`x86_64` Linux)
- Pointer members in two-eightbyte aggregates via full-width `ptr` registers, never narrowed to an integer member width: `{ *u8, i64 }`, `{ i8, *u8 }`, `{ *u8, *u8 }`, `{ *u8, f64 }`, `{ f32, *u8 }`, `{ i32, i32, *u8 }` → `i64, ptr`: ✅ (`x86_64` Linux)
- 12-byte aggregates whose second eightbyte holds one sub-register leaf, keeping the `<2 x float>` SSE slot: `{ f32, f32, i16 }`, `{ f32, f32, i8 }`, `{ f32, f32, bool }`, `{ f32, f32, *u8 }` and the mirrored `{ i16, f32, f32 }` / `{ *u8, f32, f32 }` / `{ i32, f32, f32 }`: ✅ (`x86_64` Linux)
- Other unsupported small SSE/mixed-class aggregates: ❌ (`E0473`)
- Arrays by value across `extern`/`export`: ❌ (`E0473`); pass a pointer
- Slices by value (`[]T`, `[]const T`) across `extern`/`export`: ✅ (`{ ptr, usize }` layout)

Unsupported constructs are rejected with diagnostics, rather than silently compiled as undefined behavior.
See [Diagnostic codes](docs/diagnostics.md) for the stable codes.

---

## 📚 Documentation

| Document | Description |
|:---|:---|
| [📜 Design Principles](docs/language/design-principles.md) | The binding identity: C 2.0, non-negotiable principles, prohibited changes |
| [🗂️ Specification Index](docs/language/README.md) | Entry point to the official language specification, with status labels |
| [🧠 Language Design](docs/language-design.md) | Philosophy and design decisions |
| [📖 Language Reference](docs/language-reference.md) | Syntax and semantics |
| [🧩 Grammar](docs/grammar.md) · [EBNF](docs/grammar.ebnf) | Grammar and precedence |
| [🔎 Type System](docs/type-system.md) | Types and assignment rules |
| [🧱 Memory Model](docs/memory-model.md) | Memory, pointers and layout |
| [🛡️ Safety Model](docs/safety-model.md) | Checks and undefined behavior |
| [🤝 C ABI](docs/abi.md) | Interop and calling conventions |
| [🏗️ Compiler Architecture](docs/compiler-architecture.md) | Frontend, IR and backend |
| [🛠️ Build System](docs/build-system.md) | `kyn-build` and incremental builds |
| [📥 Callee Variadics](docs/design-callee-variadics.md) | Design of receiving a C variable argument list |
| [🧩 Aggregate Extensions](docs/design-unions-bitfields-packed.md) | Design of unions, bitfields, packed structs and `align(N)` |
| [🔎 Diagnostics](docs/diagnostics.md) | Stable diagnostic codes |
| [⌨️ Entry Point](docs/tools/kyn.md) | `kyn new/build/run/verify/inspect/clean` |
| [🔬 ELF Inspector](docs/tools/elf.md) | `kyn-elf`: what an object contains and what each part costs |
| [🚦 Release Checklist](docs/release-checklist.md) | Release readiness gate |
| [🧭 Continuity Record](docs/continuity.md) | Validated technical state, contracts & next step |
| [📋 Implementation Status](docs/development/IMPLEMENTATION_STATUS.md) | What exists today, per area, with evidence |
| [🔬 Architecture Audit](docs/development/PROJECT_ARCHITECTURE_AUDIT.md) | Full project audit: findings, evidence, affected files, actions |
| [🧾 Implementation Log](docs/development/IMPLEMENTATION_LOG.md) | What each cycle changed and what was actually run |
| [📐 Implementation Order](docs/development/IMPLEMENTATION_ORDER.md) | Prioritised queue and blocked items |
| [⚖️ Architecture Decisions](docs/development/ARCHITECTURE_DECISIONS.md) | Decisions future cycles must not reverse |
| [🛠️ Technical Debt](docs/development/TECHNICAL_DEBT.md) | Live register of structural debt with fixes and priorities |
| [🗺️ Roadmap](docs/roadmap.md) | Priority phases P0–P5, planned milestones and release history |

---

## 🧪 Building & Testing

```bash
zig build                 # Build kync + kyn-build
zig build test            # Unit + regression tests
zig build integration     # End-to-end tests
zig fmt --check build.zig compiler build-system
```

The integration suite covers:

- Positive programs whose exit status and stdout are verified
- The four safety profiles
- Negative programs with required diagnostic codes
- Diagnostic documentation and Markdown link resolution checks
- Diagnostic documentation coverage against compiler sources
- Deterministic lexer/parser robustness corpus
- Version metadata consistency across build files and installed tools
- `emit-llvm` and `emit-obj` smoke tests
- A Kyn + C + Zig executable built by `kyn-build`
- Aggregate by-value behavior inside Kyn and across the C ABI boundary

Release readiness can be audited without creating a tag or release:

```sh
tools/release-check.sh 0.1.0-alpha.6 "$(git rev-parse HEAD)"
```

---

## 📁 Repository Layout

```text
compiler/            Lexer, parser, AST, sema, analyzer, IR, LLVM backend
build-system/        kyn-build implementation
tests/integration/   End-to-end positive, negative, robustness and interop tests
tools/               kyn (entry point), kyn-elf (inspection) and release tooling
examples/            hello.kyn, pointers.kyn and a hybrid Kyn + C + Zig project
docs/                Language, safety, ABI, architecture and release docs
runtime/             Planned optional runtime support
std/                 Planned standard library
build.zig            Builds the toolchain and wires test steps
```

---

## 🗺️ Roadmap

| Milestone | Status |
|:---|:---|
| `v0.1.0-alpha.6` — current principal preview | ✅ [Published](https://github.com/Hardion-Labs/Kyn/releases/tag/v0.1.0-alpha.6) |
| `v0.1.0-alpha.5` — earlier preview | ✅ [Published](https://github.com/Hardion-Labs/Kyn/releases/tag/v0.1.0-alpha.5) |
| `v0.1.0-alpha.4` — earlier preview | ✅ [Published](https://github.com/Hardion-Labs/Kyn/releases/tag/v0.1.0-alpha.4) |
| Explicit code-generation targets (`kync --target`) with the `E0473` ABI guard | ✅ Shipped in `v0.1.0-alpha.6` |
| Target matrix: LP64 little-endian only; ILP32, big-endian and wasm refused with the reason | ✅ Unreleased (this branch) |
| Variadic `extern` declarations with C default argument promotions | ✅ Shipped in `v0.1.0-alpha.6` |
| Variadic `export` definitions with context-typed `va_arg()` | ✅ Unreleased (this branch) |
| First-class function values and indirect calls | ✅ Shipped in `v0.1.0-alpha.6` |
| Pointer/integer/function-value casts in both directions | ✅ Shipped after `v0.1.0-alpha.6` |
| `argc`/`argv` entry point, with its signature checked (`E0477`) | ✅ Shipped after `v0.1.0-alpha.6` |
| Duplicate struct-initializer field rejected (`E0404`) | ✅ Shipped after `v0.1.0-alpha.6` |
| `kyn-build` hashes transitive C headers | ✅ Shipped after `v0.1.0-alpha.6` |
| `bool` ↔ float casts, and constant-cast folding | ✅ Shipped after `v0.1.0-alpha.6` |
| Folded-constant signedness and `E0420` deduplication | ✅ Shipped after `v0.1.0-alpha.6` |
| Swept safety-model and constant rules; §3.5 diagnostic corrected | ✅ Shipped after `v0.1.0-alpha.6` |
| Exported globals (`export var`/`let`/`const`) with the `E0476` ABI guard | ✅ Shipped after `v0.1.0-alpha.6` |
| `u128` constants above `i128`'s maximum in globals and comparisons | ✅ Shipped after `v0.1.0-alpha.6` |
| Leaf-based System V classification (nested, pointer, narrow-slot, fixed-array and 16-byte integer members) | ✅ Shipped in `v0.1.0-alpha.4` |
| Prebuilt release archives and installers (`packaging/`) | ✅ Shipped in `v0.1.0-alpha.4` |
| 128-bit integer constants in the type checker and back end | ✅ Shipped in `v0.1.0-alpha.4` |
| C ABI lowering (scalar SSE, `<2 x float>`, `{ f64, i32 }`/`{ i32, f64 }`, slices) | ✅ Shipped in `v0.1.0-alpha.3` |
| Const-polymorphic slicing and subslice syntax (`[..]`, `[start..]`, `[..end]`, `.ptr`, `.len`) | ✅ Shipped in `v0.1.0-alpha.3` |
| Relative-path imports, qualified aliases and module namespaces | ✅ Shipped in `v0.1.0-alpha.3` |
| Integer-class mixed float/integer aggregate C ABI cases | ✅ Shipped in `v0.1.0-alpha.3` |
| Integer-pair and nested-member aggregate C ABI coercions | ✅ Shipped in `v0.1.0-alpha.4` |
| SSE aggregate C ABI coercions (scalar, `f32`/`f64` pairs, `f32` triple/quad, mixed widths, `i8`/`i16`/`bool` members, layouts splitting SSE/INTEGER eightbytes) | ✅ Implemented |
| Explicit all-check runtime policy across profiles | ✅ Implemented |

See [docs/roadmap.md](docs/roadmap.md) for the exact scope and ordering.

---

## 📄 License

MIT — see [LICENSE](LICENSE).

---

<div align="center">

**Hardion Labs**  
Engineered to the core.

[![GitHub](https://img.shields.io/badge/GitHub-Hardion--Labs-181717?style=flat-square&logo=github&logoColor=white)](https://github.com/Hardion-Labs)
[![Repo](https://img.shields.io/badge/Repo-Kyn-181717?style=flat-square&logo=github&logoColor=white)](https://github.com/Hardion-Labs/Kyn)

</div>
