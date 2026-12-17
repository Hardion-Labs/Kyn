# Kyn design principles — the non-negotiable identity

**Kyn is C 2.0: a modern, safe and explicit systems programming language.**
Its foundation is C's philosophy; its architectural inspiration is Zig.
This document is binding: every feature, refactor and documentation change
is evaluated against it. When an instruction conflicts with this document,
stop and explain the conflict before implementing.

Companion documents: [../language-design.md](../language-design.md)
(rationale and shape), [../safety-model.md](../safety-model.md) (checks),
[../memory-model.md](../memory-model.md) (memory rules),
[../development/ARCHITECTURE_DECISIONS.md](../development/ARCHITECTURE_DECISIONS.md)
(decisions that must not be reversed).

## 1. What Kyn is

A low-level systems language for kernels, drivers, embedded systems,
runtimes and performance-sensitive software, in which the programmer stays
in control of memory, execution, allocation, ABI, hardware and runtime
behavior. Kyn is not Rust with C syntax, not C with cosmetic changes, and
not a dialect of Zig. It is an independent evolution of C.

## 2. C as the foundation

Preserve what makes C suitable for systems programming:

- direct memory access and explicit pointers (raw pointers are first-class);
- predictable data layout and straightforward C ABI interoperability;
- explicit, manual memory management;
- explicit control flow and minimal abstraction overhead;
- a small runtime requirement — freestanding is a first-class capability;
- hardware and operating-system programming without fighting the language.

## 3. Zig as architectural inspiration

Adopt, after evaluation against Kyn's own architecture:

- explicit allocators; no implicit heap allocation, ever;
- compile-time evaluation with strong, deterministic diagnostics;
- freestanding programming and explicit control over runtime behavior;
- predictable generated code; no mandatory garbage collector;
- cross-compilation as a first-class concern;
- simple, explicit language constructs.

Do not copy Zig blindly. Every borrowed idea must justify its cost in
Kyn's terms.

## 4. Safety without Rust's programming model

Kyn provides modern safety **without** mandatory ownership or borrowing.
Safety comes from better types, explicit operations, compile-time
analysis, runtime checks where configured, and strong diagnostics — never
from restricting legitimate low-level programming.

## 5. Non-negotiable principles

| Principle | Required behavior |
| --- | --- |
| Memory management | Explicit |
| Allocation | Never implicitly hidden |
| Pointers | Raw pointers supported, first-class |
| Runtime | Optional |
| Garbage collection | Not required, not present |
| Ownership | Not required |
| Borrow checking | Not required |
| ABI | C interoperability, measured not assumed (AD-3) |
| Performance | No hidden overhead |
| Safety | Configurable and explicit; a release profile never silently changes defined behavior (AD-5) |
| Compile time | Powerful and deterministic |
| Hardware access | First-class capability |
| Error handling | Explicit values, never an unwinder (AD-1) |
| Cross-compilation | First-class capability |
| Freestanding | First-class capability |
| Optimization | Semantics-preserving only |
| Language complexity | Controlled; every feature justifies itself |

Rules of application:

- No feature is introduced merely because another language has it.
- No feature is removed merely because another language calls it unsafe.
- Every design decision is justified by Kyn's objectives and recorded.

## 6. Prohibited architectural changes

The following must **never** become required parts of Kyn's programming
model, in the language, the standard library or the toolchain:

- ownership tracking, borrow checking, lifetime annotations;
- mandatory immutable or unique borrowing;
- garbage collection or automatic reference counting;
- mandatory smart pointers, mandatory RAII, hidden destructors;
- implicit heap allocation or hidden allocator globals;
- mandatory traits or inheritance;
- a mandatory runtime or mandatory async runtime;
- automatic memory management of any kind.

Optional libraries may build higher-level abstractions on top of the core
language without changing these rules. Deferred until the core language is
stable (not permanently forbidden, but requiring a design that demonstrates
concrete value and compatibility with this document): complex closures,
lambda-heavy syntax, operator overloading, inheritance, runtime reflection,
complex macros, coroutines, async/await, sophisticated package management,
complex trait systems.

## 7. Memory model in one paragraph

Storage is explicit: stack locals, static globals, string literals, and
memory the program obtains itself. Allocation is always an explicit call
with an explicit cost; the standard library exposes allocator interfaces
that the caller supplies, and collections either take an allocator
explicitly or offer fixed-capacity variants. Pointer arithmetic, `volatile`,
atomics, explicit alignment and explicit layout are language features, not
escapes from it. Undefined behavior is documented, not improvised — see
[../safety-model.md](../safety-model.md) §3.

## 8. Safety model in one paragraph

Checks are classified, configured and observable: compile-time checks with
stable diagnostic codes, runtime checks (bounds, overflow, division,
shifts, exact-null dereference) that are **never silently removed** by a
profile, and explicitly documented undefined behavior for what the language
does not check. Safety configuration is independent of optimization level.
Raw pointers and arbitrary indexing remain available; the language does not
pretend to verify what it cannot.

## 9. Target and ABI model in one paragraph

The target is explicit and centralized (`compiler/target.zig`): a triple is
accepted only when the layout model represents it, otherwise it is refused
with the reason named. The C ABI classifier is defined for the targets that
have been measured against clang — today `x86_64` Linux System V — and an
unmeasured boundary is rejected (`E0473`), never guessed (AD-3). Hardware
support is claimed only when code has been executed on it, not when IR
generation succeeds.

## 10. Compiler architecture rules

- The pipeline stays staged: source → lexer → parser → AST → name
  resolution → semantic analysis → constant evaluation → typed IR →
  backend → object/executable.
- No semantic decisions in the lexer; no type checking in the backend; one
  constant evaluator; one layout algorithm per query (the audit's F-1/F-2
  deviations were closed 2026-12-17: `pathByteOffset` reads the placement
  records and `sizeof`/`alignof`/`offsetof` lower to frontend constants —
  see
  [../development/PROJECT_ARCHITECTURE_AUDIT.md](../development/PROJECT_ARCHITECTURE_AUDIT.md)
  and [../compiler-architecture.md](../compiler-architecture.md) "The layout
  model").
- The language specification is independent of LLVM; LLVM is an
  implementation backend, not the definition of Kyn, and another backend
  must remain possible.
- Frontend target assumptions live in the target model, not scattered.

## 11. Standard-library principles

- Layered as: freestanding core → allocators → collections → I/O → hosted
  OS interfaces → architecture-specific code.
- Freestanding code never depends on hosted runtime facilities.
- Every API documents its allocation behavior; no API allocates without
  saying so, and none allocates behind the caller's back.
- The language has no hidden runtime (AD-6); anything a program links in is
  chosen by the program.

## 12. Testing and documentation requirements

- Every implemented feature has explicit positive **and** negative tests,
  Debug and ReleaseSafe coverage, and stable diagnostic codes.
- ABI behavior is measured against clang before it is implemented (AD-3).
- Documentation distinguishes **implemented**, **defined but not
  implemented**, **proposed** and **unsupported** — never present a plan as
  a capability.
- Tests are never weakened or removed to make a change pass.
- Where this document and the code disagree, the code wins and this
  document (or the code, if the code is wrong) is corrected in the same
  change (AD-4).
