# Implementation order

The queue, in the order the work should be taken. Selection rule: prefer the
smallest item that is technically unblocked, independently testable, and useful
to more than one area. Correctness and diagnostics outrank features.

## Now

1. **Validated error handling — landed.** `throws`/`raise`/`try`/`catch`/
   `errdefer` with the transport-identity and handler-typing fixes from §66.
   Awaiting review and merge to `review`.
2. **C representation for fallible signatures** — `design-errors.md` §8. It is
   the one part of that feature deliberately left out, and it gates `extern`/
   `export` interop for any API that can fail. It needs a measured Clang
   comparison before any compiler code, exactly as the ABI increments did.
3. **A reusable CLI argument parser** (`tools/` or a `compiler/cli.zig`). Both
   `kync` and `kyn-build` hand-roll theirs today; a shared one is small,
   dependency-free and testable in isolation. Natural first item in the
   "CLI and tools" area.
4. **ELF symbol/map inspection** — read `emit-obj` output and report section
   sizes and symbol sizes. Pure file parsing, no code generation, and it is the
   foundation for the binary-size analyzer.

## Next

5. Binary size analyzer on top of (4): per-symbol and per-section attribution.
6. Benchmark harness: repeated timed runs with a stable report format.
7. Project generator (`kync new`): a known-good skeleton for a single binary and
   for a `kyn-build` project.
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
