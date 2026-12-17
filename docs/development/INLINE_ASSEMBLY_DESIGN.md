# Design: inline assembly

Status: **proposed**. This document is the design for statement-level inline
assembly — the roadmap requires a written design *before* any assembly work
lands, and this is it. Steps 1–3 of §10 (parse, sema, IR and emission) are
implemented; the status stays `proposed` until every increment in §10 has
passed its gates. The user-facing description will live in
[`language-reference.md`](../language-reference.md) when (and only when) the
feature exists.

## 1. Why this needs a design

Kyn is a systems language (C 2.0: C directness, Zig explicitness, configurable
safety) with a freestanding target. Several things it must eventually do have
no other expression in the language:

- **Port I/O and CPU state** — `in`/`out`, `cli`, `hlt`, `rdtsc`, `cpuid`,
  `lfence`. LLVM exposes some of these as intrinsics and none of them portably;
  a freestanding kernel needs them directly.
- **Instructions LLVM does not model** — architecture-specific or new
  instructions, prefix-carrying sequences, and exact scheduling that the
  optimizer must not rewrite.
- **The C contract** — C has `asm`; a C-compatible systems language that
  cannot spell it forces users out of the language at exactly the low-level
  moments it exists for.

The design questions are not *whether* assembly is reachable — it is — but
what the surface is, what the compiler promises about it, and what it refuses
to promise. [`design-principles.md`](../language/design-principles.md) binds
three rules that shape the answers: no feature merely because another
language has it (§6 — so the surface must earn its place), no feature removed
merely because another language calls it unsafe (§6 — so there is **no**
`unsafe` wrapper around `asm`), and every design decision recorded (§6 — this
document). [`AGENTE.md`](../../AGENTE.md) §7 additionally requires
architecture-specific assembly to be evaluated **per target**: a portable
parse, a per-target constraint and clobber vocabulary.

## 2. Measurements the design rests on

Taken on this repository's toolchain (clang 22.1.8 through the `zig cc`
shim, `x86_64` Linux, LLVM textual IR inspected and re-assembled with the
same toolchain). These are facts about the target and the IR, not opinions:

1. **A no-operand statement** compiles to
   `call void asm sideeffect "nop", "~{dirflag},~{fpsr},~{flags}"()`.
   The `sideeffect` marker is what makes the call non-removable; it is
   present even for `nop`.
2. **One output plus an input** compiles to
   `%2 = call i32 asm sideeffect "movl $1, $0", "=r,r,~{memory},~{dirflag},~{fpsr},~{flags}"(i32 %0)`
   — the single output *is* the call's result type. The constraint string is
   outputs first, then inputs, then clobbers, comma-separated, in one string.
3. **A hand-written minimal `.ll`** — `call void asm sideeffect "nop",
   "~{dirflag},~{flags}"()` (without `~{fpsr}`) and
   `call i32 asm sideeffect "movl $1, $0", "=r,r"(i32 %0)` — parses with
   `zig cc -c` and assembles: the object contains `nop` and
   `mov %edi,%eax`. LLVM does **not** require clang's implicit clobbers.
4. **Template escaping** (GNU source → LLVM string), measured from
   `asm volatile("mov %%rax, %0\n\taddq $1, %0" : "=r"(out) : "r"(in) : "rax", "memory")`:
   the emitted string is `"mov %rax, $0\0A\09addq $$1, $0"` — so the
   conversion is `%N` (operand reference) → `$N`, `%%` (escaped percent) →
   `%`, a literal `$` → `$$`, and newline/tab are the byte escapes `\0A` /
   `\09`. The register class clobber arrives as `~{rax}`.
5. **Two outputs** compile to a struct-typed call:
   `call { i32, i32 } asm sideeffect "cpuid", "={ax},={bx},{ax},~{ecx},~{edx},..."(i32 0)`
   — register-specific constraints spell as `={ax}` for an output and `{ax}`
   for an input; the result is extracted from the struct. The assembled
   object contains `cpuid` (`0f a2`), verified with `objdump`.

The consequence for the design: **the whole feature is one new statement kind
and one new IR instruction whose emission is fully determined by these five
spellings.** No runtime library, no helper, no new backend machinery beyond
printing the `call ... asm` form and extracting results.

## 3. Language surface

```kyn
asm("nop");

var out: i32 = 0;
asm("movl %1, %0" : "=r"(out) : "r"(some_i32) : "memory");

var vendor: u32 = 0;
asm("cpuid" : "=a"(vendor) : "a"(0u32) : "ebx", "ecx", "edx");
```

- **`asm` becomes a keyword** and introduces a *statement*, not an
  expression. It is not callable, not a value, and not valid at declaration
  level (the declaration parser keeps rejecting it with the existing
  generic codes).
- **Grammar** (statement):

  ```
  asm_stmt := "asm" "(" string_lit
               [ ":" asm_operands [ ":" asm_operands [ ":" asm_clobbers ] ] ]
               ")" ";"
  asm_operands := asm_operand ( "," asm_operand )*
  asm_operand  := string_lit "(" expr ")"
  asm_clobbers := string_lit ( "," string_lit )*
  ```

  The three colon-separated sections are, in order: **outputs**, **inputs**,
  **clobbers** — the GNU order, for C directness. A section may be empty
  only if a later section exists (`asm("x" :: "r"(v))` = no outputs, one
  input), matching GNU.
- **Positional operands only.** Templates reference operands as `%0`, `%1`, …
  Named operands (`[name] "r"(v)` and `%[name]` in templates) are **out of
  scope** for the first implementation (§8).
- **No `volatile` marker.** Every `asm` statement is emitted with LLVM's
  `sideeffect` (§2.1): a Kyn `asm` statement is by definition an effect the
  compiler may not delete or move past another `asm`. GNU C's optional
  `volatile` exists because GNU's plain `asm` may be removed; Kyn has no
  removable form, so there is nothing to opt out of.
- The statement's grammar ends with `;` like every other statement.

## 4. Semantics

- **Evaluation order is specified, not inherited.** Input expressions are
  evaluated left to right *before* the assembly runs; output lvalues are
  assigned left to right *after* it. (C leaves this unspecified; Kyn's
  explicitness rule says: state it.)
- **Output operands require an assignable lvalue** — a `var` (or an
  assignable path), never a `let`, `const`, or a temporary. The type must be
  an integer or a pointer (booleans count as integers for this purpose;
  floating-point operands are deferred, §8), and the lvalue must not name a
  bitfield member — the read-back a `+` output needs is not in the first
  implementation, and a temporary is the portable spelling. Inputs accept
  any integer, pointer, or boolean value, with two operand rules measured
  into the implementation: a `comptime_int` input (an untyped literal)
  takes the default integer type `i32`, exactly as `var x = 5` does; the
  `i` constraint accepts only an integer *literal*, because LLVM refuses a
  runtime value in an immediate slot; and `m` accepts only a pointer — Kyn
  spells the address explicitly rather than taking one implicitly. These
  checks are the ordinary sema assignability and type checks; `asm` adds
  constraint *class* checking on top (§6).
- **Memory.** An `asm` statement does not read or write Kyn-level memory
  unless its clobbers say so. The `"memory"` clobber is a **compiler**
  barrier: LLVM may not move memory operations across the statement. It is
  *not* a hardware fence — ordering the machine's accesses is the template's
  job (`mfence`, `lock` prefix, …), exactly as in C. The relationship to
  [`memory-model.md`](../memory-model.md) is recorded there at
  implementation time: `asm` is opaque to the model the way a volatile
  access is opaque, plus whatever the clobber declares.
- **Atomics are not bypassed.** Kyn's atomic operations
  ([`language-reference.md`](../language-reference.md) §5.12) remain the only
  *checked* way to express atomicity. A template that performs its own
  `lock`-prefixed operations is the programmer's machine code, unverified —
  documented as such, never presented as a Kyn atomic.
- **Control flow: `asm` does not diverge.** The analysis conservatively
  assumes the statement returns (§5's end-reachability counts only `return`,
  `raise`, loops without `break`, and `noreturn` calls). A template that
  jumps away (`jmp`, `ud2`) simply never comes back at run time; the IR after
  it is unreachable then, which is legal. Consequences to document:
  - a `noreturn fn` whose body ends in such an `asm` trips `E0541` — the
    workaround is `while (true) { asm(...) }`, which *does* diverge by the
    loop rule ([`ARCHITECTURE_DECISIONS.md`](ARCHITECTURE_DECISIONS.md)
    AD-14);
  - a value function ending in a diverging `asm` needs its `return` — again
    the loop spelling.
- **Safety posture: unchecked, by decision.** There is no `unsafe` block in
  Kyn and this design does not invent one (design-principles §6: features
  are not removed — or walled off — because another language calls them
  unsafe). What the compiler checks is syntax and the static rules in §6;
  what it cannot check is listed in §7 and is the programmer's contract,
  the same contract C's `asm` offers, with the compiler's promises stated
  instead of implied.
- **No hidden allocation, no runtime.** The statement lowers to a single IR
  instruction (§5); it allocates nothing and requires no library.

## 5. Mapping onto the IR and LLVM

- **IR:** one new instruction alongside the other call-shaped builtins — an
  `asm` instruction carrying the template, the ordered operand list
  (constraint class + value per operand), the clobber list, and N result
  types (0, 1, or more). The lowering runs in a function body like any
  statement; there is no consteval form (statements are not constant).
- **Emission** follows §2 exactly:
  - 0 results → `call void asm sideeffect "TEMPLATE", "CONSTRAINTS"()`;
  - 1 result → `call T asm sideeffect …(ARGS)`;
  - N > 1 results → `call { T1, T2, … } asm sideeffect …(ARGS)` and one
    `extractvalue` per result (§2.5), feeding the output lvalues. The
    struct-typed call is LLVM's own spelling; Kyn's IR needs the results as
    separate values, so the extract happens at emission.
- **Constraint string construction:** outputs (in source order) then inputs
  (in source order) then clobbers, comma-separated, each clobber spelled
  `~{name}`. Operand constraints pass through as written after per-target
  validation (§6), with two spelling changes the measurements forced: the
  register-class letters `a`/`b`/`c`/`d` are written `{ax}`/`{bx}`/`{cx}`/
  `{dx}` (LLVM rejects the bare letters), and a `+` output — LLVM has no
  `+`, measured — arrives as an output spelled `=` plus one **tied input**
  whose constraint is the decimal index of that output (the encoding clang
  itself emits, §2.5). The tie sits after the real inputs in the argument
  list: the call's arguments are the inputs in source order, then each
  read-write output's current value, read after the inputs are evaluated
  and before the assembly runs. Clang's implicit
  `~{dirflag},~{fpsr},~{flags}` are **not** required (§2.3) and are not
  emitted — what the source declares is what the IR says.
- **Template conversion** (source spelling → LLVM string), the measured
  rules of §2.4: `%N` → `$N` for each referenced operand, `%%` → `%`,
  every other `$` → `$$`, `\n` → `\0A`, `\t` → `\09` (the string-literal
  escapes Kyn already has). The conversion is mechanical and unit-testable
  without assembling anything.

## 6. Diagnostics (checks and where the codes come from)

The checks below are static and belong to parse/sema. **Codes are allocated
when the feature is implemented** and documented in
[`diagnostics.md`](../diagnostics.md) in the same change — this document
does not add rows, because a documented code with no emitter would fail the
bidirectional diagnostic-doc check.

| Check | Phase |
| --- | --- |
| `asm` not followed by `(`, or a missing/extra colon section, unclosed paren — the token codes, `E0201` | parse |
| A template that references `%N` with N ≥ total operand count — `E0543`. A template that references no operand is **legal**: the measured `cpuid` binds its operand through the constraints alone | sema |
| Output operand that is not an assignable lvalue (`let`, `const`, literal) — the existing assignability codes, `E0441`/`E0442` | sema |
| Operand type outside integers/pointers/booleans, an `m` input that is not a pointer, or a bitfield output — `E0544` | sema |
| Constraint not in the **target's** vocabulary — `E0545`. x86_64 first: outputs `r`, `a`, `b`, `c`, `d` with the `=`/`&`/`+` modifiers; inputs `r`, `a`, `b`, `c`, `d`, `m`, `i`. The `g` class of earlier drafts is **dropped**: LLVM rejects it ("unknown asm constraint"), and `m`/`i` are input-only (`=i` is unallocatable, measured) | sema, per target |
| An `i` input that is not an integer literal, or an `m` input that is not a pointer expression — `E0545`/`E0544` | sema |
| Clobber not in the target's vocabulary — `E0546`. x86_64: `memory`, `cc`, `flags`, the GPRs at any width (`spl`/`bpl`/`sil`/`dil` included, the stack pointer excluded), `xmm0`–`xmm15` | sema, per target |
| `asm` on a target whose constraint table is not implemented (any non-x86_64 target at first) — `E0547`, **unsupported** for that target, per AGENTE §7 validation levels | sema |

The codes in the table are the ones allocated for this feature (`E0543`–
`E0547`) and documented in [`diagnostics.md`](../diagnostics.md) in the same
change as the checks that raise them.

## 7. What this does not check

Stated plainly so the contract is not implied:

- that the template assembles (the assembler is the back stop);
- that clobbers are complete or accurate — declaring `"memory"` when the
  template does not touch memory costs performance, omitting a register it
  clobbers is a miscompilation *of the programmer's code*;
- that a clobber conflicts with an output or input register (GNU compilers
  do not reliably catch this either);
- that the chosen instruction exists on the run-time CPU (no CPU-feature
  gating — the same contract as C);
- that outputs are read after the statement (dead stores stay);
- what the instructions actually do to memory, flags, or control flow.

## 8. Explicitly out of scope for the first implementation

- **Named operands** (`[name] "r"(v)` / `%[name]`) — positional `%N` only.
- **`asm goto`** and any template that branches to Kyn labels — interacts
  with the control-flow completeness decision (roadmap) and is not needed
  for the port-I/O/CPU-state use cases.
- **Floating-point and SIMD operands** (`f`, `x`, `t`, `v` classes) —
  integers and pointers first.
- **Non-x86_64 targets** — the constraint table is per target (AGENTE §7);
  other targets arrive with their own table and fixtures, not before.
- **Naked and interrupt calling conventions** — separate design; `asm` does
  not imply them.
- **Global register variables**, **asm as an expression** (a value-producing
  `asm` subexpression), and **using `asm` to implement Kyn atomics**.
- **Verifying template contents** in any way (§7).

## 9. Validation already performed (measurements, not implementation)

The five measurements of §2 were executed on this repository's toolchain:
clang 22.1.8 via the `zig cc` shim for the C probes, the same toolchain to
parse and assemble a hand-written `.ll` (§2.3), and `objdump` to confirm
`nop`, `mov %edi,%eax`, and `cpuid` (`0f a2`) in the resulting objects
(§2.3, §2.5). What they establish: every IR spelling this design needs is
accepted and assembles on the supported target today; the escaping rules are
exact; multi-output asm is a struct-return call, which is LLVM's normal
aggregate path. What they do **not** establish: anything about Kyn's own
parser, sema, IR, or emitter — that is the work of §10.

## 10. Implementation plan, in order

Each step has its own gates (`zig fmt --check`, `zig build`, `zig build
test`, `zig build integration` + ReleaseSafe, doc-link and
diagnostic-doc checks) and lands as a separately reviewable change, like
every increment before it. Nothing merges with a failing gate.

1. **Parse.** `asm` keyword; the statement grammar of §3 with all three
   colon sections and their empty-section rule; AST node (template, outputs,
   inputs, clobbers, spans). Parser tests: every valid shape, each
   malformed shape (missing `(`, stray `:`, empty operand list, trailing
   comma).
2. **Sema.** The checks of §6 for the x86_64 table: lvalue and type rules,
   constraint and clobber vocabulary, template reference counting. Codes
   allocated and documented in the same change. Sema tests: one clean case
   per shape, one negative per row of §6's table.
3. **IR and emission.** The `asm` instruction; emission per §5 (0/1/N
   results, constraint-string builder, template conversion). Unit tests for
   the conversion rules of §2.4 (escaping, operand renumbering) and IR-text
   tests for each emission shape — no assembler needed for these.
4. **Fixtures.** A positive case exercising a round trip (input →
   template → output lvalue → exit code), a `memory`-clobber case with an
   IR check that surrounding loads/stores are not reordered past it, and an
   `objdump` check for one distinctive instruction (`cpuid` or `rdtsc`), in
   the style of the atomics increment's machine-code check. Negative
   fixtures for the §6 diagnostics.
5. **Documentation.** `language-reference.md` gains an `asm` section
   (surface, order, memory, what is unchecked — §7 verbatim in spirit);
   `safety-model.md` records the unchecked-by-decision posture;
   `memory-model.md` records the compiler-barrier meaning of `"memory"`;
   `diagnostics.md` gains the allocated rows; `IMPLEMENTATION_STATUS.md`
   flips the row from `defined-not-implemented` to `implemented`;
   `roadmap.md` and this document's status line flip with it.

Steps 1–3 are one increment if they stay small, two if they do not; step 4
must not merge before steps 1–3 are green, and step 5 lands with the code it
describes (AD-4: when document and code disagree, the code wins and the
document is fixed in the same change).
