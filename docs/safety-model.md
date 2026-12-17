# Kyn safety model (v0.1)

Kyn's safety philosophy is **Verifiable Safety**: report what can be proven at
compile time, keep runtime costs explicit, and never claim a check that does
not exist.

## 1. Profiles

`kync` and `kyn-build` accept four profiles:

| Profile   | Native flags | Static analyzer | Runtime checks |
| --------- | ------------ | --------------- | -------------- |
| `debug`   | `-O0 -g`     | always on       | always on      |
| `safe`    | `-O2`        | always on       | always on      |
| `release` | `-O3`        | always on       | always on      |
| `fast`    | `-O3`        | always on       | always on      |

Profiles control Clang optimization and explicitly select an LLVM-lowering
runtime-check policy. All implemented check categories are enabled in every
profile; no profile removes a check silently. The policy is passed from
`driver.Profile` through `driver.compile` into backend lowering. The remaining
unimplemented categories (for example checked initialization and
use-after-free) are not implied by this policy.

> A profile may change the cost of a check, or make it explicit, but no
> profile may silently remove a check that the language promises.

The intended profile distinction, if and when differing policies are added,
is:

- `debug`: all checks, no optimization, debug info.
- `safe`: all checks, optimization as permitted by LLVM.
- `release`: all checks, unless a check is documented as removable under a
  specific profile.
- `fast`: only checks required for defined behavior; any removal must be
  documented, opt-in and observable.

Until a differing policy is specified, implemented runtime checks are enabled
in every profile.

### 1.1 Runtime checks implemented today

The backend emits checks before the affected operation:

- Dynamic fixed-array and slice indexes are bounds-checked. An index below
  zero or at or above the array/slice length calls `llvm.trap()`.
- Subslice bounds (`base[start..]`, `base[..end]`, `base[start..end]`) are
  checked against the base length; invalid ranges trap. Full-range `base[..]`
  uses the base length directly without a redundant bounds branch.
- Integer addition, subtraction and multiplication trap on signed and unsigned
  overflow. Integer negation is checked as `0 - x`.
- Integer division and remainder check the divisor. A zero divisor traps.
- Signed integer division and remainder also trap on `INT_MIN / -1`, at every
  width from `i8` to `i128`. The check compares the left operand against the
  type's minimum, which is a property of the type and not of the value, so the
  widest type needs no special case in the lowering.
- Dynamic shift amounts are checked against the integer width. A negative or
  out-of-range amount traps.
- Dereferencing or slicing a pointer that is exactly `null` traps. This
  includes `*p`, `p->field`, `p[index]`, `p[..]` / `p[start..end]`, and
  `p as []T`. Provable null dereferences are diagnosed at compile time with
  `E0506`; variable provenance is not tracked yet, so dynamic null cases trap
  at runtime.

Traps use LLVM's `llvm.trap()` intrinsic, which lowers to a CPU trap and
terminates the process. There is no unwinding, recovery or handler in v0.1.
On Linux x86-64, the integration suite observes SIGILL and records the
process status as `132`.

## 2. Compile-time checks that are implemented

The static analyzer (`compiler/analyzer.zig`) runs after type checking and
before IR generation. A program with analyzer **errors** fails compilation.

### 2.1 Possibly uninitialized reads (`E0501`)

The analyzer tracks definite initialization per local symbol through
statements and branches:

- declarations with an initializer mark the symbol initialized;
- assignments mark the target initialized;
- after `if`/`else`, a symbol counts as initialized only if it is initialized
  on both paths;
- after a loop body, the state from before the loop is kept, because the body
  may execute zero times;
- function parameters are treated as initialized.

A read of a local that may be uninitialized is `E0501`. This is a conservative
may-analysis, not a proof of correctness. It intentionally does not attempt
interprocedural analysis, and it does not track initialization through
arbitrary pointer writes.

### 2.2 Provable division by zero (`E0503`)

If the right operand of `/` or `%` is a constant zero after literal decoding,
the expression is rejected.

### 2.3 Constant overflow (`E0505`)

For typed integer expressions whose operands are compile-time constants, the
analyzer computes the result in a wider integer and rejects it if it does not
fit the expression's type. Unary negation is checked the same way.

### 2.4 Shift range (`E0504`)

A constant shift amount outside `[0, bits)` for the left operand type is
rejected.

### 2.5 Constant array and slice bounds (`E0502`)

Indexing a fixed-size array with a constant index outside `[0, length)`,
indexing a slice with a negative constant index, or slicing with constant
invalid bounds (`start < 0`, `end < 0`, `start > end`, or a bound exceeding a
statically known array length) is rejected. Pointer indexing is not statically
bounded.

### 2.6 Unreachable statements (`W0501`)

Statements after a `return`, `break` or `continue` in the same block are
reported as warnings. Trivial empty statements are skipped. Warnings do not
fail compilation.

### 2.7 Constant conditions (`W0502`)

An `if` or `while` condition that folds to a constant boolean is reported as a
warning. It is not an error.

### 2.8 Provable null dereferences (`E0506`)

When the operand of a dereference, field access through a pointer, pointer
index, array-pointer slice, or array-pointer-to-slice cast can be proven to be
exactly `null` from the expression text, the compiler rejects the program.
Example: `*(null as *i32)` or `(null as *[4]i32)[..]`. The analysis does not
prove arbitrary runtime pointer provenance, but any pointer exactly `null` is
trapped dynamically when dereferenced or sliced.

### 2.9 Tagged unions (`E0507`–`E0510`)

A tagged union's tag is assigned, never declared (`E0507`), so two variants cannot
share a discriminant and every `match` arm is reachable for exactly one variant.
Construction checks the payload's arity and type (`E0509`); a payload that has no
known size is refused (`E0508`); binding a payload from a variant that carries none
is `E0510` rather than an uninitialized local.

**Reading the payload is checked by the tag, not by the type system.** The payload
union overlaps every variant's payload, so a program that reads `Rect`'s payload out
of a `Circle` value would reinterpret bytes. Kyn prevents that in exactly one way:
the only construct that exposes a payload is an arm, and an arm runs only when the
tag matches — which is the reason payload binding is part of `match` rather than a
cast or an accessor. What is **not** checked is a value whose tag the program wrote
directly, which is not expressible: there is no way to assign a tag, and a `union`
member written by hand is the separate, documented trust boundary of §3.

## 3. Checks that do not exist yet

The following are **not** checked at runtime or, in the dynamic case, at
compile time:

- pointer arithmetic bounds;
- dangling pointer and use-after-free;
- double free and leaks;
- pointer alignment;
- uninitialized reads that the conservative analysis cannot prove;
- data races;
- an `asm` template — that it assembles, that its clobbers are complete or
  accurate, that the instruction exists on the run-time CPU, and what the
  instructions do to memory, flags or control flow. This is unchecked **by
  decision** (`INLINE_ASSEMBLY_DESIGN.md` §7): the compiler checks the
  static rules only — syntax, lvalue and type rules, the target's
  constraint and clobber vocabularies (`E0543`–`E0547`) — and Kyn has no
  `unsafe` construct to wall the rest behind (design-principles §6). The
  user-facing description is `language-reference.md` §4.6;
- invalid pointer provenance after integer casts;
- a bitfield struct laid out beyond the documented C-compatible subset (widths
  summing to at most 8 bits, no non-bitfield member). The layout is deterministic
  and documented, but it is not claimed to match another compiler's, so a boundary
  that depends on it may disagree; `abi.md` §11 states the subset.
- an `align(N)` aggregate crossing the C boundary **by value** beyond the shapes
  `abi.md` §10.1 pins. The layout and the transport of a struct of scalars are
  measured and matched, and `abi/cabi_align_byval` echoes five of them through C
  in both directions; a shape the leaf walk cannot classify is still refused
  (`E0473`) rather than guessed.
- a promoted name reaching the wrong storage. Promotion is a lookup rule: a name
  resolves to a path of field indices, and the emitter walks exactly that path, so a
  promoted write lands in the anonymous member the name came from and leaves its
  siblings alone. A collision that would make two names reach the same storage is
  `E0493` at compile time, not a silent preference.
- reading a union member that is not the live one. A union's members overlap, so
  reading a different member reinterprets the same storage; the language has no
  tag and does not claim to track which member was written last. This is the one
  place Kyn knowingly permits a reinterpretation, and it is the same trust an
  `extern` call already implies.
- reading past the arguments a caller actually passed to a variadic function.
  `va_arg()` advances the same cursor C does, and neither language can know how
  many arguments arrived: the count is a convention (`printf`'s format string,
  a `count` parameter) that only the program knows. Retrieving more than were
  passed reads the register save area or the overflow area beyond what the
  caller wrote.

These are undefined behavior in v0.1. The compiler does not insert traps,
panic handlers, unwinding tables or a safety runtime. Programs that need these
guarantees must check explicitly:

```kyn
fn read(array: *const i32, length: usize, index: usize) i32 {
    if (index >= length) {
        return 0; // explicit bounds policy
    }
    return array[index];
}
```

## 4. Diagnostics and exit behavior

- Errors are printed to stderr as `path:line:column: error[CODE]: message`
  with a source excerpt and caret.
- Any error stops compilation before native code is produced.
- Warnings are printed but do not change the exit status.
- The compiler exits non-zero on diagnostics; `kync check` returns success only
  when no error was reported.
- Integration tests assert the exact diagnostic code for every negative case,
  so codes are part of the tested contract.

Diagnostic ranges:

| Range | Stage |
| ----- | ----- |
| `E01xx` | lexer |
| `E02xx` | parser |
| `E04xx` | name resolution and type checking |
| `E05xx` / `W05xx` | static analyzer errors / warnings |
| `E06xx` | compiler-internal backend errors |

## 5. Runtime-check policy and lowering

`driver.Profile.runtimeCheckPolicy()` explicitly selects the policy carried
through `driver.compile` into `llvm.Lowering`. The policy has separate switches
for bounds, integer overflow, division, shifts, and exact-null dereferences.
All four current profiles select all five categories:

| Profile | Bounds | Integer overflow | Division | Shifts | Exact-null dereference |
| ------- | ------ | ---------------- | -------- | ------ | ---------------------- |
| `debug` | enabled | enabled | enabled | enabled | enabled |
| `safe` | enabled | enabled | enabled | enabled | enabled |
| `release` | enabled | enabled | enabled | enabled | enabled |
| `fast` | enabled | enabled | enabled | enabled | enabled |

This is an explicit implementation of the existing contract, not a
profile-specific safety reduction. A future policy change requires a
documented language decision and profile regressions before any category can
be disabled.

Checks lower to branches and LLVM's `llvm.trap()` intrinsic, without hidden
unwinding through user frames. Runtime traps for integer addition,
bounds/subslice ranges, division, shifts, and exact-null dereferences are
exercised in all four profiles by the integration suite. Other operations
within those categories share the corresponding lowering helpers and broader
integration fixtures. Dereferencing a dangling, misaligned or wild non-null
pointer remains undefined behavior.

## 6. Verification strategy

- Unit tests cover the lexer, parser, type checker and analyzer directly.
- Integration tests compile, link and execute positive programs and compare
  exit status/stdout.
- Negative tests assert that a specific code is emitted for a specific invalid
  program.
- The four profiles are run on a representative executable and trap regressions
  for overflow, fixed-array bounds, slice bounds, division, shifts, exact-null
  dereference, and exact-null slice; each trap must retain the expected status.
- A hybrid Kyn + C + Zig project is built and executed, including an
  incremental no-op rebuild.
- CI runs formatting, build, unit tests and integration tests.

Passing tests demonstrate the covered behavior only. They are not a proof of
the absence of bugs, and they do not turn unchecked runtime operations into
safe ones.
