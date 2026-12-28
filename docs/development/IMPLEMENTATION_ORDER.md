# Implementation order

The queue, in the order the work should be taken. Selection rule: prefer the
smallest item that is technically unblocked, independently testable, and useful
to more than one area. Correctness and diagnostics outrank features.

## Now

0. **P0 layout centralization — done (2026-12-17)** (audit F-1/F-2, TD-1/TD-2
   closed): `pathByteOffset` reads the `Placed` records; `sizeof`/`alignof`/
   `offsetof` lower to frontend constants and the IR layout-query
   instructions are gone. Unit tests + `abi/layout_bitfield_offset` clang
   differential + static assertions; see `IMPLEMENTATION_LOG.md`.
   **Increment 2 — P0 target consistency** (TD-3) was not run: it needs a
   validatable 32-bit target and none exists here, so it stays queued behind
   a target rather than claimed. **Increment 3 — P1 volatile** (TD-4) is
   done (2026-12-17): aggregate assignment through a `*volatile T` lowers as
   one volatile store of the complete value with no read-back, and every
   slice formed from a volatile pointer is refused with `E0499` (slicing and
   cast forms); see `IMPLEMENTATION_LOG.md`.
   **Increment 4 — P1 atomics** (TD-5) is done (2026-12-17):
   `atomic_exchange`, `atomic_compare_exchange` (success/failure ordering
   rules), `atomic_fetch_*` and `atomic_fence` lower to
   `atomicrmw`/`cmpxchg`/`fence` with the requested orderings — never
   strengthened, never weakened; a relaxed fence emits no instruction; the
   x86_64 machine code is checked with `objdump`. See
   `IMPLEMENTATION_LOG.md`.
   **Increment 5 — function attributes (`noreturn` first)** is done
   (2026-12-17): the `noreturn` keyword and grammar (either modifier
   order), `E0541` for a body that returns, raises, or may reach its end,
   end-reachability that counts a `noreturn` call as diverging, and the
   LLVM `noreturn` attribute on `define` and `declare`. The remaining
   attributes (section, callconv, inline, intrinsics) are recorded as
   audit rows, not implemented. See `IMPLEMENTATION_LOG.md`.
   **Increment 6 — the inline-assembly design doc** is done (2026-12-17):
   `docs/development/INLINE_ASSEMBLY_DESIGN.md`, status **proposed**,
   resting on five executed measurements of this toolchain (clang's exact
   `call ... asm sideeffect` spellings for 0/1/N outputs, the GNU→LLVM
   template escaping rules, a hand-written `.ll` re-parsed and assembled,
   `objdump` confirmation of `nop`/`mov`/`cpuid`). Implementation follows
   §10 of that document as later increments — the doc lands **before any
   assembly code**, as required. Next in queue: **the review→main
   promotion (PR) and the §17 final report**; the inline-assembly
   implementation itself follows the design document's §10 afterwards.
1. **Validated error handling — landed and merged** (PRs #77, #78 → `review`).
   `throws`/`raise`/`try`/`catch`/`errdefer`, with the transport-identity and
   handler-typing fixes from §66.
2. **C representation for fallible signatures — done** (§74, `design-errors.md`
   §9, `abi.md` §12): measured against Clang first, then implemented. A fallible
   signature crosses C as the outcome transport classified by the existing
   eightbyte rules; `extern`/`export` accept `throws`, only `main` stays
   infallible (`E0513`). 3 sema tests + 2 C↔Kyn round-trip fixtures held at Debug
   and ReleaseSafe + 1 negative fixture.
3. **A reusable CLI argument parser — done** (§67, `compiler/cli.zig`, shared
   by both tools, 13 unit tests + 9 integration checks).
4. **ELF symbol/map inspection — done** (§68, `tools/elf.zig` + `kyn-elf`, 11
   unit tests + 10 integration checks, and a size summary that accounts for
   every byte of the file).

5. **Binary size analyzer — done** (§71): per-symbol and per-section
   attribution in `tools/size.zig`, surfaced as `kyn-elf size`, `size-json` and
   `compare`, and as `kyn size [--compare <old>]`. 11 unit tests + 11
   integration checks.

6. **Benchmark harness — done** (§72): repeated timed runs with a stable report
   format, `tools/bench.zig` on the statistics side and `kyn bench [--runs <n>]`
   on the command side. Wall and child CPU time, min/median/mean/max and spread.
   12 unit tests + 6 integration checks.

## Next
7. **Project generator — done** (§69, completed in §73): `kyn new` writes a
   `kyn.build` and `src/main.kyn` that `kyn-build` accepts and `kyn run`
   executes. `--c`, `--zig` and `--lang c,zig` scaffold a helper in that
   language, wire it into the build file and call it from the generated
   `main.kyn`; the generated project builds and runs as written. 15 unit tests
   for `project.zig`, 5 new integration checks.
8. Minimal freestanding `std` primitives — **first slice done** (§76,
   `std/core/`: `math` and `mem`, built for three freestanding targets with no
   undefined symbol beyond `memset`/`memcpy`/`memmove`/`memcmp`), and the
   second slice `core/bytes.kyn` (`starts_with`, `ends_with`, `find_byte`), and
   the third, `core/fmt.kyn` (`format_u64`, decimal into a caller buffer).
   Still open inside this item: formatting beyond decimal `u64`, and a
   documented startup contract. The OS-dependent pieces stay out of it by
   design.

9. **Freestanding x86_64 executables — partial** (§79, `abi.md` §8.3). Entry
   points, no implicit CRT, a linker script and the divergence rule for entry
   functions are in. Still open, in the order the bare-metal request lists them:
   repeated link inputs and linker choice, inline assembly, intrinsics,
   volatile/atomic access, interrupt and naked calling conventions, a kernel run
   in QEMU. QEMU is not installed in this environment and cannot be installed
   from the allowed hosts, so that last step is blocked.

10. **Constant evaluation, `offsetof`, `_Static_assert` — partial** (`CONSTANT_EVALUATION_ROADMAP.md`,
   `constant-expressions.md`). One typed evaluator for every consumer; `const` globals
   (on-demand, cached, cycles reported as `E0540`); promoted-member `offsetof`
   (x86_64 Linux, against clang); top-level `_Static_assert`. Still open:
   `_Static_assert` in a block, `sizeof` of an expression, and a target-derived
   `usize` (no 32-bit target can be validated here).

## Blocked

| Item | Blocked by |
| --- | --- |
| Bare-metal kernel run in QEMU | QEMU (not available here), a bootloader, inline asm |
| Firmware: startup, vector table, reset handler, memory init | bare-metal targets |
| MMIO / register access | freestanding `std` |
| GPIO/UART/SPI/I2C/PWM drivers | MMIO + HAL |
| HAL / BSP, device definitions, memory maps, linker-script generator | SDK skeleton after bare-metal |
| RTOS integration | drivers + timing primitives |
| Embedded debugging (GDB/OpenOCD, flashing) | ELF inspection (4) + bare-metal |
| Closures / lambdas | allocation and ownership model |
| Generics / traits / operator overloading | out of scope for v0.1 |

## Embedded and desktop plan (Phase 0 approved)

### Phase 1 — Shared base
1. Repeatable link inputs and linker selection in `kync` (depends on PR #125).
2. Explicit allocator interface (design in `ARCHITECTURE_DECISIONS.md` before code) and fixed-buffer allocator.
3. Minimal collections: dynamic vector (explicit allocator) and fixed-capacity ring buffer.

### Phase 2 — Embedded
1. Verify and implement freestanding linking for AArch64 and RISC-V 64 (before QEMU).
2. QEMU in GitHub Actions to run AArch64 and RISC-V 64 freestanding fixtures (TD-8).
3. 32-bit support: target-derived `usize`, layout, and aggregate C ABI (AAPCS) measured against `clang` (TD-3). First target: Cortex-M in QEMU.
4. `section`, interrupt `callconv`, `naked`, and required intrinsics (decision in `ARCHITECTURE_DECISIONS.md` first).
5. Startup, vector table, linker script, and MMIO access.
6. Freestanding support in `kyn-build`.
   - Acceptance: a UART + timer-interrupt example builds with `kyn-build` and passes in QEMU in CI.

### Phase 3 — Desktop
1. Hosted `std` outside `core/`: files, processes, time, and threads.
2. Windows x64 aggregate C ABI, measured against `clang` (AD-3).
3. Windows CI job that builds, links, and executes.
4. Thin bindings for a C windowing library (e.g. SDL), optional and outside `std/core`.
   - Acceptance: one program opens a window, handles events, and reads a file on Linux and Windows.

## Rule

One item per cycle. Do not start the next before the current one has passed its
gates, been documented, and been recorded in
[IMPLEMENTATION_LOG.md](IMPLEMENTATION_LOG.md).
