# Kyn standard library (planned)

This directory is the Kyn standard library. It is **small in v0.1**: the
first slice is `std/core/`, the freestanding-friendly part, and it is imported
with `import "…/std/core/mem.kyn";` like any other module.

## What exists

| Module | Contents | Failure behaviour |
| --- | --- | --- |
| `core/math.kyn` | `min_usize`, `max_usize`, `is_power_of_two`, `align_up` | `align_up` returns `false` (and leaves `*out` untouched) for a non-power-of-two alignment or a result that would overflow `usize`; it never traps |
| `core/mem.kyn` | `copy`, `fill`, `equal` over byte slices | none: `copy` returns the number of bytes copied, `equal` returns `bool` |
| `core/bytes.kyn` | `starts_with`, `ends_with`, `find_byte` | `find_byte` returns `false` and leaves `*out` untouched on a miss; the others return `bool` |
| `core/fmt.kyn` | `decimal_digits`, `format_u64` (decimal into a caller buffer) | `format_u64` returns `false` and writes nothing when the buffer is too short |

Every function is pure: no allocation, no global state, no OS call. The
contract of each one is written in its source comment.

## Freestanding contract

`tests/integration/freestanding/core_exports.kyn` compiles `core/` for
`x86_64-`, `aarch64-` and `riscv64-freestanding`. A freestanding object may
reference exactly four undefined functions, the ones a freestanding environment
must provide: `memset`, `memcpy`, `memmove` and `memcmp`. LLVM can introduce
them from a byte loop (riscv64's `fill` becomes a `memset` call). Any other
undefined global is a bug, and `run.sh` fails on it.


Planned scope, once modules and packages exist:

- core scalar and memory utilities;
- allocator interfaces (explicit, no implicit allocation);
- byte and string utilities;
- OS abstractions for files, processes and time;
- collections with explicit allocation policies;
- formatting without hidden allocation;
- optional concurrency primitives built on documented atomics.

Design constraints:

1. No hidden allocation, hidden global state or hidden synchronization.
2. Every fallible operation returns an explicit status/error value.
3. No dependency on a garbage collector.
4. Freestanding-friendly pieces must be separable from OS-dependent pieces.
5. API documentation must state allocation and failure behavior per function.

Not yet present: allocator interfaces, formatting beyond decimal `u64`, OS
abstractions, collections, and concurrency. Examples and tests that need the platform still
use `extern fn` declarations to call C functions such as `puts`, `malloc` and
`free`.
