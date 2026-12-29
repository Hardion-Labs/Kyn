# Implementation log

One entry per completed increment. Newest first. Each entry records what was
done, what was actually executed, and where it landed — never a claim that was
not run.

---

## 2026-12-17 — Inline assembly: fixtures and documentation (increment 8 — design §10, steps 4–5)

- **Area:** integration fixtures + the documentation set — the last two
  steps of the design's §10 plan, closing the inline-assembly increment
  (steps 1–3 landed as increment 7, PR #122).
- **Fixtures (step 4):**
  - `cases/asm_roundtrip.kyn` (exit 42) — input → template → output
    lvalue round trip with a `+r` read-write output and an `i` immediate
    input referenced as `%1`;
  - `cases/asm_memory.kyn` (exit 99) — a template that writes
    Kyn-visible memory through a pointer under the `"memory"` clobber,
    read back by the program;
  - `cases/asm_cpuid.kyn` (exit 0) — the measured four-output cpuid
    shape executed at run time;
  - negative fixtures per §6 row: `asm_template_range` (`E0543`),
    `asm_output_type` (`E0544`), `asm_bad_constraint` (`E0545`),
    `asm_bad_clobber` (`E0546`), `asm_missing_paren` (`E0201`);
  - two `run.sh` checks: the IR carries `~{memory}` on the call **and**
    the surrounding store and load stay on their own sides of it (the
    compiler-barrier placement of design §4), and `objdump` finds
    `cpuid` in the assembled object (the machine-code check in the style
    of the atomics increment).
- **Bug found by the fixtures:** the constraint-string builder emitted a
  leading comma when a statement had no outputs (`",r,~{memory}"`),
  which LLVM rejects with "failed to parse constraints" — inputs-only
  and clobbers-only statements are now comma-joined from the first entry
  that exists, with a regression assertion in the IR-text test.
- **Documentation (step 5):** `language-reference.md` gains keyword
  `asm`, the §4 statement grammar, and §4.6 (shape, operand rules,
  specified evaluation order, memory, control flow, the unchecked-by-
  decision contract, scope); §7's stale "threads, atomics and inline
  assembly" line corrected to "threads and compiler intrinsics";
  `safety-model.md` records the unchecked posture as a §3 entry;
  `memory-model.md` §5 records the compiler-barrier meaning of
  `"memory"`; `IMPLEMENTATION_STATUS.md` flips the row to
  `[IMPLEMENTED]` (and drops inline asm from the freestanding gap
  list); `roadmap.md` records increments 7–8; `grammar.ebnf` gains
  `asm_statement`; the design document's status flips to
  **implemented**. `diagnostics.md` rows landed with the allocating
  change (increment 7).
- **Gates (local):** `zig fmt --check` ok; `zig build` ok;
  `zig build test` 214/214; `check_docs_links.py` 37 files;
  `check_diagnostic_docs.py` 187 codes; integration
  **434/0 Debug + 434/0 ReleaseSafe** (424 baseline + 3 cases + 5
  negative fixtures + 2 IR/objdump checks). CI is the gate authority
  on the PR.

## 2026-12-17 — Inline assembly: parse, sema, IR and emission (increment 7 — design §10, steps 1–3)

- **Area:** frontend + IR + LLVM backend — the first three steps of the
  design's §10 plan, one change as that plan allows ("steps 1–3 are one
  increment if they stay small").
- **What changed:**
  - `token.zig`: `asm` is a keyword.
  - `ast.zig`: `Stmt.Kind.asm_stmt` — `AsmStmt` (template, outputs,
    inputs, clobbers) and `AsmOperand` (constraint + value + spans).
  - `parser.zig`: the §3 grammar in GNU section order with the
    empty-section rule (a section may be empty only when a later one
    exists); every token mismatch uses the existing `E0201`.
  - `sema.zig`: `Sema.target` (the driver sets it from `--target`) and
    the §6 checks — out-of-range `%N` (`E0543`), operand type and place
    rules (`E0544`: mutable non-bitfield lvalue of integer/pointer/
    boolean type; `m` requires a pointer), vocabulary (`E0545`: outputs
    `r a b c d` with `=`/`&`/`+`, inputs `r a b c d m i`, `i`
    literal-only), clobbers (`E0546`: `memory`/`cc`/`flags`, the GPRs at
    any width minus the stack pointer, `xmm0`–`xmm15`), unsupported
    target (`E0547` — only x86_64 has a table).
  - new `compiler/asm.zig`: vocabulary tables, template scan
    (`%N`/`%%`), constraint-string writers and the LLVM template
    conversion, shared by sema and the emitter so the two cannot
    disagree.
  - `ir.zig`: the `asm_call` instruction — 0/1/N results, raw
    constraints, arguments = inputs in source order then the tied
    read-write outputs' current values.
  - `backend/llvm.zig`: `lowerAsm` (locations → inputs left to right →
    read `+` outputs → call → stores) and emission of the single
    `call ... asm sideeffect` plus one `extractvalue` per result. LLVM
    has no `+` (measured), so a read-write output arrives as `=class`
    plus a tied input naming the output's operand index; register
    classes spell `{ax}`…; clang's implicit clobbers are not emitted.
  - `driver.zig` passes the target to sema; `analyzer.zig` walks the
    operands.
- **Two corrections to the design doc in the same change (AD-4):** a
  template that references no operand is **legal** — the measured
  `cpuid` binds its operand through the constraints alone, so the
  earlier "must reference one" rule was wrong — and the §6 vocabulary
  dropped `g` (LLVM: "unknown asm constraint") and gained the
  `m`/`i` input-only and `i`-literal rules from the follow-up
  measurements. `E0543`–`E0547` documented in `diagnostics.md`
  (182 → 187).
- **Verified end to end (local, clangshim):** `asm("movl $7, %0" :
  "=r"(a))` compiles and runs (exit 7); `asm("addl $1, %0" :
  "+r"(a) :: "cc")` runs 41+1 = exit 42; the cpuid shape emits
  `%t5 = call { i32, i32, i32, i32 } asm sideeffect "cpuid", "={ax},={bx},={cx},={dx},{ax},~{memory}"(i32 0)`
  with four `extractvalue`s and runs.
- **Tests:** parser (every valid section shape; eight malformed shapes
  each with `E0201`), sema (one clean case per shape, one negative per
  §6 row including `E0547` on an aarch64 target), `asm.zig` unit tests
  (vocabulary, scan, conversion, writers), and an IR-text test for the
  0/1/N result shapes, the tie, and the template conversion —
  `zig build test` **214/214**.
- **Gates (local):** `zig fmt --check` ok; `zig build` ok;
  `zig build test` 214/214; `check_docs_links.py` 37 files;
  `check_diagnostic_docs.py` **187 codes**; integration
  **424/0 Debug + 424/0 ReleaseSafe** (clangshim + the wheel's `zig`
  on PATH for the `kyn new --c --zig` cases). CI is the gate authority
  on the PR.

## 2026-12-17 — Inline-assembly design doc (increment 6)

- **Area:** documentation only — the roadmap requires a written design
  *before* any inline-assembly code; this is that document.
- **What changed:** new
  [`docs/development/INLINE_ASSEMBLY_DESIGN.md`](INLINE_ASSEMBLY_DESIGN.md),
  status **proposed**: language surface (`asm` statement, GNU-ordered
  colon sections, positional `%N` operands, no `volatile` marker because
  every statement is `sideeffect`), specified evaluation order, memory
  semantics (`"memory"` is a compiler barrier, not a fence), control-flow
  rules (`asm` does not diverge; the `E0541`/`while (true)` interplay
  spelled out), unchecked-by-decision safety posture (no `unsafe` block —
  design-principles §6), the IR/LLVM mapping, a diagnostics table whose
  codes are allocated only at implementation, an explicit out-of-scope
  list, and a five-step implementation plan (§10) with gates.
- **Measurements it rests on (executed this increment, clang 22.1.8 via
  the `zig cc` shim):** the exact `call ... asm sideeffect` spellings for
  0, 1 and 2 outputs (`void`, scalar, `{ i32, i32 }` struct with
  `extractvalue`); the GNU→LLVM template escaping rules (`%N`→`$N`,
  `%%`→`%`, `$`→`$$`, `\n`→`\0A`, `\t`→`\09`); a hand-written minimal
  `.ll` re-parsed with `zig cc -c` **without** clang's implicit clobbers;
  `objdump` confirmation of `nop`, `mov %edi,%eax` and `cpuid` (`0f a2`)
  in the assembled objects.
- **Also linked from:** `roadmap.md` (bundle item), `IMPLEMENTATION_ORDER.md`,
  `IMPLEMENTATION_STATUS.md` (new `defined-not-implemented` row),
  `AGENTE.md` §13 canonical development set.
- **Gates (local):** `zig fmt --check` ok (no code touched);
  `check_docs_links.py` 37 files ok; `check_diagnostic_docs.py` 182 codes
  unchanged ok; `zig build` / `zig build test` / integration unaffected
  (documentation only) and re-run green before the PR — 424/0 in both
  profiles. All gates ran in CI on PR #120: **Build and test passed,
  2m33s**; merged to `review` as `638fd88`.
- **Promotion:** PR #121 promoted `review` (increments 1–6) to `main` —
  CI pass 3m46s, merged as `0bfc0c2`. `main` and `review` now carry the
  same increment line.

## 2026-12-17 — Function attribute: `noreturn` (increment 5)

- **Area:** function declarations and IR attributes (P1 increment 5 of the
  P0/P1 plan; the first of the audited attributes, per the queue in
  `IMPLEMENTATION_ORDER.md`).
- **What changed (code):**
  - `token.zig` — `noreturn` is a keyword (`kw_noreturn`).
  - `parser.zig` — statement/declaration modifier like `extern` and
    `export`, accepted in either order: `noreturn fn`, `extern noreturn
    fn`, `noreturn extern fn`, `export noreturn fn`, `noreturn export fn`.
    A `noreturn` that is not followed by `fn` is `E0201` (the existing
    generic "expected a specific token" code — no new parse code).
  - `ast.zig` / `symbol.zig` — `FnDecl.is_noreturn` and
    `Symbol.is_noreturn`, set alongside `is_extern`/`is_export` at both
    symbol-creation sites.
  - `sema.zig` — `checkFunction` gives a `noreturn` function the sharper
    contract: a body that `return`s, `raise`s, or may reach its end is
    `E0541` (one code, three message variants, following the `E0527`
    precedent). The end-reachability analysis (`stmtAlwaysReturns`) now
    treats an expression statement that calls a `noreturn` function as
    diverging, so (a) a `noreturn` body may end on such a call and (b) a
    value function ending on one no longer trips `E0414` — the call's
    callee symbol is already filled when the analysis runs. The loop
    divergence rule (AD-14) is untouched.
  - `ir.zig` / `backend/llvm.zig` — `Function.noreturn`, set from
    `fd.is_noreturn` at both `ir.Function` creation sites; the emitters
    print the LLVM `noreturn` attribute on `define` and on `declare`
    (precedent: `declare void @llvm.trap() noreturn nounwind`).
- **Attribute audit (recorded, not implemented here):** linkage
  (`export`/`extern`/`private`), `variadic` and `throws` were already
  implemented; `section`, `callconv`, `inline`, `pure`/`const` and
  `alias`/`weak` remain defined-not-implemented and are now rows in
  `IMPLEMENTATION_STATUS.md` and the §4 queue of
  `PROJECT_ARCHITECTURE_AUDIT.md`. Each needs a language decision before
  syntax.
- **Design note:** `noreturn` is a declaration attribute, not a type —
  recorded as AD-15, consistent with the freestanding increment's
  decision that no `noreturn` type exists.
- **Tests:** parser (all five modifier orders parse; `noreturn var` →
  `E0201`); sema (`expectClean`: a function ending on a `noreturn` call,
  an extern `exit`, a diverging non-void `noreturn`; four `E0541`
  negatives: falls off the end, `return`, `raise`, `return` nested in an
  `if`); `zig build test` IR-text test asserting `@spin() noreturn {` on
  the definition and `declare void @halt() noreturn` on the extern;
  positive case `tests/integration/cases/noreturn.kyn` — `classify`
  ends on `exit(2)` with no `return` after it and `main` ends on
  `exit(...)` (the end-reachability extension exercised as a fixture),
  exits 42 (`noreturn.exit`); `run.sh` IR greps for both the `define`
  and the `declare` attribute.
- **Gates (local, Zig 0.17.0 via the PyPI wheel, `clang` shimmed with
  `zig cc`):** `zig fmt --check build.zig compiler build-system tools`
  ok; `zig build` ok; `zig build test` 201/201; `check_docs_links.py`
  36 files ok; `check_diagnostic_docs.py` 182 codes ok (E0541 added —
  the first new code since the audit baseline); integration **424/0 in
  Debug and 424/0 in ReleaseSafe** (shim toolchain, reported as local;
  CI remains the authority for the gate claim). The integration run
  itself executes both doc checks and the new IR greps. All gates ran in
  CI on PR #119: **Build and test passed, 1m49s**; merged to `review` as
  `3d75ad0`.
- **Not done:** the remaining attributes in the audit table (each needs
  its own decision + increment); intrinsic recognition (queue: increment
  6 is the assembly design doc); no `noreturn` *type* (AD-15); a
  module-qualified callee (`mod.fail()`) is not yet recognised by the
  divergence analysis — only a direct call by name is (conservative:
  such a call still counts as returning, which can only over-report
  `E0414`, never under-report it).

## 2026-12-17 — P1 atomics: exchange, compare-exchange, fetch operations, fences (TD-5)

- **Area:** compiler atomics (P1 increment 4 of the P0/P1 plan).
- **What changed (code):**
  - `types.zig` — `AtomicRmwOp` (shared by the AST and the IR, like
    `MemoryOrder`) and `MemoryOrder.isLoadOrder()`.
  - `ast.zig` / `parser.zig` — four new builtin forms recognized in call
    position, no word reserved: `atomic_exchange(p, v, order)`,
    `atomic_compare_exchange(p, &expected, desired, success, failure)`,
    `atomic_fetch_{add,sub,and,or,xor}(p, v, order)` and
    `atomic_fence(order)`. `E0524` covers the new arities, `E0525` the new
    reserved names, `E0523` reads both compare-exchange orders.
  - `sema.zig` — checks per operation: exchange and the fetch operations
    accept every order (each reads and writes); the compare-exchange failure
    half must be a load ordering and no stronger than its success half
    (`orderStronger`, the C11/LLVM lattice: `acquire` under `release` is
    allowed, `seq_cst` under either one-sided half is not) — `E0527`; a
    fetch needs an integer element and the expected operand a pointer to the
    target's type — `E0526`; const targets — `E0442`. The order checker was
    extended in place, not replaced.
  - `ir.zig` / `backend/llvm.zig` — `atomic_rmw`, `cmpxchg` and `fence`
    instructions; the lowering emits `atomicrmw`, `cmpxchg` (with the
    observed-value write-back clang also emits) and `fence`. A relaxed fence
    emits **no instruction**: C11 defines it as ordering no access, and a
    stronger fence would invent an ordering the source did not ask for. A
    `*volatile T` keeps both properties (`atomicrmw volatile`, `cmpxchg
    volatile`).
- **Semantics recorded (§5.12, now "Atomic operations"):** operations table,
  the order rules for every operation, test-and-set/clear as the
  exchange/store pattern on a one-byte object (C11's `atomic_flag` follows
  the same route), and lock-free statements only where `objdump` measures
  them.
- **Tests:** parser (all builtins parse; `E0523`/`E0524`/`E0525` on the new
  names); sema (`expectClean` for the valid forms plus four negatives: a
  release failure, a failure stronger than its success, a fetch on a pointer
  element, a mismatched expected pointer); `zig build test` IR test asserting
  the orderings as written and exactly one `fence` (seq_cst emitted, relaxed
  not); positive case `tests/integration/cases/atomic_rmw.kyn` (all six
  read-modify-writes, both compare-exchange outcomes, both fences; exit 130);
  `run.sh` IR greps and an `objdump` machine-code check (`xchg` and locked
  fetch instructions on x86_64 — the only place a lock-free statement is
  made).
- **Local toolchain note:** `clang` is absent, but Zig 0.17.0's bundled
  clang runs through a `zig cc` shim, which made two extra local checks
  possible: the emitted `.ll` is parsed by LLVM (`zig cc -c`) and the full
  integration suite runs — **422/0 in Debug and 422/0 in ReleaseSafe**. CI
  remains the authority for the integration gate.
- **Gates (local, Zig 0.17.0):** `zig fmt --check build.zig compiler
  build-system tools` ok; `zig build` ok; `zig build test` 196/196;
  `check_docs_links.py` 36 files ok; `check_diagnostic_docs.py` 181 codes ok
  (no new codes: the existing five cover the new surface); integration
  422/0 Debug and 422/0 ReleaseSafe (shim toolchain, informational).
  Both ran in CI on PR #118: **Build and test passed, 2m25s**. Merged to
  `review` as `a6ea810`.
- **Also this turn:** PR #117 promoted the then-current `review` state
  (increments 1–3) to `main` — CI pass 2m57s, merged as `d01d03c`. The
  GitHub merge API returned 500s for about 25 minutes (all methods,
  including REST); the merge succeeded unchanged once the service
  recovered.
- **Not done:** threads and a concurrency harness (v0.1 has no threads,
  memory-model §5); a distinct `atomic_flag` type (documented as the
  exchange/store pattern instead); 128-bit atomics (rejected by `E0526`, as
  before).

## 2026-12-17 — P1 volatile: aggregate assignment lowered, slice-cast hole closed (TD-4)

- **Area:** compiler volatile lowering (P1 increment 3 of the P0/P1 plan).
- **What changed (code):**
  - `sema.zig` — the `E0498` rejection of aggregate assignment through a
    `*volatile T` is deleted: the form is now lowered, not refused.
    `address_of` keeps the qualifier of a volatile location (`&(*q)[i]` for a
    `q: *volatile [N]T` is a `*volatile T`, so the qualifier cannot be dropped
    on the way to a cast), and `checkCast` reports `E0499` for every slice
    formed from a volatile pointer — the cast forms `q as []T` and
    `&(*q) as []T` were silently accepted before and are now the same refusal
    as the slicing form.
  - `backend/llvm.zig` — `lowerAssign` writes a volatile aggregate with one
    `store volatile` of the complete value: the initializer form materializes
    its value once (stack temp, field-wise, ordinary stores) and the copy form
    reuses the loaded value; in both cases the target is never read back, so
    the value of the assignment is the value stored. The non-volatile path is
    unchanged (field-wise into the destination, then the usual read-back).
- **Semantics recorded (language reference §5.11):** aggregate assignment
  through a volatile pointer is one volatile store of the complete value,
  padding bytes included; member-by-member assignment remains the form for
  landing each write on a specific register. Slice formation from volatile
  memory stays rejected by design — a slice does not carry `volatile`, and
  adding the qualifier to slices would be a type-system feature, not a
  lowering gap.
- **Tests:** positive case `tests/integration/cases/volatile_aggregate_assign.kyn`
  (copy, initializer and value forms; exit 22); `run.sh` IR check asserting a
  `store volatile %struct` with no `load volatile` in the module; `zig build
  test` IR test asserting exactly two volatile stores and zero volatile
  loads; `tests/integration/errors/volatile_slice.kyn` extended to all three
  refused forms (slicing, `q as []T`, `&(*q) as []T`). The former
  `errors/volatile_aggregate_assign` fixture became the positive case — the
  construct it guarded now compiles by design.
- **Diagnostics:** `E0498` retired (removed from sources and
  `docs/diagnostics.md`); `E0499` keeps one meaning, now covering the slicing
  and cast forms. `check_diagnostic_docs.py`: 181 codes.
- **Gates (local, Zig 0.17.0):** `zig fmt --check build.zig compiler
  build-system tools` ok; `zig build` ok; `zig build test` ok;
  `check_docs_links.py` 36 files ok; `check_diagnostic_docs.py` 181 codes
  ok; `kync check` over every fixture: all positive cases ok, all negative
  cases fail with their recorded code. Integration (`run.sh`, needs clang)
  is CI-only and not claimed locally.
  Both ran in CI on PR #116: **Build and test passed, 4m7s** — fmt, build,
  unit tests, integration in Debug and ReleaseSafe, and the doc gates.
  Merged to `review` as `8bf2bea`.
- **Not done:** slices carrying `volatile` (by design, see §5.11); per-field
  granularity for a single aggregate store (use member assignment); any
  change to compound assignment, which was already a volatile
  read-modify-write.

## 2026-12-17 — P0 layout centralization: one frontend layout model (TD-1, TD-2)

- **Area:** compiler layout architecture (P0 increment 1 of the P0/P1 plan).
- **What changed (code):**
  - `sema.zig` — `pathByteOffset` now sums the `Placed` records each level
    of a promoted member's path; the second cursor walk is deleted. This
    also fixes a live bug: over a shared sub-byte bitfield unit (`{u3, u5,
    struct { … }}`) the old walk answered 2 where `placeFields` placed the
    member at 1, so `offsetof` returned a constant that disagreed with the
    emitted type and with clang.
  - `backend/llvm.zig` — `lowerLayoutQuery`/`lowerOffsetQuery` return
    integer constants from `aggregateLayoutGuess` / the checker's offset;
    the LLVM `getelementptr` forms are gone. A layout query for an unsized
    type is the new internal `E0608` (documented), never a guess.
  - `ir.zig` — the `layout_query` and `field_offset` instructions and their
    writer arms are removed; the IR no longer has a layout query to ask.
- **What changed (tests):**
  - `sema.test "a path offset through a shared bitfield unit reads the
    placement records"` — 4 clang-measured shapes (aligned, packed, two
    nesting depths); fails against the old walk.
  - `llvm.test "sizeof, alignof and offsetof lower to frontend constants,
    not LLVM queries"` — asserts `ret i64 8`/`ret i64 4` and **no**
    `getelementptr` anywhere in the module.
  - `cases/layout_offsetof_static_assert.kyn` — static assertions for the
    shared-unit shapes (`BF.y == 1`, `BD.w == 2`); the stale comment
    pointing at a non-existent `.c` twin now names the real differential.
  - New runtime clang differential: `abi/layout_bitfield_offset.{kyn,c,exit}`
    — Kyn and clang each compute a checksum of three `offsetof` values over
    shared-bitfield shapes; exit 0 only when the layouts agree.
- **What changed (docs):** `compiler-architecture.md` gained "The layout
  model"; `constant-expressions.md` §4, `CONSTANT_EVALUATION_ROADMAP`,
  `IMPLEMENTATION_STATUS`, the audit (F-1/F-2 marked corrected), this log
  and `TECHNICAL_DEBT.md` (TD-1/TD-2 closed with root cause, impact,
  dependencies, resolution, validation); `diagnostics.md` + `E0608`;
  `AGENTE.md` and `design-principles.md` no longer call F-1/F-2 open.
- **What was actually executed (local, Zig 0.17.0 from the `ziglang` PyPI
  wheel — no Zig existed in this environment before this increment):**
  - `zig fmt --check build.zig compiler build-system tools` — clean.
  - `zig build` — success.
  - `zig build test` — **all tests pass**, including the two new unit tests
    (the new sema test was observed failing while its expectations were
    wrong, proving it runs).
  - `kync check` on both touched fixtures — ok.
  - `kync emit-llvm` on `abi/layout_bitfield_offset.kyn` — offsets appear
    as `i64 1`, `i64 10`, `i64 2`; zero `getelementptr` in the module.
  - `check_docs_links.py`, `check_diagnostic_docs.py` — pass (182 codes).
- **Not executed here:** `zig build integration` (needs clang, absent in
  this sandbox) and `check_versions.py` (needs built binaries on PATH).
  Both ran in CI on PR #115: **Build and test passed, 2m9s** — fmt, build,
  unit tests, the full integration suite (Debug and ReleaseSafe, including
  the new `abi/layout_bitfield_offset` clang differential) and the
  ReleaseSafe toolchain build. Merged to `review` as `45440ec`.
- **Not changed:** no language surface change; every existing fixture keeps
  its expected values (they were already the frontend's numbers).

---

## 2026-12-17 — master alignment: audit, identity and documentation consolidation

- **Area:** architecture audit, identity, documentation.
- **What happened:** a full project audit against the master alignment
  directive (C 2.0 identity, C/Zig references, Zig compiler, LLVM backend).
  The implementation was inspected directly — all 19 compiler modules, the
  build system, tools, tests, `std/`, runtime, CI and 36 Markdown files —
  not via README prose.
- **What changed (documentation only, no code):**
  - new `docs/development/PROJECT_ARCHITECTURE_AUDIT.md` — findings with
    evidence, affected files and dependency-ordered actions;
  - new `docs/language/README.md` — the official specification index with
    the four status labels (implemented / defined-not-implemented /
    proposed / unsupported), mapping each specification area to its
    canonical document instead of duplicating content;
  - new `docs/language/design-principles.md` — the binding identity
    (C 2.0, non-negotiable principles table, prohibited architectural
    changes, memory/safety/target/stdlib rules);
  - new `docs/development/TECHNICAL_DEBT.md` — TD-1…TD-10 with evidence,
    fixes and priorities;
  - `AGENTE.md` rewritten in English (it was the only Portuguese document
    in an English repository): corrected the stale pipeline diagram (D-1),
    the repository layout that never matched the code (D-2), the
    primitive-type "proposal" note (D-3) and the release sequence that
    stopped at `alpha.3` (D-4); added the binding identity (§1), the
    prohibited-changes section (§3a) and the standard-library/allocations
    rules the directive requires (D-5);
  - `docs/roadmap.md` gained the dependency-ordered priority phases P0–P5
    (architectural integrity → systems capabilities → safety/compile-time
    → stdlib → platforms → self-hosting) above the release history;
  - `README.md` — C 2.0 philosophy statement, links to the identity and
    specification index, audit and technical-debt rows in the docs table;
  - `docs/language-design.md` links to the binding identity;
  - `docs/development/IMPLEMENTATION_STATUS.md` header records this audit.
- **What was actually executed:** `check_docs_links.py` (36 files OK),
  `check_diagnostic_docs.py` (181 codes OK), plus direct source
  verification of every audit claim (`token.zig`, `target.zig`,
  `sema.zig`, `consteval.zig`, `backend/llvm.zig`, fixture directories).
- **Not executed here:** `zig build test`, `zig build integration`,
  `check_versions.py` — this environment has no Zig/Clang toolchain. The
  last recorded runs (2026-12-11: 224/224 unit, 371/0 integration) stand
  unchanged and must be re-run before merge.
- **Key audit findings carried forward as work items:** TD-1 (member-offset
  rule implemented twice in `sema`, P0), TD-2 (`sizeof`/`alignof` dual
  evaluators — sema layout model vs LLVM constant expressions, P0/P1).
  No identity conflicts were found: the implementation contains no
  ownership, borrow-checking, GC or hidden-allocation machinery.

---

## 2026-12-12 — promotion to `main` and the `0.1.0-alpha.6` release

- **Area:** integration and release.
- **What happened:** `review` was promoted to `main` (PR #85, `bf978c8`); the
  packaging defect that would have shipped two of four binaries was fixed
  (PR #86); the version was moved to `0.1.0-alpha.6` (PR #87); and the release
  archive workflow was added so assets are built on a runner (PR #88).
- **Why `alpha.6`:** the tree already declared `0.1.0-alpha.5`, and that tag
  points at `38d1849`, which is not an ancestor of `main` (history was rewritten;
  `main` starts at `9238764`) and whose release has no assets. `alpha.4` would
  have gone backwards; re-tagging `alpha.5` would have moved a tag.
- **Release gate:** 17/17 on `329b9b8` — CI success for that SHA, clean-room
  build, unit, metadata and integration all green.
- **Published:** tag `v0.1.0-alpha.6` (annotated, on `329b9b8`) and a pre-release
  with the Linux tarball, the Windows zip and `SHA256SUMS`, all state `uploaded`
  with GitHub-computed digests, built and self-verified by
  `.github/workflows/release.yml`.
- **Not verifiable from this environment:** downloading the assets (the download
  host is blocked). The upload, the artifact build and its self-verification all
  succeeded; the gap is recorded in §70.1 rather than assumed away.

---

## 2026-12-11 — `kyn`: one command to create, build and run a project

- **Area:** CLI and tooling.
- **Item:** a Kyn-shaped entry point (`kyn build`, `kyn run`, `kyn help`, …)
  replacing instructions that named `zig-out/bin/kync`, `emit-llvm` and
  external tooling.
- **What changed:** new `kyn` executable (`tools/kyn.zig`) plus a project module
  (`tools/project.zig`). `kyn new/build/run/verify/inspect/clean/help` delegate
  to `kyn-build`, `kync` and `kyn-elf`; `kyn.build` is found by searching
  upwards; `check`/`emit-llvm`/`emit-obj` still pass through to `kync`.
- **Files changed:**
  - `tools/kyn.zig`, `tools/project.zig` — new.
  - `build.zig` — `kyn` artifact.
  - `compiler/main.zig`, `compiler/driver.zig`, `build-system/main.zig`,
    `tools/main.zig` — `File.Writer.initStreaming` for stdout/stderr.
  - `tests/integration/run.sh` — `kyn entry point` section, 14 checks.
  - `packaging/make-dist.sh`, `tests/integration/check_versions.py`,
    `tools/release-check.sh` — ship and verify the two new binaries.
  - `docs/tools/kyn.md` (new), `README.md`, `docs/continuity.md` §69, AD-10.
- **Defects found and fixed while running it:**
  - `kyn <unknown>` exited 0.
  - Redirected output was truncated mid-word because `File.Writer.init` is
    positional and collides with a child's writes on a shared file offset;
    fixed with `initStreaming` in every tool and by writing `kyn`'s own lines
    only after a delegate exits. Reproduced first with a minimal program.
  - Five of my own test-expectation slips, corrected by deriving the value
    instead of guessing it: `argc` is 3 for `-- one two`; `kyn-build` prints its
    progress on stdout; `[ -x ]` was checked in the wrong directory; and the
    two temporary-directory tests put their projects in the repository root
    because `TmpDir.sub_path` is relative to `.zig-cache/tmp`, not to the
    current directory. The last one is now `tmp.dir.realPathFileAlloc`, and a
    test run leaves nothing behind.
  - The `kyn inspect` integration check required `Type: EXEC` and failed on CI,
    where the system clang links PIE and the artifact is `DYN`. Linking the same
    object with `-pie` reproduces it; the check now asserts the report's
    structure (artifact named, a type, a machine, a section table), which is what
    the tool owns.
- **Tests executed:**
  - `zig fmt --check build.zig compiler build-system tools` → clean.
  - `zig build test` → **188/188** (was 176: 165 compiler + 23 tool tests).
  - `bash tests/integration/run.sh --no-build` → **310/0** (was 296),
    Debug and ReleaseSafe.
  - `check_diagnostic_docs.py` (163), `check_docs_links.py` (30),
    `check_versions.py --kyn` → pass.
  - Manual: full flow in `/tmp`, every failure path, output redirected to
    files and to pipes, exit-status propagation, argument forwarding.

---

## 2026-12-11 — `kyn-elf`, the first inspection tool

- **Area:** CLI and tooling.
- **Item:** ELF symbol/section inspection (queue item 4).
- **Problem:** the toolchain produced objects and executables that nothing in
  the repository could describe. The only ELF reading was one `od` call for
  `e_machine` in the integration suite.
- **What changed:** new library `tools/elf.zig` (header, sections, symbols,
  totals, 11 unit tests over a real ELF64 fixture) and new executable
  `kyn-elf` (`tools/main.zig`) with `all`/`header`/`sections`/`symbols` views; a
  size summary whose parts add up to the file.
- **Files changed:**
  - `tools/elf.zig`, `tools/main.zig`, `tools/tests.zig` — new.
  - `build.zig` — `kyn-elf` artifact, tool test step, one shared `kyn_cli`
    module.
  - `tests/integration/run.sh` — new `elf inspection` section, 11 checks.
  - `docs/tools/elf.md` — new; `README.md`, `docs/continuity.md` §68,
    `docs/roadmap.md`, status/order records.
- **Defects found and fixed during the cycle (all real, all caught by running
  it):** the size summary did not account for alignment padding and was 11 bytes
  short of the file; the command word was only accepted in `argv[1]`, so
  `kyn-elf -w symbols obj` failed as "one file is expected"; and the integration
  check asserted `.text` at a fixed section index, which passed locally (9
  sections) and failed on CI (8 sections, different order) — section layout
  belongs to the assembler, so rows are now matched by name and the
  header-declared count is asserted instead.
- **Tests executed:**
  - `zig fmt --check build.zig compiler build-system tools` → clean.
    (`tools` was added to the CI formatting step and to `release-check.sh` in
    this cycle; without that, the new directory's formatting was unguarded.)
  - `zig build test` → **176/176** (was 165).
  - `bash tests/integration/run.sh --no-build` → **296/0** (was 285/0), Debug
    and ReleaseSafe.
  - `check_diagnostic_docs.py` (163), `check_docs_links.py` (29),
    `check_versions.py`, `git diff --check` → pass.
  - Manual: real object and real dynamically-linked executable, every command
    and every failure path.
- **Limitations:** ELF64 little-endian only; no program headers, dynamic
  section, relocations or DWARF; `.dynsym` is listed but not decoded.

---

## 2026-12-11 — shared command-line option parser

- **Area:** CLI and tooling.
- **Item:** one declarative argument parser for `kync` and `kyn-build`
  (`IMPLEMENTATION_ORDER.md` item 3).
- **Problem:** two hand-written loops that had drifted, neither tested, both
  reporting failures badly — `kync` printed raw Zig error names, `kyn-build`
  printed the usage text without naming the problem.
- **What changed:** `compiler/cli.zig` (new) with `Spec`/`Arity`/`Trailing`/
  `Failure`/`Parsed`/`parse`/`parseWith`; exported through
  `compiler/modules.zig`; both `parseArgs` rewritten on top of it; usage
  failures now name the offending argument.
- **Files changed:**
  - `compiler/cli.zig` — new, 13 unit tests.
  - `compiler/modules.zig`, `compiler/tests.zig` — register the module.
  - `compiler/main.zig`, `build-system/main.zig` — migrated.
  - `tests/integration/run.sh` — new `command line` section, 9 checks.
  - `README.md`, `docs/build-system.md`, `docs/continuity.md` §67,
    `docs/roadmap.md`, status/order/decision records.
- **Tests executed:**
  - `zig fmt --check build.zig compiler build-system` → clean.
  - `zig build test` → **165/165** (was 152).
  - `bash tests/integration/run.sh --no-build` → **285/0** (was 276/0), Debug
    and ReleaseSafe.
  - `check_diagnostic_docs.py` (163), `check_docs_links.py` (28),
    `check_versions.py`, `git diff --check` → pass.
  - Manual: every usage path of both tools, plus `kync run file -- -hx "" --irr`
    reaching the program and exiting 12.
- **Limitations:** joined `--name=value`, clustered short flags and repeated
  option accumulation are rejected by design; subcommand routing is still done
  by `kync` itself. No cross-platform terminal testing beyond Linux.
- **Git:** commit `7542bf6` on `arena/0376a18d-kyn`, pushed; PR **#79** →
  `review`, CI green (run `48963314977`, 1m54s) → merged as **`b8980ef`**.
  Re-validated in a fresh clone of `review` at `b8980ef`: `zig fmt` clean,
  unit 165/165, integration **285/0** in Debug and ReleaseSafe,
  diagnostic-docs 163 codes, 28 documentation links, versions
  `0.1.0-alpha.5`. Nothing was promoted to `main`; no release was cut.

---

## 2026-12-11 — error-transport identity and `catch` handler typing

- **Area:** Compiler / semantic analysis and backend.
- **Item:** Fix two defects that survived PR #76 (explicit errors), found by
  executing a success-type matrix instead of re-reading the record.
- **Defects:**
  1. The synthesized `Ok(T)`/`Err(E)` outcome transport was interned by `*Type`
     **address**. Pointer, slice and array types are re-allocated per mention of
     their spelling, so two signatures agreeing on `*u8` interned two transports
     (`__kyn_outcome_1`, `__kyn_outcome_2`) and the emitter produced invalid IR.
     The original key's `hash`/`eql` methods were also dead code: the table was a
     `std.AutoHashMap`, which compares with `std.meta.eql` and never calls them,
     and `std.hash.MapHasher` does not exist in this std.
  2. A `catch` handler was checked with exact type equality, rejecting `null` for
     pointer success types (`f() catch e => null`) and unconstrained literals.
- **Fix:** structural interning (`types.structuralHash` + `Type.eql` behind a real
  `OutcomeKeyContext`); handler checked with `isAssignable`.
- **Files changed:**
  - `compiler/types.zig` — `structuralHash` and its recursive helper.
  - `compiler/sema.zig` — `OutcomeKey`/`OutcomeKeyContext`, table type, `checkCatch`.
  - `tests/integration/cases/errors_pointer_success.{kyn,exit}` — new positive.
  - `tests/integration/errors/errors_catch_handler_pointer.{kyn,code}` — new negative.
  - `docs/continuity.md` (§66), `docs/design-errors.md`,
    `docs/language-reference.md`, `docs/grammar.ebnf`, `docs/memory-model.md`,
    `docs/diagnostics.md`, `README.md`.
- **Tests executed:**
  - `zig fmt --check build.zig compiler build-system` → clean.
  - `zig build test` → **152/152**.
  - `bash tests/integration/run.sh --no-build` → **276/0** (Debug).
  - `zig build -Doptimize=ReleaseSafe` + the same suite → **276/0**.
  - `check_diagnostic_docs.py` (163 codes), `check_docs_links.py` (24 files),
    `check_versions.py`, `git diff --check` → all pass.
- **Limitations:** fallible signatures still cannot cross the C ABI (`E0513`);
  no cross-target or hardware validation was performed (none available).
- **Git:** commit `418cace` on `arena/0376a18d-kyn`, pushed; PR **#77** →
  `review`, CI green (run `48703736206`, 4m03s) → merged as **`867a4a2`**.
  Re-validated in a fresh clone of `review` at `867a4a2`: `zig fmt` clean,
  unit 152/152, integration **276/0** in Debug and ReleaseSafe,
  diagnostic-docs 163 codes, 28 documentation links, versions
  `0.1.0-alpha.5`. Nothing was promoted to `main` and no release was cut.

---

## 2026-12-11 — baseline inspection before this cycle

- Read `docs/continuity.md` §1–§65, `docs/roadmap.md`, the README limitation
  table, `grammar.ebnf`, `language-reference.md`, `diagnostics.md` and the
  merge state of the remote branches. `origin/review` was at `165021d`; PR #76
  (explicit errors) was open against it, green and mergeable.
- Rebuilt the toolchain, re-ran `zig build test` (150/150) and the integration
  suite (274/0) on `e6a5787` to confirm the recorded baseline before changing
  anything. Both matched the record.
- Found that `IMPLEMENTATION_STATUS.md`, `IMPLEMENTATION_LOG.md`,
  `IMPLEMENTATION_ORDER.md` and `ARCHITECTURE_DECISIONS.md` did not exist; the
  project used `docs/continuity.md` as its single record. They are added here as
  an index into that record rather than a second source of truth.

---

## 2026-12-11 — item 5: binary size analyzer (per-symbol and per-section attribution)

- **Chosen item:** `IMPLEMENTATION_ORDER.md` → `## Next` item 5, the size
  analyzer on top of `tools/elf.zig`. It was unblocked (the section/symbol model
  already existed), independently testable, and useful to more than one area:
  every later profile, benchmark and firmware-size claim rests on being able to
  say where bytes went.
- **Measurement before design.** `kync emit-obj` inlines non-`export`
  functions: a three-function source produced an object containing only `main`,
  while the same source with `export fn` produced all three. The measured object
  had a 65-byte `.text` and 16 + 19 + 17 = 52 bytes of symbols, i.e. 13 bytes of
  inter-function alignment. That padding is the reason the feature exists, and it
  set the invariant: **attribution must never invent numbers**.
- **Implementation:** `tools/size.zig` (new library), plus `size`, `size-json`
  and `compare` in `kyn-elf`, plus `kyn size [--compare <old>]` delegating the
  way `kyn inspect` already did. `tools/tests.zig` aggregates the new module so
  its tests run under `zig build test`.
- **Two real defects found by running it on a linked executable, not a fixture:**
  1. Every symbol in `.bss` was reported as `OVERLAP`. `.bss` is `NOBITS`: it
     has memory bytes and no file bytes, so judging symbol sizes against
     `file_bytes` is comparing against zero. Overlap is now judged against the
     section's *capacity* — file size for `PROGBITS`, memory size for `NOBITS` —
     and a `NOBITS` section reports no "unattributed" padding by definition.
     The unit fixture gained a `NOBITS` `.bss` section and a symbol in it, and
     a regression test pins the behaviour. Three older assertions that assumed
     no `NOBITS` section existed were updated, not deleted.
  2. `--compare` was accepted by `kyn` and silently dropped, so `kyn size
     --compare <old>` ran a plain `size`. The option parser maps every option to
     a field explicitly; the new one was missing from that list. It is also now
     rejected on every command other than `size`, because an option that is
     silently ignored is how a user comes to believe a build was compared when it
     was not.
- **Smaller corrections while building it:** `{b}` is not a valid format spec in
  this Zig (`{}` prints a bool); `{s}{d}` with the sign pre-rendered drifted from
  its argument list, so each signed delta now goes through one conversion and a
  `signedText` helper with its own buffer; a global scratch allocator was
  replaced by an explicit parameter; printing helpers named their parameter
  `report`, shadowing the existing `report()` function.
- **Gates (all run, none assumed):**
  - `zig fmt --check build.zig compiler build-system tools tests` → clean.
  - `zig build test` → **199/199** (165 compiler + 34 tool tests; 11 new).
  - `bash tests/integration/run.sh --no-build` → **321/0** (310 before; 11 new).
  - `zig test tools/size.zig` standalone → 22 passed (module + elf tests).
  - Attribution checked against a real linked project built by `kyn build`:
    `.text` 257 bytes / 52 symbol bytes / 205 padding, `.bss` 1 byte placed in
    `uninitialized`, no `OVERLAP`.
- **Limitations:** symbol-table based only, so a stripped binary reports sections
  with no names; `compare` takes two paths and has no baseline file, history or
  growth threshold; no cross-target or hardware validation was performed.

---

## 2026-12-11 — item 6: benchmark harness (repeated timed runs, stable report)

- **Chosen item:** `IMPLEMENTATION_ORDER.md` → `## Next` item 6. It was
  unblocked, independently testable, and the natural successor to the size
  analyzer: the last cycle answered "what is the binary made of", this one
  answers "what does it cost to run".
- **Implementation:** `tools/bench.zig` (statistics, unit scaling, report) and
  `kyn bench [--runs <n>] [-- <program args>]` in `tools/kyn.zig`. The module
  takes samples rather than reading a clock, which is what makes the statistics
  testable exactly instead of approximately. `tools/tests.zig` aggregates it.
- **Design decisions, each with a reason:**
  - **Distribution, not one number.** `min` is the cost of the work when nothing
    interfered; `median` does not move when one run is preempted, which is why it
    is printed next to `mean`, which does; `spread` as a percentage of the median
    says how much the machine interfered.
  - **CPU time next to wall time.** `request_resource_usage_statistics` fills
    `rusage` from `wait4`, so the child's own user + system time is measured.
    Wall time includes time the process was not scheduled; CPU time does not.
    Where the platform does not report it the line says `unavailable`, never `0`.
  - **The build is not timed.** Including compilation would answer a different,
    much noisier question and bury the program's cost in the linker's.
  - **A failing run is not a measurement.** A program exiting non-zero stops the
    bench: timing it would report the cost of dying.
- **Defect found by testing the flag rather than the report:** `--runs` was
  parsed and silently dropped, so `kyn bench --runs 3` ran 10 runs. Identical in
  kind to the `--compare` defect of the previous cycle — the option-to-field map
  is written by hand and the new field was missing from it. Fixed, and the flag is
  now refused on every command except `bench`. The integration suite pins the
  behaviour by asserting the *run count*, not merely that a report appeared,
  because a shape-only assertion would have passed with the bug present.
- **Two defects in my own tests, both caught by running them:**
  1. `summarize` sorted the wall-time array *before* filling it, so it sorted
     uninitialized memory and then overwrote it. A panic on integer overflow in a
     test exposed it; the "maximum" had been whatever garbage was in the
     allocation.
  2. A report assertion expected the median column to hold the mean's value for
     two samples. The code was right and the expectation was wrong — which is the
     exact confusion between median and mean the report exists to prevent.
- **Environment note:** this sandbox has no clang. `zig cc` in the installed
  toolchain *is* clang 22.1.8, so the shim at `/tmp/clang/clang` now execs it;
  the `-target` flag the Kyn driver passes is then accepted normally. Recorded
  because gcc cannot substitute: the driver emits clang-only flags and consumes
  LLVM IR text.
- **Gates (all run, none assumed):**
  - `zig fmt --check build.zig compiler build-system tools tests` → clean.
  - `zig build test` → **211/211** (165 compiler + 46 tool tests; 12 new).
  - `zig test tools/bench.zig` standalone → 12 passed.
  - `bash tests/integration/run.sh --no-build` → **327/0** (321 before; 6 new),
    in Debug and in ReleaseSafe.
  - A real project built with `kyn build` then measured: wall 1.05/1.08/1.12/1.26
    ms and CPU 0.88/0.92 ms over 10 runs, spread 18% of the median.
  - `check_docs_links.py` (30 files) and `check_diagnostic_docs.py` (163 codes).
- **Limitations:** no in-process profiling, no history between builds, and the
  program's stdout is discarded for the run.

---

## 2026-12-11 — item 7 closed: scaffolding C and Zig sources in `kyn new`

- **Why this item:** the queue's `## Next` held only (7) the project generator and
  (8) freestanding `std`. Item 7 was recorded as done in §69, but the same entry
  said "scaffolding C and Zig sources is still not implemented", and
  `IMPLEMENTATION_STATUS.md` still listed `Project generator [MISSING]` — a stale
  row. Item 8 is genuinely blocked: `std/` is a README and the language has no
  module or import system, so "minimal freestanding primitives" has nothing to
  attach to. The uncompeted half of item 7 was therefore the only unblocked
  work, and it closed the contradiction rather than opening a new feature.
- **Scope:** `kyn-build` already accepts `c_sources` and `zig_sources`
  (`examples/hybrid`, and the `kyn+c+zig` integration fixture). The generator
  simply had no way to ask for them. The work is a `Language` enum on
  `tools/project.zig`, a `NewOptions.languages` field, and `--c`, `--zig`,
  `--lang c,zig` in `tools/kyn.zig`.
- **The property tested is that the generated project builds and runs as
  written.** The integration suite drives `kyn new hybrid --c --zig`, builds it,
  runs the artifact and asserts it **exits 25** — `c_add(2, 3) + zig_mul(4, 5)`.
  The exit status is the assertion because it proves the declarations, the
  exports, the link and the call all agree; a check that the files merely exist
  would pass with a template that never compiled.
- **Design rules that fell out of that:**
  - A `c_sources`/`zig_sources` line appears only when its source is written,
    and an `extern` declaration only when its helper exists. Each on its own
    produces a project that fails to build.
  - Conventions follow `examples/hybrid`: plain C definition in `src/math.c`,
    `export fn` in `zig/math.zig` (without it the symbol is internal and the
    link fails), both declared `extern` from `src/main.kyn`.
  - The plain `kyn new` output stays byte-for-byte unchanged — asserted, not
    assumed.
  - A repeated language collapses (`--c --lang c` is one `src/math.c`); an
    unknown language is a usage error with exit 2.
  - `zig/` is created before its file is written; `src/` already exists, `zig/`
    has no sibling.
- **Mistakes of mine while writing the tests:** the `create` unit test rebuilt
  the Zig path as `root/zig/math.zig` instead of `root/demo/zig/math.zig`,
  because `create` places the project in `root/<name>`. Fixed by taking the path
  from `outcome.written` rather than recomputing it — the same lesson as "derive
  generated values" in earlier cycles.
- **Gates (all run, none assumed):**
  - `zig fmt --check build.zig compiler build-system tools tests` → clean.
  - `zig build test` → **215/215** (165 compiler + 50 tool tests; 4 new).
  - `zig test tools/project.zig` standalone → 15 passed.
  - `bash tests/integration/run.sh --no-build` → **332/0** (327 before; 5 new),
    Debug and ReleaseSafe.
  - Built and ran all three shapes by hand: `--c` → exit 5, `--zig` → exit 20,
    `--c --zig` → exit 25.
  - `check_docs_links.py` (30 files), `check_diagnostic_docs.py` (163 codes).
- **Limitations:** no `include/` scaffold, no library targets, no second Kyn
  source. Item 8 remains blocked on a module system.

---

## 2026-12-11 — item 2: C representation of a fallible signature

- **Area:** compiler (sema + LLVM backend), C interop, docs.
- **Item:** `design-errors.md` §8 — the one part of the errors design left out.
  `extern`/`export fn ... throws E` was rejected with `E0513` because the outcome
  transport had no measured C representation.
- **Measured first, before any compiler code.** Clang 22.1.8 (`zig cc`) for
  `x86_64-linux-gnu`, probes outside the repo. The synthesized transport
  `{ u8 tag; union { Ok: T; Err: E } }` classifies exactly as the existing
  eightbyte rules say:
  `T = i32` → `i64` (8 bytes); `T = void` → `i16` (2 bytes); `T = i64` / `f64` /
  pointer → 16 bytes in `{ i8, i64 }` (Clang spells the pointer row `{ i8, ptr }`;
  same INTEGER pair, round trip verified); `T = { i64, i64 }` → 24 bytes, `sret`.
  Conclusion: no new classification — feed the outcome type to the classifier
  that already exists. The pointer/`ptr` spelling difference is a pre-existing
  IR-fidelity detail recorded, not fixed.
- **What changed:**
  - `docs/design-errors.md` — new §9 (the rule, the table, the limits);
    §2/§5/§8 updated.
  - `compiler/sema.zig` — `E0513` narrowed to the root entry point `main`;
    `E0473` classifies `outcome_ty` when the signature is fallible; a boundary
    function with an aggregate signature can no longer be used as a function
    value (`E0473`, guarded by a new `in_callee_position` flag so direct calls
    are unaffected).
  - `compiler/backend/llvm.zig` — `boundaryReturnClass`, `emitAggregateReturn`,
    `emitOutcomeExit`; `createFunction`, the hidden `sret` parameter and every
    boundary exit now agree on the outcome type. Fixed a pre-existing defect
    where `try` from a different outcome type emitted a `ret` of the wrong
    struct type (invalid IR).
  - `docs/abi.md` §9/§12, `docs/diagnostics.md`, `docs/language-reference.md`,
    `docs/roadmap.md`, `docs/continuity.md` §74.
  - Tests: 3 new sema unit tests; 2 new C↔Kyn interop fixtures
    (`errors_cabi_fallible`, `errors_cabi_fallible_shapes`) run in both
    directions; 1 negative fixture (`errors_boundary_fn_value`); the interop
    runner now also builds the two fallible fixtures at `--profile debug` and
    `--profile safe`. `errors_throws_extern.*` removed (it asserted the lifted
    restriction); `errors_main_throws.*` stays and still expects `E0513`.
- **Found along the way, not hidden:**
  - A baseline crash (exit 139) for a function pointer to a boundary function
    with an aggregate return, and a silent wrong result with `throws`. Closed by
    the `E0473` rejection above.
  - `cabi_enum_e8_f64` returns 3 instead of 50 when the Kyn side is built with
    `--profile debug`. Reproduced on the baseline commit `a56f4d0`, which the
    runner never built with a profile. Pre-existing Debug-only bug, out of scope;
    the default unprofiled interop run still passes it.
- **Gates (all run):** `zig fmt --check` clean; `zig build test` **218/218**;
  integration **338/0** Debug and **338/0** ReleaseSafe; docs links 30 files;
  163 diagnostic codes.
- **Not done:** merged-eightbyte pointer spelling; function pointers to
  aggregate boundary functions; no release, `main` untouched.

---

## 2026-12-11 — target matrix, and fixed-width C enum fixtures

- **Area:** compiler targets, C interop fixtures.
- **Item:** the target matrix (the prerequisite recorded for freestanding `std`
  in `IMPLEMENTATION_ORDER.md`), plus the C-side enum backing-width correction.
- **What changed:**
  - `compiler/target.zig` — `Support` (`supported`, `pointer_width`,
    `endianness`, `wasm`), `MatrixEntry`, the 24-entry `matrix` and
    `matrixLookup`; 3 new unit tests.
  - `compiler/main.zig` — `--target` is resolved against the matrix: an entry
    outside it or not `.supported` is exit 2 with the reason; usage text
    updated.
  - `tests/integration/run.sh` — four matrix checks (ILP32, big-endian, outside
    the matrix, `riscv64-freestanding` `e_machine` 0xf3) and the three enum
    fixtures added to the Debug+safe loop.
  - `tests/integration/abi/cabi_enum_e8_f64.c`, `cabi_enum_e64_f64.c`,
    `cabi_enum_e8_f32f32.c` — the C enum declares the same fixed backing width
    as the Kyn `enum Color8: u8` / `enum WideType: u64` (`: uint8_t`,
    `: uint64_t`). Without it C makes the enum an `int` and the two sides
    disagree; `-O2` masked it, `--profile debug` did not.
- **Measured before implementing:** Clang predefined macros for 16 triples gave
  `__SIZEOF_POINTER__` 8/little-endian on the supported set, 4 on the ILP32 set
  and big-endian on the big-endian set; layout `_Static_assert`s
  (`_Alignof(unsigned __int128) == 16`, `sizeof(struct { u8; u128; }) == 32`)
  hold on every supported entry; `s390x-linux-gnu` `struct B { unsigned a:3;
  unsigned b:5; }` writes the bytes in the opposite order from x86_64. The
  baseline accepted `arm-linux-gnueabi` and emitted `usize`/pointer/slice as
  8 bytes with no diagnostic.
- **Gates:** `zig fmt --check` clean; `zig build test` **221/221**; integration
  **348/0** in Debug and **348/0** in ReleaseSafe; 30 documentation links; 163
  diagnostic codes.
- **Not done:** no linking story and no emulator, so a cross object is inspected
  by header, not executed; no per-target C ABI classifier (`E0473` unchanged).

## 2026-12-11 — item 8 first slice: `std/core` for freestanding targets

- **Item:** the first slice of minimal freestanding `std` (item 8). Chosen as
  the smallest slice that is unblocked by the target matrix, independently
  testable, and useful to more than one area: pure byte and integer helpers.
- **What changed:**
  - `std/core/math.kyn` — `min_usize`, `max_usize`, `is_power_of_two`, and
    `align_up`, which returns `false` for a bad alignment or an overflowing
    result rather than trapping.
  - `std/core/mem.kyn` — `copy` (returns the count copied, never fails), `fill`,
    and `equal`. Imports `math.kyn`.
  - `tests/integration/cases/std_core.kyn` — 17 assertions covering the copy
    length rule, the untouched tail, equality, fill, the power-of-two checks,
    and the overflow boundary of `align_up`. Run in Debug and ReleaseSafe.
    A mutation (`min_usize` returning its second argument) makes it fail.
  - `tests/integration/freestanding/core_exports.kyn` — exports four entry
    points with `*[16]u8` arguments. `run.sh` compiles it for x86_64, aarch64
    and riscv64 freestanding, checks the four symbols are exported, and checks
    that no undefined global appears beyond `memset`/`memcpy`/`memmove`/`memcmp`.
  - `compiler/backend/llvm.zig` — a cast of an unfolded `comptime_int` or
    `comptime_float` operand now lowers the operand as the `i64` or `f64` it
    already is (`castSourceType`). Before, `0 as usize` reached `castKind` with
    a comptime source and failed with an internal `E0605`, which the documented
    numeric-cast rules say must work. Regression case:
    `tests/integration/cases/cast_literal.kyn`.
- **Measured before implementing:** `kync emit-obj --target
  x86_64-freestanding` on an exported slice function emits no undefined
  symbol. Slices cannot cross `export` (`E0473`), and a raw pointer cannot be
  sliced (`E0455`), so the exports take `*[16]u8`. On riscv64, `fill`'s loop
  produces an undefined `memset`; that is what the contract in AD-13 accounts for.
- **Gates:** `zig fmt --check` clean; `zig build test` **221/221**; integration
  **355/0** in Debug and **355/0** in ReleaseSafe; 30 documentation links; 163
  diagnostic codes; versions consistent at 0.1.0-alpha.6.
- **Not done:** no allocator interface; no byte/string formatting; no OS
  abstraction; no startup or linking story; freestanding objects are inspected
  by symbol table, not executed on hardware or an emulator.

## 2026-12-11 — item 8 second slice: `std/core/bytes`

- **Item:** the second slice of minimal freestanding `std`: byte-search helpers
  that need no allocator, for parsing.
- **What changed:**
  - `std/core/bytes.kyn` — `starts_with`, `ends_with`, `find_byte`. Pure. An
    index is written through `*out` only on a hit.
  - `tests/integration/cases/std_bytes.kyn` — 13 checked behaviours (empty
    needle, longer needle, miss leaves `*out` unchanged). A mutation that makes
    `starts_with` return `true` makes it fail.
  - `tests/integration/freestanding/core_exports.kyn` — exports
    `kyn_core_find_byte16`; `run.sh` now checks five exports per freestanding
    target. riscv64 still shows only the accepted `memset`.
- **Measured:** string literals are `*const u8`, not slices (`E0462` when bound
  to `[]const u8`), so the test builds its slices from byte arrays.
- **Gates:** `zig fmt --check` clean; `zig build test` **221/221**; integration
  **357/0** in Debug and **357/0** in ReleaseSafe; 30 documentation links; 163
  diagnostic codes.
- **Not done:** formatting, startup contract, allocator interfaces, OS
  abstraction; nothing runs on hardware or an emulator.

## 2026-12-11 — item 8 third slice: `std/core/fmt`

- **Item:** the third slice of minimal freestanding `std`: decimal formatting
  with no hidden allocation. The caller owns the buffer.
- **What changed:**
  - `std/core/fmt.kyn` — `decimal_digits` and `format_u64`. `format_u64` writes
    nothing, not even `*written`, when the buffer is too short.
  - `tests/integration/cases/std_fmt.kyn` — 11 checks: zero, the digit-count
    boundaries (10, 100), the largest `u64`, a too-short buffer that leaves
    the buffer and `*written` untouched, and an exact fit. A mutation of one
    digit (`48` → `49`) makes it fail.
  - `tests/integration/freestanding/core_exports.kyn` exports
    `kyn_core_format_u64`; `run.sh` checks six exports per freestanding
    target. riscv64 still shows only the accepted `memset`.
- **Measured:** an inline array literal cannot be sliced (`E0466`), and its
  elements cannot be inferred against a `u8` parameter (`E0460`). The test
  binds each expected array to a typed `var` first.
- **Gates:** `zig fmt --check` clean; `zig build test` **221/221**; integration
  **358/0** in Debug and **358/0** in ReleaseSafe; 30 documentation links; 163
  diagnostic codes.
- **Not done:** formatting beyond decimal `u64` (no signed, hex or padding);
  startup contract; allocator interfaces; OS abstraction; nothing runs on
  hardware or an emulator.

## 2026-12-11 — freestanding x86_64 executables (partial)

- **Item:** the bare-metal request, ordered as its section 16. This increment
  covers steps 2 to 5 only: the target, entry points, linker control and ELF
  checks. Inline assembly, intrinsics, volatile and atomic access, interrupt
  conventions, `kyn-build` support and the QEMU kernel are not in it.
- **Audit (measured, not from docs):**
  - `x86_64-unknown-none` was rejected as an unknown target: Zig 0.17.1 does not
    parse `unknown-none`, only `freestanding`. Rewritten to `x86_64-freestanding`.
  - `kync build` on a freestanding target linked through the hosted driver and
    pulled `start-2.33.S` from glibc: a duplicate `_start`.
  - `for (;;)` and `while (true)` with no `break` gave `E0414`, so a kernel's
    entry could not be written as a non-returning function.
  - A Kyn `_start` with `kyn_exit` (a C helper) linked with `-nostdlib` ran and
    exited 42. This confirmed the ABI and linkage path before any new code.
  - No QEMU in the environment; `inline asm`, `volatile`, atomics, `noreturn`
    and interrupt attributes do not exist in the language.
- **What changed:**
  - `compiler/target.zig` — `<arch>-unknown-none` rewritten to
    `<arch>-freestanding`; one unit test.
  - `compiler/sema.zig` — `while (true)` and `for (;;)` with no leaving `break`
    are non-returning (`isAlwaysTrue`, `loopMayBreak`).
  - `compiler/main.zig` — `--entry` and `--link-script` (build and run only);
    freestanding executables get `-nostdlib -static -Wl,-e,<entry>`; the entry
    must be defined (`definesFunction`); `isSymbolName`; two unit tests.
  - `compiler/tests.zig` — now imports `main.zig`, so its unit tests run (they
    did not before).
  - `tests/integration/freestanding/` — `start_trap.kyn`, `start_spin.kyn`,
    `boot_named.kyn`, `missing_entry.kyn`, `layout.ld`.
  - `tests/integration/cases/diverge_loop.kyn` (exit 8);
    `tests/integration/errors/loop_break_missing_return.kyn` (E0414).
  - `tests/integration/run.sh` — 14 checks in a new "freestanding executables"
    block.
- **Gates:** `zig build test` **174 + 50 = 224**; `run.sh` **371/0** Debug and
  **371/0** ReleaseSafe; `zig fmt --check` clean; 30 documentation links; 163
  diagnostic codes; versions consistent at 0.1.0-alpha.6.
- **Not done:** repeated link inputs, linker choice, PIC/PIE and code-model
  control, freestanding CPU features, inline assembly, intrinsics, volatile and
  atomic access, interrupt and naked conventions, runtime panic and allocator
  hooks, `kyn-build` support, a QEMU run and a bootloader.
- **Observed, not fixed:** on this environment's `clang` (a Zig-based shim), a
  `build` (compile and link in one step) of a freestanding program sometimes
  prints `warning: overriding the module target triple`. The object path does
  not. The output is correct; the warning is the shim's.

## Volatile pointers, slice 1 (`*volatile T`)

- **Scope:** `volatile` is a reserved keyword and a pointer qualifier. Reads
  and writes through `*p`, including compound assignment, lower to LLVM
  `load volatile` and `store volatile`. A volatile assignment does not read the
  location back.
- **Not in this slice:** member and index access through a volatile pointer,
  aggregate assignment through one, atomics, ordering. Documented in
  `docs/language-reference.md` §5.11 and marked `[PARTIAL]` in
  `IMPLEMENTATION_STATUS.md`.
- **Decision:** the qualifier is part of the pointer type and follows the same
  rules as `const`: no implicit conversion either way, explicit casts may add or
  drop it.
- **Gates:** `zig fmt --check` clean; `zig build test` passes, including the new
  `types.zig` test; `zig build integration` 375 passed, 0 failed (Debug).
- **Reserved word:** no test, example or std source used `volatile` as an
  identifier (checked before reserving it).

## Volatile access through members, elements and bitfields

- **Gap closed:** `p->f`, `(*p).f`, `(*a)[i]` and bitfield members of a volatile
  location were ordinary accesses, which made `*volatile` silently unsafe for
  registers laid out as structs. They now lower to `load volatile`/`store volatile`,
  including the bitfield unit read and write.
- **Mechanism:** one predicate, `isVolatileAccess`, decides volatility for every
  read and write path; it follows field and element chains down to the pointer.
- **Still open, documented:** aggregate assignment through a volatile pointer and
  slices of volatile arrays (language reference §5.11, status PARTIAL).
- **Found while testing:** indexing a pointer to an array directly (`q[1]` with
  `q: *[4]u32`) is a type error without `volatile` too. It is not a volatile bug;
  `(*q)[1]` is the working form. Not changed in this cycle.
- **Gates:** fmt clean; `zig build test` passes; integration 377/0 Debug and
  377/0 ReleaseSafe (`volatile_members` case, exit 21, and an IR check in `run.sh`).

## Volatile: reject the two forms that cannot be lowered yet

- **Decision:** aggregate assignment through a volatile pointer (`E0498`) and
  slicing a volatile array (`E0499`) are compile errors instead of ordinary
  accesses. The alternative, lowering both, needs element-wise volatile stores and
  a qualified slice type; that is a larger change, recorded as the next step.
- **Mechanism:** `isVolatileLocation` in `sema.zig` applies the same rule as the
  backend's `isVolatileAccess`, so the checker and the lowering cannot disagree.
- **Gates:** fmt clean; `zig build test` passes; integration 379/0 in Debug and
  379/0 in ReleaseSafe (`volatile_aggregate_assign` E0498 and `volatile_slice` E0499
  added to `errors/`); docs checks pass (166 codes).

## Atomic loads and stores with memory orders (first atomics slice)

- **Surface:** `atomic_load(p, order)` and `atomic_store(p, v, order)`, builtins
  recognized in the parser like `va_arg()`, so no word is reserved. The order is
  a bare name read by the parser; an unknown name is `E0523`.
- **Decision:** orders use C11 names (`relaxed`, `acquire`, `release`, `acq_rel`,
  `seq_cst`). The brief's CamelCase spellings are not accepted: one spelling per
  concept.
- **Decision:** the operand is limited to integers of at most 64 bits and
  pointers. 128-bit and aggregate atomics are rejected (`E0526`) rather than
  lowered to a library call.
- **Decision:** a load cannot be release and a store cannot be acquire (`E0527`),
  as in C11.
- **Mechanism:** `ordering` on the IR `load` and `store`, null for a plain access,
  shares the `MemoryOrder` type in `types.zig` so the AST and IR do not depend on
  each other.
- **Found while testing:** an atomic store to a local that never escapes is
  removed by the optimizer. That is correct for a local, but it means a test must
  use an observable location, a global, to see the instruction.
- **Gates:** fmt clean; `zig build test` passes, including parser tests for E0523
  and E0524/E0525 and a `types.zig` test for the order names; integration 392/0
  in Debug and ReleaseSafe (ten `atomic_*` error cases, two positive cases, IR
  checks, and the x86_64 `xchg` check); docs checks pass (171 codes). A mutation of
  an expected code in a parser test was caught and restored.

## sizeof and alignof from the target layout (Fase 1, first slice)

- **Surface:** `sizeof(T)` and `alignof(T)` take a type in parentheses, not an
  expression: `sizeof(P)`, `sizeof(*u8)`, `sizeof([4]u16)`. The result is `usize`.
  The names are builtins recognised after an identifier followed by a type, so no
  word is reserved; a variable or function named `sizeof` followed by `(` is
  parsed as this builtin.
- **Decision:** the layout is the one LLVM computes for the target (user choice
  in this cycle). `sizeof(T)` is `ptrtoint (getelementptr T, ptr null, 1)` and
  `alignof(T)` is the offset of `T` after one byte in `{ i8, T }`. No layout rule
  is reimplemented in Kyn.
- **Diagnostic:** `E0528` for `void`, slices, or a missing type.
- **Mechanism:** AST `layout_query`, sema `checkLayoutQuery`, IR `layout_query`,
  emitted as a `add i64 <constant expr>, 0` so it stays an ordinary register.
- **Checked against Clang:** the same five shapes (`struct {u8; u32}`, `struct
  {u8; u8; u64}`, `unsigned short[4]`, `unsigned long long`, `_Bool`) give
  `8 4 16 8 8 8 1 2` in C and in Kyn on x86_64.
- **Not done:** `offsetof`, `_Static_assert` (needs compile-time evaluation of
  these constants, so it is the next slice), `noreturn`, `sizeof` of an
  expression, and 32-bit targets (`usize` is 64 bits in the type table).
- **Gates:** fmt clean; `zig build test` ok; integration 395/0 in Debug (three new
  cases: `layout_sizeof_alignof` exit 0, `layout_sizeof_void` and
  `layout_alignof_slice` E0528); docs check covers 172 codes. ReleaseSafe not run
  in this cycle.


## Constant evaluation, `offsetof` and `_Static_assert` (Fase 1, second slice)

- **Audit (review at 5aa0413):** there were two constant evaluators with different
  overflow rules (`Sema.evalConstInt` wraps, `analyzer.constInt` returns null).
  The layout walk (`placeFields`) already produced the member offsets that
  `offsetof` needs. `sizeof`/`alignof` were LLVM constants, which a compile-time
  check cannot read. Details: `docs/development/CONSTANT_EVALUATION_ROADMAP.md` §1.
- **Decision:** the offsets for compile-time checks come from the layout walk, which
  is the one that produces the emitted LLVM type; the run-time value is an LLVM
  constant over the member's slot. The two are compared by tests. Decision
  recorded because the brief asked for LLVM as the only source: a compile-time
  check cannot ask LLVM, so one source is the walk and the other is LLVM.
- **Mechanism:** `compiler/consteval.zig` (typed `Value`, `Outcome`, `Failure`;
  no allocation, no LLVM). `Placed.byte_offset` records the offset; `offset_query`
  in the AST, `field_offset` in the IR; `static_assert` declaration.
- **Found and fixed:** `castIntegerValue` emitted `trunc i64 to i64` when a
  `comptime_int` (lowered as i64) met a `usize`, so `t != 5 + 12` failed to
  compile on `review`. A same-width conversion is now no conversion.
  Regression: `cases/comptime_width_same`.
- **Found and fixed while testing:** a shift of an untyped literal was rejected as
  out of range; untyped integers are evaluated in 128 bits.
- **Diagnostics:** `E0531`–`E0538` (documented; `check_diagnostic_docs.py`: 180 codes).
- **Clang comparison:** the offsets of seven shapes (padding, packed, `align(16)`,
  nested, union, end member) match `clang -target x86_64-linux-gnu`.
- **Gates:** fmt clean; `zig build test` ok; integration 408/0 in Debug and 408/0 in
  ReleaseSafe (13 new: 1 static-assert/offsetof case, 1 width case, 11 negative).
- **Not done:** identifiers in constant expressions, block-level `_Static_assert`,
  folding the two older evaluators, `sizeof` of an expression, `usize` from the
  target (fixed at 64 bits), validation on any target but x86_64 Linux.

## Constant evaluation: one evaluator, `const` globals, promoted `offsetof` (Fase 1, third slice)

- **Audit:** `compiler/`, `docs/`, `tests/integration/` and the commits after PR #111
  were read. Code and tests were the source; the docs had said that identifiers and
  the two evaluators were still separate, which was true then and is now updated.
- **One evaluator:** `Sema.evalConstInt` is removed. `analyzer.constInt`,
  `literalIntValue` and the checker all call `consteval`. The analyzer and the
  checker pass the same layout function, so `sizeof`/`alignof` answer the same in
  both. Before this, the analyzer missed `10 / (sizeof(u32) - 4)` (E0503 now).
- **Failures keep their cause:** an operand's failure is passed up. `10 / (3 - 3) == 0`
  is `E0503` at the division, not "not constant".
- **`const` globals:** a `const` with a constant initializer of its declared type is
  resolved on first reference, its value cached on the symbol, and every use is that
  value. Order of declarations does not matter. A cycle is `E0540`, reported once at
  the declaration with the chain (`A -> B -> A`). A constant that depends on a failed
  one is not reported again. `isConstInitializer` now accepts an identifier that
  names a constant; `Symbol.const_state` and `const_value` carry the state.
- **Promoted `offsetof`:** the name is resolved by `resolveFieldPath`, the rule `s.y`
  already uses. The offset is the sum along the path (`pathByteOffset`), emitted as a
  constant. Checked against clang on x86_64 Linux: `S1.y=4 S1.z=8`, `S2.y=4 S2.z=8`,
  `S3.b=8 S3.c=16 size=24`.
- **Found and fixed while testing:** (1) the evaluator type-checked match patterns
  (`Shape.Circle(r)`), reporting `r` as unknown: patterns are not expressions, so the
  evaluator no longer checks on its own; enum values and array lengths check
  explicitly. (2) A `u128` literal above `i128::MAX` was reported as overflow in
  `const X: u128 = ...`; it is now held as its bit pattern and not folded, which keeps
  the old run-time storage (`cabi_exported_wide_global`).
- **Not done:** `usize` from the target (no 32-bit target can be validated here;
  `target.zig` refuses ILP32). `sizeof(expr)` (by decision). `_Static_assert` in a
  block. Validation on any target other than x86_64 Linux.
- **Diagnostics:** `E0540` added to `docs/diagnostics.md`; `check_diagnostic_docs.py`
  covers 181 codes.
- **Tests added:** `errors/const_cycle_direct|typed|self`, `errors/const_overflow_global`,
  `errors/const_dep_div_zero`, `errors/const_dep_not_constant`,
  `cases/const_chain_cross` (exit 14), `cases/const_cross_module` (exit 44, with
  `modules/const_base.kyn`), `cases/offsetof_promoted` (exit 28). Unit: the three
  `consteval` tests now run, through `compiler/tests.zig`.
- **Gates:** `zig fmt --check compiler tools` ok; `zig build test` 183/183 unit tests;
  `zig build integration` 417/0 in Debug; `zig build integration -Doptimize=ReleaseSafe`
  417/0 on the rerun. One ReleaseSafe run before that showed 416/1 on
  `elf header and sections`, an ELF inspection check that does not touch constants. It
  did not reproduce: the rerun passed, and 40 consecutive runs of the same command
  sequence passed. Its cause is not known; it is recorded as an intermittent failure,
  not as a fix.
- **Toolchain note:** Zig 0.17.1 at `/tmp/zigenv/lib/python3.11/site-packages/ziglang/zig`
  (the `/tmp/zigenv/bin` directory has no compiler).

## 2026-12-28 — Repeatable link inputs and linker selection (Phase 1, item 1)

- **Parser:** `compiler/cli.zig` now has opt-in `Spec.repeatable` support.
  Ordinary value options keep the last value; repeatable specs collect every
  value in argv order through `Parsed.valuesFor`. A repeatable flag is refused
  as an invalid caller table. Four parser tests cover ordering, the first-value
  compatibility read, absent/unknown ids, and the invalid spec.
- **Driver:** `kync build` and `kync run` assemble to a temporary object and
  link in a separate invocation. `--lib` is repeatable and passes objects,
  archives, or verbatim `-L`/`-l` inputs after the module object in argv order.
  `--linker` selects the link driver and defaults to `--cc`; `--cc` remains the
  assembler. Link-time-only options are rejected for other commands with exit 2.
- **Target rule (AD-16):** the assembler always receives `-target`. With the
  default link driver, an explicit `--target` is also forwarded for cross
  library/sysroot selection. An explicit `--linker` owns target selection and
  does not receive Clang's `-target`; this fixes the reproduced GCC failure
  without pretending to provide a cross sysroot.
- **Tests:** real C inputs are linked and called through Kyn, including a
  `-L`/`-l` archive case. A recording wrapper proves that an explicit linker is
  selected and rejects any received `-target`; the same test performs a real
  freestanding link. CLI checks cover missing values and use outside
  `build`/`run`.
- **Measured GCC regression:** `kync build
  tests/integration/freestanding/start_trap.kyn --cc /tmp/zigcc --linker gcc
  --target x86_64-freestanding` built successfully; the resulting program died
  with the expected bounds-trap status 132 when executed.
- **Gates:** `zig fmt --check build.zig compiler build-system tools` clean;
  `zig build` and `zig build -Doptimize=ReleaseSafe` succeeded; `zig build test`
  and `zig build test -Doptimize=ReleaseSafe` exited 0 (direct compiler tests
  218/218 and tool tests 50/50); integration **441/0** with the default
  toolchain and **441/0** through
  `zig build integration -Doptimize=ReleaseSafe`. Diagnostic documentation
  covers 187 codes, documentation links cover 37 Markdown files, and version
  metadata is consistent at `0.1.0-alpha.6`.
- **Documentation:** `docs/abi.md` §5/§8.3, `docs/build-system.md` §1, AD-14
  and AD-16, the implementation queue/status, and the unreleased changelog now
  describe the implemented surface. Freestanding `kyn-build` support, a cross
  sysroot, PIC/PIE/code-model controls, CPU features, and QEMU execution remain
  open.
