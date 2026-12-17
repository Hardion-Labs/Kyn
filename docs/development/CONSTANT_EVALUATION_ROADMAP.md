# Constant evaluation, `offsetof`, `_Static_assert` and target `usize`: roadmap

Audit against `origin/review` at `5aa0413` (PR #110 merged). Status words follow
[IMPLEMENTATION_STATUS.md](IMPLEMENTATION_STATUS.md): `DONE`, `PARTIAL`, `MISSING`.

## 1. Audit (before this work)

| Area | State found | Decision |
| --- | --- | --- |
| `sizeof(T)`, `alignof(T)` | `DONE` for types. Lowered as LLVM constant expressions (PR #110). Not usable in a compile-time check. | Keep. The LLVM lowering stays the runtime truth. |
| Layout walk | `placeFields` in `sema.zig` computes size, alignment, member slots and the emitted LLVM members in one pass. Validated against Clang by `cabi_*` and `align_layout` fixtures. | Reuse it. Store the byte offset it already computes. No second layout rule. |
| `pathByteOffset` | Walks the same cursor again for promoted members in a test helper. | Left alone. It is a test oracle, not a second source of truth. |
| Constant evaluation | Two evaluators: `Sema.evalConstInt` (wrapping `+%`, no type checks) and `analyzer.constInt` (returns `null` on overflow, no types). They disagree on overflow. | New evaluator `consteval.zig` with typed rules. Old ones kept for now; see §5. |
| Diagnostics for constants | `E0503` division by zero, `E0504` shift range, `E0505` overflow, all in the analyzer. | Reused with the same codes. |
| Builtins | `va_arg`, `atomic_load`, `atomic_store`, `sizeof`, `alignof` are recognised after an identifier; no word is reserved. | `offsetof` follows the same rule. `_Static_assert` is recognised at the start of a declaration. |
| `usize` | `types.Primitives.init` sets `usize` to `integer(64, false)`. The LLVM lowering of `sizeof`/`offsetof` uses `i64` literally. | Not done in this cycle. See §4. |
| Documentation | No document described constant evaluation. | `docs/constant-expressions.md`. |

## 2. Architecture

```
parser  --(builtin syntax: sizeof, alignof, offsetof, _Static_assert)-->  AST
sema    --(types, layout walk, diagnostics)-->  typed AST
          |                                       |
          +--> consteval.zig (values, no LLVM)   |
          |      used by _Static_assert           |
          v                                       v
analyzer (flow)                          IR (layout_query, field_offset)
                                                  |
                                                  v
                                       backend/llvm.zig: constant expressions
```

Responsibilities:

- **Parser** recognises the syntax and reports `E0538`/`E0534`. It does not check
  types or values.
- **Sema** resolves types, finds members, records byte offsets, and reports
  every semantic diagnostic. It calls the evaluator.
- **`consteval.zig`** computes values. It has no LLVM dependency, no allocation,
  and no knowledge of the backend. The layout answer for `sizeof`/`alignof` is
  passed in as a function.
- **IR and backend** lower `sizeof`, `alignof` and `offsetof` to LLVM constant
  expressions, so the emitted code is what LLVM computes for the target.
  `_Static_assert` produces no IR.

## 3. Steps and status

| # | Step | Status | Evidence |
| --- | --- | --- | --- |
| 1 | Audit and this roadmap | `DONE` | §1, `docs/constant-expressions.md` |
| 2 | Typed value infrastructure | `DONE` | `compiler/consteval.zig` (`Value`, `Outcome`, `Failure`) |
| 3 | Evaluator: literals, unary, binary, shifts, casts, short-circuit | `PARTIAL` | `consteval.zig`; no identifiers yet |
| 4 | Integration with types and diagnostics | `DONE` for `_Static_assert`; `PARTIAL` for the older evaluators | `E0503`–`E0505`, `E0531`–`E0534` fixtures |
| 5 | Offset from the layout walk | `DONE` | `Placed.byte_offset` in `types.zig`, set in `placeFields` |
| 6 | `offsetof(T, member)` | `DONE` for direct members of structs and unions | `E0535`–`E0538`; `layout_offsetof_static_assert` |
| 7 | `_Static_assert` | `DONE` at top level | `E0531`–`E0534`; `static_assert_*` fixtures |
| 8 | Review of `sizeof`/`alignof` | `PARTIAL` | types only; no expression form, see §4 |
| 9 | `usize` derived from the target | `MISSING` | §4 |
| 10 | Integration tests | `DONE` for the cases listed | 408/0 Debug and ReleaseSafe |
| 11 | Documentation | `DONE` | `constant-expressions.md`, `diagnostics.md`, this file |
| 12 | Status update | `DONE` | `IMPLEMENTATION_STATUS.md`, `IMPLEMENTATION_ORDER.md`, `IMPLEMENTATION_LOG.md` |

## 4. `usize` and the target (step 9): not done

Where the pointer width reaches the compiler today, and what would change:

- `types.Primitives.init` fixes `usize` and `isize` at 64 bits. Every
  `usize`-typed value, literal, cast and `len` field takes that width.
- `sizeof`/`alignof`/`offsetof` lower to `i64` constants with a literal
  `ptrtoint ... to i64`. A 32-bit target needs the result width taken from the
  target.
- The ABI classifier assumes 8-byte pointers in several places (`abi.md` §8).
- The target matrix refuses ILP32 (`target.zig`), so there is no 32-bit target
  to validate against. Declaring 32-bit support requires a target to compile and
  run, and a Clang comparison on that target. Neither exists.

Decision for this cycle: `usize` stays 64 bits, the only width the supported
matrix produces. This is recorded as `MISSING`, not as done.

## 5. Known debt

- `Sema.evalConstInt` (array lengths, enum discriminants, match patterns) and
  `analyzer.constInt` (flow facts) still evaluate on their own. They should call
  `consteval.eval` so that one rule decides overflow. Changing them changes
  which programs are accepted, so each change needs its own fixtures.
- Identifiers are not evaluated. A `const` global used in a constant expression
  needs a decision on evaluation order and cycles.
- `offsetof` on a promoted member needs a member path. It is not in the language.
- `_Static_assert` inside a block is not parsed.

## 6. Tests

| Kind | Where | Count |
| --- | --- | --- |
| Unit: integer checks and shifts | `consteval.zig` tests | 2 |
| Positive: layout and static assertions, run-time `offsetof` | `cases/layout_offsetof_static_assert` (exit 5) | 1 |
| Positive: literal arithmetic against a `usize` | `cases/comptime_width_same` (exit 0) | 1 |
| Negative: each `_Static_assert` and `offsetof` code | `errors/static_assert_*`, `errors/offsetof_*` | 11 |
| Clang comparison | Offsets in `constant-expressions.md` §4, from a C program on x86_64 Linux | 7 values |

## 7. Limitations

- Only `x86_64` Linux has been measured against Clang. No other target was run.
- `sizeof`/`alignof` of an expression is not implemented.
- The evaluator does not run user code. Calls are `not_constant`, which is a
  decision: a constant is never the result of running the program.
