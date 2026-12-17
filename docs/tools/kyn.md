# `kyn` — the project entry point

`kyn` is the command a Kyn user types. It answers "how do I start, build and
run a Kyn project" without mentioning build-tree paths, `emit-llvm` or any
external tool.

```bash
kyn new hello        # create ./hello with kyn.build and src/main.kyn
kyn new mix --c --zig   # also scaffold src/math.c and zig/math.zig
cd hello
kyn build            # build the project
kyn run              # build and run it
kyn verify           # type-check every listed source
kyn inspect          # sections, symbols and sizes of the binary
kyn size             # attribute the binary's bytes to symbols
kyn size --compare build/entry/entry   # what changed since that build
kyn clean            # remove build/
kyn help             # everything, with `kyn help all` for the full list
```

## 1. Why it exists

The toolchain already had `kync` (compile one file) and `kyn-build` (build a
project from `kyn.build`). Neither was the way in. The documented path was

```bash
./zig-out/bin/kync build examples/hello.kyn -o /tmp/kyn-hello
```

which names a directory inside the build tree and puts `emit-llvm` next to
`build` in the same help text, as if emitting LLVM IR were something a Kyn
programmer does on a normal day. There was also no way at all to create a
project: `examples/hybrid` existed, and a new user was expected to reproduce it
by hand.

`kyn` fixes that, and it is deliberately thin. It contains no compilation logic,
no argument translation that changes meaning, and no second definition of any
behaviour. Each command finds the tool that already implements the behaviour and
runs it:

| `kyn` command | Delegates to |
|:---|:---|
| `new` | `kyn` itself — writes the two template files |
| `build` | `kyn-build` |
| `run` | `kyn-build`, then the built program |
| `verify` | `kync check`, once per listed source |
| `inspect` | `kyn-elf` |
| `size` | `kyn-elf size`, or `kyn-elf compare` with `--compare` |
| `bench` | nothing — runs the artifact itself and times it |
| `clean` | `kyn` itself — removes `build/` |
| `check`, `emit-llvm`, `emit-obj` | `kync`, unchanged |

The compiler commands stay reachable because the build system itself calls them
and because a single-file diagnostic view is sometimes exactly what is wanted.
Hiding them would not remove them; it would only make them undiscoverable.

## 2. Finding the project

`kyn.build` is searched for in the current directory and each parent, up to 64
levels. That is what makes `kyn run` usable from `src/` or from an editor's
working directory.

An explicit `--file` is different: it is used exactly as given and never
searched for, so pointing at a missing file reports *that*, instead of silently
finding a different project further up the tree and building the wrong thing.

Outside a project the message says how to start one rather than surfacing a
filesystem error:

```
$ kyn build
kyn: no kyn.build here or in any parent directory

Run `kyn new <name>` to create a project.
```

## 3. `kyn new` output

```
$ kyn new hello
  created /work/hello/kyn.build
  created /work/hello/src/main.kyn

Next:
  cd hello
  kyn run
```

The generated `kyn.build` is ordinary, and it is the format `kyn-build` already
accepts:

```
// Build file for the "hello" project.

project "hello"

target "hello" {
    kind: "exe"
    sources: ["src/main.kyn"]
    profile: "safe"
}
```

Running `kyn new` again keeps existing files and says so; `--overwrite`
replaces them. A name is validated as a plain identifier (letters, digits, `_`
and `-`, not starting with `-` or `.`) so that the generated build file is
always expressible in the format and a name can never be re-read as an option.

### 3a. Scaffolding C and Zig helpers

`kyn-build` has always accepted `c_sources` and `zig_sources` in a target —
`examples/hybrid` proves it — but the generator had no way to ask for them.
`--c`, `--zig` and `--lang c,zig` add them:

```
$ kyn new mix --c --zig
  created /work/mix/kyn.build
  created /work/mix/src/main.kyn
  created /work/mix/src/math.c
  created /work/mix/zig/math.zig
```

Produces:

```
// Build file for the "mix" project.

project "mix"

target "mix" {
    kind: "exe"
    sources: ["src/main.kyn"]
    c_sources: ["src/math.c"]
    zig_sources: ["zig/math.zig"]
    profile: "safe"
}
```

```
// The entry point `kyn run` builds and executes.
extern fn puts(s: *const u8) i32;
extern fn c_add(a: i32, b: i32) i32;
extern fn zig_mul(a: i32, b: i32) i32;

fn main() i32 {
    puts("Hello from Kyn!");
    return c_add(2, 3) + zig_mul(4, 5);
}
```

The generated project **builds and runs as written**: `kyn run` prints
`Hello from Kyn!` and exits 25. That is the part worth testing, and the
integration suite does exactly that — the exit status is the assertion, because
it proves the declarations, the exports, the link and the call all match.

Details that follow from keeping the project valid:

- **A source line is emitted only when its source is written.** A build file
  naming a file that does not exist fails at build time, so the two are produced
  together and never independently.
- **A declaration is emitted only when its helper exists.** Otherwise the
  generated `main.kyn` would not compile.
- **The conventions follow `examples/hybrid`**: `src/math.c` defines a plain C
  function; `zig/math.zig` uses `export fn` so the symbol is visible to the
  linker; Kyn declares both `extern` in `src/main.kyn`.
- **The plain `kyn new` output is byte-for-byte unchanged.** Adding an option
  must not change what the command produced before it existed.
- **A repeated language collapses to one**: `--c --lang c` is `--c`, not two
  copies of `src/math.c`. An unknown language is a usage error with exit 2.
- **`zig/` is created before its file is written.** It has no sibling next to
  `src/`, so writing the file first would fail.

## 4. Delegation rules

- **Resolution.** The delegate is looked up next to the `kyn` binary, so an
  unpacked or installed prefix works without touching `PATH`; otherwise the bare
  name is used and the operating system's `PATH` lookup applies. `KYNC`,
  `KYN_BUILD` and `KYN_ELF` override it.
- **Streams are inherited, never captured.** The program, `kyn-build` and
  `kync` write to the descriptors `kyn` itself holds. `kyn run -- args` therefore
  behaves exactly like running the binary, and `kyn build > log` writes the whole
  log.
- **Exit status is the delegate's.** `kyn run` exits with the program's status,
  `kyn build` with `kyn-build`'s, `kyn check` with `kync`'s. Usage errors are
  `2`; a failed check or build is not remapped.
- **Nothing is printed before a delegate runs.** See §5: it is not a style
  preference, it is what makes redirected output correct.

## 5. Two defects found by running it

Both were found by executing the tool, and both would have shipped:

**1. An unknown command silently succeeded.** `kyn frobnicate` exited 0,
because a first word that is not a command fell through to the positional list.
A typo must never be the one case that succeeds. It is now a usage error:
`kyn: unknown command 'frobnicate'`, exit `2`.

**2. Redirected output was corrupted.** `kyn build > log` wrote

```
  entry2: buildi
```

— the delegate's line cut off mid-word. The cause is the `File.Writer` mode in
this Zig: `Writer.init` is *positional*, it writes with `pwrite` at its own
tracked offset instead of advancing the shared file offset. On a terminal the
offset is ignored, so the bug is invisible; on a redirected file, a parent and a
child each writing with their own offset overwrite each other. Two changes fixed
it:

- the toolchain's writers were switched to `initStreaming` (compiler, build
  system and both other tools), because `stdout` and `stderr` are streams and
  are shared with child processes;
- `kyn` writes its own lines *after* a delegate exits, never before.

The second change is what `kyn` can do from its side; the first is a fix to the
tools themselves, and it is what makes `tool-a > f; tool-b >> f` correct rather
than corrupting.

## 5a. `kyn size`

`inspect` answers "what is in this binary"; `size` answers "**what is it made of,
and what changed**". It resolves the project and artifact exactly as `inspect`
does — one resolution path, two views — and then delegates:

| Invocation | Runs |
|:---|:---|
| `kyn size` | `kyn-elf size <artifact>` |
| `kyn size --compare <old>` | `kyn-elf compare <old> <artifact>` |

The attribution itself lives in `tools/size.zig` and is described in
[`elf.md`](elf.md) §3a. What matters here is the plumbing decision: the artifact
is resolved once, in the same place as for `inspect`, so the two commands cannot
disagree about *which* binary they are describing.

`--compare` is rejected on every other command rather than accepted and ignored.
An option that is silently dropped is how a user comes to believe a build was
compared when it was not.

## 5b. `kyn bench`

`inspect` and `size` describe a binary; `bench` runs it. The build is *not*
timed: including compilation would answer "how long does it take to build and
run", a much less stable question, and would bury the program's cost in the
linker's.

```
$ kyn bench
Bench: bp (10 runs)
  wall    min     1.050 ms  median     1.081 ms  mean     1.118 ms  max     1.255 ms
  cpu     min     0.884 ms  median     0.921 ms
  spread  0.204 ms (18% of median)
```

The report is a distribution because a single timing is almost never the answer
to a performance question. Three numbers do the work:

- **`min`** is the closest thing to the cost of the work: it is the run where
  nothing else interfered.
- **`median`** is what a typical run costs, and it does not move when one run is
  preempted — which is exactly why it is printed next to `mean`, which does.
- **`spread`**, as a percentage of the median, says how much the machine
  interfered. A large spread means the numbers describe the environment more
  than the program, and a performance claim based on them is not worth much.

`cpu` is the child's own user + system time from `wait4`'s `rusage`, printed
where the platform reports it. Wall time includes time the process was not
running; CPU time does not. Seeing them diverge is how a noisy machine becomes
visible instead of merely disappointing. Where the platform does not report it,
the line says `unavailable` — never `0`, which would read as "this program used
no CPU".

Two refusals, both deliberate:

- **A failing run is not a measurement.** If the program exits non-zero or dies
  on a signal, `bench` stops and says so, because timing it would report the
  cost of dying.
- **`--runs` is bounded** (default 10, maximum 10000). A bare `kyn bench` is
  useful and quick; a longer measurement than that is a soak test, not a bench.

The program's stdout is discarded for the duration of the run: it is not the
measurement, and a chatty program would bury the report. `kyn run` remains the
command that shows output.

## 6. Layout and tests

| Path | Contents |
|:---|:---|
| `tools/kyn.zig` | The command line, delegation and project commands. |
| `tools/project.zig` | Finding, reading and creating projects, including the language templates: 15 unit tests. |
| `tools/bench.zig` | The timing model: statistics, unit scaling and the report. No clock reads and no spawning, which is what makes it testable. 12 unit tests. |

**Unit (`tools/project.zig`, 15 tests, part of `zig build test`).** Project name
and every target name; comments after a name (and `#` inside a name); keyword
matching on word boundaries so `projects` is not `project`; refusal of a file
with no name, no targets or an unquoted name; name validation; the source list
(only `sources`, never `c_sources`/`zig_sources`); the template round-trips
through the reader and lists exactly one source; creation writes both files and
reports them, and a second run keeps them; finding walks upwards, finds nothing
at the root, and never searches for an explicit `--file`. Four more cover the language
templates: the plain `kyn.build` gaining no source line while the language one
gains exactly the right two (and still parsing), the Kyn source declaring a
helper only when its source exists and never returning 0 alongside a call, the
helper bodies using `export fn`/plain definitions and paths matching the build
file, and `create` writing all four files, creating `zig/`, keeping them on a
second run.

**Unit (`tools/bench.zig`, 12 tests, part of `zig build test`).** Because the
module takes samples rather than reading a clock, every statistic is tested
exactly: min/median/mean/spread from unsorted input, the median staying put
while the mean moves under one outlier, CPU statistics computed only from
samples that carried CPU time and staying `null` (not zero) when none did, a
single sample having no spread, an empty batch being an error rather than a zero
report, the caller's run order surviving untouched, unit scaling and boundary
selection, and the report shape including the `unavailable` CPU line.

**Integration (`tests/integration/run.sh`, section `kyn entry point`).** Drives the real tools exactly as a user would, in a temporary
directory: create, build (artifact exists and both streams are checked), run,
exit-status propagation (`return 7` → `kyn run` exits 7), argument forwarding
(`argc=3` for two arguments), verify, inspect, finding the project from `src/`,
clean (removes `build/` only), unknown command (exit 2), invalid project name
(exit 2), the no-project message, the compiler diagnostic on a broken source,
and `kyn check` still passing through to `kync`. Three further checks cover
`kyn size`: that it attributes the linked artifact and names it, that
`--compare` against a copy of the same artifact reports no change, and that
`--compare` on another command is refused with exit 2. Six more cover `kyn
bench`: the reported run count matching `--runs`, the distribution lines being
present, `--runs 0` and `--runs nope` rejected with exit 2, `--runs` refused
outside `bench`, and a program that exits 5 refused rather than timed. Five
more cover the generator: `--c --zig` scaffolding and wiring both helpers, that
project building and returning **25**, a repeated language collapsing to one,
the plain generator staying single-language, and an unknown language refused
with exit 2.

## 7. Limitations

- No dependency resolution, no lockfile, no package fetching.
- `kyn run` runs the first target's artifact when `--target` is omitted; a
  project with several `exe` targets needs `--target`.
- `verify` checks the files listed in `sources`; it does not discover sources by
  scanning the tree.
- `kyn new` writes one `exe` target and, with `--c`/`--zig`/`--lang`, one
  helper source per language. It does not scaffold `include/` directories,
  libraries, `sharedlib` or `staticlib` targets, or more than one Kyn source.
- No `kyn add`/`kyn remove`; the build file is edited by hand.
- `kyn size --compare` takes one previous artifact. There is no baseline file,
  no history and no growth threshold.
- `kyn bench` measures wall and CPU time of the artifact as a whole. It does not
  profile inside the program, and it keeps no history: comparing two builds
  means running `bench` twice and reading the numbers.
- `kyn bench` discards the program's stdout for the run. A benchmark whose
  program must write output to make progress would need that changed.
