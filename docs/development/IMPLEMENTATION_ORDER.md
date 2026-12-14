# Implementation order

The queue, in the order the work should be taken. Selection rule: prefer the
smallest item that is technically unblocked, independently testable, and useful
to more than one area. Correctness and diagnostics outrank features.

## Now

1. **Validated error handling — landed and merged** (PRs #77, #78 → `review`).
   `throws`/`raise`/`try`/`catch`/`errdefer`, with the transport-identity and
   handler-typing fixes from §66.
2. **C representation for fallible signatures** — `design-errors.md` §8. It is
   the one part of that feature deliberately left out, and it gates `extern`/
   `export` interop for any API that can fail. It needs a measured Clang
   comparison before any compiler code, exactly as the ABI increments did.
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
8. Minimal freestanding `std` primitives — only after the target matrix exists.

## Blocked

| Item | Blocked by |
| --- | --- |
| Bare-metal / freestanding targets | target matrix, `std`, linking story |
| Firmware: startup, vector table, reset handler, memory init | bare-metal targets |
| MMIO / register access | freestanding `std` |
| GPIO/UART/SPI/I2C/PWM drivers | MMIO + HAL |
| HAL / BSP, device definitions, memory maps, linker-script generator | SDK skeleton after bare-metal |
| RTOS integration | drivers + timing primitives |
| Embedded debugging (GDB/OpenOCD, flashing) | ELF inspection (4) + bare-metal |
| Closures / lambdas | allocation and ownership model |
| Generics / traits / operator overloading | out of scope for v0.1 |

## Rule

One item per cycle. Do not start the next before the current one has passed its
gates, been documented, and been recorded in
[IMPLEMENTATION_LOG.md](IMPLEMENTATION_LOG.md).
