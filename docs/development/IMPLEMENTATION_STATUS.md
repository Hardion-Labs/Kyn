# Implementation status

Reconciled against the source tree, the test suites and `git log` on
2026-12-11 (branch `arena/0376a18d-kyn`, base `e6a5787`). Audited again on
2026-12-17 (branch `arena/332f8dda-kyn`, base `c900d2c`) — see
[PROJECT_ARCHITECTURE_AUDIT.md](PROJECT_ARCHITECTURE_AUDIT.md); no status
below changed, and the doc gates were re-run (36 files link-checked, 181
diagnostic codes covered). The unit/integration counts in §5 are the last
recorded execution (2026-12-11); they were not re-run in the audit
environment, which has no Zig toolchain.

Legend: `[DONE]` implemented and validated · `[PARTIAL]` incomplete ·
`[MISSING]` absent · `[BLOCKED]` depends on something absent ·
`[NEEDS_VALIDATION]` implemented without sufficient coverage.

This file is a claim about the code. Where it disagrees with the code, the code
wins; reconcile immediately. The long-form engineering record stays in
[../continuity.md](../continuity.md); this is the summary index.

## 1. Compiler and language

| Item | Status | Evidence |
| --- | --- | --- |
| Source manager, lexer, tokens, diagnostics with stable codes | `[DONE]` | `compiler/source.zig`, `lexer.zig`, `diagnostics.zig`; 171 documented codes checked in CI |
| Recursive-descent parser, AST, spans, recovery | `[DONE]` | `parser.zig`, `ast.zig`; parser unit tests |
| Name resolution, modules, relative imports, aliases, `private` | `[DONE]` | `sema.zig`; `modules/`, `module_*` fixtures |
| Type system: primitives, widths `uN`/`iN`, pointers, slices, arrays | `[DONE]` | `types.zig`; `structs`, `arrays`, `const_slices` fixtures |
| Aggregates: structs, unions, tagged unions, `packed`, `align(N)`, bitfields, anonymous members | `[DONE]` | §55–§58 in continuity; `anon_members`, `align_layout`, `bitfield_*`, `cabi_tagged_union` |
| Control flow: `if`, `while`, `for`, `match`, `break`, `continue` | `[DONE]` | `for_stmt`/`match_stmt` lowering; `defer`, `match` fixtures |
| `defer` | `[DONE]` | §63; per-block LIFO, `E0511` |
| Explicit errors: `throws E`, `raise`, `try`, `catch`, `errdefer` | `[DONE]` | §64 + §66; `errors_*` positive and `errors/` negative fixtures |
| Static analyzer (flow, definite assignment, terminators) | `[DONE]` | `analyzer.zig`; `E0501`–`E0506`, `W0501`, `W0502` |
| Typed CFG IR | `[DONE]` | `ir.zig`; every block terminates |
| LLVM textual backend | `[DONE]` | `backend/llvm.zig`; IR/obj emitted, executed by the suite |
| C ABI boundary classification (System V, x86_64 Linux, leaf model) | `[DONE]` | §32–§58; ~60 `cabi_*` fixtures |
| Variadics: `extern` out, `export` in with `va_arg()` | `[DONE]` | §40, §52; `cabi_variadic*` |
| First-class function values and indirect calls | `[DONE]` | §41; `errors_fn_ptr`, `cabi_function_pointer*` |
| Explicit code-generation targets (`--target`) | `[DONE]` | §39; `target.zig`; non-SysV targets reject aggregates (`E0473`) |
| Target matrix (LP64 little-endian only; ILP32, big-endian and wasm refused with the reason) | `[DONE]` | §75; `target.zig` (`matrix`, `matrixLookup`); `abi.md` §8.1; 3 unit tests + 4 integration checks |
| Fallible signatures at a C boundary | `[DONE]` | §74; `design-errors.md` §9, `abi.md` §12; `errors_cabi_fallible*` interop fixtures; only `main` rejected by `E0513` |
| Constant evaluation (typed, no LLVM): literals, unary, binary, shifts, casts, short-circuit, one evaluator for every consumer | `[DONE]` | `compiler/consteval.zig`; `Sema.evalConstInt` removed; overflow, division, shift and cast rules in `docs/constant-expressions.md`; `E0503`–`E0505` from the checker and the analyzer alike |
| `sizeof(T)`, `alignof(T)` | `[DONE]` for types | lowered to integer constants from the frontend layout model (`aggregateLayoutGuess` in `backend/llvm.zig`; dual LLVM-evaluator removed 2026-12-17, TD-2), `sizeof_*` checks; `E0528` (`E0608` internal backstop); no expression form |
| `offsetof(T, member)` (direct and promoted members) | `[DONE]` | byte offset from the layout walk (`Placed.byte_offset`), promoted members summed from the records at each level (`pathByteOffset`, TD-1 closed 2026-12-17 — a second cursor walk disagreed over shared bitfield units); constant in every position; clang differential `abi/layout_bitfield_offset`; `E0535`–`E0538` |
| `_Static_assert(cond, "msg");` (top level) | `[DONE]` | evaluated in sema, no IR; `E0531`–`E0534`; `layout_offsetof_static_assert` |
| `const` globals in constant expressions (on-demand, cached, cycles as `E0540`) | `[DONE]` | `errors/const_cycle_*`, `errors/const_dep_*`, `cases/const_chain_cross`, `cases/const_cross_module` |
| `_Static_assert` in a block | `[MISSING]` | not parsed |
| `usize` derived from the target width | `[MISSING]` | fixed at 64 bits; see `CONSTANT_EVALUATION_ROADMAP.md` §4 |
| Closures, lambdas | `[MISSING]` | needs an allocation/ownership story |
| Generics, traits, operator overloading | `[MISSING]` | out of scope for v0.1 |
| `switch`, `do`, `goto`, labels | `[MISSING]` | deliberately absent; `E0221` |

## 2. Tooling

| Item | Status | Evidence |
| --- | --- | --- |
| `kync` driver: `check`, `emit-llvm`, `emit-obj`, `build`, `run` | `[DONE]` | `compiler/main.zig`, `driver.zig` |
| `kyn-build` project builder, incremental stamps, header/import hashing | `[DONE]` | `build-system/main.zig`; `kyn+c+zig`, cache fixtures |
| Release packaging (tar/zip, Linux and Windows installers) | `[DONE]` | `packaging/`; §38, §42 |
| Release-readiness gate | `[DONE]` | `tools/release-check.sh` |
| Robustness/fuzz corpus | `[DONE]` | `tests/integration/robustness.py` (902 inputs) |
| ELF header/section/symbol inspection | `[DONE]` | `tools/elf.zig` (library, 11 tests) + `kyn-elf`; `docs/tools/elf.md`; `elf inspection` integration section |
| Binary size analyzer (per-symbol/per-section attribution) | `[DONE]` | `tools/size.zig` (library, 11 tests); `kyn-elf size\|size-json\|compare`; `kyn size [--compare]`; `docs/tools/elf.md` §3a |
| Project entry point (`kyn new/build/run/verify/inspect/clean`) | `[DONE]` | `tools/kyn.zig` + `tools/project.zig` (15 tests); `docs/tools/kyn.md`; `kyn entry point` integration section; shipped in release archives |
| Benchmark harness | `[DONE]` | `tools/bench.zig` (library, 12 tests); `kyn bench [--runs <n>]`; `docs/tools/kyn.md` §5b; `kyn entry point` integration section |
| GDB/OpenOCD integration, flashing | `[MISSING]` | not started |
| Project generator | `[DONE]` | `tools/project.zig`; `kyn new [--c] [--zig] [--lang c,zig]` scaffolds Kyn, C and Zig sources; `docs/tools/kyn.md` §3a |
| Shared option parser | `[DONE]` | `compiler/cli.zig`, exported as `kyn_compiler_frontend.cli`; used by both tools; 13 unit tests and a `command line` integration section |

## 3. Standard library and runtime

| Item | Status | Evidence |
| --- | --- | --- |
| `std/` | `[PARTIAL]` | `std/core` (`math`, `mem`, `bytes`, `fmt`) is the freestanding slice; no allocator, OS or collections yet. `fmt` covers `u64` decimal, lowercase/uppercase hex, binary, `i64` decimal (overflow-safe) and `bool`; verified by CI on `7cae864` (run `52412171012`, `Build and test` pass `2m39s`), including `core_exports.kyn` across `x86_64`, `aarch64` and `riscv64` freestanding |
| `runtime/` | `[MISSING]` | only a README describing intent; the language has no hidden runtime |

## 4. Firmware, drivers, HAL/BSP, SDK, RTOS

| Area | Status |
| --- | --- |
| Firmware (startup code, vector table, reset handler, memory init) | `[MISSING]` |
| MMIO / register access | `[MISSING]` |
| Drivers (GPIO, UART, SPI, I2C, PWM) | `[MISSING]` |
| HAL / BSP | `[MISSING]` |
| Device definitions, memory maps, linker-script generator | `[MISSING]` |
| Freestanding x86_64 executables | `[PARTIAL]` — `kync build --target x86_64-unknown-none` links a `_start` with `-nostdlib -static` and runs it on a Linux host (§79); `--entry`, `--link-script`. No intrinsics, volatile/atomics, interrupt ABI, `kyn-build` support, QEMU run |
| Atomic operations with memory orders (`atomic_load`, `atomic_store`, `atomic_exchange`, `atomic_compare_exchange`, `atomic_fetch_*`, `atomic_fence`) | `[IMPLEMENTED]` — integers up to 64 bits and pointers (fetch operations: integers only); orders checked per operation (`E0523`–`E0527`, including the compare-exchange failure rules: load ordering, never stronger than success); LLVM `load atomic`/`store atomic`/`atomicrmw`/`cmpxchg`/`fence`, relaxed fence emits no instruction; x86_64 `seq_cst` store checked as `xchg`, read-modify-write checked as `xchg`/locked instructions in `run.sh`; test-and-set/clear follow from exchange/store; no multi-thread run (language reference §5.12) |
| `*volatile T` pointers: reads, writes and compound assignment through `*p` | `[IMPLEMENTED]` — qualifier in the type (`E0497` for repeats), volatile `load`/`store` in LLVM IR, `volatile_pointer` case and IR check in `run.sh`; member, element and bitfield access through a volatile pointer are volatile; aggregate assignment lowers as one volatile store of the complete value with no read-back (`volatile_aggregate_assign` case, `run.sh` IR check and a `zig build test` IR test); forming a slice from volatile memory stays rejected (`E0499`, slicing and cast forms) (language reference §5.11) |
| `noreturn` function attribute (`noreturn fn`, combined with `extern`/`export` in either order) | `[IMPLEMENTED]` — keyword and grammar (either modifier order), `E0541` when the body returns, raises, or may reach its end; a call to a `noreturn` function ends the path it is on, so a function may end on the call with no `return` after it (the end-reachability analysis treats it as diverging, which also satisfies `E0414`); LLVM `noreturn` attribute emitted on both `define` and `declare`; positive case `noreturn.kyn` (exits 42) and IR checks in `run.sh` (language reference §3.3) |
| `section`, `callconv`, `inline`, `pure`/`const`, `alias`/`weak` function attributes | `[DEFINED-NOT-IMPLEMENTED]` — audit only (PROJECT_ARCHITECTURE_AUDIT.md §4); each needs a language decision before syntax |
| Inline assembly (`asm` statement) | `[IMPLEMENTED]` — x86_64 only: `asm` keyword and GNU-ordered statement grammar (empty-section rule), sema vocabulary checks (`E0543`–`E0547`), the `asm_call` IR instruction and `call ... asm sideeffect` emission for 0/1/N results with `+` emulated as a tied input; fixtures (round trip, `memory` clobber IR check, `cpuid` objdump check) and negative fixtures per diagnostic; design and contract at `docs/development/INLINE_ASSEMBLY_DESIGN.md` (§10 steps 1–5 complete) |
| RTOS integration | `[BLOCKED]` — needs bare-metal first |
| Debugging integration for embedded | `[MISSING]` |

None of the firmware, driver, SDK or RTOS areas claimed in the project brief has
any implementation yet. They are recorded here so that an increment cannot
silently claim one. The only machine-code target exercised today is
`x86_64-linux-gnu` behind the host toolchain.

## 5. Validation coverage

| Gate | Current |
| --- | --- |
| `zig fmt --check build.zig compiler build-system tools` | clean |
| `zig build test` | 224/224 (174 compiler + 50 tool tests) |
| `bash tests/integration/run.sh --no-build` | 371/0 (Debug and ReleaseSafe) |
| Diagnostic-documentation check | 163 codes |
| Documentation-link check | 36 Markdown files |
| Version metadata | `0.1.0-alpha.6` consistent |
| Robustness corpus | 902 inputs, deterministic |
| Cross-compilation | object generation verified for supported targets by `e_machine`/class; ILP32, big-endian, wasm and unlisted triples are refused; no emulator, so cross objects are inspected, not executed |
| Hardware | none available in this environment; every such test is unrun |
