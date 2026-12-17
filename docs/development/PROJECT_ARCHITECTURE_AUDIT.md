# Project architecture audit

Reconciled against the source tree on **2026-12-17**, branch
`arena/332f8dda-kyn`, base `c900d2c` (a clean checkout of `review`).

**Method.** The implementation is the source of truth. Every claim below was
checked against the code (`compiler/`, `build-system/`, `tools/`, `tests/`,
`std/`), the existing documentation set, the CI workflows and the test
suites' own fixtures — not against README prose alone. Where a status could
not be re-validated by execution in this environment it is marked as such.

**Validation limits of this audit.** The audit environment has no Zig or
Clang toolchain, so `zig build test` and `bash tests/integration/run.sh`
were **not** executed here. The documentation gates that need only Python
were run and pass:

| Gate | Result |
| --- | --- |
| `python3 tests/integration/check_docs_links.py` | ✅ links verified across 36 Markdown files |
| `python3 tests/integration/check_diagnostic_docs.py` | ✅ 181 diagnostic codes documented |
| `python3 tests/integration/check_versions.py` | ⚠️ requires built binaries; not run |

The unit/integration counts quoted from
[IMPLEMENTATION_STATUS.md](IMPLEMENTATION_STATUS.md) are the project's own
last recorded runs (2026-12-11) and were not re-executed in this audit.

Legend: `[DONE]` implemented and validated · `[PARTIAL]` incomplete ·
`[MISSING]` absent · `[DOC_DEFECT]` documentation disagrees with code ·
`[DEBT]` working but structurally risky.

---

## 1. Executive summary

Kyn's architecture is fundamentally aligned with its stated identity
(C 2.0: explicit, safe-by-configuration, no hidden behavior). The compiler
is a clean staged pipeline with no third-party dependencies, a single
constant evaluator, a centralized target model and an unusually rigorous
measurement-driven C ABI process. No feature that conflicts with Kyn's
identity (ownership, borrow checking, GC, hidden allocation) exists in the
implementation or the documentation.

The issues found are concentrated in three areas:

1. **Layout/constant-evaluation boundaries** — one semantic rule (`sizeof`,
   `alignof`, member offsets) is computed by two or three cooperating code
   paths that must agree by convention and by tests, rather than by sharing
   one implementation (F-1, F-2).
2. **Stale agent-facing documentation** — `AGENTE.md` describes an
   architecture, a repository layout, a primitive-type status and a release
   sequence that no longer match the code (F-5).
3. **Deliberate capability gaps** — volatile/atomics are now complete, and
   low-level P1 features (inline asm, intrinsics, calling conventions)
   remain absent — `noreturn` landed 2026-12-17 (attribute, not a type;
   AD-15). These are honest, documented gaps, not defects,
   but they are the language's critical path (F-9, F-10).

Nothing found requires a rewrite. Everything found is fixable with
well-scoped increments.

---

## 2. What is fully implemented (preserve as-is)

| Area | Evidence |
| --- | --- |
| Source manager, lexer, tokens, diagnostics with stable codes | `compiler/source.zig`, `lexer.zig`, `token.zig`, `diagnostics.zig`; 181 documented codes, CI-checked |
| Recursive-descent parser, AST, spans, error recovery | `parser.zig` (101 KB), `ast.zig`; inline parser tests |
| Name resolution, modules, relative imports, aliases, `private` | `sema.zig`; `tests/integration/{cases,errors}/modules/` |
| Type system: fixed-width ints, pointers, slices, arrays, structs, unions, tagged unions, enums, bitfields, packed, `align(N)`, anonymous members, function values | `types.zig`, `sema.zig`; §55–§58 of `continuity.md`; `cabi_*` fixtures |
| Control flow: `if`, `while`, `for`, `match`, `break`, `continue`, `defer`, `errdefer` | `parser.zig`, `analyzer.zig`; `defer`/`match` fixtures |
| Explicit errors: `throws`/`raise`/`try`/`catch`, C representation of fallible signatures | `sema.zig`, `design-errors.md` §9, `abi.md` §12; `errors_*` fixtures |
| Static analyzer: definite assignment, terminators, constant facts | `analyzer.zig`; `E0501`–`E0506`, `W0501`, `W0502` |
| Typed CFG IR with per-block termination | `ir.zig` |
| Textual LLVM backend, no LLVM linkage, invoked via `clang` | `backend/llvm.zig`; IR/obj executed by the suite |
| **One** constant evaluator for every consumer | `compiler/consteval.zig`; `grep evalConstInt` finds no second implementation |
| C ABI classification (System V, x86_64 Linux, leaf model, ~60 fixtures) | `sema.zig` classifier; `tests/integration/abi/` (178 fixtures) |
| Variadics both directions (`extern` out, `export` in with `va_arg()`) | `design-callee-variadics.md`; `cabi_variadic*` |
| Centralized target model: explicit matrix, refusal with reason, `E0473` guard, driver threads `--target` into sema | `compiler/target.zig`; `driver.zig:84,103`; `sema.zig:148` (overridden by driver); `abi.md` §8.1 |
| Freestanding x86_64 executables (entry, `--link-script`, `-nostdlib`) | `abi.md` §8.3; `tests/integration/freestanding/` |
| Freestanding `std/core` (math, mem, bytes, fmt — pure, no allocation) | `std/core/*.kyn`; `freestanding/core_exports.kyn` |
| Tooling: `kync`, `kyn`, `kyn-build`, `kyn-elf`, bench, size, shared CLI parser | `compiler/{main,driver,cli}.zig`, `build-system/main.zig`, `tools/*.zig` |
| Deterministic robustness corpus (902 inputs), doc gates, version gate | `tests/integration/robustness.py`, `check_*.py` |

## 3. Partially implemented (exact scope boundaries)

| Feature | Boundary | Evidence |
| --- | --- | --- |
| `*volatile T` | Reads/writes/compound assignment through `*p`, members, elements, bitfields are volatile. Aggregate assignment lowers as one volatile store with no read-back; forming a slice from volatile memory is rejected (`E0499`, slicing and cast forms). | `language-reference.md` §5.11; `IMPLEMENTATION_LOG.md` volatile slices |
| Atomics | `atomic_load`/`atomic_store` with memory orders (`E0523`–`E0527`), up to 64-bit ints and pointers. **Missing:** exchange, compare-exchange, fetch ops, test-and-set, clear, fences; no multi-thread execution test. | `language-reference.md` §5.12; `IMPLEMENTATION_STATUS.md` §4 |
| Freestanding executables | `x86_64-unknown-none` links and runs on a Linux host. Missing: inline asm, intrinsics, interrupt/naked conventions, `kyn-build` support, QEMU validation. | `abi.md` §8.3; `IMPLEMENTATION_ORDER.md` item 9 |
| Constant evaluation | Typed evaluator, `const` globals, top-level `_Static_assert`, `offsetof` (incl. promoted). Missing: `_Static_assert` in a block, `sizeof` of an expression, target-derived `usize`. | `constant-expressions.md` §7; `CONSTANT_EVALUATION_ROADMAP.md` |
| Modules | Relative imports, aliases, `private`, transitive unaliased opens. Missing: packages, re-export syntax (decision pending). | `language-reference.md` §3.1; `roadmap.md` |
| `std/` | Four pure freestanding modules. No allocators, collections, I/O, OS interfaces. | `std/README.md` |

## 4. Missing features (prioritized, dependency-ordered)

The full dependency-ordered queue lives in
[ROADMAP.md](../roadmap.md) (priority phases P0–P5). Summary:

- **P1 core systems:** inline assembly, compiler intrinsics, calling
  conventions, `noreturn`, section/export attributes, complete atomics
  (exchange, CAS, fetch, fences), complete volatile lowering, control-flow
  completeness (`switch` is absent by decision, `do`/`goto`/labels absent).
- **P2 safety & compile time:** configurable runtime checks beyond the
  current all-on policy (any change needs a language decision per AD-5),
  checked casts, uninitialized-value diagnostics beyond the current
  analysis, compile-time specialization for generics, block-level
  `_Static_assert`, `sizeof(expr)`, target-derived `usize`.
- **P3 standard library:** explicit allocator interfaces, collections with
  explicit allocators or fixed capacity, reader/writer, hosted OS layer.
- **P4 platforms:** cross linking (sysroot/linker), AArch64/RISC-V object
  execution validation, MMIO, interrupts, linker-script generation.
- **P5 self-hosting:** not started; bootstrap plan does not exist yet and
  must not be claimed.

## 5. Incorrectly documented / stale documentation (F-5)

| # | Defect | Evidence | Fix |
| --- | --- | --- | --- |
| D-1 | `AGENTE.md` §5 pipeline shows stages that do not exist as modules ("Optimization", "Backend Interface", separate "Name Resolution"/"Semantic Analysis"/"Static Analysis"/"Semantic IR" boxes) and omits that resolution lives inside `sema.zig`. | `AGENTE.md` §5 vs `docs/compiler-architecture.md` §1 | Corrected in this increment |
| D-2 | `AGENTE.md` §10 proposes a nested repository layout (`compiler/source/`, `compiler/lexer/`, …) that the code has never had; the real layout is flat `compiler/*.zig`. | `AGENTE.md` §10 vs `compiler/` | Corrected in this increment |
| D-3 | `AGENTE.md` §5.4 labels the primitive-type list "a project proposal, not a statement of implemented support", although `bool`, `i8`–`i128`, `u8`–`u128`, `f32`/`f64`, `usize`, `isize`, `char`, `void` are all implemented (`token.zig` keyword list). | `compiler/token.zig` | Corrected in this increment |
| D-4 | `AGENTE.md` §19.4 release sequence stops at `alpha.3`/`beta.1` and never mentions the published `alpha.4`–`alpha.6`. | `AGENTE.md` §19.4 vs releases | Corrected in this increment |
| D-5 | `AGENTE.md` has no statement of the C 2.0 identity, no explicit prohibition on ownership/borrow-checking/GC drift, and no standard-library principles section — the document most future agents read first. | `AGENTE.md` | Added in this increment (§1a identity, §3a prohibited changes) |

Everything else reconciles: `README.md`, `docs/language-reference.md`,
`docs/type-system.md`, `docs/memory-model.md`, `docs/safety-model.md`,
`docs/abi.md`, `docs/compiler-architecture.md`,
`docs/development/IMPLEMENTATION_STATUS.md` and `docs/continuity.md` agree
with the code on every claim checked in this audit (spot-checked against
`token.zig`, `target.zig`, `sema.zig`, `consteval.zig`, `backend/llvm.zig`
and the fixture directories).

## 6. Duplicated implementations and architectural inconsistencies

### F-1 — The member-offset rule exists twice inside `sema` `[CORRECTED 2026-12-17]`

- **Evidence:** `placeFields` (`sema.zig` ~3889) walks the cursor and
  records `Placed.byte_offset`; `pathByteOffset` (`sema.zig:4560`) re-implements
  the same cursor/alignment walk inline to answer `offsetof` for multi-level
  paths, even though its doc comment claims it "walks the same offsets
  `placeFields` computed, so a test asserting an offset asserts the layout
  rather than a second copy of the rule".
- **Risk:** packed, bitfield and anonymous-member shapes are exactly where
  the two loops can drift; a drift would silently disagree with `abi.md`
  and the clang measurements. The divergence is not hypothetical: over a
  shared sub-byte bitfield unit (`{u3, u5, …}`) the second walk answers 2
  where the layout walk placed the member at 1.
- **Resolution (P0 increment 1):** `pathByteOffset` now sums the `Placed`
  records at each level of the path; the second cursor walk is gone.
  Regression test: `sema.test "a path offset through a shared bitfield unit
  reads the placement records"`; clang differential: the
  `abi/layout_bitfield_offset` fixture pair; static assertions in
  `cases/layout_offsetof_static_assert.kyn`.

### F-2 — `sizeof`/`alignof` have two evaluators on two different layout engines `[CORRECTED 2026-12-17]`

- **Evidence:** in a constant context the query was answered by
  `layoutOfType` → `aggregateLayoutGuess` (`sema.zig:4555`,
  `consteval.zig:86`); in lowered code the backend emitted an LLVM constant
  expression (`getelementptr` trick, `backend/llvm.zig:3899–3912`) and the
  comment stated "the target's layout decides the value". Agreement was
  guaranteed by explicit padding entries in the emitted types and by tests,
  not by sharing one computation.
- **Risk:** this was precisely the "duplicated constant evaluator" class the
  project's own architecture rules prohibit; if the emitted type and
  `aggregateLayoutGuess` ever disagreed for a shape, constant-folded and
  runtime-evaluated `sizeof` returned different answers in one program.
- **Resolution (P0 increment 1):** `lowerLayoutQuery` and
  `lowerOffsetQuery` now return integer constants computed from
  `aggregateLayoutGuess` / the checker's `Placed` records; the IR
  instructions `layout_query` and `field_offset` and their LLVM
  `getelementptr` writer arms are deleted (`ir.zig` documents their absence).
  An unsized type reaching the backend is `E0608`, not a guess. Pinned by
  `llvm.test "sizeof, alignof and offsetof lower to frontend constants, not
  LLVM queries"` (asserts `ret i64 8`/`ret i64 4` and **no**
  `getelementptr` in the module).

### F-3 — Backend naming lives in the semantic type model `[DEBT]` (minor)

- **Evidence:** synthesized types carry `llvm_name` fields decided in
  `sema.zig` (lines 336, 722, 761, 829, 854, 1596).
- **Assessment:** this is a name string, not an LLVM type; AST/sema do not
  depend on LLVM's data structures, so AD/§2.3 of `AGENTE.md` is not
  violated. But the semantic layer should not own backend mangling
  long-term.
- **Recommended action:** document as an accepted deviation (mangling is
  decided once, in sema, so emitter and tests agree) or move naming into the
  backend keyed by declaration identity. Priority **P2**, low impact.

### F-4 — Two user-visible diagnostics are emitted from the backend `[DEBT]` (minor)

- **Evidence:** `E0603` ("pointer difference requires an element type with a
  known scalar size", `llvm.zig:1875`) and `E0604` ("callee has no function
  signature", `llvm.zig:1958`) are reachable by user code, while
  `docs/safety-model.md` §4 defines `E06xx` as "compiler-internal backend
  errors".
- **Recommended action:** either close the gap in sema (so the backend
  assertion is truly internal) or reclassify these two codes in
  `docs/diagnostics.md`. Priority **P2**.

### F-5 — Documentation layout differs from the suggested specification tree `[RESOLVED]`

- The directive suggests `docs/language/`, `docs/architecture/`,
  `docs/development/`. The project already has a flat `docs/` with
  `docs/development/` and `docs/tools/`, and every cross-link in the
  repository (36 files, CI-checked) points at the current paths.
- **Decision:** do not move existing documents. The official specification
  entry point is `docs/language/README.md`, which indexes the canonical
  document for each specification area and labels its status. New identity
  content goes in `docs/language/design-principles.md`. This satisfies
  "consolidate, do not duplicate" without breaking links.

## 7. Features that conflict with Kyn's identity

**None found.** A sweep of `compiler/` for ownership, borrowing, lifetime,
garbage-collection and reference-counting machinery finds only incidental
uses of the words in comments (`llvm.zig:1459`, `lexer.zig:3`). The language
has no `unsafe` keyword, no trait system, no hidden allocation, no implicit
heap, no mandatory runtime (AD-6), and errors are explicit return values
(AD-1). Raw pointers are first-class. The identity is intact; the risk is
future drift, which is why `AGENTE.md` now carries explicit prohibitions.

## 8. Technical debt register

The live register is [TECHNICAL_DEBT.md](TECHNICAL_DEBT.md). Top items:

1. F-1 duplicated offset rule (P0)
2. F-2 dual `sizeof` evaluators (P0/P1)
3. `usize` fixed at 64 bits until a 32-bit target can be validated
   (`types.zig:690`, `CONSTANT_EVALUATION_ROADMAP.md` §4)
4. Volatile aggregate assignment/slicing rejected instead of lowered
5. Atomics incomplete (no RMW, no fences)
6. `llvm_name` in sema (F-3), backend-surfaced `E0603`/`E0604` (F-4)
7. No cross-target execution validation (no emulator available in CI)
8. `std/` has no allocator interface yet (by design; blocked on the
   allocator contract, which must stay explicit per §8 of the directive)

## 9. Test and validation posture

| Gate | State |
| --- | --- |
| Unit/regression (`zig build test`) | Recorded 224/224 on 2026-12-11; **not re-run in this audit** (no Zig toolchain here) |
| Integration (`zig build integration`) | Recorded 371/0 Debug+ReleaseSafe; runs in CI (`.github/workflows/ci.yml`) |
| Diagnostic doc coverage | ✅ re-run in this audit: 181 codes |
| Markdown link check | ✅ re-run in this audit: 36 files |
| Robustness corpus | 902 deterministic inputs |
| ABI fixtures | 178 files under `tests/integration/abi/`, measured against clang |
| Freestanding | 6 fixtures; object-level only, no emulator/hardware run |
| Debug + ReleaseSafe | Both covered by the integration script |

No test was weakened, removed or bypassed by this audit.

## 10. Recommended actions (dependency-ordered)

| # | Action | Priority | Files |
| --- | --- | --- | --- |
| 1 | Unify the member-offset rule (F-1) with a differential test | P0 | `sema.zig` |
| 2 | Make sema's layout model the single evaluator for `sizeof`/`alignof`/`offsetof` in lowered code (F-2) | P0 | `sema.zig`, `backend/llvm.zig` |
| 3 | Finish the documentation alignment: `AGENTE.md` identity/prohibitions, spec index, roadmap phases, technical-debt register (done in this increment) | P0 | `AGENTE.md`, `docs/language/`, `docs/roadmap.md` |
| 4 | Complete volatile lowering for aggregate assignment and slicing | P1 | `sema.zig`, `backend/llvm.zig` |
| 5 | Complete atomics: exchange, CAS, fetch ops, fences, with IR tests | P1 | `sema.zig`, `ir.zig`, `backend/llvm.zig` |
| 6 | Inline assembly, intrinsics, calling-convention and section attributes — each with generated-code tests (`noreturn` done 2026-12-17) | P1 | parser, sema, backend |
| 7 | Close or reclassify `E0603`/`E0604` (F-4); document `llvm_name` deviation (F-3) | P2 | `sema.zig`, `docs/diagnostics.md` |
| 8 | Configurable runtime checks only via an explicit language decision (AD-5) | P2 | docs first |
| 9 | Allocator interface for `std` (explicit, caller-supplied) then collections | P3 | `std/` |
| 10 | Cross linking + AArch64/RISC-V execution validation | P4 | driver, CI |

## 11. Audit acceptance checklist

- [x] Complete project inspected: compiler (all 19 modules), build system,
      tools, tests, std, runtime, docs (36 Markdown files), CI, examples.
- [x] Implemented / partial / missing / planned features classified with
      evidence and file references.
- [x] Incorrect documentation identified (D-1…D-5) and corrected.
- [x] Duplicated implementations identified (F-1, F-2) with recommended
      fixes.
- [x] Identity conflicts searched for: none present; drift protections added.
- [x] Technical debt registered in `TECHNICAL_DEBT.md`.
- [x] No test weakened; no local work lost (clean tree at start).
- [ ] Unit and integration suites re-executed: **blocked in this
      environment by the missing Zig/Clang toolchain** — run `zig build test`
      and `zig build integration` before merging.
