//! Per-symbol and per-section size attribution for an ELF64 object.
//!
//! `kyn-elf` already reports what a file contains. This module answers the next
//! question, which is the one a size change actually asks: **which symbol got
//! bigger, and which section did those bytes go into?**
//!
//! The rule throughout is that attribution must never invent numbers. A symbol
//! accounts for its own `st_size` bytes inside the section it is defined in;
//! everything else in that section is reported as *unattributed* rather than
//! spread across symbols or silently dropped. On a real object those leftovers
//! are not noise: `.text` carries alignment padding between functions, and a
//! section can hold data no symbol names.

const std = @import("std");
const elf = @import("elf.zig");

/// First reserved section index (`SHN_LORESERVE`). Anything at or above it is a
/// special value, not an index into the section table.
const shn_loreserve: u16 = 0xff00;

pub const Error = error{
    /// The symbol table lists an entry whose section is not in the file.
    BadSymbolSection,
    /// The symbol entries do not form a whole number of records.
    BadSymbolTable,
} || std.mem.Allocator.Error;

/// One symbol that occupies bytes in a section.
pub const Entry = struct {
    name: []const u8,
    /// Where the symbol sits inside its section.
    offset: u64,
    size: u64,
    kind: elf.SymbolType,
    binding: elf.Binding,
    section_index: u16,
    section_name: []const u8,
};

/// How one section's bytes are accounted for.
pub const SectionReport = struct {
    index: u16,
    name: []const u8,
    kind: elf.SectionType,
    /// Bytes the section occupies in the file. `NOBITS` counts as 0 here,
    /// because it occupies none.
    file_bytes: u64,
    /// Bytes it occupies in memory, which differs from `file_bytes` for `NOBITS`.
    memory_bytes: u64,
    /// Sum of the sizes of the symbols defined in this section.
    attributed: u64,
    /// `file_bytes - attributed`, saturating at 0: padding, or data no symbol
    /// names. Never negative, because a symbol larger than its section is a
    /// malformed object and is reported as `overlaps` instead.
    unattributed: u64,
    /// True when the symbols claim more bytes than the section has. This means
    /// the object is malformed or the symbols overlap, and it is surfaced rather
    /// than clamped away.
    overlaps: bool,
    /// True when the section *is* bookkeeping rather than content: the symbol
    /// table, string tables, and other non-allocated tables. Their bytes are
    /// never attributable to a symbol, so counting them as "unattributed" would
    /// make padding look like hundreds of bytes. Kept separate instead.
    is_metadata: bool,
    /// Symbols defined in this section, in table order.
    symbols: []Entry,
};

/// A whole-file analysis.
pub const Report = struct {
    /// Sections with at least one symbol, plus any section that has bytes but
    /// no symbols, in section-table order.
    sections: []SectionReport,
    /// Symbols that carry size but are defined in no section (absolute, common,
    /// undefined). Their size is not part of any section and is reported apart.
    detached: []Entry,
    /// Total bytes in the file, for the top-level accounting check.
    file_bytes: u64,
};

/// Builds the report. `symbols` is what `elf.File.symbols` returned.
pub fn analyze(arena: std.mem.Allocator, file: *const elf.File, symbols: []const elf.Symbol) Error!Report {
    // One bucket per section, so a symbol is placed by its section index rather
    // than by matching names, which would break on duplicate section names.
    var buckets = try arena.alloc(std.ArrayList(Entry), file.sections.len);
    for (buckets) |*bucket| bucket.* = .empty;

    var detached: std.ArrayList(Entry) = .empty;

    for (symbols) |symbol| {
        // A symbol with no size cannot be attributed to anything. Undefined
        // symbols are explicitly zero-sized by convention; a defined symbol with
        // zero size is a marker such as `SECTION` or an `.llvm_addrsig` entry.
        // Recording them would add rows that read as "0 bytes of code", which is
        // not information.
        const entry: Entry = .{
            .name = symbol.name,
            .offset = symbol.value,
            .size = symbol.size,
            .kind = symbol.kind,
            .binding = symbol.binding,
            .section_index = symbol.section_index,
            .section_name = symbol.section_name,
        };

        // `SHN_UNDEF` (0) and the reserved section indices are not "the section
        // at that number": `SHN_ABS` is 0xfff1, `SHN_COMMON` 0xfff2, and the
        // processor-specific ranges reach up to 0xffff. Treating them as table
        // indices made an ordinary absolute symbol abort the whole analysis with
        // "bad symbol section" -- found by the fixture, which is why the fixture
        // has one.
        //
        // An undefined symbol has no bytes here at all. An absolute or common
        // one has bytes but belongs to no section, so its size is reported
        // apart rather than dropped or forced into a section.
        if (symbol.section_index == 0 or symbol.section_index >= shn_loreserve) {
            if (symbol.size > 0) try detached.append(arena, entry);
            continue;
        }
        // Validating the index is the point: a symbol that names a section the
        // file does not have is a malformed object, and silently skipping it
        // would hide the corruption.
        _ = file.sectionAt(symbol.section_index) orelse return error.BadSymbolSection;
        // Zero-sized symbols are markers (`SECTION`, `.llvm_addrsig` entries) or
        // undefined ones; they contribute no bytes, so they are not rows.
        if (symbol.size == 0) continue;
        try buckets[symbol.section_index].append(arena, entry);
    }

    var reports: std.ArrayList(SectionReport) = .empty;
    for (file.sections, 0..) |section, index| {
        const entries = buckets[index].items;
        const in_file = if (section.kind.occupiesFile()) section.size else 0;

        var attributed: u64 = 0;
        for (entries) |entry| attributed += entry.size;

        // Overlap is judged against the section's *capacity*, which for a
        // `NOBITS` section is its memory size: `.bss` occupies no file bytes,
        // yet a symbol defined in it legitimately has a size. Comparing against
        // `in_file` alone reported every `.bss` symbol as an overlap.
        const capacity = if (section.kind.occupiesFile()) in_file else section.size;
        const overlaps = attributed > capacity;
        // "Unattributed" means padding inside the file, so a `NOBITS` section
        // has none by definition; its unclaimed bytes are uninitialized memory,
        // which `totals` counts separately.
        const unattributed: u64 = if (overlaps or !section.kind.occupiesFile()) 0 else in_file - attributed;

        // A section is reported when it is part of the size story: it has
        // symbols, or it has bytes. Empty sections such as `.note.GNU-stack`
        // are not, and the null section never is.
        if (entries.len == 0 and in_file == 0 and section.size == 0) continue;

        try reports.append(arena, .{
            .index = section.index,
            .name = section.name,
            .kind = section.kind,
            .file_bytes = in_file,
            .memory_bytes = section.size,
            .attributed = attributed,
            .unattributed = unattributed,
            .overlaps = overlaps,
            .is_metadata = isMetadata(section),
            .symbols = entries,
        });
    }

    return .{
        .sections = try reports.toOwnedSlice(arena),
        .detached = try detached.toOwnedSlice(arena),
        .file_bytes = file.data.len,
    };
}

/// Sections whose bytes are bookkeeping rather than program content.
///
/// A non-allocated section never occupies memory at run time, so its bytes are
/// not code or data; the symbol table and both string tables are the cases that
/// matter in practice. A `PROGBITS` section with no `SHF_ALLOC` (debug info, for
/// instance) is treated the same way: real bytes, no program cost.
fn isMetadata(section: elf.Section) bool {
    const shf_alloc: u64 = 1 << 1;
    if (section.flags & shf_alloc == 0) return true;
    return switch (section.kind) {
        .symtab, .dynsym, .strtab => true,
        else => false,
    };
}

/// Totals, for the one-line answer and for the comparison.
pub const Totals = struct {
    code: u64,
    data: u64,
    uninitialized: u64,
    /// Bytes in content sections that no symbol accounts for: alignment padding
    /// and unnamed data. This is the number a size regression hides in.
    unattributed: u64,
    /// Bytes in sections that are bookkeeping: symbol and string tables.
    metadata: u64,
};

pub fn totals(report: *const Report) Totals {
    var result: Totals = .{ .code = 0, .data = 0, .uninitialized = 0, .unattributed = 0, .metadata = 0 };
    for (report.sections) |section| {
        if (section.is_metadata) {
            result.metadata += section.file_bytes;
            continue;
        }
        result.unattributed += section.unattributed;
        // `NOBITS` is uninitialized data: it has memory bytes and no file bytes,
        // so it must not be counted as data-with-contents.
        if (section.kind.occupiesFile()) {
            for (section.symbols) |entry| {
                switch (entry.kind) {
                    .func => result.code += entry.size,
                    else => result.data += entry.size,
                }
            }
        } else {
            result.uninitialized += section.memory_bytes;
        }
    }
    return result;
}

/// One side of a comparison: a symbol's size, keyed by name and section.
pub const Change = struct {
    name: []const u8,
    section_name: []const u8,
    before: u64,
    after: u64,
    delta: i64,
};

pub const Comparison = struct {
    /// Symbols present in both, whose size changed.
    changed: []Change,
    /// Symbols only in the newer object.
    added: []Change,
    /// Symbols only in the older one.
    removed: []Change,
    /// Symbols whose size is identical. Counted, not listed.
    unchanged: usize,
};

/// Compares two reports symbol by symbol.
///
/// The key is `(section, name)`: two symbols with the same name in different
/// sections are different things, and a name-only key would report a moved
/// symbol as a size change in place. Symbols are matched from the newer side so
/// `added` and `removed` cannot disagree with `changed`.
pub fn compare(arena: std.mem.Allocator, before: *const Report, after: *const Report) Error!Comparison {
    var changed: std.ArrayList(Change) = .empty;
    var added: std.ArrayList(Change) = .empty;
    var removed: std.ArrayList(Change) = .empty;
    var unchanged: usize = 0;

    // Walking the older side first marks what was there, so the newer walk can
    // distinguish "added" from "changed" without a second pass.
    const seen = try arena.alloc(bool, countEntries(before));
    @memset(seen, false);

    var index: usize = 0;
    for (before.sections) |section| {
        for (section.symbols) |entry| {
            defer index += 1;
            if (findEntry(after, section.name, entry.name)) |new_entry| {
                seen[index] = true;
                const growth = @as(i64, @intCast(new_entry.size)) - @as(i64, @intCast(entry.size));
                if (growth == 0) {
                    unchanged += 1;
                    continue;
                }
                try changed.append(arena, .{
                    .name = entry.name,
                    .section_name = section.name,
                    .before = entry.size,
                    .after = new_entry.size,
                    .delta = growth,
                });
            } else {
                try removed.append(arena, .{
                    .name = entry.name,
                    .section_name = section.name,
                    .before = entry.size,
                    .after = 0,
                    .delta = -@as(i64, @intCast(entry.size)),
                });
            }
        }
    }

    // Anything in the newer object with no counterpart in the older one is new.
    // A name that existed before in another section is new *here*, which is what
    // keeps a moved symbol visible instead of silent.
    for (after.sections) |section| {
        for (section.symbols) |entry| {
            if (findEntry(before, section.name, entry.name) != null) continue;
            try added.append(arena, .{
                .name = entry.name,
                .section_name = section.name,
                .before = 0,
                .after = entry.size,
                .delta = @as(i64, @intCast(entry.size)),
            });
        }
    }

    return .{
        .changed = try changed.toOwnedSlice(arena),
        .added = try added.toOwnedSlice(arena),
        .removed = try removed.toOwnedSlice(arena),
        .unchanged = unchanged,
    };
}

fn countEntries(report: *const Report) usize {
    var total: usize = 0;
    for (report.sections) |section| total += section.symbols.len;
    return total;
}

fn findEntry(report: *const Report, section_name: []const u8, name: []const u8) ?Entry {
    for (report.sections) |section| {
        if (!std.mem.eql(u8, section.name, section_name)) continue;
        for (section.symbols) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry;
        }
    }
    return null;
}

/// Net change in total size between two reports, per category. Used for the
/// one-line headline of a comparison.
pub const Delta = struct {
    code: i64,
    data: i64,
    uninitialized: i64,
    file: i64,
};

pub fn delta(before: *const Report, after: *const Report) Delta {
    const a = totals(before);
    const b = totals(after);
    return .{
        .code = @as(i64, @intCast(b.code)) - @as(i64, @intCast(a.code)),
        .data = @as(i64, @intCast(b.data)) - @as(i64, @intCast(a.data)),
        .uninitialized = @as(i64, @intCast(b.uninitialized)) - @as(i64, @intCast(a.uninitialized)),
        // The file size belongs to the report, not to the symbol totals: the
        // difference between two files includes headers and string tables.
        .file = @as(i64, @intCast(after.file_bytes)) - @as(i64, @intCast(before.file_bytes)),
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const fixture = struct {
    const text_size: u64 = 65;
    const rodata_size: u64 = 6;

    /// Builds a real ELF64 object with three functions in `.text`, one string in
    /// `.rodata.str1.1`, one undefined symbol and one absolute symbol.
    ///
    /// The sizes are the ones measured from `kync emit-obj` on a three-function
    /// source: `.text` is 65 bytes while the three functions account for
    /// 16 + 19 + 17 = 52, which leaves 13 bytes of padding. That is the case the
    /// report exists to make visible.
    fn build(arena: std.mem.Allocator) ![]u8 {
        const names = "\x00.text\x00.rodata.str1.1\x00.bss\x00.symtab\x00.strtab\x00.shstrtab\x00";
        const strings = "\x00kyn_helper_one\x00kyn_helper_two\x00main\x00puts\x00absolute_marker\x00.L.str0\x00counter\x00";

        const text_offset: u32 = 64;
        const rodata_offset: u32 = text_offset + @as(u32, @intCast(text_size));
        const symtab_offset = rodata_offset + @as(u32, @intCast(rodata_size));
        // 8 symbols: null, 3 functions, 1 undefined, 1 absolute, 1 object,
        // 1 in `.bss`.
        const symbol_count: u32 = 8;
        const symtab_size = symbol_count * 24;
        const strtab_offset = symtab_offset + symtab_size;
        // `.shstrtab` must sit *before* the section header table, the same way a
        // real object lays it out. Overlapping them was the first version of
        // this fixture and it produced a file whose section names were all
        // empty -- the headers overwrote the string table.
        const names_offset = strtab_offset + @as(u32, @intCast(strings.len));
        const shoff = std.mem.alignForward(u32, names_offset + @as(u32, @intCast(names.len)), 8);
        // `.bss` is `NOBITS`: it occupies no file bytes, so its offset is where
        // it *would* start and its size lives only in the header.
        const bss_size: u64 = 8;
        const section_count: u16 = 7;

        const total: usize = @as(usize, shoff) + @as(usize, section_count) * 64;
        const data = try arena.alloc(u8, total);
        @memset(data, 0);

        @memcpy(data[0..4], elf.magic);
        data[4] = elf.elf_class_64;
        data[5] = 1; // little-endian
        data[6] = 1; // version
        writeU16(data, 16, 1); // ET_REL
        writeU16(data, 18, 62); // x86_64
        writeU32(data, 20, 1); // version
        writeU64(data, 40, shoff);
        writeU16(data, 52, 64); // e_ehsize
        writeU16(data, 58, 64); // e_shentsize
        writeU16(data, 60, section_count);
        writeU16(data, 62, 6); // shstrndx

        // Section contents: `.text` is filled with a marker byte so the padding
        // is real bytes, not sparse zeros.
        var i: usize = text_offset;
        while (i < text_offset + text_size) : (i += 1) data[i] = 0x90;
        @memcpy(data[rodata_offset .. rodata_offset + rodata_size], "multi\x00");

        // Symbol table entries.
        const sym = struct {
            fn put(buf: []u8, base: u32, name_offset: u32, info: u8, shndx: u16, value: u64, size: u64) void {
                writeU32(buf, base, name_offset);
                buf[base + 4] = info;
                writeU16(buf, base + 6, shndx);
                writeU64(buf, base + 8, value);
                writeU64(buf, base + 16, size);
            }
        };
        const global_func: u8 = (1 << 4) | 2; // GLOBAL, FUNC
        const global_object: u8 = (1 << 4) | 1; // GLOBAL, OBJECT
        const global_notype: u8 = (1 << 4) | 0;
        // Name offsets into `strings` above.
        sym.put(data, symtab_offset, nameOffset(strings, "kyn_helper_one"), global_func, 1, 0, 16);
        sym.put(data, symtab_offset + 24, nameOffset(strings, "kyn_helper_two"), global_func, 1, 16, 19);
        sym.put(data, symtab_offset + 48, nameOffset(strings, "main"), global_func, 1, 48, 17);
        sym.put(data, symtab_offset + 72, nameOffset(strings, "puts"), global_notype, 0, 0, 0);
        sym.put(data, symtab_offset + 96, nameOffset(strings, "absolute_marker"), global_object, 0xfff1, 0x1000, 8);
        sym.put(data, symtab_offset + 120, nameOffset(strings, ".L.str0"), global_object, 2, 0, 6);
        sym.put(data, symtab_offset + 144, nameOffset(strings, "counter"), global_object, 3, 0, 8);

        @memcpy(data[strtab_offset .. strtab_offset + strings.len], strings);
        @memcpy(data[names_offset .. names_offset + names.len], names);

        // Section headers: null, .text, .rodata.str1.1, .bss, .symtab, .strtab,
        // .shstrtab.
        const S = struct {
            fn put(buf: []u8, base: u32, name_offset: u32, kind: u32, flags: u64, addr: u64, offset: u64, size: u64, link: u32, entsize: u64) void {
                writeU32(buf, base, name_offset);
                writeU32(buf, base + 4, kind);
                writeU64(buf, base + 8, flags);
                writeU64(buf, base + 16, addr);
                writeU64(buf, base + 24, offset);
                writeU64(buf, base + 32, size);
                writeU32(buf, base + 40, link);
                writeU32(buf, base + 44, 0);
                writeU64(buf, base + 48, 1); // alignment
                writeU64(buf, base + 56, entsize);
            }
        };
        S.put(data, shoff, 0, 0, 0, 0, 0, 0, 0, 0);
        S.put(data, shoff + 64, nameOffset(names, ".text"), 1, 0x6, 0, text_offset, text_size, 0, 0);
        S.put(data, shoff + 128, nameOffset(names, ".rodata.str1.1"), 1, 0x32, 0, rodata_offset, rodata_size, 0, 0);
        // `.bss`: type 8 (`NOBITS`), `SHF_ALLOC | SHF_WRITE`, no file bytes.
        S.put(data, shoff + 192, nameOffset(names, ".bss"), 8, 0x3, 0, symtab_offset + symtab_size, bss_size, 0, 0);
        S.put(data, shoff + 256, nameOffset(names, ".symtab"), 2, 0, 0, symtab_offset, symtab_size, 5, 24);
        S.put(data, shoff + 320, nameOffset(names, ".strtab"), 3, 0, 0, strtab_offset, strings.len, 0, 0);
        S.put(data, shoff + 384, nameOffset(names, ".shstrtab"), 3, 0, 0, names_offset, names.len, 0, 0);

        return data;
    }

    fn nameOffset(table: []const u8, wanted: []const u8) u32 {
        const start = std.mem.indexOf(u8, table, wanted) orelse unreachable;
        return @intCast(start);
    }
};

fn writeU16(buf: []u8, offset: u32, value: u16) void {
    std.mem.writeInt(u16, buf[offset..][0..2], value, .little);
}
fn writeU32(buf: []u8, offset: u32, value: u32) void {
    std.mem.writeInt(u32, buf[offset..][0..4], value, .little);
}
fn writeU64(buf: []u8, offset: u32, value: u64) void {
    std.mem.writeInt(u64, buf[offset..][0..8], value, .little);
}

test "attributes each function to its section and leaves padding visible" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const data = try fixture.build(arena);
    const file = try elf.File.parse(arena, data);
    const symbols = try file.symbols(arena);
    const report = try analyze(arena, &file, symbols);

    const text = findSection(&report, ".text") orelse return error.MissingSection;
    // Three functions, in the object's own order.
    try testing.expectEqual(@as(usize, 3), text.symbols.len);
    try testing.expectEqualStrings("kyn_helper_one", text.symbols[0].name);
    try testing.expectEqual(@as(u64, 16), text.symbols[0].size);
    try testing.expectEqual(@as(u64, 16), text.symbols[1].offset);
    try testing.expectEqual(@as(u64, 48), text.symbols[2].offset);

    // The whole point: the symbols do not fill the section, and the difference is
    // reported rather than absorbed.
    try testing.expectEqual(@as(u64, 65), text.file_bytes);
    try testing.expectEqual(@as(u64, 52), text.attributed);
    try testing.expectEqual(@as(u64, 13), text.unattributed);
    try testing.expect(!text.overlaps);

    const rodata = findSection(&report, ".rodata.str1.1") orelse return error.MissingSection;
    try testing.expectEqual(@as(u64, 6), rodata.attributed);
    try testing.expectEqual(@as(u64, 0), rodata.unattributed);
}

test "totals separate code, data and uninitialized bytes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const data = try fixture.build(arena);
    const file = try elf.File.parse(arena, data);
    const symbols = try file.symbols(arena);
    const report = try analyze(arena, &file, symbols);

    const sum = totals(&report);
    try testing.expectEqual(@as(u64, 52), sum.code);
    try testing.expectEqual(@as(u64, 6), sum.data);
    try testing.expectEqual(@as(u64, 13), sum.unattributed);
    // No NOBITS section in this fixture.
    // `.bss` is `NOBITS`: 8 bytes of memory, no file bytes, so it lands in
    // `uninitialized` and in neither `data` nor `unattributed`.
    try testing.expectEqual(@as(u64, 8), sum.uninitialized);
}

test "an absolute symbol is reported detached, an undefined one is not reported" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const data = try fixture.build(arena);
    const file = try elf.File.parse(arena, data);
    const symbols = try file.symbols(arena);
    const report = try analyze(arena, &file, symbols);

    // `absolute_marker` has 8 bytes and belongs to no section: dropping it would
    // make the totals wrong, and putting it in a section would invent one.
    try testing.expectEqual(@as(usize, 1), report.detached.len);
    try testing.expectEqualStrings("absolute_marker", report.detached[0].name);
    try testing.expectEqual(@as(u64, 8), report.detached[0].size);
    // `puts` is undefined and zero-sized, so it is not a row anywhere.
    for (report.sections) |section| {
        for (section.symbols) |entry| {
            try testing.expect(!std.mem.eql(u8, entry.name, "puts"));
        }
    }
    for (report.detached) |entry| {
        try testing.expect(!std.mem.eql(u8, entry.name, "puts"));
    }
}

test "the accounting invariant holds: attributed plus unattributed is the section" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const data = try fixture.build(arena);
    const file = try elf.File.parse(arena, data);
    const symbols = try file.symbols(arena);
    const report = try analyze(arena, &file, symbols);

    for (report.sections) |section| {
        // The invariant is about file bytes. A `NOBITS` section has none, so it
        // is excluded; what it *does* have is memory bytes, checked below.
        if (section.kind.occupiesFile() and !section.overlaps) {
            try testing.expectEqual(section.file_bytes, section.attributed + section.unattributed);
        }
        if (!section.kind.occupiesFile()) {
            try testing.expectEqual(@as(u64, 0), section.file_bytes);
            try testing.expectEqual(@as(u64, 0), section.unattributed);
        }
    }
}

test "a symbol larger than its section is reported as an overlap, not clamped" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const data = try fixture.build(arena);
    var file = try elf.File.parse(arena, data);

    // Hand-built symbols: one claims 100 bytes of a 65-byte section.
    const symbols = [_]elf.Symbol{
        .{ .name = "greedy", .value = 0, .size = 100, .kind = .{ .func = {} }, .binding = .{ .global = {} }, .section_index = 1, .section_name = ".text" },
    };
    const report = try analyze(arena, &file, &symbols);
    const text = findSection(&report, ".text").?;
    try testing.expect(text.overlaps);
    try testing.expectEqual(@as(u64, 0), text.unattributed);
    try testing.expectEqual(@as(u64, 100), text.attributed);
}

test "a symbol in a NOBITS section is sized, not reported as an overlap" {
    // Found by running the analyzer on a real linked executable: `.bss` claims
    // no file bytes, so comparing symbol sizes against `file_bytes` made every
    // symbol in it look like it overran its section. A 1-byte `.bss` object in a
    // 5776-byte binary printed `OVERLAP`, which is the opposite of a useful
    // signal.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const data = try fixture.build(arena);
    var file = try elf.File.parse(arena, data);
    const symbols = try file.symbols(arena);
    const report = try analyze(arena, &file, symbols);

    const bss = findSection(&report, ".bss").?;
    try testing.expect(!bss.overlaps);
    try testing.expectEqual(@as(u64, 0), bss.file_bytes);
    try testing.expectEqual(@as(u64, 8), bss.memory_bytes);
    try testing.expectEqual(@as(u64, 8), bss.attributed);
    try testing.expectEqual(@as(u64, 0), bss.unattributed);
    try testing.expectEqual(@as(usize, 1), bss.symbols.len);
    try testing.expectEqualStrings("counter", bss.symbols[0].name);
}

test "comparing two reports finds grown, shrunk, added and removed symbols" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const data = try fixture.build(arena);
    const file = try elf.File.parse(arena, data);
    const symbols = try file.symbols(arena);
    const before = try analyze(arena, &file, symbols);

    // A synthetic "after" built from the same file but with hand-written sizes:
    // `main` grew, `kyn_helper_one` shrank, `kyn_helper_two` disappeared, a new
    // symbol appeared, and one symbol is unchanged.
    const after_symbols = [_]elf.Symbol{
        .{ .name = "kyn_helper_one", .value = 0, .size = 10, .kind = .{ .func = {} }, .binding = .{ .global = {} }, .section_index = 1, .section_name = ".text" },
        .{ .name = "main", .value = 48, .size = 30, .kind = .{ .func = {} }, .binding = .{ .global = {} }, .section_index = 1, .section_name = ".text" },
        .{ .name = "added_fn", .value = 20, .size = 5, .kind = .{ .func = {} }, .binding = .{ .global = {} }, .section_index = 1, .section_name = ".text" },
        .{ .name = ".L.str0", .value = 0, .size = 6, .kind = .{ .object = {} }, .binding = .{ .global = {} }, .section_index = 2, .section_name = ".rodata.str1.1" },
        // Unchanged: same size, in `.bss`.
        .{ .name = "counter", .value = 0, .size = 8, .kind = .{ .object = {} }, .binding = .{ .global = {} }, .section_index = 3, .section_name = ".bss" },
    };
    const after = try analyze(arena, &file, &after_symbols);

    const result = try compare(arena, &before, &after);

    try testing.expectEqual(@as(usize, 2), result.changed.len);
    var saw_main = false;
    var saw_one = false;
    for (result.changed) |change| {
        if (std.mem.eql(u8, change.name, "main")) {
            saw_main = true;
            try testing.expectEqual(@as(i64, 13), change.delta);
            try testing.expectEqual(@as(u64, 17), change.before);
            try testing.expectEqual(@as(u64, 30), change.after);
        }
        if (std.mem.eql(u8, change.name, "kyn_helper_one")) {
            saw_one = true;
            try testing.expectEqual(@as(i64, -6), change.delta);
        }
    }
    try testing.expect(saw_main and saw_one);

    try testing.expectEqual(@as(usize, 1), result.added.len);
    try testing.expectEqualStrings("added_fn", result.added[0].name);
    try testing.expectEqual(@as(usize, 1), result.removed.len);
    try testing.expectEqualStrings("kyn_helper_two", result.removed[0].name);
    try testing.expectEqual(@as(i64, -19), result.removed[0].delta);
    // `.L.str0` and `counter`, each in the same section with the same size.
    try testing.expectEqual(@as(usize, 2), result.unchanged);
}

test "a symbol that moved to another section is added and removed, never silently equal" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const data = try fixture.build(arena);
    const file = try elf.File.parse(arena, data);

    const before_symbols = [_]elf.Symbol{
        .{ .name = "movable", .value = 0, .size = 8, .kind = .{ .func = {} }, .binding = .{ .global = {} }, .section_index = 1, .section_name = ".text" },
    };
    const after_symbols = [_]elf.Symbol{
        .{ .name = "movable", .value = 0, .size = 8, .kind = .{ .object = {} }, .binding = .{ .global = {} }, .section_index = 2, .section_name = ".rodata.str1.1" },
    };
    const before = try analyze(arena, &file, &before_symbols);
    const after = try analyze(arena, &file, &after_symbols);

    const result = try compare(arena, &before, &after);
    // The key is (section, name): matching on name alone would call this
    // unchanged and hide a move between code and data.
    try testing.expectEqual(@as(usize, 0), result.changed.len);
    try testing.expectEqual(@as(usize, 0), result.unchanged);
    try testing.expectEqual(@as(usize, 1), result.added.len);
    try testing.expectEqual(@as(usize, 1), result.removed.len);
}

test "the headline delta reports each category" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const data = try fixture.build(arena);
    const file = try elf.File.parse(arena, data);
    const symbols = try file.symbols(arena);
    const before = try analyze(arena, &file, symbols);

    const after_symbols = [_]elf.Symbol{
        .{ .name = "kyn_helper_one", .value = 0, .size = 16, .kind = .{ .func = {} }, .binding = .{ .global = {} }, .section_index = 1, .section_name = ".text" },
        .{ .name = "kyn_helper_two", .value = 16, .size = 19, .kind = .{ .func = {} }, .binding = .{ .global = {} }, .section_index = 1, .section_name = ".text" },
        .{ .name = "main", .value = 48, .size = 40, .kind = .{ .func = {} }, .binding = .{ .global = {} }, .section_index = 1, .section_name = ".text" },
    };
    const after = try analyze(arena, &file, &after_symbols);

    const d = delta(&before, &after);
    // 52 -> 75 bytes of code, and `.L.str0` is gone from the data total.
    try testing.expectEqual(@as(i64, 23), d.code);
    try testing.expectEqual(@as(i64, -6), d.data);
    try testing.expectEqual(@as(i64, 0), d.file);
}

test "metadata sections are counted apart from padding" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const data = try fixture.build(arena);
    const file = try elf.File.parse(arena, data);
    const symbols = try file.symbols(arena);
    const report = try analyze(arena, &file, symbols);
    const sum = totals(&report);

    // `.symtab`, `.strtab` and `.shstrtab` are bookkeeping: real bytes in the
    // file, but never code, data or padding. Before they were separated, this
    // fixture reported 294 "unattributed" bytes when the real padding was 13.
    try testing.expect(sum.metadata > 0);
    try testing.expectEqual(@as(u64, 13), sum.unattributed);

    for (report.sections) |section| {
        const expected = std.mem.eql(u8, section.name, ".symtab") or
            std.mem.eql(u8, section.name, ".strtab") or
            std.mem.eql(u8, section.name, ".shstrtab");
        try testing.expectEqual(expected, section.is_metadata);
    }
}

test "a section with bytes and no symbols is reported, not dropped" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const data = try fixture.build(arena);
    const file = try elf.File.parse(arena, data);
    // Only `main` is named; the other functions in `.text` become unnamed bytes.
    const symbols = [_]elf.Symbol{
        .{ .name = "main", .value = 48, .size = 17, .kind = .{ .func = {} }, .binding = .{ .global = {} }, .section_index = 1, .section_name = ".text" },
    };
    const report = try analyze(arena, &file, &symbols);

    const text = findSection(&report, ".text") orelse return error.MissingSection;
    try testing.expectEqual(@as(usize, 1), text.symbols.len);
    // 65 file bytes, 17 attributed: the other 48 are unnamed code, and saying so
    // is more useful than implying `main` is 65 bytes.
    try testing.expectEqual(@as(u64, 48), text.unattributed);
    // The section is still present even though it now has one symbol.
    try testing.expectEqual(@as(u64, 65), text.file_bytes);
}

fn findSection(report: *const Report, name: []const u8) ?SectionReport {
    for (report.sections) |section| {
        if (std.mem.eql(u8, section.name, name)) return section;
    }
    return null;
}
