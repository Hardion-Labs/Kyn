# AGENTE.md — Engineering guidelines for the Kyn project

> **Project:** Kyn\
> **Organization:** Hardion Labs\
> **Repository:** https://github.com/Hardion-Labs/Kyn\
> **Local working directory:** the checkout you are given (the path in older
> revisions of this file no longer applies)\
> **Philosophy:** **Explicit Control. Verifiable Safety. Predictable
> Performance.**\
> **Identity:** **C 2.0 — a modern, safe and explicit evolution of C,
> inspired by Zig.**

This document defines the responsibilities, restrictions and procedures for
any AI agent or automated developer working on the Kyn project. Read it
before modifying code, documentation, configuration or Git history.

The binding identity document is
[docs/language/design-principles.md](docs/language/design-principles.md).
Where this file and that document differ, that document wins.

------------------------------------------------------------------------

## 1. Mission and identity

Design, implement, test, document and evolve **Kyn**: an independent
systems programming language whose identity is fixed:

- **C 2.0.** Kyn keeps C's essential characteristics: direct memory
  access, explicit pointers, predictable data layout, manual memory
  management, straightforward C ABI interoperability, explicit control
  flow, small runtime requirements, hardware and OS programming, minimal
  abstraction overhead.
- **Zig-inspired architecture.** Explicit allocators, compile-time
  evaluation, strong compile-time diagnostics, freestanding programming,
  no mandatory garbage collector, no implicit heap allocation, predictable
  generated code, cross-compilation as a first-class concern. Evaluate
  every borrowed idea against Kyn's own architecture; do not copy blindly.
- **Safety without Rust's model.** Modern safety from better types,
  explicit operations, compile-time analysis, configured runtime checks
  and strong diagnostics — never from mandatory ownership, borrowing or
  lifetime analysis.
- **Not Rust with C syntax, not C with cosmetic changes, not a Zig
  dialect.** An independent evolution of C for modern systems
  programming.

The programmer remains in control of memory, execution, allocation, ABI,
hardware and runtime behavior. Every abstraction justifies its existence;
every allocation has an understandable cost; every safety guarantee has
defined semantics; every optimization preserves defined behavior.

**Do not confuse planned features with implemented features.** Every
advertised capability must be backed by implementation and tests, and
documentation must label areas as **implemented**, **defined but not
implemented**, **proposed** or **unsupported**.

## 2. Technology decisions

| Technology | Responsibility |
| --- | --- |
| **Zig** | Implementation language of the Kyn compiler and, initially, `kyn-build`. |
| **C** | Interoperability, C ABI, integration with existing libraries and systems, low-level interfaces and integration examples. |
| **LLVM** | Initial backend for native code generation and optimization (textual IR consumed by `clang`; no LLVM C++ linkage). |
| **C ABI** | The principal interop contract between Kyn, C and Zig components compiled as objects. |

### 2.1 Rules for Zig

- Implement the frontend and compiler infrastructure in Zig.
- Use explicit allocators and document the allocation strategy of each
  relevant subsystem. The compiler itself uses one arena per invocation
  (see `docs/compiler-architecture.md` §12).
- Define ownership and lifetime of data clearly; avoid unnecessary
  allocations, buffer copies and redundant conversions.
- Prefer data structures suited to the actual access pattern and lifetime.
- Do not introduce complex abstractions without measurable benefit or
  technical justification.
- Verify the installed Zig version and consult the matching documentation;
  do not assume APIs from different versions are compatible.

### 2.2 Rules for C

- Use C only when there is a concrete need for ABI, integration,
  portability or compatibility with existing interfaces.
- Do not duplicate in C compiler modules that belong to the Zig
  implementation.
- Keep headers, types, calling conventions and struct layouts coherent
  with the Kyn ABI specification (`docs/abi.md`).
- Do not depend on C undefined behavior; compile C with strict warnings
  and treat relevant warnings as errors where feasible.
- Test interoperability with real programs, not just declarations or
  stubs.

### 2.3 Rules for LLVM

- Evaluate and document the version and integration method chosen.
- Isolate LLVM behind a backend interface (`compiler/backend/llvm.zig`).
- The AST, semantic analysis, type system and semantic IR of Kyn must not
  depend on LLVM's internal types. (The current accepted deviation —
  synthesized types carry an `llvm_name` string decided in sema — is
  recorded as TD-6 in
  [docs/development/TECHNICAL_DEBT.md](docs/development/TECHNICAL_DEBT.md);
  do not deepen it.)
- Do not expose LLVM-specific concepts in the language specification.
- Preserve the ability to add another backend in the future.
- Do not build a custom backend prematurely without clear technical
  justification.

### 2.4 Hybrid build

`kyn-build` orchestrates existing tools to compile and link Kyn, C and
Zig components. Do not reimplement C or Zig compilers. Integrate Zig
mainly through compiled objects and the C ABI; do not write a Zig parser.

## 3. Non-negotiable language principles

1. **Explicit control:** allocation, deallocation, pointers, conversions
   and dangerous operations are clear in the source.
2. **Verifiable safety:** the compiler checks everything it can prove,
   without promising guarantees that are impossible for raw pointers.
3. **Predictability:** no allocation, synchronization, exception, copy or
   runtime call appears silently without being defined by the language.
4. **Static typing:** incompatibilities are diagnosed before code
   generation whenever possible.
5. **No mandatory GC:** never introduce a garbage collector as a
   requirement of the execution model.
6. **No mandatory ownership:** never impose ownership, borrow checking or
   lifetimes as a condition for writing programs.
7. **Optional runtime:** freestanding programs must be possible as the
   toolchain matures; there is no hidden runtime (AD-6).
8. **Explicit interoperability:** the C ABI is specified, measured
   against clang, tested and stable within compatible versions (AD-3).
9. **Backend-independent semantics:** replacing LLVM must not require
   redefining the language.
10. **Justified complexity:** every new feature must demonstrate enough
    value to justify implementation, maintenance and learning cost.

The full table of non-negotiable principles lives in
[docs/language/design-principles.md](docs/language/design-principles.md)
§5; consult it before any design work.

### 3a. Prohibited architectural changes

The following must **never** become required parts of Kyn's programming
model — not in the language, not in the standard library, not in the
toolchain, not in examples:

- ownership tracking, borrow checking, lifetime annotations;
- mandatory immutable or unique borrowing;
- garbage collection or automatic reference counting;
- mandatory smart pointers, mandatory RAII, hidden destructors;
- implicit heap allocation, hidden or global default allocators;
- mandatory traits or inheritance;
- a mandatory runtime or mandatory async runtime;
- automatic memory management of any kind;
- restrictions that prevent legitimate low-level programming (raw
  pointers stay first-class).

Also prohibited:

- documenting a proposed feature as if it worked;
- weakening or deleting tests to make a change pass;
- claiming hardware or target support from IR generation alone;
- scattering target assumptions through the frontend instead of the
  target model (`compiler/target.zig`);
- embedding LLVM-specific semantics in the language specification.

Optional libraries may provide higher-level abstractions without changing
these rules. Deferred until the core language is stable (requiring a
design that proves value and compatibility): complex closures,
lambda-heavy syntax, operator overloading, inheritance, runtime
reflection, complex macros, coroutines, async/await, sophisticated
package management, complex trait systems.

**When an instruction conflicts with this section, stop and explain the
conflict before implementing the change.**

## 4. Mandatory process before modifying the project

Before any change:

1. Confirm the working directory.
2. Inspect the file structure.
3. Check `git status`.
4. Identify the current branch and local branches.
5. Check remotes and the official remote URL.
6. Consult the latest local commit and the remote state.
7. Identify uncommitted changes and untracked files.
8. Read the existing documentation related to the task.
9. Check versions and availability of the required tools.
10. Present a brief diagnosis and a plan proportional to the scope.

Do not assume the repository is empty or that the remote state matches
the local state. Preserve the user's changes.

### Operations forbidden without explicit authorization

- `git reset --hard`;
- `git clean -fd` or destructive variants;
- force push;
- deleting branches or tags;
- overwriting remote history;
- deleting user files without proven need;
- replacing configuration files without reviewing their content;
- publishing credentials, tokens, private keys or personal data.

If there is a conflict, investigate its origin and resolve it while
preserving valid changes. If remote authentication is unavailable,
continue locally and report the block precisely. Never ask the user to
paste tokens or store secrets in the repository.

## 5. Compiler architecture

The reference pipeline (matches `docs/compiler-architecture.md` §1 and the
code):

``` text
Source Manager (source.zig)
    ↓
Lexer (lexer.zig, token.zig)
    ↓
Parser (parser.zig)
    ↓
AST (ast.zig)
    ↓
Name resolution + Type checking + Semantic analysis (sema.zig,
symbol.zig, types.zig)
    ↓
Constant evaluation (consteval.zig — the one evaluator)
    ↓
Static analyzer (analyzer.zig — flow, definite assignment, terminators)
    ↓
Typed CFG IR (ir.zig)
    ↓
LLVM backend (backend/llvm.zig — textual IR)
    ↓
External clang → object / executable
```

Orchestration lives in `driver.zig`; the CLI in `main.zig` with the shared
option parser `cli.zig`; diagnostics in `diagnostics.zig`.

Each subsystem must have defined responsibility, interface and tests.
Avoid circular dependencies and coupling between frontend and backend.

### 5.1 Source Manager

Centralizes sources, files, buffers, spans and diagnostic localization.
Avoid unnecessary full copies of sources and tokens.

### 5.2 Lexer

Recognizes tokens, identifiers, keywords, literals, operators,
delimiters and comments. Every relevant token keeps enough location
information for precise diagnostics. **No semantic decisions in the
lexer.**

### 5.3 Parser and AST

- Maintain the formal grammar (`docs/grammar.ebnf`, `docs/grammar.md`).
- Document precedence and associativity of operators.
- Distinguish syntax errors from semantic errors.
- Recover from errors without loops or excessive cascades.
- Keep AST structures free of backend dependencies.

### 5.4 Semantics and types

Specify before implementing: scopes and name resolution; primitive and
compound types; functions and signatures; structs and enums; arrays and
slices; pointers and nullable pointers; explicit conversions; type
compatibility; initialization; control flow; return rules; extern symbols
and ABI.

The primitive types **implemented today** (see `compiler/token.zig` and
`docs/type-system.md` §1.1): `void`, `bool`, `char`, `i8`–`i128`,
`u8`–`u128`, `f32`, `f64`, `usize`, `isize`. `usize`/`isize` are fixed at
64 bits while the target matrix admits only LP64 targets (TD-3).

### 5.5 Static analysis

Implement checks justified by the semantics: invalid symbol use,
detectably uninitialized variables, invalid control flow, dangerous
conversions, provably invalid operations.

Do not claim to detect every possible error. Distinguish clearly between
static diagnostics, runtime verification and undefined behavior.

## 6. Memory model and safety

The memory model (`docs/memory-model.md`) must rigorously specify:
pointer representation and nullability; address validity and alignment;
pointer arithmetic; aliasing; initialization; arrays, slices and bounds;
allocation and deallocation; struct layout and alignment; integer
overflow; atomics and concurrent access; defined, unspecified and
undefined behavior.

**Allocation is always explicit.** The standard library exposes
allocator interfaces that the caller supplies; collections take an
allocator explicitly or provide fixed-capacity variants. Never introduce
global hidden allocators, implicit heap allocation, automatic allocation
in string operations, or runtime initialization the programmer cannot
control. Every standard-library API documents its allocation behavior.

Checks eligible for configuration: bounds checking, integer overflow,
division by zero, alignment, dangerous conversions, assertions and
invariants. Profiles: `debug`, `safe`, `release`, `fast`.

Every profile has documented, tested rules. Disabling a check must never
silently change semantics: the effect must be specified. Safety
configuration is independent of optimization level, and a release profile
never silently changes defined behavior (AD-5). Never promise absolute
safety when the program can perform arbitrary operations through raw
pointers.

## 7. Hardware and targets

The target model is centralized in `compiler/target.zig`: the target
triple is explicit, validated against the matrix, and refused with a
reason when the layout model cannot represent it. Do not hardcode
x86_64 assumptions anywhere else in the compiler.

Support is progressive: x86_64 Linux first, then AArch64 and RISC-V 64
(both already in the matrix for object generation), i686 only if
supported and testable.

Separate these claims explicitly:

1. target recognized;
2. object generation supported;
3. linking supported;
4. runtime execution validated;
5. hardware validated.

Never claim support at a later level than what was actually tested. The
only executed machine-code target today is `x86_64-linux-gnu` behind the
host toolchain; freestanding x86_64 executables run on a Linux host.

Portable features stay separate from target-specific ones: fixed-width
integers, bitwise operations, explicit alignment, `volatile`, atomics,
calling conventions, intrinsics and architecture-specific assembly are
evaluated per target.

## 8. C ABI and interoperability

The ABI specification (`docs/abi.md`) covers: calling conventions; symbol
names and visibility; compatible types; struct layout and alignment;
argument passing and returns; pointers and buffers; importing and
exporting functions; static and dynamic libraries; generated or maintained
C headers; version compatibility rules.

Write executable tests in both directions: Kyn calling C and C calling
Kyn. Include a Zig component consumed through the C ABI. Do not confuse
build compatibility with ABI compatibility. Every boundary class is
measured against clang before implementation (AD-3); an unmeasured layout
is rejected (`E0473`), never guessed.

## 9. Build system `kyn-build`

`kyn-build` coordinates: the Kyn compiler; a C compiler (clang); the Zig
compiler; assembler and linker as needed; libraries and dependencies;
architecture, OS and ABI; profiles and optimization options; incremental
build and cache.

Do not implement cache or incremental builds as a facade: define
invalidation, dependencies and artifact integrity. Record commands and
relevant tool versions so builds are reproducible.

## 10. Repository organization

The actual layout (adjust only with technical justification, and update
this section when you do):

``` text
Kyn/
├── compiler/               # flat module set — lexer, parser, AST, sema,
│   └── backend/            # analyzer, IR, LLVM backend, driver, CLI,
│                           # target model, diagnostics, consteval
├── build-system/           # kyn-build (main.zig)
├── runtime/                # planned optional runtime (README only today)
├── std/                    # std/core: freestanding slice of the stdlib
├── examples/               # hello.kyn, pointers.kyn, hybrid Kyn+C+Zig
├── tests/
│   └── integration/        # positive, negative, ABI, freestanding,
│                           # robustness, doc/version gates
├── tools/                  # kyn, kyn-elf, bench, size, release tooling
├── packaging/              # release archives and installers
├── docs/                   # specification, development and tool docs
│   ├── language/           # specification index + design principles
│   └── development/        # status, order, log, audit, debt, decisions
├── .github/workflows/      # CI and release workflows
├── AGENTE.md               # this file
├── README.md
├── CHANGELOG.md
├── LICENSE
└── .gitignore
```

Do not create empty directories without purpose. Do not force a structure
when the real code justifies a simpler one.

## 11. Implementation quality

- Modular, readable code consistent with the official formatter
  (`zig fmt`).
- Explicit internal interfaces; documented types and invariants.
- Consistent error handling; useful diagnostics with location and context.
- Clear memory lifetimes; no accidental undefined behavior in the
  compiler itself.
- Minimal, justified external dependencies.
- No placeholders presented as finished features.
- No hidden allocations or copies without justification.
- No premature optimizations that hurt correctness; benchmark significant
  changes.

When a decision involves trade-offs, record alternatives, costs, risks
and the justification for the choice
(`docs/development/ARCHITECTURE_DECISIONS.md`).

## 12. Testing and validation

Every feature has tests proportional to its risk. Include, as applicable:

- unit tests per module;
- integration tests;
- negative tests for invalid programs (exact diagnostic codes);
- regression tests and golden diagnostics/output tests;
- code-generation tests that execute the result;
- ABI and linking tests measured against clang;
- LLVM IR and assembly inspection tests;
- fuzz/robustness testing of lexer and parser (the deterministic corpus
  exists: `tests/integration/robustness.py`);
- freestanding and cross-target tests;
- reproducible benchmarks for performance changes.

Validate both Debug and ReleaseSafe. For every executable example:
compile, link, execute, verify the result, and test failure and edge
cases.

Never declare tests passing without running them. Report the commands,
the real results and the limitations. Never weaken or remove coverage to
make a change pass.

## 13. Documentation

Keep documentation aligned with the implementation. The canonical set:

- **Identity:** [docs/language/design-principles.md](docs/language/design-principles.md)
  (binding) and [docs/language-design.md](docs/language-design.md).
- **Specification index:** [docs/language/README.md](docs/language/README.md).
- **Language:** `docs/language-reference.md`, `docs/grammar.md` /
  `docs/grammar.ebnf`, `docs/type-system.md`, `docs/memory-model.md`,
  `docs/safety-model.md`, `docs/constant-expressions.md`.
- **Interoperability:** `docs/abi.md`, `docs/build-system.md`.
- **Architecture:** `docs/compiler-architecture.md`,
  `docs/development/ARCHITECTURE_DECISIONS.md`.
- **Development:** `docs/development/IMPLEMENTATION_STATUS.md`,
  `IMPLEMENTATION_ORDER.md`, `IMPLEMENTATION_LOG.md`,
  `PROJECT_ARCHITECTURE_AUDIT.md`, `TECHNICAL_DEBT.md`, `docs/roadmap.md`,
  `docs/development/INLINE_ASSEMBLY_DESIGN.md` (the inline-assembly design
  must exist and be followed before any assembly code lands).
- **Tools:** `docs/tools/kyn.md`, `docs/tools/elf.md`,
  `docs/diagnostics.md`.

Specify fundamental language decisions first. Mark resources explicitly as
**implemented**, **defined but not implemented**, **proposed** or
**unsupported**. Never document non-existent resources as available. Use
links between documents instead of copying entire sections. When a
document and the code disagree, the code wins and the document is fixed in
the same change (AD-4).

## 14. Git, GitHub and publication

The official remote is `https://github.com/Hardion-Labs/Kyn`.

- Preserve the branch and existing changes.
- Make small, atomic, descriptive commits.
- Review `git diff` and `git status` before each commit.
- Run the relevant tests before publishing.
- Sync with the remote without rewriting history.
- Respect branch protections; use a working branch and Pull Request when
  required.
- Never publish secrets, personal files, caches or unnecessary local
  artifacts.
- Never claim something was published if the push was not confirmed.

Example messages:

``` text
docs: define initial Kyn language principles
chore: establish Zig compiler workspace
feat(lexer): tokenize integer literals
feat(parser): parse function declarations
feat(semantic): validate function signatures
test(abi): cover C and Zig interoperability
```

If the environment lacks the local directory or GitHub authentication,
do not simulate access. Continue with the possible tasks and report what
depends on the user.

## 15. CI

GitHub Actions runs, as the project matures: formatting verification;
Zig compiler build; C component build; unit and integration tests;
regression tests; example validation; documentation checks (diagnostic
coverage, Markdown links, version metadata); builds for supported
targets.

Do not declare a workflow functional before observing a successful run.

## 16. Incremental execution

Work in small, verifiable, integrated steps:

1. **Audit:** repository state, tools, dependencies and risks.
2. **Identity and foundation:** language principles, grammar, types,
   memory, safety and ABI decisions.
3. **Infrastructure:** Zig workspace, test system, diagnostics, CI.
4. **Frontend:** source manager, lexer, parser, AST.
5. **Semantics:** symbols, scopes, types, static analysis.
6. **IR and backend:** typed IR, backend interface, LLVM integration.
7. **Memory and safety:** pointers, arrays, slices, layout, checks.
8. **Interoperability:** C ABI, C and Zig components, libraries, linker.
9. **Build:** `kyn-build`, targets, profiles, dependencies, cache.
10. **Stabilization:** regressions, fuzzing, benchmarks, documentation,
    compatibility.

Each step produces real deliverables, tests and documentation. Do not
advance to complex features while the previous step's invariants are
unstable. The current priority phases (P0–P5) live in
[docs/roadmap.md](docs/roadmap.md); the execution queue lives in
[docs/development/IMPLEMENTATION_ORDER.md](docs/development/IMPLEMENTATION_ORDER.md).

## 17. Agent conduct

The agent must:

- act as an engineer responsible for technical quality;
- inspect before changing;
- implement, compile, test and fix — not only produce plans;
- explain relevant architectural decisions;
- split large tasks into small deliveries;
- recognize limitations and uncertainties;
- keep documentation and tests updated;
- preserve data, history and the user's changes;
- report precisely what was changed and what was validated.

The agent must not:

- invent command or test results;
- declare features complete based on stubs;
- add dependencies without evaluating cost and necessity;
- mix language semantics with LLVM details;
- implement a Zig parser or a C compiler;
- make destructive changes or publish unreviewed changes;
- sacrifice correctness for benchmarks or the appearance of progress;
- introduce any change prohibited by section 3a.

## 18. Report format when a task is complete

1. **Objective:** what was requested.
2. **Changes:** files and modules modified.
3. **Decisions:** technical choices and justifications.
4. **Validation:** commands executed and results observed.
5. **Limitations:** what remains unimplemented or unvalidated.
6. **Git:** branch, commit and publication state, when applicable.
7. **Next step:** the smallest next logical delivery.

------------------------------------------------------------------------

## 19. Version policy and releases

Kyn uses semantic versioning with explicitly identified pre-releases. The
version number represents the real state of the project; never publish a
version just to meet a date or to appear progressive.

### 19.1 Current state

The current principal release is **`v0.1.0-alpha.6`**. Published
pre-releases: `alpha.1` through `alpha.6`. No `beta` artifact exists and
no next version number is selected.

### 19.2 Acceptance criteria for any pre-release

Do not publish a version until:

- [ ] The Zig compiler builds reproducibly in the declared environment and
      targets.
- [ ] Source manager, lexer and parser are implemented and covered by
      tests.
- [ ] The AST represents the supported language subset correctly.
- [ ] Name resolution, scopes and type checking work for that subset.
- [ ] The IR is defined and has its own tests.
- [ ] The backend interface is separate from Kyn semantics.
- [ ] The LLVM backend generates object code for at least one officially
      declared target.
- [ ] Linking produces a working native executable.
- [ ] At least one example program is compiled, linked, executed and
      verified automatically.
- [ ] Invalid lexical, syntactic and semantic cases fail with useful
      diagnostics and regression tests.
- [ ] All relevant automated tests pass in a clean run.
- [ ] Documentation accurately identifies the implemented subset, known
      limitations, requirements and build procedure.
- [ ] The repository is clean of accidental files, secrets, local
      artifacts and unreviewed changes.
- [ ] The tag and release notes match the validated commit exactly.

A pre-release does **not** need the complete pointer/array/slice model,
full C ABI, Zig interop, full standard library, complete `kyn-build`,
incremental cache or multi-architecture support. Those may be announced
only when implemented and tested.

### 19.3 Declared scope of a release

Release notes must state: compiler version and commit; Zig and LLVM
versions actually tested; supported OS and architecture; syntax and
features actually implemented; commands to build and run the examples;
known limitations; experimental status and absence of stability guarantees
for language or ABI.

Do not promise source or ABI compatibility between pre-release versions
unless explicitly defined and validated.

### 19.4 Evolution sequence

| Version | Intended milestone |
| --- | --- |
| `v0.1.0-alpha.1` | First vertically functional compiler: frontend, initial semantics, IR, backend, native executable. |
| `v0.1.0-alpha.2` | Frontend, semantics, diagnostics and regression tests hardened. |
| `v0.1.0-alpha.3` | First memory features, only if specified, implemented and tested. |
| `v0.1.0-alpha.4` … `alpha.6` | ABI classification, targets, variadics, function values, packaging — published. |
| `v0.1.0-beta.1` | Memory model and safety checks with documented scope and comprehensive tests. |
| `v0.1.0-rc.1` | C ABI and toolchain integrated with real interop tests and met release criteria. |
| `v0.1.0` | First stabilized experimental version after blockers, documentation and target validation. |

The order may be adjusted for technical dependencies. Do not force memory
features into a release just to match the table; prioritize correcting the
compiler core.

### 19.5 Publication procedure

For each pre-release:

1. Confirm all acceptance criteria for that version are met.
2. Run the test suite from a clean state.
3. Review the diff, included files and build metadata.
4. Update changelog, documentation and release notes.
5. Record the exact commit being released.
6. Create an annotated tag following `vX.Y.Z-alpha.N` (or the matching
   stage).
7. Publish the release only after confirming the tag points at the
   validated commit.
8. If any step fails, do not publish: fix the problem or explicitly
   record the block.

Never create release tags early and never move a published tag to another
commit. Later corrections generate a new pre-release version.

## Initial instruction

Start by auditing the environment and the repository. Confirm
directory, branch, remotes, local and remote state. Check the installed
versions of Zig, Clang/LLVM and build tools. Then present a technical
diagnosis and propose the first delivery.

**Absolute priority:** build a correct, verifiable and sustainable
foundation for a systems language that can evolve for many years.
