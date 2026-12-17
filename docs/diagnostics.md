# Kyn diagnostic codes

Diagnostics are stable, machine-readable identifiers. Integration tests assert
specific codes for invalid programs, so a code should not be reused for a
different meaning.

Rendered form:

```
path:line:column: error[E0427]: unknown identifier 'missing'
    return missing;
           ^^^^^^^
```

Duration: errors fail compilation; warnings are reported and do not change the
exit status. Backend `E06xx` diagnostics normally indicate either an explicitly
unsupported construct or an internal compiler invariant violation.

| Code | Meaning |
| ---- | ------- |
| `E0001` | reserved sentinel used by compiler unit-test diagnostics; production stages do not emit it |

## Lexer (`E01xx`)

| Code | Meaning |
| ---- | ------- |
| `E0101` | invalid byte in source |
| `E0102` | expected digits after a base prefix |
| `E0103` | expected exponent digits |
| `E0104` | unterminated string literal |
| `E0105` | unterminated character literal |
| `E0106` | unterminated block comment |

## Parser (`E02xx`)

| Code | Meaning |
| ---- | ------- |
| `E0201` | expected a specific token, found another |
| `E0202` | expected `fn` after `extern` |
| `E0203` | expected `fn` after `export` |
| `E0204` | expected a declaration |
| `E0205` | expected a function name |
| `E0206` | expected a parameter name |
| `E0207` | expected a struct name |
| `E0208` | expected a struct field name |
| `E0209` | expected an enum name |
| `E0210` | expected an enum variant name |
| `E0211` | expected a global variable name |
| `E0212` | global needs a type or an initializer |
| `E0213` | expected a type |
| `E0214` | declaration inside a function body |
| `E0215` | expected a local variable name |
| `E0217` | expected `if` or a block after `else` |
| `E0218` | expected a field name after `.`/`->` |
| `E0219` | malformed or oversized integer literal |
| `E0220` | malformed float literal |
| `E0221` | expected an expression |
| `E0222` | expected a field name in a struct initializer |
| `E0223` | incomplete hex escape in a string |
| `E0224` | invalid hex escape in a string |
| `E0225` | unknown escape sequence in a string |
| `E0226` | empty character literal |
| `E0227` | incomplete hex escape in a character literal |
| `E0228` | unknown escape sequence in a character literal |
| `E0229` | invalid UTF-8 in a character literal |
| `E0230` | expected a quoted path after `import` |
| `E0231` | cyclic import |
| `E0232` | source file cannot be read |
| `E0236` | expected a module alias after `as` |

## Name resolution and type checking (`E04xx`)

| Code | Meaning |
| ---- | ------- |
| `E0401` | duplicate declaration in one module |
| `E0402` | function has no body and is not `extern` |
| `E0403` | struct contains itself by value |
| `E0404` | duplicate struct field |
| `E0405` | enum backing type is not an integer |
| `E0406` | duplicate enum variant |
| `E0407` | enum variant value is not a constant integer |
| `E0408` | enum value does not fit the backing type |
| `E0409` | duplicate parameter name |
| `E0410` | void parameter |
| `E0411` | global variable has type `void` |
| `E0412` | global initializer is not constant |
| `E0413` | global has no initializer |
| `E0414` | function may reach the end without returning a value |
| `E0415` | `break`/`continue` outside a loop |
| `E0416` | `return` outside a function |
| `E0417` | void function returns a value |
| `E0418` | missing return value |
| `E0419` | local variable has type `void` |
| `E0420` | local needs a type or an initializer |
| `E0421` | duplicate local variable in the same scope |
| `E0422` | unknown type |
| `E0423` | array length is not a constant integer |
| `E0424` | array length is not greater than zero |
| `E0425` | array type has no explicit length |
| `E0426` | integer literal does not fit the required type |
| `E0427` | unknown identifier |
| `E0428` | dereference of a non-pointer |
| `E0429` | unary `-` on a non-numeric operand |
| `E0430` | unary `~` on a non-integer operand |
| `E0431` | incomparable types for equality |
| `E0432` | type cannot be compared for equality |
| `E0433` | incomparable types for ordering |
| `E0434` | type does not support ordering |
| `E0435` | pointer subtraction with different element types |
| `E0436` | bitwise operator on non-integers |
| `E0437` | shift operator on non-integers |
| `E0438` | arithmetic operator on non-numeric operands |
| `E0439` | mismatched concrete numeric operand types |
| `E0440` | integer literal does not fit the unified operand type |
| `E0441` | assignment target is not an lvalue |
| `E0442` | assignment to an immutable location |
| `E0443` | shift assignment on non-integers |
| `E0444` | compound assignment operand mismatch |
| `E0445` | call of a non-function value |
| `E0446` | wrong argument count |
| `E0447` | invalid cast |
| `E0448` | `->` used on an enum |
| `E0449` | unknown enum variant |
| `E0450` | field access through a pointer without `->` |
| `E0451` | `->` used on a non-pointer |
| `E0452` | field access on a type without fields |
| `E0453` | unknown struct, slice or array field |
| `E0454` | non-integer index or slice bound |
| `E0455` | indexing or slicing an unsupported type |
| `E0456` | struct initializer for a non-struct type |
| `E0457` | unknown field in a struct initializer |
| `E0458` | missing field in a struct initializer |
| `E0459` | empty array literal |
| `E0460` | array literal element does not fit |
| `E0461` | array literal elements have different types |
| `E0462` | assignment without an explicit cast |
| `E0463` | condition is not `bool` |
| `E0464` | `&` applied to a non-lvalue expression |
| `E0465` | field access on a non-lvalue, non-pointer |
| `E0466` | indexing or slicing a non-lvalue, non-pointer, non-literal |
| `E0467` | private declaration or type accessed from another module |
| `E0468` | duplicate module alias in one source module |
| `E0469` | unknown module alias |
| `E0470` | imported module has no declaration with that name |
| `E0471` | unqualified imported name is ambiguous |
| `E0472` | external function symbol has conflicting declarations or definitions |
| `E0473` | aggregate parameter, return or outcome layout is unsupported at the C ABI boundary, or a boundary function with an aggregate signature is used as a function value |
| `E0474` | variadic declaration is neither `export` nor `extern`, or has no fixed parameter |
| `E0475` | argument cannot be passed to a variadic `extern` function |
| `E0476` | exported global has a layout the C ABI target cannot represent |
| `E0477` | entry point `main` has a signature the C runtime cannot call |
| `E0478` | `va_arg` has no concrete scalar type in context |
| `E0479` | `va_arg` retrieval type is not the promoted width the caller passed |
| `E0480` | `va_arg` used outside a variadic function |
| `E0484` | `packed` modifier is not attached to a `struct` or `union` declaration |
| `E0485` | a union initializer does not name exactly one member |
| `E0486` | an integer type width is out of range (`u0`, `u200`); the width is 1 to 128 |
| `E0487` | a union member is a bitfield; overlapping runs have no defined bit positions |
| `E0488` | an aggregate has a member with no known size (internal consistency check) |
| `E0489` | a bitfield run would need a storage unit overlapping bytes already emitted; the layout is refused rather than emitted in a form that disagrees with it |
| `E0490` | `align(` is not followed by an integer |
| `E0491` | an alignment is not a power of two, or is larger than 4096 |
| `E0492` | `align(N)` is not attached to a `struct` or `union` declaration |
| `E0493` | a name promoted out of an anonymous member collides with another field of the same aggregate |
| `E0494` | a `match` scrutinee is not an integer, `bool` or enum, or a pattern's type cannot be compared with it |
| `E0495` | a `match` has no wildcard arm, so it is not exhaustive; or more than one wildcard |
| `E0496` | a `match` arm can never run: it follows the wildcard, or it repeats a value already matched |
| `E0497` | a pointer type repeats a qualifier, such as `*volatile volatile i32` or `*const const i32` |
| `E0499` | a slice is formed from a volatile pointer — by slicing `(*p)[0..n]` or by casting `q as []T` — which would make its accesses ordinary; a slice does not carry volatility |
| `E0523` | an atomic access names a memory order other than relaxed, acquire, release, acq_rel or seq_cst |
| `E0524` | an atomic builtin is called with the wrong number of arguments (`atomic_load` takes 2; `atomic_store`, `atomic_exchange` and `atomic_fetch_*` take 3; `atomic_compare_exchange` takes 5; `atomic_fence` takes 1) |
| `E0525` | a function is declared with the name of an atomic builtin, which would shadow the builtin's calls |
| `E0526` | an atomic access names a type it does not support: a pointer to an integer wider than 64 bits, an aggregate, a non-pointer operand, a fetch operation on a pointer element, or a compare-exchange expected pointer that does not point to the target's type |
| `E0527` | a memory order is invalid for the operation: a load cannot be release or acq_rel, a store cannot be acquire or acq_rel, a compare-exchange failure ordering must be a load ordering and no stronger than its success ordering |
| `E0528` | `sizeof(T)` or `alignof(T)` names a type with no size (`void`, a slice), or has no type between its parentheses |
| `E0531` | a `_Static_assert` condition is `false`; the message is shown in the diagnostic |
| `E0532` | a `_Static_assert` condition needs a runtime value (an identifier, a call, a load), so it is not a constant expression |
| `E0533` | a `_Static_assert` condition is not `bool` (an integer is not a condition; compare it explicitly) |
| `E0534` | the message of `_Static_assert` is not a string literal |
| `E0535` | `offsetof` names a type that is not a struct or union, or one whose layout is not yet computed |
| `E0536` | `offsetof` names a member the struct or union does not have as a direct member (promoted members are not found by name) |
| `E0537` | `offsetof` names a bitfield, which has no byte offset |
| `E0538` | `offsetof(T, member)` or `_Static_assert(cond, "msg");` is malformed: a missing part, or a member that is not a name |
| `E0540` | a `const` depends on itself, directly or through other constants; the message names the chain, e.g. `A -> B -> A` |
| `E0507` | a tagged union's variant declares an explicit discriminant, which is assigned automatically |
| `E0508` | a tagged union's payload has no known size or a layout the emitted type cannot mirror |
| `E0509` | a variant construction passes the wrong number of arguments, or a payload of the wrong type |
| `E0510` | a match arm binds a payload for a variant that carries none |
| `E0511` | `return`, `break` or `continue` inside a `defer`/`errdefer`: the body runs while the enclosing block is being left |
| `E0512` | `throws` is not followed by an enum error type |
| `E0513` | `throws` on the entry-point function `main`: the C runtime calls it and expects its declared return type |
| `E0514` | `raise` used inside a function that does not declare `throws E` |
| `E0515` | `raise` argument is not exactly the function's declared error type |
| `E0516` | `try` used inside a function that does not declare `throws E` |
| `E0517` | `try` operand is not a call to a function that declares `throws E` |
| `E0518` | `try` propagates an error type that does not match the caller's declared `throws E` |
| `E0519` | `catch` operand is not a call to a function that declares `throws E` |
| `E0520` | `catch` handler does not produce the call's success type |
| `E0521` | a fallible call's outcome is used without `try` or `catch` |
| `E0522` | `raise` or a propagating `try` inside a `defer`/`errdefer`: the body runs while the enclosing block is being left |

## Static analyzer (`E05xx`, `W05xx`)

Errors:

| Code | Meaning |
| ---- | ------- |
| `E0501` | variable may be used before initialization |
| `E0502` | constant index or slice range out of bounds |
| `E0503` | provable division by zero |
| `E0504` | constant shift amount out of range |
| `E0505` | constant expression overflows its type |
| `E0506` | provable null pointer dereference |

Warnings:

| Code | Meaning |
| ---- | ------- |
| `W0501` | unreachable statement |
| `W0502` | condition/loop condition is always true or false |

## Backend (`E06xx`)

| Code | Meaning |
| ---- | ------- |
| `E0601` | internal: global has no resolved type |
| `E0602` | global initializer cannot be emitted as a constant |
| `E0603` | pointer difference on an element type without a known scalar size |
| `E0604` | callee has no function signature |
| `E0605` | internal: unsupported cast from the semantic layer |
| `E0606` | internal: expected an aggregate initializer |
| `E0607` | internal: a synthesized outcome transport could not be laid out or is missing |
| `E0541` | a `noreturn` function returns, raises, or may reach its end: it must never give control back to its caller |
| `E0543` | the `asm` template references operand `%N` with N at or past the statement's operand count |
| `E0544` | an `asm` operand's type or place is not allowed: outputs must be mutable non-bitfield lvalues of integer, pointer or boolean type, and an input with constraint `m` must be a pointer |
| `E0545` | an `asm` constraint is not valid: outside the target's vocabulary, an `i` operand that is not an integer literal, or an input-only class (`i`, `m`) in the output section |
| `E0546` | an `asm` clobber is not in the target's vocabulary — on x86_64: `memory`, `cc`, `flags`, the general-purpose registers at any width except the stack pointer, and `xmm0`–`xmm15` |
| `E0547` | `asm` on a target whose constraint table is not implemented — only x86_64 has one at first |
| `E0608` | internal: a layout query reached the backend for a type the frontend does not size |

`E0604` and `E0607` are user-facing only in the sense that they are reported as
`internal` rather than as source errors; reaching either indicates a compiler
bug for a program that passed sema and the analyzer. The same holds for the
other backend codes.
