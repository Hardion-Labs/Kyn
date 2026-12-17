//! Recursive-descent parser with precedence climbing.
//!
//! The parser reports diagnostics through `Reporter` and performs local
//! recovery: an invalid declaration or statement is skipped up to the next
//! synchronization point so that one error does not hide the rest of the file.

const std = @import("std");
const types = @import("types.zig");
const source = @import("source.zig");
const token = @import("token.zig");
const ast = @import("ast.zig");
const diagnostics = @import("diagnostics.zig");

pub const Span = source.Span;
pub const Token = token.Token;
pub const Kind = token.Kind;

pub const Error = error{OutOfMemory};

pub const Parser = struct {
    allocator: std.mem.Allocator,
    tokens: []const Token,
    pos: usize = 0,
    reporter: *diagnostics.Reporter,

    pub fn init(allocator: std.mem.Allocator, tokens: []const Token, reporter: *diagnostics.Reporter) Parser {
        return .{ .allocator = allocator, .tokens = tokens, .reporter = reporter };
    }

    pub fn parse(self: *Parser) !*ast.Program {
        var decls: std.ArrayList(*ast.Decl) = .empty;
        var imports: std.ArrayList(ast.ImportDecl) = .empty;
        while (!self.check(.eof)) {
            const before = self.pos;
            if (self.check(.kw_import)) {
                if (try self.parseImport()) |imp| try imports.append(self.allocator, imp);
            } else if (try self.parseDecl()) |decl| {
                try decls.append(self.allocator, decl);
            }
            if (self.pos == before) {
                _ = self.advance();
            }
        }
        const program = try self.allocator.create(ast.Program);
        program.* = .{ .decls = try decls.toOwnedSlice(self.allocator), .imports = try imports.toOwnedSlice(self.allocator) };
        return program;
    }

    fn parseImport(self: *Parser) !?ast.ImportDecl {
        const start = self.advance();
        if (!self.check(.string_literal)) {
            try self.reporter.err("E0230", self.peek().span, "expected a quoted path after 'import'", .{});
            self.synchronize(.semicolon);
            _ = self.match(.semicolon);
            return null;
        }
        const path_token = self.advance();
        const path = try self.decodeString(path_token);
        var alias: ?[]const u8 = null;
        if (self.match(.kw_as)) {
            if (!self.check(.identifier)) {
                try self.reporter.err("E0236", self.peek().span, "expected module alias after 'as'", .{});
                self.synchronize(.semicolon);
                _ = self.match(.semicolon);
                return null;
            }
            alias = self.advance().lexeme;
        }
        const end = self.peek().span;
        _ = try self.expect(.semicolon, "after import path");
        return .{ .span = source.Span.join(start.span, end), .path = path, .alias = alias };
    }

    // ------------------------------------------------------------------
    // Token helpers
    // ------------------------------------------------------------------

    fn peek(self: *const Parser) Token {
        return self.tokens[self.pos];
    }

    fn peekAt(self: *const Parser, offset: usize) Token {
        const index = @min(self.pos + offset, self.tokens.len - 1);
        return self.tokens[index];
    }

    fn advance(self: *Parser) Token {
        const tok = self.tokens[self.pos];
        if (self.pos + 1 < self.tokens.len) self.pos += 1;
        return tok;
    }

    fn check(self: *const Parser, kind: Kind) bool {
        return self.peek().kind == kind;
    }

    fn match(self: *Parser, kind: Kind) bool {
        if (!self.check(kind)) return false;
        _ = self.advance();
        return true;
    }

    fn expect(self: *Parser, kind: Kind, context: []const u8) !bool {
        if (self.match(kind)) return true;
        try self.reporter.err("E0201", self.peek().span, "expected {s} {s}, found {s}", .{
            token.describe(kind),
            context,
            token.describe(self.peek().kind),
        });
        return false;
    }

    fn errorExpr(self: *Parser, span: Span) !*ast.Expr {
        const expr = try self.allocator.create(ast.Expr);
        expr.* = .{ .span = span, .kind = .{ .int_lit = .{ .value = 0 } } };
        return expr;
    }

    fn errorStmt(self: *Parser, span: Span) !*ast.Stmt {
        const stmt = try self.allocator.create(ast.Stmt);
        stmt.* = .{ .span = span, .kind = .{ .empty = {} } };
        return stmt;
    }

    // ------------------------------------------------------------------
    // Declarations
    // ------------------------------------------------------------------

    fn parseDecl(self: *Parser) !?*ast.Decl {
        const tok = self.peek();
        switch (tok.kind) {
            .kw_private => {
                const start = self.advance().span;
                const decl = (try self.parseDecl()) orelse return null;
                decl.is_public = false;
                decl.span = Span.join(start, decl.span);
                return decl;
            },
            .kw_fn => return try self.parseFn(false, false, false),
            .kw_extern => {
                const start = self.advance().span;
                const is_noreturn = self.check(.kw_noreturn);
                if (is_noreturn) _ = self.advance();
                if (!self.check(.kw_fn)) {
                    try self.reporter.err("E0202", self.peek().span, "expected 'fn' after 'extern'", .{});
                    return null;
                }
                _ = start;
                return try self.parseFn(true, false, is_noreturn);
            },
            .kw_export => {
                _ = self.advance();
                const is_noreturn = self.check(.kw_noreturn);
                if (is_noreturn) {
                    _ = self.advance();
                    // `parseFn` consumes the `fn` token itself.
                    if (!self.check(.kw_fn)) {
                        try self.reporter.err("E0201", self.peek().span, "expected 'fn' after 'noreturn', found {s}", .{token.describe(self.peek().kind)});
                        return null;
                    }
                    return try self.parseFn(false, true, true);
                }
                if (self.check(.kw_fn)) return try self.parseFn(false, true, false);
                // `export` also names a global variable's symbol, so a C object
                // links against the spelling the declaration used.
                if (self.check(.kw_const) or self.check(.kw_var) or self.check(.kw_let)) {
                    const decl = (try self.parseGlobalVar()) orelse return null;
                    switch (decl.kind) {
                        .var_decl => |vd| vd.is_export = true,
                        else => unreachable,
                    }
                    return decl;
                }
                try self.reporter.err("E0203", self.peek().span, "expected 'fn', 'const', 'var' or 'let' after 'export'", .{});
                return null;
            },
            // `noreturn` is a function modifier like `extern` and `export`,
            // and may stand before either of them or directly before `fn`:
            // `noreturn fn`, `extern noreturn fn`, `noreturn export fn`.
            .kw_noreturn => {
                _ = self.advance();
                if (self.check(.kw_extern)) {
                    _ = self.advance();
                    if (!self.check(.kw_fn)) {
                        try self.reporter.err("E0202", self.peek().span, "expected 'fn' after 'extern'", .{});
                        return null;
                    }
                    return try self.parseFn(true, false, true);
                }
                // `parseFn` consumes the `fn` token itself, so these branches
                // only verify it is there.
                if (self.check(.kw_export)) {
                    _ = self.advance();
                    if (!self.check(.kw_fn)) {
                        try self.reporter.err("E0201", self.peek().span, "expected 'fn' after 'noreturn', found {s}", .{token.describe(self.peek().kind)});
                        return null;
                    }
                    return try self.parseFn(false, true, true);
                }
                if (!self.check(.kw_fn)) {
                    try self.reporter.err("E0201", self.peek().span, "expected 'fn' after 'noreturn', found {s}", .{token.describe(self.peek().kind)});
                    return null;
                }
                return try self.parseFn(false, false, true);
            },
            .kw_struct => return try self.parseStruct(false, false, 0),
            .kw_union => return try self.parseStruct(true, false, 0),
            .kw_packed => {
                // `packed` is a modifier, not a declaration: it takes its
                // meaning from the aggregate keyword that follows it. `align(N)`
                // is the other one, and the two may appear in either order.
                const packed_span = self.advance().span;
                const align_ = try self.parseOptionalAlign(packed_span);
                if (self.check(.kw_struct)) return try self.parseStruct(false, true, align_);
                if (self.check(.kw_union)) return try self.parseStruct(true, true, align_);
                try self.reporter.err("E0484", packed_span, "'packed' is only allowed before a 'struct' or 'union' declaration", .{});
                self.synchronize(.semicolon);
                return null;
            },
            .kw_enum => return try self.parseEnum(),
            .identifier => {
                // `align(N)` may open a declaration on its own, and `align` is not
                // a keyword, so this is where an ordinary identifier is told apart
                // from the modifier: only `align(` is a modifier, and a bare name
                // keeps the generic error below.
                const next_kind = self.peekAt(1).kind;
                if (std.mem.eql(u8, tok.lexeme, "_Static_assert") and next_kind == .l_paren) {
                    return try self.parseStaticAssert();
                }
                const is_align = std.mem.eql(u8, tok.lexeme, "align") and next_kind == .l_paren;
                if (is_align) {
                    const align_start = self.peek().span;
                    const align_ = try self.parseOptionalAlign(align_start);
                    const is_packed_modifier = self.check(.kw_packed);
                    if (is_packed_modifier) _ = self.advance();
                    if (self.check(.kw_struct)) return try self.parseStruct(false, is_packed_modifier, align_);
                    if (self.check(.kw_union)) return try self.parseStruct(true, is_packed_modifier, align_);
                    try self.reporter.err("E0492", align_start, "'align(N)' is only allowed before a 'struct' or 'union' declaration", .{});
                    self.synchronize(.semicolon);
                    return null;
                }
                try self.reporter.err("E0204", tok.span, "expected a declaration, found {s}", .{token.describe(tok.kind)});
                self.synchronize(.semicolon);
                return null;
            },
            .kw_const, .kw_var, .kw_let => return try self.parseGlobalVar(),
            else => {
                try self.reporter.err("E0204", tok.span, "expected a declaration, found {s}", .{token.describe(tok.kind)});
                self.synchronize(.semicolon);
                return null;
            },
        }
    }

    /// `atomic_load(p, order)` and the other atomic builtins are recognized
    /// here, like `va_arg()`: the order (or, for a compare-exchange, the two
    /// orders) is a bare name read by this rule, so no word is reserved. A
    /// function cannot take a builtin's name, because a call to it would be
    /// read as the builtin.
    fn atomicAccess(self: *Parser, callee: *ast.Expr, args: []*ast.Expr) !?ast.Expr.Kind {
        if (callee.kind != .ident) return null;
        const name = callee.kind.ident.name;
        const Op = enum { load, store, exchange, compare_exchange, fetch, fence };
        const op: Op = if (std.mem.eql(u8, name, "atomic_load"))
            .load
        else if (std.mem.eql(u8, name, "atomic_store"))
            .store
        else if (std.mem.eql(u8, name, "atomic_exchange"))
            .exchange
        else if (std.mem.eql(u8, name, "atomic_compare_exchange"))
            .compare_exchange
        else if (std.mem.eql(u8, name, "atomic_fetch_add") or
            std.mem.eql(u8, name, "atomic_fetch_sub") or
            std.mem.eql(u8, name, "atomic_fetch_and") or
            std.mem.eql(u8, name, "atomic_fetch_or") or
            std.mem.eql(u8, name, "atomic_fetch_xor"))
            .fetch
        else if (std.mem.eql(u8, name, "atomic_fence"))
            .fence
        else
            return null;
        const want: usize = switch (op) {
            .load => 2,
            .store, .exchange, .fetch => 3,
            .compare_exchange => 5,
            .fence => 1,
        };
        if (args.len != want) {
            try self.reporter.err("E0524", callee.span, "'{s}' takes {d} arguments", .{ name, want });
            return null;
        }
        // An order argument must be a bare identifier. Anything else is read
        // as an unknown order, the same diagnostic as a misspelled name.
        const orderAt = struct {
            fn parse(e: *ast.Expr) ?types.MemoryOrder {
                if (e.kind != .ident) return null;
                return types.MemoryOrder.fromName(e.kind.ident.name);
            }
        }.parse;
        if (op == .compare_exchange) {
            const success = orderAt(args[3]) orelse {
                try self.reporter.err("E0523", args[3].span, "unknown memory order; expected relaxed, acquire, release, acq_rel or seq_cst", .{});
                return null;
            };
            const failure = orderAt(args[4]) orelse {
                try self.reporter.err("E0523", args[4].span, "unknown memory order; expected relaxed, acquire, release, acq_rel or seq_cst", .{});
                return null;
            };
            return .{ .atomic_compare_exchange = .{ .ptr = args[0], .expected = args[1], .desired = args[2], .success = success, .failure = failure } };
        }
        const order_index: usize = if (op == .fence) 0 else want - 1;
        const order = orderAt(args[order_index]) orelse {
            try self.reporter.err("E0523", args[order_index].span, "unknown memory order; expected relaxed, acquire, release, acq_rel or seq_cst", .{});
            return null;
        };
        return switch (op) {
            .load => .{ .atomic_load = .{ .ptr = args[0], .order = order } },
            .store => .{ .atomic_store = .{ .ptr = args[0], .value = args[1], .order = order } },
            .exchange => .{ .atomic_exchange = .{ .ptr = args[0], .value = args[1], .order = order } },
            .fetch => .{ .atomic_fetch = .{ .op = atomicFetchOp(name), .ptr = args[0], .value = args[1], .order = order } },
            .fence => .{ .atomic_fence = .{ .order = order } },
            .compare_exchange => unreachable,
        };
    }

    /// The read-modify-write an `atomic_fetch_*` name selects. The name was
    /// matched by `atomicAccess`, so only its suffix decides.
    fn atomicFetchOp(name: []const u8) types.AtomicRmwOp {
        if (std.mem.endsWith(u8, name, "_add")) return .add;
        if (std.mem.endsWith(u8, name, "_sub")) return .sub;
        if (std.mem.endsWith(u8, name, "_and")) return .bit_and;
        if (std.mem.endsWith(u8, name, "_or")) return .bit_or;
        return .bit_xor;
    }

    fn parseFn(self: *Parser, is_extern: bool, is_export: bool, is_noreturn: bool) !?*ast.Decl {
        const start = self.peek().span;
        _ = try self.expect(.kw_fn, "to begin function declaration");
        if (!self.check(.identifier)) {
            try self.reporter.err("E0205", self.peek().span, "expected function name, found {s}", .{token.describe(self.peek().kind)});
            return null;
        }
        const name_tok = self.advance();
        const atomic_builtins = [_][]const u8{
            "atomic_load",             "atomic_store",     "atomic_exchange",
            "atomic_compare_exchange", "atomic_fetch_add", "atomic_fetch_sub",
            "atomic_fetch_and",        "atomic_fetch_or",  "atomic_fetch_xor",
            "atomic_fence",
        };
        for (atomic_builtins) |builtin| {
            if (std.mem.eql(u8, name_tok.lexeme, builtin)) {
                try self.reporter.err("E0525", name_tok.span, "'{s}' is a builtin and cannot be declared as a function", .{name_tok.lexeme});
                break;
            }
        }

        var params: std.ArrayList(ast.Param) = .empty;
        var is_variadic = false;
        if (try self.expect(.l_paren, "after function name")) {
            if (!self.check(.r_paren)) {
                while (true) {
                    // The parameter list ends at `...`, which is the variadic
                    // marker rather than a parameter: it carries no name, so it
                    // is consumed here and the loop stops.
                    if (self.check(.ellipsis)) {
                        is_variadic = true;
                        _ = self.advance();
                        break;
                    }
                    if (!self.check(.identifier)) {
                        try self.reporter.err("E0206", self.peek().span, "expected parameter name, found {s}", .{token.describe(self.peek().kind)});
                        break;
                    }
                    const param_name = self.advance();
                    if (!try self.expect(.colon, "after parameter name")) break;
                    const ty_expr = (try self.parseType()) orelse break;
                    try params.append(self.allocator, .{
                        .span = Span.join(param_name.span, ty_expr.span),
                        .name = param_name.lexeme,
                        .ty_expr = ty_expr,
                    });
                    if (!self.match(.comma)) break;
                }
            }
            _ = try self.expect(.r_paren, "after parameter list");
        }

        var ret_expr: ?*ast.TypeExpr = null;
        if (self.isTypeStart()) {
            ret_expr = try self.parseType();
        }

        // `throws E` follows the return type. The clause is parsed here rather
        // than inside `parseType` so a function *declaration* and a function
        // *type* share one rule for where the clause sits.
        var throws_expr: ?*ast.TypeExpr = null;
        if (self.match(.kw_throws)) {
            if (self.isTypeStart()) {
                throws_expr = try self.parseType();
            } else {
                try self.reporter.err("E0221", self.peek().span, "expected an error enum type after 'throws'", .{});
            }
        }

        var body: ?*ast.Block = null;
        if (!is_extern) {
            // An `export fn` with a body may receive an unspecified trailing
            // list, because C is what calls it and `va_arg()` walks the arguments
            // it appended. A plain Kyn function is called only from Kyn, where a
            // fixed signature is checked at the call site, so a variadic one would
            // be unusable: it has no C caller to supply the tail.
            if (is_variadic and !is_export) {
                try self.reporter.err("E0474", name_tok.span, "variadic function '{s}' must be 'export' or 'extern'; a Kyn function is called with a fixed signature", .{name_tok.lexeme});
            }
            body = try self.parseBlock();
        } else {
            _ = try self.expect(.semicolon, "after extern function declaration");
        }

        const fn_decl = try self.allocator.create(ast.FnDecl);
        fn_decl.* = .{
            .span = Span.join(start, if (body) |b| b.span else self.peek().span),
            .name = name_tok.lexeme,
            .params = try params.toOwnedSlice(self.allocator),
            .is_variadic = is_variadic,
            .ret_expr = ret_expr,
            .throws_expr = throws_expr,
            .body = body,
            .is_extern = is_extern,
            .is_export = is_export,
            .is_noreturn = is_noreturn,
        };

        const decl = try self.allocator.create(ast.Decl);
        decl.* = .{
            .span = Span.join(start, if (body) |b| b.span else self.peek().span),
            .kind = .{ .fn_decl = fn_decl },
        };
        return decl;
    }

    /// `align` is not a keyword, so `align(16)` is an identifier followed by a
    /// parenthesised integer. Recognising it here rather than reserving the word
    /// keeps `align` usable as an ordinary name.
    fn parseOptionalAlign(self: *Parser, modifier_span: Span) !u32 {
        if (!self.check(.identifier)) return 0;
        if (!std.mem.eql(u8, self.peek().lexeme, "align")) return 0;
        _ = self.advance();
        if (!try self.expect(.l_paren, "after 'align'")) return 0;
        const value_span = self.peek().span;
        if (self.peek().kind != .int_literal) {
            try self.reporter.err("E0490", value_span, "expected an integer alignment after 'align('", .{});
            return 0;
        }
        const tok = self.advance();
        _ = try self.expect(.r_paren, "to close 'align('");
        const value = std.fmt.parseInt(u32, tok.lexeme, 0) catch {
            try self.reporter.err("E0490", value_span, "alignment '{s}' is not an integer", .{tok.lexeme});
            return 0;
        };
        // A power of two is what both the layout and the emitted annotation need;
        // anything else has no meaning as an alignment.
        if (value == 0 or (value & (value - 1)) != 0) {
            try self.reporter.err("E0491", value_span, "alignment {d} is not a power of two", .{value});
            return 0;
        }
        if (value > 4096) {
            try self.reporter.err("E0491", value_span, "alignment {d} is larger than the 4096-byte maximum", .{value});
            return 0;
        }
        _ = modifier_span;
        return value;
    }

    /// Parses an anonymous member -- an inline `struct`/`union` with no name --
    /// and appends it with an empty name. Returns false when the anonymous
    /// aggregate itself failed to parse, so the caller can resynchronise instead
    /// of looping on the same token.
    fn parseAnonymousMember(self: *Parser, fields: *std.ArrayList(ast.StructField)) Error!bool {
        var is_packed = false;
        if (self.check(.kw_packed)) {
            _ = self.advance();
            is_packed = true;
        }
        const is_union = self.check(.kw_union);
        _ = self.advance(); // `struct` or `union`
        const start_span = self.peek().span;
        if (!try self.expect(.l_brace, "to begin an anonymous member's body")) return false;

        var inner: std.ArrayList(ast.StructField) = .empty;
        if (!try self.parseFieldList(&inner)) return false;

        // The anonymous member is represented as a field whose type is an inline
        // aggregate declaration with no name of its own, so that the layout,
        // placement, ABI walk and code generation all treat it as the storage it
        // is -- only name lookup knows it is special.
        const inline_decl = try self.allocator.create(ast.StructDecl);
        inline_decl.* = .{
            .span = Span.join(start_span, self.peek().span),
            .name = "",
            .fields = try inner.toOwnedSlice(self.allocator),
            .is_union = is_union,
            .is_packed = is_packed,
            .explicit_align = 0,
        };
        const ty_expr = try self.allocator.create(ast.TypeExpr);
        ty_expr.* = .{ .span = inline_decl.span, .kind = .{ .inline_aggregate = inline_decl } };
        try fields.append(self.allocator, .{
            .span = inline_decl.span,
            .name = "",
            .ty_expr = ty_expr,
        });
        return true;
    }

    /// The body of a `struct`/`union`, after the opening brace. Returns false on
    /// an unrecoverable parse error so nested callers can stop.
    fn parseFieldList(self: *Parser, fields: *std.ArrayList(ast.StructField)) Error!bool {
        while (!self.check(.r_brace) and !self.check(.eof)) {
            const before = self.pos;
            if (self.check(.kw_struct) or self.check(.kw_union) or self.check(.kw_packed)) {
                if (!try self.parseAnonymousMember(fields)) return false;
                if (!self.match(.comma)) break;
                continue;
            }
            if (!self.check(.identifier)) {
                try self.reporter.err("E0208", self.peek().span, "expected field name, found {s}", .{token.describe(self.peek().kind)});
                self.synchronize(.comma);
                _ = self.match(.comma);
                if (self.pos == before) break;
                continue;
            }
            const field_name = self.advance();
            if (!try self.expect(.colon, "after field name")) {
                self.synchronize(.comma);
                _ = self.match(.comma);
                continue;
            }
            const ty_expr = (try self.parseType()) orelse {
                self.synchronize(.comma);
                _ = self.match(.comma);
                continue;
            };
            try fields.append(self.allocator, .{
                .span = Span.join(field_name.span, ty_expr.span),
                .name = field_name.lexeme,
                .ty_expr = ty_expr,
            });
            if (!self.match(.comma)) break;
        }
        return try self.expect(.r_brace, "to close struct body");
    }

    fn parseStruct(self: *Parser, is_union: bool, is_packed: bool, explicit_align: u32) !?*ast.Decl {
        const start = self.peek().span;
        const keyword: token.Kind = if (is_union) .kw_union else .kw_struct;
        _ = try self.expect(keyword, if (is_union) "to begin union declaration" else "to begin struct declaration");
        if (!self.check(.identifier)) {
            try self.reporter.err("E0207", self.peek().span, "expected struct name, found {s}", .{token.describe(self.peek().kind)});
            return null;
        }
        const name_tok = self.advance();

        var fields: std.ArrayList(ast.StructField) = .empty;
        if (try self.expect(.l_brace, "to begin struct body")) {
            _ = try self.parseFieldList(&fields);
        }

        const struct_decl = try self.allocator.create(ast.StructDecl);
        struct_decl.* = .{
            .span = Span.join(start, self.peek().span),
            .name = name_tok.lexeme,
            .fields = try fields.toOwnedSlice(self.allocator),
            .is_union = is_union,
            .is_packed = is_packed,
            .explicit_align = explicit_align,
        };

        const decl = try self.allocator.create(ast.Decl);
        decl.* = .{ .span = Span.join(start, self.peek().span), .kind = .{ .struct_decl = struct_decl } };
        return decl;
    }

    fn parseEnum(self: *Parser) !?*ast.Decl {
        const start = self.peek().span;
        _ = try self.expect(.kw_enum, "to begin enum declaration");
        if (!self.check(.identifier)) {
            try self.reporter.err("E0209", self.peek().span, "expected enum name, found {s}", .{token.describe(self.peek().kind)});
            return null;
        }
        const name_tok = self.advance();

        var backing: ?*ast.TypeExpr = null;
        if (self.match(.colon)) {
            backing = try self.parseType();
        }

        var variants: std.ArrayList(ast.EnumVariantDecl) = .empty;
        if (try self.expect(.l_brace, "to begin enum body")) {
            while (!self.check(.r_brace) and !self.check(.eof)) {
                const before = self.pos;
                if (!self.check(.identifier)) {
                    try self.reporter.err("E0210", self.peek().span, "expected enum variant name, found {s}", .{token.describe(self.peek().kind)});
                    self.synchronize(.comma);
                    _ = self.match(.comma);
                    if (self.pos == before) break;
                    continue;
                }
                const variant_tok = self.advance();
                // `Variant(T)` declares a payload-carrying variant; `Variant` alone
                // carries nothing. A payload is not an initializer, so the two
                // forms cannot be confused: `=` introduces a discriminant value.
                var payload_expr: ?*ast.TypeExpr = null;
                if (self.match(.l_paren)) {
                    payload_expr = try self.parseType();
                    _ = try self.expect(.r_paren, "after a variant's payload type");
                }
                var value_expr: ?*ast.Expr = null;
                if (self.match(.equal)) value_expr = try self.parseExpr();
                try variants.append(self.allocator, .{
                    .span = variant_tok.span,
                    .name = variant_tok.lexeme,
                    .value_expr = value_expr,
                    .payload_expr = payload_expr,
                });
                if (!self.match(.comma)) break;
            }
            _ = try self.expect(.r_brace, "to close enum body");
        }

        const enum_decl = try self.allocator.create(ast.EnumDecl);
        enum_decl.* = .{
            .span = Span.join(start, self.peek().span),
            .name = name_tok.lexeme,
            .backing_expr = backing,
            .variants = try variants.toOwnedSlice(self.allocator),
        };

        const decl = try self.allocator.create(ast.Decl);
        decl.* = .{ .span = Span.join(start, self.peek().span), .kind = .{ .enum_decl = enum_decl } };
        return decl;
    }

    fn parseGlobalVar(self: *Parser) !?*ast.Decl {
        const start = self.peek();
        const mutable = start.kind != .kw_const and start.kind != .kw_let;
        _ = self.advance();

        if (!self.check(.identifier)) {
            try self.reporter.err("E0211", self.peek().span, "expected variable name, found {s}", .{token.describe(self.peek().kind)});
            return null;
        }
        const name_tok = self.advance();

        var ty_expr: ?*ast.TypeExpr = null;
        if (self.match(.colon)) ty_expr = try self.parseType();

        var init_expr: ?*ast.Expr = null;
        if (self.match(.equal)) init_expr = try self.parseExpr();

        _ = try self.expect(.semicolon, "after variable declaration");
        if (ty_expr == null and init_expr == null) {
            try self.reporter.err("E0212", name_tok.span, "variable '{s}' needs a type or an initializer", .{name_tok.lexeme});
        }

        const var_decl = try self.allocator.create(ast.VarDecl);
        var_decl.* = .{
            .span = Span.join(start.span, self.peek().span),
            .name = name_tok.lexeme,
            .mutable = mutable,
            .is_global = true,
            .is_const = start.kind == .kw_const,
            .ty_expr = ty_expr,
            .init = init_expr,
        };

        const decl = try self.allocator.create(ast.Decl);
        decl.* = .{ .span = Span.join(start.span, self.peek().span), .kind = .{ .var_decl = var_decl } };
        return decl;
    }

    // ------------------------------------------------------------------
    // Types
    // ------------------------------------------------------------------

    fn isTypeStart(self: *const Parser) bool {
        return switch (self.peek().kind) {
            .identifier, .star, .l_bracket, .kw_fn => true,
            else => self.peek().kind.isPrimitiveType(),
        };
    }

    fn parseType(self: *Parser) !?*ast.TypeExpr {
        const tok = self.peek();
        if (tok.kind == .kw_fn) {
            // `fn(i32, i32) i32` names a signature, so a function type is its
            // own type expression rather than a pointer to one: that is what
            // lets `let f: fn(i32) i32 = double;` read as a signature.
            _ = self.advance();
            var params: std.ArrayList(ast.TypeExpr.ParamType) = .empty;
            if (try self.expect(.l_paren, "after 'fn' in a function type")) {
                if (!self.check(.r_paren)) {
                    while (true) {
                        const param_ty = (try self.parseType()) orelse break;
                        try params.append(self.allocator, .{ .span = param_ty.span, .ty_expr = param_ty });
                        if (!self.match(.comma)) break;
                    }
                }
                _ = try self.expect(.r_paren, "after function type parameters");
            }
            // A missing return type means `void`, matching a function
            // declaration.
            var ret: ?*ast.TypeExpr = null;
            if (self.isTypeStart()) ret = try self.parseType();
            // A function *type* carries the same optional `throws E` clause a
            // declaration does, so an indirect call has the same checking rules
            // as a direct one.
            var throws: ?*ast.TypeExpr = null;
            if (self.match(.kw_throws)) {
                if (self.isTypeStart()) {
                    throws = try self.parseType();
                } else {
                    try self.reporter.err("E0221", self.peek().span, "expected an error enum type after 'throws'", .{});
                }
            }
            const expr = try self.allocator.create(ast.TypeExpr);
            const end = if (throws) |t| t.span else if (ret) |r| r.span else self.peek().span;
            expr.* = .{
                .span = Span.join(tok.span, end),
                .kind = .{ .fn_type = .{ .params = try params.toOwnedSlice(self.allocator), .ret = ret, .throws = throws } },
            };
            return expr;
        }
        if (tok.kind == .star) {
            _ = self.advance();
            var is_const = false;
            var is_volatile = false;
            while (true) {
                if (self.check(.kw_const)) {
                    const qualifier = self.advance();
                    if (is_const) try self.reporter.err("E0497", qualifier.span, "duplicate 'const' qualifier on a pointer type", .{});
                    is_const = true;
                } else if (self.check(.kw_volatile)) {
                    const qualifier = self.advance();
                    if (is_volatile) try self.reporter.err("E0497", qualifier.span, "duplicate 'volatile' qualifier on a pointer type", .{});
                    is_volatile = true;
                } else break;
            }
            const elem = (try self.parseType()) orelse return null;
            const expr = try self.allocator.create(ast.TypeExpr);
            expr.* = .{
                .span = Span.join(tok.span, elem.span),
                .kind = .{ .pointer = .{ .elem = elem, .is_const = is_const, .is_volatile = is_volatile } },
            };
            return expr;
        }
        if (tok.kind == .l_bracket) {
            _ = self.advance();
            if (self.check(.r_bracket)) {
                _ = self.advance();
                const is_const = self.match(.kw_const);
                const elem = (try self.parseType()) orelse return null;
                const expr = try self.allocator.create(ast.TypeExpr);
                expr.* = .{
                    .span = Span.join(tok.span, elem.span),
                    .kind = .{ .slice = .{ .elem = elem, .is_const = is_const } },
                };
                return expr;
            }
            var len: ?*ast.Expr = null;
            if (!self.check(.r_bracket)) {
                len = try self.parseExpr();
            }
            _ = try self.expect(.r_bracket, "to close array length");
            const elem = (try self.parseType()) orelse return null;
            const expr = try self.allocator.create(ast.TypeExpr);
            expr.* = .{
                .span = Span.join(tok.span, elem.span),
                .kind = .{ .array = .{ .elem = elem, .len = len } },
            };
            return expr;
        }
        if (tok.kind == .identifier or tok.kind.isPrimitiveType()) {
            _ = self.advance();
            var name = tok.lexeme;
            var span = tok.span;
            if (tok.kind == .identifier and self.match(.dot)) {
                if (!self.check(.identifier)) {
                    try self.reporter.err("E0213", self.peek().span, "expected a type name after module qualifier", .{});
                    return null;
                }
                const member = self.advance();
                name = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ tok.lexeme, member.lexeme });
                span = Span.join(span, member.span);
            }
            const expr = try self.allocator.create(ast.TypeExpr);
            expr.* = .{ .span = span, .kind = .{ .name = name } };
            return expr;
        }
        try self.reporter.err("E0213", tok.span, "expected a type, found {s}", .{token.describe(tok.kind)});
        return null;
    }

    // ------------------------------------------------------------------
    // Statements
    // ------------------------------------------------------------------

    fn parseBlock(self: *Parser) Error!*ast.Block {
        const start = self.peek().span;
        var stmts: std.ArrayList(*ast.Stmt) = .empty;
        if (try self.expect(.l_brace, "to begin block")) {
            while (!self.check(.r_brace) and !self.check(.eof)) {
                const before = self.pos;
                if (try self.parseStmt()) |stmt| try stmts.append(self.allocator, stmt);
                if (self.pos == before) {
                    _ = self.advance();
                }
            }
            _ = try self.expect(.r_brace, "to close block");
        }
        const block = try self.allocator.create(ast.Block);
        block.* = .{
            .span = Span.join(start, self.peek().span),
            .stmts = try stmts.toOwnedSlice(self.allocator),
        };
        return block;
    }

    fn parseStmt(self: *Parser) Error!?*ast.Stmt {
        const tok = self.peek();
        switch (tok.kind) {
            .l_brace => {
                const block = try self.parseBlock();
                const stmt = try self.allocator.create(ast.Stmt);
                stmt.* = .{ .span = block.span, .kind = .{ .block = block } };
                return stmt;
            },
            .kw_if => return try self.parseIf(),
            .kw_for => return try self.parseFor(),
            .kw_match => return try self.parseMatch(),
            .kw_defer => {
                const start = self.peek().span;
                _ = self.advance();
                const body = try self.parseBlock();
                const payload = try self.allocator.create(ast.Stmt.DeferStmt);
                payload.* = .{ .span = Span.join(start, body.span), .body = body };
                const stmt = try self.allocator.create(ast.Stmt);
                stmt.* = .{ .span = payload.span, .kind = .{ .defer_stmt = payload } };
                return stmt;
            },
            .kw_errdefer => {
                // Same shape as `defer`: a block, no trailing `;`. The difference
                // is when the body runs, which is a semantic rule.
                const start = self.peek().span;
                _ = self.advance();
                const body = try self.parseBlock();
                const payload = try self.allocator.create(ast.Stmt.DeferStmt);
                payload.* = .{ .span = Span.join(start, body.span), .body = body };
                const stmt = try self.allocator.create(ast.Stmt);
                stmt.* = .{ .span = payload.span, .kind = .{ .errdefer_stmt = payload } };
                return stmt;
            },
            .kw_raise => {
                const start = self.peek().span;
                _ = self.advance();
                const value = (try self.parseExpr()) orelse try self.errorExpr(self.peek().span);
                _ = try self.expect(.semicolon, "after 'raise'");
                const payload = try self.allocator.create(ast.Stmt.RaiseStmt);
                payload.* = .{ .span = Span.join(start, value.span), .expr = value };
                const stmt = try self.allocator.create(ast.Stmt);
                stmt.* = .{ .span = payload.span, .kind = .{ .raise_stmt = payload } };
                return stmt;
            },
            .kw_asm => return try self.parseAsm(),
            .kw_while => return try self.parseWhile(),
            .kw_return => return try self.parseReturn(),
            .kw_break => {
                const end = self.advance().span;
                _ = try self.expect(.semicolon, "after 'break'");
                const stmt = try self.allocator.create(ast.Stmt);
                stmt.* = .{ .span = end, .kind = .{ .break_stmt = {} } };
                return stmt;
            },
            .kw_continue => {
                const end = self.advance().span;
                _ = try self.expect(.semicolon, "after 'continue'");
                const stmt = try self.allocator.create(ast.Stmt);
                stmt.* = .{ .span = end, .kind = .{ .continue_stmt = {} } };
                return stmt;
            },
            .kw_let, .kw_var, .kw_const => return try self.parseLocalVar(),
            .semicolon => {
                const end = self.advance().span;
                const stmt = try self.allocator.create(ast.Stmt);
                stmt.* = .{ .span = end, .kind = .{ .empty = {} } };
                return stmt;
            },
            .kw_struct, .kw_enum, .kw_fn, .kw_extern, .kw_export, .kw_private => {
                try self.reporter.err("E0214", tok.span, "declarations are not allowed inside function bodies", .{});
                self.synchronize(.semicolon);
                return null;
            },
            else => {},
        }

        const expr = (try self.parseExpr()) orelse return null;
        _ = try self.expect(.semicolon, "after expression");
        const stmt = try self.allocator.create(ast.Stmt);
        stmt.* = .{ .span = expr.span, .kind = .{ .expr = expr } };
        return stmt;
    }

    /// `asm("template" [ : outputs [ : inputs [ : clobbers ] ] ]) ;`
    ///
    /// The sections are GNU-ordered (design §3): outputs first, then
    /// inputs, then clobbers. A section may be empty only when a later one
    /// exists — a trailing colon with nothing after it is rejected, because
    /// the last section carries the content the colon promises. Every token
    /// mismatch here is the existing `E0201` ("expected a specific token"),
    /// so no new parse code is needed.
    fn parseAsm(self: *Parser) Error!?*ast.Stmt {
        const start = self.advance().span;

        const fail = struct {
            fn go(p: *Parser, context: []const u8) Error!void {
                try p.reporter.err("E0201", p.peek().span, "expected {s}, found {s}", .{
                    context,
                    token.describe(p.peek().kind),
                });
            }
        }.go;

        if (!self.check(.l_paren)) {
            try fail(self, "'(' after 'asm'");
            self.synchronize(.semicolon);
            return null;
        }
        _ = self.advance();

        if (!self.check(.string_literal)) {
            try fail(self, "string literal as the asm template");
            self.synchronize(.semicolon);
            return null;
        }
        const template = try self.decodeString(self.advance());

        var outputs: std.ArrayList(ast.Stmt.AsmOperand) = .empty;
        var inputs: std.ArrayList(ast.Stmt.AsmOperand) = .empty;
        var clobbers: std.ArrayList([]const u8) = .empty;

        // One colon-introduced section. An empty section is allowed only
        // when another colon follows; the parser cannot know that yet, so
        // it accepts an empty section only in that case: the caller has
        // just seen a colon and decides what may come next.
        if (self.match(.colon)) {
            if (self.check(.string_literal)) {
                while (true) {
                    const constraint_tok = self.advance();
                    const constraint = try self.decodeString(constraint_tok);
                    if (!self.check(.l_paren)) {
                        try fail(self, "'(' after an asm constraint");
                        self.synchronize(.semicolon);
                        return null;
                    }
                    _ = self.advance();
                    const value = (try self.parseExpr()) orelse try self.errorExpr(self.peek().span);
                    if (!self.check(.r_paren)) {
                        try fail(self, "')' after an asm operand");
                        self.synchronize(.semicolon);
                        return null;
                    }
                    _ = self.advance();
                    try outputs.append(self.allocator, .{
                        .constraint = constraint,
                        .constraint_span = constraint_tok.span,
                        .value = value,
                    });
                    if (!self.match(.comma)) break;
                }
            } else if (!self.check(.colon)) {
                try fail(self, "an asm operand or ':'");
                self.synchronize(.semicolon);
                return null;
            }

            if (self.match(.colon)) {
                if (self.check(.string_literal)) {
                    while (true) {
                        const constraint_tok = self.advance();
                        const constraint = try self.decodeString(constraint_tok);
                        if (!self.check(.l_paren)) {
                            try fail(self, "'(' after an asm constraint");
                            self.synchronize(.semicolon);
                            return null;
                        }
                        _ = self.advance();
                        const value = (try self.parseExpr()) orelse try self.errorExpr(self.peek().span);
                        if (!self.check(.r_paren)) {
                            try fail(self, "')' after an asm operand");
                            self.synchronize(.semicolon);
                            return null;
                        }
                        _ = self.advance();
                        try inputs.append(self.allocator, .{
                            .constraint = constraint,
                            .constraint_span = constraint_tok.span,
                            .value = value,
                        });
                        if (!self.match(.comma)) break;
                    }
                } else if (!self.check(.colon)) {
                    try fail(self, "an asm operand or ':'");
                    self.synchronize(.semicolon);
                    return null;
                }

                // The clobber section is last: it must carry content — an
                // empty section with nothing after it is the error this
                // rule exists to catch (design §3).
                if (self.match(.colon)) {
                    if (!self.check(.string_literal)) {
                        try fail(self, "an asm clobber after ':'");
                        self.synchronize(.semicolon);
                        return null;
                    }
                    while (true) {
                        const clobber_tok = self.advance();
                        try clobbers.append(self.allocator, try self.decodeString(clobber_tok));
                        if (!self.match(.comma)) break;
                        if (!self.check(.string_literal)) {
                            try fail(self, "an asm clobber after ','");
                            self.synchronize(.semicolon);
                            return null;
                        }
                    }
                }
            }
        }

        if (!self.check(.r_paren)) {
            try fail(self, "')' after asm operands");
            self.synchronize(.semicolon);
            return null;
        }
        _ = self.advance();
        const end = self.peek().span;
        _ = try self.expect(.semicolon, "after asm statement");

        const payload = try self.allocator.create(ast.Stmt.AsmStmt);
        payload.* = .{
            .span = Span.join(start, end),
            .template = template,
            .outputs = try outputs.toOwnedSlice(self.allocator),
            .inputs = try inputs.toOwnedSlice(self.allocator),
            .clobbers = try clobbers.toOwnedSlice(self.allocator),
        };
        const stmt = try self.allocator.create(ast.Stmt);
        stmt.* = .{ .span = payload.span, .kind = .{ .asm_stmt = payload } };
        return stmt;
    }

    fn parseLocalVar(self: *Parser) !?*ast.Stmt {
        const start = self.peek();
        const mutable = start.kind == .kw_var;
        _ = self.advance();

        if (!self.check(.identifier)) {
            try self.reporter.err("E0215", self.peek().span, "expected variable name, found {s}", .{token.describe(self.peek().kind)});
            self.synchronize(.semicolon);
            return null;
        }
        const name_tok = self.advance();

        var ty_expr: ?*ast.TypeExpr = null;
        if (self.match(.colon)) ty_expr = try self.parseType();

        var init_expr: ?*ast.Expr = null;
        if (self.match(.equal)) init_expr = try self.parseExpr();

        _ = try self.expect(.semicolon, "after variable declaration");
        // Whether a local has a type, an initializer or neither is a semantic
        // question, not a syntactic one: the parser accepts both forms and the
        // analyzer reports `E0420` for the empty one. Reporting it here as well
        // kept `E0420` unreachable and gave the same condition two codes.

        const var_decl = try self.allocator.create(ast.VarDecl);
        var_decl.* = .{
            .span = Span.join(start.span, self.peek().span),
            .name = name_tok.lexeme,
            .mutable = mutable,
            .is_global = false,
            .ty_expr = ty_expr,
            .init = init_expr,
        };

        const stmt = try self.allocator.create(ast.Stmt);
        stmt.* = .{ .span = Span.join(start.span, self.peek().span), .kind = .{ .var_decl = var_decl } };
        return stmt;
    }

    /// `match (value) { pattern => { body }, ... , _ => { body } }`. A pattern is
    /// an expression the value is compared against; `_` matches anything and is
    /// what makes the arm list exhaustive.
    fn parseMatch(self: *Parser) Error!?*ast.Stmt {
        const start = self.peek().span;
        _ = self.advance();
        _ = try self.expect(.l_paren, "after 'match'");
        const value = (try self.parseExpr()) orelse try self.errorExpr(self.peek().span);
        _ = try self.expect(.r_paren, "after match value");
        if (!try self.expect(.l_brace, "to begin match arms")) return null;

        var arms: std.ArrayList(ast.Stmt.MatchArm) = .empty;
        while (!self.check(.r_brace) and !self.check(.eof)) {
            const arm_start = self.peek().span;
            var pattern: ?*ast.Expr = null;
            // `_` is the wildcard. It is not a keyword, so it is recognised here
            // and stays usable as an ordinary identifier everywhere else.
            var binding: ?ast.Stmt.Binding = null;
            if (self.check(.identifier) and std.mem.eql(u8, self.peek().lexeme, "_")) {
                _ = self.advance();
            } else {
                pattern = try self.parseExpr();
                // `Variant(name)` binds the payload. The expression already parses
                // as a call with one bare-identifier argument, so the binding is
                // read off it here rather than given a syntax of its own: the same
                // shape that constructs a payload matches it.
                if (pattern.?.kind == .call) {
                    const call = pattern.?.kind.call;
                    if (call.args.len == 1 and call.args[0].kind == .ident) {
                        binding = .{
                            .span = call.args[0].span,
                            .name = call.args[0].kind.ident.name,
                        };
                    }
                }
            }
            if (!try self.expect(.fat_arrow, "after match pattern")) {
                self.synchronize(.comma);
                _ = self.match(.comma);
                continue;
            }
            const body = try self.parseBlock();
            try arms.append(self.allocator, .{
                .span = Span.join(arm_start, body.span),
                .pattern = pattern,
                .binding = binding,
                .body = body,
            });
            if (!self.match(.comma)) break;
        }
        _ = try self.expect(.r_brace, "to close match");
        // No trailing `;`: like `if` and `while`, a brace-delimited statement does
        // not need one, and requiring it here would be a rule of its own.

        const payload = try self.allocator.create(ast.Stmt.MatchStmt);
        payload.* = .{
            .span = Span.join(start, self.peek().span),
            .value = value,
            .arms = try arms.toOwnedSlice(self.allocator),
        };
        const stmt = try self.allocator.create(ast.Stmt);
        stmt.* = .{ .span = payload.span, .kind = .{ .match_stmt = payload } };
        return stmt;
    }

    /// `for (init; cond; step) { body }`, with every clause optional.
    ///
    /// The init is a local declaration or an expression; it is parsed with the
    /// same code a statement uses, so `for (var i: i32 = 0; ...)` needs no syntax
    /// of its own and cannot drift from a `var` elsewhere.
    fn parseFor(self: *Parser) Error!?*ast.Stmt {
        const start = self.peek().span;
        _ = self.advance();
        _ = try self.expect(.l_paren, "after 'for'");

        var init_clause: ?*ast.Stmt = null;
        if (!self.check(.semicolon)) {
            // A declaration is not an expression, so it is recognised by its
            // keyword rather than by trying one first and failing.
            // `parseLocalVar` consumes the declaration's own `;`, which is also
            // the initializer clause's terminator -- so the shared code needs no
            // special case and the two forms cannot drift.
            if (self.check(.kw_let) or self.check(.kw_var) or self.check(.kw_const)) {
                init_clause = try self.parseLocalVar();
            } else {
                const expr = (try self.parseExpr()) orelse try self.errorExpr(self.peek().span);
                const stmt = try self.allocator.create(ast.Stmt);
                stmt.* = .{ .span = expr.span, .kind = .{ .expr = expr } };
                init_clause = stmt;
            }
        }
        // The declaration path already consumed its `;`; anything else ends here.
        if (init_clause == null or init_clause.?.kind != .var_decl) {
            _ = try self.expect(.semicolon, "after for-loop initializer");
        }

        var cond: ?*ast.Expr = null;
        if (!self.check(.semicolon)) cond = try self.parseExpr();
        _ = try self.expect(.semicolon, "after for-loop condition");

        var step: ?*ast.Expr = null;
        if (!self.check(.r_paren)) step = try self.parseExpr();
        _ = try self.expect(.r_paren, "after for-loop step");

        const body = try self.parseBlock();
        const payload = try self.allocator.create(ast.Stmt.ForStmt);
        payload.* = .{
            .span = Span.join(start, body.span),
            .init = init_clause,
            .cond = cond,
            .step = step,
            .body = body,
        };
        const stmt = try self.allocator.create(ast.Stmt);
        stmt.* = .{ .span = payload.span, .kind = .{ .for_stmt = payload } };
        return stmt;
    }

    fn parseIf(self: *Parser) !?*ast.Stmt {
        const start = self.peek().span;
        _ = self.advance();
        _ = try self.expect(.l_paren, "after 'if'");
        const cond = (try self.parseExpr()) orelse try self.errorExpr(self.peek().span);
        _ = try self.expect(.r_paren, "after if condition");
        const then_branch = try self.parseBlock();

        var else_branch: ?*ast.Stmt = null;
        if (self.match(.kw_else)) {
            if (self.check(.kw_if)) {
                else_branch = try self.parseIf();
            } else if (self.check(.l_brace)) {
                const block = try self.parseBlock();
                const stmt = try self.allocator.create(ast.Stmt);
                stmt.* = .{ .span = block.span, .kind = .{ .block = block } };
                else_branch = stmt;
            } else {
                try self.reporter.err("E0217", self.peek().span, "expected 'if' or block after 'else'", .{});
            }
        }

        const payload = try self.allocator.create(ast.Stmt.IfStmt);
        payload.* = .{ .cond = cond, .then_branch = then_branch, .else_branch = else_branch };
        const stmt = try self.allocator.create(ast.Stmt);
        stmt.* = .{ .span = Span.join(start, self.peek().span), .kind = .{ .if_stmt = payload } };
        return stmt;
    }

    fn parseWhile(self: *Parser) !?*ast.Stmt {
        const start = self.peek().span;
        _ = self.advance();
        _ = try self.expect(.l_paren, "after 'while'");
        const cond = (try self.parseExpr()) orelse try self.errorExpr(self.peek().span);
        _ = try self.expect(.r_paren, "after while condition");
        const body = try self.parseBlock();

        const payload = try self.allocator.create(ast.Stmt.WhileStmt);
        payload.* = .{ .cond = cond, .body = body };
        const stmt = try self.allocator.create(ast.Stmt);
        stmt.* = .{ .span = Span.join(start, self.peek().span), .kind = .{ .while_stmt = payload } };
        return stmt;
    }

    fn parseReturn(self: *Parser) !?*ast.Stmt {
        const start = self.peek().span;
        _ = self.advance();
        var value: ?*ast.Expr = null;
        if (!self.check(.semicolon)) value = try self.parseExpr();
        _ = try self.expect(.semicolon, "after return statement");
        const payload = try self.allocator.create(ast.Stmt.ReturnStmt);
        payload.* = .{ .value = value };
        const stmt = try self.allocator.create(ast.Stmt);
        stmt.* = .{ .span = Span.join(start, self.peek().span), .kind = .{ .return_stmt = payload } };
        return stmt;
    }

    // ------------------------------------------------------------------
    // Expressions
    // ------------------------------------------------------------------

    fn parseExpr(self: *Parser) Error!?*ast.Expr {
        return self.parseCatch();
    }

    /// `expr catch name => handler` -- the lowest-precedence expression form,
    /// right-associative: `a catch x => b catch y => c` parses as
    /// `a catch x => (b catch y => c)`. The handler is parsed with the same
    /// entry point, so a handler may itself use `try`, `catch` or any other
    /// expression without a rule of its own.
    fn parseCatch(self: *Parser) Error!?*ast.Expr {
        var operand = (try self.parseAssign()) orelse return null;
        while (self.check(.kw_catch)) {
            const start = operand.span;
            _ = self.advance();
            if (!self.check(.identifier)) {
                try self.reporter.err("E0221", self.peek().span, "expected a name after 'catch'", .{});
                return operand;
            }
            const name_tok = self.advance();
            if (!try self.expect(.fat_arrow, "after the catch name")) return operand;
            const handler = (try self.parseCatch()) orelse try self.errorExpr(self.peek().span);
            const node = try self.allocator.create(ast.Expr);
            node.* = .{
                .span = Span.join(start, handler.span),
                .kind = .{ .catch_expr = .{ .operand = operand, .name = name_tok.lexeme, .handler = handler } },
            };
            operand = node;
        }
        return operand;
    }

    fn parseAssign(self: *Parser) Error!?*ast.Expr {
        const lhs = (try self.parseLogicalOr()) orelse return null;
        const op: ast.AssignOp = switch (self.peek().kind) {
            .equal => .assign,
            .plus_equal => .add,
            .minus_equal => .sub,
            .star_equal => .mul,
            .slash_equal => .div,
            .percent_equal => .mod,
            .amp_equal => .bit_and,
            .pipe_equal => .bit_or,
            .caret_equal => .bit_xor,
            .shl_equal => .shl,
            .shr_equal => .shr,
            else => return lhs,
        };
        const op_tok = self.advance();
        const rhs = (try self.parseAssign()) orelse try self.errorExpr(op_tok.span);
        const node = try self.allocator.create(ast.Expr);
        node.* = .{
            .span = Span.join(lhs.span, rhs.span),
            .kind = .{ .assign = .{ .op = op, .target = lhs, .value = rhs } },
        };
        return node;
    }

    fn parseBinaryLevel(
        self: *Parser,
        comptime lower: fn (*Parser) Error!?*ast.Expr,
        ops: []const struct { Kind, ast.BinaryOp },
    ) Error!?*ast.Expr {
        var lhs = (try lower(self)) orelse return null;
        outer: while (true) {
            for (ops) |entry| {
                if (self.check(entry[0])) {
                    _ = self.advance();
                    const rhs = (try lower(self)) orelse return lhs;
                    const node = try self.allocator.create(ast.Expr);
                    node.* = .{
                        .span = Span.join(lhs.span, rhs.span),
                        .kind = .{ .binary = .{ .op = entry[1], .lhs = lhs, .rhs = rhs } },
                    };
                    lhs = node;
                    continue :outer;
                }
            }
            break;
        }
        return lhs;
    }

    fn parseLogicalOr(self: *Parser) Error!?*ast.Expr {
        return self.parseBinaryLevel(parseLogicalAnd, &.{.{ .pipe_pipe, .logical_or }});
    }

    fn parseLogicalAnd(self: *Parser) Error!?*ast.Expr {
        return self.parseBinaryLevel(parseBitOr, &.{.{ .amp_amp, .logical_and }});
    }

    fn parseBitOr(self: *Parser) Error!?*ast.Expr {
        return self.parseBinaryLevel(parseBitXor, &.{.{ .pipe, .bit_or }});
    }

    fn parseBitXor(self: *Parser) Error!?*ast.Expr {
        return self.parseBinaryLevel(parseBitAnd, &.{.{ .caret, .bit_xor }});
    }

    fn parseBitAnd(self: *Parser) Error!?*ast.Expr {
        return self.parseBinaryLevel(parseEquality, &.{.{ .amp, .bit_and }});
    }

    fn parseEquality(self: *Parser) Error!?*ast.Expr {
        return self.parseBinaryLevel(parseRelational, &.{
            .{ .equal_equal, .eq },
            .{ .bang_equal, .ne },
        });
    }

    fn parseRelational(self: *Parser) Error!?*ast.Expr {
        return self.parseBinaryLevel(parseShift, &.{
            .{ .less, .lt },
            .{ .less_equal, .le },
            .{ .greater, .gt },
            .{ .greater_equal, .ge },
        });
    }

    fn parseShift(self: *Parser) Error!?*ast.Expr {
        return self.parseBinaryLevel(parseAdditive, &.{
            .{ .shl, .shl },
            .{ .shr, .shr },
        });
    }

    fn parseAdditive(self: *Parser) Error!?*ast.Expr {
        return self.parseBinaryLevel(parseMultiplicative, &.{
            .{ .plus, .add },
            .{ .minus, .sub },
        });
    }

    fn parseMultiplicative(self: *Parser) Error!?*ast.Expr {
        return self.parseBinaryLevel(parseCast, &.{
            .{ .star, .mul },
            .{ .slash, .div },
            .{ .percent, .mod },
        });
    }

    fn parseCast(self: *Parser) Error!?*ast.Expr {
        var operand = (try self.parseUnary()) orelse return null;
        while (self.match(.kw_as)) {
            const target = (try self.parseType()) orelse return operand;
            const node = try self.allocator.create(ast.Expr);
            node.* = .{
                .span = Span.join(operand.span, target.span),
                .kind = .{ .cast = .{ .operand = operand, .target = target } },
            };
            operand = node;
        }
        return operand;
    }

    fn parseUnary(self: *Parser) Error!?*ast.Expr {
        const tok = self.peek();
        // `try` is a prefix operator that binds tighter than every binary
        // operator, so it is parsed here with the other unary forms. Whether
        // its operand may be any expression is a semantic question.
        if (tok.kind == .kw_try) {
            _ = self.advance();
            const operand = (try self.parseUnary()) orelse try self.errorExpr(tok.span);
            const node = try self.allocator.create(ast.Expr);
            node.* = .{
                .span = Span.join(tok.span, operand.span),
                .kind = .{ .try_expr = .{ .operand = operand } },
            };
            return node;
        }
        const op: ?ast.UnaryOp = switch (tok.kind) {
            .minus => .negate,
            .bang => .logical_not,
            .tilde => .bit_not,
            .amp => .address_of,
            .star => .dereference,
            else => null,
        };
        if (op) |unary_op| {
            _ = self.advance();
            const operand = (try self.parseUnary()) orelse try self.errorExpr(tok.span);
            const node = try self.allocator.create(ast.Expr);
            node.* = .{
                .span = Span.join(tok.span, operand.span),
                .kind = .{ .unary = .{ .op = unary_op, .operand = operand } },
            };
            return node;
        }
        return self.parsePostfix();
    }

    /// `offsetof(T, member)`, after its `(` has been consumed. The member is a
    /// bare identifier: it names a field, it is not an expression.
    fn parseOffsetOf(self: *Parser, name_span: Span) Error!?*ast.Expr {
        const type_expr = (try self.parseType()) orelse {
            try self.reporter.err("E0538", name_span, "'offsetof' takes a type and a member: offsetof(T, member)", .{});
            self.synchronize(.r_paren);
            return null;
        };
        if (!try self.expect(.comma, "between the type and the member of 'offsetof'")) return null;
        const member_tok = self.peek();
        if (member_tok.kind != .identifier) {
            try self.reporter.err("E0538", member_tok.span, "'offsetof' needs a member name, found {s}", .{token.describe(member_tok.kind)});
            self.synchronize(.r_paren);
            return null;
        }
        _ = self.advance();
        if (!try self.expect(.r_paren, "after the member of 'offsetof'")) return null;
        const node = try self.allocator.create(ast.Expr);
        node.* = .{
            .span = Span.join(name_span, self.peek().span),
            .kind = .{ .offset_query = .{ .type_expr = type_expr, .member = member_tok.lexeme, .member_span = member_tok.span } },
        };
        return node;
    }

    /// `_Static_assert(condition, "message");`. The message must be a string
    /// literal so the diagnostic can show it.
    fn parseStaticAssert(self: *Parser) Error!?*ast.Decl {
        const start = self.advance().span;
        if (!try self.expect(.l_paren, "after '_Static_assert'")) return null;
        const condition = (try self.parseExpr()) orelse {
            try self.reporter.err("E0538", start, "'_Static_assert' needs a condition", .{});
            self.synchronize(.semicolon);
            return null;
        };
        if (!try self.expect(.comma, "between the condition and the message of '_Static_assert'")) return null;
        const message_expr = (try self.parseExpr()) orelse return null;
        if (message_expr.kind != .string_lit) {
            try self.reporter.err("E0534", message_expr.span, "the message of '_Static_assert' must be a string literal", .{});
            self.synchronize(.semicolon);
            return null;
        }
        if (!try self.expect(.r_paren, "after the message of '_Static_assert'")) return null;
        const end = self.peek().span;
        if (!try self.expect(.semicolon, "after '_Static_assert(...)'")) return null;
        const assert_node = try self.allocator.create(ast.Decl.StaticAssert);
        assert_node.* = .{ .span = Span.join(start, end), .condition = condition, .message = message_expr.kind.string_lit.bytes };
        const decl = try self.allocator.create(ast.Decl);
        decl.* = .{ .span = assert_node.span, .kind = .{ .static_assert = assert_node } };
        return decl;
    }

    fn parsePostfix(self: *Parser) Error!?*ast.Expr {
        var expr = (try self.parsePrimary()) orelse return null;
        while (true) {
            switch (self.peek().kind) {
                .l_paren => {
                    _ = self.advance();
                    // `sizeof(T)` and `alignof(T)` name a type, which is not an
                    // expression, so the operand is parsed as a type here.
                    if (expr.kind == .ident and (std.mem.eql(u8, expr.kind.ident.name, "sizeof") or std.mem.eql(u8, expr.kind.ident.name, "alignof"))) {
                        const is_align = std.mem.eql(u8, expr.kind.ident.name, "alignof");
                        const type_expr = (try self.parseType()) orelse {
                            try self.reporter.err("E0528", expr.span, "'{s}' needs a type between the parentheses", .{expr.kind.ident.name});
                            return null;
                        };
                        _ = try self.expect(.r_paren, "after the type of 'sizeof' or 'alignof'");
                        const node = try self.allocator.create(ast.Expr);
                        node.* = .{
                            .span = Span.join(expr.span, self.peek().span),
                            .kind = .{ .layout_query = .{ .type_expr = type_expr, .is_align = is_align } },
                        };
                        expr = node;
                        continue;
                    }
                    if (expr.kind == .ident and std.mem.eql(u8, expr.kind.ident.name, "offsetof")) {
                        if (try self.parseOffsetOf(expr.span)) |node| {
                            expr = node;
                            continue;
                        }
                        return null;
                    }
                    var args: std.ArrayList(*ast.Expr) = .empty;
                    if (!self.check(.r_paren)) {
                        while (true) {
                            const arg = (try self.parseExpr()) orelse break;
                            try args.append(self.allocator, arg);
                            if (!self.match(.comma)) break;
                        }
                    }
                    _ = try self.expect(.r_paren, "after call arguments");
                    const node = try self.allocator.create(ast.Expr);
                    // `va_arg()` is a builtin expression rather than a call to a
                    // symbol: a call would need a callee the language cannot
                    // declare, since the type it retrieves comes from context.
                    // Recognising it here keeps `va_arg` an ordinary identifier
                    // everywhere else, so no token is reserved for it.
                    const is_va_arg = expr.kind == .ident and std.mem.eql(u8, expr.kind.ident.name, "va_arg") and args.items.len == 0;
                    const atomic = if (expr.kind == .ident) try self.atomicAccess(expr, args.items) else null;
                    node.* = .{
                        .span = Span.join(expr.span, self.peek().span),
                        .kind = if (is_va_arg)
                            .{ .va_arg = .{} }
                        else if (atomic) |access|
                            access
                        else
                            .{ .call = .{ .callee = expr, .args = try args.toOwnedSlice(self.allocator) } },
                    };
                    expr = node;
                },
                .l_bracket => {
                    _ = self.advance();
                    if (self.match(.dotdot)) {
                        var end: ?*ast.Expr = null;
                        if (!self.check(.r_bracket)) {
                            end = (try self.parseExpr()) orelse try self.errorExpr(self.peek().span);
                        }
                        _ = try self.expect(.r_bracket, "after slice range");
                        const node = try self.allocator.create(ast.Expr);
                        node.* = .{
                            .span = Span.join(expr.span, self.peek().span),
                            .kind = .{ .slice = .{ .base = expr, .start = null, .end = end } },
                        };
                        expr = node;
                        continue;
                    }
                    const first = (try self.parseExpr()) orelse try self.errorExpr(self.peek().span);
                    if (self.match(.dotdot)) {
                        var end: ?*ast.Expr = null;
                        if (!self.check(.r_bracket)) {
                            end = (try self.parseExpr()) orelse try self.errorExpr(self.peek().span);
                        }
                        _ = try self.expect(.r_bracket, "after slice range");
                        const node = try self.allocator.create(ast.Expr);
                        node.* = .{
                            .span = Span.join(expr.span, self.peek().span),
                            .kind = .{ .slice = .{ .base = expr, .start = first, .end = end } },
                        };
                        expr = node;
                        continue;
                    }
                    const index = first;
                    _ = try self.expect(.r_bracket, "after index expression");
                    const node = try self.allocator.create(ast.Expr);
                    node.* = .{
                        .span = Span.join(expr.span, self.peek().span),
                        .kind = .{ .index = .{ .base = expr, .index = index } },
                    };
                    expr = node;
                },
                .dot, .arrow => {
                    const arrow = self.advance().kind == .arrow;
                    if (!self.check(.identifier)) {
                        try self.reporter.err("E0218", self.peek().span, "expected field name, found {s}", .{token.describe(self.peek().kind)});
                        return expr;
                    }
                    const field_tok = self.advance();
                    const node = try self.allocator.create(ast.Expr);
                    node.* = .{
                        .span = Span.join(expr.span, field_tok.span),
                        .kind = .{ .field = .{
                            .base = expr,
                            .name = field_tok.lexeme,
                            .through_pointer = arrow,
                        } },
                    };
                    expr = node;
                },
                else => return expr,
            }
        }
    }

    fn parsePrimary(self: *Parser) Error!?*ast.Expr {
        const tok = self.peek();
        switch (tok.kind) {
            .int_literal => {
                _ = self.advance();
                const value = parseIntegerLiteral(tok.lexeme) catch {
                    try self.reporter.err("E0219", tok.span, "integer literal is malformed or too large", .{});
                    return try self.errorExpr(tok.span);
                };
                const node = try self.allocator.create(ast.Expr);
                node.* = .{ .span = tok.span, .kind = .{ .int_lit = .{ .value = value } } };
                return node;
            },
            .float_literal => {
                _ = self.advance();
                const cleaned = try self.cleanNumber(tok.lexeme);
                const value = std.fmt.parseFloat(f64, cleaned) catch {
                    try self.reporter.err("E0220", tok.span, "malformed float literal", .{});
                    return try self.errorExpr(tok.span);
                };
                const node = try self.allocator.create(ast.Expr);
                node.* = .{ .span = tok.span, .kind = .{ .float_lit = .{ .value = value } } };
                return node;
            },
            .string_literal => {
                _ = self.advance();
                const bytes = try self.decodeString(tok);
                const node = try self.allocator.create(ast.Expr);
                node.* = .{ .span = tok.span, .kind = .{ .string_lit = .{ .bytes = bytes } } };
                return node;
            },
            .char_literal => {
                _ = self.advance();
                const value = try self.decodeChar(tok);
                const node = try self.allocator.create(ast.Expr);
                node.* = .{ .span = tok.span, .kind = .{ .char_lit = value } };
                return node;
            },
            .kw_true, .kw_false => {
                _ = self.advance();
                const node = try self.allocator.create(ast.Expr);
                node.* = .{ .span = tok.span, .kind = .{ .bool_lit = tok.kind == .kw_true } };
                return node;
            },
            .kw_null => {
                _ = self.advance();
                const node = try self.allocator.create(ast.Expr);
                node.* = .{ .span = tok.span, .kind = .{ .null_lit = {} } };
                return node;
            },
            .identifier => {
                _ = self.advance();
                if (self.check(.l_brace)) {
                    const type_expr = try self.allocator.create(ast.TypeExpr);
                    type_expr.* = .{ .span = tok.span, .kind = .{ .name = tok.lexeme } };
                    return try self.parseStructInit(type_expr, tok.span);
                }
                if (self.check(.dot) and self.peekAt(1).kind == .identifier and
                    self.peekAt(2).kind == .l_brace)
                {
                    _ = self.advance();
                    const member = self.advance();
                    const qualified = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ tok.lexeme, member.lexeme });
                    const span = Span.join(tok.span, member.span);
                    const type_expr = try self.allocator.create(ast.TypeExpr);
                    type_expr.* = .{ .span = span, .kind = .{ .name = qualified } };
                    return try self.parseStructInit(type_expr, span);
                }
                const node = try self.allocator.create(ast.Expr);
                node.* = .{ .span = tok.span, .kind = .{ .ident = .{ .name = tok.lexeme } } };
                return node;
            },
            .l_paren => {
                _ = self.advance();
                const inner = (try self.parseExpr()) orelse try self.errorExpr(tok.span);
                _ = try self.expect(.r_paren, "after parenthesized expression");
                return inner;
            },
            .l_bracket => return try self.parseArrayLiteral(),
            else => {
                try self.reporter.err("E0221", tok.span, "expected an expression, found {s}", .{token.describe(tok.kind)});
                return null;
            },
        }
    }

    fn parseArrayLiteral(self: *Parser) Error!?*ast.Expr {
        const start = self.advance().span;
        var elements: std.ArrayList(*ast.Expr) = .empty;
        if (!self.check(.r_bracket)) {
            while (true) {
                const element = (try self.parseExpr()) orelse break;
                try elements.append(self.allocator, element);
                if (!self.match(.comma)) break;
            }
        }
        _ = try self.expect(.r_bracket, "after array literal");
        const node = try self.allocator.create(ast.Expr);
        node.* = .{
            .span = Span.join(start, self.peek().span),
            .kind = .{ .array_lit = try elements.toOwnedSlice(self.allocator) },
        };
        return node;
    }

    fn parseStructInit(self: *Parser, type_expr: *ast.TypeExpr, start: Span) Error!*ast.Expr {
        var fields: std.ArrayList(ast.Expr.Kind.InitField) = .empty;
        if (try self.expect(.l_brace, "to begin struct initializer")) {
            while (!self.check(.r_brace) and !self.check(.eof)) {
                const before = self.pos;
                if (!self.check(.identifier)) {
                    try self.reporter.err("E0222", self.peek().span, "expected field name, found {s}", .{token.describe(self.peek().kind)});
                    self.synchronize(.comma);
                    _ = self.match(.comma);
                    if (self.pos == before) break;
                    continue;
                }
                const field_tok = self.advance();
                _ = try self.expect(.colon, "after field name in struct initializer");
                const value = (try self.parseExpr()) orelse try self.errorExpr(self.peek().span);
                try fields.append(self.allocator, .{
                    .span = Span.join(field_tok.span, value.span),
                    .name = field_tok.lexeme,
                    .value = value,
                });
                if (!self.match(.comma)) break;
            }
            _ = try self.expect(.r_brace, "to close struct initializer");
        }
        const node = try self.allocator.create(ast.Expr);
        node.* = .{
            .span = Span.join(start, self.peek().span),
            .kind = .{ .struct_init = .{ .type_expr = type_expr, .fields = try fields.toOwnedSlice(self.allocator) } },
        };
        return node;
    }

    // ------------------------------------------------------------------
    // Literal decoding
    // ------------------------------------------------------------------

    fn cleanNumber(self: *Parser, lexeme: []const u8) ![]const u8 {
        var buffer = try self.allocator.alloc(u8, lexeme.len);
        var n: usize = 0;
        for (lexeme) |byte| {
            if (byte == '_') continue;
            buffer[n] = byte;
            n += 1;
        }
        return buffer[0..n];
    }

    fn decodeString(self: *Parser, tok: Token) ![]const u8 {
        const raw = tok.lexeme;
        const inner = if (raw.len >= 2) raw[1 .. raw.len - 1] else "";
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < inner.len) {
            const byte = inner[i];
            if (byte != '\\') {
                try out.append(self.allocator, byte);
                i += 1;
                continue;
            }
            i += 1;
            if (i >= inner.len) break;
            const esc = inner[i];
            i += 1;
            switch (esc) {
                'n' => try out.append(self.allocator, '\n'),
                'r' => try out.append(self.allocator, '\r'),
                't' => try out.append(self.allocator, '\t'),
                '0' => try out.append(self.allocator, 0),
                '\\' => try out.append(self.allocator, '\\'),
                '"' => try out.append(self.allocator, '"'),
                '\'' => try out.append(self.allocator, '\''),
                'x' => {
                    if (i + 2 > inner.len) {
                        try self.reporter.err("E0223", tok.span, "incomplete hex escape", .{});
                        break;
                    }
                    const value = std.fmt.parseInt(u8, inner[i .. i + 2], 16) catch {
                        try self.reporter.err("E0224", tok.span, "invalid hex escape", .{});
                        break;
                    };
                    try out.append(self.allocator, value);
                    i += 2;
                },
                else => {
                    try self.reporter.err("E0225", tok.span, "unknown escape sequence '\\{c}'", .{esc});
                    try out.append(self.allocator, esc);
                },
            }
        }
        return out.toOwnedSlice(self.allocator);
    }

    fn decodeChar(self: *Parser, tok: Token) !u32 {
        const raw = tok.lexeme;
        const inner = if (raw.len >= 2) raw[1 .. raw.len - 1] else "";
        if (inner.len == 0) {
            try self.reporter.err("E0226", tok.span, "empty character literal", .{});
            return 0;
        }
        if (inner[0] == '\\') {
            if (inner.len < 2) return 0;
            return switch (inner[1]) {
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                '0' => 0,
                '\\' => '\\',
                '\'' => '\'',
                '"' => '"',
                'x' => blk: {
                    if (inner.len < 4) {
                        try self.reporter.err("E0227", tok.span, "incomplete hex escape in character literal", .{});
                        break :blk 0;
                    }
                    break :blk std.fmt.parseInt(u8, inner[2..4], 16) catch 0;
                },
                else => blk: {
                    try self.reporter.err("E0228", tok.span, "unknown escape sequence in character literal", .{});
                    break :blk inner[1];
                },
            };
        }
        const view = std.unicode.Utf8View.init(inner) catch {
            try self.reporter.err("E0229", tok.span, "invalid UTF-8 in character literal", .{});
            return inner[0];
        };
        var it = view.iterator();
        return it.nextCodepoint() orelse 0;
    }

    // ------------------------------------------------------------------
    // Recovery
    // ------------------------------------------------------------------

    fn synchronize(self: *Parser, stop: Kind) void {
        while (!self.check(.eof)) {
            if (self.check(stop)) {
                _ = self.advance();
                return;
            }
            switch (self.peek().kind) {
                .kw_fn, .kw_struct, .kw_enum, .kw_extern, .kw_export => return,
                else => _ = self.advance(),
            }
        }
    }
};

pub fn parseIntegerLiteral(lexeme: []const u8) !u128 {
    var buffer: [256]u8 = undefined;
    if (lexeme.len > buffer.len) return error.Overflow;
    var n: usize = 0;
    var base: u8 = 10;
    var i: usize = 0;
    if (lexeme.len >= 2 and lexeme[0] == '0') {
        switch (lexeme[1]) {
            'x', 'X' => {
                base = 16;
                i = 2;
            },
            'b', 'B' => {
                base = 2;
                i = 2;
            },
            'o', 'O' => {
                base = 8;
                i = 2;
            },
            else => {},
        }
    }
    while (i < lexeme.len) : (i += 1) {
        if (lexeme[i] == '_') continue;
        buffer[n] = lexeme[i];
        n += 1;
    }
    if (n == 0) return error.InvalidCharacter;
    return std.fmt.parseInt(u128, buffer[0..n], base);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const TestContext = struct {
    arena: std.heap.ArenaAllocator,
    src: *source.Source,
    reporter: diagnostics.Reporter,

    fn init(self: *TestContext, text: []const u8) !void {
        self.arena = std.heap.ArenaAllocator.init(testing.allocator);
        const a = self.arena.allocator();
        self.src = try a.create(source.Source);
        self.src.* = try source.Source.init(a, "test.kyn", text);
        self.reporter = diagnostics.Reporter.init(a, self.src);
    }

    fn deinit(self: *TestContext) void {
        self.arena.deinit();
    }
};

fn parseTest(text: []const u8, ctx: *TestContext) !*ast.Program {
    _ = text;
    const a = ctx.arena.allocator();
    const lexer = @import("lexer.zig");
    var lx = lexer.Lexer.init(a, ctx.src, &ctx.reporter);
    const tokens = try lx.tokenize();
    var parser = Parser.init(a, tokens, &ctx.reporter);
    return parser.parse();
}

test "parse function and variable declarations" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\const MAX: i32 = 10;
        \\fn add(a: i32, b: i32) i32 {
        \\    let x: i32 = a + b;
        \\    return x;
        \\}
    );
    defer ctx.deinit();

    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expectEqual(@as(usize, 2), program.decls.len);
    try testing.expectEqual(std.meta.Tag(ast.Decl.Kind).var_decl, std.meta.activeTag(program.decls[0].kind));
    try testing.expectEqual(std.meta.Tag(ast.Decl.Kind).fn_decl, std.meta.activeTag(program.decls[1].kind));
    try testing.expect(!ctx.reporter.hasErrors());
}

test "precedence: 1 + 2 * 3 parses as 1 + (2 * 3)" {
    var ctx: TestContext = undefined;
    try ctx.init("fn main() i32 { return 1 + 2 * 3; }");
    defer ctx.deinit();

    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
    const fn_decl = program.decls[0].kind.fn_decl;
    const ret = fn_decl.body.?.stmts[0].kind.return_stmt;
    const expr = ret.value.?;
    try testing.expectEqual(std.meta.Tag(ast.Expr.Kind).binary, std.meta.activeTag(expr.kind));
    try testing.expectEqual(ast.BinaryOp.add, expr.kind.binary.op);
    try testing.expectEqual(ast.BinaryOp.mul, expr.kind.binary.rhs.kind.binary.op);
}

test "parse control flow and calls" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\fn main() i32 {
        \\    var i: i32 = 0;
        \\    while (i < 10) {
        \\        if (i == 5) { break; } else { i = i + 1; }
        \\    }
        \\    return i;
        \\}
    );
    defer ctx.deinit();
    _ = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
}

test "parse struct, enum, pointer types and initializer" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\struct Point { x: i32, y: i32 }
        \\enum Color: u8 { Red, Green = 3, Blue }
        \\fn main() i32 {
        \\    var p: Point = Point { x: 1, y: 2 };
        \\    let q: *Point = &p;
        \\    let c: Color = Color.Blue;
        \\    return q->x;
        \\}
    );
    defer ctx.deinit();
    _ = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
}

test "parse extern function" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\extern fn puts(s: *const u8) i32;
        \\fn main() i32 { return 0; }
    );
    defer ctx.deinit();
    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
    try testing.expect(program.decls[0].kind.fn_decl.is_extern);
}

test "parse variadic extern declaration" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\extern fn printf(format: *const u8, ...) i32;
        \\extern fn puts(s: *const u8) i32;
        \\fn main() i32 { return 0; }
    );
    defer ctx.deinit();
    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
    const variadic = program.decls[0].kind.fn_decl;
    try testing.expect(variadic.is_variadic);
    // The marker is not a parameter: only the format string is declared, which
    // is what keeps the signature usable for the fixed-argument arity check.
    try testing.expectEqual(@as(usize, 1), variadic.params.len);
    try testing.expectEqualStrings("format", variadic.params[0].name);
    try testing.expect(!program.decls[1].kind.fn_decl.is_variadic);
    try testing.expect(!program.decls[2].kind.fn_decl.is_variadic);
}

test "parse an exported variadic function and its va_arg expression" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\export fn sum(count: i32, ...) i32 {
        \\    let value: i32 = va_arg();
        \\    return value;
        \\}
    );
    defer ctx.deinit();
    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
    try testing.expectEqual(@as(usize, 1), program.decls.len);
    const fd = program.decls[0].kind.fn_decl;
    try testing.expect(fd.is_variadic);
    try testing.expect(fd.is_export);
    try testing.expect(fd.body != null);

    // `va_arg()` is an expression, not a call to a symbol: it has no callee, so
    // no identifier has to resolve for it.
    const init = fd.body.?.stmts[0].kind.var_decl.init.?;
    try testing.expect(init.kind == .va_arg);
}

test "a non-exported variadic function with a body is rejected" {
    var ctx: TestContext = undefined;
    try ctx.init("fn internal(count: i32, ...) i32 { return count; }");
    defer ctx.deinit();
    _ = try parseTest(ctx.src.text, &ctx);
    try testing.expect(ctx.reporter.hasErrors());
    try testing.expectEqualStrings("E0474", ctx.reporter.list.items[0].code);
}

test "variadic function with a body is rejected" {
    var ctx: TestContext = undefined;
    try ctx.init("fn helper(value: i32, ...) i32 { return value; }");
    defer ctx.deinit();
    _ = try parseTest(ctx.src.text, &ctx);
    try testing.expect(ctx.reporter.hasErrors());
    try testing.expectEqualStrings("E0474", ctx.reporter.list.items[0].code);
}

test "parse union and packed declarations" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\union U { c: u8, i: i32 }
        \\packed struct P { c: u8, i: i32 }
        \\packed union PU { c: u8, d: f64 }
        \\struct Plain { c: u8 }
    );
    defer ctx.deinit();
    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
    try testing.expectEqual(@as(usize, 4), program.decls.len);

    const union_decl = program.decls[0].kind.struct_decl;
    try testing.expect(union_decl.is_union);
    try testing.expect(!union_decl.is_packed);

    const packed_struct = program.decls[1].kind.struct_decl;
    try testing.expect(!packed_struct.is_union);
    try testing.expect(packed_struct.is_packed);

    const packed_union = program.decls[2].kind.struct_decl;
    try testing.expect(packed_union.is_union);
    try testing.expect(packed_union.is_packed);

    // A plain struct is neither, so the flags cannot default to true.
    const plain = program.decls[3].kind.struct_decl;
    try testing.expect(!plain.is_union);
    try testing.expect(!plain.is_packed);
}

test "atomic builtins parse with a memory order and no diagnostics" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\fn main() i32 {
        \\    var x: u32 = 0;
        \\    let p: *u32 = &x;
        \\    atomic_store(p, 5, release);
        \\    return atomic_load(p, acquire) as i32;
        \\}
    );
    defer ctx.deinit();
    _ = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
}

test "an unknown memory order is E0523" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\fn main() i32 {
        \\    var x: u32 = 0;
        \\    let p: *u32 = &x;
        \\    return atomic_load(p, sequential) as i32;
        \\}
    );
    defer ctx.deinit();
    _ = try parseTest(ctx.src.text, &ctx);
    try testing.expect(ctx.reporter.hasErrors());
    try testing.expectEqualStrings("E0523", ctx.reporter.list.items[0].code);
}

test "an atomic builtin takes exactly its operands: E0524" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\fn main() i32 {
        \\    var x: u32 = 0;
        \\    let p: *u32 = &x;
        \\    return atomic_load(p) as i32;
        \\}
    );
    defer ctx.deinit();
    _ = try parseTest(ctx.src.text, &ctx);
    try testing.expectEqualStrings("E0524", ctx.reporter.list.items[0].code);
}

test "a function cannot be declared with a builtin atomic name: E0525" {
    var ctx: TestContext = undefined;
    try ctx.init("fn atomic_store() i32 { return 0; }");
    defer ctx.deinit();
    _ = try parseTest(ctx.src.text, &ctx);
    try testing.expectEqualStrings("E0525", ctx.reporter.list.items[0].code);
}

test "the atomic read-modify-write and fence builtins parse with their orders" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\fn main() i32 {
        \\    var x: u32 = 0;
        \\    let p: *u32 = &x;
        \\    let old: u32 = atomic_exchange(p, 7, acq_rel);
        \\    let sum: u32 = atomic_fetch_add(p, 1, relaxed);
        \\    let masked: u32 = atomic_fetch_and(p, 3, release);
        \\    var expected: u32 = 8;
        \\    let ok: bool = atomic_compare_exchange(p, &expected, 9, seq_cst, acquire);
        \\    atomic_fence(seq_cst);
        \\    return (old + sum + masked + (ok as u32)) as i32;
        \\}
    );
    defer ctx.deinit();
    _ = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
}

test "a compare-exchange reads both of its orders: E0523" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\fn main() i32 {
        \\    var x: u32 = 0;
        \\    var expected: u32 = 0;
        \\    let ok: bool = atomic_compare_exchange(&x, &expected, 1, seq_cst, sequential);
        \\    return ok as i32;
        \\}
    );
    defer ctx.deinit();
    _ = try parseTest(ctx.src.text, &ctx);
    try testing.expectEqualStrings("E0523", ctx.reporter.list.items[0].code);
}

test "each atomic read-modify-write takes exactly its operands: E0524" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\fn main() i32 {
        \\    var x: u32 = 0;
        \\    let old: u32 = atomic_exchange(&x, 7);
        \\    return old as i32;
        \\}
    );
    defer ctx.deinit();
    _ = try parseTest(ctx.src.text, &ctx);
    try testing.expectEqualStrings("E0524", ctx.reporter.list.items[0].code);
}

test "a function cannot be declared with a read-modify-write builtin name: E0525" {
    var ctx: TestContext = undefined;
    try ctx.init("fn atomic_fetch_add() i32 { return 0; }");
    defer ctx.deinit();
    _ = try parseTest(ctx.src.text, &ctx);
    try testing.expectEqualStrings("E0525", ctx.reporter.list.items[0].code);
}

test "a 'packed' that does not modify an aggregate is rejected" {
    var ctx: TestContext = undefined;
    try ctx.init("packed enum E: u8 { A }");
    defer ctx.deinit();
    _ = try parseTest(ctx.src.text, &ctx);
    try testing.expect(ctx.reporter.hasErrors());
    try testing.expectEqualStrings("E0484", ctx.reporter.list.items[0].code);
}

test "parse a function type" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\fn main() i32 {
        \\    let f: fn(i32, i32) i32 = add;
        \\    let g: fn() = notify;
        \\    return f(1, 2);
        \\}
    );
    defer ctx.deinit();
    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
    const body = program.decls[0].kind.fn_decl.body.?;
    const f_ty = body.stmts[0].kind.var_decl.ty_expr.?;
    const f_sig = f_ty.kind.fn_type;
    try testing.expectEqual(@as(usize, 2), f_sig.params.len);
    try testing.expect(f_sig.ret != null);
    // A missing return type means `void`, so it stays null in the tree.
    const g_sig = body.stmts[1].kind.var_decl.ty_expr.?.kind.fn_type;
    try testing.expectEqual(@as(usize, 0), g_sig.params.len);
    try testing.expect(g_sig.ret == null);
}

test "parse errors are reported and recovered" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\fn main( i32 {
        \\    let x = ;
        \\}
        \\fn ok() i32 { return 0; }
    );
    defer ctx.deinit();
    _ = try parseTest(ctx.src.text, &ctx);
    try testing.expect(ctx.reporter.hasErrors());
}

test "parse string escapes" {
    var ctx: TestContext = undefined;
    try ctx.init("fn main() i32 { let s = \"a\\n\\x41\"; return 0; }");
    defer ctx.deinit();
    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
    const stmt = program.decls[0].kind.fn_decl.body.?.stmts[0].kind.var_decl;
    const bytes = stmt.init.?.kind.string_lit.bytes;
    try testing.expectEqualStrings("a\nA", bytes);
}

test "parser terminates when a declaration appears inside a struct body" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\struct Point { x: i32, y: { } enum Color: u8 { Red }
        \\fn main() i32 { return 0; }
    );
    defer ctx.deinit();
    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(ctx.reporter.hasErrors());
    try testing.expect(ctx.reporter.error_count <= 20);
    try testing.expectEqual(@as(usize, 3), program.decls.len);
    try testing.expectEqual(std.meta.Tag(ast.Decl.Kind).struct_decl, std.meta.activeTag(program.decls[0].kind));
    try testing.expectEqual(std.meta.Tag(ast.Decl.Kind).enum_decl, std.meta.activeTag(program.decls[1].kind));
}

test "parser terminates when a declaration appears inside an enum body" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\enum Color: u8 { Red, @@@ struct Point { x: i32 }
        \\fn main() i32 { return 0; }
    );
    defer ctx.deinit();
    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(ctx.reporter.hasErrors());
    try testing.expect(ctx.reporter.error_count <= 20);
    try testing.expectEqual(@as(usize, 3), program.decls.len);
}

test "parser terminates when a declaration appears inside a struct initializer" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\struct Point { x: i32, y: i32 }
        \\fn main() i32 {
        \\    let p: Point = Point { x: 1, @@@ fn ok() i32 { return 0; } ;
        \\    return 0;
        \\}
    );
    defer ctx.deinit();
    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(ctx.reporter.hasErrors());
    try testing.expect(ctx.reporter.error_count <= 30);
    try testing.expectEqual(@as(usize, 2), program.decls.len);
}

test "subtraction and division associate left-to-right" {
    var ctx: TestContext = undefined;
    try ctx.init("fn main() i32 { return 10 - 4 - 2; }");
    defer ctx.deinit();

    const program = try parseTest(ctx.src.text, &ctx);
    const ret = program.decls[0].kind.fn_decl.body.?.stmts[0].kind.return_stmt;
    const expr = ret.value.?;
    try testing.expectEqual(ast.BinaryOp.sub, expr.kind.binary.op);
    try testing.expectEqual(ast.BinaryOp.sub, expr.kind.binary.lhs.kind.binary.op);
    try testing.expectEqual(@as(u128, 10), expr.kind.binary.lhs.kind.binary.lhs.kind.int_lit.value);
}

test "bitwise operators respect precedence" {
    var ctx: TestContext = undefined;
    try ctx.init("fn main() i32 { return 1 | 2 ^ 3 & 4; }");
    defer ctx.deinit();

    const program = try parseTest(ctx.src.text, &ctx);
    const ret = program.decls[0].kind.fn_decl.body.?.stmts[0].kind.return_stmt;
    const expr = ret.value.?;
    try testing.expectEqual(ast.BinaryOp.bit_or, expr.kind.binary.op);
    try testing.expectEqual(ast.BinaryOp.bit_xor, expr.kind.binary.rhs.kind.binary.op);
    try testing.expectEqual(ast.BinaryOp.bit_and, expr.kind.binary.rhs.kind.binary.rhs.kind.binary.op);
}

test "shift has lower precedence than addition" {
    var ctx: TestContext = undefined;
    try ctx.init("fn main() i32 { return 1 << 2 + 3; }");
    defer ctx.deinit();

    const program = try parseTest(ctx.src.text, &ctx);
    const ret = program.decls[0].kind.fn_decl.body.?.stmts[0].kind.return_stmt;
    const expr = ret.value.?;
    try testing.expectEqual(ast.BinaryOp.shl, expr.kind.binary.op);
    try testing.expectEqual(ast.BinaryOp.add, expr.kind.binary.rhs.kind.binary.op);
}

test "as binds to the nearest multiplicative operand" {
    var ctx: TestContext = undefined;
    try ctx.init("fn main() i32 { return a * b as i64; }");
    defer ctx.deinit();

    const program = try parseTest(ctx.src.text, &ctx);
    const ret = program.decls[0].kind.fn_decl.body.?.stmts[0].kind.return_stmt;
    const expr = ret.value.?;
    try testing.expectEqual(ast.BinaryOp.mul, expr.kind.binary.op);
    try testing.expectEqual(std.meta.Tag(ast.Expr.Kind).cast, std.meta.activeTag(expr.kind.binary.rhs.kind));
}

test "assignment is right-associative" {
    var ctx: TestContext = undefined;
    try ctx.init("fn main() i32 { a = b = c; return a; }");
    defer ctx.deinit();

    const program = try parseTest(ctx.src.text, &ctx);
    const stmt = program.decls[0].kind.fn_decl.body.?.stmts[0].kind.expr;
    try testing.expectEqual(std.meta.Tag(ast.Expr.Kind).assign, std.meta.activeTag(stmt.kind));
    try testing.expectEqual(std.meta.Tag(ast.Expr.Kind).assign, std.meta.activeTag(stmt.kind.assign.value.kind));
}

test "parse open-ended and bounded slice expressions" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\fn main() i32 {
        \\    let a = arr[..];
        \\    let b = arr[1..];
        \\    let c = arr[..3];
        \\    let d = arr[1..3];
        \\    return 0;
        \\}
    );
    defer ctx.deinit();

    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
    const stmts = program.decls[0].kind.fn_decl.body.?.stmts;

    const full = stmts[0].kind.var_decl.init.?.kind.slice;
    try testing.expect(full.start == null);
    try testing.expect(full.end == null);

    const from = stmts[1].kind.var_decl.init.?.kind.slice;
    try testing.expect(from.start != null);
    try testing.expect(from.end == null);

    const up_to = stmts[2].kind.var_decl.init.?.kind.slice;
    try testing.expect(up_to.start == null);
    try testing.expect(up_to.end != null);

    const bounded = stmts[3].kind.var_decl.init.?.kind.slice;
    try testing.expect(bounded.start != null);
    try testing.expect(bounded.end != null);
}

test "parse a match with patterns and a wildcard" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\fn main() i32 {
        \\    match (x) {
        \\        1 => { return 1; },
        \\        2 => { return 2; },
        \\        _ => { return 3; },
        \\    }
        \\}
    );
    defer ctx.deinit();

    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
    const stmts = program.decls[0].kind.fn_decl.body.?.stmts;
    try testing.expectEqual(@as(usize, 1), stmts.len);

    const match_stmt = stmts[0].kind.match_stmt;
    try testing.expectEqual(@as(usize, 3), match_stmt.arms.len);
    // The first two arms name a pattern; the last is the wildcard, which is what
    // makes the list exhaustive.
    try testing.expect(match_stmt.arms[0].pattern != null);
    try testing.expect(match_stmt.arms[1].pattern != null);
    try testing.expect(match_stmt.arms[2].pattern == null);
}

test "parse a payload-carrying variant and its binding" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\enum Shape { Circle(f64), Empty }
        \\fn main() i32 {
        \\    var s: Shape = Shape.Circle(1.5);
        \\    match (s) {
        \\        Shape.Circle(r) => { return 1; },
        \\        _ => { return 0; },
        \\    }
        \\}
    );
    defer ctx.deinit();

    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());

    // `Circle(f64)` is a payload; `Empty` carries none.
    const variants = program.decls[0].kind.enum_decl.variants;
    try testing.expect(variants[0].payload_expr != null);
    try testing.expect(variants[1].payload_expr == null);

    // The arm names both a pattern and the binding the payload lands in.
    const match_stmt = program.decls[1].kind.fn_decl.body.?.stmts[1].kind.match_stmt;
    try testing.expect(match_stmt.arms[0].pattern != null);
    try testing.expect(match_stmt.arms[0].binding != null);
    try testing.expectEqualStrings("r", match_stmt.arms[0].binding.?.name);
    // The wildcard arm binds nothing.
    try testing.expect(match_stmt.arms[1].pattern == null);
    try testing.expect(match_stmt.arms[1].binding == null);
}

test "parse a for loop with every clause, and with none" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\fn main() i32 {
        \\    for (var i: i32 = 0; i < 3; i += 1) { }
        \\    for (;;) { break; }
        \\    for (; i < 2;) { }
        \\}
    );
    defer ctx.deinit();

    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
    const stmts = program.decls[0].kind.fn_decl.body.?.stmts;
    try testing.expectEqual(@as(usize, 3), stmts.len);

    // A declaration initializer is a statement, so the counter is not an
    // expression and the clause cannot drift from a `var` elsewhere.
    const decl = stmts[0].kind.for_stmt;
    try testing.expect(decl.init != null);
    try testing.expectEqual(true, decl.init.?.kind == .var_decl);
    try testing.expect(decl.cond != null);
    try testing.expect(decl.step != null);

    // Every clause omitted is an intentional infinite loop, not a parse error.
    const forever = stmts[1].kind.for_stmt;
    try testing.expect(forever.init == null);
    try testing.expect(forever.cond == null);
    try testing.expect(forever.step == null);

    // Only the condition: a loop that advances elsewhere.
    const cond_only = stmts[2].kind.for_stmt;
    try testing.expect(cond_only.init == null);
    try testing.expect(cond_only.cond != null);
    try testing.expect(cond_only.step == null);
}

test "a for initializer accepts an expression as well as a declaration" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\fn main() i32 {
        \\    var k: i32 = 0;
        \\    for (k = 10; k < 12; k += 1) { }
        \\}
    );
    defer ctx.deinit();

    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
    const loop = program.decls[0].kind.fn_decl.body.?.stmts[1].kind.for_stmt;
    try testing.expect(loop.init.?.kind == .expr);
}

test "parse a defer whose body is a block" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\fn main() i32 {
        \\    defer { }
        \\    defer {
        \\        var x: i32 = 1;
        \\    }
        \\    return 0;
        \\}
    );
    defer ctx.deinit();

    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
    const stmts = program.decls[0].kind.fn_decl.body.?.stmts;
    try testing.expectEqual(@as(usize, 3), stmts.len);

    // The body is a block, not an expression: `defer f();` is not a form the
    // language has, so nothing here can be mistaken for one.
    try testing.expectEqual(@as(usize, 0), stmts[0].kind.defer_stmt.body.stmts.len);
    try testing.expectEqual(@as(usize, 1), stmts[1].kind.defer_stmt.body.stmts.len);
    // No trailing `;`, like `if` and `while`.
    try testing.expect(stmts[2].kind == .return_stmt);
}

test "parse a throws clause on a function declaration" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\fn open() *u8 throws FileError {
        \\    return null;
        \\}
    );
    defer ctx.deinit();
    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
    const fd = program.decls[0].kind.fn_decl;
    try testing.expect(fd.throws_expr != null);
    try testing.expectEqualStrings("FileError", fd.throws_expr.?.kind.name);
}

test "parse a throws clause on a function type" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\fn main() i32 {
        \\    let f: fn(i32) i32 throws FileError = open;
        \\    return 0;
        \\}
    );
    defer ctx.deinit();
    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
    const f_ty = program.decls[0].kind.fn_decl.body.?.stmts[0].kind.var_decl.ty_expr.?;
    const sig = f_ty.kind.fn_type;
    try testing.expect(sig.throws != null);
    try testing.expectEqualStrings("FileError", sig.throws.?.kind.name);
}

test "parse raise, errdefer and their statement kinds" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\fn f() i32 throws E {
        \\    raise E.Bad;
        \\    errdefer { }
        \\    return 0;
        \\}
    );
    defer ctx.deinit();
    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
    const stmts = program.decls[0].kind.fn_decl.body.?.stmts;
    try testing.expectEqual(@as(usize, 3), stmts.len);
    try testing.expectEqual(std.meta.Tag(ast.Stmt.Kind).raise_stmt, std.meta.activeTag(stmts[0].kind));
    try testing.expectEqual(std.meta.Tag(ast.Stmt.Kind).errdefer_stmt, std.meta.activeTag(stmts[1].kind));
    try testing.expectEqual(std.meta.Tag(ast.Stmt.Kind).return_stmt, std.meta.activeTag(stmts[2].kind));
    // The raise's expression is the enum variant access.
    try testing.expectEqual(std.meta.Tag(ast.Expr.Kind).field, std.meta.activeTag(stmts[0].kind.raise_stmt.expr.kind));
}

test "parse try and catch expressions" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\fn main() i32 throws E {
        \\    let a: i32 = try open();
        \\    let b: i32 = open() catch err => fallback();
        \\    let c: i32 = open() catch err => fallback() catch other => 0;
        \\    return a + b + c;
        \\}
    );
    defer ctx.deinit();
    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
    const stmts = program.decls[0].kind.fn_decl.body.?.stmts;

    // `try` wraps the call directly.
    const try_expr = stmts[0].kind.var_decl.init.?;
    try testing.expectEqual(std.meta.Tag(ast.Expr.Kind).try_expr, std.meta.activeTag(try_expr.kind));
    try testing.expectEqual(std.meta.Tag(ast.Expr.Kind).call, std.meta.activeTag(try_expr.kind.try_expr.operand.kind));

    // A single catch binds the error name.
    const catch1 = stmts[1].kind.var_decl.init.?;
    try testing.expectEqual(std.meta.Tag(ast.Expr.Kind).catch_expr, std.meta.activeTag(catch1.kind));
    try testing.expectEqualStrings("err", catch1.kind.catch_expr.name);

    // Catch is right-associative: the second catch wraps the handler.
    const catch2 = stmts[2].kind.var_decl.init.?;
    try testing.expectEqual(std.meta.Tag(ast.Expr.Kind).catch_expr, std.meta.activeTag(catch2.kind));
    try testing.expectEqualStrings("err", catch2.kind.catch_expr.name);
    const handler = catch2.kind.catch_expr.handler;
    try testing.expectEqual(std.meta.Tag(ast.Expr.Kind).catch_expr, std.meta.activeTag(handler.kind));
    try testing.expectEqualStrings("other", handler.kind.catch_expr.name);
}

test "try binds tighter than binary operators" {
    var ctx: TestContext = undefined;
    try ctx.init("fn main() i32 throws E { return try f() + 1; }");
    defer ctx.deinit();
    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
    const expr = program.decls[0].kind.fn_decl.body.?.stmts[0].kind.return_stmt.value.?;
    try testing.expectEqual(ast.BinaryOp.add, expr.kind.binary.op);
    try testing.expectEqual(std.meta.Tag(ast.Expr.Kind).try_expr, std.meta.activeTag(expr.kind.binary.lhs.kind));
}

test "catch is the lowest-precedence expression form" {
    var ctx: TestContext = undefined;
    try ctx.init("fn main() i32 { return f() + 1 catch err => 0; }");
    defer ctx.deinit();
    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
    const expr = program.decls[0].kind.fn_decl.body.?.stmts[0].kind.return_stmt.value.?;
    // The whole `f() + 1` is the operand the catch attaches to.
    try testing.expectEqual(std.meta.Tag(ast.Expr.Kind).catch_expr, std.meta.activeTag(expr.kind));
    try testing.expectEqual(ast.BinaryOp.add, expr.kind.catch_expr.operand.kind.binary.op);
}

test "accepts noreturn as a function modifier in every order" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\noreturn fn spin() void { while (true) {
        \\} }
        \\extern noreturn fn halt() void;
        \\export noreturn fn boom() void { while (true) {
        \\} }
        \\noreturn extern fn halt2() void;
    );
    defer ctx.deinit();
    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
    try testing.expectEqual(@as(usize, 4), program.decls.len);
    for (program.decls) |decl| {
        try testing.expectEqual(std.meta.Tag(ast.Decl.Kind).fn_decl, std.meta.activeTag(decl.kind));
        try testing.expect(decl.kind.fn_decl.is_noreturn);
    }
    try testing.expect(program.decls[1].kind.fn_decl.is_extern);
    try testing.expect(program.decls[2].kind.fn_decl.is_export);
    try testing.expect(program.decls[3].kind.fn_decl.is_extern);
}

test "rejects noreturn on something that is not a function" {
    var ctx: TestContext = undefined;
    try ctx.init("noreturn var x: i32 = 1;");
    defer ctx.deinit();
    const program = try parseTest(ctx.src.text, &ctx);
    _ = program;
    try testing.expect(ctx.reporter.hasErrors());
}

test "parse asm statements: every valid section shape" {
    var ctx: TestContext = undefined;
    try ctx.init(
        \\fn f() i32 {
        \\    var a: i32 = 0;
        \\    var b: i32 = 0;
        \\    asm("nop");
        \\    asm("movl %1, %0" : "=r"(a) : "r"(b) : "memory");
        \\    asm("x" :: "i"(7));
        \\    asm("x" ::: "cc");
        \\    return a + b;
        \\}
    );
    defer ctx.deinit();
    const program = try parseTest(ctx.src.text, &ctx);
    try testing.expect(!ctx.reporter.hasErrors());
    const stmts = program.decls[0].kind.fn_decl.body.?.stmts;
    try testing.expectEqual(@as(usize, 7), stmts.len);
    for (stmts[2..6]) |stmt| {
        try testing.expectEqual(std.meta.Tag(ast.Stmt.Kind).asm_stmt, std.meta.activeTag(stmt.kind));
    }

    const bare = stmts[2].kind.asm_stmt;
    try testing.expectEqual(@as(usize, 0), bare.outputs.len);
    try testing.expectEqual(@as(usize, 0), bare.inputs.len);
    try testing.expectEqual(@as(usize, 0), bare.clobbers.len);
    try testing.expectEqualStrings("nop", bare.template);

    const full = stmts[3].kind.asm_stmt;
    try testing.expectEqual(@as(usize, 1), full.outputs.len);
    try testing.expectEqualStrings("=r", full.outputs[0].constraint);
    try testing.expectEqual(std.meta.Tag(ast.Expr.Kind).ident, std.meta.activeTag(full.outputs[0].value.kind));
    try testing.expectEqual(@as(usize, 1), full.inputs.len);
    try testing.expectEqualStrings("r", full.inputs[0].constraint);
    try testing.expectEqual(@as(usize, 1), full.clobbers.len);
    try testing.expectEqualStrings("memory", full.clobbers[0]);
    try testing.expectEqualStrings("movl %1, %0", full.template);

    // An empty outputs section, with the input section after it.
    const no_outputs = stmts[4].kind.asm_stmt;
    try testing.expectEqual(@as(usize, 0), no_outputs.outputs.len);
    try testing.expectEqual(@as(usize, 1), no_outputs.inputs.len);
    try testing.expectEqualStrings("i", no_outputs.inputs[0].constraint);
    try testing.expectEqual(std.meta.Tag(ast.Expr.Kind).int_lit, std.meta.activeTag(no_outputs.inputs[0].value.kind));

    // Empty outputs and inputs, clobbers only.
    const clobbers_only = stmts[5].kind.asm_stmt;
    try testing.expectEqual(@as(usize, 0), clobbers_only.outputs.len);
    try testing.expectEqual(@as(usize, 0), clobbers_only.inputs.len);
    try testing.expectEqual(@as(usize, 1), clobbers_only.clobbers.len);
    try testing.expectEqualStrings("cc", clobbers_only.clobbers[0]);
}

test "rejects malformed asm statements with the token code" {
    const bad = [_][]const u8{
        "fn f() void { asm \"nop\"; }",
        "fn f() void { asm(\"nop\"; }",
        "fn f() void { asm(nop); }",
        "fn f() void { var a: i32 = 0; asm(\"x\" :); }",
        "fn f() void { var a: i32 = 0; asm(\"x\" : \"=r\"(a),); }",
        "fn f() void { var a: i32 = 0; asm(\"x\" : \"=r\" a); }",
        "fn f() void { asm(\"x\" ::); }",
        "fn f() void { asm(\"nop\") }",
    };
    for (bad) |text| {
        var ctx: TestContext = undefined;
        try ctx.init(text);
        defer ctx.deinit();
        const program = try parseTest(ctx.src.text, &ctx);
        _ = program;
        try testing.expect(ctx.reporter.hasErrors());
        try testing.expectEqualStrings("E0201", ctx.reporter.list.items[0].code);
    }
}
