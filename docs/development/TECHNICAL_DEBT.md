# Technical debt

The live register of known structural debt. Each item names the evidence,
the risk, the recommended fix and the priority phase from
[ROADMAP.md](../roadmap.md). Items are closed only when the code and the
tests change — deleting a line here requires evidence, not optimism.

Reconciled 2026-12-17 against the source tree (see
[PROJECT_ARCHITECTURE_AUDIT.md](PROJECT_ARCHITECTURE_AUDIT.md)).

## Open debt

### TD-1 — The member-offset rule is implemented twice in `sema` (P0)

`placeFields` records `Placed.byte_offset`; `pathByteOffset`
(`sema.zig:4560`) re-implements the same cursor/alignment walk for
multi-level `offsetof` paths while its comment claims it reads the offsets
`placeFields` computed. Packed, bitfield and anonymous-member shapes are
where the two loops can drift, and a drift would silently disagree with
`abi.md` and the clang measurements.

**Fix:** answer `pathByteOffset` from the `Placed` records, or add a
differential test asserting both agree for every fixture shape.
**Status:** open.

### TD-2 — `sizeof`/`alignof` have two evaluators on two layout engines (P0/P1)

Constant contexts answer via `layoutOfType` → `aggregateLayoutGuess`
(`sema.zig:4555`); lowered code emits an LLVM `getelementptr` constant
expression (`backend/llvm.zig:3899–3912`) so "the target's layout decides
the value". Agreement rests on explicit padding in the emitted types plus
tests, not on one shared computation. This is the duplicated-evaluator
pattern the architecture rules prohibit.

**Fix:** lower layout queries to constants computed from the sema layout
model; keep the LLVM form as a differential test against clang.
**Status:** open.

### TD-3 — `usize`/`isize` are fixed at 64 bits (P2)

`types.zig:690` hardcodes 64-bit `usize`. Correct for every target in the
matrix (LP64 only), but it must be derived from the target pointer width
before any 32-bit target is admitted. Tracked by
`CONSTANT_EVALUATION_ROADMAP.md` §4; no 32-bit target can be validated in
the current environment.

**Fix:** thread the target pointer width into `Primitives`; admit a 32-bit
matrix entry only with execution validation. **Status:** open, correctly
blocked.

### TD-4 — Volatile is partial (P1)

Aggregate assignment through a volatile pointer (`E0498`) and slicing a
volatile array (`E0499`) are rejected rather than lowered. Correct as an
honest refusal, but it blocks MMIO structures.

**Fix:** lower both forms as element-wise volatile access, with IR tests.
**Status:** open.

### TD-5 — Atomics are partial (P1)

Only `atomic_load`/`atomic_store` exist. Exchange, compare-exchange, fetch
operations, test-and-set, clear and memory fences are missing, and no test
runs a multi-threaded scenario.

**Fix:** complete the RMW/fence set behind the existing memory-order
checking (`E0523`–`E0527`); add IR-shape tests and, where possible, a
two-thread execution test. **Status:** open.

### TD-6 — Backend-owned naming in the semantic type model (P2)

Synthesized types carry `llvm_name` decided in `sema.zig` (336, 722, 761,
829, 854, 1596). Not an LLVM-type dependency (AD/§2.3 intact), but the
semantic layer should not own backend mangling.

**Fix:** document as an accepted deviation or move naming to the backend
keyed by declaration identity. **Status:** open (documentation fix
accepted first).

### TD-7 — Two user-visible codes are emitted from the backend (P2)

`E0603` and `E0604` (`backend/llvm.zig:1875,1958`) are reachable by user
code, while `safety-model.md` §4 defines `E06xx` as compiler-internal.

**Fix:** close the gap in sema or reclassify the two codes in
`docs/diagnostics.md`. **Status:** open.

### TD-8 — No cross-target or hardware execution validation (P4)

Cross objects are inspected (`e_machine`/class) but never executed; there
is no emulator in CI and no hardware. Freestanding tests are object-level.

**Fix:** add QEMU (or equivalent) to CI for aarch64/riscv64/freestanding
smoke runs; never claim runtime support from IR generation alone.
**Status:** open, environment-blocked.

### TD-9 — `std/` has no allocator interface (P3)

`std/core` is four pure modules. Allocators, collections, I/O and OS
layers do not exist. This is deliberate: the allocator contract must be
explicit (caller-supplied `*Allocator`, fixed-capacity variants) before any
collection lands, per the project's non-negotiable principles.

**Fix:** design the allocator interface first (P3.1), then collections that
take it explicitly. **Status:** open by design.

### TD-10 — Pending language decisions (P2)

- Re-export syntax for modules (current unaliased imports expose only the
  transitive closure).
- Any profile-specific check removal (currently forbidden by AD-5; needs a
  language decision plus profile-specific regressions).
- `unsafe`-style explicit contexts: not present in v0.1 by decision
  (`language-design.md` non-goals); revisit only with defined semantics.

**Status:** open, decisions required before code.

## Closed debt

None closed in this increment (documentation alignment only; no code
changes). Closing TD-1 or TD-2 requires tests, not doc edits.
