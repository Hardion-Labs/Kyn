# Constant evaluation, `offsetof`, `_Static_assert` and target `usize`: roadmap

Audit against `origin/review` at `b564362` (PR #111 merged), with this cycle on top.
Status words follow [IMPLEMENTATION_STATUS.md](IMPLEMENTATION_STATUS.md): `DONE`,
`PARTIAL`, `MISSING`.

## 1. Audit (before this cycle)

| Area | State found | Decision |
| --- | --- | --- |
| `sizeof(T)`, `alignof(T)` | `DONE` for types. Originally LLVM constant expressions (PR #110). | **Superseded 2026-12-17 (P0 layout centralization):** the backend now lowers both to integer constants from `aggregateLayoutGuess`, the one frontend layout model. LLVM renders the layout; it no longer decides a value (TD-2 closed). No expression form. |
| Layout walk | `placeFields` in `sema.zig` computes size, alignment, member slots and the emitted members in one pass. | Reused. Each member's byte offset is stored on `Placed`. No second layout rule — `pathByteOffset` now reads those records instead of re-walking (TD-1 closed). |
| Constant evaluation | Two evaluators with different overflow rules: `Sema.evalConstInt` (wrapping) and `analyzer.constInt` (`null` on overflow). | Unified in `consteval.zig`. Both are now thin callers (§3, step 4). |
| Global `const` | An identifier was not a constant, so `const B = A + 1` was rejected (`E0412`). | Resolved on demand, cached on the symbol, cycles reported (§3, step 10). |
| Diagnostics for constants | `E0503`, `E0504`, `E0505`, in the analyzer only. | Also raised by the checker, through the same evaluator. Same codes. |
| `usize` | `types.Primitives.init` fixes `usize` at 64 bits. | Not done. See §4. |

## 2. Architecture

```
parser  --(builtin syntax: sizeof, alignof, offsetof, _Static_assert)-->  AST
sema    --(types, layout walk, name resolution, const globals)-->  typed AST
          |                                       |
          +--> consteval.zig (one evaluator) <----+--- analyzer.zig (flow facts)
          |                                       |
          v                                       v
IR (integer constants: sizeof/alignof/offsetof)       backend/llvm.zig (constants, const globals)
```

Responsibilities:

- **Parser** recognises the syntax and reports `E0538`/`E0534`. No types or values.
- **Sema** resolves names (including promoted members, by the language's rule),
  types, layout, and `const` globals. It reports every semantic diagnostic.
- **`consteval.zig`** computes values for everyone. No LLVM, no allocation. It
  never type-checks on its own: an expression is evaluated after it is typed.
- **Analyzer** asks the same evaluator for provably constant operands.
- **Backend** emits a reference to a constant global as its value, and
  `sizeof`/`alignof`/`offsetof` as integer constants computed from the
  frontend layout model. Everything else is unchanged.

## 3. Steps and status

| # | Step | Status | Evidence |
| --- | --- | --- | --- |
| 1 | Audit and this roadmap | `DONE` | §1 |
| 2 | Typed value infrastructure | `DONE` | `compiler/consteval.zig` (`Value`, `Outcome`, `Failure`) |
| 3 | Evaluator: literals, unary, binary, shifts, casts, short-circuit | `DONE` | `consteval.zig` tests; `cases/comptime_width_same`, `const_chain_cross` |
| 4 | One evaluator: `Sema.evalConstInt` removed; `analyzer.constInt` and `literalIntValue` delegate | `DONE` | `consteval.intValue` is the only integer evaluation |
| 5 | Failure keeps its cause: `10 / (3 - 3) == 0` is `E0503`, not "not constant" | `DONE` | `errors/static_assert_div_zero`, `errors/const_dep_div_zero` |
| 6 | Offset from the layout walk | `DONE` | `Placed.byte_offset` in `types.zig`, set in `placeFields` |
| 7 | `offsetof(T, member)`, direct members | `DONE` | `E0535`–`E0538`; `layout_offsetof_static_assert` |
| 8 | `offsetof` of a promoted member, by the language's name rule | `DONE` on x86_64 Linux | `cases/offsetof_promoted` (exit 28); values equal to clang |
| 9 | `_Static_assert` (top level) | `DONE` | `E0531`–`E0534`; `static_assert_*` fixtures |
| 10 | Global `const`: on-demand resolution, cache, dependency order, cycles (`E0540` with the chain) | `DONE` | `errors/const_cycle_*`, `errors/const_dep_not_constant`, `cases/const_chain_cross`, `cases/const_cross_module` |
| 11 | Review of `sizeof`/`alignof` | `PARTIAL` | types only; `sizeof(expr)` is not implemented, by decision |
| 12 | `usize` derived from the target | `MISSING` | §4 |
| 13 | Documentation | `DONE` | `constant-expressions.md`, `diagnostics.md` (E0540), this file |

## 4. `usize` and the target (step 12): not done

Where the pointer width reaches the compiler today, and what would change:

- `types.Primitives.init` fixes `usize` and `isize` at 64 bits.
- `sizeof`/`alignof`/`offsetof` lower to `i64` constants. A 32-bit target needs
  the result width taken from the target.
- The ABI classifier assumes 8-byte pointers in several places (`abi.md` §8).
- The target matrix refuses ILP32 (`target.zig`), so there is no 32-bit target
  to validate against. Declaring 32-bit support requires a target that compiles
  and runs, and a Clang comparison on it. Neither exists here.

Decision: `usize` stays 64 bits, the only width the supported matrix produces.
Recorded as `MISSING`, not as done. The brief allows a 32-bit target only where
validation is real; it is not.

## 5. Known limits

- `_Static_assert` is top level only.
- A `u128` value above `i128`'s maximum is held as its bit pattern. It is accepted
  as a literal of type `u128`, but a constant of that size is not folded, so it
  keeps its run-time storage. Arithmetic on it is reported as overflow (`E0505`).
- An untyped `const` (`const B = 5;`) is `i64`, as before this cycle. It gives
  `E0462` where an `i32` is required.
- `offsetof` of a promoted member is emitted as a constant, not as a slot access.
  Its value is checked against clang on x86_64 Linux only.

## 6. Tests

| Kind | Where | Count |
| --- | --- | --- |
| Unit: shifts, checked arithmetic, casts | `consteval.zig` tests (run by `compiler/tests.zig`) | 3 |
| Positive: layout, static assertions, run-time `offsetof` | `cases/layout_offsetof_static_assert` (exit 5) | 1 |
| Positive: promoted `offsetof` | `cases/offsetof_promoted` (exit 28) | 1 |
| Positive: chained globals, cast, array length | `cases/const_chain_cross` (exit 14) | 1 |
| Positive: globals across modules | `cases/const_cross_module` (exit 44) | 1 |
| Positive: literal arithmetic against `usize` | `cases/comptime_width_same` (exit 0) | 1 |
| Negative: static assertions and `offsetof` | `errors/static_assert_*`, `errors/offsetof_*` | 11 |
| Negative: cycles, overflow and division in globals | `errors/const_cycle_*`, `errors/const_overflow_global`, `errors/const_dep_*` | 6 |
| Clang comparison | Offsets in `constant-expressions.md` §4, from a C program on x86_64 Linux | 7 + 6 values |

## 7. Limitations

- Only `x86_64` Linux has been measured against Clang. No other target was run.
- `sizeof`/`alignof` of an expression is not implemented.
- The evaluator does not run user code. A call is `not_constant`, by decision: a
  constant is never the result of running the program.
