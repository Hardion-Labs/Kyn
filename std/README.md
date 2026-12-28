# Kyn standard library (planned)

This directory is the Kyn standard library. It is **small in v0.1**: the
first slice is `std/core/`, the freestanding-friendly part, and it is imported
with `import "…/std/core/mem.kyn";` like any other module.

## What exists

| Module | Contents | Failure behaviour |
| --- | --- | --- |
| `core/math.kyn` | `min_usize`, `max_usize`, `is_power_of_two`, `align_up`, `align_down`, `is_aligned`, `clamp_usize`, `saturating_add_usize`, `saturating_sub_usize`, `ilog2_usize`, `next_power_of_two_usize` | `align_up`, `align_down`, `ilog2_usize` and `next_power_of_two_usize` return `false` (and leave `*out` untouched) on invalid input or overflow; none trap |
| `core/mem.kyn` | `copy`, `fill`, `equal`, `zero`, `is_zero`, `compare` over byte slices | none: `copy` returns the number of bytes copied, `equal`/`is_zero` return `bool`, `compare` returns `-1`/`0`/`1` |
| `core/bytes.kyn` | `starts_with`, `ends_with`, `find_byte`, `find_last_byte`, `count_byte`, `contains_byte`, `find_bytes`, `contains_bytes`, `trim_left_byte`, `trim_right_byte`, `trim_byte` | `find_byte`, `find_last_byte` and `find_bytes` return `false` and leave `*out` untouched on a miss; the others return `bool`, `usize` or a subslice |
| `core/fmt.kyn` | `decimal_digits`, `hex_digits`, `bin_digits`, `format_u64`, `format_hex_u64`, `format_hex_upper_u64`, `format_bin_u64`, `format_i64`, `format_bool` | every `format_*` function returns `false` and writes nothing when the caller buffer is too short; `format_i64` handles `i64` min without overflow |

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

Not yet present: allocator interfaces, formatting beyond integer (`u64`/`i64` decimal, `u64` hex/binary) and `bool`, OS
abstractions, collections, and concurrency. Examples and tests that need the platform still
use `extern fn` declarations to call C functions such as `puts`, `malloc` and
`free`.
