# Constant expressions, `offsetof` and `_Static_assert`

Status: **implemented and tested** for the forms below, on `x86_64` Linux and in
the Debug and ReleaseSafe integration runs. Not implemented: `_Static_assert`
inside a block, `sizeof`/`alignof` of an expression, and a target-dependent
`usize`. Those are in
[development/CONSTANT_EVALUATION_ROADMAP.md](development/CONSTANT_EVALUATION_ROADMAP.md).

## 1. Where constants are evaluated

`compiler/consteval.zig` is the one evaluator. Every consumer calls it: `sema`
(array lengths, enum values, match patterns, `_Static_assert`, global
constants), the flow analyzer (`E0503`–`E0505` on provably constant operands),
and the backend (a reference to a constant global). It does not depend on LLVM,
emits no code, and does not allocate: a value is a small tagged union returned
by value. Its only input besides the AST is a layout function, which `sema`
supplies, and the analyzer and backend pass the same one.

The evaluator never type-checks on its own. An expression is evaluated after it
has been typed; a match pattern is not an expression and is never checked here.

A failure keeps its cause. `10 / (3 - 3) == 0` is reported as the division, not
as "not constant", and a constant that depends on it is not reported again.

## 2. Values and types

| Kind | Value | Type |
| --- | --- | --- |
| integer literal, character literal, enum variant | `i128` | the expression's type |
| a `const` global whose initializer is constant | the value it was computed to | its declared type |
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
- **Not constant.** A call, a load, a `var` or `let`, or any expression that
  needs a run-time value is not a constant (`E0532` for a static assertion).
  Only a `const` global is a constant name.
- **Global constants.** A `const` is computed once, on first reference, from the
  constants it names, in any declaration order. Its value is cached on its
  symbol, and each use is that value; no storage is read at run time. A `let` or
  `var` is never folded.
- **Cycles.** A `const` that depends on itself, directly or through others, is
  `E0540`, reported once at the declaration with the chain, for example
  `constant 'A' depends on itself: A -> B -> A`. Nothing recurses without bound.
- **Failed dependencies.** A constant that depends on one that already failed is
  not reported again: the first failure is the one to fix.

## 4. `offsetof(T, member)`

- `T` is a struct or union. The result is the byte offset of a member, direct or
  promoted out of an anonymous member, as a `usize`.
- The offset is the one the layout walk recorded for the aggregate, which is the
  one the emitted LLVM type has. Padding, `packed`, and `align(N)` are applied
  there, as they are for `sizeof`.
- A union member is at offset `0`.
- The value is answered by the frontend layout model in every position — in a
  constant expression and at run time alike. The backend lowers it to an
  integer constant from the checker's own record of the offset; LLVM never
  computes a language-level offset, and nothing is read from the text of the
  IR. (Before this was unified, a direct member's offset reached the backend
  as an LLVM `getelementptr` constant expression — a second evaluator whose
  agreement with the layout walk rested on tests alone.)
- Errors: `E0535` (not a struct or union, or not yet laid out), `E0536` (no such
  member, direct or promoted), `E0537` (a bitfield, which has no byte offset), `E0538`
  (malformed: the member is not a name).
- A promoted member of an anonymous aggregate is found by the same rule `s.y`
  uses, and its offset is the sum of the offsets along its path — summed from
  the `Placed` records the layout walk wrote at each level, never from a
  second walk of the layout rule (a shared sub-byte bitfield unit is where a
  second walk disagrees; `abi/layout_bitfield_offset` pins the difference
  against clang).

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
| `struct S1 { u8 a; struct { u32 y; }; u16 z; }` | `y`, `z` | 4, 8 | 4, 8 |
| `struct S2 { i32 x; struct { i32 y; i8 z; }; }` | `y`, `z` | 4, 8 | 4, 8 |
| `struct S3 { u8 a; struct { u8 b; struct { u64 c; }; }; }` | `b`, `c`, size | 8, 16, 24 | 8, 16, 24 |

The promoted rows are in `tests/integration/cases/offsetof_promoted.kyn`.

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
| `E0536` | `offsetof` names no member, direct or promoted |
| `E0537` | `offsetof` names a bitfield |
| `E0538` | malformed `offsetof` or `_Static_assert` |
| `E0503` | division or remainder by zero in a constant (also through a constant global) |
| `E0504` | constant shift amount out of range |
| `E0505` | constant overflows its type |
| `E0540` | a `const` global depends on itself; the chain is shown |

## 7. Known limitations

- `_Static_assert` is top-level only.
- A `u128` value above `i128`'s maximum is held as its bit pattern. A literal of
  that size is accepted for a `u128` type, but a constant of that size is not
  folded, so it keeps its run-time storage. Arithmetic on such a value is
  reported as an overflow (`E0505`), not computed.
- An untyped `const` (`const B = 5;`) has the type `i64`, not a width taken from
  its use. This is the behaviour before this change. It is reported as `E0462`
  when the constant is used where an `i32` is expected.
- The constant evaluator's layout answers come from the layout walk. The emitted
  code's answers come from LLVM. The two are checked against each other by the
  tests above, not by a proof.
- `usize` is 64 bits on every target the matrix accepts. A 32-bit `usize` is not
  implemented: no 32-bit target can be validated here.
