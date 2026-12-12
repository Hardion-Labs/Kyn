//! A minimal ELF64 reader: headers, section headers and the symbol table.
//!
//! Scope is deliberately "enough to answer what an object file contains and how
//! big each part is". That is what `kyn-elf` prints today and what the binary
//! size analyzer will be built on, so the parsing lives in a library module
//! with its own tests rather than inside a `main`.
//!
//! Supported: ELF, 64-bit, little-endian, with section headers. That is exactly
//! what the Kyn toolchain produces, because `emit-obj` runs the emitted IR
//! through an external assembler targeting `x86_64-linux-gnu` or, for the other
//! targets the driver accepts, another little-endian ELF machine.
//!
//! Rejected explicitly rather than guessed at: a non-ELF file (`NotElf`), a
//! 32-bit file (`NotElf64`), big-endian data (`UnsupportedEndian`), and a file
//! whose section headers point outside it (`Truncated`). There is no partial or
//! best-effort mode: a caller either gets a consistent view or an error naming
//! what was wrong.

const std = @import("std");

pub const Error = error{
    /// The `\x7fELF` magic is absent.
    NotElf,
    /// ELF, but ELF32 (`EI_CLASS` is 1).
    NotElf64,
    /// `EI_DATA` is big-endian, which this reader does not implement.
    UnsupportedEndian,
    /// A structure the file claims to contain lies outside the file.
    Truncated,
    OutOfMemory,
};

/// ELF magic, the first four bytes of every ELF file.
pub const magic = "\x7fELF";

/// The file class field (`EI_CLASS`), which must be `elf_class_64`.
pub const elf_class_64: u8 = 2;
/// Little-endian data encoding (`ELFDATA2LSB`).
const elf_data_lsb: u8 = 1;

/// `e_type` values worth naming. Anything else is reported numerically.
pub const ObjectKind = enum {
    none,
    relocatable,
    executable,
    shared,
    core,

    pub fn fromRaw(raw: u16) ?ObjectKind {
        return switch (raw) {
            0 => .none,
            1 => .relocatable,
            2 => .executable,
            3 => .shared,
            4 => .core,
            else => null,
        };
    }

    pub fn label(self: ObjectKind) []const u8 {
        return switch (self) {
            .none => "NONE",
            .relocatable => "REL",
            .executable => "EXEC",
            .shared => "DYN",
            .core => "CORE",
        };
    }
};

/// `e_machine` values the Kyn toolchain can actually produce, plus a fallback
/// for everything else. `--target` accepts more triples than these two, so an
/// unknown machine is reported numerically rather than rejected.
pub fn machineName(raw: u16) ?[]const u8 {
    return switch (raw) {
        3 => "x86",
        8 => "MIPS",
        20 => "PPC",
        21 => "PPC64",
        40 => "ARM",
        62 => "x86_64",
        183 => "aarch64",
        243 => "RISC-V",
        else => null,
    };
}

/// Section type (`sh_type`). The named set is what an object from this
/// toolchain contains; `other` keeps the raw value so an unexpected section is
/// still reported instead of hidden.
pub const SectionType = union(enum) {
    null_section,
    progbits,
    symtab,
    strtab,
    rela,
    rel,
    hash,
    dynamic,
    note,
    nobits,
    dynsym,
    init_array,
    fini_array,
    preinit_array,
    group,
    symtab_shndx,
    relr,
    /// `SHT_LLVM_ADDRSIG`, which Clang emits for address-significance tables.
    llvm_addrsig,
    other: u32,

    pub fn fromRaw(raw: u32) SectionType {
        return switch (raw) {
            0 => .null_section,
            1 => .progbits,
            2 => .symtab,
            3 => .strtab,
            4 => .rela,
            5 => .hash,
            6 => .dynamic,
            7 => .note,
            8 => .nobits,
            9 => .rel,
            11 => .dynsym,
            14 => .init_array,
            15 => .fini_array,
            16 => .preinit_array,
            17 => .group,
            18 => .symtab_shndx,
            19 => .relr,
            0x6FFF4C03 => .llvm_addrsig,
            else => .{ .other = raw },
        };
    }

    pub fn label(self: SectionType) []const u8 {
        return switch (self) {
            .null_section => "NULL",
            .progbits => "PROGBITS",
            .symtab => "SYMTAB",
            .strtab => "STRTAB",
            .rela => "RELA",
            .rel => "REL",
            .hash => "HASH",
            .dynamic => "DYNAMIC",
            .note => "NOTE",
            .nobits => "NOBITS",
            .dynsym => "DYNSYM",
            .init_array => "INIT_ARRAY",
            .fini_array => "FINI_ARRAY",
            .preinit_array => "PREINIT_ARRAY",
            .group => "GROUP",
            .symtab_shndx => "SYMTAB_SHNDX",
            .relr => "RELR",
            .llvm_addrsig => "LLVM_ADDRSIG",
            .other => "OTHER",
        };
    }

    /// Whether the section occupies bytes in the file. `SHT_NOBITS` (`.bss`)
    /// has a size but no contents, which is why the two are reported apart.
    pub fn occupiesFile(self: SectionType) bool {
        return self != .nobits;
    }
};

/// Section flags (`sh_flags`) worth naming.
pub const SectionFlags = struct {
    pub const write: u64 = 0x1;
    pub const alloc: u64 = 0x2;
    pub const exec: u64 = 0x4;
    pub const merge: u64 = 0x10;
    pub const strings: u64 = 0x20;
    pub const info_link: u64 = 0x40;
    pub const link_order: u64 = 0x80;
    pub const group: u64 = 0x200;
    pub const tls: u64 = 0x400;

    /// Renders the flag bits as the letters `readelf` uses, into `buffer`.
    pub fn render(flags: u64, buffer: []u8) []const u8 {
        var n: usize = 0;
        const letters = [_]struct { bit: u64, letter: u8 }{
            .{ .bit = write, .letter = 'W' },
            .{ .bit = alloc, .letter = 'A' },
            .{ .bit = exec, .letter = 'X' },
            .{ .bit = merge, .letter = 'M' },
            .{ .bit = strings, .letter = 'S' },
            .{ .bit = info_link, .letter = 'I' },
            .{ .bit = link_order, .letter = 'L' },
            .{ .bit = group, .letter = 'G' },
            .{ .bit = tls, .letter = 'T' },
        };
        for (letters) |entry| {
            if (flags & entry.bit == 0) continue;
            if (n >= buffer.len) break;
            buffer[n] = entry.letter;
            n += 1;
        }
        return buffer[0..n];
    }
};

/// Symbol type (`st_info` low nibble).
pub const SymbolType = union(enum) {
    notype,
    object,
    func,
    section,
    file,
    common,
    tls,
    other: u8,

    pub fn fromRaw(raw: u8) SymbolType {
        return switch (raw) {
            0 => .notype,
            1 => .object,
            2 => .func,
            3 => .section,
            4 => .file,
            5 => .common,
            6 => .tls,
            else => .{ .other = raw },
        };
    }

    pub fn label(self: SymbolType) []const u8 {
        return switch (self) {
            .notype => "NOTYPE",
            .object => "OBJECT",
            .func => "FUNC",
            .section => "SECTION",
            .file => "FILE",
            .common => "COMMON",
            .tls => "TLS",
            .other => "OTHER",
        };
    }
};

/// Symbol binding (`st_info` high nibble).
pub const Binding = union(enum) {
    local,
    global,
    weak,
    other: u8,

    pub fn fromRaw(raw: u8) Binding {
        return switch (raw) {
            0 => .local,
            1 => .global,
            2 => .weak,
            else => .{ .other = raw },
        };
    }

    pub fn label(self: Binding) []const u8 {
        return switch (self) {
            .local => "LOCAL",
            .global => "GLOBAL",
            .weak => "WEAK",
            .other => "OTHER",
        };
    }
};

pub const Header = struct {
    /// `e_type` as a named kind, or the raw value when it is not one of the
    /// five the format defines.
    kind: ?ObjectKind,
    kind_raw: u16,
    machine: u16,
    entry: u64,
    /// File offset of the section header table; 0 when the file has none.
    section_header_offset: u64,
    /// Size of one section header entry, in bytes.
    section_header_size: u16,
    section_count: u16,
    /// Index of the section header string table, or 0 when there is none.
    section_name_table_index: u16,
};

pub const Section = struct {
    /// Index in the section header table, which is what symbols reference.
    index: u16,
    /// Offset into the section header string table; kept for diagnostics.
    name_offset: u32,
    /// The name, or `""` when the string table does not cover the offset.
    name: []const u8,
    kind: SectionType,
    flags: u64,
    address: u64,
    /// Offset of the contents in the file. Meaningless for `NOBITS`.
    offset: u64,
    /// Size in bytes. For `NOBITS` this is the size in memory, not in the file.
    size: u64,
    /// Section header index of the table this section links to, if any.
    link: u32,
    /// Entry size for a table section, 0 for other sections.
    entry_size: u64,
};

pub const Symbol = struct {
    name: []const u8,
    value: u64,
    size: u64,
    kind: SymbolType,
    binding: Binding,
    /// Index of the section the symbol is defined in; 0 means undefined.
    section_index: u16,
    /// The name of that section, or `"UND"` for index 0.
    section_name: []const u8,
};

/// A parsed ELF64 file. Every slice into the file's contents borrows from the
/// buffer handed to `parse`, so the buffer must outlive the `File`.
pub const File = struct {
    data: []const u8,
    header: Header,
    sections: []Section,
    /// The section name string table's bytes, or empty when absent.
    section_names: []const u8,

    /// Parses `data` into a `File`. The returned `File` holds slices into
    /// `data` and a `sections` array allocated from `allocator`.
    pub fn parse(allocator: std.mem.Allocator, data: []const u8) Error!File {
        if (data.len < magic.len or !std.mem.eql(u8, data[0..magic.len], magic)) return error.NotElf;
        // The ident block is 16 bytes; EI_CLASS is byte 4 and EI_DATA byte 5.
        if (data.len < 16) return error.Truncated;
        if (data[4] != elf_class_64) return error.NotElf64;
        if (data[5] != elf_data_lsb) return error.UnsupportedEndian;

        // An ELF64 header is 64 bytes: 16 ident + 48 fields.
        if (data.len < 64) return error.Truncated;
        const kind_raw = readInt(u16, data, 16);
        const machine = readInt(u16, data, 18);
        const entry = readInt(u64, data, 24);
        const shoff = readInt(u64, data, 40);
        const shentsize = readInt(u16, data, 58);
        const shnum = readInt(u16, data, 60);
        const shstrndx = readInt(u16, data, 62);

        const header: Header = .{
            .kind = ObjectKind.fromRaw(kind_raw),
            .kind_raw = kind_raw,
            .machine = machine,
            .entry = entry,
            .section_header_offset = shoff,
            .section_header_size = shentsize,
            .section_count = shnum,
            .section_name_table_index = shstrndx,
        };

        // A 64-bit section header is 64 bytes. A file with no section headers
        // (`shoff == 0`) is still a valid ELF -- a stripped runtime image, for
        // instance -- so it parses to an empty section list rather than failing.
        if (shoff == 0 or shnum == 0) {
            return .{ .data = data, .header = header, .sections = try allocator.alloc(Section, 0), .section_names = "" };
        }
        const shdr_size: u64 = 64;
        if (shentsize != shdr_size) return error.Truncated;
        const table_size = @as(u64, shnum) * shdr_size;
        if (shoff > data.len or table_size > data.len - shoff) return error.Truncated;

        // The name table is resolved first so every section can carry its name.
        var section_names: []const u8 = "";
        if (shstrndx != 0 and shstrndx < shnum) {
            const ns = try readSectionHeader(data, shoff, shstrndx, "");
            if (ns.offset > data.len or ns.size > data.len - ns.offset) return error.Truncated;
            section_names = data[ns.offset .. ns.offset + ns.size];
        }

        const sections = try allocator.alloc(Section, shnum);
        for (sections, 0..) |*section, i| {
            section.* = try readSectionHeader(data, shoff, @intCast(i), section_names);
        }

        return .{
            .data = data,
            .header = header,
            .sections = sections,
            .section_names = section_names,
        };
    }

    /// The section at `index`, or null when the index is outside the table.
    pub fn sectionAt(self: *const File, index: u16) ?*const Section {
        if (index >= self.sections.len) return null;
        return &self.sections[index];
    }

    /// The bytes a section's header points at. `NOBITS` has no contents, so it
    /// yields an empty slice; a section whose range escapes the file yields
    /// null rather than a truncated slice.
    pub fn sectionContents(self: *const File, section: *const Section) ?[]const u8 {
        if (!section.kind.occupiesFile()) return &.{};
        if (section.offset > self.data.len) return null;
        if (section.size > self.data.len - section.offset) return null;
        return self.data[section.offset .. section.offset + section.size];
    }

    /// The first section of `kind`, or null when the file has none.
    pub fn findSection(self: *const File, kind: SectionType) ?*const Section {
        for (self.sections) |*section| {
            if (std.meta.activeTag(section.kind) == std.meta.activeTag(kind)) return section;
        }
        return null;
    }

    /// Total file bytes occupied by section contents, counting each section
    /// once and skipping `NOBITS` (which occupies none). This is *not* the file
    /// size: alignment padding and the section header table are not sections.
    pub fn contentBytes(self: *const File) u64 {
        var total: u64 = 0;
        for (self.sections) |section| {
            if (!section.kind.occupiesFile()) continue;
            total += section.size;
        }
        return total;
    }

    /// The symbols of the file's `SHT_SYMTAB` section, in table order. A file
    /// with no symbol table yields an empty list.
    ///
    /// The returned names borrow from the file's own string table, so they live
    /// as long as the buffer passed to `parse`. Only the returned array is
    /// allocated.
    pub fn symbols(self: *const File, allocator: std.mem.Allocator) Error![]Symbol {
        const symtab = self.findSection(.symtab) orelse return allocator.alloc(Symbol, 0);
        const contents = self.sectionContents(symtab) orelse return error.Truncated;

        // `sh_link` names the string table; `sh_entsize` the record size. Both
        // are required for a symbol table, and guessing either would misread
        // the table rather than report a malformed file.
        const strtab = self.sectionAt(@intCast(symtab.link)) orelse return error.Truncated;
        const strtab_bytes = self.sectionContents(strtab) orelse return error.Truncated;
        const entry_size: u64 = if (symtab.entry_size != 0) symtab.entry_size else 24;
        if (entry_size != 24) return error.Truncated;
        if (contents.len % entry_size != 0) return error.Truncated;

        const count = contents.len / entry_size;
        const table = try allocator.alloc(Symbol, count);
        for (table, 0..) |*symbol, i| {
            const base = i * entry_size;
            const name_offset = readInt(u32, contents, base);
            const info = contents[base + 4];
            const shndx = readInt(u16, contents, base + 6);
            const value = readInt(u64, contents, base + 8);
            const size = readInt(u64, contents, base + 16);

            const section_name: []const u8 = if (shndx == 0)
                "UND"
            else if (self.sectionAt(shndx)) |s|
                s.name
            else
                "ABS";

            symbol.* = .{
                .name = stringAt(strtab_bytes, name_offset),
                .value = value,
                .size = size,
                .kind = SymbolType.fromRaw(info & 0xF),
                .binding = Binding.fromRaw(info >> 4),
                .section_index = shndx,
                .section_name = section_name,
            };
        }
        return table;
    }

    /// The symbol table's index, if the file has one -- the number a caller
    /// needs to find its dedicated string table.
    pub fn symbolTableIndex(self: *const File) ?u16 {
        const symtab = self.findSection(.symtab) orelse return null;
        return symtab.index;
    }
};

fn readSectionHeader(data: []const u8, table_offset: u64, index: u16, names: []const u8) Error!Section {
    return readSectionHeaderAt(data, table_offset + @as(u64, index) * 64, index, names);
}

fn readSectionHeaderAt(data: []const u8, offset: u64, index: u16, names: []const u8) Error!Section {
    if (offset > data.len or 64 > data.len - offset) return error.Truncated;
    const at: usize = @intCast(offset);
    const name_offset = readInt(u32, data, at);
    return .{
        .index = index,
        .name_offset = name_offset,
        .name = if (names.len == 0) "" else stringAt(names, name_offset),
        .kind = SectionType.fromRaw(readInt(u32, data, at + 4)),
        .flags = readInt(u64, data, at + 8),
        .address = readInt(u64, data, at + 16),
        .offset = readInt(u64, data, at + 24),
        .size = readInt(u64, data, at + 32),
        .link = readInt(u32, data, at + 40),
        .entry_size = readInt(u64, data, at + 56),
    };
}

/// The NUL-terminated string starting at `offset`, or `""` when the offset is
/// past the end. A name that is not terminated before the end of the table is
/// still returned up to the end, which is what a reader can honestly report.
fn stringAt(table: []const u8, offset: u32) []const u8 {
    if (offset >= table.len) return "";
    const rest = table[offset..];
    const end = std.mem.indexOfScalar(u8, rest, 0) orelse rest.len;
    return rest[0..end];
}

/// A little-endian integer at `offset`. Callers bound-check the range first;
/// this assumes the bytes are present.
fn readInt(comptime T: type, data: []const u8, offset: usize) T {
    return std.mem.readInt(T, data[offset..][0..@sizeOf(T)], .little);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Builds a minimal but real ELF64 object: a null section, `.text`, a string
/// table and a symbol table naming one function. Bytes are laid out exactly as
/// an assembler would, so the parser is exercised on the real structure and not
/// on a mock.
const minimal_elf = struct {
    // Section name string table contents: "\0.text\0.symtab\0.strtab\0.shstrtab\0"
    const shstrtab = "\x00.text\x00.symtab\x00.strtab\x00.shstrtab\x00";
    // Symbol string table: "\0greet\0"
    const strtab = "\x00greet\x00";
    const text_bytes = "\x90\xc3"; // nop; ret

    const sh_name_null = 0;
    const sh_name_text = 1;
    const sh_name_symtab = 7;
    const sh_name_strtab = 15;
    const sh_name_shstrtab = 23;

    const section_count = 5;

    fn build() [600]u8 {
        var buf: [600]u8 = @splat(0);

        // --- ELF header ---
        @memcpy(buf[0..4], magic);
        buf[4] = elf_class_64;
        buf[5] = elf_data_lsb;
        buf[6] = 1; // EV_CURRENT
        writeInt(u16, &buf, 16, 1); // ET_REL
        writeInt(u16, &buf, 18, 62); // EM_X86_64
        writeInt(u32, &buf, 20, 1); // EV_CURRENT
        const shoff: u64 = 200;
        writeInt(u64, &buf, 40, shoff);
        writeInt(u16, &buf, 52, 64); // e_ehsize
        writeInt(u16, &buf, 58, 64); // e_shentsize
        writeInt(u16, &buf, 60, section_count);
        writeInt(u16, &buf, 62, 4); // shstrndx

        // --- contents ---
        // .text at 64, .symtab at 72, .strtab at 120, .shstrtab at 130
        @memcpy(buf[64..][0..text_bytes.len], text_bytes);
        // One symbol: name 1 ("greet"), FUNC/GLOBAL, .text, value 0, size 2.
        writeInt(u32, &buf, 72, 1);
        buf[76] = (1 << 4) | 2; // GLOBAL | FUNC
        buf[77] = 0; // STV_DEFAULT
        writeInt(u16, &buf, 78, 1); // shndx = .text
        writeInt(u64, &buf, 80, 0); // value
        writeInt(u64, &buf, 88, 2); // size
        @memcpy(buf[120..][0..strtab.len], strtab);
        @memcpy(buf[130..][0..shstrtab.len], shstrtab);

        // --- section headers at 200, 64 bytes each ---
        // 0: null section, all zeros (already).
        // 1: .text PROGBITS, ALLOC|EXEC
        writeSection(&buf, 200 + 64, sh_name_text, 1, 0x6, 64, text_bytes.len, 0, 0, 0);
        // 2: .symtab SYMTAB, link=3 (.strtab), entsize=24, one entry
        writeSection(&buf, 200 + 128, sh_name_symtab, 2, 0x0, 72, 24, 3, 1, 24);
        // 3: .strtab STRTAB
        writeSection(&buf, 200 + 192, sh_name_strtab, 3, 0x0, 120, strtab.len, 0, 0, 0);
        // 4: .shstrtab STRTAB
        writeSection(&buf, 200 + 256, sh_name_shstrtab, 3, 0x0, 130, shstrtab.len, 0, 0, 0);

        return buf;
    }

    fn writeSection(
        buf: []u8,
        at: usize,
        name: u32,
        kind: u32,
        flags: u64,
        offset: u64,
        size: u64,
        link: u32,
        info: u32,
        entsize: u64,
    ) void {
        writeInt(u32, buf, at, name);
        writeInt(u32, buf, at + 4, kind);
        writeInt(u64, buf, at + 8, flags);
        writeInt(u64, buf, at + 16, 0); // addr
        writeInt(u64, buf, at + 24, offset);
        writeInt(u64, buf, at + 32, size);
        writeInt(u32, buf, at + 40, link);
        writeInt(u32, buf, at + 44, info);
        writeInt(u64, buf, at + 48, 1); // addralign
        writeInt(u64, buf, at + 56, entsize);
    }

    fn writeInt(comptime T: type, buf: []u8, at: usize, value: T) void {
        std.mem.writeInt(T, buf[at..][0..@sizeOf(T)], value, .little);
    }
};

test "parses the ELF header and every section header" {
    var buf = minimal_elf.build();
    const file = try File.parse(testing.allocator, &buf);
    defer testing.allocator.free(file.sections);

    try testing.expectEqual(@as(?ObjectKind, .relocatable), file.header.kind);
    try testing.expectEqual(@as(u16, 62), file.header.machine);
    try testing.expectEqualStrings("x86_64", machineName(file.header.machine).?);
    try testing.expectEqual(@as(usize, 5), file.sections.len);

    // Index 0 is the reserved null section and carries no name.
    try testing.expectEqualStrings("", file.sections[0].name);
    try testing.expectEqual(SectionType.null_section, file.sections[0].kind);

    try testing.expectEqualStrings(".text", file.sections[1].name);
    try testing.expectEqual(SectionType.progbits, file.sections[1].kind);
    try testing.expectEqual(@as(u64, 2), file.sections[1].size);
    // ALLOC | EXEC
    var flag_buf: [16]u8 = undefined;
    try testing.expectEqualStrings("AX", SectionFlags.render(file.sections[1].flags, &flag_buf));

    try testing.expectEqualStrings(".symtab", file.sections[2].name);
    try testing.expectEqual(SectionType.symtab, file.sections[2].kind);
    try testing.expectEqual(@as(u32, 3), file.sections[2].link);

    // Contents come back as a slice of the file, not a copy.
    const text = file.sectionContents(&file.sections[1]).?;
    try testing.expectEqual(@as(usize, 2), text.len);
    try testing.expectEqual(@as(u8, 0x90), text[0]);
}

test "reads the symbol table with names, kinds, bindings and sizes" {
    var buf = minimal_elf.build();
    const file = try File.parse(testing.allocator, &buf);
    defer testing.allocator.free(file.sections);

    const syms = try file.symbols(testing.allocator);
    defer testing.allocator.free(syms);

    try testing.expectEqual(@as(usize, 1), syms.len);
    const sym = syms[0];
    try testing.expectEqualStrings("greet", sym.name);
    try testing.expectEqual(@as(u64, 2), sym.size);
    try testing.expectEqual(SymbolType.func, sym.kind);
    try testing.expectEqual(Binding.global, sym.binding);
    try testing.expectEqual(@as(u16, 1), sym.section_index);
    try testing.expectEqualStrings(".text", sym.section_name);
    try testing.expectEqual(@as(u16, 2), file.symbolTableIndex().?);
}

test "a NOBITS section has a size but no file contents" {
    // `.bss` is the case that makes "size" and "bytes in the file" different
    // questions, and reporting only one of them would mislead the size report.
    var buf = minimal_elf.build();
    // Rewrite .text's header as NOBITS with a 40-byte size.
    minimal_elf.writeSection(&buf, 200 + 64, minimal_elf.sh_name_text, 8, 0x3, 64, 40, 0, 0, 0);
    const file = try File.parse(testing.allocator, &buf);
    defer testing.allocator.free(file.sections);

    const bss = &file.sections[1];
    try testing.expectEqual(SectionType.nobits, bss.kind);
    try testing.expectEqual(@as(u64, 40), bss.size);
    try testing.expectEqual(@as(usize, 0), file.sectionContents(bss).?.len);
    try testing.expect(!(SectionType{ .nobits = {} }).occupiesFile());
}

test "contentBytes counts file bytes only, never NOBITS" {
    var buf = minimal_elf.build();
    const file = try File.parse(testing.allocator, &buf);
    defer testing.allocator.free(file.sections);
    // Derived from the fixture's own string tables, so the expectation cannot
    // drift from the bytes: .text + one symbol record + both string tables.
    const expected: u64 = minimal_elf.text_bytes.len + 24 + minimal_elf.strtab.len + minimal_elf.shstrtab.len;
    try testing.expectEqual(expected, file.contentBytes());
}

test "rejects a file that is not ELF, and names the reason" {
    try testing.expectError(error.NotElf, File.parse(testing.allocator, "not an elf at all"));
    try testing.expectError(error.NotElf, File.parse(testing.allocator, ""));
    try testing.expectError(error.NotElf, File.parse(testing.allocator, "\x7fEL"));
}

test "rejects a 32-bit file, a big-endian file and a truncated header" {
    var buf = minimal_elf.build();
    // EI_CLASS 1 is ELF32.
    buf[4] = 1;
    try testing.expectError(error.NotElf64, File.parse(testing.allocator, &buf));

    var buf2 = minimal_elf.build();
    // EI_DATA 2 is big-endian.
    buf2[5] = 2;
    try testing.expectError(error.UnsupportedEndian, File.parse(testing.allocator, &buf2));

    // The ident is present but the 64-byte header is not.
    var short: [20]u8 = @splat(0);
    @memcpy(short[0..4], magic);
    short[4] = elf_class_64;
    short[5] = elf_data_lsb;
    try testing.expectError(error.Truncated, File.parse(testing.allocator, &short));
}

test "rejects section headers that point outside the file" {
    var buf = minimal_elf.build();
    // Move the table past the end of the buffer.
    minimal_elf.writeInt(u64, &buf, 40, 10_000);
    try testing.expectError(error.Truncated, File.parse(testing.allocator, &buf));

    var buf2 = minimal_elf.build();
    // A section whose contents escape the file must not yield a truncated slice.
    minimal_elf.writeSection(&buf2, 200 + 64, minimal_elf.sh_name_text, 1, 0x6, 600, 64, 0, 0, 0);
    const file = try File.parse(testing.allocator, &buf2);
    defer testing.allocator.free(file.sections);
    try testing.expectEqual(@as(?[]const u8, null), file.sectionContents(&file.sections[1]));
}

test "a file with no section header table parses to an empty view" {
    // A stripped runtime image has `e_shoff == 0`; it is still a valid ELF.
    var buf: [64]u8 = @splat(0);
    @memcpy(buf[0..4], magic);
    buf[4] = elf_class_64;
    buf[5] = elf_data_lsb;
    minimal_elf.writeInt(u16, &buf, 16, 2); // ET_EXEC
    const file = try File.parse(testing.allocator, &buf);
    defer testing.allocator.free(file.sections);
    try testing.expectEqual(@as(usize, 0), file.sections.len);
    try testing.expectEqual(@as(?ObjectKind, .executable), file.header.kind);
    try testing.expectEqual(@as(u64, 0), file.contentBytes());
}

test "a name offset past the string table reads as empty, not out of bounds" {
    var buf = minimal_elf.build();
    // Point .text's name at an offset past the end of .shstrtab.
    minimal_elf.writeSection(&buf, 200 + 64, 4000, 1, 0x6, 64, 2, 0, 0, 0);
    const file = try File.parse(testing.allocator, &buf);
    defer testing.allocator.free(file.sections);
    try testing.expectEqualStrings("", file.sections[1].name);
    try testing.expectEqual(@as(u32, 4000), file.sections[1].name_offset);
}

test "unsupported section types and kind values keep their raw number" {
    var buf = minimal_elf.build();
    // sh_type 0x12345 is not a defined section type.
    minimal_elf.writeSection(&buf, 200 + 64, minimal_elf.sh_name_text, 0x12345, 0x6, 64, 2, 0, 0, 0);
    minimal_elf.writeInt(u16, &buf, 16, 77); // e_type 77 is undefined
    const file = try File.parse(testing.allocator, &buf);
    defer testing.allocator.free(file.sections);

    try testing.expectEqual(@as(?ObjectKind, null), file.header.kind);
    try testing.expectEqual(@as(u16, 77), file.header.kind_raw);
    try testing.expectEqual(SectionType{ .other = 0x12345 }, file.sections[1].kind);
    // `e_machine` was set to 62 by the fixture; only `e_type` is 77.
    try testing.expectEqual(@as(u16, 62), file.header.machine);
}

test "symbol section indices other than 0 resolve to UND, ABS or the real name" {
    var buf = minimal_elf.build();
    const file = try File.parse(testing.allocator, &buf);
    defer testing.allocator.free(file.sections);

    // Undefined symbol (shndx 0).
    minimal_elf.writeInt(u16, &buf, 78, 0);
    const syms = try file.symbols(testing.allocator);
    defer testing.allocator.free(syms);
    try testing.expectEqualStrings("UND", syms[0].section_name);

    // Absolute symbol (shndx 0xfff1): not a section, so not a name either.
    minimal_elf.writeInt(u16, &buf, 78, 0xfff1);
    const syms2 = try file.symbols(testing.allocator);
    defer testing.allocator.free(syms2);
    try testing.expectEqualStrings("ABS", syms2[0].section_name);
}
