# Architecture decisions

Decisions that constrain future increments. Each records *why*, so a later cycle
does not quietly reverse it. Long-form rationale lives in
[../continuity.md](../continuity.md); this is the short form.

## AD-1 — Errors are explicit return values, never an unwinder

`fn f(...) T throws E` fixes the error type in the signature. A fallible call is
compiler-internal transport that must be consumed by `try` or `catch` at the
place it happens. The transport is a synthesized `Ok(T)`/`Err(E)` aggregate laid
out by the ordinary aggregate rules and returned through the ordinary return
path. No exception tables, no unwind tables, no hidden global error slot, no
allocation.

Consequence: a trap is not an error. Overflow, division by zero, bounds and null
dereference stay traps and cannot be caught. Turning them into errors would be a
different language and would change the observable behaviour of existing code.

## AD-2 — A synthesized type table keys on structural identity, not address

`*Type` values are not canonical: `resolveType` allocates a fresh pointer, slice
or array type for every mention of its spelling. Only primitives, `StructInfo`
and `EnumInfo` have one object per declaration.

Consequence: any table keyed by `*Type` must use `Type.eql` for equality and
`types.structuralHash` for hashing. `std.AutoHashMap(K, V)` is only safe when
`K` is itself address-stable; for a struct of `*Type` it compares by address and
silently ignores `hash`/`eql` methods declared on the key. Use `std.HashMap` with
an explicit `Context`, as `OutcomeKeyContext` does.

## AD-3 — The C ABI is measured, never assumed

Every boundary class in the classifier was probed against Clang before it was
implemented, and each has an executable fixture that calls across the boundary in
both directions. An unmeasured layout is rejected (`E0473`) rather than lowered
with a guess.

Consequence: a new boundary shape (including a fallible one) starts with a
measurement, not with emitter code.

## AD-4 — One record, reconciled against the code

`docs/continuity.md` is the engineering record; `docs/development/` is an index
into it, not a second source of truth. Before closing a cycle, every claim in the
docs that the change contradicts is corrected in the same commit — the project
rule is that no milestone is complete until implementation, tests and
documentation agree. Several cycles have found stale "not implemented" claims
(§62, §66); treat a documentation claim as unverified until checked.

## AD-5 — Profile affects optimization only

`debug`, `safe`, `release` and `fast` change `-O` and nothing else. No
implemented check is removed by a profile, and adding a profile-specific
observable behaviour requires a language-level decision plus profile-specific
regressions. The suite runs the runtime-check fixtures under all four profiles.

## AD-6 — No hidden runtime

There is no `std` and no runtime support object linked into a program. Anything a
program needs it links or writes itself. A future `std` must stay optional and
must not introduce startup code, a global allocator or a panic handler that a
freestanding target cannot provide.

## AD-7 — Integration flows through `review`

Increments are developed on a session branch, validated, then integrated into
`review`; `main` is the validated release line and is promoted from `review` by
PR, then released from that exact `main` commit through
[../release-checklist.md](../release-checklist.md). Never release from `review`,
never `push --force`, never discard unrelated working-tree changes.

## AD-8 — One CLI parser, declared as a table

`kync` and `kyn-build` share `compiler/cli.zig` rather than each owning a loop.
A tool declares its accepted options as a `Spec` table and reads results by id;
the parser owns the scanning rules.

Options that neither tool writes are **rejected on purpose** and pinned by tests:
joined `--name=value`, joined `-ovalue`, and clustered `-vv`. Each would be a
second spelling to test for no benefit. Adding one is a deliberate change with
its own fixtures, not an accident of a shared parser.

Consequence: a new option is one table entry plus a mapping line, and the two
tools cannot drift apart in what they accept or in how they report a failure. A
usage failure always names the offending argument; a raw Zig error name is never
user-facing output.

## AD-9 — Inspection tools are libraries plus a thin command line

An inspection tool splits into a parser module (`tools/elf.zig`) that is pure
library code with its own unit tests, and a `main` that formats what the parser
returns. The reader never prints and the printer never parses.

Consequence: the next tool that needs the same model — the binary size analyzer
— imports the module instead of copying it. Tests for the parser run against a
byte-exact fixture in `zig build test`, independent of the command line.

A report of *totals* must have an accounting invariant, and that invariant must
be asserted. `kyn-elf`'s summary prints the ELF header, section contents, the
section header table and the leftover alignment, and the suite asserts that the
four add up to the file. The first version of that summary silently omitted 11
bytes of padding; a total that does not add up is worse than no total, because
it reads as authoritative.

## AD-10 — One entry point that delegates; no second implementation

A user-facing command may *compose* the tools but must not reimplement them.
`kyn` owns exactly two behaviours of its own (creating a project, removing
`build/`); everything else is delegated to the binary that already implements
it, resolved as a sibling of `kyn` and overridable by an environment variable.

Consequences:

- Streams are inherited, never captured and re-emitted. The delegate's output is
  the user's output, in the right order, in every redirection.
- The exit status is the delegate's. `kyn run` returns the program's status.
- Writers on `stdout`/`stderr` use `initStreaming`. These are streams shared
  with children; the positional mode's private offset is wrong for them, and it
  silently corrupts output whenever two processes write to the same redirected
  file.
- A command word that is not recognised is a usage error, never a positional.

## AD-11 — A fallible signature crosses C as its outcome aggregate

`extern`/`export fn ... throws E` does not get a C ABI of its own. The
synthesized outcome transport `{ u8 tag; union { Ok: T?; Err: E } }` is handed
to the aggregate classifier that already exists, measured against Clang for
`x86_64` Linux System V (`design-errors.md` §9, `abi.md` §12): an `i32` success
is one `i64`, a `void` success one `i16`, 16-byte outcomes are two registers, 24
bytes are `sret`. The alternative — a second classification rule or a dedicated
error-register convention — would have to be kept in step with the eightbyte
rules forever and would disagree with a C caller that simply writes the struct
out by hand.

Consequences accepted with it:

- Only the return changes; parameters are untouched.
- `main` stays infallible (`E0513`) because the C runtime calls it and reads its
  declared `i32`.
- A boundary function whose signature carries an aggregate cannot be used as a
  function value (`E0473`): a Kyn function pointer names the source signature,
  not the boundary transport, so an indirect call would pick the wrong
  convention. Direct calls are the supported form.

## AD-12 — The target matrix is part of the compiler, not a documentation note

`kync --target <triple>` accepts a triple only when `compiler/target.zig`'s
matrix says the compiler's layout model represents it — 64-bit little-endian
with 8-byte pointers. The model is fixed at compile time (`usize`/`isize` 64
bits, pointer and slice length in one 8-byte slot, little-endian bitfield
order), so a 32-bit or big-endian target would compile silently to the wrong
layout. The driver refuses those triples at option resolution with exit 2 and
the reason named, instead of lowering them and letting the assembler choose a
disagreeing layout.

Consequences accepted with it:

- A triple `std.Target.Query` parses but the matrix does not list is refused
  as "not in the target matrix". Default-accepting an unlisted triple would
  make the matrix advisory; adding a target is an explicit edit to the table
  and its unit test.
- Being in the matrix says only that the layout model holds. It does not claim
  a linking story, an executable, or a C aggregate ABI; the `x86_64-linux-gnu`
  System V classifier and `E0473` are unchanged.
- The matrix is the prerequisite recorded for freestanding `std`; it does not
  itself provide any `std` primitive.

## AD-13 — Freestanding `std` is Kyn modules with no runtime, and LLVM's memory calls are a documented contract

The first freestanding `std` slice is ordinary Kyn source under `std/core/`,
imported like any module. It has no runtime, no allocator, no global state and
no OS call, and every fallible function returns an explicit status. Nothing in
it needs an initialiser or a startup routine.

LLVM may lower a byte loop into `memset`, `memcpy`, `memmove` or `memcmp`. On
riscv64 the `fill` loop in `core/mem.kyn` does exactly that. Two options were
weighed:

- Suppress the loop idiom for freestanding targets. Rejected: it changes code
  generation for every freestanding module through a backend flag the language
  does not expose, and it still cannot promise that no other pass introduces
  the call.
- Accept those four functions as the only allowed undefined globals of a
  freestanding object, which C freestanding already requires the environment to
  provide. Chosen. `run.sh` enforces the set, so any other external reference
  fails the build.

Consequences accepted with it:

- A freestanding environment must provide the four functions before linking a
  Kyn object. This is documented in `abi.md` §8.2 and `std/README.md`.
- The C-free entry points are exported with fixed-size array pointers, because
  Kyn does not yet slice a raw pointer (`E0455`). Slices stay internal.

## AD-14 — A freestanding executable links with no start code and an explicit entry

A freestanding target means the program brings its own start code. `kync`
therefore links such an executable with `-nostdlib -static`, names the entry
with `-Wl,-e,<symbol>` (`_start` by default), and never adds `crt*.o`.

Consequences accepted with it:

- The target alone decides freestanding behaviour. There is no `--freestanding`
  or `--no-runtime` option: each would only restate the target, and the request
  asked for no redundant flags.
- The entry must be defined by the program. The linker only warns when a named
  entry is missing and still writes a binary, so `kync` checks the emitted IR for
  a `define` of the entry and refuses otherwise (exit 2).
- `--entry` and `--link-script` remain single-valued: an ordinary repeated
  option keeps its last value. Repeatable link inputs are opt-in through
  `Spec.repeatable` and are covered by AD-16 rather than changing these two
  options' meaning.
- Divergence is a property of the loop, not an annotation. A `while (true)` or
  `for (;;)` with no `break` that leaves it ends a function without `return`.
  This is the one piece of `noreturn` the language has, and no `noreturn` type
  is added in this increment.
- The LLVM bare-metal spelling `<arch>-unknown-none` is accepted and rewritten to
  Zig's `<arch>-freestanding`, because Zig does not parse the LLVM form.

## AD-15 — `noreturn` is a declaration attribute, not a type

- AD-14 recorded that divergence is a property of the loop and that no
  `noreturn` type is added. This increment keeps that decision: `noreturn`
  is a *modifier on a function declaration* — it has no type-level meaning,
  no implicit conversions, and no effect on values.
- The attribute does three things and nothing else: sema rejects a body
  that returns, raises, or may reach its end (`E0541`); the
  end-reachability analysis treats a call to a `noreturn` function as
  diverging (so a function may end on such a call, and `E0414` is
  satisfied by it); the back end prints the LLVM `noreturn` function
  attribute on the `define` and on any `declare`.
- C's `_Noreturn` and Zig's `noreturn` are both spellings of a
  declaration-level promise; Kyn takes the declaration-level meaning and
  keeps the type system out of it.

## AD-16 — Link inputs are ordered and the linker driver is explicit

The shared option parser keeps its simple default: an ordinary repeated value
option keeps the last value. A spec can opt into `repeatable = true`, which
collects every value in argv order and exposes them through `Parsed.valuesFor`.
A repeatable flag is rejected as a caller-table error. This is deliberately
opt-in so existing single-valued options do not change meaning.

`kync build` and `kync run` assemble with `--cc` and then link in a separate
invocation. `--lib` values are passed verbatim after the module's own object,
in argv order; they can name objects or archives, or supply `-L`/`-l` flags.
There is no implicit library discovery, allocation, or runtime. `--linker`
selects the link driver and defaults to `--cc`.

With the default driver, an explicit `--target` is forwarded to the link step
so a cross driver can select its libraries and sysroot. With an explicit
`--linker`, the driver owns target selection and `kync` does not forward
Clang's `-target`. The alternative of forwarding it to every driver was
rejected after GCC rejected that option; `-fuse-ld` was also rejected as a
mechanism because Zig 0.17.1's `zig cc` ignores it. A suitable cross driver
and sysroot are still required, and no cross-link or hardware claim follows
from this option alone.

`--entry` and `--link-script` stay single-valued. Freestanding support in
`kyn-build`, PIC/PIE, code-model control, and CPU feature flags remain separate
work.
