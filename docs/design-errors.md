# Design: explicit errors and error-only cleanup

**Status: implemented, and merged into `review` via PR #76.** This is the
language-level specification that increment followed. Every construct below is
accepted by the current compiler; the incremental fix-ups made after it landed
are recorded in [continuity.md](continuity.md) §66. The design keeps errors
explicit, uses Kyn's existing tagged-union representation, and introduces
no exception runtime or implicit allocation.

## 1. Design goals

1. A function's type states whether it can fail and which error type it returns.
2. A caller must explicitly propagate (`try`) or handle (`catch`) every error.
3. A successful value and a failure value are both ordinary typed data at the
   function boundary; no unwinder, hidden global error slot, or process-wide
   exception state is introduced.
4. `defer` continues to mean cleanup on every exit. `errdefer` is cleanup only
   when an error leaves its owning block while propagating out of the function.
5. The new representation reuses tagged unions and the existing explicit CFG;
   the first increment is internal-only and does not change the C ABI.

## 2. Surface syntax

A function that may fail declares `throws E` after its success return type,
where `E` is an enum type describing failures. The surface signature is
`fn f(...) T throws E`; this keeps error effects distinct from ordinary type
operators and is unambiguous for pointer, function, and aggregate return types:

```kyn
enum FileError: u8 {
    Missing,
    Denied,
}

fn open_config() *u8 throws FileError {
    let handle: *u8 = try_open();
    if (handle == null) {
        raise FileError.Missing;
    }
    return handle;
}

fn load_config() []const u8 throws FileError {
    let handle: *u8 = try open_config();
    return read_contents(handle);
}
```

The grammar extension is:

```ebnf
FunctionDecl   = "fn", Name, Parameters, ReturnType?, ThrowsClause?, Body ;
FunctionType   = "fn", "(", TypeList?, ")", ReturnType?, ThrowsClause? ;
ThrowsClause   = "throws", EnumType ;
RaiseStmt      = "raise", Expression, ";" ;
ErrDeferStmt   = "errdefer", Block ;
TryExpr        = "try", UnaryExpr ;
CatchExpr      = LogicalOr, ["catch", Identifier, "=>", CatchExpr] ;
```

The success return type may be `void`; the error type must resolve to an enum
(plain or payload-carrying). There is one `throws` clause per signature. Errors
are not a first-class return type expression: they cannot be parameters, locals,
fields, array elements, or globals. Errors cross a C boundary only as part of the
outcome transport of a `throws` signature (§9). Ordinary
function types and function-pointer types carry the `throws E` effect, so an
indirect call has the same checking rules as a direct call.

`raise expression;` exits the current function with an error of exactly type
`E`. It does not mean `panic`, and it is not an implicit conversion from a
success value. A normal `return expression;` in a `throws E` function returns its declared
success value; a bare `return;` is success only when that return type is `void`.

`try expression` evaluates a call to a `throws E` function exactly once. On
success it produces the declared success value. On failure it returns that same
`E` from the current function. The current function must itself declare
`throws E` with exactly the same error type; there is no implicit widening,
subtyping, or error-code remapping. `try` binds tighter than every binary
operator.

`expression catch name => handler` is the lowest-precedence expression form and
is right-associative. It also evaluates its operand exactly once. On
success it produces the contained `T` and does not evaluate `handler`. On failure
it binds the error payload to `name`, evaluates `handler`, and produces that
handler value. The handler must have type `T`, and its name is scoped only to the
handler expression. A handler may itself use `try` when its function is allowed
to propagate the same error type. Parentheses can be used to make the catch
operand boundary explicit.

For a `void` success return, the handler is a `void` expression. A handler that
needs several statements can call a helper; value-producing blocks are not
introduced by this design.

## 3. Error value and function semantics

The physical return value of a fallible call is represented as a synthesized
tagged union with two cases: `Ok(T)` and `Err(E)`. It is a compiler-created
representation, not a user-visible nominal enum or a storable source type. The
tag is compiler-controlled, and the payload uses the existing aggregate/tagged-
union layout rules. For `T = void`, `Ok` carries no meaningful payload. The
implementation must synthesize this representation once per structural `(T, E)`
pair and route layout and LLVM type emission through the existing type/layout
machinery rather than duplicating those rules.

A call to a `throws E` function produces this internal outcome value. Function
bodies construct `Ok(value)` for normal returns and `Err(value)` for `raise`.
`try` and `catch` inspect the tag and extract only the selected payload. No
payload is read before the tag is checked. The error payload is copied,
consistent with current `match` binding semantics.

Errors are explicit return values, not exceptions. Integer traps, null-dereference
traps, bounds traps, and other existing runtime checks remain traps; they do not
become catchable Kyn errors. `extern fn` and `export fn` may declare `throws E`;
their C representation is the synthesized outcome described in §9. The entry
point `main` may not: the C runtime calls it and expects its declared `i32`
return, so `main throws E` stays rejected (`E0513`).

## 9. C representation of a fallible signature

An `extern fn` or `export fn` that declares `throws E` crosses the C boundary as
the **synthesized outcome transport**, not as its declared success type. The
outcome `{ u8 tag; union { Ok: T?; Err: E } }` (with the `Ok` member omitted when
`T` is `void`) is an ordinary aggregate to the C ABI: it is laid out and
classified by the *existing* eightbyte-leaf classifier, with no fallible-specific
rule of its own. A C caller sees the same struct it would write by hand.

Measured against Clang 22.1.8 for `x86_64` Linux System V:

| Outcome shape (`T` / `E`) | size / align | payload offset | Clang signature | Kyn boundary signature |
| --- | --- | --- | --- | --- |
| `i32` / `u8` enum | 8 / 4 | 4 | returns `i64`, param `i64` | `i64` |
| `void` / `u8` enum | 2 / 1 | 1 | returns `i16`, param `i16` | `i16` |
| `i64` / `u8` enum | 16 / 8 | 8 | returns `{ i8, i64 }` | `{ i8, i64 }` |
| `f64` / `u8` enum | 16 / 8 | 8 | returns `{ i8, i64 }` | `{ i8, i64 }` |
| pointer / `u8` enum | 16 / 8 | 8 | returns `{ i8, ptr }` | `{ i8, i64 }` (same INTEGER register pair) |
| `{ i64, i64 }` / `u8` enum | 24 / 8 | — | `sret` / by memory | `sret` / by memory |

The rule, stated once:

- The boundary return type is `fd.outcome_ty` when the function declares
  `throws`, and the declared success type otherwise. `createFunction`, the
  boundary `return`/`raise`/`try` exits and the boundary call site all classify
  that same type, so a declaration and its call never disagree.
- Everything the existing classifier already states applies unchanged: a
  16-byte-or-smaller outcome whose eightbytes hold data travels in one or two
  registers, an eightbyte holding only trailing padding is dropped, an outcome
  larger than 16 bytes travels by hidden `sret`/`byval` pointer, and a target
  that is not `x86_64` Linux rejects the aggregate boundary (`E0473`).
- A parameter list is unaffected: a fallible signature only changes the return.
- The outcome's type is the *interned* transport for the structural `(T, E)`
  pair, so a C prototype written out by hand must match that pair's shape.
- If the outcome has no classifiable C representation (its leaves cannot be
  collected, as for a struct wrapping a slice), the boundary is rejected with
  `E0473` exactly as an infallible return of that shape is today.
- `main` remains infallible (`E0513`): the C runtime calls it and reads an `i32`
  from it, not an outcome.
- One known IR-fidelity gap is not part of this rule: for an eightbyte whose
  merged leaves include a pointer, Clang can spell the register `ptr` where Kyn
  spells it `i64` (for example `union { void *p; double d }`). Both occupy the
  same INTEGER register under SysV, so the machine calling convention agrees and
  the value crosses intact; the difference is only in the emitted IR type and is
  a pre-existing classification detail, not a fallible-boundary one.

## 4. `defer` and `errdefer`

Both forms register a block in the current lexical block when execution reaches
the statement. A block not entered registers nothing. Cleanup is LIFO, and nested
blocks unwind innermost-first.

| Exit from the owning block | `defer` | `errdefer` |
| --- | --- | --- |
| Fall through, `return` success, `break`, or `continue` | Run | Disarm without running |
| `raise`, or a `try` that propagates an error out of the function | Run | Run |
| Error consumed by a `catch` in the same function | No function exit; normal lexical rules apply | No error cleanup is triggered by the handled error |

The active cleanup entries from `defer` and `errdefer` share one registration
order. On an error exit, both kinds run in reverse registration order; on a
non-error exit, only `defer` entries run, in the same reverse order. An `errdefer`
whose lexical block finishes normally is disarmed there and cannot run on a later
error outside that block. A loop-body registration is re-armed each time that
body executes, just as `defer` is today.

A cleanup body cannot itself leave control flow: `return`, `break`, `continue`,
`raise`, and an error-propagating `try` are rejected. This avoids re-entering an
unwind already in progress. A cleanup may call a fallible function only if it
handles that outcome locally with `catch`; it may not silently propagate it.

The return/raise value is fully evaluated and captured before cleanup starts.
Cleanup mutations therefore cannot change the value already selected for the
function's outcome. If an `errdefer` mutates the stored error payload, that
mutation likewise cannot replace the error value being returned.

## 5. Static rules and diagnostics

The implementation must allocate new diagnostic codes only after checking the
existing `compiler/diagnostics.zig` table and `docs/diagnostics.md`; code ranges
are not assumed free. At minimum, semantic errors must distinguish:

- malformed `throws E`, non-enum `E`, and use outside a function signature;
- `raise` outside a fallible function or with the wrong error type;
- `try` on a non-error expression, `try` outside a fallible function, or a
  propagated error type incompatible with the caller's `E`;
- `catch` on a non-error expression or a handler whose type differs from `T`;
- a fallible entry point (`main throws E`, `E0513`);
- control-flow exits or error propagation from either cleanup kind.

`try` is a conditional control-flow exit, not an unconditional terminator. The
static analyzer must merge the success continuation and the error-return path;
it must not mark following statements unreachable merely because `try` appears.
The catch handler and success expression are separate paths, so definite
assignment facts after a catch expression may retain only facts valid on both.

## 6. Mapping onto the existing compiler

The current compiler has a hand-written recursive-descent parser and tagged AST
(`compiler/ast.zig`), type resolution and semantic checks in `compiler/sema.zig`,
a typed basic-block CFG in `compiler/ir.zig`, and a textual LLVM emitter in
`compiler/backend/llvm.zig`. `match` and tagged unions already establish the
relevant payload/tag rules. `defer` is represented as a statement; lowering keeps
per-block `DeferScope` stacks and explicitly emits cleanup before `return`,
`break`, and `continue`.

The implementation should follow this order:

1. **AST/parser:** add the `throws E` signature clause, `raise`, `errdefer`,
   `try`, and `catch`; preserve spans and parser recovery. Add parser tests before
   semantic work.
2. **Types/sema:** record the optional error effect on declarations and function
   types; represent the synthesized outcome transport; validate enum error types,
   return/raise rules, exact error-type compatibility, direct and indirect calls,
   and rejection of a fallible entry point. Bind the catch name only in its handler.
3. **Typed CFG IR:** express outcome construction, tag tests, payload extraction,
   and error-return edges with explicit blocks and ordinary aggregate operations.
   Do not add an exception/unwinder instruction or weaken the invariant that
   every block has a terminator.
4. **LLVM backend:** emit the synthesized outcome layout, branch on its tag for
   `try`/`catch`, and return the correct outcome. Extend cleanup scopes with an
   exit reason so the same LIFO stack can run `defer` on every exit and
   `errdefer` only on error exits. Capture the outcome before cleanup.
5. **Analyzer/tests/docs:** model both control-flow paths, then add unit and
   executable integration fixtures in Debug and ReleaseSafe. Update the grammar,
   reference, type-system, safety, memory, ABI, roadmap, diagnostics, README and
   continuity records only as the implementation is validated.

The main implementation risk is cleanup ownership: an error must run every
active scope's error cleanups exactly once, while a handled error must run none
of them merely because it occurred. The lowerer must preserve the current
per-iteration behavior of `defer` and distinguish normal, loop-jump, and error
unwinds without clearing a lexical registration that is re-used by another loop
iteration.

## 7. Required regression matrix

- successful and failing functions returning scalar, aggregate, pointer, and
  `void` success values;
- `raise` with plain and payload enum variants; exact error type checks;
- direct and indirect fallible calls;
- `try` success, `try` propagation, nested propagation through multiple
  functions, and incompatible/missing caller error types;
- `catch` success bypass, error handler execution, handler-local binding scope,
  handler type mismatch, and a handler that itself propagates;
- normal `defer` on success and failure; `errdefer` only on errors; both together
  in a single LIFO registration order;
- errors caught locally do not trigger function error cleanup; errors raised or
  propagated do trigger it exactly once;
- inner-block `errdefer` is disarmed when the block falls through; loop-body
  cleanup repeats per iteration; cleanup order and captured return/error values;
- rejection of cleanup-body `return`/loop jumps/`raise`/propagating `try`;
- all existing `defer`, tagged-union, function-pointer, and ABI fixtures remain
  unchanged and pass.

## 8. Explicit non-goals for the first increment

- C ABI interoperability for fallible functions — answered by §9, which landed
  as its own increment;
- automatic conversion between error enums or inferred error sets;
- implicit error propagation from a call (every use must choose `try` or
  `catch`);
- exceptions, stack unwinding, panic recovery, or conversion of existing runtime
  traps into errors;
- value-producing blocks, `finally`, or destructors;
- storing the synthesized outcome transport as a general-purpose source value
  outside function return/call flow.
