# Constant expressions, `offsetof` and `_Static_assert`

Status: **partial**. Implemented and tested for the forms listed below. Not
implemented: references to constant globals, `_Static_assert` inside a block,
`sizeof`/`alignof` of an expression, and a target-dependent `usize`. Those are
in [development/CONSTANT_EVALUATION_ROADMAP.md](development/CONSTANT_EVALUATION_ROADMAP.md).

## 1. Where constants are evaluated

`compiler/consteval.zig` is the evaluator. It runs in `sema`, after the
expression is typed, and before any backend. It does not depend on LLVM, emits
no code, and does not allocate: a value is a small tagged union returned by
value. Its only input besides the AST is a layout function, which `sema` supplies.

A `_Static_assert` condition is evaluated there and nowhere else. A constant
that is used at run time is lowered as ordinary code, and LLVM folds it.

## 2. Values and types

| Kind | Value | Type |
| --- | --- | --- |
| integer literal, character literal, enum variant | `i128` | the expression's type |
| `true`, `false`, comparison, `!`, `&&`, `\|\|` | `bool` | `bool` |
| `sizeof(T)`, `alignof(T)`, `offsetof(T, m)` | `i128` | `usize` |

An untyped integer literal has no width. It is evaluated in 128 bits, which is
the widest value the evaluator holds.

## 3. Rules

- **Overflow.** An arithmetic result that does not fit the expression's type is
  an error (`E0505`). Nothing wraps silently in a constant.
- **Division and remainder.** Division or remainder by zero is `E0503`.
  `minInt / -1` overflows (`E0505`).
- **Shifts.** A shift amount outside `0..bits`, where `bits` is the width of the
  left operand, is `E0504`. A left shift that drops set bits is an overflow
  (`E0505`), not a wrap.
- **Casts.** An integer cast wraps to the target width. This is the value the
  runtime `as` computes, so a constant cast and a run-time cast agree.
- **Short-circuit.** `&&` and `||` do not evaluate the right operand when the
  left one decides the result, as at run time.
- **Operand types.** Equality is the only operator on booleans. Ordering and
  arithmetic on booleans, and logical operators on integers, are rejected as
  not constant (`E0532`). `sema` reports type errors before this point.
- **Not constant.** An identifier, a call, a load, or any expression that needs
  a run-time value is not a constant (`E0532` for a static assertion).

## 4. `offsetof(T, member)`

- `T` is a struct or union. The result is the byte offset of a **direct**
  member, as a `usize`.
- The offset is the one the layout walk recorded for the aggregate, which is the
  one the emitted LLVM type has. Padding, `packed`, and `align(N)` are applied
  there, as they are for `sizeof`.
- A union member is at offset `0`.
- At run time the same value is an LLVM constant expression over the member's
  slot in the emitted struct (`getelementptr T, ptr null, 0, slot`), so LLVM
  computes it for the target. Nothing is read from the text of the IR.
- Errors: `E0535` (not a struct or union, or not yet laid out), `E0536` (no such
  direct member), `E0537` (a bitfield, which has no byte offset), `E0538`
  (malformed: the member is not a name).
- Promoted members of anonymous aggregates are not found by name (`E0536`). They
  need a member path, which the language does not have.

Measured against clang for `x86_64` Linux (`tests/integration/cases/layout_offsetof_static_assert.kyn`):

| Declaration | Member | Kyn | clang |
| --- | --- | --- | --- |
| `struct A { u8 a; u32 b; }` | `b` | 4 | 4 |
| `struct B { u8 a; u8 b; u64 c; }` | `c` | 8 | 8 |
| `packed struct PK { u8 a; u32 b; u16 c; }` | `b`, `c` | 1, 5 | 1, 5 |
| `align(16) struct AL { u8 a; }` | `sizeof` | 16 | 16 |
| `struct N { u16 x; A inner; u8 z; }` | `inner`, `z` | 4, 12 | 4, 12 |
| `union U { u8 a; u64 b; }` | `b` | 0 | 0 |
| `struct E { u64 a; u8 b; }` | `b` | 8 | 8 |

## 5. `_Static_assert(condition, "message");`

- A top-level declaration. It emits nothing: no global, no function, no
  instruction. Its IR is empty.
- The condition must have type `bool`. An integer is not a condition; compare
  it explicitly (`E0533`).
- The condition must be a constant expression (`E0532`), and it must hold.
  A false condition is `E0531`, and the message is part of the diagnostic.
- The message must be a string literal (`E0534`).
- Malformed syntax is `E0538`.
- It may use `sizeof`, `alignof` and `offsetof`.

Example:

```kyn
struct P { a: u8, b: u32 }
_Static_assert(sizeof(u64) == 8, "u64 must be 8 bytes");
_Static_assert(offsetof(P, b) == 4, "unexpected field offset");
```

## 6. Diagnostics

| Code | Meaning |
| --- | --- |
| `E0503` | division or remainder by zero in a constant expression |
| `E0504` | shift amount out of range for the left operand's type |
| `E0505` | constant expression overflows its type |
| `E0528` | `sizeof`/`alignof` of a type with no size |
| `E0531` | `_Static_assert` condition is false (message shown) |
| `E0532` | `_Static_assert` condition is not a constant expression |
| `E0533` | `_Static_assert` condition is not `bool` |
| `E0534` | `_Static_assert` message is not a string literal |
| `E0535` | `offsetof` on a type that is not a struct or union, or not laid out |
| `E0536` | `offsetof` names no direct member |
| `E0537` | `offsetof` names a bitfield |
| `E0538` | malformed `offsetof` or `_Static_assert` |

## 7. Known limitations

- Identifiers are not evaluated, so a `const` global cannot be used in a
  constant expression yet.
- `_Static_assert` is top-level only.
- `Sema.evalConstInt` (array lengths, enum values, a match pattern) and
  `analyzer.constInt` (flow analysis) are older evaluators that predate this
  one. They are not yet replaced; see the roadmap.
- The constant evaluator's layout answers come from the layout walk. The emitted
  code's answers come from LLVM. The two are checked against each other by the
  tests above, not by a proof.
- `usize` is 64 bits on every target the matrix accepts. A 32-bit `usize` is not
  implemented.
