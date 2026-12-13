# `kyn-elf` — object inspection

`kyn-elf` reports what an ELF64 object or executable contains, how big each part
is, and — with `size` — **which symbol those bytes belong to**. It is the base
the binary size analyzer is built on: `size`, `size-json` and `compare` are that
analyzer (§71).

## 1. Why it exists

The toolchain can produce an object (`kync emit-obj`) and an executable
(`kync build`), but nothing in the repository could say what ended up in them.
The only ELF knowledge in the tree was a single `od` invocation in the
integration suite that read `e_machine` at offset 18 to prove a cross-compile
targeted AArch64.

`kyn-elf` answers three questions from the file alone, with no `readelf` or
`objdump` on the machine:

1. **What is in it?** The header, every section, every symbol.
2. **Where does it live?** Address, file offset and section of each symbol.
3. **What does it cost?** A summary in which every byte of the file is
   accounted for.

## 2. Usage

```bash
kyn-elf [command] [options] <file>

Commands
  all         Sections, symbols and a size summary (default)
  header      The ELF header only
  sections    The section table only
  symbols     The symbol table only
  size        Attribute bytes to symbols and sections, largest first
  size-json   The same, as JSON, for a script or a diff
  compare     Two files, symbol by symbol: compare before.o after.o

Options
  -w, --wide  Do not truncate long names
  -h, --help  Show help
  --version   Show tool version
```

The command word is optional and position-independent: `kyn-elf -w symbols f.o`
and `kyn-elf symbols -w f.o` are the same invocation. Exactly one command word
is accepted; two is a usage error. The command word is not an option — it has no
dash — so it is recognised before option parsing and never reaches the parser as
a stray positional.

Exit status:

| Status | Meaning |
| --- | --- |
| `0` | the file was read and reported |
| `1` | the file could not be read, or is not a readable ELF64 file |
| `2` | usage error: unknown option, missing value, two files, two commands |

## 3. The size summary

```
[Summary]
  file bytes                       1040
  elf header                         64
  section contents                  389
  section headers                   576
  alignment and gaps                 11
  code (symbols typed FUNC)          17
  data (symbols typed OBJECT)        16
  uninitialized (NOBITS)              0
```

The first four lines **add up to the file**, by construction:

```
file bytes = elf header + section contents + section headers + alignment and gaps
```

That invariant is the point of the summary, and the integration suite asserts
it. It exists because the first version of the summary did *not* balance: it
counted only the contents and the header table, and the tool happily reported a
total that was 11 bytes short of the file. A size report whose parts do not add
up to the whole is worse than no report, because it looks authoritative.

Two things the summary deliberately keeps apart:

- **`section contents` vs `uninitialized (NOBITS)`.** `.bss` has a size but
  occupies no bytes in the file. Counting it as file bytes would overstate the
  binary; counting it as nothing would hide it. It gets its own line.
- **`section contents` vs `code`/`data`.** Section contents is bytes in the
  file. `code` and `data` are what *symbols* account for, at symbol granularity.
  They overlap with the contents but are not the same measure, and a symbol
  table can be absent entirely.

## 3a. Attribution: `size`, `size-json` and `compare`

The summary answers "how big is it". It cannot answer "**what got bigger**",
which is the question a size regression actually asks. `size` answers it by
attributing bytes to symbols:

```
$ kyn-elf size a.o
File: a.o
Symbols ranked by size. Bytes no symbol claims are listed separately:

[Sections]
  Name                       File    Symbols    Unnamed
  .text                        51         25         26
  .symtab                     192    (table)          -

[Symbols]
  Name                         Section        Type             Size
  beta                         .text          FUNC               10
  alpha                        .text          FUNC                6
  gamma                        .text          FUNC                6
  main                         .text          FUNC                3

[Totals]
  code (FUNC)                        25
  data (everything else)              0
  unattributed (padding)             26
  metadata (symbol/strings)         285
  uninitialized (NOBITS)              0
  file bytes                        856
```

The rule is that **attribution never invents numbers**. A symbol accounts for
its own `st_size` bytes inside the section it is defined in. Everything else in
that section is reported as *unattributed* rather than spread across symbols or
dropped, because on a real object those leftovers are meaningful: `.text`
carries alignment padding between functions, and a section can hold data no
symbol names. In the example above, 25 bytes of functions sit in a 51-byte
`.text`; the 26-byte difference is stated, not hidden.

Four distinctions the report keeps, each because merging them would produce a
number that is wrong rather than merely coarse:

- **Symbol bytes vs section bytes.** A section total and the sum of its symbols
  differ whenever there is padding. Printing only one of them hides the other.
- **Unattributed vs metadata.** Non-allocated sections — `.symtab`, `.strtab`,
  `.shstrtab`, debug info — are real file bytes that no symbol can claim. Left
  in the "unattributed" bucket they made padding look like 294 bytes on a file
  whose actual padding was 13. They get `metadata`.
- **File bytes vs memory bytes.** `.bss` is `NOBITS`: it occupies no file bytes
  but does occupy memory. Its symbols have sizes and are judged against the
  section's *memory* capacity, not its file size. Comparing them against file
  bytes reported a 1-byte `.bss` object as `OVERLAP` on a 5776-byte executable —
  the opposite of a useful signal, and the reason `tools/size.zig`'s tests
  carry a `NOBITS` fixture section today.
- **Detached symbols.** Absolute (`SHN_ABS`) and common (`SHN_COMMON`) symbols
  have bytes but belong to no section. They are listed apart instead of forced
  into one.

**Overlap is surfaced, not clamped.** If a file's symbols claim more bytes than
the section holds, the row prints `OVERLAP` rather than a tidy `0`. A clamped
number reads as a normal, empty section.

`size-json` emits the same data as JSON, sorted the same way, so a script can sum
it or diff it across builds. It is hand-written: the schema is small and fixed,
and a JSON dependency would be larger than the feature.

`compare` reports the difference between two files, keyed by `(section, name)`,
largest absolute change first:

```
$ kyn-elf compare hello.o other.o
Comparing hello.o -> other.o
  code    +14   data     -9   file    +48   uninitialized      0

[Grew or shrank]
  Name                         Section          Before    After    Change
  .L.str0                      .rodata.str1.1       16        7        -9
  main                         .text                17       20        +3

[Added]
  + extra_work                 .text                11

0 unchanged
```

Keying on the pair matters: a symbol that moved from `.text` to another section
appears as removed **and** added, never as "unchanged", because it is not the
same thing. Comparing a file with itself reports nothing changed, and the
integration suite asserts exactly that — it is the property that makes a
comparison trustworthy.

A name missing from a report is usually **inlining**, not an attribution bug.
Kyn only emits a symbol for `export` functions; a three-function source with no
`export` yields only `main` in the object, while the same source with `export fn`
yields all three. That is the compiler's optimization, and the report states what
is in the file rather than what was in the source.

## 4. What is supported, and what is refused

Supported: ELF, 64-bit, little-endian, with or without a section header table.
That is what this toolchain produces, for `x86_64-linux-gnu` and for the other
little-endian ELF targets the driver accepts.

Refused, with the reason named rather than a guess:

| Input | Error | Message |
| --- | --- | --- |
| not ELF | `error.NotElf` | does not start with the ELF magic |
| ELF32 | `error.NotElf64` | only 64-bit ELF files are supported |
| big-endian | `error.UnsupportedEndian` | only little-endian files are supported |
| bad offsets | `error.Truncated` | a section points outside the file |

There is no best-effort mode. A file either parses into a consistent view or the
tool says what is wrong with it and exits 1.

Unknown values are reported, not hidden: an undefined `e_type`, an unknown
machine, and a section type outside the named set all keep their raw number, so
a newer file format shows up as a number rather than as a silent omission.

## 5. Layout

| Path | Contents |
| --- | --- |
| `tools/elf.zig` | The ELF64 reader: header, section headers, symbols, totals. Library code with 11 unit tests. |
| `tools/main.zig` | The `kyn-elf` command line and every report view, including `size`, `size-json` and `compare`. |
| `tools/size.zig` | The attribution model: per-section and per-symbol accounting, totals, and the two-file comparison. Library code with 11 unit tests. |
| `tools/tests.zig` | Test aggregator so `zig build test` runs the tool library's tests. |
| `tools/release-check.sh` | Unrelated: the release-readiness gate. |

The reader is a library on purpose. The binary size analyzer needs the same
section and symbol model, and a `main` that parsed ELF inline could not be
reused without copying it.

`tools/main.zig` imports `compiler/cli.zig` through a named module
(`kyn_cli`, declared in `build.zig`) rather than a relative path, so there is
one copy of the option parser and no tool reaches into `compiler/` by path.

## 6. Tests

**Unit (`tools/elf.zig`, 11 tests, run by `zig build test`).** The fixture is a
real 600-byte ELF64 object assembled byte by byte — null section, `.text`,
`.symtab`, `.strtab`, `.shstrtab` — not a mock. Covered: header and every
section header, symbol names/kinds/bindings/sizes/section indices, `NOBITS`
having a size but no contents, `contentBytes` skipping `NOBITS`, and every
rejection path (not ELF, ELF32, big-endian, truncated header, section headers
outside the file, a section whose contents escape the file). Two edge cases are
pinned because they are where a reader usually crashes: a name offset past the
end of the string table reads as empty, and a file with `e_shoff == 0` parses to
an empty view instead of failing.

**Unit (`tools/size.zig`, 11 tests, run by `zig build test`).** The fixture is
the same kind of byte-built ELF64 object, extended with a `NOBITS` `.bss`
section, a detached absolute symbol and an undefined one. Covered: attribution
of each function to `.text` with the padding left visible, the accounting
invariant (`attributed + unattributed == file_bytes`) for every content section,
`NOBITS` being sized by memory capacity with no spurious overlap, an overlapping
symbol being reported rather than clamped, totals separating code, data,
uninitialized and metadata, the comparison finding grown/shrunk/added/removed
symbols and counting the unchanged ones, a symbol moving sections appearing as
both added and removed, and the headline delta per category.

**Integration (`tests/integration/run.sh`, section `elf inspection`).**
Runs against a real object produced by `kync emit-obj` in the same run:
header and sections, the symbol table, the byte-balance invariant, the code
total fitting inside `.text`, every declared section being printed, the
position-independence of the command word, the two-command rejection, the
scoping of `header`, a usage failure (exit 2), a non-ELF file (exit 1) and a
missing file (exit 1). Eight further checks cover attribution: that `.text`
splits into symbols plus padding and the two add up, that `main` appears as a
row and not only inside a total, that `size-json` parses as JSON with the
expected shape, that comparing a file with itself shows no change, that two
different objects do differ, that `compare` rejects one file, that `size`
rejects a second, and that no spurious `OVERLAP` appears.

These checks identify rows by name and type, never by section index or column
position. An earlier version asserted `.text` at index 1; it passed locally and
failed in CI, where the system clang emits 8 sections in a different order.
Section layout is the assembler's business, so the checks assert the tool's
invariants instead — including that the table prints exactly as many rows as
the header declares.

## 7. Limitations

- Attribution is by symbol table only. A stripped binary has no symbols, so
  `size` reports sections and fully unattributed content. Reading DWARF or a
  linker map to recover names is not implemented.
- `compare` compares two files given on the command line. There is no history,
  no baseline file and no threshold ("fail if code grows by more than N").
- ELF64 and little-endian only; ELF32 and big-endian are refused, not
  partially handled.
- No program headers, no dynamic section, no relocations, no DWARF. The
  relocatable and executable views stop at sections and symbols.
- The symbol table is the `.symtab` section only (`SHT_SYMTAB`); `.dynsym` is
  listed as a section but its symbols are not decoded.
- No demangling: Kyn emits C linkage, so there is nothing to demangle yet.
- No cross-platform testing beyond Linux.
