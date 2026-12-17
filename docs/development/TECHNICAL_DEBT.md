# Technical debt

The live register of known structural debt. Each item names the evidence,
the risk, the recommended fix and the priority phase from
[ROADMAP.md](../roadmap.md). Items are closed only when the code and the
tests change — deleting a line here requires evidence, not optimism.

Reconciled 2026-12-17 against the source tree after the P0 layout
centralization increment (see
[PROJECT_ARCHITECTURE_AUDIT.md](PROJECT_ARCHITECTURE_AUDIT.md)).

**Classification legend:** `FIXED` · `PARTIAL` · `OPEN` · `DEFERRED` ·
`N/A`. Every item records root cause, architectural impact, dependencies,
resolution and validation.

## Closed debt

### TD-1 — The member-offset rule was implemented twice in `sema` — `FIXED` (2026-12-17)

- **Root cause:** `pathByteOffset` re-implemented the field cursor walk to
  answer `offsetof` for promoted paths, while its comment claimed it read
  `placeFields`' records. The two walks disagree exactly where a sub-byte
  bitfield run shares one storage unit: the record walk knows the run
  occupies one 1/2/4/8-byte unit, the second walk counted each member's own
  `(bits+7)/8` bytes.
- **Architectural impact:** a wrong `offsetof` constant over such a struct
  (e.g. `{u3, u5, struct { … }}` → 2 instead of 1), silently disagreeing
  with the emitted type and with clang — the audit's "duplicated layout
  algorithm" class.
- **Dependencies:** none (self-contained in `sema.zig`).
- **Resolution:** `pathByteOffset` sums the `Placed` records at each path
  level; the second cursor walk is deleted.
- **Validation:** unit test `sema.test "a path offset through a shared
  bitfield unit reads the placement records"` (4 shapes, clang-measured
  expectations); static assertions in
  `tests/integration/cases/layout_offsetof_static_assert.kyn`; runtime
  clang differential pair `tests/integration/abi/layout_bitfield_offset.{kyn,c,exit}`.

### TD-2 — `sizeof`/`alignof` had two evaluators on two layout engines — `FIXED` (2026-12-17)

- **Root cause:** constant positions folded through
  `layoutOfType` → `aggregateLayoutGuess`, but lowered code emitted an LLVM
  `getelementptr` constant expression, delegating the value to LLVM's layout
  of the emitted type — a second evaluator whose agreement with the frontend
  rested on tests, not on one implementation.
- **Architectural impact:** the exact "duplicated constant evaluator" the
  architecture rules prohibit; a future disagreement would make folded and
  executed `sizeof` differ inside one program.
- **Dependencies:** none beyond `backend/llvm.zig` already importing
  `sema.zig`.
- **Resolution:** `lowerLayoutQuery`/`lowerOffsetQuery` return integer
  constants from the frontend model; the IR instructions `layout_query` and
  `field_offset` and their writer arms are removed; an unsized type reaching
  the backend is `E0608` (internal), never a guess.
- **Validation:** unit test `llvm.test "sizeof, alignof and offsetof lower
  to frontend constants, not LLVM queries"` (asserts the constant `ret`s and
  the absence of any `getelementptr` in the module); existing `sizeof_*`,
  `layout_*` and `_Static_assert` fixtures re-run in CI; `kync emit-llvm`
  inspected locally on the fixtures (offsets appear as `i64 1`/`i64 10`/
  `i64 2`, zero `getelementptr`).

## Open debt

### TD-3 — `usize`/`isize` are fixed at 64 bits — `OPEN` (P2)

- **Root cause:** `types.zig:690` hardcodes 64-bit `usize`; correct only
  because the target matrix admits LP64 targets exclusively.
- **Architectural impact:** any future 32-bit matrix entry would silently
  disagree with pointer width.
- **Dependencies:** a 32-bit target that can be executed in validation
  (none available; Increment 2 of the P0/P1 plan).
- **Resolution:** thread the target pointer width into `Primitives`; admit
  a 32-bit entry only with execution validation. Never claim 32-bit support
  from IR generation alone.
- **Validation:** unit tests over two target widths plus an executed 32-bit
  fixture before any matrix change.

### TD-4 — Volatile is partial — `FIXED` (2026-12-17, P1 Increment 3)

- **Root cause:** aggregate assignment through a volatile pointer (`E0498`)
  and slicing a volatile array (`E0499`) were rejected rather than lowered
  — an honest refusal, but it blocked MMIO structs. A second hole let
  `address_of` drop the qualifier: `&(*q)` for a `q: *volatile [N]T` produced
  a plain `*[N]T`, so the cast `&(*q) as []T` (and `q as []T`, which never
  checked the qualifier) formed a slice without ever tripping `E0499`.
- **Architectural impact:** MMIO code could not copy a register block; the
  slice refusal could be walked around with a cast, silently making every
  access through the slice ordinary.
- **Dependencies:** none beyond the volatile load/store path (P0 layout work
  was already merged).
- **Resolution:** aggregate assignment now lowers as a single volatile store
  of the complete value — the value is materialized once, written with one
  `store volatile`, and the target is never read back, so the value of the
  assignment is the value stored (language reference §5.11). `address_of`
  keeps the qualifier of a volatile location, and `checkCast` rejects every
  slice formed from a volatile pointer (`q as []T`, `&(*q) as []T`) with
  `E0499`, which now has one meaning: a slice cannot carry volatility.
  Slice formation stays rejected by design — carrying `volatile` on a slice
  would be a type-system feature, not a lowering gap.
- **Validation:** positive case `tests/integration/cases/volatile_aggregate_assign.kyn`
  (copy, initializer and value forms, exit 22), an IR check in `run.sh`
  (a `store volatile %struct` with no `load volatile` in the module) and the
  `zig build test` IR test `an aggregate store through a volatile pointer is
  volatile with no read-back` (exactly two volatile stores, zero volatile
  loads); `tests/integration/errors/volatile_slice.kyn` covers all three
  refused slice forms.

### TD-5 — Atomics are partial — `FIXED` (2026-12-17, P1 Increment 4)

- **Root cause:** only `atomic_load`/`atomic_store` with memory orders were
  built (first slice); RMW operations and fences were never added.
- **Architectural impact:** no lock-free algorithms, no atomic flags; the
  memory-order checker (`E0523`–`E0527`) exists and must be extended, not
  replaced.
- **Dependencies:** none for the operations themselves; concurrency
  execution tests need a harness that can validate them reliably (still not
  built — v0.1 has no threads, so the validation is single-threaded).
- **Resolution:** `atomic_exchange`, `atomic_compare_exchange` (with the C11
  success/failure rules: the failure half must be a load ordering and no
  stronger than the success half — checked, not left to LLVM),
  `atomic_fetch_{add,sub,and,or,xor}` and `atomic_fence` are implemented and
  lower to `atomicrmw`, `cmpxchg` and `fence` with the requested orderings —
  never strengthened, never weakened (a relaxed fence emits no instruction,
  which is exactly what C11 defines it to order). Test-and-set and clear
  follow from exchange and store on a one-byte object, as C11's
  `atomic_flag` does, and are documented rather than duplicated as builtins.
  The order checker was extended in place (`E0527`), not replaced.
- **Validation:** parser tests (all builtins, `E0523`/`E0524`/`E0525` on the
  new names), sema tests (`expectClean` for the valid forms; `E0527` for a
  release failure and for a failure stronger than its success; `E0526` for a
  fetch on a pointer and for a mismatched expected pointer), the
  `zig build test` IR test asserting `atomicrmw`/`cmpxchg` orderings and
  exactly one `fence` (seq_cst emitted, relaxed not), the
  `cases/atomic_rmw` positive case executed at exit 130, `run.sh` IR greps,
  and an `objdump` machine-code check that the exchange compiles to `xchg`
  and the fetch operations to locked instructions on x86_64 — the only place
  a lock-free statement is made. The emitted IR is parsed by LLVM locally
  (`zig cc -c`) before it is claimed.

### TD-6 — Backend naming lives in the semantic type model — `OPEN` (P2)

- **Root cause:** synthesized types carry an `llvm_name` string decided in
  `sema.zig` so the emitter and tests agree on one spelling.
- **Architectural impact:** none today (a name string, not an LLVM type;
  the backend-independence rule holds), but the semantic layer should not
  own backend mangling indefinitely.
- **Dependencies:** a naming scheme keyed by declaration identity in the
  backend; touches synthesized-type tests.
- **Resolution:** document as an accepted deviation (current state) or move
  naming into the backend keyed by declaration identity.
- **Validation:** either way, the emitted-IR tests must stay byte-identical
  or the rename must be deliberate and recorded.

### TD-7 — Two user-visible codes are emitted from the backend — `OPEN` (P2)

- **Root cause:** `E0603` (pointer difference without a known scalar size)
  and `E0604` (callee without a function signature) are reachable by user
  code while `safety-model.md` §4 defines `E06xx` as compiler-internal.
- **Architectural impact:** a semantic gap is surfaced late; diagnostics
  remain honest, but the stage attribution is wrong.
- **Dependencies:** closing each gap in sema (may require new sema
  diagnostics with their own codes).
- **Resolution:** close the gap in sema, or reclassify the two codes in
  `docs/diagnostics.md` with a note. `E0608` (added with TD-2) follows the
  documented internal pattern.
- **Validation:** negative fixtures for whatever sema diagnostic replaces
  each; doc-code coverage gate (`check_diagnostic_docs.py`).

### TD-8 — No cross-target or hardware execution validation — `OPEN` (P4, environment-blocked)

- **Root cause:** no emulator in CI and no hardware; cross objects are
  inspected (`e_machine`/class) but never executed.
- **Architectural impact:** target claims must stay at "object generation"
  level; nothing in the compiler is wrong, the evidence is missing.
- **Dependencies:** QEMU (or equivalent) in CI — not installable from the
  allowed hosts in this environment.
- **Resolution:** add an emulator smoke run per target; never claim runtime
  support from IR generation alone.
- **Validation:** executed freestanding/cross fixtures in CI before any
  support-level claim is promoted.

### TD-9 — `std/` has no allocator interface — `OPEN by design` (P3)

- **Root cause:** the allocator contract must be explicit (caller-supplied
  `*Allocator`, fixed-capacity variants) before any collection lands, per
  the non-negotiable principles.
- **Architectural impact:** none; the absence is the correct state until
  the contract is designed.
- **Dependencies:** the allocator interface design first (P3.1), then
  collections that take it explicitly.
- **Resolution:** design document → interface → collections; every API
  documents its allocation behavior.
- **Validation:** freestanding tests proving `core/` stays allocation-free;
  explicit-allocator tests for each collection.

### TD-10 — Pending language design decisions — `OPEN` (P2, decision required before code)

- **Root cause:** three questions were deliberately left undecided:
  re-export syntax for modules; any profile-specific check removal
  (forbidden by AD-5 until a language decision plus profile-specific
  regressions exist); explicit `unsafe`-style contexts (absent in v0.1 by
  decision).
- **Architectural impact:** none while undecided; the risk is an
  undocumented decision creeping in.
- **Dependencies:** a design decision recorded in
  `docs/development/ARCHITECTURE_DECISIONS.md` (or the language spec) for
  each.
- **Resolution:** decide each explicitly, in writing, before code.
- **Validation:** decision record + tests for whatever is decided.

## No longer applicable

None. (The audit's F-1/F-2 findings are tracked here as TD-1/TD-2 and are
closed above; the `llvm_name` and `E0603`/`E0604` findings remain TD-6/TD-7.)
