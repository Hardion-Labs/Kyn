# `kyn-elf` — object inspection

`kyn-elf` reports what an ELF64 object or executable contains and how big each
part is. It is the first inspection tool in the repository and the base the
binary size analyzer will be built on.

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
| `tools/main.zig` | The `kyn-elf` command line and the four report views. |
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

**Integration (`tests/integration/run.sh`, section `elf inspection`, 11 checks).**
Runs against a real object produced by `kync emit-obj` in the same run:
header and sections, the symbol table, the byte-balance invariant, the code
total fitting inside `.text`, every declared section being printed, the
position-independence of the command word, the two-command rejection, the
scoping of `header`, a usage failure (exit 2), a non-ELF file (exit 1) and a
missing file (exit 1).

These checks identify rows by name and type, never by section index or column
position. An earlier version asserted `.text` at index 1; it passed locally and
failed in CI, where the system clang emits 8 sections in a different order.
Section layout is the assembler's business, so the checks assert the tool's
invariants instead — including that the table prints exactly as many rows as
the header declares.

## 7. Limitations

- ELF64 and little-endian only; ELF32 and big-endian are refused, not
  partially handled.
- No program headers, no dynamic section, no relocations, no DWARF. The
  relocatable and executable views stop at sections and symbols.
- The symbol table is the `.symtab` section only (`SHT_SYMTAB`); `.dynsym` is
  listed as a section but its symbols are not decoded.
- No demangling: Kyn emits C linkage, so there is nothing to demangle yet.
- No cross-platform testing beyond Linux.
