# Kyn language specification — index

Kyn is a modern evolution of **C**, inspired by **Zig**: a systems language
with explicit memory management, predictable performance, configurable
safety and no hidden behavior. This directory is the entry point to the
official specification. It does not duplicate content: each area below
links to the single canonical document that owns it.

The governing identity document is
[design-principles.md](design-principles.md). Every feature proposal is
evaluated against it.

## Status labels

Every specification area carries one of four labels. The label describes
the **documented behavior**, and the underlying document distinguishes
implemented from planned claims.

| Label | Meaning |
| --- | --- |
| **Implemented** | Specified, implemented, and covered by positive and negative tests |
| **Defined, not implemented** | Semantics decided and documented; the compiler does not yet implement them |
| **Proposed** | Under design; no implementation and no behavioral guarantee |
| **Unsupported** | Deliberately out of scope for v0.1; documented as a non-goal |

## Specification areas

| Area | Canonical document | Status |
| --- | --- | --- |
| Overview and design rationale | [../language-design.md](../language-design.md) | Implemented |
| Design principles and non-negotiable identity | [design-principles.md](design-principles.md) | Binding on all work |
| Lexical structure | [../language-reference.md](../language-reference.md) §1 | Implemented |
| Grammar | [../grammar.md](../grammar.md) · [../grammar.ebnf](../grammar.ebnf) | Implemented |
| Expressions and statements | [../language-reference.md](../language-reference.md) §4–§5 | Implemented |
| Types | [../type-system.md](../type-system.md) | Implemented |
| Pointers, slices and memory | [../memory-model.md](../memory-model.md) | Implemented |
| Structs, unions, bitfields, packed, alignment | [../language-reference.md](../language-reference.md) §3.4–§3.9 · [../design-unions-bitfields-packed.md](../design-unions-bitfields-packed.md) | Implemented |
| Functions, ABI and C interoperability | [../abi.md](../abi.md) | Implemented (x86_64 Linux System V boundary) |
| Error handling (`throws`/`raise`/`try`/`catch`/`errdefer`) | [../design-errors.md](../design-errors.md) | Implemented |
| Compile-time evaluation (`sizeof`, `offsetof`, `_Static_assert`, constants) | [../constant-expressions.md](../constant-expressions.md) | Implemented, partial (see §7 of that document) |
| Modules and imports | [../language-reference.md](../language-reference.md) §3.1 | Implemented (packages/re-exports: Proposed) |
| Safety model and profiles | [../safety-model.md](../safety-model.md) | Implemented (checks listed there) |
| Undefined behavior | [../safety-model.md](../safety-model.md) §3 · [../memory-model.md](../memory-model.md) §6 | Implemented (documented UB list) |
| Volatile | [../language-reference.md](../language-reference.md) §5.11 | Implemented: scalar, member, element and bitfield access plus aggregate assignment lower to volatile accesses; forming a slice from volatile memory is rejected (`E0499`) |
| Atomics | [../language-reference.md](../language-reference.md) §5.12 · [../memory-model.md](../memory-model.md) §5 | Partial: load/store with orders; RMW and fences **Defined, not implemented** |
| Concurrency | [../memory-model.md](../memory-model.md) §5 | Atomics implemented (load, store, exchange, compare-exchange, fetch, fence — language reference §5.12); threads and synchronization **Proposed** (std-layer) |
| Diagnostics | [../diagnostics.md](../diagnostics.md) | Implemented (181 stable codes) |
| Targets and code generation | [../abi.md](../abi.md) §8 · `compiler/target.zig` | Implemented (target matrix; execution validated for x86_64 Linux only) |

## Architecture documentation

| Area | Canonical document |
| --- | --- |
| Compiler pipeline and module responsibilities | [../compiler-architecture.md](../compiler-architecture.md) |
| Architecture decisions that must not be reversed | [../development/ARCHITECTURE_DECISIONS.md](../development/ARCHITECTURE_DECISIONS.md) |
| Constant evaluation internals | [../development/CONSTANT_EVALUATION_ROADMAP.md](../development/CONSTANT_EVALUATION_ROADMAP.md) |
| Memory model (language) | [../memory-model.md](../memory-model.md) |
| Target model | [../abi.md](../abi.md) §8, `compiler/target.zig` header comment |
| Engineering continuity record | [../continuity.md](../continuity.md) |

## Development documents

| Document | Purpose |
| --- | --- |
| [../development/PROJECT_ARCHITECTURE_AUDIT.md](../development/PROJECT_ARCHITECTURE_AUDIT.md) | Full architecture audit with evidence |
| [../development/IMPLEMENTATION_STATUS.md](../development/IMPLEMENTATION_STATUS.md) | Per-area status with evidence |
| [../development/IMPLEMENTATION_ORDER.md](../development/IMPLEMENTATION_ORDER.md) | Execution queue |
| [../development/IMPLEMENTATION_LOG.md](../development/IMPLEMENTATION_LOG.md) | What each cycle actually changed and ran |
| [../development/TECHNICAL_DEBT.md](../development/TECHNICAL_DEBT.md) | Debt register |
| [../roadmap.md](../roadmap.md) | Priority phases P0–P5 and release history |

## Rules for this specification

1. The implementation is the source of truth; where a document and the code
   disagree, the code wins and the document is corrected immediately
   (AD-4).
2. Proposed features are never documented as if they worked. Every area
   table above must keep an honest status label.
3. Language semantics are independent of LLVM. Nothing in this
   specification may depend on LLVM internals; the backend is swappable.
4. New syntax needs a grammar production, a semantic rule, stable
   diagnostics and positive **and** negative tests before it is specified
   as implemented.
