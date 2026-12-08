const std = @import("std");
const Expr = @import("parser.zig").Expr;
const environment = @import("environment.zig");
const Env = environment.Env;
const Assumption = environment.Assumption;
const symbolic = @import("symbolic.zig");
const eval = @import("evaluator.zig").eval;
const applyFunction = @import("evaluator.zig").applyFunction;

/// Narrows an evaluator error to the builtin error set without masking
/// user-raised errors as "invalid argument".
fn builtinError(err: anyerror) BuiltinError {
    return switch (err) {
        error.OutOfMemory => BuiltinError.OutOfMemory,
        error.InvalidArgument => BuiltinError.InvalidArgument,
        error.Undefined => BuiltinError.Undefined,
        else => BuiltinError.EvaluationError,
    };
}

pub const BuiltinError = error{
    InvalidArgument,
    OutOfMemory,
    EvaluationError,
    /// The operation is mathematically undefined for the given input
    /// (e.g. Taylor expansion at a singularity).
    Undefined,
};

pub const BuiltinFn = *const fn (args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr;

// ============================================================================
// Exact rational arithmetic: (rational p q) with q > 0, gcd(|p|, q) = 1.
// A rational never has q == 1 (that would be a plain integer number).
// ============================================================================

const RationalVal = struct { p: i64, q: i64 };

/// Interprets an expression as an exact rational: integer-valued numbers
/// become p/1; (rational p q) lists are unpacked. Non-integer floats and
/// everything else return null.
pub fn asRational(e: *const Expr) ?RationalVal {
    switch (e.*) {
        .number => |n| {
            if (n == @floor(n) and @abs(n) <= 9.0e15) {
                return .{ .p = @intFromFloat(n), .q = 1 };
            }
            return null;
        },
        .list => |lst| {
            if (lst.items.len == 3 and lst.items[0].* == .symbol and
                std.mem.eql(u8, lst.items[0].symbol, "rational") and
                lst.items[1].* == .number and lst.items[2].* == .number)
            {
                const p = lst.items[1].number;
                const q = lst.items[2].number;
                if (p == @floor(p) and q == @floor(q) and @abs(p) <= 9.0e15 and @abs(q) <= 9.0e15 and q != 0) {
                    return .{ .p = @intFromFloat(p), .q = @intFromFloat(q) };
                }
            }
            return null;
        },
        else => return null,
    }
}

fn gcdI64(a: i64, b: i64) i64 {
    var x: i64 = @intCast(@abs(a));
    var y: i64 = @intCast(@abs(b));
    while (y != 0) {
        const t = y;
        y = @mod(x, y);
        x = t;
    }
    return x;
}

/// Creates a normalized rational (or plain number when q divides p).
pub fn makeRationalOrInt(allocator: std.mem.Allocator, p_in: i64, q_in: i64) BuiltinError!*Expr {
    if (q_in == 0) return BuiltinError.InvalidArgument;
    var p = p_in;
    var q = q_in;
    if (q < 0) {
        p = -p;
        q = -q;
    }
    if (p == 0) {
        const r = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        r.* = .{ .number = 0 };
        return r;
    }
    const g = gcdI64(p, q);
    p = @divExact(p, g);
    q = @divExact(q, g);
    if (q == 1) {
        const r = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        r.* = .{ .number = @floatFromInt(p) };
        return r;
    }
    var list: std.ArrayList(*Expr) = .empty;
    const head = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    head.* = .{ .symbol = "rational" };
    list.append(allocator, head) catch return BuiltinError.OutOfMemory;
    const pe = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    pe.* = .{ .number = @floatFromInt(p) };
    list.append(allocator, pe) catch return BuiltinError.OutOfMemory;
    const qe = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    qe.* = .{ .number = @floatFromInt(q) };
    list.append(allocator, qe) catch return BuiltinError.OutOfMemory;
    const r = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    r.* = .{ .list = list };
    return r;
}

/// The float value of a number or rational (for coercion into
/// float-only functions such as sin/exp).
pub fn numericF64(e: *const Expr) ?f64 {
    switch (e.*) {
        .number => |n| return n,
        .big => |b| return b.toConst().toFloat(f64, .nearest_even)[0],
        else => {
            if (asRational(e)) |r| {
                return @as(f64, @floatFromInt(r.p)) / @as(f64, @floatFromInt(r.q));
            }
            return null;
        },
    }
}

// ============================================================================
// Arbitrary-precision integers: .big holds normalized limbs (see parser.zig).
// Any integer-valued operand can enter big arithmetic; results demote back
// to plain numbers when exactly representable in f64.
// ============================================================================

const BigInt = std.math.big.int.Managed;

/// True when any argument is a big integer (promotes the whole operation).
fn anyBig(args: std.ArrayList(*Expr)) bool {
    for (args.items) |a| {
        if (a.* == .big) return true;
    }
    return false;
}

/// Reads an expression as an arbitrary-precision integer (bigs and
/// integer-valued plain numbers). Caller owns (and must deinit) the result.
fn bigFromExpr(e: *const Expr, allocator: std.mem.Allocator) ?BigInt {
    switch (e.*) {
        .big => |b| {
            var m = BigInt.init(allocator) catch return null;
            m.copy(b.toConst()) catch {
                m.deinit();
                return null;
            };
            return m;
        },
        .number => |n| {
            if (n == @floor(n) and @abs(n) <= 9.0e15) {
                return BigInt.initSet(allocator, @as(i64, @intFromFloat(n))) catch null;
            }
            return null;
        },
        else => return null,
    }
}

/// Wraps a computed big integer as an Expr, demoting to a plain number when
/// the value is exactly representable in f64. Consumes (deinits) `m`.
pub fn makeBigResult(allocator: std.mem.Allocator, m: *BigInt) BuiltinError!*Expr {
    defer m.deinit();
    const c = m.toConst();
    if (c.fitsInTwosComp(.signed, 54)) {
        const v = c.toInt(i64) catch return BuiltinError.OutOfMemory;
        const r = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        r.* = .{ .number = @floatFromInt(v) };
        return r;
    }
    const limbs = allocator.dupe(std.math.big.Limb, c.limbs) catch return BuiltinError.OutOfMemory;
    const r = allocator.create(Expr) catch {
        allocator.free(limbs);
        return BuiltinError.OutOfMemory;
    };
    r.* = .{ .big = .{ .limbs = limbs, .positive = c.positive } };
    return r;
}

/// Folds integer arguments with a big-int operation. Returns null when any
/// argument isn't an integer (caller falls through to float paths).
fn bigFold(args: std.ArrayList(*Expr), allocator: std.mem.Allocator, comptime op: enum { add, sub, mul }) BuiltinError!?*Expr {
    var acc = bigFromExpr(args.items[0], allocator) orelse return null;
    for (args.items[1..]) |arg| {
        var b = bigFromExpr(arg, allocator) orelse {
            acc.deinit();
            return null;
        };
        defer b.deinit();
        const res = switch (op) {
            .add => acc.add(&acc, &b),
            .sub => acc.sub(&acc, &b),
            .mul => acc.mul(&acc, &b),
        };
        res catch {
            acc.deinit();
            return BuiltinError.OutOfMemory;
        };
    }
    return try makeBigResult(allocator, &acc);
}

/// Exact comparison of two integer expressions (either may be big).
/// Returns null when either side isn't an integer.
fn bigOrder(a: *const Expr, b: *const Expr, allocator: std.mem.Allocator) ?std.math.Order {
    var ma = bigFromExpr(a, allocator) orelse return null;
    defer ma.deinit();
    var mb = bigFromExpr(b, allocator) orelse return null;
    defer mb.deinit();
    return ma.toConst().order(mb.toConst());
}

const RatOverflow = error{Overflow};

fn ratAdd(a: RationalVal, b: RationalVal) RatOverflow!RationalVal {
    // a.p/a.q + b.p/b.q = (a.p*b.q + b.p*a.q) / (a.q*b.q)
    const num1 = std.math.mul(i64, a.p, b.q) catch return error.Overflow;
    const num2 = std.math.mul(i64, b.p, a.q) catch return error.Overflow;
    const num = std.math.add(i64, num1, num2) catch return error.Overflow;
    const den = std.math.mul(i64, a.q, b.q) catch return error.Overflow;
    return .{ .p = num, .q = den };
}

fn ratMul(a: RationalVal, b: RationalVal) RatOverflow!RationalVal {
    // Cross-reduce first to keep intermediates small
    const g1 = gcdI64(a.p, b.q);
    const g2 = gcdI64(b.p, a.q);
    const p1 = if (g1 != 0) @divExact(a.p, g1) else a.p;
    const q2r = if (g1 != 0) @divExact(b.q, g1) else b.q;
    const p2 = if (g2 != 0) @divExact(b.p, g2) else b.p;
    const q1r = if (g2 != 0) @divExact(a.q, g2) else a.q;
    const num = std.math.mul(i64, p1, p2) catch return error.Overflow;
    const den = std.math.mul(i64, q1r, q2r) catch return error.Overflow;
    return .{ .p = num, .q = den };
}

fn ratNeg(a: RationalVal) RationalVal {
    return .{ .p = -a.p, .q = a.q };
}

fn ratInv(a: RationalVal) RatOverflow!RationalVal {
    if (a.p == 0) return error.Overflow; // caller treats as failure
    return .{ .p = a.q, .q = a.p };
}

// ============================================================================
// Shared numeric helpers (complex values, vectors, matrices, safe indexing)
// ============================================================================

const ComplexVal = struct { re: f64, im: f64 };

/// Interprets an expression as a complex value: plain numbers have zero
/// imaginary part; (complex re im) lists with numeric parts are unpacked.
fn asComplex(e: *const Expr) ?ComplexVal {
    switch (e.*) {
        .number => |n| return .{ .re = n, .im = 0 },
        .list => |lst| {
            if (lst.items.len == 3 and lst.items[0].* == .symbol and
                std.mem.eql(u8, lst.items[0].symbol, "complex") and
                lst.items[1].* == .number and lst.items[2].* == .number)
            {
                return .{ .re = lst.items[1].number, .im = lst.items[2].number };
            }
            return null;
        },
        else => return null,
    }
}

/// Creates a plain number when the imaginary part is zero, else (complex re im).
fn makeComplexOrReal(env: *Env, re: f64, im: f64) BuiltinError!*Expr {
    if (im == 0) {
        const r = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        r.* = .{ .number = re };
        return r;
    }
    return symbolic.makeComplex(env.allocator, re, im) catch return BuiltinError.OutOfMemory;
}

fn isTaggedList(e: *const Expr, tag: []const u8) bool {
    if (e.* != .list) return false;
    if (e.list.items.len == 0) return false;
    const head = e.list.items[0];
    return head.* == .symbol and std.mem.eql(u8, head.symbol, tag);
}

fn isVectorExpr(e: *const Expr) bool {
    return isTaggedList(e, "vector");
}

fn isMatrixExpr(e: *const Expr) bool {
    return isTaggedList(e, "matrix");
}

/// Converts a float to a list/vector index, rejecting negatives,
/// non-integers, and out-of-range values.
fn floatToIndex(n: f64, len: usize) ?usize {
    if (n < 0 or n != @floor(n) or n >= 1e15) return null;
    const idx: usize = @intFromFloat(n);
    if (idx >= len) return null;
    return idx;
}

/// Builds a simplified binary operation of two expression copies.
fn simplifiedBinOp(env: *Env, op: []const u8, a: *const Expr, b: *const Expr) BuiltinError!*Expr {
    const a_copy = symbolic.copyExpr(a, env.allocator) catch return BuiltinError.OutOfMemory;
    const b_copy = symbolic.copyExpr(b, env.allocator) catch return BuiltinError.OutOfMemory;
    const combined = symbolic.makeBinOp(env.allocator, op, a_copy, b_copy) catch return BuiltinError.OutOfMemory;
    defer {
        combined.deinit(env.allocator);
        env.allocator.destroy(combined);
    }
    return symbolic.simplify(combined, env.allocator) catch return BuiltinError.OutOfMemory;
}

/// Elementwise binary op over two vectors of equal length.
fn vectorElementwise(env: *Env, op: []const u8, a: *const Expr, b: *const Expr) BuiltinError!*Expr {
    const a_items = a.list.items[1..];
    const b_items = b.list.items[1..];
    if (a_items.len != b_items.len) return BuiltinError.InvalidArgument;

    var list: std.ArrayList(*Expr) = .empty;
    errdefer {
        for (list.items) |item| {
            item.deinit(env.allocator);
            env.allocator.destroy(item);
        }
        list.deinit(env.allocator);
    }
    const head = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    head.* = .{ .symbol = "vector" };
    list.append(env.allocator, head) catch return BuiltinError.OutOfMemory;
    for (a_items, b_items) |ea, eb| {
        list.append(env.allocator, try simplifiedBinOp(env, op, ea, eb)) catch return BuiltinError.OutOfMemory;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

/// Elementwise binary op over two matrices of equal shape.
fn matrixElementwise(env: *Env, op: []const u8, a: *const Expr, b: *const Expr) BuiltinError!*Expr {
    const a_rows = a.list.items[1..];
    const b_rows = b.list.items[1..];
    if (a_rows.len != b_rows.len) return BuiltinError.InvalidArgument;

    var list: std.ArrayList(*Expr) = .empty;
    errdefer {
        for (list.items) |item| {
            item.deinit(env.allocator);
            env.allocator.destroy(item);
        }
        list.deinit(env.allocator);
    }
    const head = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    head.* = .{ .symbol = "matrix" };
    list.append(env.allocator, head) catch return BuiltinError.OutOfMemory;
    for (a_rows, b_rows) |ra, rb| {
        if (ra.* != .list or rb.* != .list) return BuiltinError.InvalidArgument;
        if (ra.list.items.len != rb.list.items.len) return BuiltinError.InvalidArgument;
        var row: std.ArrayList(*Expr) = .empty;
        errdefer {
            for (row.items) |item| {
                item.deinit(env.allocator);
                env.allocator.destroy(item);
            }
            row.deinit(env.allocator);
        }
        for (ra.list.items, rb.list.items) |ea, eb| {
            row.append(env.allocator, try simplifiedBinOp(env, op, ea, eb)) catch return BuiltinError.OutOfMemory;
        }
        const row_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        row_expr.* = .{ .list = row };
        list.append(env.allocator, row_expr) catch return BuiltinError.OutOfMemory;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

/// Scales every element of a vector or matrix by a scalar expression.
fn scaleElementwise(env: *Env, container: *const Expr, scalar: *const Expr) BuiltinError!*Expr {
    var list: std.ArrayList(*Expr) = .empty;
    errdefer {
        for (list.items) |item| {
            item.deinit(env.allocator);
            env.allocator.destroy(item);
        }
        list.deinit(env.allocator);
    }
    const head_copy = symbolic.copyExpr(container.list.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, head_copy) catch return BuiltinError.OutOfMemory;

    const is_matrix = isMatrixExpr(container);
    for (container.list.items[1..]) |elem| {
        if (is_matrix) {
            if (elem.* != .list) return BuiltinError.InvalidArgument;
            var row: std.ArrayList(*Expr) = .empty;
            errdefer {
                for (row.items) |item| {
                    item.deinit(env.allocator);
                    env.allocator.destroy(item);
                }
                row.deinit(env.allocator);
            }
            for (elem.list.items) |cell| {
                row.append(env.allocator, try simplifiedBinOp(env, "*", scalar, cell)) catch return BuiltinError.OutOfMemory;
            }
            const row_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            row_expr.* = .{ .list = row };
            list.append(env.allocator, row_expr) catch return BuiltinError.OutOfMemory;
        } else {
            list.append(env.allocator, try simplifiedBinOp(env, "*", scalar, elem)) catch return BuiltinError.OutOfMemory;
        }
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

// ============================================================================
// Basic numeric functions: abs, floor, ceil, round, sign
// ============================================================================

/// Shared implementation for simple unary numeric functions with symbolic
/// passthrough (returns an inert (name x) expression for symbolic args).
fn unaryNumeric(args: std.ArrayList(*Expr), env: *Env, name: []const u8, f: *const fn (f64) f64) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    if (args.items[0].* == .number) {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = f(args.items[0].number) };
        return result;
    }

    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = name };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

fn absF(x: f64) f64 {
    return @abs(x);
}
fn floorF(x: f64) f64 {
    return @floor(x);
}
fn ceilF(x: f64) f64 {
    return @ceil(x);
}
fn roundF(x: f64) f64 {
    return @round(x);
}
fn signF(x: f64) f64 {
    if (x > 0) return 1;
    if (x < 0) return -1;
    return 0;
}

pub fn builtin_abs(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (abs x) - absolute value; (abs (complex a b)) is the magnitude
    if (args.items.len == 1) {
        if (args.items[0].* == .big) {
            var m = bigFromExpr(args.items[0], env.allocator) orelse return BuiltinError.OutOfMemory;
            m.abs();
            return makeBigResult(env.allocator, &m);
        }
        if (asComplex(args.items[0])) |c| {
            const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            result.* = .{ .number = @sqrt(c.re * c.re + c.im * c.im) };
            return result;
        }
    }
    return unaryNumeric(args, env, "abs", absF);
}

pub fn builtin_floor(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    return unaryNumeric(args, env, "floor", floorF);
}

pub fn builtin_ceil(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    return unaryNumeric(args, env, "ceil", ceilF);
}

pub fn builtin_round(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    return unaryNumeric(args, env, "round", roundF);
}

pub fn builtin_sign(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // Normalized bigs are never zero, so the sign is just the flag
    if (args.items.len == 1 and args.items[0].* == .big) {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = if (args.items[0].big.positive) 1 else -1 };
        return result;
    }
    return unaryNumeric(args, env, "sign", signF);
}

/// True when any argument is an exact (rational p q) value.
fn anyRational(args: std.ArrayList(*Expr)) bool {
    for (args.items) |arg| {
        if (arg.* == .list and asRational(arg) != null) return true;
    }
    return false;
}

/// All arguments as rationals (integers included), or null if any argument
/// is not exactly representable.
fn allRational(args: std.ArrayList(*Expr), buf: []RationalVal) ?[]RationalVal {
    if (args.items.len > buf.len) return null;
    for (args.items, 0..) |arg, i| {
        buf[i] = asRational(arg) orelse return null;
    }
    return buf[0..args.items.len];
}

/// All arguments as floats (numbers and rationals), or null.
fn allNumericF64(args: std.ArrayList(*Expr), buf: []f64) ?[]f64 {
    if (args.items.len > buf.len) return null;
    for (args.items, 0..) |arg, i| {
        buf[i] = numericF64(arg) orelse return null;
    }
    return buf[0..args.items.len];
}

// ============================================================================
// String operations
// ============================================================================

fn makeString(allocator: std.mem.Allocator, text: []const u8) BuiltinError!*Expr {
    const duped = allocator.dupe(u8, text) catch return BuiltinError.OutOfMemory;
    const result = allocator.create(Expr) catch {
        allocator.free(duped);
        return BuiltinError.OutOfMemory;
    };
    result.* = .{ .string = duped };
    return result;
}

// ============================================================================
// I/O: print and read
// ============================================================================

// ============================================================================
// Type predicates, apply, and error handling
// ============================================================================

fn makeBool(allocator: std.mem.Allocator, b: bool) BuiltinError!*Expr {
    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = if (b) 1 else 0 };
    return result;
}

// ============================================================================
// Programs: load, args, exit, random, sort, assoc
// ============================================================================

pub fn builtin_load(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (load "file.lspm") - evaluates a file in the current environment
    if (comptime @import("builtin").os.tag == .freestanding) {
        // No file system in the browser playground
        return BuiltinError.EvaluationError;
    }
    if (args.items.len != 1 or args.items[0].* != .string) return BuiltinError.InvalidArgument;
    const io = env.io orelse return BuiltinError.EvaluationError;
    const path = args.items[0].string;

    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, env.allocator, .limited(1024 * 1024 * 10)) catch
        return BuiltinError.InvalidArgument;
    defer env.allocator.free(raw);

    // Strip comments and shebang; keep the cleaned source alive for the
    // session since parsed symbols reference it
    var cleaned: std.Io.Writer.Allocating = .init(env.allocator);
    errdefer cleaned.deinit();
    var lines = std.mem.splitScalar(u8, raw, '\n');
    var first = true;
    while (lines.next()) |line| {
        defer first = false;
        if (first and std.mem.startsWith(u8, line, "#!")) continue;
        var in_str = false;
        var end: usize = line.len;
        for (line, 0..) |c, i| {
            if (c == '"') in_str = !in_str;
            if (c == ';' and !in_str) {
                end = i;
                break;
            }
        }
        cleaned.writer.writeAll(line[0..end]) catch return BuiltinError.OutOfMemory;
        cleaned.writer.writeAll("\n") catch return BuiltinError.OutOfMemory;
    }
    const source = cleaned.toOwnedSlice() catch return BuiltinError.OutOfMemory;
    env.keepBuffer(source) catch {
        env.allocator.free(source);
        return BuiltinError.OutOfMemory;
    };

    var tokenizer = @import("tokenizer.zig").Tokenizer.init(source);
    var tokens: std.ArrayList([]const u8) = .empty;
    defer tokens.deinit(env.allocator);
    while (tokenizer.next()) |tok| {
        tokens.append(env.allocator, tok) catch return BuiltinError.OutOfMemory;
    }

    var parser = @import("parser.zig").Parser.init(env.allocator, tokens);
    var count: f64 = 0;
    while (parser.position < tokens.items.len) {
        const expr = parser.parseExpr() catch return BuiltinError.InvalidArgument;
        defer {
            expr.deinit(env.allocator);
            env.allocator.destroy(expr);
        }
        const result = eval(expr, env) catch |err| switch (err) {
            error.OutOfMemory => return BuiltinError.OutOfMemory,
            else => return BuiltinError.EvaluationError,
        };
        result.deinit(env.allocator);
        env.allocator.destroy(result);
        count += 1;
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = count };
    return result;
}

pub fn builtin_args(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (args) - command-line arguments after the script path, as strings
    _ = args;
    var list: std.ArrayList(*Expr) = .empty;
    errdefer {
        for (list.items) |item| {
            item.deinit(env.allocator);
            env.allocator.destroy(item);
        }
        list.deinit(env.allocator);
    }
    const head = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    head.* = .{ .symbol = "list" };
    list.append(env.allocator, head) catch return BuiltinError.OutOfMemory;
    for (env.script_args) |arg| {
        list.append(env.allocator, try makeString(env.allocator, arg)) catch return BuiltinError.OutOfMemory;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_exit(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (exit) or (exit code) - terminates the process
    _ = env;
    if (comptime @import("builtin").os.tag == .freestanding) {
        // No process to exit in the browser playground
        return BuiltinError.EvaluationError;
    }
    var code: u8 = 0;
    if (args.items.len >= 1 and args.items[0].* == .number) {
        const n = args.items[0].number;
        if (n >= 0 and n <= 255 and n == @floor(n)) code = @intFromFloat(n);
    }
    std.process.exit(code);
}

var prng: ?std.Random.DefaultPrng = null;

pub fn builtin_random(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (random) -> float in [0,1); (random n) -> integer in [0,n)
    if (prng == null) {
        // Seed from ASLR + a per-process monotonic counter (use
        // (random-seed n) for reproducibility)
        const seed: u64 = @intFromPtr(&prng) ^ (@intFromPtr(env) << 16);
        prng = std.Random.DefaultPrng.init(seed);
    }
    const rand = prng.?.random();
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    if (args.items.len == 1 and args.items[0].* == .number and args.items[0].number >= 1) {
        const n: u64 = @intFromFloat(@floor(args.items[0].number));
        result.* = .{ .number = @floatFromInt(rand.uintLessThan(u64, n)) };
    } else {
        result.* = .{ .number = rand.float(f64) };
    }
    return result;
}

pub fn builtin_random_seed(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (random-seed n) - deterministic PRNG seeding; returns n
    if (args.items.len != 1 or args.items[0].* != .number) return BuiltinError.InvalidArgument;
    prng = std.Random.DefaultPrng.init(@intFromFloat(@abs(args.items[0].number)));
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = args.items[0].number };
    return result;
}

pub fn builtin_sort(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (sort lst) - ascending sort of numbers/rationals/strings
    if (args.items.len != 1 or args.items[0].* != .list) return BuiltinError.InvalidArgument;
    const items = args.items[0].list.items;
    const start: usize = if (items.len > 0 and items[0].* == .symbol and
        (std.mem.eql(u8, items[0].symbol, "list") or std.mem.eql(u8, items[0].symbol, "vector"))) 1 else 0;

    var copies = env.allocator.alloc(*Expr, items.len - start) catch return BuiltinError.OutOfMemory;
    defer env.allocator.free(copies);
    for (items[start..], 0..) |item, i| {
        copies[i] = symbolic.copyExpr(item, env.allocator) catch return BuiltinError.OutOfMemory;
    }

    const lessThan = struct {
        fn f(_: void, a: *Expr, b: *Expr) bool {
            if (numericF64(a)) |x| {
                if (numericF64(b)) |y| return x < y;
                return true;
            }
            if (a.* == .string and b.* == .string) {
                return std.mem.order(u8, a.string, b.string) == .lt;
            }
            return a.* == .number or a.* == .list and b.* == .string;
        }
    }.f;
    std.mem.sort(*Expr, copies, {}, lessThan);

    var list: std.ArrayList(*Expr) = .empty;
    const head = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    head.* = .{ .symbol = if (start == 1) items[0].symbol else "list" };
    list.append(env.allocator, head) catch return BuiltinError.OutOfMemory;
    for (copies) |c| {
        list.append(env.allocator, c) catch return BuiltinError.OutOfMemory;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_assoc(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (assoc key alist) - first (key value) pair whose key matches, else 0
    if (args.items.len != 2 or args.items[1].* != .list) return BuiltinError.InvalidArgument;
    const key = args.items[0];
    const items = args.items[1].list.items;
    const start: usize = if (items.len > 0 and items[0].* == .symbol and
        std.mem.eql(u8, items[0].symbol, "list")) 1 else 0;
    for (items[start..]) |pair| {
        if (pair.* != .list or pair.list.items.len < 2) continue;
        var pstart: usize = 0;
        if (pair.list.items[0].* == .symbol and std.mem.eql(u8, pair.list.items[0].symbol, "list")) pstart = 1;
        if (pair.list.items.len <= pstart) continue;
        if (symbolic.exprEqual(key, pair.list.items[pstart])) {
            return symbolic.copyExpr(pair, env.allocator) catch return BuiltinError.OutOfMemory;
        }
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = 0 };
    return result;
}

pub fn builtin_is_number(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (number? x) - true for numbers and exact rationals
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    return makeBool(env.allocator, numericF64(args.items[0]) != null);
}

pub fn builtin_is_integer(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (integer? x) - true for integer-valued numbers
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    const arg = args.items[0];
    return makeBool(env.allocator, arg.* == .big or (arg.* == .number and arg.number == @floor(arg.number)));
}

pub fn builtin_is_rational(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (rational? x) - true for exact rationals and integers (incl. bigs)
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    return makeBool(env.allocator, args.items[0].* == .big or asRational(args.items[0]) != null);
}

pub fn builtin_is_symbol(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    const arg = args.items[0];
    return makeBool(env.allocator, arg.* == .symbol or arg.* == .owned_symbol);
}

pub fn builtin_is_string(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    return makeBool(env.allocator, args.items[0].* == .string);
}

pub fn builtin_is_list(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    return makeBool(env.allocator, args.items[0].* == .list);
}

pub fn builtin_is_lambda(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    return makeBool(env.allocator, args.items[0].* == .lambda);
}

pub fn builtin_is_null(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (null? x) - true for the empty list and empty (list)
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    const arg = args.items[0];
    if (arg.* != .list) return makeBool(env.allocator, false);
    const items = arg.list.items;
    if (items.len == 0) return makeBool(env.allocator, true);
    // A bare (list) with no elements is also empty
    if (items.len == 1 and items[0].* == .symbol and std.mem.eql(u8, items[0].symbol, "list")) {
        return makeBool(env.allocator, true);
    }
    return makeBool(env.allocator, false);
}

pub fn builtin_is_complex(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    return makeBool(env.allocator, asComplex(args.items[0]) != null and args.items[0].* == .list);
}

pub fn builtin_apply(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (apply f arg-list) - calls f with the elements of arg-list
    if (args.items.len != 2) return BuiltinError.InvalidArgument;
    if (args.items[1].* != .list) return BuiltinError.InvalidArgument;

    // Build a call expression: (f e1 e2 ...) with elements quoted so
    // already-evaluated values don't get re-evaluated
    var call: std.ArrayList(*Expr) = .empty;
    var call_expr: ?*Expr = null;
    defer if (call_expr) |c| {
        c.deinit(env.allocator);
        env.allocator.destroy(c);
    } else {
        for (call.items) |item| {
            item.deinit(env.allocator);
            env.allocator.destroy(item);
        }
        call.deinit(env.allocator);
    };

    call.append(env.allocator, symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;

    const items = args.items[1].list.items;
    // Skip a leading "list" tag
    const start: usize = if (items.len > 0 and items[0].* == .symbol and
        std.mem.eql(u8, items[0].symbol, "list")) 1 else 0;
    for (items[start..]) |item| {
        var quoted: std.ArrayList(*Expr) = .empty;
        const q = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        q.* = .{ .symbol = "quote" };
        quoted.append(env.allocator, q) catch return BuiltinError.OutOfMemory;
        quoted.append(env.allocator, symbolic.copyExpr(item, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
        const qe = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        qe.* = .{ .list = quoted };
        call.append(env.allocator, qe) catch return BuiltinError.OutOfMemory;
    }

    const ce = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    ce.* = .{ .list = call };
    call_expr = ce;

    return eval(ce, env) catch |err| switch (err) {
        error.OutOfMemory => BuiltinError.OutOfMemory,
        error.InvalidArgument => BuiltinError.InvalidArgument,
        error.Undefined => BuiltinError.Undefined,
        else => BuiltinError.EvaluationError,
    };
}

// ============================================================================
// Error messages: (error ...) and failed (assert ...) record their message
// in a threadlocal buffer instead of printing immediately, so (try ...)
// can recover silently and inspect it via (error-message). The CLI/REPL
// print the recorded message only when the error reaches the top level.
// ============================================================================

threadlocal var error_msg_buf: [512]u8 = undefined;
threadlocal var error_msg_len: usize = 0;

pub fn setErrorMessage(msg: []const u8) void {
    const n = @min(msg.len, error_msg_buf.len);
    @memcpy(error_msg_buf[0..n], msg[0..n]);
    error_msg_len = n;
}

/// The most recent error message (empty when none). Does not clear:
/// try-fallbacks read it via (error-message); the CLI clears after
/// reporting via takeErrorMessage.
pub fn peekErrorMessage() []const u8 {
    return error_msg_buf[0..error_msg_len];
}

pub fn takeErrorMessage() []const u8 {
    const n = error_msg_len;
    error_msg_len = 0;
    return error_msg_buf[0..n];
}

pub fn clearErrorMessage() void {
    error_msg_len = 0;
}

pub fn builtin_error(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (error msg...) - raises a user error carrying a message; printed
    // only if nothing catches it, readable in a try via (error-message)
    _ = env;
    var fbs_buf: [512]u8 = undefined;
    var stream = std.Io.Writer.fixed(&fbs_buf);
    for (args.items, 0..) |arg, i| {
        if (i > 0) stream.writeAll(" ") catch break;
        switch (arg.*) {
            .string => |s| stream.writeAll(s) catch break,
            else => stepWriteExpr(arg, &stream) catch break,
        }
    }
    setErrorMessage(stream.buffered());
    return BuiltinError.EvaluationError;
}

pub fn builtin_error_message(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (error-message) - the message of the most recent error (for use in
    // a try fallback); "" when there hasn't been one
    if (args.items.len != 0) return BuiltinError.InvalidArgument;
    const owned = env.allocator.dupe(u8, peekErrorMessage()) catch return BuiltinError.OutOfMemory;
    return makeStringExpr(env.allocator, owned);
}

pub fn builtin_assert(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (assert cond) or (assert cond "message") - errors when cond is false
    if (args.items.len < 1 or args.items.len > 2) return BuiltinError.InvalidArgument;
    const truthy = switch (args.items[0].*) {
        .number => |n| n != 0,
        .string => |s| s.len > 0,
        .list => |lst| lst.items.len > 0,
        else => true,
    };
    if (!truthy) {
        var fbs_buf: [512]u8 = undefined;
        var stream = std.Io.Writer.fixed(&fbs_buf);
        stream.writeAll("assertion failed") catch {};
        if (args.items.len == 2 and args.items[1].* == .string) {
            stream.writeAll(": ") catch {};
            stream.writeAll(args.items[1].string) catch {};
        }
        setErrorMessage(stream.buffered());
        return BuiltinError.EvaluationError;
    }
    return makeBool(env.allocator, true);
}

pub fn builtin_print(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (print a b ...) - writes arguments separated by spaces, then a newline.
    // Strings print raw (no quotes). Returns the last argument (or 0).
    if (env.out) |out| {
        for (args.items, 0..) |arg, i| {
            if (i > 0) out.writeAll(" ") catch return BuiltinError.EvaluationError;
            switch (arg.*) {
                .string => |s| out.writeAll(s) catch return BuiltinError.EvaluationError,
                else => stepWriteExpr(arg, out) catch return BuiltinError.EvaluationError,
            }
        }
        out.writeAll("\n") catch return BuiltinError.EvaluationError;
        out.flush() catch return BuiltinError.EvaluationError;
    }
    if (args.items.len > 0) {
        return symbolic.copyExpr(args.items[args.items.len - 1], env.allocator) catch return BuiltinError.OutOfMemory;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = 0 };
    return result;
}

pub fn builtin_read(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (read) - reads one line from input and parses it as an expression.
    // Returns the symbol eof at end of input.
    _ = args;
    const in = env.in orelse return makeSymbolExpr(env.allocator, "eof");

    const line = (in.takeDelimiter('\n') catch return BuiltinError.EvaluationError) orelse
        return makeSymbolExpr(env.allocator, "eof");
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len == 0) return makeSymbolExpr(env.allocator, "eof");

    // The line buffer is transient: dupe into environment-owned storage so
    // parsed symbols stay valid for the session (same policy as REPL input)
    const stable = env.allocator.dupe(u8, trimmed) catch return BuiltinError.OutOfMemory;
    env.keepBuffer(stable) catch {
        env.allocator.free(stable);
        return BuiltinError.OutOfMemory;
    };
    var tokenizer = @import("tokenizer.zig").Tokenizer.init(stable);
    var tokens: std.ArrayList([]const u8) = .empty;
    defer tokens.deinit(env.allocator);
    while (tokenizer.next()) |tok| {
        tokens.append(env.allocator, tok) catch return BuiltinError.OutOfMemory;
    }
    if (tokens.items.len == 0) return makeSymbolExpr(env.allocator, "eof");

    var parser = @import("parser.zig").Parser.init(env.allocator, tokens);
    const expr = parser.parseExpr() catch return BuiltinError.InvalidArgument;
    defer {
        expr.deinit(env.allocator);
        env.allocator.destroy(expr);
    }
    return symbolic.copyExpr(expr, env.allocator) catch return BuiltinError.OutOfMemory;
}

fn makeSymbolExpr(allocator: std.mem.Allocator, name: []const u8) BuiltinError!*Expr {
    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .symbol = name };
    return result;
}

/// Creates an owned string expression, taking ownership of `owned`.
fn makeStringExpr(allocator: std.mem.Allocator, owned: []u8) BuiltinError!*Expr {
    const result = allocator.create(Expr) catch {
        allocator.free(owned);
        return BuiltinError.OutOfMemory;
    };
    result.* = .{ .string = owned };
    return result;
}

// ============================================================================
// Dictionaries: Expr.dict wraps an insertion-ordered string-keyed map.
// Immutable semantics: dict-set/dict-remove return NEW dicts. Symbol and
// integer keys are stringified on the way in, so (dict-get d 'name) and
// (dict-get d "name") hit the same slot.
// ============================================================================

/// Renders a key expression as an owned string (strings, symbols, and
/// integer-valued numbers only).
fn dictKeyString(key: *const Expr, allocator: std.mem.Allocator) BuiltinError![]u8 {
    switch (key.*) {
        .string => |str| return allocator.dupe(u8, str) catch return BuiltinError.OutOfMemory,
        .symbol, .owned_symbol => |sym| return allocator.dupe(u8, sym) catch return BuiltinError.OutOfMemory,
        .number => |n| {
            if (n != @floor(n) or @abs(n) > 9.0e15) return BuiltinError.InvalidArgument;
            var buf: [32]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d}", .{@as(i64, @intFromFloat(n))}) catch
                return BuiltinError.InvalidArgument;
            return allocator.dupe(u8, text) catch return BuiltinError.OutOfMemory;
        },
        else => return BuiltinError.InvalidArgument,
    }
}

pub fn builtin_dict(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (dict k1 v1 k2 v2 ...) - builds a dictionary; later keys win
    if (args.items.len % 2 != 0) return BuiltinError.InvalidArgument;

    var d: Expr.Dict = .empty;
    errdefer d.deinitAll(env.allocator);

    var i: usize = 0;
    while (i < args.items.len) : (i += 2) {
        const key = try dictKeyString(args.items[i], env.allocator);
        errdefer env.allocator.free(key);
        const val = symbolic.copyExpr(args.items[i + 1], env.allocator) catch return BuiltinError.OutOfMemory;
        const gop = d.map.getOrPut(env.allocator, key) catch {
            val.deinit(env.allocator);
            env.allocator.destroy(val);
            return BuiltinError.OutOfMemory;
        };
        if (gop.found_existing) {
            env.allocator.free(key);
            gop.value_ptr.*.deinit(env.allocator);
            env.allocator.destroy(gop.value_ptr.*);
        }
        gop.value_ptr.* = val;
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .dict = d };
    return result;
}

pub fn builtin_dict_get(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (dict-get d key) or (dict-get d key default) - lookup; missing keys
    // return the default (or 0)
    if (args.items.len != 2 and args.items.len != 3) return BuiltinError.InvalidArgument;
    if (args.items[0].* != .dict) return BuiltinError.InvalidArgument;
    const key = try dictKeyString(args.items[1], env.allocator);
    defer env.allocator.free(key);

    if (args.items[0].dict.map.get(key)) |val| {
        return symbolic.copyExpr(val, env.allocator) catch return BuiltinError.OutOfMemory;
    }
    if (args.items.len == 3) {
        return symbolic.copyExpr(args.items[2], env.allocator) catch return BuiltinError.OutOfMemory;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = 0 };
    return result;
}

pub fn builtin_dict_has(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (dict-has? d key)
    if (args.items.len != 2 or args.items[0].* != .dict) return BuiltinError.InvalidArgument;
    const key = try dictKeyString(args.items[1], env.allocator);
    defer env.allocator.free(key);
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = if (args.items[0].dict.map.contains(key)) 1 else 0 };
    return result;
}

pub fn builtin_dict_set(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (dict-set d key value) - a NEW dict with the binding added/replaced
    if (args.items.len != 3 or args.items[0].* != .dict) return BuiltinError.InvalidArgument;

    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    errdefer {
        copy.deinit(env.allocator);
        env.allocator.destroy(copy);
    }
    const key = try dictKeyString(args.items[1], env.allocator);
    errdefer env.allocator.free(key);
    const val = symbolic.copyExpr(args.items[2], env.allocator) catch return BuiltinError.OutOfMemory;

    const gop = copy.dict.map.getOrPut(env.allocator, key) catch {
        val.deinit(env.allocator);
        env.allocator.destroy(val);
        return BuiltinError.OutOfMemory;
    };
    if (gop.found_existing) {
        env.allocator.free(key);
        gop.value_ptr.*.deinit(env.allocator);
        env.allocator.destroy(gop.value_ptr.*);
    }
    gop.value_ptr.* = val;
    return copy;
}

pub fn builtin_dict_remove(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (dict-remove d key) - a NEW dict without the key
    if (args.items.len != 2 or args.items[0].* != .dict) return BuiltinError.InvalidArgument;
    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    const key = dictKeyString(args.items[1], env.allocator) catch |err| {
        copy.deinit(env.allocator);
        env.allocator.destroy(copy);
        return err;
    };
    defer env.allocator.free(key);
    if (copy.dict.map.fetchOrderedRemove(key)) |kv| {
        env.allocator.free(kv.key);
        kv.value.deinit(env.allocator);
        env.allocator.destroy(kv.value);
    }
    return copy;
}

pub fn builtin_dict_keys(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (dict-keys d) - the keys as a list of strings, in insertion order
    if (args.items.len != 1 or args.items[0].* != .dict) return BuiltinError.InvalidArgument;
    var list: std.ArrayList(*Expr) = .empty;
    errdefer {
        for (list.items) |item| {
            item.deinit(env.allocator);
            env.allocator.destroy(item);
        }
        list.deinit(env.allocator);
    }
    const head = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    head.* = .{ .symbol = "list" };
    list.append(env.allocator, head) catch return BuiltinError.OutOfMemory;
    var it = args.items[0].dict.map.iterator();
    while (it.next()) |entry| {
        const owned = env.allocator.dupe(u8, entry.key_ptr.*) catch return BuiltinError.OutOfMemory;
        const key_expr = env.allocator.create(Expr) catch {
            env.allocator.free(owned);
            return BuiltinError.OutOfMemory;
        };
        key_expr.* = .{ .string = owned };
        list.append(env.allocator, key_expr) catch return BuiltinError.OutOfMemory;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_dict_values(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (dict-values d) - the values as a list, in insertion order
    if (args.items.len != 1 or args.items[0].* != .dict) return BuiltinError.InvalidArgument;
    var list: std.ArrayList(*Expr) = .empty;
    errdefer {
        for (list.items) |item| {
            item.deinit(env.allocator);
            env.allocator.destroy(item);
        }
        list.deinit(env.allocator);
    }
    const head = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    head.* = .{ .symbol = "list" };
    list.append(env.allocator, head) catch return BuiltinError.OutOfMemory;
    var it = args.items[0].dict.map.iterator();
    while (it.next()) |entry| {
        const copy = symbolic.copyExpr(entry.value_ptr.*, env.allocator) catch return BuiltinError.OutOfMemory;
        list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_dict_size(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (dict-size d)
    if (args.items.len != 1 or args.items[0].* != .dict) return BuiltinError.InvalidArgument;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = @floatFromInt(args.items[0].dict.map.count()) };
    return result;
}

pub fn builtin_dict_merge(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (dict-merge a b) - a NEW dict; b's entries win on conflicts
    if (args.items.len != 2 or args.items[0].* != .dict or args.items[1].* != .dict) {
        return BuiltinError.InvalidArgument;
    }
    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    errdefer {
        copy.deinit(env.allocator);
        env.allocator.destroy(copy);
    }
    var it = args.items[1].dict.map.iterator();
    while (it.next()) |entry| {
        const key = env.allocator.dupe(u8, entry.key_ptr.*) catch return BuiltinError.OutOfMemory;
        errdefer env.allocator.free(key);
        const val = symbolic.copyExpr(entry.value_ptr.*, env.allocator) catch return BuiltinError.OutOfMemory;
        const gop = copy.dict.map.getOrPut(env.allocator, key) catch {
            val.deinit(env.allocator);
            env.allocator.destroy(val);
            return BuiltinError.OutOfMemory;
        };
        if (gop.found_existing) {
            env.allocator.free(key);
            gop.value_ptr.*.deinit(env.allocator);
            env.allocator.destroy(gop.value_ptr.*);
        }
        gop.value_ptr.* = val;
    }
    return copy;
}

pub fn builtin_is_dict(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (dict? x)
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    return makeBool(env.allocator, args.items[0].* == .dict);
}

pub fn builtin_read_line(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (read-line) - reads one raw line from input as a string (without
    // the newline), so programs can parse free-form text themselves.
    // Returns the symbol eof at end of input. Unlike (read), the whole
    // line survives: "go north" is one string, not a lost word.
    if (args.items.len != 0) return BuiltinError.InvalidArgument;
    const in = env.in orelse return makeSymbolExpr(env.allocator, "eof");

    const line = (in.takeDelimiter('\n') catch return BuiltinError.EvaluationError) orelse
        return makeSymbolExpr(env.allocator, "eof");
    const trimmed = std.mem.trim(u8, line, " \t\r");
    const owned = env.allocator.dupe(u8, trimmed) catch return BuiltinError.OutOfMemory;
    return makeStringExpr(env.allocator, owned);
}

pub fn builtin_string_to_symbol(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (string->symbol s) - interns a string as a symbol: the bridge from
    // parsed text (split, read-line) into symbol-keyed data structures
    if (args.items.len != 1 or args.items[0].* != .string) return BuiltinError.InvalidArgument;
    const owned = env.allocator.dupe(u8, args.items[0].string) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch {
        env.allocator.free(owned);
        return BuiltinError.OutOfMemory;
    };
    result.* = .{ .owned_symbol = owned };
    return result;
}

pub fn builtin_symbol_to_string(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (symbol->string sym)
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    const name = switch (args.items[0].*) {
        .symbol, .owned_symbol => |sym| sym,
        else => return BuiltinError.InvalidArgument,
    };
    const owned = env.allocator.dupe(u8, name) catch return BuiltinError.OutOfMemory;
    return makeStringExpr(env.allocator, owned);
}

pub fn builtin_index_of(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (index-of s sub) - byte index of the first occurrence, or -1
    if (args.items.len != 2 or args.items[0].* != .string or args.items[1].* != .string) {
        return BuiltinError.InvalidArgument;
    }
    const idx = std.mem.indexOf(u8, args.items[0].string, args.items[1].string);
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = if (idx) |i| @floatFromInt(i) else -1 };
    return result;
}

pub fn builtin_contains(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (contains? s sub) - 1 when sub occurs in s
    if (args.items.len != 2 or args.items[0].* != .string or args.items[1].* != .string) {
        return BuiltinError.InvalidArgument;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = if (std.mem.indexOf(u8, args.items[0].string, args.items[1].string) != null) 1 else 0 };
    return result;
}

pub fn builtin_replace(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (replace s old new) - replaces every occurrence of old with new
    if (args.items.len != 3 or args.items[0].* != .string or
        args.items[1].* != .string or args.items[2].* != .string)
    {
        return BuiltinError.InvalidArgument;
    }
    if (args.items[1].string.len == 0) return BuiltinError.InvalidArgument;
    const owned = std.mem.replaceOwned(u8, env.allocator, args.items[0].string, args.items[1].string, args.items[2].string) catch return BuiltinError.OutOfMemory;
    return makeStringExpr(env.allocator, owned);
}

pub fn builtin_upcase(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (upcase s) - ASCII uppercase
    if (args.items.len != 1 or args.items[0].* != .string) return BuiltinError.InvalidArgument;
    const owned = env.allocator.dupe(u8, args.items[0].string) catch return BuiltinError.OutOfMemory;
    for (owned) |*c| c.* = std.ascii.toUpper(c.*);
    return makeStringExpr(env.allocator, owned);
}

pub fn builtin_downcase(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (downcase s) - ASCII lowercase
    if (args.items.len != 1 or args.items[0].* != .string) return BuiltinError.InvalidArgument;
    const owned = env.allocator.dupe(u8, args.items[0].string) catch return BuiltinError.OutOfMemory;
    for (owned) |*c| c.* = std.ascii.toLower(c.*);
    return makeStringExpr(env.allocator, owned);
}

pub fn builtin_trim(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (trim s) - strips leading/trailing whitespace
    if (args.items.len != 1 or args.items[0].* != .string) return BuiltinError.InvalidArgument;
    const trimmed = std.mem.trim(u8, args.items[0].string, " \t\r\n");
    const owned = env.allocator.dupe(u8, trimmed) catch return BuiltinError.OutOfMemory;
    return makeStringExpr(env.allocator, owned);
}

pub fn builtin_char_to_code(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (char->code "a") - the byte value of a 1-character string
    if (args.items.len != 1 or args.items[0].* != .string or args.items[0].string.len != 1) {
        return BuiltinError.InvalidArgument;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = @floatFromInt(args.items[0].string[0]) };
    return result;
}

pub fn builtin_code_to_char(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (code->char 97) - a 1-character string from a byte value
    if (args.items.len != 1 or args.items[0].* != .number) return BuiltinError.InvalidArgument;
    const n = args.items[0].number;
    if (n < 0 or n > 255 or n != @floor(n)) return BuiltinError.InvalidArgument;
    const owned = env.allocator.alloc(u8, 1) catch return BuiltinError.OutOfMemory;
    owned[0] = @intFromFloat(n);
    return makeStringExpr(env.allocator, owned);
}

pub fn builtin_read_file(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (read-file path) - the whole file as a string (10 MB cap)
    if (comptime @import("builtin").os.tag == .freestanding) {
        return BuiltinError.EvaluationError; // no filesystem in the playground
    }
    if (args.items.len != 1 or args.items[0].* != .string) return BuiltinError.InvalidArgument;
    const io = env.io orelse return BuiltinError.EvaluationError;
    const data = std.Io.Dir.cwd().readFileAlloc(io, args.items[0].string, env.allocator, .limited(1024 * 1024 * 10)) catch
        return BuiltinError.EvaluationError;
    return makeStringExpr(env.allocator, data);
}

pub fn builtin_write_file(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (write-file path string) - writes (replaces) a file; returns 1
    if (comptime @import("builtin").os.tag == .freestanding) {
        return BuiltinError.EvaluationError;
    }
    if (args.items.len != 2 or args.items[0].* != .string or args.items[1].* != .string) {
        return BuiltinError.InvalidArgument;
    }
    const io = env.io orelse return BuiltinError.EvaluationError;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args.items[0].string, .data = args.items[1].string }) catch
        return BuiltinError.EvaluationError;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = 1 };
    return result;
}

pub fn builtin_concat(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (concat s1 s2 ...) - concatenates strings; non-strings are rendered
    var buf: std.Io.Writer.Allocating = .init(env.allocator);
    errdefer buf.deinit();
    for (args.items) |arg| {
        switch (arg.*) {
            .string => |s| buf.writer.writeAll(s) catch return BuiltinError.OutOfMemory,
            else => stepWriteExpr(arg, &buf.writer) catch return BuiltinError.OutOfMemory,
        }
    }
    const text = buf.toOwnedSlice() catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch {
        env.allocator.free(text);
        return BuiltinError.OutOfMemory;
    };
    result.* = .{ .string = text };
    return result;
}

pub fn builtin_substring(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (substring s start end) - characters [start, end) of s
    if (args.items.len != 3) return BuiltinError.InvalidArgument;
    if (args.items[0].* != .string) return BuiltinError.InvalidArgument;
    if (args.items[1].* != .number or args.items[2].* != .number) return BuiltinError.InvalidArgument;

    const s = args.items[0].string;
    const start = floatToIndex(args.items[1].number, s.len + 1) orelse return BuiltinError.InvalidArgument;
    const end = floatToIndex(args.items[2].number, s.len + 1) orelse return BuiltinError.InvalidArgument;
    if (start > end) return BuiltinError.InvalidArgument;
    return makeString(env.allocator, s[start..end]);
}

pub fn builtin_string_to_number(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (string->number s) - parses a number (or p/q rational) from a string
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    if (args.items[0].* != .string) return BuiltinError.InvalidArgument;
    const s = std.mem.trim(u8, args.items[0].string, " \t\r\n");

    // Rational literal p/q
    if (std.mem.indexOfScalar(u8, s, '/')) |slash| {
        if (slash > 0 and slash + 1 < s.len) {
            const p = std.fmt.parseInt(i64, s[0..slash], 10) catch return BuiltinError.InvalidArgument;
            const q = std.fmt.parseInt(i64, s[slash + 1 ..], 10) catch return BuiltinError.InvalidArgument;
            return makeRationalOrInt(env.allocator, p, q);
        }
    }
    const n = std.fmt.parseFloat(f64, s) catch return BuiltinError.InvalidArgument;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = n };
    return result;
}

pub fn builtin_number_to_string(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (number->string x) - renders any expression to its printed form
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    var buf: std.Io.Writer.Allocating = .init(env.allocator);
    errdefer buf.deinit();
    stepWriteExpr(args.items[0], &buf.writer) catch return BuiltinError.OutOfMemory;
    const text = buf.toOwnedSlice() catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch {
        env.allocator.free(text);
        return BuiltinError.OutOfMemory;
    };
    result.* = .{ .string = text };
    return result;
}

pub fn builtin_split(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (split s sep) - splits a string on a separator, returning a list
    if (args.items.len != 2) return BuiltinError.InvalidArgument;
    if (args.items[0].* != .string or args.items[1].* != .string) return BuiltinError.InvalidArgument;
    const s = args.items[0].string;
    const sep = args.items[1].string;
    if (sep.len == 0) return BuiltinError.InvalidArgument;

    var list: std.ArrayList(*Expr) = .empty;
    errdefer {
        for (list.items) |item| {
            item.deinit(env.allocator);
            env.allocator.destroy(item);
        }
        list.deinit(env.allocator);
    }
    const head = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    head.* = .{ .symbol = "list" };
    list.append(env.allocator, head) catch return BuiltinError.OutOfMemory;

    var it = std.mem.splitSequence(u8, s, sep);
    while (it.next()) |part| {
        list.append(env.allocator, try makeString(env.allocator, part)) catch return BuiltinError.OutOfMemory;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

// ============================================================================
// Units and physical quantities: (qty value m kg s A K mol cd)
// A quantity is a value plus exponents over the 7 SI base dimensions.
// ============================================================================

const DIMS = 7;
const QtyVal = struct { value: f64, dims: [DIMS]f64 };

const dim_names = [DIMS][]const u8{ "m", "kg", "s", "A", "K", "mol", "cd" };

/// Known units: name -> (scale factor to SI, dimension exponents)
const UnitDef = struct { name: []const u8, scale: f64, dims: [DIMS]f64 };
const unit_table = [_]UnitDef{
    .{ .name = "m", .scale = 1, .dims = .{ 1, 0, 0, 0, 0, 0, 0 } },
    .{ .name = "km", .scale = 1000, .dims = .{ 1, 0, 0, 0, 0, 0, 0 } },
    .{ .name = "cm", .scale = 0.01, .dims = .{ 1, 0, 0, 0, 0, 0, 0 } },
    .{ .name = "mm", .scale = 0.001, .dims = .{ 1, 0, 0, 0, 0, 0, 0 } },
    .{ .name = "kg", .scale = 1, .dims = .{ 0, 1, 0, 0, 0, 0, 0 } },
    .{ .name = "g", .scale = 0.001, .dims = .{ 0, 1, 0, 0, 0, 0, 0 } },
    .{ .name = "s", .scale = 1, .dims = .{ 0, 0, 1, 0, 0, 0, 0 } },
    .{ .name = "min", .scale = 60, .dims = .{ 0, 0, 1, 0, 0, 0, 0 } },
    .{ .name = "h", .scale = 3600, .dims = .{ 0, 0, 1, 0, 0, 0, 0 } },
    .{ .name = "A", .scale = 1, .dims = .{ 0, 0, 0, 1, 0, 0, 0 } },
    .{ .name = "K", .scale = 1, .dims = .{ 0, 0, 0, 0, 1, 0, 0 } },
    .{ .name = "mol", .scale = 1, .dims = .{ 0, 0, 0, 0, 0, 1, 0 } },
    .{ .name = "cd", .scale = 1, .dims = .{ 0, 0, 0, 0, 0, 0, 1 } },
    .{ .name = "Hz", .scale = 1, .dims = .{ 0, 0, -1, 0, 0, 0, 0 } },
    .{ .name = "N", .scale = 1, .dims = .{ 1, 1, -2, 0, 0, 0, 0 } },
    .{ .name = "Pa", .scale = 1, .dims = .{ -1, 1, -2, 0, 0, 0, 0 } },
    .{ .name = "J", .scale = 1, .dims = .{ 2, 1, -2, 0, 0, 0, 0 } },
    .{ .name = "W", .scale = 1, .dims = .{ 2, 1, -3, 0, 0, 0, 0 } },
    .{ .name = "C", .scale = 1, .dims = .{ 0, 0, 1, 1, 0, 0, 0 } },
    .{ .name = "V", .scale = 1, .dims = .{ 2, 1, -3, -1, 0, 0, 0 } },
};

/// Interprets an expression as a physical quantity.
pub fn asQty(e: *const Expr) ?QtyVal {
    if (e.* != .list) return null;
    const items = e.list.items;
    if (items.len != DIMS + 2) return null;
    if (items[0].* != .symbol or !std.mem.eql(u8, items[0].symbol, "qty")) return null;
    var q = QtyVal{ .value = 0, .dims = undefined };
    q.value = numericF64(items[1]) orelse return null;
    for (0..DIMS) |i| {
        q.dims[i] = numericF64(items[i + 2]) orelse return null;
    }
    return q;
}

/// Creates a quantity expression (or a plain number when dimensionless).
fn makeQty(allocator: std.mem.Allocator, q: QtyVal) BuiltinError!*Expr {
    var dimless = true;
    for (q.dims) |d| {
        if (d != 0) dimless = false;
    }
    if (dimless) {
        const r = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        r.* = .{ .number = q.value };
        return r;
    }
    var list: std.ArrayList(*Expr) = .empty;
    const head = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    head.* = .{ .symbol = "qty" };
    list.append(allocator, head) catch return BuiltinError.OutOfMemory;
    const v = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    v.* = .{ .number = q.value };
    list.append(allocator, v) catch return BuiltinError.OutOfMemory;
    for (q.dims) |d| {
        const de = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        de.* = .{ .number = d };
        list.append(allocator, de) catch return BuiltinError.OutOfMemory;
    }
    const r = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    r.* = .{ .list = list };
    return r;
}

pub fn builtin_unit(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (unit m) - one SI (or derived) unit as a quantity
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    const name = switch (args.items[0].*) {
        .symbol => |s| s,
        .owned_symbol => |s| s,
        .string => |s| s,
        else => return BuiltinError.InvalidArgument,
    };
    for (unit_table) |u| {
        if (std.mem.eql(u8, u.name, name)) {
            return makeQty(env.allocator, .{ .value = u.scale, .dims = u.dims });
        }
    }
    return BuiltinError.InvalidArgument;
}

/// True when both quantities have identical dimensions.
fn sameDims(a: QtyVal, b: QtyVal) bool {
    for (a.dims, b.dims) |x, y| {
        if (x != y) return false;
    }
    return true;
}

/// Quantity arithmetic dispatcher used by + - * / ^. Returns null when no
/// argument is a quantity (so normal numeric paths apply).
fn qtyArithmetic(op: u8, args: std.ArrayList(*Expr), env: *Env) BuiltinError!?*Expr {
    var any_qty = false;
    for (args.items) |arg| {
        // Check the cheap tag first: quantities are always lists, so plain
        // numeric arithmetic skips asQty entirely (this runs on every + - * /)
        if (arg.* == .list and asQty(arg) != null) {
            any_qty = true;
            break;
        }
    }
    if (!any_qty) return null;

    // Coerce every argument to a quantity (numbers are dimensionless)
    var qs: [16]QtyVal = undefined;
    if (args.items.len > qs.len) return BuiltinError.InvalidArgument;
    for (args.items, 0..) |arg, i| {
        if (asQty(arg)) |q| {
            qs[i] = q;
        } else if (numericF64(arg)) |v| {
            qs[i] = .{ .value = v, .dims = .{ 0, 0, 0, 0, 0, 0, 0 } };
        } else {
            return BuiltinError.InvalidArgument;
        }
    }
    const n = args.items.len;

    switch (op) {
        '+', '-' => {
            if (n < 2) return BuiltinError.InvalidArgument;
            var acc = qs[0];
            for (qs[1..n]) |q| {
                // Dimensional check: adding metres to seconds is an error
                if (!sameDims(acc, q)) return BuiltinError.InvalidArgument;
                acc.value = if (op == '+') acc.value + q.value else acc.value - q.value;
            }
            return try makeQty(env.allocator, acc);
        },
        '*' => {
            var acc = QtyVal{ .value = 1, .dims = .{ 0, 0, 0, 0, 0, 0, 0 } };
            for (qs[0..n]) |q| {
                acc.value *= q.value;
                for (0..DIMS) |i| acc.dims[i] += q.dims[i];
            }
            return try makeQty(env.allocator, acc);
        },
        '/' => {
            if (n < 2) return BuiltinError.InvalidArgument;
            var acc = qs[0];
            for (qs[1..n]) |q| {
                if (q.value == 0) return BuiltinError.InvalidArgument;
                acc.value /= q.value;
                for (0..DIMS) |i| acc.dims[i] -= q.dims[i];
            }
            return try makeQty(env.allocator, acc);
        },
        '^' => {
            if (n != 2) return BuiltinError.InvalidArgument;
            var acc = qs[0];
            const e = qs[1];
            for (e.dims) |d| {
                if (d != 0) return BuiltinError.InvalidArgument; // exponent must be dimensionless
            }
            acc.value = std.math.pow(f64, acc.value, e.value);
            for (0..DIMS) |i| acc.dims[i] *= e.value;
            return try makeQty(env.allocator, acc);
        },
        else => return null,
    }
}

pub fn builtin_numer(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (numer x) - numerator of an exact rational (integers are n/1)
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    const r = asRational(args.items[0]) orelse return BuiltinError.InvalidArgument;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = @floatFromInt(r.p) };
    return result;
}

pub fn builtin_denom(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (denom x) - denominator of an exact rational (integers are n/1)
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    const r = asRational(args.items[0]) orelse return BuiltinError.InvalidArgument;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = @floatFromInt(r.q) };
    return result;
}

pub fn builtin_add(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // Physical quantities carry their dimensions through arithmetic
    if (try qtyArithmetic('+', args, env)) |q| return q;
    // If all arguments are numbers, compute the sum
    var all_numbers = true;
    var sum: f64 = 0;
    for (args.items) |arg| {
        if (arg.* == .number) {
            sum += arg.number;
        } else {
            all_numbers = false;
            break;
        }
    }
    if (all_numbers) {
        if (std.math.isNan(sum)) return BuiltinError.Undefined;
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = sum };
        return result;
    }

    // Arbitrary-precision integers: any big operand promotes the whole sum
    if (anyBig(args)) {
        if (try bigFold(args, env.allocator, .add)) |r| return r;
        // Float contagion: big mixed with non-integer numerics
        var fbuf: [16]f64 = undefined;
        if (allNumericF64(args, &fbuf)) |vals| {
            var total: f64 = 0;
            for (vals) |v| total += v;
            const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            result.* = .{ .number = total };
            return result;
        }
    }

    // Exact rational addition (any mix of integers and rationals)
    if (anyRational(args)) {
        var rbuf: [16]RationalVal = undefined;
        if (allRational(args, &rbuf)) |rats| {
            var acc = RationalVal{ .p = 0, .q = 1 };
            var overflow = false;
            for (rats) |r| {
                acc = ratAdd(acc, r) catch {
                    overflow = true;
                    break;
                };
            }
            if (!overflow) return makeRationalOrInt(env.allocator, acc.p, acc.q);
        }
        // Float contagion (or overflow): fall back to f64
        var fbuf: [16]f64 = undefined;
        if (allNumericF64(args, &fbuf)) |vals| {
            var total: f64 = 0;
            for (vals) |v| total += v;
            const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            result.* = .{ .number = total };
            return result;
        }
    }

    // Complex arithmetic: all args are numbers or (complex re im)
    {
        var all_complex = args.items.len > 0;
        var acc = ComplexVal{ .re = 0, .im = 0 };
        for (args.items) |arg| {
            if (asComplex(arg)) |c| {
                acc.re += c.re;
                acc.im += c.im;
            } else {
                all_complex = false;
                break;
            }
        }
        if (all_complex) return makeComplexOrReal(env, acc.re, acc.im);
    }

    // Vector addition: all args vectors of equal length
    if (args.items.len >= 2 and isVectorExpr(args.items[0])) {
        var all_vectors = true;
        for (args.items) |arg| {
            if (!isVectorExpr(arg)) {
                all_vectors = false;
                break;
            }
        }
        if (all_vectors) {
            var acc = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
            for (args.items[1..]) |arg| {
                const next = try vectorElementwise(env, "+", acc, arg);
                acc.deinit(env.allocator);
                env.allocator.destroy(acc);
                acc = next;
            }
            return acc;
        }
    }

    // Matrix addition: all args matrices of equal shape
    if (args.items.len >= 2 and isMatrixExpr(args.items[0])) {
        var all_matrices = true;
        for (args.items) |arg| {
            if (!isMatrixExpr(arg)) {
                all_matrices = false;
                break;
            }
        }
        if (all_matrices) {
            var acc = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
            for (args.items[1..]) |arg| {
                const next = try matrixElementwise(env, "+", acc, arg);
                acc.deinit(env.allocator);
                env.allocator.destroy(acc);
                acc = next;
            }
            return acc;
        }
    }

    // Otherwise, create a symbolic expression (copy args since evaluator owns them)
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "+" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    for (args.items) |arg| {
        const copy = symbolic.copyExpr(arg, env.allocator) catch return BuiltinError.OutOfMemory;
        list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_subtract(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // Physical quantities carry their dimensions through arithmetic
    if (try qtyArithmetic('-', args, env)) |q| return q;
    if (args.items.len == 0) return BuiltinError.InvalidArgument;

    // Unary minus: (- x) negates x
    if (args.items.len == 1) {
        const arg = args.items[0];
        if (arg.* == .number) {
            const expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            expr.* = .{ .number = -arg.number };
            return expr;
        }
        if (arg.* == .list) {
            if (asRational(arg)) |r| {
                return makeRationalOrInt(env.allocator, -r.p, r.q);
            }
        }
        if (arg.* == .big) {
            var m = bigFromExpr(arg, env.allocator) orelse return BuiltinError.OutOfMemory;
            m.negate();
            return makeBigResult(env.allocator, &m);
        }
        if (asComplex(arg)) |c| {
            return makeComplexOrReal(env, -c.re, -c.im);
        }
        if (isVectorExpr(arg) or isMatrixExpr(arg)) {
            const neg_one = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            defer {
                neg_one.deinit(env.allocator);
                env.allocator.destroy(neg_one);
            }
            neg_one.* = .{ .number = -1 };
            return scaleElementwise(env, arg, neg_one);
        }
        // Symbolic: keep as (- x)
        var neg_list: std.ArrayList(*Expr) = .empty;
        const neg_op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        neg_op.* = .{ .symbol = "-" };
        neg_list.append(env.allocator, neg_op) catch return BuiltinError.OutOfMemory;
        const arg_copy = symbolic.copyExpr(arg, env.allocator) catch return BuiltinError.OutOfMemory;
        neg_list.append(env.allocator, arg_copy) catch return BuiltinError.OutOfMemory;
        const expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        expr.* = .{ .list = neg_list };
        return expr;
    }

    // If all arguments are numbers, compute the result
    var all_numbers = true;
    var result_val: f64 = if (args.items[0].* == .number) args.items[0].number else blk: {
        all_numbers = false;
        break :blk 0;
    };
    for (args.items[1..]) |arg| {
        if (arg.* == .number and all_numbers) {
            result_val -= arg.number;
        } else {
            all_numbers = false;
        }
    }
    if (all_numbers) {
        if (std.math.isNan(result_val)) return BuiltinError.Undefined;
        const expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        expr.* = .{ .number = result_val };
        return expr;
    }

    // Arbitrary-precision integer subtraction
    if (anyBig(args)) {
        if (try bigFold(args, env.allocator, .sub)) |r| return r;
        var fbuf: [16]f64 = undefined;
        if (allNumericF64(args, &fbuf)) |vals| {
            var total: f64 = vals[0];
            for (vals[1..]) |v| total -= v;
            const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            result.* = .{ .number = total };
            return result;
        }
    }

    // Exact rational subtraction
    if (anyRational(args)) {
        var rbuf: [16]RationalVal = undefined;
        if (allRational(args, &rbuf)) |rats| {
            var acc = rats[0];
            var overflow = false;
            for (rats[1..]) |r| {
                acc = ratAdd(acc, ratNeg(r)) catch {
                    overflow = true;
                    break;
                };
            }
            if (!overflow) return makeRationalOrInt(env.allocator, acc.p, acc.q);
        }
        var fbuf: [16]f64 = undefined;
        if (allNumericF64(args, &fbuf)) |vals| {
            var total: f64 = vals[0];
            for (vals[1..]) |v| total -= v;
            const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            result.* = .{ .number = total };
            return result;
        }
    }

    // Complex subtraction
    {
        var all_complex = true;
        var acc: ?ComplexVal = null;
        for (args.items) |arg| {
            if (asComplex(arg)) |c| {
                if (acc) |*a| {
                    a.re -= c.re;
                    a.im -= c.im;
                } else {
                    acc = c;
                }
            } else {
                all_complex = false;
                break;
            }
        }
        if (all_complex) {
            const a = acc.?;
            return makeComplexOrReal(env, a.re, a.im);
        }
    }

    // Vector subtraction
    if (args.items.len == 2 and isVectorExpr(args.items[0]) and isVectorExpr(args.items[1])) {
        return vectorElementwise(env, "-", args.items[0], args.items[1]);
    }

    // Matrix subtraction
    if (args.items.len == 2 and isMatrixExpr(args.items[0]) and isMatrixExpr(args.items[1])) {
        return matrixElementwise(env, "-", args.items[0], args.items[1]);
    }

    // Otherwise, create a symbolic expression (copy args since evaluator owns them)
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "-" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    for (args.items) |arg| {
        const copy = symbolic.copyExpr(arg, env.allocator) catch return BuiltinError.OutOfMemory;
        list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    }
    const expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    expr.* = .{ .list = list };
    return expr;
}

pub fn builtin_multiply(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // Physical quantities carry their dimensions through arithmetic
    if (try qtyArithmetic('*', args, env)) |q| return q;
    // If all arguments are numbers, compute the product
    var all_numbers = true;
    var product: f64 = 1;
    for (args.items) |arg| {
        if (arg.* == .number) {
            product *= arg.number;
        } else {
            all_numbers = false;
            break;
        }
    }
    if (all_numbers) {
        if (std.math.isNan(product)) return BuiltinError.Undefined;
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = product };
        return result;
    }

    // Arbitrary-precision integer multiplication
    if (anyBig(args)) {
        if (try bigFold(args, env.allocator, .mul)) |r| return r;
        var fbuf: [16]f64 = undefined;
        if (allNumericF64(args, &fbuf)) |vals| {
            var total: f64 = 1;
            for (vals) |v| total *= v;
            const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            result.* = .{ .number = total };
            return result;
        }
    }

    // Exact rational multiplication
    if (anyRational(args)) {
        var rbuf: [16]RationalVal = undefined;
        if (allRational(args, &rbuf)) |rats| {
            var acc = RationalVal{ .p = 1, .q = 1 };
            var overflow = false;
            for (rats) |r| {
                acc = ratMul(acc, r) catch {
                    overflow = true;
                    break;
                };
            }
            if (!overflow) return makeRationalOrInt(env.allocator, acc.p, acc.q);
        }
        var fbuf: [16]f64 = undefined;
        if (allNumericF64(args, &fbuf)) |vals| {
            var total: f64 = 1;
            for (vals) |v| total *= v;
            const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            result.* = .{ .number = total };
            return result;
        }
    }

    // Complex multiplication: all args numbers or (complex re im)
    {
        var all_complex = args.items.len > 0;
        var acc = ComplexVal{ .re = 1, .im = 0 };
        for (args.items) |arg| {
            if (asComplex(arg)) |c| {
                const re = acc.re * c.re - acc.im * c.im;
                const im = acc.re * c.im + acc.im * c.re;
                acc = .{ .re = re, .im = im };
            } else {
                all_complex = false;
                break;
            }
        }
        if (all_complex) return makeComplexOrReal(env, acc.re, acc.im);
    }

    // Scalar * vector / scalar * matrix (either argument order)
    if (args.items.len == 2) {
        const a = args.items[0];
        const b = args.items[1];
        const a_container = isVectorExpr(a) or isMatrixExpr(a);
        const b_container = isVectorExpr(b) or isMatrixExpr(b);
        if (a_container and !b_container and b.* != .list) {
            return scaleElementwise(env, a, b);
        }
        if (b_container and !a_container and a.* != .list) {
            return scaleElementwise(env, b, a);
        }
    }

    // Otherwise, create a symbolic expression (copy args since evaluator owns them)
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "*" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    for (args.items) |arg| {
        const copy = symbolic.copyExpr(arg, env.allocator) catch return BuiltinError.OutOfMemory;
        list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_divide(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // Physical quantities carry their dimensions through arithmetic
    if (try qtyArithmetic('/', args, env)) |q| return q;
    if (args.items.len == 0) return BuiltinError.InvalidArgument;

    // Unary form: (/ x) is the reciprocal 1/x (exact for integers/rationals)
    if (args.items.len == 1) {
        if (asRational(args.items[0])) |r| {
            if (r.p == 0) return BuiltinError.InvalidArgument;
            return makeRationalOrInt(env.allocator, r.q, r.p);
        }
        if (args.items[0].* == .number) {
            if (args.items[0].number == 0) return BuiltinError.InvalidArgument;
            const expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            expr.* = .{ .number = 1.0 / args.items[0].number };
            return expr;
        }
    }

    // Exact division: all arguments are integers or rationals
    {
        var rbuf: [16]RationalVal = undefined;
        if (allRational(args, &rbuf)) |rats| {
            var acc = rats[0];
            var overflow = false;
            for (rats[1..]) |r| {
                if (r.p == 0) return BuiltinError.InvalidArgument;
                const inv = ratInv(r) catch {
                    overflow = true;
                    break;
                };
                acc = ratMul(acc, inv) catch {
                    overflow = true;
                    break;
                };
            }
            if (!overflow) return makeRationalOrInt(env.allocator, acc.p, acc.q);
        }
    }

    // Arbitrary-precision integer division: exact only when each divisor
    // divides evenly; otherwise fall through to float division
    if (anyBig(args)) {
        exact: {
            var acc = bigFromExpr(args.items[0], env.allocator) orelse break :exact;
            var exact_ok = true;
            for (args.items[1..]) |arg| {
                var b = bigFromExpr(arg, env.allocator) orelse {
                    exact_ok = false;
                    break;
                };
                defer b.deinit();
                if (b.eqlZero()) {
                    acc.deinit();
                    return BuiltinError.InvalidArgument;
                }
                var q = BigInt.init(env.allocator) catch {
                    acc.deinit();
                    return BuiltinError.OutOfMemory;
                };
                var rem = BigInt.init(env.allocator) catch {
                    acc.deinit();
                    q.deinit();
                    return BuiltinError.OutOfMemory;
                };
                defer rem.deinit();
                q.divTrunc(&rem, &acc, &b) catch {
                    acc.deinit();
                    q.deinit();
                    return BuiltinError.OutOfMemory;
                };
                if (!rem.eqlZero()) {
                    exact_ok = false;
                    q.deinit();
                    break;
                }
                acc.deinit();
                acc = q;
            }
            if (exact_ok) return makeBigResult(env.allocator, &acc);
            acc.deinit();
        }
    }

    // Float division (any non-exact numeric argument)
    var all_numbers = true;
    var result_val: f64 = numericF64(args.items[0]) orelse blk: {
        all_numbers = false;
        break :blk 0;
    };
    for (args.items[1..]) |arg| {
        if (all_numbers) {
            if (numericF64(arg)) |v| {
                if (v == 0) return BuiltinError.InvalidArgument;
                result_val /= v;
            } else {
                all_numbers = false;
            }
        }
    }
    if (all_numbers) {
        if (std.math.isNan(result_val)) return BuiltinError.Undefined;
        const expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        expr.* = .{ .number = result_val };
        return expr;
    }

    // Complex division
    if (args.items.len == 2) {
        if (asComplex(args.items[0])) |a| {
            if (asComplex(args.items[1])) |b| {
                const denom = b.re * b.re + b.im * b.im;
                if (denom == 0) return BuiltinError.InvalidArgument;
                return makeComplexOrReal(
                    env,
                    (a.re * b.re + a.im * b.im) / denom,
                    (a.im * b.re - a.re * b.im) / denom,
                );
            }
        }
        // Vector / scalar and matrix / scalar
        const a = args.items[0];
        const b = args.items[1];
        if ((isVectorExpr(a) or isMatrixExpr(a)) and b.* == .number) {
            if (b.number == 0) return BuiltinError.InvalidArgument;
            const recip = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            defer {
                recip.deinit(env.allocator);
                env.allocator.destroy(recip);
            }
            recip.* = .{ .number = 1.0 / b.number };
            return scaleElementwise(env, a, recip);
        }
    }

    // Otherwise, create a symbolic expression (copy args since evaluator owns them)
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "/" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    for (args.items) |arg| {
        const copy = symbolic.copyExpr(arg, env.allocator) catch return BuiltinError.OutOfMemory;
        list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    }
    const expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    expr.* = .{ .list = list };
    return expr;
}

pub fn builtin_eq(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (= a b ...) - returns 1 if all arguments are structurally equal
    if (args.items.len < 2) return BuiltinError.InvalidArgument;

    var equal = true;
    for (args.items[1..]) |arg| {
        // Exact big-integer equality (approximate floats would tie)
        if (args.items[0].* == .big or arg.* == .big) {
            if (bigOrder(args.items[0], arg, env.allocator)) |ord| {
                if (ord != .eq) {
                    equal = false;
                    break;
                }
                continue;
            }
        }
        // Numeric equality bridges numbers and exact rationals
        if (numericF64(args.items[0])) |a| {
            if (numericF64(arg)) |b| {
                if (a != b) {
                    equal = false;
                    break;
                }
                continue;
            }
        }
        if (!symbolic.exprEqual(args.items[0], arg)) {
            equal = false;
            break;
        }
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = if (equal) 1 else 0 };
    return result;
}

/// Shared implementation for < > <= >=: numeric chains evaluate to 0/1;
/// symbolic arguments produce an inert symbolic comparison expression.
const ChainOp = enum { lt, gt, le, ge };

fn chainHolds(comptime T: type, cmp: ChainOp, a: T, b: T) bool {
    return switch (cmp) {
        .lt => a < b,
        .gt => a > b,
        .le => a <= b,
        .ge => a >= b,
    };
}

fn comparisonChain(args: std.ArrayList(*Expr), env: *Env, op: []const u8, comptime cmp: ChainOp) BuiltinError!*Expr {
    if (args.items.len < 2) return BuiltinError.InvalidArgument;

    // Exact chain when big integers are involved (floats would round)
    if (anyBig(args)) exact: {
        var holds = true;
        var i: usize = 0;
        while (i + 1 < args.items.len) : (i += 1) {
            const ord = bigOrder(args.items[i], args.items[i + 1], env.allocator) orelse break :exact;
            const ok = switch (cmp) {
                .lt => ord == .lt,
                .gt => ord == .gt,
                .le => ord != .gt,
                .ge => ord != .lt,
            };
            if (!ok) {
                holds = false;
                break;
            }
        }
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = if (holds) 1 else 0 };
        return result;
    }

    var fbuf: [16]f64 = undefined;
    if (allNumericF64(args, &fbuf)) |vals| {
        var holds = true;
        var i: usize = 0;
        while (i + 1 < vals.len) : (i += 1) {
            const ok = chainHolds(f64, cmp, vals[i], vals[i + 1]);
            if (!ok) {
                holds = false;
                break;
            }
        }
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = if (holds) 1 else 0 };
        return result;
    }

    // Symbolic comparison: keep the expression inert, e.g. (< x 1)
    var list: std.ArrayList(*Expr) = .empty;
    const op_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op_expr.* = .{ .symbol = op };
    list.append(env.allocator, op_expr) catch return BuiltinError.OutOfMemory;
    for (args.items) |arg| {
        const copy = symbolic.copyExpr(arg, env.allocator) catch return BuiltinError.OutOfMemory;
        list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_lt(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (< a b ...) - chained less-than; symbolic args stay symbolic
    return comparisonChain(args, env, "<", .lt);
}

pub fn builtin_gt(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (> a b ...) - chained greater-than; symbolic args stay symbolic
    return comparisonChain(args, env, ">", .gt);
}

pub fn builtin_le(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (<= a b ...) - chained less-or-equal
    return comparisonChain(args, env, "<=", .le);
}

pub fn builtin_ge(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (>= a b ...) - chained greater-or-equal
    return comparisonChain(args, env, ">=", .ge);
}

pub fn builtin_neq(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (!= a b ...) - true when the arguments are NOT all equal
    const eq_result = try builtin_eq(args, env);
    defer {
        eq_result.deinit(env.allocator);
        env.allocator.destroy(eq_result);
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = if (eq_result.number == 0) 1 else 0 };
    return result;
}

// ============================================================================
// Boolean Algebra Functions
// ============================================================================

pub fn builtin_and(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (and a b ...) - logical AND. 0 is false, non-zero is true
    if (args.items.len < 2) return BuiltinError.InvalidArgument;

    var all_numbers = true;
    for (args.items) |arg| {
        if (arg.* != .number) {
            all_numbers = false;
            break;
        }
    }

    if (all_numbers) {
        // Evaluate: false if any is 0, true (1) otherwise
        for (args.items) |arg| {
            if (arg.number == 0) {
                const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                result.* = .{ .number = 0 };
                return result;
            }
        }
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = 1 };
        return result;
    }

    // Symbolic: return (and ...) expression
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "and" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    for (args.items) |arg| {
        const copy = symbolic.copyExpr(arg, env.allocator) catch return BuiltinError.OutOfMemory;
        list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_or(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (or a b ...) - logical OR
    if (args.items.len < 2) return BuiltinError.InvalidArgument;

    var all_numbers = true;
    for (args.items) |arg| {
        if (arg.* != .number) {
            all_numbers = false;
            break;
        }
    }

    if (all_numbers) {
        // Evaluate: true if any is non-zero
        for (args.items) |arg| {
            if (arg.number != 0) {
                const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                result.* = .{ .number = 1 };
                return result;
            }
        }
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = 0 };
        return result;
    }

    // Symbolic: return (or ...) expression
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "or" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    for (args.items) |arg| {
        const copy = symbolic.copyExpr(arg, env.allocator) catch return BuiltinError.OutOfMemory;
        list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_not(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (not a) - logical NOT over general truthiness: 0 and the empty
    // list are false; numbers, non-empty lists, strings, and lambdas are
    // true. Only inert symbolic operands (bare symbols and expressions
    // that stayed unevaluated) keep (not ...) symbolic.
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    const arg = args.items[0];

    const value: ?bool = switch (arg.*) {
        .number => |n| n != 0,
        .big => true, // normalized bigs are never zero
        .string => true,
        .lambda => true,
        .dict => |d| d.map.count() > 0,
        .list => |lst| blk: {
            // Non-empty lists are values (data) and truthy — except an
            // inert symbolic expression is unknowable; but at this point
            // an evaluated list IS data, so treat emptiness as the test.
            break :blk lst.items.len != 0 and
                !(lst.items.len == 1 and lst.items[0].* == .symbol and
                    std.mem.eql(u8, lst.items[0].symbol, "list"));
        },
        .symbol, .owned_symbol => null, // stay symbolic
    };

    if (value) |v| {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = if (v) 0 else 1 };
        return result;
    }

    // Symbolic: return (not ...) expression
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "not" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_xor(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (xor a b) - logical XOR
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    if (args.items[0].* == .number and args.items[1].* == .number) {
        const a = args.items[0].number != 0;
        const b = args.items[1].number != 0;
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = if (a != b) 1 else 0 };
        return result;
    }

    // Symbolic
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "xor" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    for (args.items) |arg| {
        const copy = symbolic.copyExpr(arg, env.allocator) catch return BuiltinError.OutOfMemory;
        list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_implies(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (implies a b) - logical implication: a → b ≡ ¬a ∨ b
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    if (args.items[0].* == .number and args.items[1].* == .number) {
        const a = args.items[0].number != 0;
        const b = args.items[1].number != 0;
        // a → b is true when a is false OR b is true
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = if (!a or b) 1 else 0 };
        return result;
    }

    // Symbolic
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "implies" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    for (args.items) |arg| {
        const copy = symbolic.copyExpr(arg, env.allocator) catch return BuiltinError.OutOfMemory;
        list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

// ============================================================================
// Modular Arithmetic Functions
// ============================================================================

pub fn builtin_mod(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (mod a b) - returns a mod b
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    // Big integers: floored remainder (matches @mod on floats)
    if (anyBig(args)) {
        var a = bigFromExpr(args.items[0], env.allocator) orelse return BuiltinError.InvalidArgument;
        defer a.deinit();
        var b = bigFromExpr(args.items[1], env.allocator) orelse return BuiltinError.InvalidArgument;
        defer b.deinit();
        if (b.eqlZero()) return BuiltinError.InvalidArgument;
        var q = BigInt.init(env.allocator) catch return BuiltinError.OutOfMemory;
        defer q.deinit();
        var rem = BigInt.init(env.allocator) catch return BuiltinError.OutOfMemory;
        q.divFloor(&rem, &a, &b) catch {
            rem.deinit();
            return BuiltinError.OutOfMemory;
        };
        return makeBigResult(env.allocator, &rem);
    }

    if (args.items[0].* != .number or args.items[1].* != .number) return BuiltinError.InvalidArgument;

    const a = args.items[0].number;
    const b = args.items[1].number;
    if (b == 0) return BuiltinError.InvalidArgument;

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = @mod(a, b) };
    return result;
}

pub fn builtin_gcd(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (gcd a b) - returns greatest common divisor
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    // Big integers
    if (anyBig(args)) {
        var a = bigFromExpr(args.items[0], env.allocator) orelse return BuiltinError.InvalidArgument;
        defer a.deinit();
        var b = bigFromExpr(args.items[1], env.allocator) orelse return BuiltinError.InvalidArgument;
        defer b.deinit();
        var g = BigInt.init(env.allocator) catch return BuiltinError.OutOfMemory;
        g.gcd(&a, &b) catch {
            g.deinit();
            return BuiltinError.OutOfMemory;
        };
        return makeBigResult(env.allocator, &g);
    }

    if (args.items[0].* != .number or args.items[1].* != .number) return BuiltinError.InvalidArgument;

    var a = @abs(args.items[0].number);
    var b = @abs(args.items[1].number);

    // Only works for integers
    if (a != @floor(a) or b != @floor(b)) return BuiltinError.InvalidArgument;

    // Euclidean algorithm
    while (b > 0.5) {
        const temp = b;
        b = @mod(a, b);
        a = temp;
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = a };
    return result;
}

pub fn builtin_lcm(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (lcm a b) - returns least common multiple
    if (args.items.len != 2) return BuiltinError.InvalidArgument;
    if (args.items[0].* != .number or args.items[1].* != .number) return BuiltinError.InvalidArgument;

    const a = @abs(args.items[0].number);
    const b = @abs(args.items[1].number);

    // Only works for integers
    if (a != @floor(a) or b != @floor(b)) return BuiltinError.InvalidArgument;

    if (a == 0 or b == 0) {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = 0 };
        return result;
    }

    // Compute GCD first
    var x = a;
    var y = b;
    while (y > 0.5) {
        const temp = y;
        y = @mod(x, y);
        x = temp;
    }
    const gcd_val = x;

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = (a / gcd_val) * b };
    return result;
}

pub fn builtin_modpow(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (modpow base exp mod) - returns (base^exp) mod m efficiently
    if (args.items.len != 3) return BuiltinError.InvalidArgument;
    if (args.items[0].* != .number or args.items[1].* != .number or args.items[2].* != .number) {
        return BuiltinError.InvalidArgument;
    }

    const base_f = args.items[0].number;
    const exp_f = args.items[1].number;
    const mod_f = args.items[2].number;

    // Must be non-negative integers
    if (base_f < 0 or exp_f < 0 or mod_f <= 0) return BuiltinError.InvalidArgument;
    if (base_f != @floor(base_f) or exp_f != @floor(exp_f) or mod_f != @floor(mod_f)) {
        return BuiltinError.InvalidArgument;
    }

    var base: u64 = @intFromFloat(base_f);
    var exp: u64 = @intFromFloat(exp_f);
    const mod: u64 = @intFromFloat(mod_f);

    // Fast modular exponentiation
    var result_val: u64 = 1;
    base = base % mod;
    while (exp > 0) {
        if (exp % 2 == 1) {
            result_val = (result_val * base) % mod;
        }
        exp = exp / 2;
        base = (base * base) % mod;
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = @floatFromInt(result_val) };
    return result;
}

// ============================================================================
// Combinatorics Functions
// ============================================================================

pub fn builtin_factorial(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (factorial n) or (! n) - returns n!
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    if (args.items[0].* != .number) return BuiltinError.InvalidArgument;

    const n_f = args.items[0].number;
    if (n_f < 0 or n_f != @floor(n_f)) return BuiltinError.InvalidArgument;
    if (n_f > 100_000) return BuiltinError.InvalidArgument; // Keep runtime bounded

    const n: u64 = @intFromFloat(n_f);

    // Small results stay exact in f64 (20! is the largest that fits)
    if (n <= 20) {
        var result_val: f64 = 1;
        var i: u64 = 2;
        while (i <= n) : (i += 1) {
            result_val *= @floatFromInt(i);
        }
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = result_val };
        return result;
    }

    // Larger factorials are exact arbitrary-precision integers
    var acc = BigInt.initSet(env.allocator, 1) catch return BuiltinError.OutOfMemory;
    var f = BigInt.init(env.allocator) catch {
        acc.deinit();
        return BuiltinError.OutOfMemory;
    };
    defer f.deinit();
    var i: u64 = 2;
    while (i <= n) : (i += 1) {
        f.set(i) catch {
            acc.deinit();
            return BuiltinError.OutOfMemory;
        };
        acc.mul(&acc, &f) catch {
            acc.deinit();
            return BuiltinError.OutOfMemory;
        };
    }
    return makeBigResult(env.allocator, &acc);
}

pub fn builtin_binomial(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (binomial n k) or (choose n k) - returns n choose k = n! / (k! * (n-k)!)
    if (args.items.len != 2) return BuiltinError.InvalidArgument;
    if (args.items[0].* != .number or args.items[1].* != .number) return BuiltinError.InvalidArgument;

    const n_f = args.items[0].number;
    const k_f = args.items[1].number;

    if (n_f < 0 or k_f < 0 or n_f != @floor(n_f) or k_f != @floor(k_f)) {
        return BuiltinError.InvalidArgument;
    }
    if (k_f > n_f) {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = 0 };
        return result;
    }

    const n: u64 = @intFromFloat(n_f);
    var k: u64 = @intFromFloat(k_f);

    // Use symmetry: C(n,k) = C(n,n-k) to minimize iterations
    if (k > n - k) {
        k = n - k;
    }

    // Compute using multiplicative formula: C(n,k) = n*(n-1)*...*(n-k+1) / k!
    var result_val: f64 = 1;
    var i: u64 = 0;
    while (i < k) : (i += 1) {
        result_val = result_val * @as(f64, @floatFromInt(n - i)) / @as(f64, @floatFromInt(i + 1));
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = @round(result_val) }; // Round to handle floating point errors
    return result;
}

pub fn builtin_permutations(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (permutations n k) - returns P(n,k) = n! / (n-k)! = n * (n-1) * ... * (n-k+1)
    if (args.items.len != 2) return BuiltinError.InvalidArgument;
    if (args.items[0].* != .number or args.items[1].* != .number) return BuiltinError.InvalidArgument;

    const n_f = args.items[0].number;
    const k_f = args.items[1].number;

    if (n_f < 0 or k_f < 0 or n_f != @floor(n_f) or k_f != @floor(k_f)) {
        return BuiltinError.InvalidArgument;
    }
    if (k_f > n_f) return BuiltinError.InvalidArgument;

    const n: u64 = @intFromFloat(n_f);
    const k: u64 = @intFromFloat(k_f);

    var result_val: f64 = 1;
    var i: u64 = 0;
    while (i < k) : (i += 1) {
        result_val *= @floatFromInt(n - i);
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = result_val };
    return result;
}

pub fn builtin_combinations(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (combinations n k) - alias for binomial
    return builtin_binomial(args, env);
}

// ============================================================================
// Number Theory Functions
// ============================================================================

pub fn builtin_prime(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (prime? n) - returns 1 if n is prime, 0 otherwise
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    if (args.items[0].* != .number) return BuiltinError.InvalidArgument;

    const n_f = args.items[0].number;
    if (n_f < 0 or n_f != @floor(n_f)) return BuiltinError.InvalidArgument;

    const n: u64 = @intFromFloat(n_f);
    const is_prime = isPrime(n);

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = if (is_prime) 1 else 0 };
    return result;
}

fn isPrime(n: u64) bool {
    if (n < 2) return false;
    if (n == 2) return true;
    if (n % 2 == 0) return false;
    if (n == 3) return true;
    if (n % 3 == 0) return false;

    // Check 6k ± 1 up to sqrt(n)
    var i: u64 = 5;
    while (i * i <= n) {
        if (n % i == 0 or n % (i + 2) == 0) return false;
        i += 6;
    }
    return true;
}

pub fn builtin_factorize(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (factorize n) - returns prime factorization as list of (prime exponent) pairs
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    if (args.items[0].* != .number) return BuiltinError.InvalidArgument;

    const n_f = args.items[0].number;
    if (n_f < 2 or n_f != @floor(n_f)) return BuiltinError.InvalidArgument;

    var n: u64 = @intFromFloat(n_f);
    var result_list: std.ArrayList(*Expr) = .empty;

    // Tag the result: (factors (p e) ...)
    const factors_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    factors_sym.* = .{ .symbol = "factors" };
    result_list.append(env.allocator, factors_sym) catch return BuiltinError.OutOfMemory;

    // Factor out 2s
    var count: u64 = 0;
    while (n % 2 == 0) {
        count += 1;
        n /= 2;
    }
    if (count > 0) {
        var pair: std.ArrayList(*Expr) = .empty;
        const two = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        two.* = .{ .number = 2 };
        pair.append(env.allocator, two) catch return BuiltinError.OutOfMemory;
        const exp = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        exp.* = .{ .number = @floatFromInt(count) };
        pair.append(env.allocator, exp) catch return BuiltinError.OutOfMemory;
        const pair_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        pair_expr.* = .{ .list = pair };
        result_list.append(env.allocator, pair_expr) catch return BuiltinError.OutOfMemory;
    }

    // Factor odd numbers
    var i: u64 = 3;
    while (i * i <= n) {
        count = 0;
        while (n % i == 0) {
            count += 1;
            n /= i;
        }
        if (count > 0) {
            var pair: std.ArrayList(*Expr) = .empty;
            const prime = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            prime.* = .{ .number = @floatFromInt(i) };
            pair.append(env.allocator, prime) catch return BuiltinError.OutOfMemory;
            const exp = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            exp.* = .{ .number = @floatFromInt(count) };
            pair.append(env.allocator, exp) catch return BuiltinError.OutOfMemory;
            const pair_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            pair_expr.* = .{ .list = pair };
            result_list.append(env.allocator, pair_expr) catch return BuiltinError.OutOfMemory;
        }
        i += 2;
    }

    // If n > 1, then it's a prime factor
    if (n > 1) {
        var pair: std.ArrayList(*Expr) = .empty;
        const prime = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        prime.* = .{ .number = @floatFromInt(n) };
        pair.append(env.allocator, prime) catch return BuiltinError.OutOfMemory;
        const one = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        one.* = .{ .number = 1 };
        pair.append(env.allocator, one) catch return BuiltinError.OutOfMemory;
        const pair_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        pair_expr.* = .{ .list = pair };
        result_list.append(env.allocator, pair_expr) catch return BuiltinError.OutOfMemory;
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_extgcd(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (extgcd a b) - returns (gcd x y) where ax + by = gcd(a,b)
    if (args.items.len != 2) return BuiltinError.InvalidArgument;
    if (args.items[0].* != .number or args.items[1].* != .number) return BuiltinError.InvalidArgument;

    const a_f = args.items[0].number;
    const b_f = args.items[1].number;

    if (a_f != @floor(a_f) or b_f != @floor(b_f)) return BuiltinError.InvalidArgument;

    const a: i64 = @intFromFloat(a_f);
    const b: i64 = @intFromFloat(b_f);

    // Extended Euclidean algorithm
    var old_r: i64 = a;
    var r: i64 = b;
    var old_s: i64 = 1;
    var s: i64 = 0;
    var old_t: i64 = 0;
    var t: i64 = 1;

    while (r != 0) {
        const quotient = @divTrunc(old_r, r);
        const temp_r = r;
        r = old_r - quotient * r;
        old_r = temp_r;

        const temp_s = s;
        s = old_s - quotient * s;
        old_s = temp_s;

        const temp_t = t;
        t = old_t - quotient * t;
        old_t = temp_t;
    }

    // Result: gcd = old_r, x = old_s, y = old_t
    // Verify: a * old_s + b * old_t = old_r (gcd)
    var result_list: std.ArrayList(*Expr) = .empty;

    const gcd_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    gcd_expr.* = .{ .number = @floatFromInt(@as(i64, @intCast(@abs(old_r)))) };
    result_list.append(env.allocator, gcd_expr) catch return BuiltinError.OutOfMemory;

    const x_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    x_expr.* = .{ .number = @floatFromInt(old_s) };
    result_list.append(env.allocator, x_expr) catch return BuiltinError.OutOfMemory;

    const y_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    y_expr.* = .{ .number = @floatFromInt(old_t) };
    result_list.append(env.allocator, y_expr) catch return BuiltinError.OutOfMemory;

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_totient(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (totient n) - Euler's totient function phi(n)
    // Returns count of integers 1..n coprime to n
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    if (args.items[0].* != .number) return BuiltinError.InvalidArgument;

    const n_f = args.items[0].number;
    if (n_f < 1 or n_f != @floor(n_f)) return BuiltinError.InvalidArgument;

    var n: u64 = @intFromFloat(n_f);
    var result_val: u64 = n;

    // phi(n) = n * product(1 - 1/p) for each prime p dividing n
    var p: u64 = 2;
    while (p * p <= n) {
        if (n % p == 0) {
            // Remove all factors of p
            while (n % p == 0) {
                n /= p;
            }
            // Multiply result by (1 - 1/p) = (p-1)/p
            result_val -= result_val / p;
        }
        p += 1;
    }
    // If n > 1, then it's a prime factor
    if (n > 1) {
        result_val -= result_val / n;
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = @floatFromInt(result_val) };
    return result;
}

pub fn builtin_crt(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (crt remainders moduli) - Chinese Remainder Theorem
    // Given remainders (vector r1 r2 ...) and moduli (vector m1 m2 ...), find x such that
    // x ≡ r1 (mod m1), x ≡ r2 (mod m2), ...
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const remainders = args.items[0];
    const moduli = args.items[1];

    if (remainders.* != .list or moduli.* != .list) return BuiltinError.InvalidArgument;

    // Get the actual numeric items (skip "vector" symbol if present)
    const r_list = remainders.list.items;
    const m_list = moduli.list.items;

    // Check if first element is "vector" symbol and skip it
    var r_start: usize = 0;
    var m_start: usize = 0;
    if (r_list.len > 0 and r_list[0].* == .symbol and std.mem.eql(u8, r_list[0].symbol, "vector")) {
        r_start = 1;
    }
    if (m_list.len > 0 and m_list[0].* == .symbol and std.mem.eql(u8, m_list[0].symbol, "vector")) {
        m_start = 1;
    }

    const r_items = r_list[r_start..];
    const m_items = m_list[m_start..];

    if (r_items.len != m_items.len or r_items.len == 0) return BuiltinError.InvalidArgument;

    // Extract values
    var rs: std.ArrayListAligned(i64, null) = .empty;
    defer rs.deinit(env.allocator);
    var ms: std.ArrayListAligned(i64, null) = .empty;
    defer ms.deinit(env.allocator);

    for (r_items) |r| {
        if (r.* != .number or r.number != @floor(r.number)) return BuiltinError.InvalidArgument;
        rs.append(env.allocator, @intFromFloat(r.number)) catch return BuiltinError.OutOfMemory;
    }
    for (m_items) |m| {
        if (m.* != .number or m.number != @floor(m.number) or m.number <= 0) return BuiltinError.InvalidArgument;
        ms.append(env.allocator, @intFromFloat(m.number)) catch return BuiltinError.OutOfMemory;
    }

    // CRT algorithm
    var x: i64 = rs.items[0];
    var m_prod: i64 = ms.items[0];

    var i: usize = 1;
    while (i < rs.items.len) : (i += 1) {
        const r = rs.items[i];
        const m = ms.items[i];

        // Solve: x + m_prod * t ≡ r (mod m)
        // => m_prod * t ≡ r - x (mod m)
        // Use extended Euclidean algorithm to find inverse of m_prod mod m

        const g = extGcdI64(m_prod, m);
        const gcd_val = g.gcd;
        const inv = g.x; // m_prod * inv ≡ gcd (mod m)

        const diff = @mod(r - x, m);
        if (@mod(diff, gcd_val) != 0) {
            // No solution exists
            return BuiltinError.InvalidArgument;
        }

        const t = @mod(@divTrunc(diff, gcd_val) * inv, @divTrunc(m, gcd_val));
        x = x + m_prod * t;
        m_prod = @divTrunc(m_prod * m, gcd_val);
        x = @mod(x, m_prod);
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = @floatFromInt(x) };
    return result;
}

const ExtGcdResult = struct {
    gcd: i64,
    x: i64,
    y: i64,
};

fn extGcdI64(a: i64, b: i64) ExtGcdResult {
    var old_r: i64 = a;
    var r: i64 = b;
    var old_s: i64 = 1;
    var s: i64 = 0;
    var old_t: i64 = 0;
    var t: i64 = 1;

    while (r != 0) {
        const quotient = @divTrunc(old_r, r);
        const temp_r = r;
        r = old_r - quotient * r;
        old_r = temp_r;

        const temp_s = s;
        s = old_s - quotient * s;
        old_s = temp_s;

        const temp_t = t;
        t = old_t - quotient * t;
        old_t = temp_t;
    }

    return .{
        .gcd = if (old_r < 0) -old_r else old_r,
        .x = old_s,
        .y = old_t,
    };
}

// ============================================================================
// Polynomial Division
// ============================================================================

pub fn builtin_polydiv(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (polydiv dividend divisor var) - polynomial long division
    // Returns (quotient remainder) as a list
    // Polynomials are coefficient lists from highest to lowest degree
    // e.g., (polydiv (coeffs 1 -3 2) (coeffs 1 -2) x) for (x²-3x+2)/(x-2)
    if (args.items.len != 3) return BuiltinError.InvalidArgument;

    const dividend = args.items[0];
    const divisor = args.items[1];
    // args.items[2] is the variable (for output formatting), but we work with coefficients

    // Both must be coefficient lists: (coeffs c_n c_{n-1} ... c_0)
    if (!isCoeffList(dividend) or !isCoeffList(divisor)) return BuiltinError.InvalidArgument;

    const div_coeffs = getCoeffs(dividend) orelse return BuiltinError.InvalidArgument;
    const divis_coeffs = getCoeffs(divisor) orelse return BuiltinError.InvalidArgument;

    if (divis_coeffs.len == 0) return BuiltinError.InvalidArgument;

    // Check leading coefficient of divisor is non-zero
    if (divis_coeffs[0].* != .number or divis_coeffs[0].number == 0) {
        return BuiltinError.InvalidArgument;
    }

    // Allocate working array (copy of dividend coefficients)
    var remainder: std.ArrayListAligned(f64, null) = .empty;
    defer remainder.deinit(env.allocator);
    for (div_coeffs) |c| {
        if (c.* != .number) return BuiltinError.InvalidArgument;
        remainder.append(env.allocator, c.number) catch return BuiltinError.OutOfMemory;
    }

    // Get divisor as f64 array
    var divisor_arr: std.ArrayListAligned(f64, null) = .empty;
    defer divisor_arr.deinit(env.allocator);
    for (divis_coeffs) |c| {
        if (c.* != .number) return BuiltinError.InvalidArgument;
        divisor_arr.append(env.allocator, c.number) catch return BuiltinError.OutOfMemory;
    }

    const div_len = divisor_arr.items.len;

    // Quotient coefficients
    var quotient: std.ArrayListAligned(f64, null) = .empty;
    defer quotient.deinit(env.allocator);

    // Polynomial long division algorithm
    while (remainder.items.len >= div_len) {
        const lead_coeff = remainder.items[0] / divisor_arr.items[0];
        quotient.append(env.allocator, lead_coeff) catch return BuiltinError.OutOfMemory;

        // Subtract lead_coeff * divisor from remainder
        for (divisor_arr.items, 0..) |d, i| {
            remainder.items[i] -= lead_coeff * d;
        }

        // Remove leading zero
        _ = remainder.orderedRemove(0);
    }

    // Strip leading zeros from remainder (except keep at least one element)
    while (remainder.items.len > 1 and remainder.items[0] == 0) {
        _ = remainder.orderedRemove(0);
    }

    // Build result: (list (coeffs q...) (coeffs r...))
    var result_list: std.ArrayList(*Expr) = .empty;

    // Build quotient (coeffs ...)
    var q_list: std.ArrayList(*Expr) = .empty;
    const q_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    q_sym.* = .{ .symbol = "coeffs" };
    q_list.append(env.allocator, q_sym) catch return BuiltinError.OutOfMemory;
    if (quotient.items.len == 0) {
        const zero = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        zero.* = .{ .number = 0 };
        q_list.append(env.allocator, zero) catch return BuiltinError.OutOfMemory;
    } else {
        for (quotient.items) |q| {
            const qe = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            qe.* = .{ .number = q };
            q_list.append(env.allocator, qe) catch return BuiltinError.OutOfMemory;
        }
    }
    const q_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    q_expr.* = .{ .list = q_list };
    result_list.append(env.allocator, q_expr) catch return BuiltinError.OutOfMemory;

    // Build remainder (coeffs ...)
    var r_list: std.ArrayList(*Expr) = .empty;
    const r_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    r_sym.* = .{ .symbol = "coeffs" };
    r_list.append(env.allocator, r_sym) catch return BuiltinError.OutOfMemory;
    if (remainder.items.len == 0) {
        const zero = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        zero.* = .{ .number = 0 };
        r_list.append(env.allocator, zero) catch return BuiltinError.OutOfMemory;
    } else {
        for (remainder.items) |r| {
            const re = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            re.* = .{ .number = r };
            r_list.append(env.allocator, re) catch return BuiltinError.OutOfMemory;
        }
    }
    const r_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    r_expr.* = .{ .list = r_list };
    result_list.append(env.allocator, r_expr) catch return BuiltinError.OutOfMemory;

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

fn isCoeffList(expr: *const Expr) bool {
    if (expr.* != .list) return false;
    if (expr.list.items.len < 2) return false;
    if (expr.list.items[0].* != .symbol) return false;
    return std.mem.eql(u8, expr.list.items[0].symbol, "coeffs");
}

fn getCoeffs(expr: *const Expr) ?[]*Expr {
    if (!isCoeffList(expr)) return null;
    return expr.list.items[1..];
}

pub fn builtin_coeffs(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (coeffs c_n c_{n-1} ... c_0) - creates a coefficient list
    var result_list: std.ArrayList(*Expr) = .empty;
    const coeffs_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    coeffs_sym.* = .{ .symbol = "coeffs" };
    result_list.append(env.allocator, coeffs_sym) catch return BuiltinError.OutOfMemory;

    for (args.items) |arg| {
        const copy = symbolic.copyExpr(arg, env.allocator) catch return BuiltinError.OutOfMemory;
        result_list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_polygcd(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (polygcd p1 p2) - polynomial GCD using Euclidean algorithm
    // Both p1 and p2 are coefficient lists (coeffs c_n ... c_0)
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    if (!isCoeffList(args.items[0]) or !isCoeffList(args.items[1])) {
        return BuiltinError.InvalidArgument;
    }

    const coeffs1 = getCoeffs(args.items[0]) orelse return BuiltinError.InvalidArgument;
    const coeffs2 = getCoeffs(args.items[1]) orelse return BuiltinError.InvalidArgument;

    // Convert to f64 arrays
    var a: std.ArrayListAligned(f64, null) = .empty;
    defer a.deinit(env.allocator);
    for (coeffs1) |c| {
        if (c.* != .number) return BuiltinError.InvalidArgument;
        a.append(env.allocator, c.number) catch return BuiltinError.OutOfMemory;
    }

    var b: std.ArrayListAligned(f64, null) = .empty;
    defer b.deinit(env.allocator);
    for (coeffs2) |c| {
        if (c.* != .number) return BuiltinError.InvalidArgument;
        b.append(env.allocator, c.number) catch return BuiltinError.OutOfMemory;
    }

    // Strip leading zeros
    while (a.items.len > 1 and a.items[0] == 0) {
        _ = a.orderedRemove(0);
    }
    while (b.items.len > 1 and b.items[0] == 0) {
        _ = b.orderedRemove(0);
    }

    // Euclidean algorithm for polynomials
    while (b.items.len > 0 and !(b.items.len == 1 and b.items[0] == 0)) {
        // Compute a mod b (remainder of a / b)
        var r: std.ArrayListAligned(f64, null) = .empty;
        defer r.deinit(env.allocator);

        // Copy a to remainder
        for (a.items) |coeff| {
            r.append(env.allocator, coeff) catch return BuiltinError.OutOfMemory;
        }

        // Perform division to get remainder
        while (r.items.len >= b.items.len) {
            const lead_coeff = r.items[0] / b.items[0];
            for (b.items, 0..) |d, i| {
                r.items[i] -= lead_coeff * d;
            }
            _ = r.orderedRemove(0);
        }

        // Strip leading zeros from r
        while (r.items.len > 1 and r.items[0] == 0) {
            _ = r.orderedRemove(0);
        }

        // a = b, b = r
        a.clearRetainingCapacity();
        for (b.items) |coeff| {
            a.append(env.allocator, coeff) catch return BuiltinError.OutOfMemory;
        }

        b.clearRetainingCapacity();
        for (r.items) |coeff| {
            b.append(env.allocator, coeff) catch return BuiltinError.OutOfMemory;
        }
    }

    // Normalize GCD to be monic (leading coefficient = 1)
    if (a.items.len > 0 and a.items[0] != 0) {
        const lead = a.items[0];
        for (a.items) |*coeff| {
            coeff.* /= lead;
        }
    }

    // Build result (coeffs ...)
    var result_list: std.ArrayList(*Expr) = .empty;
    const coeffs_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    coeffs_sym.* = .{ .symbol = "coeffs" };
    result_list.append(env.allocator, coeffs_sym) catch return BuiltinError.OutOfMemory;

    if (a.items.len == 0) {
        const zero = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        zero.* = .{ .number = 0 };
        result_list.append(env.allocator, zero) catch return BuiltinError.OutOfMemory;
    } else {
        for (a.items) |coeff| {
            const ce = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            ce.* = .{ .number = coeff };
            result_list.append(env.allocator, ce) catch return BuiltinError.OutOfMemory;
        }
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_polylcm(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (polylcm p1 p2) - polynomial LCM = (p1 * p2) / gcd(p1, p2)
    // For simplicity, we'll just return the product for now (TODO: implement properly)
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    if (!isCoeffList(args.items[0]) or !isCoeffList(args.items[1])) {
        return BuiltinError.InvalidArgument;
    }

    const coeffs1 = getCoeffs(args.items[0]) orelse return BuiltinError.InvalidArgument;
    const coeffs2 = getCoeffs(args.items[1]) orelse return BuiltinError.InvalidArgument;

    // Convert to f64 arrays
    var a: std.ArrayListAligned(f64, null) = .empty;
    defer a.deinit(env.allocator);
    for (coeffs1) |c| {
        if (c.* != .number) return BuiltinError.InvalidArgument;
        a.append(env.allocator, c.number) catch return BuiltinError.OutOfMemory;
    }

    var b: std.ArrayListAligned(f64, null) = .empty;
    defer b.deinit(env.allocator);
    for (coeffs2) |c| {
        if (c.* != .number) return BuiltinError.InvalidArgument;
        b.append(env.allocator, c.number) catch return BuiltinError.OutOfMemory;
    }

    // Multiply polynomials: result has degree deg(a) + deg(b)
    const result_len = a.items.len + b.items.len - 1;
    var product: std.ArrayListAligned(f64, null) = .empty;
    defer product.deinit(env.allocator);

    // Initialize with zeros
    var i: usize = 0;
    while (i < result_len) : (i += 1) {
        product.append(env.allocator, 0) catch return BuiltinError.OutOfMemory;
    }

    // Convolve
    for (a.items, 0..) |ai, ia| {
        for (b.items, 0..) |bj, jb| {
            product.items[ia + jb] += ai * bj;
        }
    }

    // Now we need to divide by GCD
    // First compute GCD
    var gcd_a: std.ArrayListAligned(f64, null) = .empty;
    defer gcd_a.deinit(env.allocator);
    for (coeffs1) |c| {
        gcd_a.append(env.allocator, c.number) catch return BuiltinError.OutOfMemory;
    }

    var gcd_b: std.ArrayListAligned(f64, null) = .empty;
    defer gcd_b.deinit(env.allocator);
    for (coeffs2) |c| {
        gcd_b.append(env.allocator, c.number) catch return BuiltinError.OutOfMemory;
    }

    // Euclidean algorithm
    while (gcd_b.items.len > 0 and !(gcd_b.items.len == 1 and gcd_b.items[0] == 0)) {
        var r: std.ArrayListAligned(f64, null) = .empty;
        defer r.deinit(env.allocator);
        for (gcd_a.items) |coeff| {
            r.append(env.allocator, coeff) catch return BuiltinError.OutOfMemory;
        }
        while (r.items.len >= gcd_b.items.len) {
            const lead_coeff = r.items[0] / gcd_b.items[0];
            for (gcd_b.items, 0..) |d, idx| {
                r.items[idx] -= lead_coeff * d;
            }
            _ = r.orderedRemove(0);
        }
        while (r.items.len > 1 and r.items[0] == 0) {
            _ = r.orderedRemove(0);
        }
        gcd_a.clearRetainingCapacity();
        for (gcd_b.items) |coeff| {
            gcd_a.append(env.allocator, coeff) catch return BuiltinError.OutOfMemory;
        }
        gcd_b.clearRetainingCapacity();
        for (r.items) |coeff| {
            gcd_b.append(env.allocator, coeff) catch return BuiltinError.OutOfMemory;
        }
    }

    // Divide product by gcd_a
    var lcm_result: std.ArrayListAligned(f64, null) = .empty;
    defer lcm_result.deinit(env.allocator);
    for (product.items) |coeff| {
        lcm_result.append(env.allocator, coeff) catch return BuiltinError.OutOfMemory;
    }

    var quotient: std.ArrayListAligned(f64, null) = .empty;
    defer quotient.deinit(env.allocator);

    while (lcm_result.items.len >= gcd_a.items.len) {
        const lead_coeff = lcm_result.items[0] / gcd_a.items[0];
        quotient.append(env.allocator, lead_coeff) catch return BuiltinError.OutOfMemory;
        for (gcd_a.items, 0..) |d, idx| {
            lcm_result.items[idx] -= lead_coeff * d;
        }
        _ = lcm_result.orderedRemove(0);
    }

    // Build result
    var result_list: std.ArrayList(*Expr) = .empty;
    const coeffs_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    coeffs_sym.* = .{ .symbol = "coeffs" };
    result_list.append(env.allocator, coeffs_sym) catch return BuiltinError.OutOfMemory;

    if (quotient.items.len == 0) {
        const zero = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        zero.* = .{ .number = 0 };
        result_list.append(env.allocator, zero) catch return BuiltinError.OutOfMemory;
    } else {
        for (quotient.items) |coeff| {
            const ce = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            ce.* = .{ .number = coeff };
            result_list.append(env.allocator, ce) catch return BuiltinError.OutOfMemory;
        }
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

// ============================================================================
// Linear System Solver
// ============================================================================

pub fn builtin_linsolve(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (linsolve A b) - solve Ax = b using Gaussian elimination
    // A is a matrix, b is a vector
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const a_expr = args.items[0];
    const b_expr = args.items[1];

    if (!isMatrix(a_expr) or !isVector(b_expr)) return BuiltinError.InvalidArgument;

    const dims = getMatrixDims(a_expr) orelse return BuiltinError.InvalidArgument;
    if (dims.rows != dims.cols) return BuiltinError.InvalidArgument; // Must be square

    const b_elems = getVectorElems(b_expr) orelse return BuiltinError.InvalidArgument;
    if (b_elems.len != dims.rows) return BuiltinError.InvalidArgument;

    const n = dims.rows;
    const rows = getMatrixRows(a_expr) orelse return BuiltinError.InvalidArgument;

    // Build augmented matrix [A|b] as f64 array
    var aug: std.ArrayListAligned(f64, null) = .empty;
    defer aug.deinit(env.allocator);

    for (rows, 0..) |row, i| {
        for (row.list.items) |elem| {
            if (elem.* != .number) return BuiltinError.InvalidArgument;
            aug.append(env.allocator, elem.number) catch return BuiltinError.OutOfMemory;
        }
        // Append b[i]
        if (b_elems[i].* != .number) return BuiltinError.InvalidArgument;
        aug.append(env.allocator, b_elems[i].number) catch return BuiltinError.OutOfMemory;
    }

    const cols = n + 1;

    // Gaussian elimination with partial pivoting
    var pivot_row: usize = 0;
    while (pivot_row < n) : (pivot_row += 1) {
        // Find max pivot
        var max_row = pivot_row;
        var max_val = @abs(aug.items[pivot_row * cols + pivot_row]);
        var row_i = pivot_row + 1;
        while (row_i < n) : (row_i += 1) {
            const val = @abs(aug.items[row_i * cols + pivot_row]);
            if (val > max_val) {
                max_val = val;
                max_row = row_i;
            }
        }

        // Swap rows if needed
        if (max_row != pivot_row) {
            var col: usize = 0;
            while (col < cols) : (col += 1) {
                const temp = aug.items[pivot_row * cols + col];
                aug.items[pivot_row * cols + col] = aug.items[max_row * cols + col];
                aug.items[max_row * cols + col] = temp;
            }
        }

        // Check for singular matrix
        if (@abs(aug.items[pivot_row * cols + pivot_row]) < 1e-10) {
            return BuiltinError.InvalidArgument; // Singular or near-singular
        }

        // Eliminate below
        var elim_row = pivot_row + 1;
        while (elim_row < n) : (elim_row += 1) {
            const factor = aug.items[elim_row * cols + pivot_row] / aug.items[pivot_row * cols + pivot_row];
            var col: usize = pivot_row;
            while (col < cols) : (col += 1) {
                aug.items[elim_row * cols + col] -= factor * aug.items[pivot_row * cols + col];
            }
        }
    }

    // Back substitution
    var solution: std.ArrayListAligned(f64, null) = .empty;
    defer solution.deinit(env.allocator);
    var idx: usize = 0;
    while (idx < n) : (idx += 1) {
        solution.append(env.allocator, 0) catch return BuiltinError.OutOfMemory;
    }

    var i_signed: isize = @intCast(n);
    i_signed -= 1;
    while (i_signed >= 0) : (i_signed -= 1) {
        const i: usize = @intCast(i_signed);
        var sum: f64 = aug.items[i * cols + n]; // b value
        var j = i + 1;
        while (j < n) : (j += 1) {
            sum -= aug.items[i * cols + j] * solution.items[j];
        }
        solution.items[i] = sum / aug.items[i * cols + i];
    }

    // Build result vector
    var result_list: std.ArrayList(*Expr) = .empty;
    const vec_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    vec_sym.* = .{ .symbol = "vector" };
    result_list.append(env.allocator, vec_sym) catch return BuiltinError.OutOfMemory;

    for (solution.items) |val| {
        const ve = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        ve.* = .{ .number = val };
        result_list.append(env.allocator, ve) catch return BuiltinError.OutOfMemory;
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

// ============================================================================
// Assumptions System
// ============================================================================

pub fn builtin_assume(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (assume x positive) or (assume x integer) etc.
    // Returns the symbol that was assumed
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    if (args.items[0].* != .symbol) return BuiltinError.InvalidArgument;
    if (args.items[1].* != .symbol) return BuiltinError.InvalidArgument;

    const sym_name = args.items[0].symbol;
    const prop_name = args.items[1].symbol;

    var assumption = Assumption{};

    if (std.mem.eql(u8, prop_name, "positive")) {
        assumption.positive = true;
        assumption.real = true;
    } else if (std.mem.eql(u8, prop_name, "negative")) {
        assumption.negative = true;
        assumption.real = true;
    } else if (std.mem.eql(u8, prop_name, "nonzero")) {
        assumption.nonzero = true;
    } else if (std.mem.eql(u8, prop_name, "integer")) {
        assumption.integer = true;
        assumption.real = true;
    } else if (std.mem.eql(u8, prop_name, "real")) {
        assumption.real = true;
    } else if (std.mem.eql(u8, prop_name, "even")) {
        assumption.even = true;
        assumption.integer = true;
        assumption.real = true;
    } else if (std.mem.eql(u8, prop_name, "odd")) {
        assumption.odd = true;
        assumption.integer = true;
        assumption.real = true;
    } else {
        // Unknown property: return a helpful message instead of a bare error
        const msg = std.fmt.allocPrint(
            env.allocator,
            "unknown property '{s}' (valid: positive negative nonzero integer real even odd)",
            .{prop_name},
        ) catch return BuiltinError.OutOfMemory;
        const result = env.allocator.create(Expr) catch {
            env.allocator.free(msg);
            return BuiltinError.OutOfMemory;
        };
        result.* = .{ .owned_symbol = msg };
        return result;
    }

    env.assume(sym_name, assumption) catch return BuiltinError.OutOfMemory;

    // Return a confirmation, e.g. (assumed x positive)
    var list: std.ArrayList(*Expr) = .empty;
    const head = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    head.* = .{ .symbol = "assumed" };
    list.append(env.allocator, head) catch return BuiltinError.OutOfMemory;
    const sym_copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, sym_copy) catch return BuiltinError.OutOfMemory;
    const prop_copy = symbolic.copyExpr(args.items[1], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, prop_copy) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_unassume(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (unassume x) / (forget x) - removes assumptions for symbol x
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    if (args.items[0].* != .symbol and args.items[0].* != .owned_symbol) return BuiltinError.InvalidArgument;
    const sym_name = if (args.items[0].* == .symbol) args.items[0].symbol else args.items[0].owned_symbol;
    const removed = if (env.assumptions.fetchRemove(sym_name)) |kv| blk: {
        env.allocator.free(kv.key);
        break :blk true;
    } else false;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = if (removed) 1 else 0 };
    return result;
}

pub fn builtin_is(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (is? x positive) - returns 1 if x is assumed positive, 0 otherwise
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    if (args.items[0].* != .symbol) return BuiltinError.InvalidArgument;
    if (args.items[1].* != .symbol) return BuiltinError.InvalidArgument;

    const sym_name = args.items[0].symbol;
    const prop_name = args.items[1].symbol;

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;

    if (env.getAssumption(sym_name)) |a| {
        var matches = false;
        if (std.mem.eql(u8, prop_name, "positive")) {
            matches = a.positive;
        } else if (std.mem.eql(u8, prop_name, "negative")) {
            matches = a.negative;
        } else if (std.mem.eql(u8, prop_name, "nonzero")) {
            matches = a.nonzero or a.positive or a.negative;
        } else if (std.mem.eql(u8, prop_name, "integer")) {
            matches = a.integer;
        } else if (std.mem.eql(u8, prop_name, "real")) {
            matches = a.real;
        } else if (std.mem.eql(u8, prop_name, "even")) {
            matches = a.even;
        } else if (std.mem.eql(u8, prop_name, "odd")) {
            matches = a.odd;
        }
        result.* = .{ .number = if (matches) 1 else 0 };
    } else {
        result.* = .{ .number = 0 };
    }

    return result;
}

pub fn builtin_power(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // Physical quantities carry their dimensions through arithmetic
    if (try qtyArithmetic('^', args, env)) |q| return q;
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    // Exact power: rational/integer base with an integer exponent
    if (args.items[1].* == .number and args.items[1].number == @floor(args.items[1].number) and
        @abs(args.items[1].number) <= 62)
    {
        if (asRational(args.items[0])) |base_rat| {
            const e_signed: i64 = @intFromFloat(args.items[1].number);
            const negative = e_signed < 0;
            const e: u64 = @intCast(if (negative) -e_signed else e_signed);
            var acc = RationalVal{ .p = 1, .q = 1 };
            var overflow = false;
            var i: u64 = 0;
            while (i < e) : (i += 1) {
                acc = ratMul(acc, base_rat) catch {
                    overflow = true;
                    break;
                };
            }
            if (!overflow) {
                if (negative) {
                    if (acc.p == 0) return BuiltinError.InvalidArgument;
                    return makeRationalOrInt(env.allocator, acc.q, acc.p);
                }
                // Keep exact only when it isn't a plain float-representable
                // integer already handled below (avoids changing 2^10 path)
                return makeRationalOrInt(env.allocator, acc.p, acc.q);
            }
        }
    }

    // Arbitrary-precision integer powers: integer base, non-negative
    // integer exponent (results demote when they fit exactly in f64)
    if (args.items[1].* == .number and args.items[1].number == @floor(args.items[1].number) and
        args.items[1].number >= 0 and args.items[1].number <= 1_000_000 and
        (args.items[0].* == .big or (args.items[0].* == .number and
            args.items[0].number == @floor(args.items[0].number) and @abs(args.items[0].number) <= 9.0e15)))
    {
        if (bigFromExpr(args.items[0], env.allocator)) |base_m| {
            var base = base_m;
            defer base.deinit();
            var acc = BigInt.init(env.allocator) catch return BuiltinError.OutOfMemory;
            acc.pow(&base, @intFromFloat(args.items[1].number)) catch {
                acc.deinit();
                return BuiltinError.OutOfMemory;
            };
            return makeBigResult(env.allocator, &acc);
        }
    }

    // If both arguments are numbers, compute the power
    if (numericF64(args.items[0]) != null and args.items[1].* == .number and args.items[0].* != .list and args.items[0].* != .big) {
        const base = args.items[0].number;
        const exp = args.items[1].number;
        // Negative base with non-integer exponent: return the principal
        // complex value instead of NaN
        if (base < 0 and exp != @floor(exp)) {
            const r = std.math.pow(f64, -base, exp);
            const theta = std.math.pi * exp;
            return makeComplexOrReal(env, r * @cos(theta), r * @sin(theta));
        }
        const result_val = std.math.pow(f64, base, exp);
        if (std.math.isNan(result_val)) return BuiltinError.Undefined;
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = result_val };
        return result;
    }

    // Rational exponent (e.g. (^ -8 1/3)): evaluate as float, with the
    // principal complex value for negative bases
    if (args.items[1].* == .list) {
        if (asRational(args.items[1])) |er| {
            if (numericF64(args.items[0])) |base| {
                const exp = @as(f64, @floatFromInt(er.p)) / @as(f64, @floatFromInt(er.q));
                if (base < 0 and exp != @floor(exp)) {
                    const mag = std.math.pow(f64, -base, exp);
                    const theta = std.math.pi * exp;
                    return makeComplexOrReal(env, mag * @cos(theta), mag * @sin(theta));
                }
                const val = std.math.pow(f64, base, exp);
                if (std.math.isNan(val)) return BuiltinError.Undefined;
                const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                result.* = .{ .number = val };
                return result;
            }
        }
    }

    // Rational base with a non-integer (or huge) exponent: float fallback
    if (args.items[1].* == .number and args.items[0].* == .list) {
        if (asRational(args.items[0])) |r| {
            const base = @as(f64, @floatFromInt(r.p)) / @as(f64, @floatFromInt(r.q));
            const exp = args.items[1].number;
            if (base < 0 and exp != @floor(exp)) {
                const mag = std.math.pow(f64, -base, exp);
                const theta = std.math.pi * exp;
                return makeComplexOrReal(env, mag * @cos(theta), mag * @sin(theta));
            }
            const val = std.math.pow(f64, base, exp);
            if (std.math.isNan(val)) return BuiltinError.Undefined;
            const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            result.* = .{ .number = val };
            return result;
        }
    }

    // Complex base with numeric exponent: principal value via polar form
    if (args.items[1].* == .number) {
        if (asComplex(args.items[0])) |c| {
            const exp = args.items[1].number;
            const r = @sqrt(c.re * c.re + c.im * c.im);
            if (r == 0) {
                if (exp <= 0) return BuiltinError.InvalidArgument;
                const zero = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                zero.* = .{ .number = 0 };
                return zero;
            }
            const theta = std.math.atan2(c.im, c.re);
            const new_r = std.math.pow(f64, r, exp);
            const new_theta = theta * exp;
            var re = new_r * @cos(new_theta);
            var im = new_r * @sin(new_theta);
            if (@abs(re) < 1e-12) re = 0;
            if (@abs(im) < 1e-12) im = 0;
            return makeComplexOrReal(env, re, im);
        }
    }

    // Otherwise, create a symbolic expression (copy args since evaluator owns them)
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "^" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    for (args.items) |arg| {
        const copy = symbolic.copyExpr(arg, env.allocator) catch return BuiltinError.OutOfMemory;
        list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    }
    const expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    expr.* = .{ .list = list };
    return expr;
}

pub fn builtin_simplify(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    const simplified = symbolic.simplify(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    // Assumption-aware pass: sqrt(x^2) -> x when x is assumed positive
    const with_assumptions = applyAssumptionRules(simplified, env) catch {
        return simplified;
    };
    simplified.deinit(env.allocator);
    env.allocator.destroy(simplified);
    return with_assumptions;
}

/// Rewrites (^ (^ x 2) 0.5) (and sqrt-of-even-power forms) to x when the
/// symbol x carries a `positive` assumption in the environment.
fn applyAssumptionRules(expr: *const Expr, env: *Env) BuiltinError!*Expr {
    switch (expr.*) {
        .number, .big, .symbol, .owned_symbol, .string, .lambda, .dict => {
            return symbolic.copyExpr(expr, env.allocator) catch return BuiltinError.OutOfMemory;
        },
        .list => |lst| {
            // Match (^ (^ sym 2) 0.5)
            if (lst.items.len == 3 and lst.items[0].* == .symbol and
                std.mem.eql(u8, lst.items[0].symbol, "^") and
                lst.items[2].* == .number and lst.items[2].number == 0.5)
            {
                const inner = lst.items[1];
                if (inner.* == .list and inner.list.items.len == 3 and
                    inner.list.items[0].* == .symbol and std.mem.eql(u8, inner.list.items[0].symbol, "^") and
                    inner.list.items[2].* == .number and inner.list.items[2].number == 2 and
                    inner.list.items[1].* == .symbol)
                {
                    const sym = inner.list.items[1].symbol;
                    if (env.isPositive(sym)) {
                        return symbolic.copyExpr(inner.list.items[1], env.allocator) catch return BuiltinError.OutOfMemory;
                    }
                }
            }

            var new_list: std.ArrayList(*Expr) = .empty;
            errdefer {
                for (new_list.items) |item| {
                    item.deinit(env.allocator);
                    env.allocator.destroy(item);
                }
                new_list.deinit(env.allocator);
            }
            for (lst.items) |item| {
                const processed = try applyAssumptionRules(item, env);
                new_list.append(env.allocator, processed) catch return BuiltinError.OutOfMemory;
            }
            const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            result.* = .{ .list = new_list };
            return result;
        },
    }
}

pub fn builtin_evalf(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (evalf expr) or (N expr) - numerically evaluate expression
    // Replaces symbolic constants (pi, e, inf) with their numeric values,
    // then re-evaluates so complex/vector arithmetic also folds numerically.
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    const substituted = evalfExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    defer {
        substituted.deinit(env.allocator);
        env.allocator.destroy(substituted);
    }
    return eval(substituted, env) catch return BuiltinError.EvaluationError;
}

fn evalfExpr(expr: *const Expr, allocator: std.mem.Allocator) BuiltinError!*Expr {
    switch (expr.*) {
        .string, .dict => {
            return symbolic.copyExpr(expr, allocator) catch return BuiltinError.OutOfMemory;
        },
        .big => |b| {
            const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            result.* = .{ .number = b.toConst().toFloat(f64, .nearest_even)[0] };
            return result;
        },
        .number => {
            const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            result.* = .{ .number = expr.number };
            return result;
        },
        .symbol, .owned_symbol => |s| {
            // Replace symbolic constants with numeric values
            if (std.mem.eql(u8, s, "pi")) {
                const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                result.* = .{ .number = std.math.pi };
                return result;
            } else if (std.mem.eql(u8, s, "e")) {
                const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                result.* = .{ .number = std.math.e };
                return result;
            } else if (std.mem.eql(u8, s, "inf") or std.mem.eql(u8, s, "infinity")) {
                const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                result.* = .{ .number = std.math.inf(f64) };
                return result;
            } else if (std.mem.eql(u8, s, "-inf") or std.mem.eql(u8, s, "-infinity")) {
                const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                result.* = .{ .number = -std.math.inf(f64) };
                return result;
            }
            // Unknown symbol - keep as-is
            return symbolic.copyExpr(expr, allocator) catch return BuiltinError.OutOfMemory;
        },
        .lambda => {
            return symbolic.copyExpr(expr, allocator) catch return BuiltinError.OutOfMemory;
        },
        .list => |lst| {
            if (lst.items.len == 0) {
                return symbolic.copyExpr(expr, allocator) catch return BuiltinError.OutOfMemory;
            }

            // Exact rationals evaluate to their float value
            if (asRational(expr)) |r| {
                if (expr.list.items[0].* == .symbol and std.mem.eql(u8, expr.list.items[0].symbol, "rational")) {
                    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                    result.* = .{ .number = @as(f64, @floatFromInt(r.p)) / @as(f64, @floatFromInt(r.q)) };
                    return result;
                }
            }

            // Recursively evaluate all items
            var new_list: std.ArrayList(*Expr) = .empty;
            errdefer {
                for (new_list.items) |item| {
                    item.deinit(allocator);
                    allocator.destroy(item);
                }
                new_list.deinit(allocator);
            }

            for (lst.items) |item| {
                const evaled = try evalfExpr(item, allocator);
                new_list.append(allocator, evaled) catch return BuiltinError.OutOfMemory;
            }

            // If we have an operator and all args are numbers, try to evaluate
            if (new_list.items.len >= 2 and new_list.items[0].* == .symbol) {
                const op = new_list.items[0].symbol;
                var all_numeric = true;
                for (new_list.items[1..]) |arg| {
                    if (arg.* != .number) {
                        all_numeric = false;
                        break;
                    }
                }

                if (all_numeric) {
                    // Try numeric evaluation of common functions
                    if (new_list.items.len == 2) {
                        const x = new_list.items[1].number;
                        var result_val: ?f64 = null;

                        if (std.mem.eql(u8, op, "-")) {
                            // Unary minus
                            result_val = -x;
                        } else if (std.mem.eql(u8, op, "sin")) {
                            result_val = @sin(x);
                        } else if (std.mem.eql(u8, op, "cos")) {
                            result_val = @cos(x);
                        } else if (std.mem.eql(u8, op, "tan")) {
                            result_val = @tan(x);
                        } else if (std.mem.eql(u8, op, "exp")) {
                            result_val = @exp(x);
                        } else if (std.mem.eql(u8, op, "ln") or std.mem.eql(u8, op, "log")) {
                            result_val = @log(x);
                        } else if (std.mem.eql(u8, op, "sqrt")) {
                            result_val = @sqrt(x);
                        } else if (std.mem.eql(u8, op, "asin")) {
                            result_val = std.math.asin(x);
                        } else if (std.mem.eql(u8, op, "acos")) {
                            result_val = std.math.acos(x);
                        } else if (std.mem.eql(u8, op, "atan")) {
                            result_val = std.math.atan(x);
                        } else if (std.mem.eql(u8, op, "sinh")) {
                            result_val = std.math.sinh(x);
                        } else if (std.mem.eql(u8, op, "cosh")) {
                            result_val = std.math.cosh(x);
                        } else if (std.mem.eql(u8, op, "tanh")) {
                            result_val = std.math.tanh(x);
                        }

                        if (result_val) |val| {
                            for (new_list.items) |item| {
                                item.deinit(allocator);
                                allocator.destroy(item);
                            }
                            new_list.deinit(allocator);
                            const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                            result.* = .{ .number = val };
                            return result;
                        }
                    } else if (new_list.items.len == 3) {
                        const a = new_list.items[1].number;
                        const b = new_list.items[2].number;
                        var result_val: ?f64 = null;

                        if (std.mem.eql(u8, op, "+")) {
                            result_val = a + b;
                        } else if (std.mem.eql(u8, op, "-")) {
                            result_val = a - b;
                        } else if (std.mem.eql(u8, op, "*")) {
                            result_val = a * b;
                        } else if (std.mem.eql(u8, op, "/")) {
                            result_val = a / b;
                        } else if (std.mem.eql(u8, op, "^") or std.mem.eql(u8, op, "pow")) {
                            result_val = std.math.pow(f64, a, b);
                        } else if (std.mem.eql(u8, op, "atan2")) {
                            result_val = std.math.atan2(a, b);
                        }

                        if (result_val) |val| {
                            for (new_list.items) |item| {
                                item.deinit(allocator);
                                allocator.destroy(item);
                            }
                            new_list.deinit(allocator);
                            const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                            result.* = .{ .number = val };
                            return result;
                        }
                    }
                }
            }

            const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            result.* = .{ .list = new_list };
            return result;
        },
    }
}

pub fn builtin_diff(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (diff expr var) - first derivative
    // (diff expr var n) - nth derivative
    if (args.items.len != 2 and args.items.len != 3) return BuiltinError.InvalidArgument;
    if (args.items[1].* != .symbol) return BuiltinError.InvalidArgument;

    var order: usize = 1;
    if (args.items.len == 3) {
        if (args.items[2].* != .number) return BuiltinError.InvalidArgument;
        const n = args.items[2].number;
        if (n < 0 or n != @floor(n) or n > 10) return BuiltinError.InvalidArgument;
        order = @intFromFloat(n);
    }

    if (order == 0) {
        return symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    }

    // Apply diff repeatedly
    var current = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    for (0..order) |_| {
        const next = symbolic.diff(current, args.items[1].symbol, env.allocator) catch {
            current.deinit(env.allocator);
            env.allocator.destroy(current);
            return BuiltinError.OutOfMemory;
        };
        current.deinit(env.allocator);
        env.allocator.destroy(current);
        current = next;
    }
    return current;
}

pub fn builtin_integrate(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (integrate expr var) - indefinite integral
    // (integrate expr var a b) - definite integral from a to b
    if (args.items.len != 2 and args.items.len != 4) return BuiltinError.InvalidArgument;
    if (args.items[1].* != .symbol) return BuiltinError.InvalidArgument;

    const var_name = args.items[1].symbol;

    // Compute indefinite integral (antiderivative)
    const antiderivative = symbolic.integrate(args.items[0], var_name, env.allocator) catch return BuiltinError.OutOfMemory;

    if (args.items.len == 2) {
        // Indefinite integral - return antiderivative
        return antiderivative;
    }

    // Definite integral: substitute upper and lower bounds, then subtract
    // F(b) - F(a)
    const a = args.items[2];
    const b = args.items[3];

    // F(b) - substitute var with b
    const f_b = symbolic.substitute(antiderivative, var_name, b, env.allocator) catch {
        antiderivative.deinit(env.allocator);
        env.allocator.destroy(antiderivative);
        return BuiltinError.OutOfMemory;
    };
    const f_b_simplified = symbolic.simplify(f_b, env.allocator) catch {
        f_b.deinit(env.allocator);
        env.allocator.destroy(f_b);
        antiderivative.deinit(env.allocator);
        env.allocator.destroy(antiderivative);
        return BuiltinError.OutOfMemory;
    };
    f_b.deinit(env.allocator);
    env.allocator.destroy(f_b);

    // F(a) - substitute var with a
    const f_a = symbolic.substitute(antiderivative, var_name, a, env.allocator) catch {
        f_b_simplified.deinit(env.allocator);
        env.allocator.destroy(f_b_simplified);
        antiderivative.deinit(env.allocator);
        env.allocator.destroy(antiderivative);
        return BuiltinError.OutOfMemory;
    };
    const f_a_simplified = symbolic.simplify(f_a, env.allocator) catch {
        f_a.deinit(env.allocator);
        env.allocator.destroy(f_a);
        f_b_simplified.deinit(env.allocator);
        env.allocator.destroy(f_b_simplified);
        antiderivative.deinit(env.allocator);
        env.allocator.destroy(antiderivative);
        return BuiltinError.OutOfMemory;
    };
    f_a.deinit(env.allocator);
    env.allocator.destroy(f_a);

    // Free antiderivative
    antiderivative.deinit(env.allocator);
    env.allocator.destroy(antiderivative);

    // F(b) - F(a)
    const diff = symbolic.makeBinOp(env.allocator, "-", f_b_simplified, f_a_simplified) catch return BuiltinError.OutOfMemory;
    const result = symbolic.simplify(diff, env.allocator) catch {
        diff.deinit(env.allocator);
        env.allocator.destroy(diff);
        return BuiltinError.OutOfMemory;
    };
    diff.deinit(env.allocator);
    env.allocator.destroy(diff);

    // Symbolic bounds like pi leave residues such as (cos pi): fold them
    // numerically so definite integrals return a value
    if (result.* != .number) {
        const numeric = evalfExpr(result, env.allocator) catch return BuiltinError.OutOfMemory;
        if (numeric.* == .number) {
            result.deinit(env.allocator);
            env.allocator.destroy(result);
            // Snap float noise from constant folding (e.g. cos pi)
            if (@abs(numeric.number - @round(numeric.number)) < 1e-9) {
                numeric.number = @round(numeric.number);
            }
            return numeric;
        }
        numeric.deinit(env.allocator);
        env.allocator.destroy(numeric);
    }

    return result;
}

// ============================================================================
// Vector Calculus Functions
// ============================================================================

pub fn builtin_gradient(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (gradient f (vector x y z)) - computes gradient of scalar function f
    // Returns (vector df/dx df/dy df/dz)
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const f = args.items[0];
    const vars_arg = args.items[1];

    if (vars_arg.* != .list) return BuiltinError.InvalidArgument;

    const vars_list = vars_arg.list.items;
    var var_start: usize = 0;
    if (vars_list.len > 0 and vars_list[0].* == .symbol and std.mem.eql(u8, vars_list[0].symbol, "vector")) {
        var_start = 1;
    }
    const vars = vars_list[var_start..];

    if (vars.len == 0) return BuiltinError.InvalidArgument;

    // Build result vector
    var result_list: std.ArrayList(*Expr) = .empty;
    const vec_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    vec_sym.* = .{ .symbol = "vector" };
    result_list.append(env.allocator, vec_sym) catch return BuiltinError.OutOfMemory;

    for (vars) |v| {
        if (v.* != .symbol) return BuiltinError.InvalidArgument;
        const partial = symbolic.diff(f, v.symbol, env.allocator) catch return BuiltinError.OutOfMemory;
        result_list.append(env.allocator, partial) catch return BuiltinError.OutOfMemory;
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_divergence(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (divergence F (vector x y z)) - computes divergence of vector field F = (Fx, Fy, Fz)
    // Returns dFx/dx + dFy/dy + dFz/dz
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const F_arg = args.items[0];
    const vars_arg = args.items[1];

    if (F_arg.* != .list or vars_arg.* != .list) return BuiltinError.InvalidArgument;

    const F_list = F_arg.list.items;
    const vars_list = vars_arg.list.items;

    // Skip "vector" symbol if present
    var F_start: usize = 0;
    var var_start: usize = 0;
    if (F_list.len > 0 and F_list[0].* == .symbol and std.mem.eql(u8, F_list[0].symbol, "vector")) {
        F_start = 1;
    }
    if (vars_list.len > 0 and vars_list[0].* == .symbol and std.mem.eql(u8, vars_list[0].symbol, "vector")) {
        var_start = 1;
    }

    const F = F_list[F_start..];
    const vars = vars_list[var_start..];

    if (F.len != vars.len or F.len == 0) return BuiltinError.InvalidArgument;

    // Compute sum of partial derivatives: dF_i/dx_i
    var terms: std.ArrayList(*Expr) = .empty;
    defer {
        for (terms.items) |item| {
            item.deinit(env.allocator);
            env.allocator.destroy(item);
        }
        terms.deinit(env.allocator);
    }

    for (F, vars) |Fi, vi| {
        if (vi.* != .symbol) return BuiltinError.InvalidArgument;
        const partial = symbolic.diff(Fi, vi.symbol, env.allocator) catch return BuiltinError.OutOfMemory;
        terms.append(env.allocator, partial) catch return BuiltinError.OutOfMemory;
    }

    // Build sum expression
    if (terms.items.len == 1) {
        const result = symbolic.copyExpr(terms.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
        return result;
    }

    var sum_list: std.ArrayList(*Expr) = .empty;
    const plus_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    plus_sym.* = .{ .symbol = "+" };
    sum_list.append(env.allocator, plus_sym) catch return BuiltinError.OutOfMemory;

    for (terms.items) |term| {
        const copy = symbolic.copyExpr(term, env.allocator) catch return BuiltinError.OutOfMemory;
        sum_list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    }

    const sum_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    sum_expr.* = .{ .list = sum_list };

    const result = symbolic.simplify(sum_expr, env.allocator) catch {
        sum_expr.deinit(env.allocator);
        env.allocator.destroy(sum_expr);
        return BuiltinError.OutOfMemory;
    };
    sum_expr.deinit(env.allocator);
    env.allocator.destroy(sum_expr);

    return result;
}

pub fn builtin_curl(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (curl F (vector x y z)) - computes curl of 3D vector field F = (Fx, Fy, Fz)
    // Returns (dFz/dy - dFy/dz, dFx/dz - dFz/dx, dFy/dx - dFx/dy)
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const F_arg = args.items[0];
    const vars_arg = args.items[1];

    if (F_arg.* != .list or vars_arg.* != .list) return BuiltinError.InvalidArgument;

    const F_list = F_arg.list.items;
    const vars_list = vars_arg.list.items;

    // Skip "vector" symbol if present
    var F_start: usize = 0;
    var var_start: usize = 0;
    if (F_list.len > 0 and F_list[0].* == .symbol and std.mem.eql(u8, F_list[0].symbol, "vector")) {
        F_start = 1;
    }
    if (vars_list.len > 0 and vars_list[0].* == .symbol and std.mem.eql(u8, vars_list[0].symbol, "vector")) {
        var_start = 1;
    }

    const F = F_list[F_start..];
    const vars = vars_list[var_start..];

    // Curl requires exactly 3 components
    if (F.len != 3 or vars.len != 3) return BuiltinError.InvalidArgument;

    for (vars) |v| {
        if (v.* != .symbol) return BuiltinError.InvalidArgument;
    }

    const Fx = F[0];
    const Fy = F[1];
    const Fz = F[2];
    const x = vars[0].symbol;
    const y = vars[1].symbol;
    const z = vars[2].symbol;

    // curl_x = dFz/dy - dFy/dz
    const dFz_dy = symbolic.diff(Fz, y, env.allocator) catch return BuiltinError.OutOfMemory;
    const dFy_dz = symbolic.diff(Fy, z, env.allocator) catch return BuiltinError.OutOfMemory;
    const curl_x = symbolic.makeBinOp(env.allocator, "-", dFz_dy, dFy_dz) catch return BuiltinError.OutOfMemory;
    const curl_x_simp = symbolic.simplify(curl_x, env.allocator) catch return BuiltinError.OutOfMemory;
    curl_x.deinit(env.allocator);
    env.allocator.destroy(curl_x);

    // curl_y = dFx/dz - dFz/dx
    const dFx_dz = symbolic.diff(Fx, z, env.allocator) catch return BuiltinError.OutOfMemory;
    const dFz_dx = symbolic.diff(Fz, x, env.allocator) catch return BuiltinError.OutOfMemory;
    const curl_y = symbolic.makeBinOp(env.allocator, "-", dFx_dz, dFz_dx) catch return BuiltinError.OutOfMemory;
    const curl_y_simp = symbolic.simplify(curl_y, env.allocator) catch return BuiltinError.OutOfMemory;
    curl_y.deinit(env.allocator);
    env.allocator.destroy(curl_y);

    // curl_z = dFy/dx - dFx/dy
    const dFy_dx = symbolic.diff(Fy, x, env.allocator) catch return BuiltinError.OutOfMemory;
    const dFx_dy = symbolic.diff(Fx, y, env.allocator) catch return BuiltinError.OutOfMemory;
    const curl_z = symbolic.makeBinOp(env.allocator, "-", dFy_dx, dFx_dy) catch return BuiltinError.OutOfMemory;
    const curl_z_simp = symbolic.simplify(curl_z, env.allocator) catch return BuiltinError.OutOfMemory;
    curl_z.deinit(env.allocator);
    env.allocator.destroy(curl_z);

    // Build result vector
    var result_list: std.ArrayList(*Expr) = .empty;
    const vec_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    vec_sym.* = .{ .symbol = "vector" };
    result_list.append(env.allocator, vec_sym) catch return BuiltinError.OutOfMemory;
    result_list.append(env.allocator, curl_x_simp) catch return BuiltinError.OutOfMemory;
    result_list.append(env.allocator, curl_y_simp) catch return BuiltinError.OutOfMemory;
    result_list.append(env.allocator, curl_z_simp) catch return BuiltinError.OutOfMemory;

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_laplacian(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (laplacian f (vector x y z)) - computes Laplacian of scalar function f
    // Returns d²f/dx² + d²f/dy² + d²f/dz²
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const f = args.items[0];
    const vars_arg = args.items[1];

    if (vars_arg.* != .list) return BuiltinError.InvalidArgument;

    const vars_list = vars_arg.list.items;
    var var_start: usize = 0;
    if (vars_list.len > 0 and vars_list[0].* == .symbol and std.mem.eql(u8, vars_list[0].symbol, "vector")) {
        var_start = 1;
    }
    const vars = vars_list[var_start..];

    if (vars.len == 0) return BuiltinError.InvalidArgument;

    // Compute sum of second partial derivatives: d²f/dx_i²
    var terms: std.ArrayList(*Expr) = .empty;
    defer {
        for (terms.items) |item| {
            item.deinit(env.allocator);
            env.allocator.destroy(item);
        }
        terms.deinit(env.allocator);
    }

    for (vars) |v| {
        if (v.* != .symbol) return BuiltinError.InvalidArgument;
        // First derivative
        const first = symbolic.diff(f, v.symbol, env.allocator) catch return BuiltinError.OutOfMemory;
        defer {
            first.deinit(env.allocator);
            env.allocator.destroy(first);
        }
        // Second derivative
        const second = symbolic.diff(first, v.symbol, env.allocator) catch return BuiltinError.OutOfMemory;
        terms.append(env.allocator, second) catch return BuiltinError.OutOfMemory;
    }

    // Build sum expression
    if (terms.items.len == 1) {
        const result = symbolic.copyExpr(terms.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
        return result;
    }

    var sum_list: std.ArrayList(*Expr) = .empty;
    const plus_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    plus_sym.* = .{ .symbol = "+" };
    sum_list.append(env.allocator, plus_sym) catch return BuiltinError.OutOfMemory;

    for (terms.items) |term| {
        const copy = symbolic.copyExpr(term, env.allocator) catch return BuiltinError.OutOfMemory;
        sum_list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    }

    const sum_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    sum_expr.* = .{ .list = sum_list };

    const result = symbolic.simplify(sum_expr, env.allocator) catch {
        sum_expr.deinit(env.allocator);
        env.allocator.destroy(sum_expr);
        return BuiltinError.OutOfMemory;
    };
    sum_expr.deinit(env.allocator);
    env.allocator.destroy(sum_expr);

    return result;
}

pub fn builtin_expand(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    return symbolic.expand(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
}

// ============================================================================
// Statistics Functions
// ============================================================================

pub fn builtin_mean(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (mean a b c ...) or (mean (vector a b c)) - arithmetic mean
    if (args.items.len == 0) return BuiltinError.InvalidArgument;

    var values: std.ArrayListAligned(f64, null) = .empty;
    defer values.deinit(env.allocator);

    // Check if single argument is a vector
    if (args.items.len == 1 and args.items[0].* == .list) {
        const lst = args.items[0].list.items;
        var start: usize = 0;
        if (lst.len > 0 and lst[0].* == .symbol and std.mem.eql(u8, lst[0].symbol, "vector")) {
            start = 1;
        }
        for (lst[start..]) |item| {
            if (item.* != .number) return BuiltinError.InvalidArgument;
            values.append(env.allocator, item.number) catch return BuiltinError.OutOfMemory;
        }
    } else {
        for (args.items) |arg| {
            if (arg.* != .number) return BuiltinError.InvalidArgument;
            values.append(env.allocator, arg.number) catch return BuiltinError.OutOfMemory;
        }
    }

    if (values.items.len == 0) return BuiltinError.InvalidArgument;

    var sum: f64 = 0;
    for (values.items) |v| {
        sum += v;
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = sum / @as(f64, @floatFromInt(values.items.len)) };
    return result;
}

pub fn builtin_variance(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (variance a b c ...) or (variance (vector a b c)) - population variance
    if (args.items.len == 0) return BuiltinError.InvalidArgument;

    var values: std.ArrayListAligned(f64, null) = .empty;
    defer values.deinit(env.allocator);

    // Check if single argument is a vector
    if (args.items.len == 1 and args.items[0].* == .list) {
        const lst = args.items[0].list.items;
        var start: usize = 0;
        if (lst.len > 0 and lst[0].* == .symbol and std.mem.eql(u8, lst[0].symbol, "vector")) {
            start = 1;
        }
        for (lst[start..]) |item| {
            if (item.* != .number) return BuiltinError.InvalidArgument;
            values.append(env.allocator, item.number) catch return BuiltinError.OutOfMemory;
        }
    } else {
        for (args.items) |arg| {
            if (arg.* != .number) return BuiltinError.InvalidArgument;
            values.append(env.allocator, arg.number) catch return BuiltinError.OutOfMemory;
        }
    }

    if (values.items.len == 0) return BuiltinError.InvalidArgument;

    // Compute mean
    var sum: f64 = 0;
    for (values.items) |v| {
        sum += v;
    }
    const mean = sum / @as(f64, @floatFromInt(values.items.len));

    // Compute variance: sum((x - mean)^2) / n
    var variance_sum: f64 = 0;
    for (values.items) |v| {
        const diff = v - mean;
        variance_sum += diff * diff;
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = variance_sum / @as(f64, @floatFromInt(values.items.len)) };
    return result;
}

pub fn builtin_stddev(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (stddev a b c ...) - population standard deviation (sqrt of variance)
    if (args.items.len == 0) return BuiltinError.InvalidArgument;

    var values: std.ArrayListAligned(f64, null) = .empty;
    defer values.deinit(env.allocator);

    // Check if single argument is a vector
    if (args.items.len == 1 and args.items[0].* == .list) {
        const lst = args.items[0].list.items;
        var start: usize = 0;
        if (lst.len > 0 and lst[0].* == .symbol and std.mem.eql(u8, lst[0].symbol, "vector")) {
            start = 1;
        }
        for (lst[start..]) |item| {
            if (item.* != .number) return BuiltinError.InvalidArgument;
            values.append(env.allocator, item.number) catch return BuiltinError.OutOfMemory;
        }
    } else {
        for (args.items) |arg| {
            if (arg.* != .number) return BuiltinError.InvalidArgument;
            values.append(env.allocator, arg.number) catch return BuiltinError.OutOfMemory;
        }
    }

    if (values.items.len == 0) return BuiltinError.InvalidArgument;

    // Compute mean
    var sum: f64 = 0;
    for (values.items) |v| {
        sum += v;
    }
    const mean = sum / @as(f64, @floatFromInt(values.items.len));

    // Compute variance
    var variance_sum: f64 = 0;
    for (values.items) |v| {
        const diff = v - mean;
        variance_sum += diff * diff;
    }
    const variance = variance_sum / @as(f64, @floatFromInt(values.items.len));

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = @sqrt(variance) };
    return result;
}

pub fn builtin_median(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (median a b c ...) - median value
    if (args.items.len == 0) return BuiltinError.InvalidArgument;

    var values: std.ArrayListAligned(f64, null) = .empty;
    defer values.deinit(env.allocator);

    // Check if single argument is a vector
    if (args.items.len == 1 and args.items[0].* == .list) {
        const lst = args.items[0].list.items;
        var start: usize = 0;
        if (lst.len > 0 and lst[0].* == .symbol and std.mem.eql(u8, lst[0].symbol, "vector")) {
            start = 1;
        }
        for (lst[start..]) |item| {
            if (item.* != .number) return BuiltinError.InvalidArgument;
            values.append(env.allocator, item.number) catch return BuiltinError.OutOfMemory;
        }
    } else {
        for (args.items) |arg| {
            if (arg.* != .number) return BuiltinError.InvalidArgument;
            values.append(env.allocator, arg.number) catch return BuiltinError.OutOfMemory;
        }
    }

    if (values.items.len == 0) return BuiltinError.InvalidArgument;

    // Sort values
    std.mem.sort(f64, values.items, {}, std.sort.asc(f64));

    const n = values.items.len;
    const median = if (n % 2 == 1)
        values.items[n / 2]
    else
        (values.items[n / 2 - 1] + values.items[n / 2]) / 2.0;

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = median };
    return result;
}

pub fn builtin_min(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (min a b c ...) - minimum value
    if (args.items.len == 0) return BuiltinError.InvalidArgument;

    var values: std.ArrayListAligned(f64, null) = .empty;
    defer values.deinit(env.allocator);

    // Check if single argument is a vector
    if (args.items.len == 1 and args.items[0].* == .list) {
        const lst = args.items[0].list.items;
        var start: usize = 0;
        if (lst.len > 0 and lst[0].* == .symbol and std.mem.eql(u8, lst[0].symbol, "vector")) {
            start = 1;
        }
        for (lst[start..]) |item| {
            if (item.* != .number) return BuiltinError.InvalidArgument;
            values.append(env.allocator, item.number) catch return BuiltinError.OutOfMemory;
        }
    } else {
        for (args.items) |arg| {
            if (arg.* != .number) return BuiltinError.InvalidArgument;
            values.append(env.allocator, arg.number) catch return BuiltinError.OutOfMemory;
        }
    }

    if (values.items.len == 0) return BuiltinError.InvalidArgument;

    var min_val = values.items[0];
    for (values.items[1..]) |v| {
        if (v < min_val) min_val = v;
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = min_val };
    return result;
}

pub fn builtin_max(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (max a b c ...) - maximum value
    if (args.items.len == 0) return BuiltinError.InvalidArgument;

    var values: std.ArrayListAligned(f64, null) = .empty;
    defer values.deinit(env.allocator);

    // Check if single argument is a vector
    if (args.items.len == 1 and args.items[0].* == .list) {
        const lst = args.items[0].list.items;
        var start: usize = 0;
        if (lst.len > 0 and lst[0].* == .symbol and std.mem.eql(u8, lst[0].symbol, "vector")) {
            start = 1;
        }
        for (lst[start..]) |item| {
            if (item.* != .number) return BuiltinError.InvalidArgument;
            values.append(env.allocator, item.number) catch return BuiltinError.OutOfMemory;
        }
    } else {
        for (args.items) |arg| {
            if (arg.* != .number) return BuiltinError.InvalidArgument;
            values.append(env.allocator, arg.number) catch return BuiltinError.OutOfMemory;
        }
    }

    if (values.items.len == 0) return BuiltinError.InvalidArgument;

    var max_val = values.items[0];
    for (values.items[1..]) |v| {
        if (v > max_val) max_val = v;
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = max_val };
    return result;
}

// ============================================================================
// Trigonometric Functions
// ============================================================================

pub fn builtin_sin(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    // If argument is a number, compute sin
    if (numericF64(args.items[0])) |arg_value| {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = @sin(arg_value) };
        return result;
    }

    // Otherwise, create a symbolic expression
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "sin" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_cos(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    // If argument is a number, compute cos
    if (numericF64(args.items[0])) |arg_value| {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = @cos(arg_value) };
        return result;
    }

    // Otherwise, create a symbolic expression
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "cos" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_tan(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    // If argument is a number, compute tan
    if (numericF64(args.items[0])) |arg_value| {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = @tan(arg_value) };
        return result;
    }

    // Otherwise, create a symbolic expression
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "tan" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

// ============================================================================
// Inverse Trigonometric Functions
// ============================================================================

pub fn builtin_asin(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    if (numericF64(args.items[0])) |arg_value| {
        const val = arg_value;
        if (val < -1 or val > 1) return BuiltinError.InvalidArgument;
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = std.math.asin(val) };
        return result;
    }

    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "asin" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_acos(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    if (numericF64(args.items[0])) |arg_value| {
        const val = arg_value;
        if (val < -1 or val > 1) return BuiltinError.InvalidArgument;
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = std.math.acos(val) };
        return result;
    }

    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "acos" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_atan(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    if (numericF64(args.items[0])) |arg_value| {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = std.math.atan(arg_value) };
        return result;
    }

    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "atan" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_atan2(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    if (args.items[0].* == .number and args.items[1].* == .number) {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = std.math.atan2(args.items[0].number, args.items[1].number) };
        return result;
    }

    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "atan2" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    for (args.items) |arg| {
        const copy = symbolic.copyExpr(arg, env.allocator) catch return BuiltinError.OutOfMemory;
        list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

// ============================================================================
// Hyperbolic Functions
// ============================================================================

pub fn builtin_sinh(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    if (numericF64(args.items[0])) |arg_value| {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = std.math.sinh(arg_value) };
        return result;
    }

    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "sinh" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_cosh(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    if (numericF64(args.items[0])) |arg_value| {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = std.math.cosh(arg_value) };
        return result;
    }

    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "cosh" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_tanh(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    if (numericF64(args.items[0])) |arg_value| {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = std.math.tanh(arg_value) };
        return result;
    }

    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "tanh" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_asinh(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    if (numericF64(args.items[0])) |arg_value| {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = std.math.asinh(arg_value) };
        return result;
    }

    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "asinh" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_acosh(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    if (numericF64(args.items[0])) |arg_value| {
        const val = arg_value;
        if (val < 1) return BuiltinError.InvalidArgument;
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = std.math.acosh(val) };
        return result;
    }

    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "acosh" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_atanh(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    if (numericF64(args.items[0])) |arg_value| {
        const val = arg_value;
        if (val <= -1 or val >= 1) return BuiltinError.InvalidArgument;
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = std.math.atanh(val) };
        return result;
    }

    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "atanh" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

// ============================================================================
// Logarithm and Exponential Functions
// ============================================================================

pub fn builtin_exp(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    // If argument is a number, compute exp
    if (numericF64(args.items[0])) |arg_value| {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = @exp(arg_value) };
        return result;
    }

    // Complex argument: e^(a+bi) = e^a (cos b + i sin b)
    if (asComplex(args.items[0])) |c| {
        const mag = @exp(c.re);
        var re = mag * @cos(c.im);
        var im = mag * @sin(c.im);
        // Snap float noise (e.g. exp(i*pi)) to exact values
        if (@abs(re) < 1e-12) re = 0;
        if (@abs(im) < 1e-12) im = 0;
        return makeComplexOrReal(env, re, im);
    }

    // Otherwise, create a symbolic expression
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "exp" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_ln(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    // If argument is a number, compute natural log
    if (numericF64(args.items[0])) |arg_value| {
        const val = arg_value;
        if (val <= 0) return BuiltinError.InvalidArgument;
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = @log(val) };
        return result;
    }

    // Otherwise, create a symbolic expression
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "ln" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_log(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // log with one argument is log base 10
    // log with two arguments is log_base(value)
    if (args.items.len == 1) {
        if (args.items[0].* == .number) {
            const val = args.items[0].number;
            if (val <= 0) return BuiltinError.InvalidArgument;
            const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            result.* = .{ .number = @log10(val) };
            return result;
        }

        // Otherwise, create a symbolic expression for log10
        var list: std.ArrayList(*Expr) = .empty;
        const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        op.* = .{ .symbol = "log" };
        list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
        const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
        list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .list = list };
        return result;
    } else if (args.items.len == 2) {
        // (log value base): logarithm of value in the given base
        if (args.items[0].* == .number and args.items[1].* == .number) {
            const val = args.items[0].number;
            const base = args.items[1].number;
            if (val <= 0 or base <= 0 or base == 1) return BuiltinError.InvalidArgument;
            const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            result.* = .{ .number = @log(val) / @log(base) };
            return result;
        }

        // Otherwise, create a symbolic expression
        var list: std.ArrayList(*Expr) = .empty;
        const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        op.* = .{ .symbol = "log" };
        list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
        for (args.items) |arg| {
            const copy = symbolic.copyExpr(arg, env.allocator) catch return BuiltinError.OutOfMemory;
            list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
        }
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .list = list };
        return result;
    }

    return BuiltinError.InvalidArgument;
}

pub fn builtin_sqrt(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    // Exact square root of a rational with perfect-square parts
    if (args.items[0].* == .list) {
        if (asRational(args.items[0])) |r| {
            if (r.p >= 0) {
                const sp = std.math.sqrt(@as(u64, @intCast(r.p)));
                const sq = std.math.sqrt(@as(u64, @intCast(r.q)));
                if (sp * sp == @as(u64, @intCast(r.p)) and sq * sq == @as(u64, @intCast(r.q))) {
                    return makeRationalOrInt(env.allocator, @intCast(sp), @intCast(sq));
                }
            }
        }
    }

    // If argument is a number, compute sqrt (negative -> imaginary result)
    if (numericF64(args.items[0])) |arg_value| {
        const val = arg_value;
        if (val < 0) {
            return makeComplexOrReal(env, 0, @sqrt(-val));
        }
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = @sqrt(val) };
        return result;
    }

    // Complex argument: principal square root
    if (asComplex(args.items[0])) |c| {
        return symbolic.complexSqrt(c.re, c.im, env.allocator) catch return BuiltinError.OutOfMemory;
    }

    // Otherwise, create (^ x 0.5) for symbolic sqrt
    const base_copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    const half = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    half.* = .{ .number = 0.5 };
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "^" };

    var list: std.ArrayList(*Expr) = .empty;
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, base_copy) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, half) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

// ============================================================================
// Substitution and Taylor Series
// ============================================================================

pub fn builtin_substitute(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (substitute expr var value) - replaces var with value in expr
    if (args.items.len != 3) return BuiltinError.InvalidArgument;
    if (args.items[1].* != .symbol) return BuiltinError.InvalidArgument;

    return symbolic.substitute(args.items[0], args.items[1].symbol, args.items[2], env.allocator) catch return BuiltinError.OutOfMemory;
}

pub fn builtin_taylor(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (taylor expr var point order) - computes Taylor series of expr around point
    if (args.items.len != 4) return BuiltinError.InvalidArgument;
    if (args.items[1].* != .symbol) return BuiltinError.InvalidArgument;
    if (args.items[2].* != .number) return BuiltinError.InvalidArgument;
    if (args.items[3].* != .number) return BuiltinError.InvalidArgument;

    const order_f = args.items[3].number;
    if (order_f < 0 or order_f != @floor(order_f) or order_f > 20) {
        return BuiltinError.InvalidArgument;
    }
    const order: usize = @intFromFloat(order_f);

    return symbolic.taylor(args.items[0], args.items[1].symbol, args.items[2].number, order, env.allocator) catch |err| switch (err) {
        error.Undefined => return BuiltinError.Undefined,
        else => return BuiltinError.OutOfMemory,
    };
}

pub fn builtin_solve(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (solve expr var) - solves expr = 0 for var
    if (args.items.len != 2) return BuiltinError.InvalidArgument;
    if (args.items[1].* != .symbol) return BuiltinError.InvalidArgument;

    return symbolic.solve(args.items[0], args.items[1].symbol, env.allocator) catch return BuiltinError.OutOfMemory;
}

pub fn builtin_factor(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (factor expr var) - factors a polynomial expression
    if (args.items.len != 2) return BuiltinError.InvalidArgument;
    if (args.items[1].* != .symbol) return BuiltinError.InvalidArgument;

    return symbolic.factor(args.items[0], args.items[1].symbol, env.allocator) catch return BuiltinError.OutOfMemory;
}

pub fn builtin_partial_fractions(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (partial-fractions expr var) - decomposes a rational function into partial fractions
    if (args.items.len != 2) return BuiltinError.InvalidArgument;
    if (args.items[1].* != .symbol) return BuiltinError.InvalidArgument;

    return symbolic.partialFractions(args.items[0], args.items[1].symbol, env.allocator) catch return BuiltinError.OutOfMemory;
}

pub fn builtin_collect(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (collect expr var) - collects like terms with respect to a variable
    if (args.items.len != 2) return BuiltinError.InvalidArgument;
    if (args.items[1].* != .symbol) return BuiltinError.InvalidArgument;

    return symbolic.collect(args.items[0], args.items[1].symbol, env.allocator) catch return BuiltinError.OutOfMemory;
}

// ============================================================================
// Complex Number Functions
// ============================================================================

pub fn builtin_complex(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (complex real imag) - creates a complex number
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    if (args.items[0].* == .number and args.items[1].* == .number) {
        return symbolic.makeComplex(env.allocator, args.items[0].number, args.items[1].number) catch return BuiltinError.OutOfMemory;
    }

    // Symbolic parts (e.g. (complex 0 pi)) stay inert so evalf can resolve
    // them later
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "complex" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    for (args.items) |arg| {
        const copy = symbolic.copyExpr(arg, env.allocator) catch return BuiltinError.OutOfMemory;
        list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_real(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (real z) - gets the real part of z
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    if (symbolic.getReal(args.items[0])) |r| {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = r };
        return result;
    }
    return BuiltinError.InvalidArgument;
}

pub fn builtin_imag(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (imag z) - gets the imaginary part of z
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    if (symbolic.getImag(args.items[0])) |i| {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = i };
        return result;
    }
    return BuiltinError.InvalidArgument;
}

pub fn builtin_conj(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (conj z) - complex conjugate
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const real = symbolic.getReal(args.items[0]) orelse return BuiltinError.InvalidArgument;
    const imag = symbolic.getImag(args.items[0]) orelse return BuiltinError.InvalidArgument;

    return symbolic.makeComplex(env.allocator, real, -imag) catch return BuiltinError.OutOfMemory;
}

pub fn builtin_abs_complex(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (magnitude z) - complex magnitude |z|
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const real = symbolic.getReal(args.items[0]) orelse return BuiltinError.InvalidArgument;
    const imag = symbolic.getImag(args.items[0]) orelse return BuiltinError.InvalidArgument;

    const magnitude = @sqrt(real * real + imag * imag);
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = magnitude };
    return result;
}

pub fn builtin_arg(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (arg z) - complex argument (angle)
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const real = symbolic.getReal(args.items[0]) orelse return BuiltinError.InvalidArgument;
    const imag = symbolic.getImag(args.items[0]) orelse return BuiltinError.InvalidArgument;

    const angle = std.math.atan2(imag, real);
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = angle };
    return result;
}

pub fn builtin_limit(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (limit expr var point) or (limit expr var point 'left|'right)
    if (args.items.len != 3 and args.items.len != 4) return BuiltinError.InvalidArgument;
    if (args.items[1].* != .symbol) return BuiltinError.InvalidArgument;

    // Resolve symbolic points like (/ pi 2) or inf numerically
    const point_expr = evalfExpr(args.items[2], env.allocator) catch return BuiltinError.OutOfMemory;
    defer {
        point_expr.deinit(env.allocator);
        env.allocator.destroy(point_expr);
    }
    if (point_expr.* != .number) return BuiltinError.InvalidArgument;

    var dir: symbolic.LimitDir = .both;
    if (args.items.len == 4) {
        const dname: ?[]const u8 = switch (args.items[3].*) {
            .symbol, .owned_symbol => |s| s,
            .string => |s| s,
            else => null,
        };
        if (dname) |d| {
            if (std.mem.eql(u8, d, "left") or std.mem.eql(u8, d, "-") or std.mem.eql(u8, d, "from-left")) {
                dir = .left;
            } else if (std.mem.eql(u8, d, "right") or std.mem.eql(u8, d, "+") or std.mem.eql(u8, d, "from-right")) {
                dir = .right;
            } else {
                return BuiltinError.InvalidArgument;
            }
        } else {
            return BuiltinError.InvalidArgument;
        }
    }

    return symbolic.limitDirectional(args.items[0], args.items[1].symbol, point_expr.number, dir, env.allocator) catch return BuiltinError.OutOfMemory;
}

pub fn builtin_rule(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (rule pattern replacement) - defines a rewrite rule
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    // Copy the pattern and replacement
    const pattern = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    errdefer {
        pattern.deinit(env.allocator);
        env.allocator.destroy(pattern);
    }
    const replacement = symbolic.copyExpr(args.items[1], env.allocator) catch return BuiltinError.OutOfMemory;
    errdefer {
        replacement.deinit(env.allocator);
        env.allocator.destroy(replacement);
    }

    const Rule = @import("environment.zig").Rule;
    env.rules.append(env.allocator, Rule{ .pattern = pattern, .replacement = replacement }) catch return BuiltinError.OutOfMemory;

    // Return a confirmation symbol
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .symbol = "rule-added" };
    return result;
}

pub fn builtin_rewrite(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (rewrite expr) - applies all rewrite rules to expr until no rules match
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    var current = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;

    // Apply rules until fixpoint (with limit to prevent infinite loops)
    var iterations: usize = 0;
    const max_iterations: usize = 100;

    while (iterations < max_iterations) : (iterations += 1) {
        const rewritten = rewriteOnce(current, env) catch return BuiltinError.OutOfMemory;
        if (rewritten) |new_expr| {
            current.deinit(env.allocator);
            env.allocator.destroy(current);
            current = new_expr;
        } else {
            // No rule matched, we're done
            break;
        }
    }

    return current;
}

fn rewriteOnce(expr: *Expr, env: *Env) !?*Expr {
    // First try to match at the top level
    if (try symbolic.applyRules(expr, env.rules.items, env.allocator)) |result| {
        return result;
    }

    // Then recursively try subexpressions
    if (expr.* == .list) {
        for (expr.list.items, 0..) |item, i| {
            if (try rewriteOnce(item, env)) |new_item| {
                // Replace the item and return a copy of the whole expression
                var new_list: std.ArrayList(*Expr) = .empty;
                errdefer {
                    for (new_list.items) |it| {
                        it.deinit(env.allocator);
                        env.allocator.destroy(it);
                    }
                    new_list.deinit(env.allocator);
                }

                for (expr.list.items, 0..) |it, j| {
                    if (j == i) {
                        new_list.append(env.allocator, new_item) catch return error.OutOfMemory;
                    } else {
                        const copy = symbolic.copyExpr(it, env.allocator) catch return error.OutOfMemory;
                        new_list.append(env.allocator, copy) catch return error.OutOfMemory;
                    }
                }

                const result = env.allocator.create(Expr) catch return error.OutOfMemory;
                result.* = .{ .list = new_list };
                return result;
            }
        }
    }

    return null;
}

// ============================================================================
// Matrix Operations
// ============================================================================

/// Helper: check if an expression is a matrix (list of lists)
fn isMatrix(expr: *const Expr) bool {
    if (expr.* != .list) return false;
    if (expr.list.items.len == 0) return false;
    // First item should be the "matrix" symbol
    if (expr.list.items[0].* != .symbol) return false;
    if (!std.mem.eql(u8, expr.list.items[0].symbol, "matrix")) return false;
    if (expr.list.items.len < 2) return false;
    // Rest should be the rows
    for (expr.list.items[1..]) |row| {
        if (row.* != .list) return false;
    }
    return true;
}

/// Get matrix rows from a (matrix ...) expression
fn getMatrixRows(expr: *const Expr) ?[]*Expr {
    if (!isMatrix(expr)) return null;
    return expr.list.items[1..];
}

/// Get matrix dimensions (rows, cols)
fn getMatrixDims(expr: *const Expr) ?struct { rows: usize, cols: usize } {
    const rows_expr = getMatrixRows(expr) orelse return null;
    if (rows_expr.len == 0) return null;
    const first_row = rows_expr[0];
    if (first_row.* != .list) return null;
    return .{ .rows = rows_expr.len, .cols = first_row.list.items.len };
}

pub fn builtin_matrix(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (matrix row1 row2 ...) where each row is a list
    if (args.items.len == 0) return BuiltinError.InvalidArgument;

    // Verify all args are lists (rows)
    var cols: ?usize = null;
    for (args.items) |arg| {
        if (arg.* != .list) return BuiltinError.InvalidArgument;
        if (cols == null) {
            cols = arg.list.items.len;
        } else if (arg.list.items.len != cols.?) {
            return BuiltinError.InvalidArgument; // Non-rectangular matrix
        }
    }

    // Build (matrix row1 row2 ...)
    var result_list: std.ArrayList(*Expr) = .empty;
    const matrix_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    matrix_sym.* = .{ .symbol = "matrix" };
    result_list.append(env.allocator, matrix_sym) catch return BuiltinError.OutOfMemory;

    for (args.items) |arg| {
        const row_copy = symbolic.copyExpr(arg, env.allocator) catch return BuiltinError.OutOfMemory;
        result_list.append(env.allocator, row_copy) catch return BuiltinError.OutOfMemory;
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_det(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (det M) - determinant of matrix M
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const m = args.items[0];
    if (!isMatrix(m)) return BuiltinError.InvalidArgument;

    const dims = getMatrixDims(m) orelse return BuiltinError.InvalidArgument;
    if (dims.rows != dims.cols) return BuiltinError.InvalidArgument; // Must be square

    const rows = getMatrixRows(m) orelse return BuiltinError.InvalidArgument;

    if (dims.rows == 1) {
        // 1x1: det = single element
        return symbolic.copyExpr(rows[0].list.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    } else if (dims.rows == 2) {
        // 2x2: det = ad - bc
        const a = rows[0].list.items[0];
        const b = rows[0].list.items[1];
        const c = rows[1].list.items[0];
        const d = rows[1].list.items[1];

        // ad
        const ad = symbolic.makeBinOp(env.allocator, "*", symbolic.copyExpr(a, env.allocator) catch return BuiltinError.OutOfMemory, symbolic.copyExpr(d, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;

        // bc
        const bc = symbolic.makeBinOp(env.allocator, "*", symbolic.copyExpr(b, env.allocator) catch return BuiltinError.OutOfMemory, symbolic.copyExpr(c, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;

        // ad - bc
        const det_expr = symbolic.makeBinOp(env.allocator, "-", ad, bc) catch return BuiltinError.OutOfMemory;

        // Simplify and free the temporary expression
        const result = symbolic.simplify(det_expr, env.allocator) catch return BuiltinError.OutOfMemory;
        det_expr.deinit(env.allocator);
        env.allocator.destroy(det_expr);
        return result;
    } else if (dims.rows == 3) {
        // 3x3: Sarrus rule or cofactor expansion
        // Use first row cofactor expansion
        const a = rows[0].list.items[0];
        const b = rows[0].list.items[1];
        const c = rows[0].list.items[2];
        const d = rows[1].list.items[0];
        const e = rows[1].list.items[1];
        const f = rows[1].list.items[2];
        const g = rows[2].list.items[0];
        const h = rows[2].list.items[1];
        const i = rows[2].list.items[2];

        // det = a(ei-fh) - b(di-fg) + c(dh-eg)
        // ei - fh
        const ei = symbolic.makeBinOp(env.allocator, "*", symbolic.copyExpr(e, env.allocator) catch return BuiltinError.OutOfMemory, symbolic.copyExpr(i, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
        const fh = symbolic.makeBinOp(env.allocator, "*", symbolic.copyExpr(f, env.allocator) catch return BuiltinError.OutOfMemory, symbolic.copyExpr(h, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
        const minor1 = symbolic.makeBinOp(env.allocator, "-", ei, fh) catch return BuiltinError.OutOfMemory;

        // di - fg
        const di = symbolic.makeBinOp(env.allocator, "*", symbolic.copyExpr(d, env.allocator) catch return BuiltinError.OutOfMemory, symbolic.copyExpr(i, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
        const fg = symbolic.makeBinOp(env.allocator, "*", symbolic.copyExpr(f, env.allocator) catch return BuiltinError.OutOfMemory, symbolic.copyExpr(g, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
        const minor2 = symbolic.makeBinOp(env.allocator, "-", di, fg) catch return BuiltinError.OutOfMemory;

        // dh - eg
        const dh = symbolic.makeBinOp(env.allocator, "*", symbolic.copyExpr(d, env.allocator) catch return BuiltinError.OutOfMemory, symbolic.copyExpr(h, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
        const eg = symbolic.makeBinOp(env.allocator, "*", symbolic.copyExpr(e, env.allocator) catch return BuiltinError.OutOfMemory, symbolic.copyExpr(g, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
        const minor3 = symbolic.makeBinOp(env.allocator, "-", dh, eg) catch return BuiltinError.OutOfMemory;

        // a*minor1
        const term1 = symbolic.makeBinOp(env.allocator, "*", symbolic.copyExpr(a, env.allocator) catch return BuiltinError.OutOfMemory, minor1) catch return BuiltinError.OutOfMemory;
        // b*minor2
        const term2 = symbolic.makeBinOp(env.allocator, "*", symbolic.copyExpr(b, env.allocator) catch return BuiltinError.OutOfMemory, minor2) catch return BuiltinError.OutOfMemory;
        // c*minor3
        const term3 = symbolic.makeBinOp(env.allocator, "*", symbolic.copyExpr(c, env.allocator) catch return BuiltinError.OutOfMemory, minor3) catch return BuiltinError.OutOfMemory;

        // term1 - term2 + term3
        const sub1 = symbolic.makeBinOp(env.allocator, "-", term1, term2) catch return BuiltinError.OutOfMemory;
        const det_expr = symbolic.makeBinOp(env.allocator, "+", sub1, term3) catch return BuiltinError.OutOfMemory;

        // Simplify and free temporary expression
        const result = symbolic.simplify(det_expr, env.allocator) catch return BuiltinError.OutOfMemory;
        det_expr.deinit(env.allocator);
        env.allocator.destroy(det_expr);
        return result;
    }

    // For larger matrices, return symbolic det
    return symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
}

pub fn builtin_transpose(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (transpose M) - transpose of matrix M
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const m = args.items[0];
    if (!isMatrix(m)) return BuiltinError.InvalidArgument;

    const dims = getMatrixDims(m) orelse return BuiltinError.InvalidArgument;
    const rows = getMatrixRows(m) orelse return BuiltinError.InvalidArgument;

    // Build transposed matrix
    var result_list: std.ArrayList(*Expr) = .empty;
    const matrix_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    matrix_sym.* = .{ .symbol = "matrix" };
    result_list.append(env.allocator, matrix_sym) catch return BuiltinError.OutOfMemory;

    var col: usize = 0;
    while (col < dims.cols) : (col += 1) {
        var new_row: std.ArrayList(*Expr) = .empty;
        for (rows) |row| {
            const elem_copy = symbolic.copyExpr(row.list.items[col], env.allocator) catch return BuiltinError.OutOfMemory;
            new_row.append(env.allocator, elem_copy) catch return BuiltinError.OutOfMemory;
        }
        const new_row_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        new_row_expr.* = .{ .list = new_row };
        result_list.append(env.allocator, new_row_expr) catch return BuiltinError.OutOfMemory;
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_trace(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (trace M) - trace of matrix M (sum of diagonal)
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const m = args.items[0];
    if (!isMatrix(m)) return BuiltinError.InvalidArgument;

    const dims = getMatrixDims(m) orelse return BuiltinError.InvalidArgument;
    if (dims.rows != dims.cols) return BuiltinError.InvalidArgument; // Must be square

    const rows = getMatrixRows(m) orelse return BuiltinError.InvalidArgument;

    // Build sum of diagonal elements
    var sum: *Expr = symbolic.copyExpr(rows[0].list.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    var i: usize = 1;
    while (i < dims.rows) : (i += 1) {
        const diag_elem = symbolic.copyExpr(rows[i].list.items[i], env.allocator) catch return BuiltinError.OutOfMemory;
        const new_sum = symbolic.makeBinOp(env.allocator, "+", sum, diag_elem) catch return BuiltinError.OutOfMemory;
        // Note: sum ownership transferred to new_sum, no need to free separately
        sum = new_sum;
    }

    // Simplify and free temporary expression
    const result = symbolic.simplify(sum, env.allocator) catch return BuiltinError.OutOfMemory;
    sum.deinit(env.allocator);
    env.allocator.destroy(sum);
    return result;
}

/// Row-major numeric values of a matrix, or null if any entry is symbolic.
fn numericMatrix(m: *const Expr, allocator: std.mem.Allocator) ?[]f64 {
    const dims = getMatrixDims(m) orelse return null;
    const rows = getMatrixRows(m) orelse return null;
    var vals = allocator.alloc(f64, dims.rows * dims.cols) catch return null;
    for (rows, 0..) |row, i| {
        if (row.* != .list or row.list.items.len != dims.cols) {
            allocator.free(vals);
            return null;
        }
        for (row.list.items, 0..) |cell, j| {
            vals[i * dims.cols + j] = numericF64(cell) orelse {
                allocator.free(vals);
                return null;
            };
        }
    }
    return vals;
}

/// Rewrites a (solutions ...) list as (eigenvalues ...).
fn relabelSolutions(sols: *const Expr, env: *Env) BuiltinError!*Expr {
    var list: std.ArrayList(*Expr) = .empty;
    errdefer {
        for (list.items) |item| {
            item.deinit(env.allocator);
            env.allocator.destroy(item);
        }
        list.deinit(env.allocator);
    }
    const head = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    head.* = .{ .symbol = "eigenvalues" };
    list.append(env.allocator, head) catch return BuiltinError.OutOfMemory;
    if (sols.* == .list) {
        for (sols.list.items[1..]) |item| {
            const copy = symbolic.copyExpr(item, env.allocator) catch return BuiltinError.OutOfMemory;
            list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
        }
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

/// Eigenvalues of an n x n real matrix via unshifted QR iteration.
/// Complex conjugate pairs are recovered from unconverged 2x2 blocks.
fn qrEigenvalues(vals: []const f64, n: usize, env: *Env) BuiltinError!*Expr {
    const allocator = env.allocator;
    var a = allocator.alloc(f64, n * n) catch return BuiltinError.OutOfMemory;
    defer allocator.free(a);
    @memcpy(a, vals);

    var q = allocator.alloc(f64, n * n) catch return BuiltinError.OutOfMemory;
    defer allocator.free(q);
    var r = allocator.alloc(f64, n * n) catch return BuiltinError.OutOfMemory;
    defer allocator.free(r);

    // QR iteration: A <- R Q converges to (quasi-)upper-triangular form
    var iter: usize = 0;
    while (iter < 2000) : (iter += 1) {
        // Gram-Schmidt QR of a
        @memset(r, 0);
        var col: usize = 0;
        while (col < n) : (col += 1) {
            // v = A[:, col]
            var row: usize = 0;
            while (row < n) : (row += 1) q[row * n + col] = a[row * n + col];
            var prev: usize = 0;
            while (prev < col) : (prev += 1) {
                var dot: f64 = 0;
                row = 0;
                while (row < n) : (row += 1) dot += q[row * n + prev] * a[row * n + col];
                r[prev * n + col] = dot;
                row = 0;
                while (row < n) : (row += 1) q[row * n + col] -= dot * q[row * n + prev];
            }
            var norm: f64 = 0;
            row = 0;
            while (row < n) : (row += 1) norm += q[row * n + col] * q[row * n + col];
            norm = @sqrt(norm);
            r[col * n + col] = norm;
            if (norm > 1e-300) {
                row = 0;
                while (row < n) : (row += 1) q[row * n + col] /= norm;
            }
        }
        // A = R * Q
        var i: usize = 0;
        while (i < n) : (i += 1) {
            var j: usize = 0;
            while (j < n) : (j += 1) {
                var acc: f64 = 0;
                var k: usize = 0;
                while (k < n) : (k += 1) acc += r[i * n + k] * q[k * n + j];
                a[i * n + j] = acc;
            }
        }
        // Converged when the subdiagonal is negligible or stable 2x2 blocks remain
        var max_sub: f64 = 0;
        i = 1;
        while (i < n) : (i += 1) {
            max_sub = @max(max_sub, @abs(a[i * n + (i - 1)]));
        }
        if (max_sub < 1e-12) break;
    }

    // Read eigenvalues off the quasi-triangular form
    var list: std.ArrayList(*Expr) = .empty;
    errdefer {
        for (list.items) |item| {
            item.deinit(env.allocator);
            env.allocator.destroy(item);
        }
        list.deinit(env.allocator);
    }
    const head = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    head.* = .{ .symbol = "eigenvalues" };
    list.append(allocator, head) catch return BuiltinError.OutOfMemory;

    var i: usize = 0;
    while (i < n) {
        const sub = if (i + 1 < n) @abs(a[(i + 1) * n + i]) else 0;
        if (i + 1 < n and sub > 1e-8) {
            // 2x2 block: eigenvalues of [[p q][s t]]
            const p = a[i * n + i];
            const qq = a[i * n + i + 1];
            const s = a[(i + 1) * n + i];
            const t = a[(i + 1) * n + i + 1];
            const tr = p + t;
            const det2 = p * t - qq * s;
            const disc = tr * tr / 4 - det2;
            if (disc >= 0) {
                const sq = @sqrt(disc);
                const e1 = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                e1.* = .{ .number = tr / 2 + sq };
                list.append(allocator, e1) catch return BuiltinError.OutOfMemory;
                const e2 = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                e2.* = .{ .number = tr / 2 - sq };
                list.append(allocator, e2) catch return BuiltinError.OutOfMemory;
            } else {
                const im = @sqrt(-disc);
                const c1 = symbolic.makeComplex(allocator, tr / 2, im) catch return BuiltinError.OutOfMemory;
                list.append(allocator, c1) catch return BuiltinError.OutOfMemory;
                const c2 = symbolic.makeComplex(allocator, tr / 2, -im) catch return BuiltinError.OutOfMemory;
                list.append(allocator, c2) catch return BuiltinError.OutOfMemory;
            }
            i += 2;
        } else {
            const e = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            var val = a[i * n + i];
            if (@abs(val - @round(val)) < 1e-9) val = @round(val);
            e.* = .{ .number = val };
            list.append(allocator, e) catch return BuiltinError.OutOfMemory;
            i += 1;
        }
    }

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

/// Symbolic eigenvalues of a 2x2 matrix [[a,b],[c,d]]:
/// (trace +- sqrt(trace^2 - 4 det)) / 2, each simplified.
fn symbolicEigenvalues2x2(a: *const Expr, b: *const Expr, c: *const Expr, d: *const Expr, env: *Env) BuiltinError!*Expr {
    const allocator = env.allocator;

    const trace = try simplifiedBinOp(env, "+", a, d);
    defer {
        trace.deinit(allocator);
        allocator.destroy(trace);
    }
    const ad = try simplifiedBinOp(env, "*", a, d);
    defer {
        ad.deinit(allocator);
        allocator.destroy(ad);
    }
    const bc = try simplifiedBinOp(env, "*", b, c);
    defer {
        bc.deinit(allocator);
        allocator.destroy(bc);
    }
    const det = try simplifiedBinOp(env, "-", ad, bc);
    defer {
        det.deinit(allocator);
        allocator.destroy(det);
    }

    // disc = trace^2 - 4*det
    const two = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    two.* = .{ .number = 2 };
    defer {
        two.deinit(allocator);
        allocator.destroy(two);
    }
    const four = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    four.* = .{ .number = 4 };
    defer {
        four.deinit(allocator);
        allocator.destroy(four);
    }
    const half = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    half.* = .{ .number = 0.5 };
    defer {
        half.deinit(allocator);
        allocator.destroy(half);
    }

    const trace_sq = try simplifiedBinOp(env, "^", trace, two);
    defer {
        trace_sq.deinit(allocator);
        allocator.destroy(trace_sq);
    }
    const four_det = try simplifiedBinOp(env, "*", four, det);
    defer {
        four_det.deinit(allocator);
        allocator.destroy(four_det);
    }
    const disc = try simplifiedBinOp(env, "-", trace_sq, four_det);
    defer {
        disc.deinit(allocator);
        allocator.destroy(disc);
    }
    const sqrt_disc = try simplifiedBinOp(env, "^", disc, half);
    defer {
        sqrt_disc.deinit(allocator);
        allocator.destroy(sqrt_disc);
    }

    const sum_expr = try simplifiedBinOp(env, "+", trace, sqrt_disc);
    defer {
        sum_expr.deinit(allocator);
        allocator.destroy(sum_expr);
    }
    const diff_expr = try simplifiedBinOp(env, "-", trace, sqrt_disc);
    defer {
        diff_expr.deinit(allocator);
        allocator.destroy(diff_expr);
    }
    const lambda1 = try simplifiedBinOp(env, "/", sum_expr, two);
    errdefer {
        lambda1.deinit(allocator);
        allocator.destroy(lambda1);
    }
    const lambda2 = try simplifiedBinOp(env, "/", diff_expr, two);
    errdefer {
        lambda2.deinit(allocator);
        allocator.destroy(lambda2);
    }

    var list: std.ArrayList(*Expr) = .empty;
    const op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "eigenvalues" };
    list.append(allocator, op) catch return BuiltinError.OutOfMemory;
    list.append(allocator, lambda1) catch return BuiltinError.OutOfMemory;
    list.append(allocator, lambda2) catch return BuiltinError.OutOfMemory;

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_eigenvalues(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (eigenvalues M) - eigenvalues of 2x2 matrix M
    // For [[a,b],[c,d]], eigenvalues are roots of λ² - (a+d)λ + (ad-bc) = 0
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const m = args.items[0];
    if (!isMatrix(m)) return BuiltinError.InvalidArgument;

    const dims = getMatrixDims(m) orelse return BuiltinError.InvalidArgument;
    if (dims.rows != dims.cols) return BuiltinError.InvalidArgument;

    // 3x3 numeric: exact roots of the characteristic cubic
    if (dims.rows == 3) {
        if (numericMatrix(m, env.allocator)) |vals| {
            defer env.allocator.free(vals);
            const tr = vals[0] + vals[4] + vals[8];
            // Sum of principal 2x2 minors
            const m2 = (vals[4] * vals[8] - vals[5] * vals[7]) +
                (vals[0] * vals[8] - vals[2] * vals[6]) +
                (vals[0] * vals[4] - vals[1] * vals[3]);
            const det3 = vals[0] * (vals[4] * vals[8] - vals[5] * vals[7]) -
                vals[1] * (vals[3] * vals[8] - vals[5] * vals[6]) +
                vals[2] * (vals[3] * vals[7] - vals[4] * vals[6]);
            // charpoly: -l^3 + tr l^2 - m2 l + det = 0  <=>  l^3 - tr l^2 + m2 l - det = 0
            const sols = symbolic.cubicRoots(1, -tr, m2, -det3, env.allocator) catch return BuiltinError.OutOfMemory;
            defer {
                sols.deinit(env.allocator);
                env.allocator.destroy(sols);
            }
            return relabelSolutions(sols, env);
        }
        return BuiltinError.InvalidArgument;
    }

    // n >= 4 numeric: QR iteration
    if (dims.rows >= 4) {
        if (numericMatrix(m, env.allocator)) |vals| {
            defer env.allocator.free(vals);
            return qrEigenvalues(vals, dims.rows, env);
        }
        return BuiltinError.InvalidArgument;
    }

    const rows = getMatrixRows(m) orelse return BuiltinError.InvalidArgument;
    const a = rows[0].list.items[0];
    const b = rows[0].list.items[1];
    const c = rows[1].list.items[0];
    const d = rows[1].list.items[1];

    // Symbolic entries: eigenvalues via the quadratic formula on the
    // characteristic polynomial: lambda = (tr +- sqrt(tr^2 - 4 det)) / 2
    if (a.* != .number or b.* != .number or c.* != .number or d.* != .number) {
        return symbolicEigenvalues2x2(a, b, c, d, env);
    }

    const av = a.number;
    const bv = b.number;
    const cv = c.number;
    const dv = d.number;

    // trace = a + d
    const trace = av + dv;
    // det = ad - bc
    const det = av * dv - bv * cv;

    // Eigenvalues from quadratic: λ² - trace*λ + det = 0
    // λ = (trace ± sqrt(trace² - 4*det)) / 2
    const disc = trace * trace - 4 * det;

    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "eigenvalues" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;

    if (disc >= 0) {
        const sqrt_disc = @sqrt(disc);
        const lambda1 = (trace + sqrt_disc) / 2;
        const lambda2 = (trace - sqrt_disc) / 2;

        const e1 = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        e1.* = .{ .number = lambda1 };
        list.append(env.allocator, e1) catch return BuiltinError.OutOfMemory;

        const e2 = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        e2.* = .{ .number = lambda2 };
        list.append(env.allocator, e2) catch return BuiltinError.OutOfMemory;
    } else {
        // Complex eigenvalues
        const sqrt_neg_disc = @sqrt(-disc);
        const real_part = trace / 2;
        const imag_part = sqrt_neg_disc / 2;

        // (complex real imag) for first eigenvalue
        var c1_list: std.ArrayList(*Expr) = .empty;
        const c1_op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        c1_op.* = .{ .symbol = "complex" };
        c1_list.append(env.allocator, c1_op) catch return BuiltinError.OutOfMemory;
        const c1_real = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        c1_real.* = .{ .number = real_part };
        c1_list.append(env.allocator, c1_real) catch return BuiltinError.OutOfMemory;
        const c1_imag = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        c1_imag.* = .{ .number = imag_part };
        c1_list.append(env.allocator, c1_imag) catch return BuiltinError.OutOfMemory;
        const e1 = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        e1.* = .{ .list = c1_list };
        list.append(env.allocator, e1) catch return BuiltinError.OutOfMemory;

        // (complex real -imag) for second eigenvalue
        var c2_list: std.ArrayList(*Expr) = .empty;
        const c2_op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        c2_op.* = .{ .symbol = "complex" };
        c2_list.append(env.allocator, c2_op) catch return BuiltinError.OutOfMemory;
        const c2_real = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        c2_real.* = .{ .number = real_part };
        c2_list.append(env.allocator, c2_real) catch return BuiltinError.OutOfMemory;
        const c2_imag = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        c2_imag.* = .{ .number = -imag_part };
        c2_list.append(env.allocator, c2_imag) catch return BuiltinError.OutOfMemory;
        const e2 = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        e2.* = .{ .list = c2_list };
        list.append(env.allocator, e2) catch return BuiltinError.OutOfMemory;
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_eigenvectors(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (eigenvectors M) - eigenvectors of 2x2 matrix M
    // For eigenvalue λ, eigenvector satisfies (A - λI)v = 0
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const m = args.items[0];
    if (!isMatrix(m)) return BuiltinError.InvalidArgument;

    const dims = getMatrixDims(m) orelse return BuiltinError.InvalidArgument;
    if (dims.rows != 2 or dims.cols != 2) return BuiltinError.InvalidArgument;

    const rows = getMatrixRows(m) orelse return BuiltinError.InvalidArgument;
    const a = rows[0].list.items[0];
    const b = rows[0].list.items[1];
    const c = rows[1].list.items[0];
    const d = rows[1].list.items[1];

    // Check if all are numbers
    if (a.* != .number or b.* != .number or c.* != .number or d.* != .number) {
        return BuiltinError.InvalidArgument;
    }

    const av = a.number;
    const bv = b.number;
    const cv = c.number;
    const dv = d.number;

    const trace = av + dv;
    const det = av * dv - bv * cv;
    const disc = trace * trace - 4 * det;

    if (disc < 0) {
        // Complex eigenvalues - return symbolic result
        return BuiltinError.InvalidArgument;
    }

    const sqrt_disc = @sqrt(disc);
    const lambda1 = (trace + sqrt_disc) / 2;
    const lambda2 = (trace - sqrt_disc) / 2;

    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "eigenvectors" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;

    // For each eigenvalue, find eigenvector from (A - λI)v = 0
    // Row 1: (a-λ)x + by = 0 => v = [b, λ-a] or [λ-d, c] (if b=0)

    // Eigenvector for lambda1
    const v1 = computeEigenvector(av, bv, cv, dv, lambda1, env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, v1) catch return BuiltinError.OutOfMemory;

    // Eigenvector for lambda2
    const v2 = computeEigenvector(av, bv, cv, dv, lambda2, env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, v2) catch return BuiltinError.OutOfMemory;

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

fn computeEigenvector(a: f64, b: f64, c: f64, d: f64, lambda: f64, allocator: std.mem.Allocator) !*Expr {
    // (A - λI) = [[a-λ, b], [c, d-λ]]
    // Solve (a-λ)x + by = 0
    // If b != 0: v = [b, λ-a] (unnormalized)
    // If b = 0: use second row: cx + (d-λ)y = 0 => v = [d-λ, -c] or [1, 0] if c=0

    var x_comp: f64 = undefined;
    var y_comp: f64 = undefined;

    if (@abs(b) > 1e-10) {
        x_comp = b;
        y_comp = lambda - a;
    } else if (@abs(c) > 1e-10) {
        x_comp = d - lambda;
        y_comp = -c;
    } else {
        // Diagonal matrix - eigenvector is [1, 0] or [0, 1]
        if (@abs(a - lambda) < 1e-10) {
            x_comp = 1;
            y_comp = 0;
        } else {
            x_comp = 0;
            y_comp = 1;
        }
    }

    // Normalize
    const mag = @sqrt(x_comp * x_comp + y_comp * y_comp);
    if (mag > 1e-10) {
        x_comp /= mag;
        y_comp /= mag;
    }

    // Build (vector x y)
    var vec_list: std.ArrayList(*Expr) = .empty;
    const vec_op = allocator.create(Expr) catch return error.OutOfMemory;
    vec_op.* = .{ .symbol = "vector" };
    vec_list.append(allocator, vec_op) catch return error.OutOfMemory;

    const x_expr = allocator.create(Expr) catch return error.OutOfMemory;
    x_expr.* = .{ .number = x_comp };
    vec_list.append(allocator, x_expr) catch return error.OutOfMemory;

    const y_expr = allocator.create(Expr) catch return error.OutOfMemory;
    y_expr.* = .{ .number = y_comp };
    vec_list.append(allocator, y_expr) catch return error.OutOfMemory;

    const result = allocator.create(Expr) catch return error.OutOfMemory;
    result.* = .{ .list = vec_list };
    return result;
}

pub fn builtin_product(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (product var start end body) - product notation, handled specially by evaluator
    // args are: [start_val, end_val, body_evaluated_results...]
    // When called with numeric bounds, evaluator passes all evaluated body values
    // This multiplies them together
    if (args.items.len == 0) {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = 1 }; // Empty product is 1
        return result;
    }

    // Multiply all evaluated terms
    var all_numbers = true;
    var product_val: f64 = 1;
    for (args.items) |arg| {
        if (arg.* == .number) {
            product_val *= arg.number;
        } else {
            all_numbers = false;
            break;
        }
    }

    if (all_numbers) {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = product_val };
        return result;
    }

    // Build symbolic product
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "*" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    for (args.items) |arg| {
        const copy = symbolic.copyExpr(arg, env.allocator) catch return BuiltinError.OutOfMemory;
        list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return symbolic.simplify(result, env.allocator) catch return BuiltinError.OutOfMemory;
}

pub fn builtin_matmul(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (matmul A B) - matrix multiplication
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const a = args.items[0];
    const b = args.items[1];

    if (!isMatrix(a) or !isMatrix(b)) return BuiltinError.InvalidArgument;

    const dims_a = getMatrixDims(a) orelse return BuiltinError.InvalidArgument;
    const dims_b = getMatrixDims(b) orelse return BuiltinError.InvalidArgument;

    // A: m x n, B: n x p => C: m x p
    if (dims_a.cols != dims_b.rows) return BuiltinError.InvalidArgument;

    const rows_a = getMatrixRows(a) orelse return BuiltinError.InvalidArgument;
    const rows_b = getMatrixRows(b) orelse return BuiltinError.InvalidArgument;

    // Build result matrix
    var result_list: std.ArrayList(*Expr) = .empty;
    const matrix_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    matrix_sym.* = .{ .symbol = "matrix" };
    result_list.append(env.allocator, matrix_sym) catch return BuiltinError.OutOfMemory;

    var i: usize = 0;
    while (i < dims_a.rows) : (i += 1) {
        var row_list: std.ArrayList(*Expr) = .empty;
        var j: usize = 0;
        while (j < dims_b.cols) : (j += 1) {
            // C[i,j] = sum(k: A[i,k] * B[k,j])
            var sum_expr: ?*Expr = null;
            var k: usize = 0;
            while (k < dims_a.cols) : (k += 1) {
                const a_ik = symbolic.copyExpr(rows_a[i].list.items[k], env.allocator) catch return BuiltinError.OutOfMemory;
                const b_kj = symbolic.copyExpr(rows_b[k].list.items[j], env.allocator) catch return BuiltinError.OutOfMemory;
                const product = symbolic.makeBinOp(env.allocator, "*", a_ik, b_kj) catch return BuiltinError.OutOfMemory;

                if (sum_expr) |s| {
                    sum_expr = symbolic.makeBinOp(env.allocator, "+", s, product) catch return BuiltinError.OutOfMemory;
                } else {
                    sum_expr = product;
                }
            }
            // Simplify and add to row
            if (sum_expr) |s| {
                const simplified = symbolic.simplify(s, env.allocator) catch return BuiltinError.OutOfMemory;
                s.deinit(env.allocator);
                env.allocator.destroy(s);
                row_list.append(env.allocator, simplified) catch return BuiltinError.OutOfMemory;
            }
        }
        const row_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        row_expr.* = .{ .list = row_list };
        result_list.append(env.allocator, row_expr) catch return BuiltinError.OutOfMemory;
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_inv(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (inv M) - matrix inverse (2x2 only for now)
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const m = args.items[0];
    if (!isMatrix(m)) return BuiltinError.InvalidArgument;

    const dims = getMatrixDims(m) orelse return BuiltinError.InvalidArgument;
    if (dims.rows != dims.cols) return BuiltinError.InvalidArgument; // Must be square

    const rows = getMatrixRows(m) orelse return BuiltinError.InvalidArgument;

    if (dims.rows == 1) {
        // 1x1: inverse = 1/element
        const elem = rows[0].list.items[0];
        const one = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        one.* = .{ .number = 1 };
        const inv_elem = symbolic.makeBinOp(env.allocator, "/", one, symbolic.copyExpr(elem, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
        const simplified = symbolic.simplify(inv_elem, env.allocator) catch return BuiltinError.OutOfMemory;
        inv_elem.deinit(env.allocator);
        env.allocator.destroy(inv_elem);

        // Build 1x1 matrix
        var row_list: std.ArrayList(*Expr) = .empty;
        row_list.append(env.allocator, simplified) catch return BuiltinError.OutOfMemory;
        const row_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        row_expr.* = .{ .list = row_list };

        var result_list: std.ArrayList(*Expr) = .empty;
        const matrix_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        matrix_sym.* = .{ .symbol = "matrix" };
        result_list.append(env.allocator, matrix_sym) catch return BuiltinError.OutOfMemory;
        result_list.append(env.allocator, row_expr) catch return BuiltinError.OutOfMemory;

        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .list = result_list };
        return result;
    } else if (dims.rows == 2) {
        // 2x2: inverse = (1/det) * adjugate
        // For [[a,b],[c,d]], inverse = (1/(ad-bc)) * [[d,-b],[-c,a]]
        const a = rows[0].list.items[0];
        const b = rows[0].list.items[1];
        const c = rows[1].list.items[0];
        const d = rows[1].list.items[1];

        // Compute determinant: ad - bc
        const ad = symbolic.makeBinOp(env.allocator, "*", symbolic.copyExpr(a, env.allocator) catch return BuiltinError.OutOfMemory, symbolic.copyExpr(d, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
        const bc = symbolic.makeBinOp(env.allocator, "*", symbolic.copyExpr(b, env.allocator) catch return BuiltinError.OutOfMemory, symbolic.copyExpr(c, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
        const det_expr = symbolic.makeBinOp(env.allocator, "-", ad, bc) catch return BuiltinError.OutOfMemory;
        const det = symbolic.simplify(det_expr, env.allocator) catch return BuiltinError.OutOfMemory;
        det_expr.deinit(env.allocator);
        env.allocator.destroy(det_expr);

        // Singular matrix (det = 0) has no inverse
        if (det.* == .number and det.number == 0) {
            det.deinit(env.allocator);
            env.allocator.destroy(det);
            return BuiltinError.InvalidArgument;
        }

        // Build adjugate: [[d, -b], [-c, a]]
        // Entry (1,1): d/det
        const neg_one = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        neg_one.* = .{ .number = -1 };

        const entry11_num = symbolic.copyExpr(d, env.allocator) catch return BuiltinError.OutOfMemory;
        const entry11 = symbolic.makeBinOp(env.allocator, "/", entry11_num, symbolic.copyExpr(det, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
        const entry11_s = symbolic.simplify(entry11, env.allocator) catch return BuiltinError.OutOfMemory;
        entry11.deinit(env.allocator);
        env.allocator.destroy(entry11);

        // Entry (1,2): -b/det
        const neg_b = symbolic.makeBinOp(env.allocator, "*", neg_one, symbolic.copyExpr(b, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
        const entry12 = symbolic.makeBinOp(env.allocator, "/", neg_b, symbolic.copyExpr(det, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
        const entry12_s = symbolic.simplify(entry12, env.allocator) catch return BuiltinError.OutOfMemory;
        entry12.deinit(env.allocator);
        env.allocator.destroy(entry12);

        // Entry (2,1): -c/det
        const neg_one2 = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        neg_one2.* = .{ .number = -1 };
        const neg_c = symbolic.makeBinOp(env.allocator, "*", neg_one2, symbolic.copyExpr(c, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
        const entry21 = symbolic.makeBinOp(env.allocator, "/", neg_c, symbolic.copyExpr(det, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
        const entry21_s = symbolic.simplify(entry21, env.allocator) catch return BuiltinError.OutOfMemory;
        entry21.deinit(env.allocator);
        env.allocator.destroy(entry21);

        // Entry (2,2): a/det
        const entry22_num = symbolic.copyExpr(a, env.allocator) catch return BuiltinError.OutOfMemory;
        const entry22 = symbolic.makeBinOp(env.allocator, "/", entry22_num, symbolic.copyExpr(det, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
        const entry22_s = symbolic.simplify(entry22, env.allocator) catch return BuiltinError.OutOfMemory;
        entry22.deinit(env.allocator);
        env.allocator.destroy(entry22);

        // Free det
        det.deinit(env.allocator);
        env.allocator.destroy(det);

        // Build row 1: [entry11, entry12]
        var row1_list: std.ArrayList(*Expr) = .empty;
        row1_list.append(env.allocator, entry11_s) catch return BuiltinError.OutOfMemory;
        row1_list.append(env.allocator, entry12_s) catch return BuiltinError.OutOfMemory;
        const row1_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        row1_expr.* = .{ .list = row1_list };

        // Build row 2: [entry21, entry22]
        var row2_list: std.ArrayList(*Expr) = .empty;
        row2_list.append(env.allocator, entry21_s) catch return BuiltinError.OutOfMemory;
        row2_list.append(env.allocator, entry22_s) catch return BuiltinError.OutOfMemory;
        const row2_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        row2_expr.* = .{ .list = row2_list };

        // Build matrix
        var result_list: std.ArrayList(*Expr) = .empty;
        const matrix_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        matrix_sym.* = .{ .symbol = "matrix" };
        result_list.append(env.allocator, matrix_sym) catch return BuiltinError.OutOfMemory;
        result_list.append(env.allocator, row1_expr) catch return BuiltinError.OutOfMemory;
        result_list.append(env.allocator, row2_expr) catch return BuiltinError.OutOfMemory;

        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .list = result_list };
        return result;
    }

    // For larger matrices, return symbolic inverse
    var result_list: std.ArrayList(*Expr) = .empty;
    const inv_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    inv_sym.* = .{ .symbol = "inv" };
    result_list.append(env.allocator, inv_sym) catch return BuiltinError.OutOfMemory;
    result_list.append(env.allocator, symbolic.copyExpr(m, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

// ============================================================================
// Vector Operations
// ============================================================================

fn isVector(expr: *const Expr) bool {
    // A vector is (vector e1 e2 ...)
    if (expr.* != .list) return false;
    if (expr.list.items.len < 2) return false;
    if (expr.list.items[0].* != .symbol) return false;
    return std.mem.eql(u8, expr.list.items[0].symbol, "vector");
}

fn getVectorElems(expr: *const Expr) ?[]*Expr {
    if (!isVector(expr)) return null;
    return expr.list.items[1..];
}

pub fn builtin_vector(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (vector e1 e2 ...) - creates a vector
    var result_list: std.ArrayList(*Expr) = .empty;
    const vec_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    vec_sym.* = .{ .symbol = "vector" };
    result_list.append(env.allocator, vec_sym) catch return BuiltinError.OutOfMemory;

    for (args.items) |arg| {
        const copy = symbolic.copyExpr(arg, env.allocator) catch return BuiltinError.OutOfMemory;
        result_list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_dot(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (dot v1 v2) - dot product
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const v1 = args.items[0];
    const v2 = args.items[1];

    if (!isVector(v1) or !isVector(v2)) return BuiltinError.InvalidArgument;

    const elems1 = getVectorElems(v1) orelse return BuiltinError.InvalidArgument;
    const elems2 = getVectorElems(v2) orelse return BuiltinError.InvalidArgument;

    if (elems1.len != elems2.len) return BuiltinError.InvalidArgument;

    // dot = sum of element-wise products
    var sum_expr: ?*Expr = null;
    for (elems1, elems2) |e1, e2| {
        const e1_copy = symbolic.copyExpr(e1, env.allocator) catch return BuiltinError.OutOfMemory;
        const e2_copy = symbolic.copyExpr(e2, env.allocator) catch return BuiltinError.OutOfMemory;
        const product = symbolic.makeBinOp(env.allocator, "*", e1_copy, e2_copy) catch return BuiltinError.OutOfMemory;

        if (sum_expr) |s| {
            sum_expr = symbolic.makeBinOp(env.allocator, "+", s, product) catch return BuiltinError.OutOfMemory;
        } else {
            sum_expr = product;
        }
    }

    if (sum_expr) |s| {
        const result = symbolic.simplify(s, env.allocator) catch return BuiltinError.OutOfMemory;
        s.deinit(env.allocator);
        env.allocator.destroy(s);
        return result;
    } else {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = 0 };
        return result;
    }
}

pub fn builtin_cross(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (cross v1 v2) - cross product (3D vectors only)
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const v1 = args.items[0];
    const v2 = args.items[1];

    if (!isVector(v1) or !isVector(v2)) return BuiltinError.InvalidArgument;

    const elems1 = getVectorElems(v1) orelse return BuiltinError.InvalidArgument;
    const elems2 = getVectorElems(v2) orelse return BuiltinError.InvalidArgument;

    if (elems1.len != 3 or elems2.len != 3) return BuiltinError.InvalidArgument;

    // cross product: (a1, a2, a3) x (b1, b2, b3) = (a2*b3 - a3*b2, a3*b1 - a1*b3, a1*b2 - a2*b1)
    const a1 = elems1[0];
    const a2 = elems1[1];
    const a3 = elems1[2];
    const b1 = elems2[0];
    const b2 = elems2[1];
    const b3 = elems2[2];

    // Component 1: a2*b3 - a3*b2
    const a2b3 = symbolic.makeBinOp(env.allocator, "*", symbolic.copyExpr(a2, env.allocator) catch return BuiltinError.OutOfMemory, symbolic.copyExpr(b3, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
    const a3b2 = symbolic.makeBinOp(env.allocator, "*", symbolic.copyExpr(a3, env.allocator) catch return BuiltinError.OutOfMemory, symbolic.copyExpr(b2, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
    const c1 = symbolic.makeBinOp(env.allocator, "-", a2b3, a3b2) catch return BuiltinError.OutOfMemory;
    const c1_s = symbolic.simplify(c1, env.allocator) catch return BuiltinError.OutOfMemory;
    c1.deinit(env.allocator);
    env.allocator.destroy(c1);

    // Component 2: a3*b1 - a1*b3
    const a3b1 = symbolic.makeBinOp(env.allocator, "*", symbolic.copyExpr(a3, env.allocator) catch return BuiltinError.OutOfMemory, symbolic.copyExpr(b1, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
    const a1b3 = symbolic.makeBinOp(env.allocator, "*", symbolic.copyExpr(a1, env.allocator) catch return BuiltinError.OutOfMemory, symbolic.copyExpr(b3, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
    const c2 = symbolic.makeBinOp(env.allocator, "-", a3b1, a1b3) catch return BuiltinError.OutOfMemory;
    const c2_s = symbolic.simplify(c2, env.allocator) catch return BuiltinError.OutOfMemory;
    c2.deinit(env.allocator);
    env.allocator.destroy(c2);

    // Component 3: a1*b2 - a2*b1
    const a1b2 = symbolic.makeBinOp(env.allocator, "*", symbolic.copyExpr(a1, env.allocator) catch return BuiltinError.OutOfMemory, symbolic.copyExpr(b2, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
    const a2b1 = symbolic.makeBinOp(env.allocator, "*", symbolic.copyExpr(a2, env.allocator) catch return BuiltinError.OutOfMemory, symbolic.copyExpr(b1, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
    const c3 = symbolic.makeBinOp(env.allocator, "-", a1b2, a2b1) catch return BuiltinError.OutOfMemory;
    const c3_s = symbolic.simplify(c3, env.allocator) catch return BuiltinError.OutOfMemory;
    c3.deinit(env.allocator);
    env.allocator.destroy(c3);

    // Build result vector
    var result_list: std.ArrayList(*Expr) = .empty;
    const vec_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    vec_sym.* = .{ .symbol = "vector" };
    result_list.append(env.allocator, vec_sym) catch return BuiltinError.OutOfMemory;
    result_list.append(env.allocator, c1_s) catch return BuiltinError.OutOfMemory;
    result_list.append(env.allocator, c2_s) catch return BuiltinError.OutOfMemory;
    result_list.append(env.allocator, c3_s) catch return BuiltinError.OutOfMemory;

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_norm(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (norm v) - Euclidean norm (magnitude) of vector
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const v = args.items[0];
    if (!isVector(v)) return BuiltinError.InvalidArgument;

    const elems = getVectorElems(v) orelse return BuiltinError.InvalidArgument;

    // norm = sqrt(sum of squares)
    var sum_expr: ?*Expr = null;
    for (elems) |e| {
        const e_copy = symbolic.copyExpr(e, env.allocator) catch return BuiltinError.OutOfMemory;
        const e_copy2 = symbolic.copyExpr(e, env.allocator) catch return BuiltinError.OutOfMemory;
        const sq = symbolic.makeBinOp(env.allocator, "*", e_copy, e_copy2) catch return BuiltinError.OutOfMemory;

        if (sum_expr) |s| {
            sum_expr = symbolic.makeBinOp(env.allocator, "+", s, sq) catch return BuiltinError.OutOfMemory;
        } else {
            sum_expr = sq;
        }
    }

    if (sum_expr) |s| {
        const s_simplified = symbolic.simplify(s, env.allocator) catch return BuiltinError.OutOfMemory;
        s.deinit(env.allocator);
        env.allocator.destroy(s);

        // If all numeric, compute sqrt directly
        if (s_simplified.* == .number) {
            const val = s_simplified.number;
            s_simplified.deinit(env.allocator);
            env.allocator.destroy(s_simplified);
            const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            result.* = .{ .number = @sqrt(val) };
            return result;
        }

        // Otherwise build sqrt(sum) expression
        var sqrt_list: std.ArrayList(*Expr) = .empty;
        const sqrt_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        sqrt_sym.* = .{ .symbol = "sqrt" };
        sqrt_list.append(env.allocator, sqrt_sym) catch return BuiltinError.OutOfMemory;
        sqrt_list.append(env.allocator, s_simplified) catch return BuiltinError.OutOfMemory;

        const sqrt_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        sqrt_expr.* = .{ .list = sqrt_list };
        return sqrt_expr;
    } else {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = 0 };
        return result;
    }
}

// ============================================================================
// LU Decomposition
// ============================================================================

pub fn builtin_lu(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (lu M) - LU decomposition of matrix M using Doolittle's algorithm
    // Returns (lu L U) where A = L*U, L is lower triangular with 1s on diagonal
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const m = args.items[0];
    if (!isMatrix(m)) return BuiltinError.InvalidArgument;

    const dims = getMatrixDims(m) orelse return BuiltinError.InvalidArgument;
    if (dims.rows != dims.cols) return BuiltinError.InvalidArgument; // Must be square

    const n = dims.rows;
    const rows = getMatrixRows(m) orelse return BuiltinError.InvalidArgument;

    // Extract numeric values from matrix
    var values: [16][16]f64 = undefined;
    if (n > 16) return BuiltinError.InvalidArgument; // Limit matrix size

    for (0..n) |i| {
        for (0..n) |j| {
            const elem = rows[i].list.items[j];
            if (elem.* != .number) return BuiltinError.InvalidArgument;
            values[i][j] = elem.number;
        }
    }

    // Doolittle's LU decomposition: A = LU
    // L[i][j] for i > j, L[i][i] = 1
    // U[i][j] for i <= j
    var l_vals: [16][16]f64 = undefined;
    var u_vals: [16][16]f64 = undefined;

    // Initialize
    for (0..n) |i| {
        for (0..n) |j| {
            l_vals[i][j] = if (i == j) 1.0 else 0.0;
            u_vals[i][j] = 0.0;
        }
    }

    // Compute L and U
    for (0..n) |i| {
        // Upper triangular matrix U
        for (i..n) |j| {
            var sum: f64 = 0.0;
            for (0..i) |k| {
                sum += l_vals[i][k] * u_vals[k][j];
            }
            u_vals[i][j] = values[i][j] - sum;
        }

        // Lower triangular matrix L
        for ((i + 1)..n) |j| {
            var sum: f64 = 0.0;
            for (0..i) |k| {
                sum += l_vals[j][k] * u_vals[k][i];
            }
            if (@abs(u_vals[i][i]) < 1e-15) {
                // Pivot is zero - matrix is singular
                return BuiltinError.InvalidArgument;
            }
            l_vals[j][i] = (values[j][i] - sum) / u_vals[i][i];
        }
    }

    // Build L matrix
    var l_result: std.ArrayList(*Expr) = .empty;
    const l_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    l_sym.* = .{ .symbol = "matrix" };
    l_result.append(env.allocator, l_sym) catch return BuiltinError.OutOfMemory;

    for (0..n) |i| {
        var l_row: std.ArrayList(*Expr) = .empty;
        for (0..n) |j| {
            const val = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            val.* = .{ .number = l_vals[i][j] };
            l_row.append(env.allocator, val) catch return BuiltinError.OutOfMemory;
        }
        const l_row_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        l_row_expr.* = .{ .list = l_row };
        l_result.append(env.allocator, l_row_expr) catch return BuiltinError.OutOfMemory;
    }

    const l_matrix = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    l_matrix.* = .{ .list = l_result };

    // Build U matrix
    var u_result: std.ArrayList(*Expr) = .empty;
    const u_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    u_sym.* = .{ .symbol = "matrix" };
    u_result.append(env.allocator, u_sym) catch return BuiltinError.OutOfMemory;

    for (0..n) |i| {
        var u_row: std.ArrayList(*Expr) = .empty;
        for (0..n) |j| {
            const val = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            val.* = .{ .number = u_vals[i][j] };
            u_row.append(env.allocator, val) catch return BuiltinError.OutOfMemory;
        }
        const u_row_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        u_row_expr.* = .{ .list = u_row };
        u_result.append(env.allocator, u_row_expr) catch return BuiltinError.OutOfMemory;
    }

    const u_matrix = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    u_matrix.* = .{ .list = u_result };

    // Return (lu L U)
    var result_list: std.ArrayList(*Expr) = .empty;
    const lu_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    lu_sym.* = .{ .symbol = "lu" };
    result_list.append(env.allocator, lu_sym) catch return BuiltinError.OutOfMemory;
    result_list.append(env.allocator, l_matrix) catch return BuiltinError.OutOfMemory;
    result_list.append(env.allocator, u_matrix) catch return BuiltinError.OutOfMemory;

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

// ============================================================================
// Characteristic Polynomial
// ============================================================================

pub fn builtin_charpoly(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (charpoly M lambda) - characteristic polynomial det(M - lambda*I)
    // For 2x2: λ² - trace*λ + det
    // For 3x3: -λ³ + trace*λ² - (sum of 2x2 principal minors)*λ + det
    if (args.items.len < 1 or args.items.len > 2) return BuiltinError.InvalidArgument;

    const m = args.items[0];
    if (!isMatrix(m)) return BuiltinError.InvalidArgument;

    const dims = getMatrixDims(m) orelse return BuiltinError.InvalidArgument;
    if (dims.rows != dims.cols) return BuiltinError.InvalidArgument; // Must be square

    // Get the variable (default to λ)
    const lambda_var: []const u8 = if (args.items.len == 2)
        (if (args.items[1].* == .symbol) args.items[1].symbol else return BuiltinError.InvalidArgument)
    else
        "λ";

    const rows = getMatrixRows(m) orelse return BuiltinError.InvalidArgument;

    if (dims.rows == 2) {
        // 2x2: p(λ) = λ² - (a+d)λ + (ad-bc)
        const a = rows[0].list.items[0];
        const b = rows[0].list.items[1];
        const c = rows[1].list.items[0];
        const d = rows[1].list.items[1];

        // Build λ²
        const lambda_sym1 = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        lambda_sym1.* = .{ .symbol = lambda_var };
        const two1 = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        two1.* = .{ .number = 2 };
        const lambda_sq = symbolic.makeBinOp(env.allocator, "^", lambda_sym1, two1) catch return BuiltinError.OutOfMemory;

        // Build trace = a + d
        const a_copy = symbolic.copyExpr(a, env.allocator) catch return BuiltinError.OutOfMemory;
        const d_copy = symbolic.copyExpr(d, env.allocator) catch return BuiltinError.OutOfMemory;
        const trace = symbolic.makeBinOp(env.allocator, "+", a_copy, d_copy) catch return BuiltinError.OutOfMemory;

        // Build trace * λ
        const trace_simp = symbolic.simplify(trace, env.allocator) catch return BuiltinError.OutOfMemory;
        trace.deinit(env.allocator);
        env.allocator.destroy(trace);
        const lambda_sym2 = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        lambda_sym2.* = .{ .symbol = lambda_var };
        const trace_lambda = symbolic.makeBinOp(env.allocator, "*", trace_simp, lambda_sym2) catch return BuiltinError.OutOfMemory;

        // Build det = ad - bc
        const a_copy2 = symbolic.copyExpr(a, env.allocator) catch return BuiltinError.OutOfMemory;
        const d_copy2 = symbolic.copyExpr(d, env.allocator) catch return BuiltinError.OutOfMemory;
        const ad = symbolic.makeBinOp(env.allocator, "*", a_copy2, d_copy2) catch return BuiltinError.OutOfMemory;
        const b_copy = symbolic.copyExpr(b, env.allocator) catch return BuiltinError.OutOfMemory;
        const c_copy = symbolic.copyExpr(c, env.allocator) catch return BuiltinError.OutOfMemory;
        const bc = symbolic.makeBinOp(env.allocator, "*", b_copy, c_copy) catch return BuiltinError.OutOfMemory;
        const det = symbolic.makeBinOp(env.allocator, "-", ad, bc) catch return BuiltinError.OutOfMemory;
        const det_simp = symbolic.simplify(det, env.allocator) catch return BuiltinError.OutOfMemory;
        det.deinit(env.allocator);
        env.allocator.destroy(det);

        // Build λ² - trace*λ + det
        const sub1 = symbolic.makeBinOp(env.allocator, "-", lambda_sq, trace_lambda) catch return BuiltinError.OutOfMemory;
        const poly_expr = symbolic.makeBinOp(env.allocator, "+", sub1, det_simp) catch return BuiltinError.OutOfMemory;

        const result = symbolic.simplify(poly_expr, env.allocator) catch return BuiltinError.OutOfMemory;
        poly_expr.deinit(env.allocator);
        env.allocator.destroy(poly_expr);
        return result;
    }

    // For larger matrices, return symbolic charpoly expression
    var result_list: std.ArrayList(*Expr) = .empty;
    const charpoly_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    charpoly_sym.* = .{ .symbol = "charpoly" };
    result_list.append(env.allocator, charpoly_sym) catch return BuiltinError.OutOfMemory;
    const m_copy = symbolic.copyExpr(m, env.allocator) catch return BuiltinError.OutOfMemory;
    result_list.append(env.allocator, m_copy) catch return BuiltinError.OutOfMemory;
    const lambda_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    lambda_sym.* = .{ .symbol = lambda_var };
    result_list.append(env.allocator, lambda_sym) catch return BuiltinError.OutOfMemory;

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

// ============================================================================
// Polynomial Root Finding
// ============================================================================

pub fn builtin_roots(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (roots poly var) - finds roots of polynomial in var
    // Supports linear and quadratic polynomials with complex roots
    if (args.items.len != 2) return BuiltinError.InvalidArgument;
    if (args.items[1].* != .symbol) return BuiltinError.InvalidArgument;

    const poly = args.items[0];
    const var_name = args.items[1].symbol;

    // Get polynomial coefficients
    const coeffs = symbolic.getCoefficients(poly, var_name, env.allocator) catch return BuiltinError.OutOfMemory;
    defer {
        for (coeffs) |c| {
            c.deinit(env.allocator);
            env.allocator.destroy(c);
        }
        env.allocator.free(coeffs);
    }

    if (coeffs.len == 0) return BuiltinError.InvalidArgument;

    var result_list: std.ArrayList(*Expr) = .empty;
    const roots_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    roots_sym.* = .{ .symbol = "roots" };
    result_list.append(env.allocator, roots_sym) catch return BuiltinError.OutOfMemory;

    const degree = coeffs.len - 1;

    if (degree == 1) {
        // Linear: ax + b = 0, x = -b/a
        const a = coeffs[1];
        const b = coeffs[0];
        if (a.* == .number and b.* == .number) {
            const root_val = -b.number / a.number;
            const root = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            root.* = .{ .number = root_val };
            result_list.append(env.allocator, root) catch return BuiltinError.OutOfMemory;
        } else {
            // Symbolic: -b/a
            const neg_b = symbolic.makeBinOp(env.allocator, "*", blk: {
                const neg1 = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                neg1.* = .{ .number = -1 };
                break :blk neg1;
            }, symbolic.copyExpr(b, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
            const root_expr = symbolic.makeBinOp(env.allocator, "/", neg_b, symbolic.copyExpr(a, env.allocator) catch return BuiltinError.OutOfMemory) catch return BuiltinError.OutOfMemory;
            const root_simp = symbolic.simplify(root_expr, env.allocator) catch return BuiltinError.OutOfMemory;
            root_expr.deinit(env.allocator);
            env.allocator.destroy(root_expr);
            result_list.append(env.allocator, root_simp) catch return BuiltinError.OutOfMemory;
        }
    } else if (degree == 2) {
        // Quadratic: ax² + bx + c = 0
        // x = (-b ± sqrt(b² - 4ac)) / 2a
        const a = coeffs[2];
        const b = coeffs[1];
        const c = coeffs[0];

        if (a.* == .number and b.* == .number and c.* == .number) {
            const av = a.number;
            const bv = b.number;
            const cv = c.number;

            const disc = bv * bv - 4 * av * cv;

            if (disc >= 0) {
                const sqrt_disc = @sqrt(disc);
                const r1 = (-bv + sqrt_disc) / (2 * av);
                const r2 = (-bv - sqrt_disc) / (2 * av);

                const root1 = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                root1.* = .{ .number = r1 };
                result_list.append(env.allocator, root1) catch return BuiltinError.OutOfMemory;

                const root2 = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                root2.* = .{ .number = r2 };
                result_list.append(env.allocator, root2) catch return BuiltinError.OutOfMemory;
            } else {
                // Complex roots
                const sqrt_neg_disc = @sqrt(-disc);
                const real_part = -bv / (2 * av);
                const imag_part = sqrt_neg_disc / (2 * av);

                const c1 = symbolic.makeComplex(env.allocator, real_part, imag_part) catch return BuiltinError.OutOfMemory;
                result_list.append(env.allocator, c1) catch return BuiltinError.OutOfMemory;

                const c2 = symbolic.makeComplex(env.allocator, real_part, -imag_part) catch return BuiltinError.OutOfMemory;
                result_list.append(env.allocator, c2) catch return BuiltinError.OutOfMemory;
            }
        } else {
            // Symbolic - return roots expression with the polynomial
            const poly_copy = symbolic.copyExpr(poly, env.allocator) catch return BuiltinError.OutOfMemory;
            result_list.append(env.allocator, poly_copy) catch return BuiltinError.OutOfMemory;
        }
    } else {
        // Higher degree - return symbolic
        const poly_copy = symbolic.copyExpr(poly, env.allocator) catch return BuiltinError.OutOfMemory;
        result_list.append(env.allocator, poly_copy) catch return BuiltinError.OutOfMemory;
    }

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

// ============================================================================
// Discriminant
// ============================================================================

pub fn builtin_discriminant(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (discriminant poly var) - discriminant of polynomial
    // For quadratic ax² + bx + c: disc = b² - 4ac
    if (args.items.len != 2) return BuiltinError.InvalidArgument;
    if (args.items[1].* != .symbol) return BuiltinError.InvalidArgument;

    const poly = args.items[0];
    const var_name = args.items[1].symbol;

    // Get polynomial coefficients
    const coeffs = symbolic.getCoefficients(poly, var_name, env.allocator) catch return BuiltinError.OutOfMemory;
    defer {
        for (coeffs) |c| {
            c.deinit(env.allocator);
            env.allocator.destroy(c);
        }
        env.allocator.free(coeffs);
    }

    if (coeffs.len < 2) return BuiltinError.InvalidArgument;

    const degree = coeffs.len - 1;

    if (degree == 2) {
        // Quadratic: disc = b² - 4ac
        const a = coeffs[2];
        const b = coeffs[1];
        const c = coeffs[0];

        if (a.* == .number and b.* == .number and c.* == .number) {
            const disc = b.number * b.number - 4 * a.number * c.number;
            const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            result.* = .{ .number = disc };
            return result;
        } else {
            // Symbolic: b² - 4ac
            const b_copy = symbolic.copyExpr(b, env.allocator) catch return BuiltinError.OutOfMemory;
            const b_copy2 = symbolic.copyExpr(b, env.allocator) catch return BuiltinError.OutOfMemory;
            const b_sq = symbolic.makeBinOp(env.allocator, "*", b_copy, b_copy2) catch return BuiltinError.OutOfMemory;

            const four = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            four.* = .{ .number = 4 };
            const a_copy = symbolic.copyExpr(a, env.allocator) catch return BuiltinError.OutOfMemory;
            const c_copy = symbolic.copyExpr(c, env.allocator) catch return BuiltinError.OutOfMemory;
            const four_a = symbolic.makeBinOp(env.allocator, "*", four, a_copy) catch return BuiltinError.OutOfMemory;
            const four_ac = symbolic.makeBinOp(env.allocator, "*", four_a, c_copy) catch return BuiltinError.OutOfMemory;

            const disc_expr = symbolic.makeBinOp(env.allocator, "-", b_sq, four_ac) catch return BuiltinError.OutOfMemory;
            const result = symbolic.simplify(disc_expr, env.allocator) catch return BuiltinError.OutOfMemory;
            disc_expr.deinit(env.allocator);
            env.allocator.destroy(disc_expr);
            return result;
        }
    } else if (degree == 3) {
        // Cubic: disc = 18abcd - 4b³d + b²c² - 4ac³ - 27a²d²
        // For simplicity, return symbolic for now
        var result_list: std.ArrayList(*Expr) = .empty;
        const disc_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        disc_sym.* = .{ .symbol = "discriminant" };
        result_list.append(env.allocator, disc_sym) catch return BuiltinError.OutOfMemory;
        const poly_copy = symbolic.copyExpr(poly, env.allocator) catch return BuiltinError.OutOfMemory;
        result_list.append(env.allocator, poly_copy) catch return BuiltinError.OutOfMemory;
        const var_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        var_sym.* = .{ .symbol = var_name };
        result_list.append(env.allocator, var_sym) catch return BuiltinError.OutOfMemory;

        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .list = result_list };
        return result;
    }

    // Other degrees - return symbolic
    var result_list: std.ArrayList(*Expr) = .empty;
    const disc_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    disc_sym.* = .{ .symbol = "discriminant" };
    result_list.append(env.allocator, disc_sym) catch return BuiltinError.OutOfMemory;
    const poly_copy = symbolic.copyExpr(poly, env.allocator) catch return BuiltinError.OutOfMemory;
    result_list.append(env.allocator, poly_copy) catch return BuiltinError.OutOfMemory;
    const var_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    var_sym.* = .{ .symbol = var_name };
    result_list.append(env.allocator, var_sym) catch return BuiltinError.OutOfMemory;

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

// ============================================================================
// Quaternion Functions
// ============================================================================

/// Helper to check if expression is a quaternion (quat a b c d)
fn isQuaternion(expr: *const Expr) bool {
    if (expr.* != .list) return false;
    if (expr.list.items.len != 5) return false;
    if (expr.list.items[0].* != .symbol) return false;
    return std.mem.eql(u8, expr.list.items[0].symbol, "quat");
}

/// Helper to get quaternion components [a, b, c, d] where q = a + bi + cj + dk
fn getQuatComponents(expr: *const Expr) ?[4]f64 {
    if (!isQuaternion(expr)) return null;
    var components: [4]f64 = undefined;
    for (0..4) |i| {
        if (expr.list.items[i + 1].* != .number) return null;
        components[i] = expr.list.items[i + 1].number;
    }
    return components;
}

/// Helper to create a quaternion expression
fn makeQuaternion(allocator: std.mem.Allocator, a: f64, b: f64, c: f64, d: f64) BuiltinError!*Expr {
    var list: std.ArrayList(*Expr) = .empty;
    const quat_sym = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    quat_sym.* = .{ .symbol = "quat" };
    list.append(allocator, quat_sym) catch return BuiltinError.OutOfMemory;

    const a_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    a_expr.* = .{ .number = a };
    list.append(allocator, a_expr) catch return BuiltinError.OutOfMemory;

    const b_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    b_expr.* = .{ .number = b };
    list.append(allocator, b_expr) catch return BuiltinError.OutOfMemory;

    const c_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    c_expr.* = .{ .number = c };
    list.append(allocator, c_expr) catch return BuiltinError.OutOfMemory;

    const d_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    d_expr.* = .{ .number = d };
    list.append(allocator, d_expr) catch return BuiltinError.OutOfMemory;

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_quat(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (quat a b c d) - creates quaternion a + bi + cj + dk
    if (args.items.len != 4) return BuiltinError.InvalidArgument;
    for (args.items) |arg| {
        if (arg.* != .number) return BuiltinError.InvalidArgument;
    }

    return makeQuaternion(env.allocator, args.items[0].number, args.items[1].number, args.items[2].number, args.items[3].number);
}

pub fn builtin_quat_add(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (quat+ q1 q2) - quaternion addition
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const q1 = getQuatComponents(args.items[0]) orelse return BuiltinError.InvalidArgument;
    const q2 = getQuatComponents(args.items[1]) orelse return BuiltinError.InvalidArgument;

    return makeQuaternion(env.allocator, q1[0] + q2[0], q1[1] + q2[1], q1[2] + q2[2], q1[3] + q2[3]);
}

pub fn builtin_quat_mul(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (quat* q1 q2) - quaternion multiplication (Hamilton product)
    // (a1 + b1i + c1j + d1k)(a2 + b2i + c2j + d2k)
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const q1 = getQuatComponents(args.items[0]) orelse return BuiltinError.InvalidArgument;
    const q2 = getQuatComponents(args.items[1]) orelse return BuiltinError.InvalidArgument;

    const a1 = q1[0];
    const b1 = q1[1];
    const c1 = q1[2];
    const d1 = q1[3];
    const a2 = q2[0];
    const b2 = q2[1];
    const c2 = q2[2];
    const d2 = q2[3];

    // Hamilton product formula
    const a = a1 * a2 - b1 * b2 - c1 * c2 - d1 * d2;
    const b = a1 * b2 + b1 * a2 + c1 * d2 - d1 * c2;
    const c = a1 * c2 - b1 * d2 + c1 * a2 + d1 * b2;
    const d = a1 * d2 + b1 * c2 - c1 * b2 + d1 * a2;

    return makeQuaternion(env.allocator, a, b, c, d);
}

pub fn builtin_quat_conj(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (quat-conj q) - quaternion conjugate: a - bi - cj - dk
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const q = getQuatComponents(args.items[0]) orelse return BuiltinError.InvalidArgument;

    return makeQuaternion(env.allocator, q[0], -q[1], -q[2], -q[3]);
}

pub fn builtin_quat_norm(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (quat-norm q) - quaternion norm: sqrt(a² + b² + c² + d²)
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const q = getQuatComponents(args.items[0]) orelse return BuiltinError.InvalidArgument;

    const norm = @sqrt(q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3]);
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = norm };
    return result;
}

pub fn builtin_quat_inv(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (quat-inv q) - quaternion inverse: conj(q) / |q|²
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const q = getQuatComponents(args.items[0]) orelse return BuiltinError.InvalidArgument;

    const norm_sq = q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3];
    if (norm_sq == 0) return BuiltinError.InvalidArgument;

    return makeQuaternion(env.allocator, q[0] / norm_sq, -q[1] / norm_sq, -q[2] / norm_sq, -q[3] / norm_sq);
}

pub fn builtin_quat_scalar(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (quat-scalar q) - gets scalar (real) part
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const q = getQuatComponents(args.items[0]) orelse return BuiltinError.InvalidArgument;

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = q[0] };
    return result;
}

pub fn builtin_quat_vector(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (quat-vector q) - gets vector (imaginary) part as (vector b c d)
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const q = getQuatComponents(args.items[0]) orelse return BuiltinError.InvalidArgument;

    var list: std.ArrayList(*Expr) = .empty;
    const vec_sym = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    vec_sym.* = .{ .symbol = "vector" };
    list.append(env.allocator, vec_sym) catch return BuiltinError.OutOfMemory;

    const b_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    b_expr.* = .{ .number = q[1] };
    list.append(env.allocator, b_expr) catch return BuiltinError.OutOfMemory;

    const c_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    c_expr.* = .{ .number = q[2] };
    list.append(env.allocator, c_expr) catch return BuiltinError.OutOfMemory;

    const d_expr = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    d_expr.* = .{ .number = q[3] };
    list.append(env.allocator, d_expr) catch return BuiltinError.OutOfMemory;

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

// ============================================================================
// Finite Field GF(p) Functions
// ============================================================================

/// Helper to check if expression is a GF element (gf value p)
fn isGfElement(expr: *const Expr) bool {
    if (expr.* != .list) return false;
    if (expr.list.items.len != 3) return false;
    if (expr.list.items[0].* != .symbol) return false;
    return std.mem.eql(u8, expr.list.items[0].symbol, "gf");
}

/// Helper to get GF element value and modulus
fn getGfComponents(expr: *const Expr) ?struct { value: i64, p: i64 } {
    if (!isGfElement(expr)) return null;
    if (expr.list.items[1].* != .number) return null;
    if (expr.list.items[2].* != .number) return null;
    const v = expr.list.items[1].number;
    const p = expr.list.items[2].number;
    // Reject non-integers and out-of-range values (no unchecked casts)
    if (v != @floor(v) or p != @floor(p)) return null;
    if (@abs(v) > 9.0e15 or @abs(p) > 9.0e15) return null;
    return .{
        .value = @intFromFloat(v),
        .p = @intFromFloat(p),
    };
}

/// Helper to create a GF element
fn makeGfElement(allocator: std.mem.Allocator, value: i64, p: i64) BuiltinError!*Expr {
    var list: std.ArrayList(*Expr) = .empty;
    const gf_sym = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    gf_sym.* = .{ .symbol = "gf" };
    list.append(allocator, gf_sym) catch return BuiltinError.OutOfMemory;

    // Normalize value to [0, p-1]
    var normalized = @mod(value, p);
    if (normalized < 0) normalized += p;

    const val_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    val_expr.* = .{ .number = @floatFromInt(normalized) };
    list.append(allocator, val_expr) catch return BuiltinError.OutOfMemory;

    const p_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    p_expr.* = .{ .number = @floatFromInt(p) };
    list.append(allocator, p_expr) catch return BuiltinError.OutOfMemory;

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_gf(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (gf value p) - creates element in GF(p); p must be a prime
    if (args.items.len != 2) return BuiltinError.InvalidArgument;
    if (args.items[0].* != .number) return BuiltinError.InvalidArgument;
    if (args.items[1].* != .number) return BuiltinError.InvalidArgument;

    // Both value and modulus must be integers (no silent truncation)
    if (args.items[0].number != @floor(args.items[0].number)) return BuiltinError.InvalidArgument;
    if (args.items[1].number != @floor(args.items[1].number)) return BuiltinError.InvalidArgument;
    if (@abs(args.items[0].number) > 9.0e15 or args.items[1].number > 9.0e15) return BuiltinError.InvalidArgument;

    const value: i64 = @intFromFloat(args.items[0].number);
    const p: i64 = @intFromFloat(args.items[1].number);

    if (p <= 1) return BuiltinError.InvalidArgument; // p must be > 1
    // GF(p) is only a field for prime p
    if (!isPrime(@intCast(p))) return BuiltinError.InvalidArgument;

    return makeGfElement(env.allocator, value, p);
}

pub fn builtin_gf_add(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (gf+ a b) - addition in GF(p)
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const a = getGfComponents(args.items[0]) orelse return BuiltinError.InvalidArgument;
    const b = getGfComponents(args.items[1]) orelse return BuiltinError.InvalidArgument;

    if (a.p != b.p) return BuiltinError.InvalidArgument; // Must be same field

    return makeGfElement(env.allocator, a.value + b.value, a.p);
}

pub fn builtin_gf_sub(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (gf- a b) - subtraction in GF(p)
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const a = getGfComponents(args.items[0]) orelse return BuiltinError.InvalidArgument;
    const b = getGfComponents(args.items[1]) orelse return BuiltinError.InvalidArgument;

    if (a.p != b.p) return BuiltinError.InvalidArgument;

    return makeGfElement(env.allocator, a.value - b.value, a.p);
}

pub fn builtin_gf_mul(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (gf* a b) - multiplication in GF(p)
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const a = getGfComponents(args.items[0]) orelse return BuiltinError.InvalidArgument;
    const b = getGfComponents(args.items[1]) orelse return BuiltinError.InvalidArgument;

    if (a.p != b.p) return BuiltinError.InvalidArgument;

    return makeGfElement(env.allocator, a.value * b.value, a.p);
}

pub fn builtin_gf_div(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (gf/ a b) - division in GF(p): a * b^(-1)
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const a = getGfComponents(args.items[0]) orelse return BuiltinError.InvalidArgument;
    const b = getGfComponents(args.items[1]) orelse return BuiltinError.InvalidArgument;

    if (a.p != b.p) return BuiltinError.InvalidArgument;
    if (b.value == 0) return BuiltinError.InvalidArgument; // Division by zero

    // Find multiplicative inverse of b using extended Euclidean algorithm
    const inv = modInverse(b.value, b.p) orelse return BuiltinError.InvalidArgument;

    return makeGfElement(env.allocator, a.value * inv, a.p);
}

/// Compute modular inverse using extended Euclidean algorithm
fn modInverse(a: i64, m: i64) ?i64 {
    var old_r: i64 = a;
    var r: i64 = m;
    var old_s: i64 = 1;
    var s: i64 = 0;

    while (r != 0) {
        const quotient = @divTrunc(old_r, r);
        const temp_r = r;
        r = old_r - quotient * r;
        old_r = temp_r;

        const temp_s = s;
        s = old_s - quotient * s;
        old_s = temp_s;
    }

    if (old_r != 1) return null; // No inverse exists (not coprime)

    if (old_s < 0) old_s += m;
    return old_s;
}

pub fn builtin_gf_pow(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (gf^ a n) - exponentiation in GF(p): a^n mod p
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const a = getGfComponents(args.items[0]) orelse return BuiltinError.InvalidArgument;
    if (args.items[1].* != .number) return BuiltinError.InvalidArgument;

    var n: i64 = @intFromFloat(args.items[1].number);
    const p = a.p;

    if (n < 0) {
        // Negative exponent: a^(-n) = (a^(-1))^n
        const inv = modInverse(a.value, p) orelse return BuiltinError.InvalidArgument;
        n = -n;
        const result = modPow(inv, @intCast(n), p);
        return makeGfElement(env.allocator, result, p);
    }

    const result = modPow(a.value, @intCast(n), p);
    return makeGfElement(env.allocator, result, p);
}

/// Modular exponentiation using binary method
fn modPow(base: i64, exp: u64, m: i64) i64 {
    if (m == 1) return 0;

    var result: i64 = 1;
    var b = @mod(base, m);
    var e = exp;

    while (e > 0) {
        if (e & 1 == 1) {
            result = @mod(result * b, m);
        }
        e >>= 1;
        b = @mod(b * b, m);
    }

    return result;
}

pub fn builtin_gf_inv(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (gf-inv a) - multiplicative inverse in GF(p)
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const a = getGfComponents(args.items[0]) orelse return BuiltinError.InvalidArgument;

    if (a.value == 0) return BuiltinError.InvalidArgument; // 0 has no inverse

    const inv = modInverse(a.value, a.p) orelse return BuiltinError.InvalidArgument;

    return makeGfElement(env.allocator, inv, a.p);
}

pub fn builtin_gf_neg(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (gf-neg a) - additive inverse in GF(p)
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const a = getGfComponents(args.items[0]) orelse return BuiltinError.InvalidArgument;

    return makeGfElement(env.allocator, -a.value, a.p);
}

// ============================================================================
// Special Functions (Gamma, Beta, Error Function, Bessel)
// ============================================================================

/// Lanczos approximation coefficients for gamma function
const lanczos_g = 7;
const lanczos_coefficients = [_]f64{
    0.99999999999980993,
    676.5203681218851,
    -1259.1392167224028,
    771.32342877765313,
    -176.61502916214059,
    12.507343278686905,
    -0.13857109526572012,
    9.9843695780195716e-6,
    1.5056327351493116e-7,
};

/// Compute gamma function using Lanczos approximation
fn gammaLanczos(z: f64) f64 {
    if (z < 0.5) {
        // Use reflection formula: Gamma(1-z) * Gamma(z) = pi / sin(pi*z)
        return std.math.pi / (@sin(std.math.pi * z) * gammaLanczos(1.0 - z));
    }

    const z_adj = z - 1.0;
    var x = lanczos_coefficients[0];
    for (1..lanczos_coefficients.len) |i| {
        x += lanczos_coefficients[i] / (z_adj + @as(f64, @floatFromInt(i)));
    }

    const t = z_adj + @as(f64, lanczos_g) + 0.5;
    return @sqrt(2.0 * std.math.pi) * std.math.pow(f64, t, z_adj + 0.5) * @exp(-t) * x;
}

pub fn builtin_gamma(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    if (numericF64(args.items[0])) |arg_value| {
        const z = arg_value;
        // Check for poles (non-positive integers)
        if (z <= 0 and @floor(z) == z) return BuiltinError.InvalidArgument;
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = gammaLanczos(z) };
        return result;
    }

    // Symbolic case
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "gamma" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_beta(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // Beta(a, b) = Gamma(a) * Gamma(b) / Gamma(a + b)
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    if (args.items[0].* == .number and args.items[1].* == .number) {
        const a = args.items[0].number;
        const b = args.items[1].number;
        if (a <= 0 or b <= 0) return BuiltinError.InvalidArgument;
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = gammaLanczos(a) * gammaLanczos(b) / gammaLanczos(a + b) };
        return result;
    }

    // Symbolic case
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "beta" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    for (args.items) |arg| {
        const copy = symbolic.copyExpr(arg, env.allocator) catch return BuiltinError.OutOfMemory;
        list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

/// Error function approximation using Horner's method
fn erfApprox(x: f64) f64 {
    // Abramowitz and Stegun approximation 7.1.26
    const a1: f64 = 0.254829592;
    const a2: f64 = -0.284496736;
    const a3: f64 = 1.421413741;
    const a4: f64 = -1.453152027;
    const a5: f64 = 1.061405429;
    const p: f64 = 0.3275911;

    const sign: f64 = if (x < 0) -1.0 else 1.0;
    const abs_x = @abs(x);

    const t = 1.0 / (1.0 + p * abs_x);
    const y = 1.0 - (((((a5 * t + a4) * t) + a3) * t + a2) * t + a1) * t * @exp(-abs_x * abs_x);

    return sign * y;
}

pub fn builtin_erf(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    if (numericF64(args.items[0])) |arg_value| {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = erfApprox(arg_value) };
        return result;
    }

    // Symbolic case
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "erf" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_erfc(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // erfc(x) = 1 - erf(x)
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    if (numericF64(args.items[0])) |arg_value| {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = 1.0 - erfApprox(arg_value) };
        return result;
    }

    // Symbolic case
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "erfc" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

/// Bessel function J_n(x) of the first kind using series expansion
fn besselJ(n: i32, x: f64) f64 {
    if (x == 0) {
        return if (n == 0) 1.0 else 0.0;
    }

    const n_f: f64 = @floatFromInt(n);

    // Series expansion: J_n(x) = (x/2)^n * sum_{k=0}^inf (-1)^k * (x/2)^{2k} / (k! * (n+k)!)
    var sum: f64 = 0.0;
    var term: f64 = 1.0 / gammaLanczos(n_f + 1.0);
    const half_x = x / 2.0;
    const half_x_sq = half_x * half_x;

    var k: i32 = 0;
    while (k < 100) : (k += 1) {
        sum += term;
        const k_f: f64 = @floatFromInt(k);
        term *= -half_x_sq / ((k_f + 1.0) * (n_f + k_f + 1.0));
        if (@abs(term) < 1e-15 * @abs(sum)) break;
    }

    return std.math.pow(f64, half_x, n_f) * sum;
}

/// Bessel function Y_n(x) of the second kind
fn besselY(n: i32, x: f64) f64 {
    if (x <= 0) return std.math.nan(f64);

    // For integer order: Y_n(x) = (J_n(x)*cos(n*pi) - J_{-n}(x)) / sin(n*pi)
    // This limit gives the correct result
    // Using Neumann's formula for integer n
    const euler_gamma = 0.5772156649015329;

    if (n == 0) {
        // Y_0(x) approximation
        return (2.0 / std.math.pi) * ((@log(x / 2.0) + euler_gamma) * besselJ(0, x) - besselY0Series(x));
    }

    // General formula using recurrence
    var y_prev = besselY0Approx(x);
    var y_curr = besselY1Approx(x);

    if (n == 0) return y_prev;
    if (n == 1) return y_curr;

    var i: i32 = 1;
    while (i < n) : (i += 1) {
        const i_f: f64 = @floatFromInt(i);
        const y_next = (2.0 * i_f / x) * y_curr - y_prev;
        y_prev = y_curr;
        y_curr = y_next;
    }

    return y_curr;
}

fn besselY0Series(x: f64) f64 {
    // Series for the non-logarithmic part of Y_0
    var sum: f64 = 0.0;
    var term: f64 = 1.0;
    const half_x_sq = (x / 2.0) * (x / 2.0);
    var harmonic: f64 = 0.0;

    var k: i32 = 1;
    while (k < 50) : (k += 1) {
        const k_f: f64 = @floatFromInt(k);
        harmonic += 1.0 / k_f;
        term *= -half_x_sq / (k_f * k_f);
        sum += term * harmonic;
    }

    return sum;
}

fn besselY0Approx(x: f64) f64 {
    const euler_gamma = 0.5772156649015329;
    return (2.0 / std.math.pi) * ((@log(x / 2.0) + euler_gamma) * besselJ(0, x)) - (2.0 / std.math.pi) * besselY0Series(x);
}

fn besselY1Approx(x: f64) f64 {
    // Use recurrence from Y_0
    // Y_1(x) can be computed from derivative relationship
    const h = 1e-6;
    return (besselY0Approx(x + h) - besselY0Approx(x - h)) / (2.0 * h) + besselJ(0, x) / x;
}

pub fn builtin_besselj(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (besselj n x) - Bessel function of first kind
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    if (args.items[0].* == .number and args.items[1].* == .number) {
        const n = args.items[0].number;
        const x = args.items[1].number;
        const n_int: i32 = @intFromFloat(n);
        if (@as(f64, @floatFromInt(n_int)) != n) return BuiltinError.InvalidArgument; // n must be integer
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = besselJ(n_int, x) };
        return result;
    }

    // Symbolic case
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "besselj" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    for (args.items) |arg| {
        const copy = symbolic.copyExpr(arg, env.allocator) catch return BuiltinError.OutOfMemory;
        list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_bessely(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (bessely n x) - Bessel function of second kind
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    if (args.items[0].* == .number and args.items[1].* == .number) {
        const n = args.items[0].number;
        const x = args.items[1].number;
        const n_int: i32 = @intFromFloat(n);
        if (@as(f64, @floatFromInt(n_int)) != n) return BuiltinError.InvalidArgument;
        if (x <= 0) return BuiltinError.InvalidArgument;
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = besselY(n_int, x) };
        return result;
    }

    // Symbolic case
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "bessely" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    for (args.items) |arg| {
        const copy = symbolic.copyExpr(arg, env.allocator) catch return BuiltinError.OutOfMemory;
        list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    }
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

/// Digamma function (psi) - derivative of ln(Gamma)
fn digamma(x: f64) f64 {
    if (x <= 0 and @floor(x) == x) return std.math.nan(f64);

    // For small x, use recurrence: psi(x+1) = psi(x) + 1/x
    var result: f64 = 0.0;
    var z = x;

    while (z < 6) {
        result -= 1.0 / z;
        z += 1.0;
    }

    // Asymptotic expansion for large z
    const z2 = z * z;
    result += @log(z) - 1.0 / (2.0 * z) - 1.0 / (12.0 * z2) + 1.0 / (120.0 * z2 * z2);

    return result;
}

pub fn builtin_digamma(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    if (numericF64(args.items[0])) |arg_value| {
        const x = arg_value;
        if (x <= 0 and @floor(x) == x) return BuiltinError.InvalidArgument;
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = digamma(x) };
        return result;
    }

    // Symbolic case
    var list: std.ArrayList(*Expr) = .empty;
    const op = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "digamma" };
    list.append(env.allocator, op) catch return BuiltinError.OutOfMemory;
    const copy = symbolic.copyExpr(args.items[0], env.allocator) catch return BuiltinError.OutOfMemory;
    list.append(env.allocator, copy) catch return BuiltinError.OutOfMemory;
    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

// ============================================================================
// LaTeX Output Export
// ============================================================================

pub fn builtin_latex(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (latex expr) - converts expression to LaTeX string
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(env.allocator);

    exprToLatex(args.items[0], &buf, env.allocator) catch return BuiltinError.OutOfMemory;

    // Create owned_symbol expression with the LaTeX string
    // Using owned_symbol ensures the string is freed on deinit
    const latex_str = buf.toOwnedSlice(env.allocator) catch return BuiltinError.OutOfMemory;

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .owned_symbol = latex_str };
    return result;
}

const LatexError = error{OutOfMemory};

fn exprToLatex(expr: *const Expr, buf: *std.ArrayList(u8), allocator: std.mem.Allocator) LatexError!void {
    switch (expr.*) {
        .dict => |d| {
            buf.appendSlice(allocator, "\\{") catch return error.OutOfMemory;
            var it = d.map.iterator();
            var first = true;
            while (it.next()) |entry| {
                if (!first) buf.appendSlice(allocator, ",\\ ") catch return error.OutOfMemory;
                first = false;
                buf.appendSlice(allocator, "\\text{") catch return error.OutOfMemory;
                buf.appendSlice(allocator, entry.key_ptr.*) catch return error.OutOfMemory;
                buf.appendSlice(allocator, "}: ") catch return error.OutOfMemory;
                try exprToLatex(entry.value_ptr.*, buf, allocator);
            }
            buf.appendSlice(allocator, "\\}") catch return error.OutOfMemory;
        },
        .big => |b| {
            const text = b.toConst().toStringAlloc(allocator, 10, .lower) catch return error.OutOfMemory;
            defer allocator.free(text);
            buf.appendSlice(allocator, text) catch return error.OutOfMemory;
        },
        .string => |s| {
            buf.appendSlice(allocator, "\\text{``") catch return error.OutOfMemory;
            buf.appendSlice(allocator, s) catch return error.OutOfMemory;
            buf.appendSlice(allocator, "''}") catch return error.OutOfMemory;
        },
        .number => |n| {
            // Format number, removing trailing zeros for integers
            // (range-checked so huge floats can't crash the conversion)
            var num_buf: [64]u8 = undefined;
            if (n == @floor(n) and @abs(n) < 1e15) {
                const n_int: i64 = @intFromFloat(n);
                const formatted = std.fmt.bufPrint(&num_buf, "{d}", .{n_int}) catch return error.OutOfMemory;
                buf.appendSlice(allocator, formatted) catch return error.OutOfMemory;
            } else if (@abs(n) >= 1e15) {
                // Scientific notation for very large magnitudes
                const formatted = std.fmt.bufPrint(&num_buf, "{e}", .{n}) catch return error.OutOfMemory;
                buf.appendSlice(allocator, formatted) catch return error.OutOfMemory;
            } else {
                const formatted = std.fmt.bufPrint(&num_buf, "{d}", .{n}) catch return error.OutOfMemory;
                buf.appendSlice(allocator, formatted) catch return error.OutOfMemory;
            }
        },
        .symbol, .owned_symbol => |s| {
            // Handle special symbols
            if (std.mem.eql(u8, s, "pi")) {
                buf.appendSlice(allocator, "\\pi") catch return error.OutOfMemory;
            } else if (std.mem.eql(u8, s, "e")) {
                buf.appendSlice(allocator, "e") catch return error.OutOfMemory;
            } else if (std.mem.eql(u8, s, "inf")) {
                buf.appendSlice(allocator, "\\infty") catch return error.OutOfMemory;
            } else if (s.len == 1) {
                // Single letter variables stay as-is
                buf.appendSlice(allocator, s) catch return error.OutOfMemory;
            } else {
                // Multi-letter symbols use \text{}
                buf.appendSlice(allocator, "\\text{") catch return error.OutOfMemory;
                buf.appendSlice(allocator, s) catch return error.OutOfMemory;
                buf.appendSlice(allocator, "}") catch return error.OutOfMemory;
            }
        },
        .lambda => |lam| {
            // Render as \lambda x, y . body
            buf.appendSlice(allocator, "\\lambda ") catch return error.OutOfMemory;
            for (lam.params.items, 0..) |param, i| {
                if (i > 0) buf.appendSlice(allocator, ", ") catch return error.OutOfMemory;
                buf.appendSlice(allocator, param) catch return error.OutOfMemory;
            }
            buf.appendSlice(allocator, " . ") catch return error.OutOfMemory;
            try exprToLatex(lam.body, buf, allocator);
        },
        .list => |lst| {
            if (lst.items.len == 0) {
                buf.appendSlice(allocator, "()") catch return error.OutOfMemory;
                return;
            }

            const op = lst.items[0];
            if (op.* == .symbol) {
                const op_name = op.symbol;

                // Binary operators
                if (std.mem.eql(u8, op_name, "+")) {
                    if (lst.items.len > 1) {
                        try exprToLatex(lst.items[1], buf, allocator);
                        for (lst.items[2..]) |arg| {
                            buf.appendSlice(allocator, " + ") catch return error.OutOfMemory;
                            try exprToLatex(arg, buf, allocator);
                        }
                    }
                } else if (std.mem.eql(u8, op_name, "-")) {
                    if (lst.items.len == 2) {
                        buf.appendSlice(allocator, "-") catch return error.OutOfMemory;
                        try exprToLatex(lst.items[1], buf, allocator);
                    } else if (lst.items.len > 2) {
                        try exprToLatex(lst.items[1], buf, allocator);
                        for (lst.items[2..]) |arg| {
                            buf.appendSlice(allocator, " - ") catch return error.OutOfMemory;
                            try exprToLatex(arg, buf, allocator);
                        }
                    }
                } else if (std.mem.eql(u8, op_name, "*")) {
                    if (lst.items.len > 1) {
                        try wrapIfNeeded(lst.items[1], buf, allocator);
                        for (lst.items[2..]) |arg| {
                            buf.appendSlice(allocator, " \\cdot ") catch return error.OutOfMemory;
                            try wrapIfNeeded(arg, buf, allocator);
                        }
                    }
                } else if (std.mem.eql(u8, op_name, "/")) {
                    if (lst.items.len == 3) {
                        buf.appendSlice(allocator, "\\frac{") catch return error.OutOfMemory;
                        try exprToLatex(lst.items[1], buf, allocator);
                        buf.appendSlice(allocator, "}{") catch return error.OutOfMemory;
                        try exprToLatex(lst.items[2], buf, allocator);
                        buf.appendSlice(allocator, "}") catch return error.OutOfMemory;
                    }
                } else if (std.mem.eql(u8, op_name, "^")) {
                    if (lst.items.len == 3) {
                        // x^{0.5} renders as \sqrt{x}
                        if (lst.items[2].* == .number and lst.items[2].number == 0.5) {
                            buf.appendSlice(allocator, "\\sqrt{") catch return error.OutOfMemory;
                            try exprToLatex(lst.items[1], buf, allocator);
                            buf.appendSlice(allocator, "}") catch return error.OutOfMemory;
                        } else {
                            try wrapIfNeeded(lst.items[1], buf, allocator);
                            buf.appendSlice(allocator, "^{") catch return error.OutOfMemory;
                            try exprToLatex(lst.items[2], buf, allocator);
                            buf.appendSlice(allocator, "}") catch return error.OutOfMemory;
                        }
                    }
                }
                // Functions
                else if (std.mem.eql(u8, op_name, "sqrt")) {
                    buf.appendSlice(allocator, "\\sqrt{") catch return error.OutOfMemory;
                    if (lst.items.len > 1) try exprToLatex(lst.items[1], buf, allocator);
                    buf.appendSlice(allocator, "}") catch return error.OutOfMemory;
                } else if (std.mem.eql(u8, op_name, "sin") or std.mem.eql(u8, op_name, "cos") or
                    std.mem.eql(u8, op_name, "tan") or std.mem.eql(u8, op_name, "ln") or
                    std.mem.eql(u8, op_name, "exp") or std.mem.eql(u8, op_name, "log"))
                {
                    buf.appendSlice(allocator, "\\") catch return error.OutOfMemory;
                    buf.appendSlice(allocator, op_name) catch return error.OutOfMemory;
                    buf.appendSlice(allocator, "{") catch return error.OutOfMemory;
                    if (lst.items.len > 1) try exprToLatex(lst.items[1], buf, allocator);
                    buf.appendSlice(allocator, "}") catch return error.OutOfMemory;
                }
                // Matrix
                else if (std.mem.eql(u8, op_name, "matrix")) {
                    buf.appendSlice(allocator, "\\begin{pmatrix}") catch return error.OutOfMemory;
                    for (lst.items[1..], 0..) |row, i| {
                        if (i > 0) buf.appendSlice(allocator, " \\\\ ") catch return error.OutOfMemory;
                        if (row.* == .list) {
                            for (row.list.items, 0..) |elem, j| {
                                if (j > 0) buf.appendSlice(allocator, " & ") catch return error.OutOfMemory;
                                try exprToLatex(elem, buf, allocator);
                            }
                        }
                    }
                    buf.appendSlice(allocator, "\\end{pmatrix}") catch return error.OutOfMemory;
                }
                // Vector
                else if (std.mem.eql(u8, op_name, "vector")) {
                    buf.appendSlice(allocator, "\\begin{pmatrix}") catch return error.OutOfMemory;
                    for (lst.items[1..], 0..) |elem, i| {
                        if (i > 0) buf.appendSlice(allocator, " \\\\ ") catch return error.OutOfMemory;
                        try exprToLatex(elem, buf, allocator);
                    }
                    buf.appendSlice(allocator, "\\end{pmatrix}") catch return error.OutOfMemory;
                }
                // Exact rational
                else if (std.mem.eql(u8, op_name, "rational")) {
                    if (lst.items.len == 3) {
                        buf.appendSlice(allocator, "\\frac{") catch return error.OutOfMemory;
                        try exprToLatex(lst.items[1], buf, allocator);
                        buf.appendSlice(allocator, "}{") catch return error.OutOfMemory;
                        try exprToLatex(lst.items[2], buf, allocator);
                        buf.appendSlice(allocator, "}") catch return error.OutOfMemory;
                    }
                }
                // Complex number
                else if (std.mem.eql(u8, op_name, "complex")) {
                    if (lst.items.len == 3) {
                        try exprToLatex(lst.items[1], buf, allocator);
                        if (lst.items[2].* == .number and lst.items[2].number >= 0) {
                            buf.appendSlice(allocator, " + ") catch return error.OutOfMemory;
                        }
                        try exprToLatex(lst.items[2], buf, allocator);
                        buf.appendSlice(allocator, "i") catch return error.OutOfMemory;
                    }
                }
                // Integral
                else if (std.mem.eql(u8, op_name, "integrate") or std.mem.eql(u8, op_name, "integral")) {
                    buf.appendSlice(allocator, "\\int ") catch return error.OutOfMemory;
                    if (lst.items.len > 1) try exprToLatex(lst.items[1], buf, allocator);
                    buf.appendSlice(allocator, " \\, d") catch return error.OutOfMemory;
                    if (lst.items.len > 2 and lst.items[2].* == .symbol) {
                        buf.appendSlice(allocator, lst.items[2].symbol) catch return error.OutOfMemory;
                    } else {
                        buf.appendSlice(allocator, "x") catch return error.OutOfMemory;
                    }
                }
                // Derivative
                else if (std.mem.eql(u8, op_name, "diff")) {
                    buf.appendSlice(allocator, "\\frac{d}{d") catch return error.OutOfMemory;
                    if (lst.items.len > 2 and lst.items[2].* == .symbol) {
                        buf.appendSlice(allocator, lst.items[2].symbol) catch return error.OutOfMemory;
                    } else {
                        buf.appendSlice(allocator, "x") catch return error.OutOfMemory;
                    }
                    buf.appendSlice(allocator, "}\\left(") catch return error.OutOfMemory;
                    if (lst.items.len > 1) try exprToLatex(lst.items[1], buf, allocator);
                    buf.appendSlice(allocator, "\\right)") catch return error.OutOfMemory;
                }
                // Sum
                else if (std.mem.eql(u8, op_name, "sum")) {
                    buf.appendSlice(allocator, "\\sum ") catch return error.OutOfMemory;
                    if (lst.items.len > 1) try exprToLatex(lst.items[1], buf, allocator);
                }
                // Default: function notation
                else {
                    buf.appendSlice(allocator, "\\text{") catch return error.OutOfMemory;
                    buf.appendSlice(allocator, op_name) catch return error.OutOfMemory;
                    buf.appendSlice(allocator, "}(") catch return error.OutOfMemory;
                    for (lst.items[1..], 0..) |arg, i| {
                        if (i > 0) buf.appendSlice(allocator, ", ") catch return error.OutOfMemory;
                        try exprToLatex(arg, buf, allocator);
                    }
                    buf.appendSlice(allocator, ")") catch return error.OutOfMemory;
                }
            } else {
                // Non-symbol first element
                buf.appendSlice(allocator, "(") catch return error.OutOfMemory;
                for (lst.items, 0..) |item, i| {
                    if (i > 0) buf.appendSlice(allocator, " ") catch return error.OutOfMemory;
                    try exprToLatex(item, buf, allocator);
                }
                buf.appendSlice(allocator, ")") catch return error.OutOfMemory;
            }
        },
    }
}

fn wrapIfNeeded(expr: *const Expr, buf: *std.ArrayList(u8), allocator: std.mem.Allocator) LatexError!void {
    // Wrap in parentheses if it's an addition/subtraction
    const needs_wrap = expr.* == .list and expr.list.items.len > 0 and
        expr.list.items[0].* == .symbol and
        (std.mem.eql(u8, expr.list.items[0].symbol, "+") or std.mem.eql(u8, expr.list.items[0].symbol, "-"));

    if (needs_wrap) buf.appendSlice(allocator, "\\left(") catch return error.OutOfMemory;
    try exprToLatex(expr, buf, allocator);
    if (needs_wrap) buf.appendSlice(allocator, "\\right)") catch return error.OutOfMemory;
}

// ============================================================================
// Differential Equation Solver (dsolve)
// ============================================================================

pub fn builtin_dsolve(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (dsolve ode y x) - solve ODE for y(x)
    // ODE format: (= (diff y x) rhs) where rhs is dy/dx
    // Or: (= (+ (diff y x) (* P y)) Q) for first-order linear
    if (args.items.len < 3) return BuiltinError.InvalidArgument;

    const ode = args.items[0];
    const y_var = args.items[1];
    const x_var = args.items[2];

    if (y_var.* != .symbol and y_var.* != .owned_symbol) return BuiltinError.InvalidArgument;
    if (x_var.* != .symbol and x_var.* != .owned_symbol) return BuiltinError.InvalidArgument;

    const y_name = if (y_var.* == .symbol) y_var.symbol else y_var.owned_symbol;
    const x_name = if (x_var.* == .symbol) x_var.symbol else x_var.owned_symbol;

    // Check if it's an equation (= lhs rhs), or the residual form
    // (- (diff y x) rhs) meaning dy/dx - rhs = 0
    if (ode.* == .list and ode.list.items.len == 3) {
        const op = ode.list.items[0];
        if (op.* == .symbol and
            (std.mem.eql(u8, op.symbol, "=") or std.mem.eql(u8, op.symbol, "-")))
        {
            const lhs = ode.list.items[1];
            const rhs = ode.list.items[2];

            // Check if lhs is (diff y x) - i.e., y' = f(x,y)
            if (isDiffExpr(lhs, y_name, x_name)) {
                // dy/dx = rhs
                return solveDifferentialEquation(rhs, y_name, x_name, env);
            }
        }
    }

    // If not recognized, return symbolic form
    return createSymbolicDsolve(ode, y_var, x_var, env);
}

fn isDiffExpr(expr: *const Expr, y_name: []const u8, x_name: []const u8) bool {
    if (expr.* != .list) return false;
    const lst = expr.list;
    if (lst.items.len != 3) return false;
    const op = lst.items[0];
    if (op.* != .symbol) return false;
    if (!std.mem.eql(u8, op.symbol, "diff")) return false;

    // Check it's diff of y with respect to x
    const arg1 = lst.items[1];
    const arg2 = lst.items[2];
    if (arg1.* != .symbol) return false;
    if (arg2.* != .symbol) return false;
    return std.mem.eql(u8, arg1.symbol, y_name) and std.mem.eql(u8, arg2.symbol, x_name);
}

fn solveDifferentialEquation(rhs: *const Expr, y_name: []const u8, x_name: []const u8, env: *Env) BuiltinError!*Expr {
    // Check if RHS contains y (dependent variable)
    const contains_y = symbolic.containsVariable(rhs, y_name);

    if (!contains_y) {
        // dy/dx = f(x) - simple integration
        // Solution: y = integral(f(x), x) + C
        return solveByDirectIntegration(rhs, y_name, x_name, env);
    }

    // Try separable: dy/dx = f(x) * g(y)
    if (trySeparable(rhs, y_name, x_name, env)) |solution| {
        return solution;
    }

    // Try first-order linear: dy/dx = P(x)*y + Q(x) => dy/dx - P*y = Q
    if (tryLinearFirstOrder(rhs, y_name, x_name, env)) |solution| {
        return solution;
    }

    // Can't solve, return symbolic
    return createSymbolicResult(rhs, y_name, x_name, env);
}

fn solveByDirectIntegration(rhs: *const Expr, y_name: []const u8, x_name: []const u8, env: *Env) BuiltinError!*Expr {
    const allocator = env.allocator;

    // y = integral(rhs, x) + C
    const integrated = symbolic.integrate(rhs, x_name, allocator) catch return BuiltinError.OutOfMemory;
    defer {
        integrated.deinit(allocator);
        allocator.destroy(integrated);
    }

    // Create: (+ integral C)
    var result_list: std.ArrayList(*Expr) = .empty;
    errdefer {
        for (result_list.items) |item| {
            item.deinit(allocator);
            allocator.destroy(item);
        }
        result_list.deinit(allocator);
    }

    const plus_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    plus_op.* = .{ .symbol = "+" };
    result_list.append(allocator, plus_op) catch return BuiltinError.OutOfMemory;

    const integrated_copy = symbolic.copyExpr(integrated, allocator) catch return BuiltinError.OutOfMemory;
    result_list.append(allocator, integrated_copy) catch return BuiltinError.OutOfMemory;

    const c_const = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    c_const.* = .{ .symbol = "C" };
    result_list.append(allocator, c_const) catch return BuiltinError.OutOfMemory;

    const solution_rhs = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    solution_rhs.* = .{ .list = result_list };

    // Simplify the result
    const simplified = symbolic.simplify(solution_rhs, allocator) catch return BuiltinError.OutOfMemory;
    solution_rhs.deinit(allocator);
    allocator.destroy(solution_rhs);

    // Create equation: (= y solution)
    return createEquation(y_name, simplified, env);
}

fn trySeparable(rhs: *const Expr, y_name: []const u8, x_name: []const u8, env: *Env) ?*Expr {
    // Check if rhs is f(x) * g(y) or f(x) / h(y)
    if (rhs.* != .list) return null;
    const lst = rhs.list;
    if (lst.items.len != 3) return null;

    const op = lst.items[0];
    if (op.* != .symbol) return null;

    if (std.mem.eql(u8, op.symbol, "*")) {
        // dy/dx = f(x) * g(y)
        const arg1 = lst.items[1];
        const arg2 = lst.items[2];

        const arg1_has_y = symbolic.containsVariable(arg1, y_name);
        const arg1_has_x = symbolic.containsVariable(arg1, x_name);
        const arg2_has_y = symbolic.containsVariable(arg2, y_name);
        const arg2_has_x = symbolic.containsVariable(arg2, x_name);

        if (!arg1_has_y and arg1_has_x and arg2_has_y and !arg2_has_x) {
            // f(x) = arg1, g(y) = arg2
            // Solution: integral(1/g(y), y) = integral(f(x), x) + C
            return solveSeparable(arg1, arg2, y_name, x_name, env) catch return null;
        } else if (arg1_has_y and !arg1_has_x and !arg2_has_y and arg2_has_x) {
            // f(x) = arg2, g(y) = arg1
            return solveSeparable(arg2, arg1, y_name, x_name, env) catch return null;
        }
    } else if (std.mem.eql(u8, op.symbol, "/")) {
        // dy/dx = f(x) / h(y) => h(y) dy = f(x) dx
        const arg1 = lst.items[1];
        const arg2 = lst.items[2];

        const arg1_has_y = symbolic.containsVariable(arg1, y_name);
        const arg2_has_y = symbolic.containsVariable(arg2, y_name);
        const arg1_has_x = symbolic.containsVariable(arg1, x_name);
        const arg2_has_x = symbolic.containsVariable(arg2, x_name);

        if (!arg1_has_y and arg1_has_x and arg2_has_y and !arg2_has_x) {
            // f(x) = arg1, h(y) = arg2
            // integral(h(y), y) = integral(f(x), x) + C
            return solveSeparableDiv(arg1, arg2, y_name, x_name, env) catch return null;
        }
    }

    return null;
}

fn solveSeparable(fx: *const Expr, gy: *const Expr, y_name: []const u8, x_name: []const u8, env: *Env) BuiltinError!*Expr {
    const allocator = env.allocator;

    // Solution: integral(1/g(y), y) = integral(f(x), x) + C
    // Create 1/g(y)
    var one_over_gy_list: std.ArrayList(*Expr) = .empty;
    const div_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    div_op.* = .{ .symbol = "/" };
    one_over_gy_list.append(allocator, div_op) catch return BuiltinError.OutOfMemory;

    const one = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    one.* = .{ .number = 1 };
    one_over_gy_list.append(allocator, one) catch return BuiltinError.OutOfMemory;

    const gy_copy = symbolic.copyExpr(gy, allocator) catch return BuiltinError.OutOfMemory;
    one_over_gy_list.append(allocator, gy_copy) catch return BuiltinError.OutOfMemory;

    const one_over_gy = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    one_over_gy.* = .{ .list = one_over_gy_list };
    defer {
        one_over_gy.deinit(allocator);
        allocator.destroy(one_over_gy);
    }

    // Integrate both sides
    const lhs_int = symbolic.integrate(one_over_gy, y_name, allocator) catch return BuiltinError.OutOfMemory;
    defer {
        lhs_int.deinit(allocator);
        allocator.destroy(lhs_int);
    }

    const rhs_int = symbolic.integrate(fx, x_name, allocator) catch return BuiltinError.OutOfMemory;

    // Build equation: lhs_int = rhs_int + C
    var rhs_plus_c: std.ArrayList(*Expr) = .empty;
    const plus_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    plus_op.* = .{ .symbol = "+" };
    rhs_plus_c.append(allocator, plus_op) catch return BuiltinError.OutOfMemory;
    rhs_plus_c.append(allocator, rhs_int) catch return BuiltinError.OutOfMemory;

    const c_const = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    c_const.* = .{ .symbol = "C" };
    rhs_plus_c.append(allocator, c_const) catch return BuiltinError.OutOfMemory;

    const rhs_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    rhs_expr.* = .{ .list = rhs_plus_c };

    // Simplify both sides
    const lhs_simp = symbolic.simplify(lhs_int, allocator) catch return BuiltinError.OutOfMemory;
    const rhs_simp = symbolic.simplify(rhs_expr, allocator) catch return BuiltinError.OutOfMemory;
    rhs_expr.deinit(allocator);
    allocator.destroy(rhs_expr);

    // Build final equation
    var eq_list: std.ArrayList(*Expr) = .empty;
    const eq_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    eq_op.* = .{ .symbol = "=" };
    eq_list.append(allocator, eq_op) catch return BuiltinError.OutOfMemory;
    eq_list.append(allocator, lhs_simp) catch return BuiltinError.OutOfMemory;
    eq_list.append(allocator, rhs_simp) catch return BuiltinError.OutOfMemory;

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = eq_list };
    return result;
}

fn solveSeparableDiv(fx: *const Expr, hy: *const Expr, y_name: []const u8, x_name: []const u8, env: *Env) BuiltinError!*Expr {
    const allocator = env.allocator;

    // dy/dx = f(x)/h(y) => h(y) dy = f(x) dx
    // integral(h(y), y) = integral(f(x), x) + C

    const lhs_int = symbolic.integrate(hy, y_name, allocator) catch return BuiltinError.OutOfMemory;
    defer {
        lhs_int.deinit(allocator);
        allocator.destroy(lhs_int);
    }

    const rhs_int = symbolic.integrate(fx, x_name, allocator) catch return BuiltinError.OutOfMemory;

    // Build equation: lhs_int = rhs_int + C
    var rhs_plus_c: std.ArrayList(*Expr) = .empty;
    const plus_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    plus_op.* = .{ .symbol = "+" };
    rhs_plus_c.append(allocator, plus_op) catch return BuiltinError.OutOfMemory;
    rhs_plus_c.append(allocator, rhs_int) catch return BuiltinError.OutOfMemory;

    const c_const = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    c_const.* = .{ .symbol = "C" };
    rhs_plus_c.append(allocator, c_const) catch return BuiltinError.OutOfMemory;

    const rhs_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    rhs_expr.* = .{ .list = rhs_plus_c };

    // Simplify
    const lhs_simp = symbolic.simplify(lhs_int, allocator) catch return BuiltinError.OutOfMemory;
    const rhs_simp = symbolic.simplify(rhs_expr, allocator) catch return BuiltinError.OutOfMemory;
    rhs_expr.deinit(allocator);
    allocator.destroy(rhs_expr);

    var eq_list: std.ArrayList(*Expr) = .empty;
    const eq_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    eq_op.* = .{ .symbol = "=" };
    eq_list.append(allocator, eq_op) catch return BuiltinError.OutOfMemory;
    eq_list.append(allocator, lhs_simp) catch return BuiltinError.OutOfMemory;
    eq_list.append(allocator, rhs_simp) catch return BuiltinError.OutOfMemory;

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = eq_list };
    return result;
}

fn tryLinearFirstOrder(rhs: *const Expr, y_name: []const u8, x_name: []const u8, env: *Env) ?*Expr {
    // dy/dx = a*y + f(x) where a may be a function of x
    // Try to extract linear term
    if (rhs.* != .list) {
        // Check if it's just a*y
        if (rhs.* == .symbol and std.mem.eql(u8, rhs.symbol, y_name)) {
            // dy/dx = y => y = C*e^x
            return solveLinearHomogeneous(null, y_name, x_name, env) catch return null;
        }
        return null;
    }

    const lst = rhs.list;
    if (lst.items.len < 2) return null;

    const op = lst.items[0];
    if (op.* != .symbol) return null;

    if (std.mem.eql(u8, op.symbol, "*") and lst.items.len == 3) {
        // dy/dx = a * y (where a might be constant or function of x)
        const arg1 = lst.items[1];
        const arg2 = lst.items[2];

        const arg1_is_y = (arg1.* == .symbol and std.mem.eql(u8, arg1.symbol, y_name));
        const arg2_is_y = (arg2.* == .symbol and std.mem.eql(u8, arg2.symbol, y_name));

        if (arg2_is_y and !symbolic.containsVariable(arg1, y_name)) {
            // dy/dx = a(x) * y
            return solveLinearHomogeneous(arg1, y_name, x_name, env) catch return null;
        } else if (arg1_is_y and !symbolic.containsVariable(arg2, y_name)) {
            // dy/dx = y * a(x)
            return solveLinearHomogeneous(arg2, y_name, x_name, env) catch return null;
        }
    } else if (std.mem.eql(u8, op.symbol, "+") and lst.items.len == 3) {
        // dy/dx = a*y + f(x)
        const arg1 = lst.items[1];
        const arg2 = lst.items[2];

        // Check which term contains y
        const coeff1 = extractLinearCoeff(arg1, y_name);
        const coeff2 = extractLinearCoeff(arg2, y_name);

        if (coeff1 != null and !symbolic.containsVariable(arg2, y_name)) {
            // dy/dx = coeff1*y + arg2
            return solveLinearNonhomogeneous(coeff1.?, arg2, y_name, x_name, env) catch return null;
        } else if (coeff2 != null and !symbolic.containsVariable(arg1, y_name)) {
            // dy/dx = arg1 + coeff2*y
            return solveLinearNonhomogeneous(coeff2.?, arg1, y_name, x_name, env) catch return null;
        }
    }

    return null;
}

fn extractLinearCoeff(expr: *const Expr, y_name: []const u8) ?*const Expr {
    // Extract a from a*y
    if (expr.* == .symbol and std.mem.eql(u8, expr.symbol, y_name)) {
        return null; // coefficient is 1, but we'd need to create it
    }

    if (expr.* != .list) return null;
    const lst = expr.list;
    if (lst.items.len != 3) return null;

    const op = lst.items[0];
    if (op.* != .symbol or !std.mem.eql(u8, op.symbol, "*")) return null;

    const arg1 = lst.items[1];
    const arg2 = lst.items[2];

    const arg1_is_y = (arg1.* == .symbol and std.mem.eql(u8, arg1.symbol, y_name));
    const arg2_is_y = (arg2.* == .symbol and std.mem.eql(u8, arg2.symbol, y_name));

    if (arg2_is_y and !symbolic.containsVariable(arg1, y_name)) {
        return arg1;
    } else if (arg1_is_y and !symbolic.containsVariable(arg2, y_name)) {
        return arg2;
    }

    return null;
}

fn solveLinearHomogeneous(a_coeff: ?*const Expr, y_name: []const u8, x_name: []const u8, env: *Env) BuiltinError!*Expr {
    const allocator = env.allocator;

    // dy/dx = a(x)*y => y = C * e^(integral(a, x))
    var integral_a: *Expr = undefined;

    if (a_coeff) |a| {
        integral_a = symbolic.integrate(a, x_name, allocator) catch return BuiltinError.OutOfMemory;
    } else {
        // a = 1, integral = x
        integral_a = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        integral_a.* = .{ .symbol = x_name };
    }
    defer {
        integral_a.deinit(allocator);
        allocator.destroy(integral_a);
    }

    // Build: C * e^(integral_a)
    var exp_list: std.ArrayList(*Expr) = .empty;
    const exp_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    exp_op.* = .{ .symbol = "exp" };
    exp_list.append(allocator, exp_op) catch return BuiltinError.OutOfMemory;

    const integral_copy = symbolic.copyExpr(integral_a, allocator) catch return BuiltinError.OutOfMemory;
    exp_list.append(allocator, integral_copy) catch return BuiltinError.OutOfMemory;

    const exp_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    exp_expr.* = .{ .list = exp_list };

    var mult_list: std.ArrayList(*Expr) = .empty;
    const mult_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    mult_op.* = .{ .symbol = "*" };
    mult_list.append(allocator, mult_op) catch return BuiltinError.OutOfMemory;

    const c_const = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    c_const.* = .{ .symbol = "C" };
    mult_list.append(allocator, c_const) catch return BuiltinError.OutOfMemory;
    mult_list.append(allocator, exp_expr) catch return BuiltinError.OutOfMemory;

    const solution = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    solution.* = .{ .list = mult_list };

    // Simplify
    const simplified = symbolic.simplify(solution, allocator) catch return BuiltinError.OutOfMemory;
    solution.deinit(allocator);
    allocator.destroy(solution);

    return createEquation(y_name, simplified, env);
}

fn solveLinearNonhomogeneous(a_coeff: *const Expr, fx: *const Expr, y_name: []const u8, x_name: []const u8, env: *Env) BuiltinError!*Expr {
    const allocator = env.allocator;

    // dy/dx = a*y + f(x)
    // Solution: y = e^(A) * (C + integral(f(x)*e^(-A), x)) where A = integral(a, x)

    // Compute A = integral(a, x)
    const A = symbolic.integrate(a_coeff, x_name, allocator) catch return BuiltinError.OutOfMemory;
    defer {
        A.deinit(allocator);
        allocator.destroy(A);
    }

    // Build e^A and e^(-A)
    var exp_A_list: std.ArrayList(*Expr) = .empty;
    const exp_op1 = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    exp_op1.* = .{ .symbol = "exp" };
    exp_A_list.append(allocator, exp_op1) catch return BuiltinError.OutOfMemory;
    const A_copy = symbolic.copyExpr(A, allocator) catch return BuiltinError.OutOfMemory;
    exp_A_list.append(allocator, A_copy) catch return BuiltinError.OutOfMemory;

    const exp_A = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    exp_A.* = .{ .list = exp_A_list };

    // Build -A
    var neg_A_list: std.ArrayList(*Expr) = .empty;
    const neg_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    neg_op.* = .{ .symbol = "-" };
    neg_A_list.append(allocator, neg_op) catch return BuiltinError.OutOfMemory;
    const zero_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    zero_expr.* = .{ .number = 0 };
    neg_A_list.append(allocator, zero_expr) catch return BuiltinError.OutOfMemory;
    const A_copy2 = symbolic.copyExpr(A, allocator) catch return BuiltinError.OutOfMemory;
    neg_A_list.append(allocator, A_copy2) catch return BuiltinError.OutOfMemory;

    const neg_A = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    neg_A.* = .{ .list = neg_A_list };

    // Build e^(-A)
    var exp_neg_A_list: std.ArrayList(*Expr) = .empty;
    const exp_op2 = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    exp_op2.* = .{ .symbol = "exp" };
    exp_neg_A_list.append(allocator, exp_op2) catch return BuiltinError.OutOfMemory;
    exp_neg_A_list.append(allocator, neg_A) catch return BuiltinError.OutOfMemory;

    const exp_neg_A = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    exp_neg_A.* = .{ .list = exp_neg_A_list };

    // Build f(x) * e^(-A)
    var fx_exp_list: std.ArrayList(*Expr) = .empty;
    const mult_op1 = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    mult_op1.* = .{ .symbol = "*" };
    fx_exp_list.append(allocator, mult_op1) catch return BuiltinError.OutOfMemory;
    const fx_copy = symbolic.copyExpr(fx, allocator) catch return BuiltinError.OutOfMemory;
    fx_exp_list.append(allocator, fx_copy) catch return BuiltinError.OutOfMemory;
    fx_exp_list.append(allocator, exp_neg_A) catch return BuiltinError.OutOfMemory;

    const fx_exp = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    fx_exp.* = .{ .list = fx_exp_list };
    defer {
        fx_exp.deinit(allocator);
        allocator.destroy(fx_exp);
    }

    // Integrate f(x)*e^(-A)
    const integral_fx = symbolic.integrate(fx_exp, x_name, allocator) catch return BuiltinError.OutOfMemory;

    // Build C + integral
    var c_plus_int_list: std.ArrayList(*Expr) = .empty;
    const plus_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    plus_op.* = .{ .symbol = "+" };
    c_plus_int_list.append(allocator, plus_op) catch return BuiltinError.OutOfMemory;
    const c_const = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    c_const.* = .{ .symbol = "C" };
    c_plus_int_list.append(allocator, c_const) catch return BuiltinError.OutOfMemory;
    c_plus_int_list.append(allocator, integral_fx) catch return BuiltinError.OutOfMemory;

    const c_plus_int = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    c_plus_int.* = .{ .list = c_plus_int_list };

    // Build e^A * (C + integral)
    var final_list: std.ArrayList(*Expr) = .empty;
    const mult_op2 = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    mult_op2.* = .{ .symbol = "*" };
    final_list.append(allocator, mult_op2) catch return BuiltinError.OutOfMemory;
    final_list.append(allocator, exp_A) catch return BuiltinError.OutOfMemory;
    final_list.append(allocator, c_plus_int) catch return BuiltinError.OutOfMemory;

    const solution = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    solution.* = .{ .list = final_list };

    // Simplify
    const simplified = symbolic.simplify(solution, allocator) catch return BuiltinError.OutOfMemory;
    solution.deinit(allocator);
    allocator.destroy(solution);

    return createEquation(y_name, simplified, env);
}

fn createEquation(y_name: []const u8, rhs: *Expr, env: *Env) BuiltinError!*Expr {
    const allocator = env.allocator;

    var eq_list: std.ArrayList(*Expr) = .empty;
    const eq_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    eq_op.* = .{ .symbol = "=" };
    eq_list.append(allocator, eq_op) catch return BuiltinError.OutOfMemory;

    const y_sym = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    y_sym.* = .{ .symbol = y_name };
    eq_list.append(allocator, y_sym) catch return BuiltinError.OutOfMemory;
    eq_list.append(allocator, rhs) catch return BuiltinError.OutOfMemory;

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = eq_list };
    return result;
}

fn createSymbolicDsolve(ode: *const Expr, y_var: *const Expr, x_var: *const Expr, env: *Env) BuiltinError!*Expr {
    const allocator = env.allocator;

    var list: std.ArrayList(*Expr) = .empty;
    const op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "dsolve" };
    list.append(allocator, op) catch return BuiltinError.OutOfMemory;

    const ode_copy = symbolic.copyExpr(ode, allocator) catch return BuiltinError.OutOfMemory;
    list.append(allocator, ode_copy) catch return BuiltinError.OutOfMemory;

    const y_copy = symbolic.copyExpr(y_var, allocator) catch return BuiltinError.OutOfMemory;
    list.append(allocator, y_copy) catch return BuiltinError.OutOfMemory;

    const x_copy = symbolic.copyExpr(x_var, allocator) catch return BuiltinError.OutOfMemory;
    list.append(allocator, x_copy) catch return BuiltinError.OutOfMemory;

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

fn createSymbolicResult(rhs: *const Expr, y_name: []const u8, x_name: []const u8, env: *Env) BuiltinError!*Expr {
    const allocator = env.allocator;
    _ = y_name;
    _ = x_name;

    // Can't solve - return symbolic (dsolve (= (diff y x) rhs) y x)
    var diff_list: std.ArrayList(*Expr) = .empty;
    const diff_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    diff_op.* = .{ .symbol = "dsolve" };
    diff_list.append(allocator, diff_op) catch return BuiltinError.OutOfMemory;

    const rhs_copy = symbolic.copyExpr(rhs, allocator) catch return BuiltinError.OutOfMemory;
    diff_list.append(allocator, rhs_copy) catch return BuiltinError.OutOfMemory;

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = diff_list };
    return result;
}

// ============================================================================
// Fourier Series
// ============================================================================

/// Numerical quadrature leaves noise like 2.0000001732; snap coefficients
/// that are within 1e-4 of an integer to that integer.
fn snapCoefficient(x: f64) f64 {
    const rounded = @round(x);
    if (@abs(x - rounded) < 1e-4) return rounded;
    return x;
}

pub fn builtin_fourier(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (fourier expr var n) - compute n-term Fourier series of expr on [-pi, pi]
    // (fourier expr var n L) - compute on [-L, L]
    // Returns: (fourier-series a0 ((a1 b1) (a2 b2) ... (an bn)))
    if (args.items.len < 3) return BuiltinError.InvalidArgument;

    const expr_arg = args.items[0];
    const var_arg = args.items[1];
    const n_arg = args.items[2];

    if (var_arg.* != .symbol and var_arg.* != .owned_symbol) return BuiltinError.InvalidArgument;
    if (n_arg.* != .number) return BuiltinError.InvalidArgument;

    const var_name = if (var_arg.* == .symbol) var_arg.symbol else var_arg.owned_symbol;
    const n: usize = @intFromFloat(n_arg.number);
    if (n == 0) return BuiltinError.InvalidArgument;

    // Get period (default to pi for [-pi, pi])
    const L: f64 = if (args.items.len > 3 and args.items[3].* == .number) args.items[3].number else std.math.pi;

    const allocator = env.allocator;

    // Compute a0 = (1/L) * integral(f(x), -L, L) / 2
    // For now, return symbolic Fourier series structure
    // In a full implementation, we would compute integrals symbolically

    // Create symbolic structure: (fourier-series a0 ((a1 b1) (a2 b2) ...))
    var result_list: std.ArrayList(*Expr) = .empty;
    errdefer {
        for (result_list.items) |item| {
            item.deinit(allocator);
            allocator.destroy(item);
        }
        result_list.deinit(allocator);
    }

    const op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "fourier-series" };
    result_list.append(allocator, op) catch return BuiltinError.OutOfMemory;

    // Compute a0 coefficient (numeric approximation for now)
    // a0 = (1/L) * integral from -L to L of f(x) dx
    const a0_val = computeFourierA0(expr_arg, var_name, L, allocator, env) catch {
        // Fall back to symbolic
        return createSymbolicFourier(expr_arg, var_arg, n, L, env);
    };
    const a0_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    a0_expr.* = .{ .number = snapCoefficient(a0_val) };
    result_list.append(allocator, a0_expr) catch return BuiltinError.OutOfMemory;

    // Compute coefficients list
    var coeffs_list: std.ArrayList(*Expr) = .empty;
    var i: usize = 1;
    while (i <= n) : (i += 1) {
        var pair: std.ArrayList(*Expr) = .empty;

        // Compute a_n = (1/L) * integral from -L to L of f(x)*cos(n*pi*x/L) dx
        const an_val = computeFourierAn(expr_arg, var_name, @intCast(i), L, allocator, env) catch 0;
        const an_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        an_expr.* = .{ .number = snapCoefficient(an_val) };
        pair.append(allocator, an_expr) catch return BuiltinError.OutOfMemory;

        // Compute b_n = (1/L) * integral from -L to L of f(x)*sin(n*pi*x/L) dx
        const bn_val = computeFourierBn(expr_arg, var_name, @intCast(i), L, allocator, env) catch 0;
        const bn_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        bn_expr.* = .{ .number = snapCoefficient(bn_val) };
        pair.append(allocator, bn_expr) catch return BuiltinError.OutOfMemory;

        const pair_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        pair_expr.* = .{ .list = pair };
        coeffs_list.append(allocator, pair_expr) catch return BuiltinError.OutOfMemory;
    }

    const coeffs_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    coeffs_expr.* = .{ .list = coeffs_list };
    result_list.append(allocator, coeffs_expr) catch return BuiltinError.OutOfMemory;

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

fn computeFourierA0(expr: *const Expr, var_name: []const u8, L: f64, allocator: std.mem.Allocator, env: *Env) !f64 {
    // Numerical integration using Simpson's rule
    const num_points: usize = 100;
    const dx = 2.0 * L / @as(f64, @floatFromInt(num_points));
    var sum: f64 = 0;

    var i: usize = 0;
    while (i <= num_points) : (i += 1) {
        const x = -L + @as(f64, @floatFromInt(i)) * dx;
        const fx = evaluateAt(expr, var_name, x, allocator, env) catch return error.OutOfMemory;

        const weight: f64 = if (i == 0 or i == num_points) 1 else if (i % 2 == 0) 2 else 4;
        sum += weight * fx;
    }

    return (sum * dx / 3.0) / (2.0 * L);
}

fn computeFourierAn(expr: *const Expr, var_name: []const u8, n: i32, L: f64, allocator: std.mem.Allocator, env: *Env) !f64 {
    // a_n = (1/L) * integral from -L to L of f(x)*cos(n*pi*x/L) dx
    const num_points: usize = 100;
    const dx = 2.0 * L / @as(f64, @floatFromInt(num_points));
    var sum: f64 = 0;

    const n_f: f64 = @floatFromInt(n);

    var i: usize = 0;
    while (i <= num_points) : (i += 1) {
        const x = -L + @as(f64, @floatFromInt(i)) * dx;
        const fx = evaluateAt(expr, var_name, x, allocator, env) catch return error.OutOfMemory;
        const cos_term = @cos(n_f * std.math.pi * x / L);

        const weight: f64 = if (i == 0 or i == num_points) 1 else if (i % 2 == 0) 2 else 4;
        sum += weight * fx * cos_term;
    }

    return (sum * dx / 3.0) / L;
}

fn computeFourierBn(expr: *const Expr, var_name: []const u8, n: i32, L: f64, allocator: std.mem.Allocator, env: *Env) !f64 {
    // b_n = (1/L) * integral from -L to L of f(x)*sin(n*pi*x/L) dx
    const num_points: usize = 100;
    const dx = 2.0 * L / @as(f64, @floatFromInt(num_points));
    var sum: f64 = 0;

    const n_f: f64 = @floatFromInt(n);

    var i: usize = 0;
    while (i <= num_points) : (i += 1) {
        const x = -L + @as(f64, @floatFromInt(i)) * dx;
        const fx = evaluateAt(expr, var_name, x, allocator, env) catch return error.OutOfMemory;
        const sin_term = @sin(n_f * std.math.pi * x / L);

        const weight: f64 = if (i == 0 or i == num_points) 1 else if (i % 2 == 0) 2 else 4;
        sum += weight * fx * sin_term;
    }

    return (sum * dx / 3.0) / L;
}

fn evaluateAt(expr: *const Expr, var_name: []const u8, x_val: f64, allocator: std.mem.Allocator, _: *Env) !f64 {
    // Substitute x_val for var_name and evaluate
    const x_expr = allocator.create(Expr) catch return error.OutOfMemory;
    x_expr.* = .{ .number = x_val };
    defer allocator.destroy(x_expr);

    const substituted = symbolic.substitute(expr, var_name, x_expr, allocator) catch return error.OutOfMemory;
    defer {
        substituted.deinit(allocator);
        allocator.destroy(substituted);
    }

    const simplified = symbolic.simplify(substituted, allocator) catch return error.OutOfMemory;
    defer {
        simplified.deinit(allocator);
        allocator.destroy(simplified);
    }

    if (simplified.* == .number) {
        return simplified.number;
    }
    return error.OutOfMemory; // Can't evaluate to number
}

fn createSymbolicFourier(expr: *const Expr, var_arg: *const Expr, n: usize, L: f64, env: *Env) BuiltinError!*Expr {
    const allocator = env.allocator;

    var list: std.ArrayList(*Expr) = .empty;
    const op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "fourier" };
    list.append(allocator, op) catch return BuiltinError.OutOfMemory;

    const expr_copy = symbolic.copyExpr(expr, allocator) catch return BuiltinError.OutOfMemory;
    list.append(allocator, expr_copy) catch return BuiltinError.OutOfMemory;

    const var_copy = symbolic.copyExpr(var_arg, allocator) catch return BuiltinError.OutOfMemory;
    list.append(allocator, var_copy) catch return BuiltinError.OutOfMemory;

    const n_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    n_expr.* = .{ .number = @floatFromInt(n) };
    list.append(allocator, n_expr) catch return BuiltinError.OutOfMemory;

    const L_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    L_expr.* = .{ .number = L };
    list.append(allocator, L_expr) catch return BuiltinError.OutOfMemory;

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

// ============================================================================
// Laplace Transform
// ============================================================================

pub fn builtin_laplace(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (laplace expr t s) - Laplace transform; result is simplified so
    // constant subexpressions like (^ 2 2) fold
    const raw = try laplaceImpl(args, env);
    defer {
        raw.deinit(env.allocator);
        env.allocator.destroy(raw);
    }
    return symbolic.simplify(raw, env.allocator) catch return BuiltinError.OutOfMemory;
}

fn laplaceImpl(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // L{f(t)} = integral from 0 to inf of f(t)*e^(-st) dt
    if (args.items.len < 3) return BuiltinError.InvalidArgument;

    const expr_arg = args.items[0];
    const t_arg = args.items[1];
    const s_arg = args.items[2];

    if (t_arg.* != .symbol and t_arg.* != .owned_symbol) return BuiltinError.InvalidArgument;
    if (s_arg.* != .symbol and s_arg.* != .owned_symbol) return BuiltinError.InvalidArgument;

    const t_name = if (t_arg.* == .symbol) t_arg.symbol else t_arg.owned_symbol;
    const s_name = if (s_arg.* == .symbol) s_arg.symbol else s_arg.owned_symbol;

    const allocator = env.allocator;

    // Handle common Laplace transforms symbolically
    // L{1} = 1/s
    if (expr_arg.* == .number and expr_arg.number == 1) {
        return createDivision(makeNumber(1, allocator), makeSymbol(s_name, allocator), allocator);
    }

    // L{t} = 1/s^2
    if (expr_arg.* == .symbol and std.mem.eql(u8, expr_arg.symbol, t_name)) {
        return createDivision(makeNumber(1, allocator), createPower(makeSymbol(s_name, allocator), makeNumber(2, allocator), allocator), allocator);
    }

    // L{t^n} = n!/s^(n+1)
    if (expr_arg.* == .list and expr_arg.list.items.len == 3) {
        const op = expr_arg.list.items[0];
        if (op.* == .symbol and std.mem.eql(u8, op.symbol, "^")) {
            const base = expr_arg.list.items[1];
            const exp_arg = expr_arg.list.items[2];
            if (base.* == .symbol and std.mem.eql(u8, base.symbol, t_name) and exp_arg.* == .number) {
                const n = exp_arg.number;
                if (n == @floor(n) and n >= 0) {
                    const n_int: u64 = @intFromFloat(n);
                    const factorial = computeFactorial(n_int);
                    return createDivision(makeNumber(@floatFromInt(factorial), allocator), createPower(makeSymbol(s_name, allocator), makeNumber(n + 1, allocator), allocator), allocator);
                }
            }
        }
    }

    // L{e^(at)} = 1/(s-a)
    if (expr_arg.* == .list and expr_arg.list.items.len == 2) {
        const op = expr_arg.list.items[0];
        if (op.* == .symbol and std.mem.eql(u8, op.symbol, "exp")) {
            const inner = expr_arg.list.items[1];
            // Check if inner is a*t
            if (inner.* == .list and inner.list.items.len == 3) {
                const inner_op = inner.list.items[0];
                if (inner_op.* == .symbol and std.mem.eql(u8, inner_op.symbol, "*")) {
                    const mult1 = inner.list.items[1];
                    const mult2 = inner.list.items[2];
                    if (mult2.* == .symbol and std.mem.eql(u8, mult2.symbol, t_name) and !symbolic.containsVariable(mult1, t_name)) {
                        // e^(a*t) -> 1/(s-a)
                        return createDivision(makeNumber(1, allocator), createSubtraction(makeSymbol(s_name, allocator), symbolic.copyExpr(mult1, allocator) catch return BuiltinError.OutOfMemory, allocator), allocator);
                    } else if (mult1.* == .symbol and std.mem.eql(u8, mult1.symbol, t_name) and !symbolic.containsVariable(mult2, t_name)) {
                        // e^(t*a) -> 1/(s-a)
                        return createDivision(makeNumber(1, allocator), createSubtraction(makeSymbol(s_name, allocator), symbolic.copyExpr(mult2, allocator) catch return BuiltinError.OutOfMemory, allocator), allocator);
                    }
                }
            } else if (inner.* == .symbol and std.mem.eql(u8, inner.symbol, t_name)) {
                // e^t -> 1/(s-1)
                return createDivision(makeNumber(1, allocator), createSubtraction(makeSymbol(s_name, allocator), makeNumber(1, allocator), allocator), allocator);
            }
        }
    }

    // L{sin(at)} = a/(s^2 + a^2)
    // L{cos(at)} = s/(s^2 + a^2)
    if (expr_arg.* == .list and expr_arg.list.items.len == 2) {
        const op = expr_arg.list.items[0];
        const inner = expr_arg.list.items[1];

        if (op.* == .symbol) {
            if (std.mem.eql(u8, op.symbol, "sin")) {
                const coeff = extractCoefficient(inner, t_name);
                if (coeff) |a| {
                    // sin(a*t) -> a/(s^2 + a^2)
                    const a_copy = symbolic.copyExpr(a, allocator) catch return BuiltinError.OutOfMemory;
                    const a_squared = createPower(symbolic.copyExpr(a, allocator) catch return BuiltinError.OutOfMemory, makeNumber(2, allocator), allocator);
                    const s_squared = createPower(makeSymbol(s_name, allocator), makeNumber(2, allocator), allocator);
                    const denom = createAddition(s_squared, a_squared, allocator);
                    return createDivision(a_copy, denom, allocator);
                }
            } else if (std.mem.eql(u8, op.symbol, "cos")) {
                const coeff = extractCoefficient(inner, t_name);
                if (coeff) |a| {
                    // cos(a*t) -> s/(s^2 + a^2)
                    const a_squared = createPower(symbolic.copyExpr(a, allocator) catch return BuiltinError.OutOfMemory, makeNumber(2, allocator), allocator);
                    const s_squared = createPower(makeSymbol(s_name, allocator), makeNumber(2, allocator), allocator);
                    const denom = createAddition(s_squared, a_squared, allocator);
                    return createDivision(makeSymbol(s_name, allocator), denom, allocator);
                }
            }
        }
    }

    // Can't transform symbolically, return symbolic form
    return createSymbolicLaplace(expr_arg, t_arg, s_arg, env);
}

fn extractCoefficient(expr: *const Expr, var_name: []const u8) ?*const Expr {
    // Extract 'a' from a*x or x (where a=1)
    if (expr.* == .symbol and std.mem.eql(u8, expr.symbol, var_name)) {
        return null; // Would need to return 1, but we'll handle this case specially
    }

    if (expr.* == .list and expr.list.items.len == 3) {
        const op = expr.list.items[0];
        if (op.* == .symbol and std.mem.eql(u8, op.symbol, "*")) {
            const arg1 = expr.list.items[1];
            const arg2 = expr.list.items[2];

            if (arg2.* == .symbol and std.mem.eql(u8, arg2.symbol, var_name) and !symbolic.containsVariable(arg1, var_name)) {
                return arg1;
            } else if (arg1.* == .symbol and std.mem.eql(u8, arg1.symbol, var_name) and !symbolic.containsVariable(arg2, var_name)) {
                return arg2;
            }
        }
    }

    return null;
}

fn makeNumber(n: f64, allocator: std.mem.Allocator) *Expr {
    const result = allocator.create(Expr) catch unreachable;
    result.* = .{ .number = n };
    return result;
}

fn makeSymbol(s: []const u8, allocator: std.mem.Allocator) *Expr {
    const result = allocator.create(Expr) catch unreachable;
    result.* = .{ .symbol = s };
    return result;
}

fn createDivision(num: *Expr, denom: *Expr, allocator: std.mem.Allocator) BuiltinError!*Expr {
    var list: std.ArrayList(*Expr) = .empty;
    const op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "/" };
    list.append(allocator, op) catch return BuiltinError.OutOfMemory;
    list.append(allocator, num) catch return BuiltinError.OutOfMemory;
    list.append(allocator, denom) catch return BuiltinError.OutOfMemory;

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

fn createPower(base: *Expr, exp: *Expr, allocator: std.mem.Allocator) *Expr {
    var list: std.ArrayList(*Expr) = .empty;
    const op = allocator.create(Expr) catch unreachable;
    op.* = .{ .symbol = "^" };
    list.append(allocator, op) catch unreachable;
    list.append(allocator, base) catch unreachable;
    list.append(allocator, exp) catch unreachable;

    const result = allocator.create(Expr) catch unreachable;
    result.* = .{ .list = list };
    return result;
}

fn createSubtraction(a: *Expr, b: *Expr, allocator: std.mem.Allocator) *Expr {
    var list: std.ArrayList(*Expr) = .empty;
    const op = allocator.create(Expr) catch unreachable;
    op.* = .{ .symbol = "-" };
    list.append(allocator, op) catch unreachable;
    list.append(allocator, a) catch unreachable;
    list.append(allocator, b) catch unreachable;

    const result = allocator.create(Expr) catch unreachable;
    result.* = .{ .list = list };
    return result;
}

fn createAddition(a: *Expr, b: *Expr, allocator: std.mem.Allocator) *Expr {
    var list: std.ArrayList(*Expr) = .empty;
    const op = allocator.create(Expr) catch unreachable;
    op.* = .{ .symbol = "+" };
    list.append(allocator, op) catch unreachable;
    list.append(allocator, a) catch unreachable;
    list.append(allocator, b) catch unreachable;

    const result = allocator.create(Expr) catch unreachable;
    result.* = .{ .list = list };
    return result;
}

fn computeFactorial(n: u64) u64 {
    if (n <= 1) return 1;
    var result: u64 = 1;
    var i: u64 = 2;
    while (i <= n) : (i += 1) {
        result *= i;
    }
    return result;
}

fn createSymbolicLaplace(expr: *const Expr, t_arg: *const Expr, s_arg: *const Expr, env: *Env) BuiltinError!*Expr {
    const allocator = env.allocator;

    var list: std.ArrayList(*Expr) = .empty;
    const op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "laplace" };
    list.append(allocator, op) catch return BuiltinError.OutOfMemory;

    const expr_copy = symbolic.copyExpr(expr, allocator) catch return BuiltinError.OutOfMemory;
    list.append(allocator, expr_copy) catch return BuiltinError.OutOfMemory;

    const t_copy = symbolic.copyExpr(t_arg, allocator) catch return BuiltinError.OutOfMemory;
    list.append(allocator, t_copy) catch return BuiltinError.OutOfMemory;

    const s_copy = symbolic.copyExpr(s_arg, allocator) catch return BuiltinError.OutOfMemory;
    list.append(allocator, s_copy) catch return BuiltinError.OutOfMemory;

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_inv_laplace(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (inv-laplace expr s t) - compute inverse Laplace transform from s-domain to t-domain
    if (args.items.len < 3) return BuiltinError.InvalidArgument;

    const expr_arg = args.items[0];
    const s_arg = args.items[1];
    const t_arg = args.items[2];

    if (s_arg.* != .symbol and s_arg.* != .owned_symbol) return BuiltinError.InvalidArgument;
    if (t_arg.* != .symbol and t_arg.* != .owned_symbol) return BuiltinError.InvalidArgument;

    const s_name = if (s_arg.* == .symbol) s_arg.symbol else s_arg.owned_symbol;
    const t_name = if (t_arg.* == .symbol) t_arg.symbol else t_arg.owned_symbol;

    const allocator = env.allocator;

    // Handle common inverse Laplace transforms
    // L^{-1}{1/s} = 1
    if (expr_arg.* == .list and expr_arg.list.items.len == 3) {
        const op = expr_arg.list.items[0];
        if (op.* == .symbol and std.mem.eql(u8, op.symbol, "/")) {
            const num = expr_arg.list.items[1];
            const denom = expr_arg.list.items[2];

            // 1/s -> 1
            if (num.* == .number and num.number == 1 and denom.* == .symbol and std.mem.eql(u8, denom.symbol, s_name)) {
                const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                result.* = .{ .number = 1 };
                return result;
            }

            // 1/s^2 -> t
            if (num.* == .number and num.number == 1 and denom.* == .list and denom.list.items.len == 3) {
                const denom_op = denom.list.items[0];
                if (denom_op.* == .symbol and std.mem.eql(u8, denom_op.symbol, "^")) {
                    const base = denom.list.items[1];
                    const exp = denom.list.items[2];
                    if (base.* == .symbol and std.mem.eql(u8, base.symbol, s_name) and exp.* == .number and exp.number == 2) {
                        const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                        result.* = .{ .symbol = t_name };
                        return result;
                    }
                }
            }

            // 1/(s-a) -> e^(a*t)
            if (num.* == .number and num.number == 1 and denom.* == .list and denom.list.items.len == 3) {
                const denom_op = denom.list.items[0];
                if (denom_op.* == .symbol and std.mem.eql(u8, denom_op.symbol, "-")) {
                    const denom_arg1 = denom.list.items[1];
                    const denom_arg2 = denom.list.items[2];
                    if (denom_arg1.* == .symbol and std.mem.eql(u8, denom_arg1.symbol, s_name)) {
                        // 1/(s-a) -> e^(a*t)
                        const a_copy = symbolic.copyExpr(denom_arg2, allocator) catch return BuiltinError.OutOfMemory;

                        var mult_list: std.ArrayList(*Expr) = .empty;
                        const mult_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                        mult_op.* = .{ .symbol = "*" };
                        mult_list.append(allocator, mult_op) catch return BuiltinError.OutOfMemory;
                        mult_list.append(allocator, a_copy) catch return BuiltinError.OutOfMemory;
                        const t_sym = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                        t_sym.* = .{ .symbol = t_name };
                        mult_list.append(allocator, t_sym) catch return BuiltinError.OutOfMemory;

                        const mult_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                        mult_expr.* = .{ .list = mult_list };

                        var exp_list: std.ArrayList(*Expr) = .empty;
                        const exp_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                        exp_op.* = .{ .symbol = "exp" };
                        exp_list.append(allocator, exp_op) catch return BuiltinError.OutOfMemory;
                        exp_list.append(allocator, mult_expr) catch return BuiltinError.OutOfMemory;

                        const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                        result.* = .{ .list = exp_list };
                        return result;
                    }
                }
            }
        }
    }

    // Can't transform symbolically, return symbolic form
    return createSymbolicInvLaplace(expr_arg, s_arg, t_arg, env);
}

fn createSymbolicInvLaplace(expr: *const Expr, s_arg: *const Expr, t_arg: *const Expr, env: *Env) BuiltinError!*Expr {
    const allocator = env.allocator;

    var list: std.ArrayList(*Expr) = .empty;
    const op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "inv-laplace" };
    list.append(allocator, op) catch return BuiltinError.OutOfMemory;

    const expr_copy = symbolic.copyExpr(expr, allocator) catch return BuiltinError.OutOfMemory;
    list.append(allocator, expr_copy) catch return BuiltinError.OutOfMemory;

    const s_copy = symbolic.copyExpr(s_arg, allocator) catch return BuiltinError.OutOfMemory;
    list.append(allocator, s_copy) catch return BuiltinError.OutOfMemory;

    const t_copy = symbolic.copyExpr(t_arg, allocator) catch return BuiltinError.OutOfMemory;
    list.append(allocator, t_copy) catch return BuiltinError.OutOfMemory;

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

// ============================================================================
// Tensor Operations
// ============================================================================

pub fn builtin_tensor(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (tensor rank dims components...) - create tensor with given rank, dimensions, and components
    // (tensor 2 (2 2) a b c d) - 2x2 matrix as rank-2 tensor
    // Or: (tensor ((a b) (c d))) - infer from nested structure
    if (args.items.len == 0) return BuiltinError.InvalidArgument;

    const allocator = env.allocator;

    // Build tensor expression: (tensor components...)
    var result_list: std.ArrayList(*Expr) = .empty;
    const op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "tensor" };
    result_list.append(allocator, op) catch return BuiltinError.OutOfMemory;

    for (args.items) |arg| {
        const arg_copy = symbolic.copyExpr(arg, allocator) catch return BuiltinError.OutOfMemory;
        result_list.append(allocator, arg_copy) catch return BuiltinError.OutOfMemory;
    }

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_tensor_rank(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (tensor-rank t) - get rank of tensor
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const tensor = args.items[0];
    const allocator = env.allocator;

    // Count nesting depth
    var rank: f64 = 0;
    var current = tensor;
    while (current.* == .list and current.list.items.len > 0) {
        const first = current.list.items[0];
        if (first.* == .symbol) {
            if (std.mem.eql(u8, first.symbol, "tensor")) {
                // Skip tensor tag, continue to inner content
                if (current.list.items.len > 1) {
                    current = current.list.items[1];
                    // Don't increment rank here - tensor is just a wrapper
                    continue;
                } else break;
            } else if (std.mem.eql(u8, first.symbol, "vector")) {
                // Vector is rank-1 (flat list of elements)
                rank += 1;
                break;
            } else if (std.mem.eql(u8, first.symbol, "matrix")) {
                // Matrix is rank-2
                rank += 2;
                break;
            } else {
                // Other structure
                rank += 1;
                break;
            }
        } else if (first.* == .list) {
            current = first;
            rank += 1;
        } else {
            rank += 1;
            break;
        }
    }

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = rank };
    return result;
}

pub fn builtin_tensor_contract(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (tensor-contract t i j) - contract tensor on indices i and j
    // For rank-2 tensor (matrix), this is the trace when i=0, j=1
    if (args.items.len < 3) return BuiltinError.InvalidArgument;

    const tensor = args.items[0];
    const idx_i = args.items[1];
    const idx_j = args.items[2];

    if (idx_i.* != .number or idx_j.* != .number) return BuiltinError.InvalidArgument;

    const allocator = env.allocator;

    // For matrix (rank-2), contraction with i=0, j=1 gives trace
    // Check if it's a matrix-like structure
    if (tensor.* == .list and tensor.list.items.len > 0) {
        const first = tensor.list.items[0];
        if (first.* == .symbol and (std.mem.eql(u8, first.symbol, "matrix") or std.mem.eql(u8, first.symbol, "tensor"))) {
            // Get dimensions
            var size: usize = 0;
            if (tensor.list.items.len > 1 and tensor.list.items[1].* == .list) {
                size = tensor.list.items[1].list.items.len;
            }

            // Compute trace (sum of diagonal elements)
            if (size > 0) {
                var trace: f64 = 0;
                var i: usize = 0;
                while (i < size) : (i += 1) {
                    if (i + 1 < tensor.list.items.len) {
                        const row = tensor.list.items[i + 1];
                        if (row.* == .list and i < row.list.items.len) {
                            if (row.list.items[i].* == .number) {
                                trace += row.list.items[i].number;
                            }
                        }
                    }
                }
                const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                result.* = .{ .number = trace };
                return result;
            }
        }
    }

    // Return symbolic form
    var list: std.ArrayList(*Expr) = .empty;
    const op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "tensor-contract" };
    list.append(allocator, op) catch return BuiltinError.OutOfMemory;

    const tensor_copy = symbolic.copyExpr(tensor, allocator) catch return BuiltinError.OutOfMemory;
    list.append(allocator, tensor_copy) catch return BuiltinError.OutOfMemory;

    const idx_i_copy = symbolic.copyExpr(idx_i, allocator) catch return BuiltinError.OutOfMemory;
    list.append(allocator, idx_i_copy) catch return BuiltinError.OutOfMemory;

    const idx_j_copy = symbolic.copyExpr(idx_j, allocator) catch return BuiltinError.OutOfMemory;
    list.append(allocator, idx_j_copy) catch return BuiltinError.OutOfMemory;

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_tensor_product(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (tensor-product t1 t2) - outer/tensor product of two tensors
    // For vectors: creates a matrix
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const t1 = args.items[0];
    const t2 = args.items[1];
    const allocator = env.allocator;

    // Check if both are vectors
    const t1_is_vec = t1.* == .list and t1.list.items.len > 0 and
        t1.list.items[0].* == .symbol and std.mem.eql(u8, t1.list.items[0].symbol, "vector");
    const t2_is_vec = t2.* == .list and t2.list.items.len > 0 and
        t2.list.items[0].* == .symbol and std.mem.eql(u8, t2.list.items[0].symbol, "vector");

    if (t1_is_vec and t2_is_vec) {
        // Outer product: v1 ⊗ v2 = matrix where m[i][j] = v1[i] * v2[j]
        const v1_len = t1.list.items.len - 1;
        const v2_len = t2.list.items.len - 1;

        var result_list: std.ArrayList(*Expr) = .empty;
        const matrix_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        matrix_op.* = .{ .symbol = "matrix" };
        result_list.append(allocator, matrix_op) catch return BuiltinError.OutOfMemory;

        var i: usize = 0;
        while (i < v1_len) : (i += 1) {
            var row: std.ArrayList(*Expr) = .empty;
            var j: usize = 0;
            while (j < v2_len) : (j += 1) {
                const v1_elem = t1.list.items[i + 1];
                const v2_elem = t2.list.items[j + 1];

                if (v1_elem.* == .number and v2_elem.* == .number) {
                    const product = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                    product.* = .{ .number = v1_elem.number * v2_elem.number };
                    row.append(allocator, product) catch return BuiltinError.OutOfMemory;
                } else {
                    // Symbolic product
                    var mult_list: std.ArrayList(*Expr) = .empty;
                    const mult_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                    mult_op.* = .{ .symbol = "*" };
                    mult_list.append(allocator, mult_op) catch return BuiltinError.OutOfMemory;
                    const v1_copy = symbolic.copyExpr(v1_elem, allocator) catch return BuiltinError.OutOfMemory;
                    mult_list.append(allocator, v1_copy) catch return BuiltinError.OutOfMemory;
                    const v2_copy = symbolic.copyExpr(v2_elem, allocator) catch return BuiltinError.OutOfMemory;
                    mult_list.append(allocator, v2_copy) catch return BuiltinError.OutOfMemory;
                    const mult_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                    mult_expr.* = .{ .list = mult_list };
                    row.append(allocator, mult_expr) catch return BuiltinError.OutOfMemory;
                }
            }

            const row_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            row_expr.* = .{ .list = row };
            result_list.append(allocator, row_expr) catch return BuiltinError.OutOfMemory;
        }

        const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .list = result_list };
        return result;
    }

    // Return symbolic form
    var list: std.ArrayList(*Expr) = .empty;
    const op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "tensor-product" };
    list.append(allocator, op) catch return BuiltinError.OutOfMemory;

    const t1_copy = symbolic.copyExpr(t1, allocator) catch return BuiltinError.OutOfMemory;
    list.append(allocator, t1_copy) catch return BuiltinError.OutOfMemory;

    const t2_copy = symbolic.copyExpr(t2, allocator) catch return BuiltinError.OutOfMemory;
    list.append(allocator, t2_copy) catch return BuiltinError.OutOfMemory;

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

// ============================================================================
// Polynomial Interpolation
// ============================================================================

pub fn builtin_lagrange(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (lagrange ((x0 y0) (x1 y1) ...) var) - Lagrange interpolation polynomial
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const points = args.items[0];
    const var_arg = args.items[1];

    if (points.* != .list) return BuiltinError.InvalidArgument;
    if (var_arg.* != .symbol and var_arg.* != .owned_symbol) return BuiltinError.InvalidArgument;

    const var_name = if (var_arg.* == .symbol) var_arg.symbol else var_arg.owned_symbol;
    const allocator = env.allocator;

    // Extract points
    var xs: std.ArrayList(f64) = .empty;
    defer xs.deinit(allocator);
    var ys: std.ArrayList(f64) = .empty;
    defer ys.deinit(allocator);

    // points is either a raw list of pairs, or a (list ...) or (vector ...) structure
    const points_data = if (points.list.items.len > 0 and points.list.items[0].* == .symbol) blk: {
        const sym = points.list.items[0].symbol;
        if (std.mem.eql(u8, sym, "list") or std.mem.eql(u8, sym, "vector")) {
            break :blk points.list.items[1..];
        }
        break :blk points.list.items;
    } else points.list.items;

    for (points_data) |pt| {
        // Each point is either a raw list or a (vector x y) structure
        const pt_data = if (pt.* == .list and pt.list.items.len > 0 and pt.list.items[0].* == .symbol and
            std.mem.eql(u8, pt.list.items[0].symbol, "vector"))
            pt.list.items[1..]
        else if (pt.* == .list)
            pt.list.items
        else
            return BuiltinError.InvalidArgument;

        if (pt_data.len != 2) return BuiltinError.InvalidArgument;
        if (pt_data[0].* != .number or pt_data[1].* != .number) return BuiltinError.InvalidArgument;
        xs.append(allocator, pt_data[0].number) catch return BuiltinError.OutOfMemory;
        ys.append(allocator, pt_data[1].number) catch return BuiltinError.OutOfMemory;
    }

    const n = xs.items.len;
    if (n == 0) return BuiltinError.InvalidArgument;

    // Build Lagrange polynomial: sum of y_i * L_i(x)
    // L_i(x) = product of (x - x_j) / (x_i - x_j) for j != i
    var terms: std.ArrayList(*Expr) = .empty;
    errdefer {
        for (terms.items) |item| {
            item.deinit(allocator);
            allocator.destroy(item);
        }
        terms.deinit(allocator);
    }

    const plus_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    plus_op.* = .{ .symbol = "+" };
    terms.append(allocator, plus_op) catch return BuiltinError.OutOfMemory;

    var i: usize = 0;
    while (i < n) : (i += 1) {
        // Build L_i(x) * y_i
        var Li_terms: std.ArrayList(*Expr) = .empty;
        const mult_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        mult_op.* = .{ .symbol = "*" };
        Li_terms.append(allocator, mult_op) catch return BuiltinError.OutOfMemory;

        // y_i coefficient
        const yi = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        yi.* = .{ .number = ys.items[i] };
        Li_terms.append(allocator, yi) catch return BuiltinError.OutOfMemory;

        // Product of (x - x_j) / (x_i - x_j) for j != i
        var j: usize = 0;
        while (j < n) : (j += 1) {
            if (i == j) continue;

            // (x - x_j)
            var num_list: std.ArrayList(*Expr) = .empty;
            const sub_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            sub_op.* = .{ .symbol = "-" };
            num_list.append(allocator, sub_op) catch return BuiltinError.OutOfMemory;
            const var_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            var_expr.* = .{ .symbol = var_name };
            num_list.append(allocator, var_expr) catch return BuiltinError.OutOfMemory;
            const xj = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            xj.* = .{ .number = xs.items[j] };
            num_list.append(allocator, xj) catch return BuiltinError.OutOfMemory;
            const num_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            num_expr.* = .{ .list = num_list };

            // / (x_i - x_j)
            const denom_val = xs.items[i] - xs.items[j];
            const denom = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            denom.* = .{ .number = denom_val };

            var div_list: std.ArrayList(*Expr) = .empty;
            const div_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            div_op.* = .{ .symbol = "/" };
            div_list.append(allocator, div_op) catch return BuiltinError.OutOfMemory;
            div_list.append(allocator, num_expr) catch return BuiltinError.OutOfMemory;
            div_list.append(allocator, denom) catch return BuiltinError.OutOfMemory;
            const div_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            div_expr.* = .{ .list = div_list };

            Li_terms.append(allocator, div_expr) catch return BuiltinError.OutOfMemory;
        }

        const Li_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        Li_expr.* = .{ .list = Li_terms };
        terms.append(allocator, Li_expr) catch return BuiltinError.OutOfMemory;
    }

    const poly = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    poly.* = .{ .list = terms };

    // Simplify the result
    const simplified = symbolic.simplify(poly, allocator) catch {
        poly.deinit(allocator);
        allocator.destroy(poly);
        return BuiltinError.OutOfMemory;
    };

    // Free the original poly since simplify creates a new expression
    poly.deinit(allocator);
    allocator.destroy(poly);

    return simplified;
}

pub fn builtin_newton_interp(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (newton-interp ((x0 y0) (x1 y1) ...) var) - Newton's divided differences interpolation
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const points = args.items[0];
    const var_arg = args.items[1];

    if (points.* != .list) return BuiltinError.InvalidArgument;
    if (var_arg.* != .symbol and var_arg.* != .owned_symbol) return BuiltinError.InvalidArgument;

    const var_name = if (var_arg.* == .symbol) var_arg.symbol else var_arg.owned_symbol;
    const allocator = env.allocator;

    // Extract points
    var xs: std.ArrayList(f64) = .empty;
    defer xs.deinit(allocator);
    var ys: std.ArrayList(f64) = .empty;
    defer ys.deinit(allocator);

    // points is either a raw list of pairs, or a (list ...) or (vector ...) structure
    const points_data = if (points.list.items.len > 0 and points.list.items[0].* == .symbol) blk: {
        const sym = points.list.items[0].symbol;
        if (std.mem.eql(u8, sym, "list") or std.mem.eql(u8, sym, "vector")) {
            break :blk points.list.items[1..];
        }
        break :blk points.list.items;
    } else points.list.items;

    for (points_data) |pt| {
        // Each point is either a raw list or a (vector x y) structure
        const pt_data = if (pt.* == .list and pt.list.items.len > 0 and pt.list.items[0].* == .symbol and
            std.mem.eql(u8, pt.list.items[0].symbol, "vector"))
            pt.list.items[1..]
        else if (pt.* == .list)
            pt.list.items
        else
            return BuiltinError.InvalidArgument;

        if (pt_data.len != 2) return BuiltinError.InvalidArgument;
        if (pt_data[0].* != .number or pt_data[1].* != .number) return BuiltinError.InvalidArgument;
        xs.append(allocator, pt_data[0].number) catch return BuiltinError.OutOfMemory;
        ys.append(allocator, pt_data[1].number) catch return BuiltinError.OutOfMemory;
    }

    const n = xs.items.len;
    if (n == 0) return BuiltinError.InvalidArgument;

    // Compute divided differences table
    var dd: std.ArrayList(std.ArrayList(f64)) = .empty;
    defer {
        for (dd.items) |*row| {
            row.deinit(allocator);
        }
        dd.deinit(allocator);
    }

    // First column is y values
    var first_col: std.ArrayList(f64) = .empty;
    for (ys.items) |y| {
        first_col.append(allocator, y) catch return BuiltinError.OutOfMemory;
    }
    dd.append(allocator, first_col) catch return BuiltinError.OutOfMemory;

    // Compute higher order differences
    var k: usize = 1;
    while (k < n) : (k += 1) {
        var col: std.ArrayList(f64) = .empty;
        var i: usize = 0;
        while (i < n - k) : (i += 1) {
            const diff = (dd.items[k - 1].items[i + 1] - dd.items[k - 1].items[i]) / (xs.items[i + k] - xs.items[i]);
            col.append(allocator, diff) catch return BuiltinError.OutOfMemory;
        }
        dd.append(allocator, col) catch return BuiltinError.OutOfMemory;
    }

    // Build Newton form: f[x0] + f[x0,x1](x-x0) + f[x0,x1,x2](x-x0)(x-x1) + ...
    var terms: std.ArrayList(*Expr) = .empty;
    errdefer {
        for (terms.items) |item| {
            item.deinit(allocator);
            allocator.destroy(item);
        }
        terms.deinit(allocator);
    }

    const plus_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    plus_op.* = .{ .symbol = "+" };
    terms.append(allocator, plus_op) catch return BuiltinError.OutOfMemory;

    k = 0;
    while (k < n) : (k += 1) {
        const coeff = dd.items[k].items[0];
        if (@abs(coeff) < 1e-15) continue; // Skip near-zero terms

        if (k == 0) {
            const term = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            term.* = .{ .number = coeff };
            terms.append(allocator, term) catch return BuiltinError.OutOfMemory;
        } else {
            var mult_terms: std.ArrayList(*Expr) = .empty;
            const mult_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            mult_op.* = .{ .symbol = "*" };
            mult_terms.append(allocator, mult_op) catch return BuiltinError.OutOfMemory;

            const coeff_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            coeff_expr.* = .{ .number = coeff };
            mult_terms.append(allocator, coeff_expr) catch return BuiltinError.OutOfMemory;

            // Product of (x - x_j) for j = 0 to k-1
            var j: usize = 0;
            while (j < k) : (j += 1) {
                var sub_list: std.ArrayList(*Expr) = .empty;
                const sub_op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                sub_op.* = .{ .symbol = "-" };
                sub_list.append(allocator, sub_op) catch return BuiltinError.OutOfMemory;
                const var_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                var_expr.* = .{ .symbol = var_name };
                sub_list.append(allocator, var_expr) catch return BuiltinError.OutOfMemory;
                const xj = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                xj.* = .{ .number = xs.items[j] };
                sub_list.append(allocator, xj) catch return BuiltinError.OutOfMemory;
                const sub_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
                sub_expr.* = .{ .list = sub_list };
                mult_terms.append(allocator, sub_expr) catch return BuiltinError.OutOfMemory;
            }

            const term = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            term.* = .{ .list = mult_terms };
            terms.append(allocator, term) catch return BuiltinError.OutOfMemory;
        }
    }

    const poly = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    poly.* = .{ .list = terms };

    // Simplify away (- x 0) and zero terms
    const simplified = symbolic.simplify(poly, allocator) catch {
        poly.deinit(allocator);
        allocator.destroy(poly);
        return BuiltinError.OutOfMemory;
    };
    poly.deinit(allocator);
    allocator.destroy(poly);

    return simplified;
}

// ============================================================================
// Numerical Root Finding
// ============================================================================

pub fn builtin_newton_raphson(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (newton-raphson expr var x0) - find root using Newton-Raphson method
    // (newton-raphson expr var x0 tol) - with custom tolerance
    // (newton-raphson expr var x0 tol max-iter) - with custom max iterations
    if (args.items.len < 3) return BuiltinError.InvalidArgument;

    const expr_arg = args.items[0];
    const var_arg = args.items[1];
    const x0_arg = args.items[2];

    if (var_arg.* != .symbol and var_arg.* != .owned_symbol) return BuiltinError.InvalidArgument;
    if (x0_arg.* != .number) return BuiltinError.InvalidArgument;

    const var_name = if (var_arg.* == .symbol) var_arg.symbol else var_arg.owned_symbol;
    var x = x0_arg.number;

    const tol: f64 = if (args.items.len > 3 and args.items[3].* == .number) args.items[3].number else 1e-10;
    const max_iter: usize = if (args.items.len > 4 and args.items[4].* == .number) @intFromFloat(args.items[4].number) else 100;

    const allocator = env.allocator;

    // Compute derivative
    const deriv = symbolic.diff(expr_arg, var_name, allocator) catch return BuiltinError.OutOfMemory;
    defer {
        deriv.deinit(allocator);
        allocator.destroy(deriv);
    }

    // Newton-Raphson iteration: x_{n+1} = x_n - f(x_n) / f'(x_n)
    var iter: usize = 0;
    while (iter < max_iter) : (iter += 1) {
        const fx = evaluateAt(expr_arg, var_name, x, allocator, env) catch {
            // Can't evaluate, return symbolic result
            return createSymbolicNewtonRaphson(expr_arg, var_arg, x0_arg, tol, max_iter, env);
        };
        const dfx = evaluateAt(deriv, var_name, x, allocator, env) catch {
            return createSymbolicNewtonRaphson(expr_arg, var_arg, x0_arg, tol, max_iter, env);
        };

        if (@abs(dfx) < 1e-15) {
            // Derivative too small, can't continue
            break;
        }

        const x_new = x - fx / dfx;

        if (@abs(x_new - x) < tol) {
            const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            result.* = .{ .number = x_new };
            return result;
        }

        x = x_new;
    }

    // Return final approximation
    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = x };
    return result;
}

fn createSymbolicNewtonRaphson(expr: *const Expr, var_arg: *const Expr, x0: *const Expr, tol: f64, max_iter: usize, env: *Env) BuiltinError!*Expr {
    const allocator = env.allocator;

    var list: std.ArrayList(*Expr) = .empty;
    const op = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    op.* = .{ .symbol = "newton-raphson" };
    list.append(allocator, op) catch return BuiltinError.OutOfMemory;

    const expr_copy = symbolic.copyExpr(expr, allocator) catch return BuiltinError.OutOfMemory;
    list.append(allocator, expr_copy) catch return BuiltinError.OutOfMemory;

    const var_copy = symbolic.copyExpr(var_arg, allocator) catch return BuiltinError.OutOfMemory;
    list.append(allocator, var_copy) catch return BuiltinError.OutOfMemory;

    const x0_copy = symbolic.copyExpr(x0, allocator) catch return BuiltinError.OutOfMemory;
    list.append(allocator, x0_copy) catch return BuiltinError.OutOfMemory;

    const tol_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    tol_expr.* = .{ .number = tol };
    list.append(allocator, tol_expr) catch return BuiltinError.OutOfMemory;

    const iter_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    iter_expr.* = .{ .number = @floatFromInt(max_iter) };
    list.append(allocator, iter_expr) catch return BuiltinError.OutOfMemory;

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = list };
    return result;
}

pub fn builtin_bisection(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (bisection expr var a b) - find root using bisection method in [a,b]
    // (bisection expr var a b tol) - with custom tolerance
    if (args.items.len < 4) return BuiltinError.InvalidArgument;

    const expr_arg = args.items[0];
    const var_arg = args.items[1];
    const a_arg = args.items[2];
    const b_arg = args.items[3];

    if (var_arg.* != .symbol and var_arg.* != .owned_symbol) return BuiltinError.InvalidArgument;
    if (a_arg.* != .number or b_arg.* != .number) return BuiltinError.InvalidArgument;

    const var_name = if (var_arg.* == .symbol) var_arg.symbol else var_arg.owned_symbol;
    var a = a_arg.number;
    var b = b_arg.number;

    const tol: f64 = if (args.items.len > 4 and args.items[4].* == .number) args.items[4].number else 1e-10;

    const allocator = env.allocator;

    // Evaluate at endpoints
    var fa = evaluateAt(expr_arg, var_name, a, allocator, env) catch return BuiltinError.InvalidArgument;
    const fb = evaluateAt(expr_arg, var_name, b, allocator, env) catch return BuiltinError.InvalidArgument;

    // Check for sign change: without one, bisection cannot bracket a root
    if (fa * fb > 0) {
        return BuiltinError.InvalidArgument;
    }

    // Bisection iteration
    var iter: usize = 0;
    while (iter < 100 and (b - a) > tol) : (iter += 1) {
        const mid = (a + b) / 2.0;
        const fmid = evaluateAt(expr_arg, var_name, mid, allocator, env) catch break;

        if (@abs(fmid) < tol) {
            const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            result.* = .{ .number = mid };
            return result;
        }

        if (fa * fmid < 0) {
            b = mid;
        } else {
            a = mid;
            fa = fmid;
        }
    }

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = (a + b) / 2.0 };
    return result;
}

// ============================================================================
// Continued Fractions
// ============================================================================

pub fn builtin_to_cf(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (to-cf x) - convert number to continued fraction representation
    // (to-cf x n) - with maximum n terms
    if (args.items.len == 0) return BuiltinError.InvalidArgument;

    const x_arg = args.items[0];
    if (x_arg.* != .number) return BuiltinError.InvalidArgument;

    var x = x_arg.number;
    const max_terms: usize = if (args.items.len > 1 and args.items[1].* == .number)
        @intFromFloat(@max(1, args.items[1].number))
    else
        20;

    const allocator = env.allocator;

    // Build continued fraction [a0; a1, a2, ...]
    var terms: std.ArrayList(*Expr) = .empty;

    const cf_sym = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    cf_sym.* = .{ .symbol = "cf" };
    terms.append(allocator, cf_sym) catch return BuiltinError.OutOfMemory;

    var i: usize = 0;
    while (i < max_terms) : (i += 1) {
        const a = @floor(x);
        const a_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        a_expr.* = .{ .number = a };
        terms.append(allocator, a_expr) catch return BuiltinError.OutOfMemory;

        const frac = x - a;
        if (@abs(frac) < 1e-12) break;

        x = 1.0 / frac;
        if (!std.math.isFinite(x)) break;
    }

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = terms };
    return result;
}

pub fn builtin_from_cf(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (from-cf (cf a0 a1 a2 ...)) - evaluate continued fraction to rational/float
    if (args.items.len == 0) return BuiltinError.InvalidArgument;

    const cf = args.items[0];
    if (cf.* != .list) return BuiltinError.InvalidArgument;

    const allocator = env.allocator;
    const lst = cf.list;

    // Check for cf tag
    var terms_start: usize = 0;
    if (lst.items.len > 0 and lst.items[0].* == .symbol and
        std.mem.eql(u8, lst.items[0].symbol, "cf"))
    {
        terms_start = 1;
    }

    if (lst.items.len <= terms_start) {
        const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = 0 };
        return result;
    }

    // Evaluate from the end: [a0; a1, ..., an] = a0 + 1/(a1 + 1/(... + 1/an))
    var value: f64 = 0;

    var i: usize = lst.items.len;
    while (i > terms_start) {
        i -= 1;
        const a = lst.items[i];
        if (a.* != .number) return BuiltinError.InvalidArgument;

        if (i == lst.items.len - 1) {
            value = a.number;
        } else {
            value = a.number + 1.0 / value;
        }
    }

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = value };
    return result;
}

pub fn builtin_cf_convergent(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (cf-convergent (cf a0 a1 ...) n) - get nth convergent as (rational p q)
    if (args.items.len < 2) return BuiltinError.InvalidArgument;

    const cf = args.items[0];
    const n_arg = args.items[1];

    if (cf.* != .list or n_arg.* != .number) return BuiltinError.InvalidArgument;

    const n: usize = @intFromFloat(@max(0, n_arg.number));
    const allocator = env.allocator;
    const lst = cf.list;

    // Check for cf tag
    var terms_start: usize = 0;
    if (lst.items.len > 0 and lst.items[0].* == .symbol and
        std.mem.eql(u8, lst.items[0].symbol, "cf"))
    {
        terms_start = 1;
    }

    // Compute convergent p_n/q_n using recurrence:
    // p_{-2} = 0, p_{-1} = 1
    // q_{-2} = 1, q_{-1} = 0
    // p_k = a_k * p_{k-1} + p_{k-2}
    // q_k = a_k * q_{k-1} + q_{k-2}
    // So p_0 = a_0 * 1 + 0 = a_0, q_0 = a_0 * 0 + 1 = 1

    var p_prev: f64 = 0; // p_{-2}
    var q_prev: f64 = 1; // q_{-2}
    var p_curr: f64 = 1; // p_{-1}
    var q_curr: f64 = 0; // q_{-1}

    var k: usize = 0;
    while (k <= n and terms_start + k < lst.items.len) : (k += 1) {
        const a = lst.items[terms_start + k];
        if (a.* != .number) return BuiltinError.InvalidArgument;

        const a_val = a.number;
        const p_new = a_val * p_curr + p_prev;
        const q_new = a_val * q_curr + q_prev;

        p_prev = p_curr;
        q_prev = q_curr;
        p_curr = p_new;
        q_curr = q_new;
    }

    // Return as (rational p q)
    var result_list: std.ArrayList(*Expr) = .empty;
    const rat_sym = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    rat_sym.* = .{ .symbol = "rational" };
    result_list.append(allocator, rat_sym) catch return BuiltinError.OutOfMemory;

    const p_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    p_expr.* = .{ .number = p_curr };
    result_list.append(allocator, p_expr) catch return BuiltinError.OutOfMemory;

    const q_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    q_expr.* = .{ .number = q_curr };
    result_list.append(allocator, q_expr) catch return BuiltinError.OutOfMemory;

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_cf_rational(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (cf-rational p q) - continued fraction of rational p/q
    if (args.items.len < 2) return BuiltinError.InvalidArgument;

    const p_arg = args.items[0];
    const q_arg = args.items[1];

    if (p_arg.* != .number or q_arg.* != .number) return BuiltinError.InvalidArgument;
    if (p_arg.number != @floor(p_arg.number) or q_arg.number != @floor(q_arg.number)) return BuiltinError.InvalidArgument;
    if (@abs(p_arg.number) > 9.0e15 or @abs(q_arg.number) > 9.0e15) return BuiltinError.InvalidArgument;

    var p: i64 = @intFromFloat(p_arg.number);
    var q: i64 = @intFromFloat(q_arg.number);

    if (q == 0) return BuiltinError.InvalidArgument;

    // Normalize so the denominator is positive (p/-q == -p/q); the
    // floor-based Euclidean loop below requires q > 0.
    if (q < 0) {
        p = -p;
        q = -q;
    }

    const allocator = env.allocator;

    var terms: std.ArrayList(*Expr) = .empty;
    const cf_sym = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    cf_sym.* = .{ .symbol = "cf" };
    terms.append(allocator, cf_sym) catch return BuiltinError.OutOfMemory;

    // Euclidean algorithm to get continued fraction coefficients
    // (floor division so negative rationals get canonical form)
    while (q != 0) {
        const a = @divFloor(p, q);
        const a_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        a_expr.* = .{ .number = @floatFromInt(a) };
        terms.append(allocator, a_expr) catch return BuiltinError.OutOfMemory;

        const r = @mod(p, q);
        p = q;
        q = r;
    }

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = terms };
    return result;
}

// ============================================================================
// List Operations
// ============================================================================

pub fn builtin_car(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (car list) - get first element
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const lst = args.items[0];
    if (lst.* != .list) return BuiltinError.InvalidArgument;

    const items = lst.list.items;
    if (items.len == 0) return BuiltinError.InvalidArgument;

    // If the list is tagged (vector, matrix, etc.), skip the tag
    const start_idx: usize = if (items.len > 0 and items[0].* == .symbol)
        (if (std.mem.eql(u8, items[0].symbol, "vector") or
            std.mem.eql(u8, items[0].symbol, "list") or
            std.mem.eql(u8, items[0].symbol, "cf")) @as(usize, 1) else 0)
    else
        0;

    if (start_idx >= items.len) return BuiltinError.InvalidArgument;

    return symbolic.copyExpr(items[start_idx], env.allocator) catch return BuiltinError.OutOfMemory;
}

pub fn builtin_cdr(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (cdr list) - get rest of list (everything but first)
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const lst = args.items[0];
    if (lst.* != .list) return BuiltinError.InvalidArgument;

    const items = lst.list.items;
    const allocator = env.allocator;

    // If the list is tagged, preserve the tag
    var tag: ?[]const u8 = null;
    var start_idx: usize = 0;

    if (items.len > 0 and items[0].* == .symbol) {
        if (std.mem.eql(u8, items[0].symbol, "vector") or
            std.mem.eql(u8, items[0].symbol, "list") or
            std.mem.eql(u8, items[0].symbol, "cf"))
        {
            tag = items[0].symbol;
            start_idx = 1;
        }
    }

    if (start_idx + 1 > items.len) {
        // Return empty list
        var result_list: std.ArrayList(*Expr) = .empty;
        if (tag) |t| {
            const tag_sym = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
            tag_sym.* = .{ .symbol = t };
            result_list.append(allocator, tag_sym) catch return BuiltinError.OutOfMemory;
        }
        const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .list = result_list };
        return result;
    }

    var result_list: std.ArrayList(*Expr) = .empty;
    if (tag) |t| {
        const tag_sym = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        tag_sym.* = .{ .symbol = t };
        result_list.append(allocator, tag_sym) catch return BuiltinError.OutOfMemory;
    }

    // Add all elements after the first data element
    for (items[start_idx + 1 ..]) |item| {
        const copy = symbolic.copyExpr(item, allocator) catch return BuiltinError.OutOfMemory;
        result_list.append(allocator, copy) catch return BuiltinError.OutOfMemory;
    }

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

fn listDataSlice(expr: *const Expr) BuiltinError![]const *Expr {
    if (expr.* != .list) return BuiltinError.InvalidArgument;
    const items = expr.list.items;
    if (items.len > 0 and items[0].* == .symbol and
        (std.mem.eql(u8, items[0].symbol, "list") or
        std.mem.eql(u8, items[0].symbol, "vector") or
        std.mem.eql(u8, items[0].symbol, "cf")))
    {
        return items[1..];
    }
    return items;
}

fn makeListWithTag(allocator: std.mem.Allocator, tagged: bool, elems: []const *Expr) BuiltinError!*Expr {
    var result_list: std.ArrayList(*Expr) = .empty;
    errdefer {
        for (result_list.items) |it| {
            it.deinit(allocator);
            allocator.destroy(it);
        }
        result_list.deinit(allocator);
    }
    if (tagged) {
        const head = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        head.* = .{ .symbol = "list" };
        result_list.append(allocator, head) catch return BuiltinError.OutOfMemory;
    }
    for (elems) |item| {
        const copy = symbolic.copyExpr(item, allocator) catch return BuiltinError.OutOfMemory;
        result_list.append(allocator, copy) catch return BuiltinError.OutOfMemory;
    }
    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_last(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 1) return BuiltinError.InvalidArgument;
    const data = try listDataSlice(args.items[0]);
    if (data.len == 0) return BuiltinError.InvalidArgument;
    return symbolic.copyExpr(data[data.len - 1], env.allocator) catch return BuiltinError.OutOfMemory;
}

pub fn builtin_take(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 2) return BuiltinError.InvalidArgument;
    const data = try listDataSlice(args.items[0]);
    if (args.items[1].* != .number or args.items[1].number < 0) return BuiltinError.InvalidArgument;
    const n: usize = @min(data.len, @as(usize, @intFromFloat(args.items[1].number)));
    return makeListWithTag(env.allocator, isTaggedList(args.items[0], "list"), data[0..n]);
}

pub fn builtin_drop(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 2) return BuiltinError.InvalidArgument;
    const data = try listDataSlice(args.items[0]);
    if (args.items[1].* != .number or args.items[1].number < 0) return BuiltinError.InvalidArgument;
    const n: usize = @min(data.len, @as(usize, @intFromFloat(args.items[1].number)));
    return makeListWithTag(env.allocator, isTaggedList(args.items[0], "list"), data[n..]);
}

pub fn builtin_zip(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 2) return BuiltinError.InvalidArgument;
    const a = try listDataSlice(args.items[0]);
    const b = try listDataSlice(args.items[1]);
    const n = @min(a.len, b.len);
    const allocator = env.allocator;
    var result_list: std.ArrayList(*Expr) = .empty;
    errdefer {
        for (result_list.items) |it| {
            it.deinit(allocator);
            allocator.destroy(it);
        }
        result_list.deinit(allocator);
    }
    if (isTaggedList(args.items[0], "list")) {
        const head = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        head.* = .{ .symbol = "list" };
        result_list.append(allocator, head) catch return BuiltinError.OutOfMemory;
    }
    for (0..n) |i| {
        const pair_elems = [_]*Expr{ a[i], b[i] };
        const pair = try makeListWithTag(allocator, true, &pair_elems);
        result_list.append(allocator, pair) catch return BuiltinError.OutOfMemory;
    }
    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_repeat(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    if (args.items.len != 2) return BuiltinError.InvalidArgument;
    if (args.items[1].* != .number or args.items[1].number < 0) return BuiltinError.InvalidArgument;
    const n: usize = @intFromFloat(args.items[1].number);
    const allocator = env.allocator;
    var result_list: std.ArrayList(*Expr) = .empty;
    errdefer {
        for (result_list.items) |it| {
            it.deinit(allocator);
            allocator.destroy(it);
        }
        result_list.deinit(allocator);
    }
    const head = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    head.* = .{ .symbol = "list" };
    result_list.append(allocator, head) catch return BuiltinError.OutOfMemory;
    for (0..n) |_| {
        const copy = symbolic.copyExpr(args.items[0], allocator) catch return BuiltinError.OutOfMemory;
        result_list.append(allocator, copy) catch return BuiltinError.OutOfMemory;
    }
    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_cons(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (cons elem list) - prepend element to list
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const elem = args.items[0];
    const lst = args.items[1];

    const allocator = env.allocator;
    var result_list: std.ArrayList(*Expr) = .empty;

    // Copy the element first
    const elem_copy = symbolic.copyExpr(elem, allocator) catch return BuiltinError.OutOfMemory;

    if (lst.* == .list) {
        const items = lst.list.items;
        // Check for tag
        if (items.len > 0 and items[0].* == .symbol and
            (std.mem.eql(u8, items[0].symbol, "vector") or
                std.mem.eql(u8, items[0].symbol, "list") or
                std.mem.eql(u8, items[0].symbol, "cf")))
        {
            // Preserve tag
            const tag_copy = symbolic.copyExpr(items[0], allocator) catch return BuiltinError.OutOfMemory;
            result_list.append(allocator, tag_copy) catch return BuiltinError.OutOfMemory;
            result_list.append(allocator, elem_copy) catch return BuiltinError.OutOfMemory;
            // Copy rest
            for (items[1..]) |item| {
                const copy = symbolic.copyExpr(item, allocator) catch return BuiltinError.OutOfMemory;
                result_list.append(allocator, copy) catch return BuiltinError.OutOfMemory;
            }
        } else {
            // No tag, just prepend
            result_list.append(allocator, elem_copy) catch return BuiltinError.OutOfMemory;
            for (items) |item| {
                const copy = symbolic.copyExpr(item, allocator) catch return BuiltinError.OutOfMemory;
                result_list.append(allocator, copy) catch return BuiltinError.OutOfMemory;
            }
        }
    } else {
        // Second arg not a list, create pair
        result_list.append(allocator, elem_copy) catch return BuiltinError.OutOfMemory;
        const lst_copy = symbolic.copyExpr(lst, allocator) catch return BuiltinError.OutOfMemory;
        result_list.append(allocator, lst_copy) catch return BuiltinError.OutOfMemory;
    }

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_list_fn(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (list e1 e2 ...) - create a list
    const allocator = env.allocator;

    var result_list: std.ArrayList(*Expr) = .empty;
    const list_sym = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    list_sym.* = .{ .symbol = "list" };
    result_list.append(allocator, list_sym) catch return BuiltinError.OutOfMemory;

    for (args.items) |arg| {
        const copy = symbolic.copyExpr(arg, allocator) catch return BuiltinError.OutOfMemory;
        result_list.append(allocator, copy) catch return BuiltinError.OutOfMemory;
    }

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_length(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // Strings report their length in bytes
    if (args.items.len == 1 and args.items[0].* == .string) {
        const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        result.* = .{ .number = @floatFromInt(args.items[0].string.len) };
        return result;
    }
    // (length list) - get length of list
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const lst = args.items[0];
    if (lst.* != .list) return BuiltinError.InvalidArgument;

    const items = lst.list.items;

    // Account for tagged lists
    const len: usize = if (items.len > 0 and items[0].* == .symbol and
        (std.mem.eql(u8, items[0].symbol, "vector") or
            std.mem.eql(u8, items[0].symbol, "list") or
            std.mem.eql(u8, items[0].symbol, "cf") or
            std.mem.eql(u8, items[0].symbol, "matrix")))
        items.len - 1
    else
        items.len;

    const result = env.allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = @floatFromInt(len) };
    return result;
}

pub fn builtin_nth(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (nth list n) - get nth element (0-indexed)
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const lst = args.items[0];
    const n_arg = args.items[1];

    if (lst.* != .list or n_arg.* != .number) return BuiltinError.InvalidArgument;

    const items = lst.list.items;

    // Account for tagged lists
    const start_idx: usize = if (items.len > 0 and items[0].* == .symbol and
        (std.mem.eql(u8, items[0].symbol, "vector") or
            std.mem.eql(u8, items[0].symbol, "list") or
            std.mem.eql(u8, items[0].symbol, "cf")))
        1
    else
        0;

    const n = floatToIndex(n_arg.number, items.len - start_idx) orelse return BuiltinError.InvalidArgument;

    return symbolic.copyExpr(items[start_idx + n], env.allocator) catch return BuiltinError.OutOfMemory;
}

pub fn builtin_map(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (map fn list) - apply fn to each element
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const func = args.items[0];
    const lst = args.items[1];

    if (lst.* != .list) return BuiltinError.InvalidArgument;

    const allocator = env.allocator;
    const items = lst.list.items;

    var result_list: std.ArrayList(*Expr) = .empty;

    // Preserve tag if present
    var start_idx: usize = 0;
    if (items.len > 0 and items[0].* == .symbol and
        (std.mem.eql(u8, items[0].symbol, "vector") or
            std.mem.eql(u8, items[0].symbol, "list")))
    {
        const tag_copy = symbolic.copyExpr(items[0], allocator) catch return BuiltinError.OutOfMemory;
        result_list.append(allocator, tag_copy) catch return BuiltinError.OutOfMemory;
        start_idx = 1;
    }

    // Apply the function to each element (lambdas are called directly,
    // without copying the function per element)
    for (items[start_idx..]) |item| {
        var one_arg = [_]*Expr{item};
        const eval_result = applyFunction(func, &one_arg, env) catch |err| return builtinError(err);
        result_list.append(allocator, eval_result) catch return BuiltinError.OutOfMemory;
    }

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_filter(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (filter pred list) - keep elements where pred is true (non-zero)
    if (args.items.len != 2) return BuiltinError.InvalidArgument;

    const pred = args.items[0];
    const lst = args.items[1];

    if (lst.* != .list) return BuiltinError.InvalidArgument;

    const allocator = env.allocator;
    const items = lst.list.items;

    var result_list: std.ArrayList(*Expr) = .empty;

    // Preserve tag if present
    var start_idx: usize = 0;
    if (items.len > 0 and items[0].* == .symbol and
        (std.mem.eql(u8, items[0].symbol, "vector") or
            std.mem.eql(u8, items[0].symbol, "list")))
    {
        const tag_copy = symbolic.copyExpr(items[0], allocator) catch return BuiltinError.OutOfMemory;
        result_list.append(allocator, tag_copy) catch return BuiltinError.OutOfMemory;
        start_idx = 1;
    }

    for (items[start_idx..]) |item| {
        var one_arg = [_]*Expr{item};
        const eval_result = applyFunction(pred, &one_arg, env) catch |err| switch (err) {
            error.OutOfMemory => return BuiltinError.OutOfMemory,
            else => continue, // Skip on error
        };

        // Check if result is truthy (non-zero number)
        const keep = if (eval_result.* == .number) eval_result.number != 0 else true;

        eval_result.deinit(allocator);
        allocator.destroy(eval_result);

        if (keep) {
            const copy = symbolic.copyExpr(item, allocator) catch return BuiltinError.OutOfMemory;
            result_list.append(allocator, copy) catch return BuiltinError.OutOfMemory;
        }
    }

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_reduce(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (reduce fn init list) - fold list with fn
    if (args.items.len != 3) return BuiltinError.InvalidArgument;

    const func = args.items[0];
    const init = args.items[1];
    const lst = args.items[2];

    if (lst.* != .list) return BuiltinError.InvalidArgument;

    const allocator = env.allocator;
    const items = lst.list.items;

    var acc = symbolic.copyExpr(init, allocator) catch return BuiltinError.OutOfMemory;

    // Skip tag if present
    var start_idx: usize = 0;
    if (items.len > 0 and items[0].* == .symbol and
        (std.mem.eql(u8, items[0].symbol, "vector") or
            std.mem.eql(u8, items[0].symbol, "list")))
    {
        start_idx = 1;
    }

    for (items[start_idx..]) |item| {
        var two_args = [_]*Expr{ acc, item };
        const new_acc = applyFunction(func, &two_args, env) catch |err| {
            acc.deinit(allocator);
            allocator.destroy(acc);
            return builtinError(err);
        };
        acc.deinit(allocator);
        allocator.destroy(acc);
        acc = new_acc;
    }

    return acc;
}

pub fn builtin_append(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (append list1 list2 ...) - concatenate lists
    const allocator = env.allocator;

    var result_list: std.ArrayList(*Expr) = .empty;
    var has_tag = false;

    for (args.items) |arg| {
        if (arg.* != .list) continue;

        const items = arg.list.items;
        var start_idx: usize = 0;

        // Check for tag
        if (items.len > 0 and items[0].* == .symbol) {
            if (std.mem.eql(u8, items[0].symbol, "vector") or
                std.mem.eql(u8, items[0].symbol, "list"))
            {
                if (!has_tag) {
                    has_tag = true;
                    const tag_copy = symbolic.copyExpr(items[0], allocator) catch return BuiltinError.OutOfMemory;
                    result_list.append(allocator, tag_copy) catch return BuiltinError.OutOfMemory;
                }
                start_idx = 1;
            }
        }

        for (items[start_idx..]) |item| {
            const copy = symbolic.copyExpr(item, allocator) catch return BuiltinError.OutOfMemory;
            result_list.append(allocator, copy) catch return BuiltinError.OutOfMemory;
        }
    }

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_reverse(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (reverse list) - reverse a list
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const lst = args.items[0];
    if (lst.* != .list) return BuiltinError.InvalidArgument;

    const allocator = env.allocator;
    const items = lst.list.items;

    var result_list: std.ArrayList(*Expr) = .empty;

    // Check for tag
    var start_idx: usize = 0;
    if (items.len > 0 and items[0].* == .symbol and
        (std.mem.eql(u8, items[0].symbol, "vector") or
            std.mem.eql(u8, items[0].symbol, "list")))
    {
        const tag_copy = symbolic.copyExpr(items[0], allocator) catch return BuiltinError.OutOfMemory;
        result_list.append(allocator, tag_copy) catch return BuiltinError.OutOfMemory;
        start_idx = 1;
    }

    // Add elements in reverse order
    var i: usize = items.len;
    while (i > start_idx) {
        i -= 1;
        const copy = symbolic.copyExpr(items[i], allocator) catch return BuiltinError.OutOfMemory;
        result_list.append(allocator, copy) catch return BuiltinError.OutOfMemory;
    }

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_range(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (range end) - [0, 1, ..., end-1]
    // (range start end) - [start, start+1, ..., end-1]
    // (range start end step) - [start, start+step, ...]
    if (args.items.len == 0) return BuiltinError.InvalidArgument;

    const allocator = env.allocator;

    var start: f64 = 0;
    var end: f64 = 0;
    var step: f64 = 1;

    if (args.items.len == 1) {
        if (args.items[0].* != .number) return BuiltinError.InvalidArgument;
        end = args.items[0].number;
    } else if (args.items.len == 2) {
        if (args.items[0].* != .number or args.items[1].* != .number) return BuiltinError.InvalidArgument;
        start = args.items[0].number;
        end = args.items[1].number;
    } else {
        if (args.items[0].* != .number or args.items[1].* != .number or args.items[2].* != .number)
            return BuiltinError.InvalidArgument;
        start = args.items[0].number;
        end = args.items[1].number;
        step = args.items[2].number;
    }

    if (step == 0) return BuiltinError.InvalidArgument;

    var result_list: std.ArrayList(*Expr) = .empty;
    const list_sym = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    list_sym.* = .{ .symbol = "list" };
    result_list.append(allocator, list_sym) catch return BuiltinError.OutOfMemory;

    var val = start;
    var count: usize = 0;
    const max_count: usize = 10000; // Safety limit

    while (count < max_count) : (count += 1) {
        if ((step > 0 and val >= end) or (step < 0 and val <= end)) break;

        const num_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        num_expr.* = .{ .number = val };
        result_list.append(allocator, num_expr) catch return BuiltinError.OutOfMemory;

        val += step;
    }

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

// ============================================================================
// Memoization Functions
// ============================================================================

/// Global memo cache using string keys for expression results
var memo_cache: ?std.StringHashMap(*Expr) = null;

/// Convert expression to string for caching key
fn memoExprToString(expr: *const Expr, allocator: std.mem.Allocator) ![]u8 {
    var result: std.Io.Writer.Allocating = .init(allocator);
    errdefer result.deinit();
    try memoWriteExpr(expr, &result.writer);
    return result.toOwnedSlice();
}

fn memoWriteExpr(expr: *const Expr, writer: anytype) !void {
    if (expr.* == .big) {
        try writeBig(expr.big, writer);
        return;
    }
    if (asRational(expr)) |r| {
        if (expr.* == .list) {
            try writer.print("{d}/{d}", .{ r.p, r.q });
            return;
        }
    }
    switch (expr.*) {
        .big => |b| try writeBig(b, writer),
        .dict => |d| {
            // Round-trippable form: (dict "k" v ...)
            try writer.print("(dict", .{});
            var dict_it = d.map.iterator();
            while (dict_it.next()) |entry| {
                try writer.print(" \"{s}\" ", .{entry.key_ptr.*});
                try memoWriteExpr(entry.value_ptr.*, writer);
            }
            try writer.print(")", .{});
        },
        .string => |s| try writer.print("\"{s}\"", .{s}),
        .number => |n| {
            if (n == @floor(n) and @abs(n) < 1e15) {
                try writer.print("{d:.0}", .{n});
            } else {
                try writer.print("{d}", .{n});
            }
        },
        .symbol => |s| try writer.print("{s}", .{s}),
        .owned_symbol => |s| try writer.print("{s}", .{s}),
        .lambda => |lam| {
            try writer.print("(lambda (", .{});
            for (lam.params.items, 0..) |param, i| {
                if (i > 0) try writer.print(" ", .{});
                try writer.print("{s}", .{param});
            }
            try writer.print(") ", .{});
            try memoWriteExpr(lam.body, writer);
            try writer.print(")", .{});
        },
        .list => |lst| {
            if (lst.items.len > 0) {
                try writer.print("(", .{});
                try memoWriteExpr(lst.items[0], writer);
                for (lst.items[1..]) |item| {
                    try writer.print(" ", .{});
                    try memoWriteExpr(item, writer);
                }
                try writer.print(")", .{});
            } else {
                try writer.print("()", .{});
            }
        },
    }
}

pub fn builtin_memoize(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (memoize expr) - Evaluate and cache the expression
    // Returns cached result if same expression was seen before
    if (args.items.len != 1) return BuiltinError.InvalidArgument;

    const allocator = env.allocator;

    // Initialize cache if needed
    if (memo_cache == null) {
        memo_cache = std.StringHashMap(*Expr).init(allocator);
    }

    // Convert expression to string as key
    const key = memoExprToString(args.items[0], allocator) catch return BuiltinError.OutOfMemory;

    // Check cache
    if (memo_cache.?.get(key)) |cached| {
        allocator.free(key);
        return symbolic.copyExpr(cached, allocator) catch return BuiltinError.OutOfMemory;
    }

    // Evaluate and cache
    const evaluated = eval(args.items[0], env) catch return BuiltinError.EvaluationError;
    const copy = symbolic.copyExpr(evaluated, allocator) catch return BuiltinError.OutOfMemory;
    memo_cache.?.put(key, copy) catch return BuiltinError.OutOfMemory;

    return evaluated;
}

/// Frees the global memoization cache. Called on environment teardown so
/// memoized results don't leak at process exit.
pub fn deinitMemoCache() void {
    if (memo_cache) |*cache| {
        const allocator = cache.allocator;
        var iter = cache.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
            allocator.destroy(entry.value_ptr.*);
        }
        cache.deinit();
        memo_cache = null;
    }
}

pub fn builtin_memo_clear(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (memo-clear) - Clear the memoization cache
    _ = args;
    const allocator = env.allocator;

    if (memo_cache) |*cache| {
        var iter = cache.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
            allocator.destroy(entry.value_ptr.*);
        }
        cache.deinit();
        memo_cache = null;
    }

    // Return nil/empty list
    var nil_list: std.ArrayList(*Expr) = .empty;
    const nil_sym = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    nil_sym.* = .{ .symbol = "nil" };
    nil_list.append(allocator, nil_sym) catch return BuiltinError.OutOfMemory;
    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = nil_list };
    return result;
}

pub fn builtin_memo_stats(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (memo-stats) - Return statistics about the memo cache
    _ = args;
    const allocator = env.allocator;

    var count: f64 = 0;
    if (memo_cache) |cache| {
        count = @floatFromInt(cache.count());
    }

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .number = count };
    return result;
}

// ============================================================================
// Plotting Functions
// ============================================================================

pub fn builtin_plot_ascii(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (plot-ascii func x-min x-max) - Plot function as ASCII art
    // (plot-ascii func x-min x-max height width) - With custom dimensions
    if (args.items.len < 3) return BuiltinError.InvalidArgument;

    const allocator = env.allocator;
    const func = args.items[0];
    if (args.items[1].* != .number or args.items[2].* != .number)
        return BuiltinError.InvalidArgument;

    const x_min = args.items[1].number;
    const x_max = args.items[2].number;
    const height: usize = if (args.items.len > 3 and args.items[3].* == .number)
        @intFromFloat(@max(5, @min(50, args.items[3].number)))
    else
        20;
    const width: usize = if (args.items.len > 4 and args.items[4].* == .number)
        @intFromFloat(@max(20, @min(200, args.items[4].number)))
    else
        60;

    // Sample function at points
    var y_values: std.ArrayList(f64) = .empty;
    defer y_values.deinit(allocator);

    var y_min: f64 = std.math.inf(f64);
    var y_max: f64 = -std.math.inf(f64);

    const step = (x_max - x_min) / @as(f64, @floatFromInt(width - 1));
    var x = x_min;
    for (0..width) |_| {
        // Substitute x value and evaluate
        const x_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        x_expr.* = .{ .number = x };
        defer {
            x_expr.deinit(allocator);
            allocator.destroy(x_expr);
        }

        const subst = symbolic.substitute(func, "x", x_expr, allocator) catch return BuiltinError.OutOfMemory;
        defer {
            subst.deinit(allocator);
            allocator.destroy(subst);
        }

        const evaled = eval(subst, env) catch {
            y_values.append(allocator, std.math.nan(f64)) catch return BuiltinError.OutOfMemory;
            x += step;
            continue;
        };
        defer {
            evaled.deinit(allocator);
            allocator.destroy(evaled);
        }

        const y = if (evaled.* == .number) evaled.number else std.math.nan(f64);
        y_values.append(allocator, y) catch return BuiltinError.OutOfMemory;

        if (!std.math.isNan(y) and !std.math.isInf(y)) {
            y_min = @min(y_min, y);
            y_max = @max(y_max, y);
        }
        x += step;
    }

    // Handle edge cases
    if (std.math.isInf(y_min) or std.math.isInf(y_max)) {
        y_min = -1;
        y_max = 1;
    }
    if (y_min == y_max) {
        y_min -= 1;
        y_max += 1;
    }

    // Build ASCII plot
    var plot: std.Io.Writer.Allocating = .init(allocator);
    errdefer plot.deinit();

    const writer = &plot.writer;
    const y_range = y_max - y_min;

    for (0..height) |row| {
        const y_at_row = y_max - (@as(f64, @floatFromInt(row)) / @as(f64, @floatFromInt(height - 1))) * y_range;

        // Y-axis label
        writer.print("{d:8.2} |", .{y_at_row}) catch return BuiltinError.OutOfMemory;

        for (y_values.items) |y| {
            if (std.math.isNan(y) or std.math.isInf(y)) {
                writer.print(" ", .{}) catch return BuiltinError.OutOfMemory;
            } else {
                const y_pos = (y_max - y) / y_range * @as(f64, @floatFromInt(height - 1));
                const char_row: usize = @intFromFloat(@max(0, @min(@as(f64, @floatFromInt(height - 1)), y_pos)));
                if (char_row == row) {
                    writer.print("*", .{}) catch return BuiltinError.OutOfMemory;
                } else {
                    writer.print(" ", .{}) catch return BuiltinError.OutOfMemory;
                }
            }
        }
        writer.print("\n", .{}) catch return BuiltinError.OutOfMemory;
    }

    // X-axis
    writer.print("         +", .{}) catch return BuiltinError.OutOfMemory;
    for (0..width) |_| {
        writer.print("-", .{}) catch return BuiltinError.OutOfMemory;
    }
    writer.print("\n", .{}) catch return BuiltinError.OutOfMemory;

    // X-axis labels
    writer.print("         {d:.2}", .{x_min}) catch return BuiltinError.OutOfMemory;
    const label_space = width - 20;
    for (0..label_space) |_| {
        writer.print(" ", .{}) catch return BuiltinError.OutOfMemory;
    }
    writer.print("{d:.2}\n", .{x_max}) catch return BuiltinError.OutOfMemory;

    const plot_str = plot.toOwnedSlice() catch return BuiltinError.OutOfMemory;

    var result_list: std.ArrayList(*Expr) = .empty;
    const plot_sym = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    plot_sym.* = .{ .symbol = "plot" };
    result_list.append(allocator, plot_sym) catch return BuiltinError.OutOfMemory;

    const plot_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    plot_expr.* = .{ .owned_symbol = plot_str };
    result_list.append(allocator, plot_expr) catch return BuiltinError.OutOfMemory;

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_plot_svg(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (plot-svg func x-min x-max) - Plot function as SVG
    // (plot-svg func x-min x-max height width) - With custom dimensions
    if (args.items.len < 3) return BuiltinError.InvalidArgument;

    const allocator = env.allocator;
    const func = args.items[0];
    if (args.items[1].* != .number or args.items[2].* != .number)
        return BuiltinError.InvalidArgument;

    const x_min = args.items[1].number;
    const x_max = args.items[2].number;
    const svg_height: f64 = if (args.items.len > 3 and args.items[3].* == .number)
        @max(100, @min(1000, args.items[3].number))
    else
        400;
    const svg_width: f64 = if (args.items.len > 4 and args.items[4].* == .number)
        @max(100, @min(2000, args.items[4].number))
    else
        600;

    const margin: f64 = 50;
    const plot_width = svg_width - 2 * margin;
    const plot_height = svg_height - 2 * margin;
    const num_points: usize = 200;

    // Sample function at points
    var points: std.ArrayList(struct { x: f64, y: f64 }) = .empty;
    defer points.deinit(allocator);

    var y_min: f64 = std.math.inf(f64);
    var y_max: f64 = -std.math.inf(f64);

    const step = (x_max - x_min) / @as(f64, @floatFromInt(num_points - 1));
    var x = x_min;
    for (0..num_points) |_| {
        const x_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
        x_expr.* = .{ .number = x };
        defer {
            x_expr.deinit(allocator);
            allocator.destroy(x_expr);
        }

        const subst = symbolic.substitute(func, "x", x_expr, allocator) catch return BuiltinError.OutOfMemory;
        defer {
            subst.deinit(allocator);
            allocator.destroy(subst);
        }

        const evaled = eval(subst, env) catch {
            x += step;
            continue;
        };

        if (evaled.* == .number) {
            const y = evaled.number;
            if (!std.math.isNan(y) and !std.math.isInf(y)) {
                points.append(allocator, .{ .x = x, .y = y }) catch return BuiltinError.OutOfMemory;
                y_min = @min(y_min, y);
                y_max = @max(y_max, y);
            }
        }
        evaled.deinit(allocator);
        allocator.destroy(evaled);
        x += step;
    }

    if (std.math.isInf(y_min) or std.math.isInf(y_max)) {
        y_min = -1;
        y_max = 1;
    }
    if (y_min == y_max) {
        y_min -= 1;
        y_max += 1;
    }

    // Build SVG
    var svg: std.Io.Writer.Allocating = .init(allocator);
    errdefer svg.deinit();
    const writer = &svg.writer;

    // SVG header
    writer.print("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"{d:.0}\" height=\"{d:.0}\">\n", .{ svg_width, svg_height }) catch return BuiltinError.OutOfMemory;
    writer.print("  <rect width=\"100%\" height=\"100%\" fill=\"white\"/>\n", .{}) catch return BuiltinError.OutOfMemory;

    // Grid
    writer.print("  <g stroke=\"#eee\" stroke-width=\"1\">\n", .{}) catch return BuiltinError.OutOfMemory;
    var i: usize = 0;
    while (i <= 10) : (i += 1) {
        const gx = margin + @as(f64, @floatFromInt(i)) * plot_width / 10;
        const gy = margin + @as(f64, @floatFromInt(i)) * plot_height / 10;
        writer.print("    <line x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\"/>\n", .{ gx, margin, gx, svg_height - margin }) catch return BuiltinError.OutOfMemory;
        writer.print("    <line x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\"/>\n", .{ margin, gy, svg_width - margin, gy }) catch return BuiltinError.OutOfMemory;
    }
    writer.print("  </g>\n", .{}) catch return BuiltinError.OutOfMemory;

    // Axes
    writer.print("  <g stroke=\"black\" stroke-width=\"2\">\n", .{}) catch return BuiltinError.OutOfMemory;
    writer.print("    <line x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\"/>\n", .{ margin, svg_height - margin, svg_width - margin, svg_height - margin }) catch return BuiltinError.OutOfMemory;
    writer.print("    <line x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\"/>\n", .{ margin, margin, margin, svg_height - margin }) catch return BuiltinError.OutOfMemory;
    writer.print("  </g>\n", .{}) catch return BuiltinError.OutOfMemory;

    // Plot line
    if (points.items.len > 0) {
        writer.print("  <path d=\"M", .{}) catch return BuiltinError.OutOfMemory;
        for (points.items, 0..) |pt, idx| {
            const px = margin + (pt.x - x_min) / (x_max - x_min) * plot_width;
            const py = svg_height - margin - (pt.y - y_min) / (y_max - y_min) * plot_height;
            if (idx == 0) {
                writer.print("{d:.1} {d:.1}", .{ px, py }) catch return BuiltinError.OutOfMemory;
            } else {
                writer.print(" L{d:.1} {d:.1}", .{ px, py }) catch return BuiltinError.OutOfMemory;
            }
        }
        writer.print("\" fill=\"none\" stroke=\"blue\" stroke-width=\"2\"/>\n", .{}) catch return BuiltinError.OutOfMemory;
    }

    // Labels
    writer.print("  <text x=\"{d:.1}\" y=\"{d:.1}\" font-size=\"12\">{d:.2}</text>\n", .{ margin, svg_height - margin + 20, x_min }) catch return BuiltinError.OutOfMemory;
    writer.print("  <text x=\"{d:.1}\" y=\"{d:.1}\" font-size=\"12\">{d:.2}</text>\n", .{ svg_width - margin - 20, svg_height - margin + 20, x_max }) catch return BuiltinError.OutOfMemory;
    writer.print("  <text x=\"{d:.1}\" y=\"{d:.1}\" font-size=\"12\">{d:.2}</text>\n", .{ 5, svg_height - margin, y_min }) catch return BuiltinError.OutOfMemory;
    writer.print("  <text x=\"{d:.1}\" y=\"{d:.1}\" font-size=\"12\">{d:.2}</text>\n", .{ 5, margin + 10, y_max }) catch return BuiltinError.OutOfMemory;

    writer.print("</svg>\n", .{}) catch return BuiltinError.OutOfMemory;

    const svg_str = svg.toOwnedSlice() catch return BuiltinError.OutOfMemory;

    var result_list: std.ArrayList(*Expr) = .empty;
    const svg_sym = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    svg_sym.* = .{ .symbol = "svg" };
    result_list.append(allocator, svg_sym) catch return BuiltinError.OutOfMemory;

    const svg_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    svg_expr.* = .{ .owned_symbol = svg_str };
    result_list.append(allocator, svg_expr) catch return BuiltinError.OutOfMemory;

    const result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    result.* = .{ .list = result_list };
    return result;
}

pub fn builtin_plot_points(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (plot-points points) - Plot list of (x y) points as ASCII
    if (args.items.len < 1) return BuiltinError.InvalidArgument;

    const allocator = env.allocator;
    const points_list = args.items[0];
    if (points_list.* != .list) return BuiltinError.InvalidArgument;

    var xs: std.ArrayList(f64) = .empty;
    defer xs.deinit(allocator);
    var ys: std.ArrayList(f64) = .empty;
    defer ys.deinit(allocator);

    const items = points_list.list.items;
    const start_idx: usize = if (items.len > 0 and items[0].* == .symbol)
        (if (std.mem.eql(u8, items[0].symbol, "list") or std.mem.eql(u8, items[0].symbol, "vector")) 1 else 0)
    else
        0;

    for (items[start_idx..]) |item| {
        if (item.* == .list) {
            const pt = item.list.items;
            const pt_start: usize = if (pt.len > 0 and pt[0].* == .symbol)
                (if (std.mem.eql(u8, pt[0].symbol, "vector") or std.mem.eql(u8, pt[0].symbol, "list")) 1 else 0)
            else
                0;
            if (pt.len >= pt_start + 2 and pt[pt_start].* == .number and pt[pt_start + 1].* == .number) {
                xs.append(allocator, pt[pt_start].number) catch return BuiltinError.OutOfMemory;
                ys.append(allocator, pt[pt_start + 1].number) catch return BuiltinError.OutOfMemory;
            }
        }
    }

    if (xs.items.len == 0) return BuiltinError.InvalidArgument;

    var x_min: f64 = xs.items[0];
    var x_max: f64 = xs.items[0];
    var y_min: f64 = ys.items[0];
    var y_max: f64 = ys.items[0];

    for (xs.items) |x| {
        x_min = @min(x_min, x);
        x_max = @max(x_max, x);
    }
    for (ys.items) |y| {
        y_min = @min(y_min, y);
        y_max = @max(y_max, y);
    }

    if (x_min == x_max) {
        x_min -= 1;
        x_max += 1;
    }
    if (y_min == y_max) {
        y_min -= 1;
        y_max += 1;
    }

    const width: usize = 60;
    const height: usize = 20;

    // Create grid
    var grid: [20][60]u8 = undefined;
    for (&grid) |*row| {
        @memset(row, ' ');
    }

    // Place points
    for (xs.items, 0..) |x, idx| {
        const y = ys.items[idx];
        const col: usize = @intFromFloat(@max(0, @min(@as(f64, @floatFromInt(width - 1)), (x - x_min) / (x_max - x_min) * @as(f64, @floatFromInt(width - 1)))));
        const row: usize = @intFromFloat(@max(0, @min(@as(f64, @floatFromInt(height - 1)), (y_max - y) / (y_max - y_min) * @as(f64, @floatFromInt(height - 1)))));
        grid[row][col] = '*';
    }

    // Build output
    var plot: std.Io.Writer.Allocating = .init(allocator);
    errdefer plot.deinit();
    const writer = &plot.writer;

    for (0..height) |row| {
        const y_at_row = y_max - (@as(f64, @floatFromInt(row)) / @as(f64, @floatFromInt(height - 1))) * (y_max - y_min);
        writer.print("{d:8.2} |", .{y_at_row}) catch return BuiltinError.OutOfMemory;
        for (0..width) |col| {
            writer.print("{c}", .{grid[row][col]}) catch return BuiltinError.OutOfMemory;
        }
        writer.print("\n", .{}) catch return BuiltinError.OutOfMemory;
    }

    writer.print("         +", .{}) catch return BuiltinError.OutOfMemory;
    for (0..width) |_| {
        writer.print("-", .{}) catch return BuiltinError.OutOfMemory;
    }
    writer.print("\n", .{}) catch return BuiltinError.OutOfMemory;
    writer.print("         {d:.2}", .{x_min}) catch return BuiltinError.OutOfMemory;
    for (0..40) |_| {
        writer.print(" ", .{}) catch return BuiltinError.OutOfMemory;
    }
    writer.print("{d:.2}\n", .{x_max}) catch return BuiltinError.OutOfMemory;

    const plot_str = plot.toOwnedSlice() catch return BuiltinError.OutOfMemory;

    var result_list: std.ArrayList(*Expr) = .empty;
    const plot_sym = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    plot_sym.* = .{ .symbol = "plot" };
    result_list.append(allocator, plot_sym) catch return BuiltinError.OutOfMemory;

    const plot_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    plot_expr.* = .{ .owned_symbol = plot_str };
    result_list.append(allocator, plot_expr) catch return BuiltinError.OutOfMemory;

    const points_result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    points_result.* = .{ .list = result_list };
    return points_result;
}

// ============================================================================
// Step-by-Step Solution Functions
// ============================================================================

/// Best-effort plain rendering of an expression to an Io.Writer (used by
/// tracing); write errors are ignored.
pub fn writeExprPlain(expr: *const Expr, writer: *std.Io.Writer) void {
    stepWriteExpr(expr, writer) catch {};
}

/// Writes a big integer in decimal (heap-rendered, so any size works).
pub fn writeBig(b: Expr.Big, writer: anytype) !void {
    var render_buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&render_buf);
    const text = b.toConst().toStringAlloc(fba.allocator(), 10, .lower) catch {
        // Enormous values: fall back to an approximate float rendering
        const approx = b.toConst().toFloat(f64, .nearest_even)[0];
        try writer.print("{e}", .{approx});
        return;
    };
    try writer.print("{s}", .{text});
}

fn stepWriteExpr(expr: *const Expr, writer: anytype) !void {
    if (expr.* == .big) {
        try writeBig(expr.big, writer);
        return;
    }
    if (asRational(expr)) |r| {
        if (expr.* == .list) {
            try writer.print("{d}/{d}", .{ r.p, r.q });
            return;
        }
    }
    // Physical quantities render as value + units (e.g. 27.78 m/s)
    if (expr.* == .list) {
        if (asQty(expr)) |q| {
            if (expr.list.items[0].* == .symbol and std.mem.eql(u8, expr.list.items[0].symbol, "qty")) {
                try writer.print("{d}", .{q.value});
                var wrote = false;
                for (dim_names, q.dims) |name, d| {
                    if (d > 0) {
                        try writer.print("{s}{s}", .{ if (wrote) "*" else " ", name });
                        if (d != 1) try writer.print("^{d}", .{d});
                        wrote = true;
                    }
                }
                var first_div = true;
                for (dim_names, q.dims) |name, d| {
                    if (d < 0) {
                        if (!wrote and first_div) try writer.print(" 1", .{});
                        try writer.print("{s}{s}", .{ if (first_div) "/" else "*", name });
                        if (d != -1) try writer.print("^{d}", .{-d});
                        first_div = false;
                    }
                }
                return;
            }
        }
    }
    switch (expr.*) {
        .big => |b| try writeBig(b, writer),
        .dict => |d| {
            // Round-trippable form: (dict "k" v ...)
            try writer.print("(dict", .{});
            var dict_it = d.map.iterator();
            while (dict_it.next()) |entry| {
                try writer.print(" \"{s}\" ", .{entry.key_ptr.*});
                try stepWriteExpr(entry.value_ptr.*, writer);
            }
            try writer.print(")", .{});
        },
        .string => |s| try writer.print("\"{s}\"", .{s}),
        .number => |n| {
            if (n == @floor(n) and @abs(n) < 1e15) {
                try writer.print("{d:.0}", .{n});
            } else {
                try writer.print("{d}", .{n});
            }
        },
        .symbol => |s| try writer.print("{s}", .{s}),
        .owned_symbol => |s| try writer.print("{s}", .{s}),
        .lambda => |lam| {
            try writer.print("(lambda (", .{});
            for (lam.params.items, 0..) |param, i| {
                if (i > 0) try writer.print(" ", .{});
                try writer.print("{s}", .{param});
            }
            try writer.print(") ", .{});
            try stepWriteExpr(lam.body, writer);
            try writer.print(")", .{});
        },
        .list => |lst| {
            if (lst.items.len > 0) {
                try writer.print("(", .{});
                try stepWriteExpr(lst.items[0], writer);
                for (lst.items[1..]) |item| {
                    try writer.print(" ", .{});
                    try stepWriteExpr(item, writer);
                }
                try writer.print(")", .{});
            } else {
                try writer.print("()", .{});
            }
        },
    }
}

fn stepExprToString(expr: *const Expr, allocator: std.mem.Allocator) ![]u8 {
    var step_result: std.Io.Writer.Allocating = .init(allocator);
    errdefer step_result.deinit();
    try stepWriteExpr(expr, &step_result.writer);
    return step_result.toOwnedSlice();
}

pub fn builtin_diff_steps(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (diff-steps expr var) - Show step-by-step differentiation
    if (args.items.len < 2) return BuiltinError.InvalidArgument;

    const allocator = env.allocator;
    const expr = args.items[0];
    const var_expr = args.items[1];

    if (var_expr.* != .symbol) return BuiltinError.InvalidArgument;
    const var_name = var_expr.symbol;

    var steps: std.Io.Writer.Allocating = .init(allocator);
    errdefer steps.deinit();
    const writer = &steps.writer;

    // Step 1: Show original expression
    writer.print("Step 1: Find d/d{s} of ", .{var_name}) catch return BuiltinError.OutOfMemory;
    const orig_str = stepExprToString(expr, allocator) catch return BuiltinError.OutOfMemory;
    defer allocator.free(orig_str);
    writer.print("{s}\n\n", .{orig_str}) catch return BuiltinError.OutOfMemory;

    // Perform differentiation
    const diff_result = symbolic.diff(expr, var_name, allocator) catch return BuiltinError.OutOfMemory;
    defer {
        diff_result.deinit(allocator);
        allocator.destroy(diff_result);
    }

    // Step 2: Apply differentiation rules
    writer.print("Step 2: Apply differentiation rules:\n", .{}) catch return BuiltinError.OutOfMemory;

    if (expr.* == .list and expr.list.items.len > 0) {
        const op = expr.list.items[0];
        if (op.* == .symbol) {
            const op_name = op.symbol;
            if (std.mem.eql(u8, op_name, "+") or std.mem.eql(u8, op_name, "-")) {
                writer.print("  - Sum/Difference rule: d/dx(f + g) = df/dx + dg/dx\n", .{}) catch return BuiltinError.OutOfMemory;
            } else if (std.mem.eql(u8, op_name, "*")) {
                writer.print("  - Product rule: d/dx(fg) = f'g + fg'\n", .{}) catch return BuiltinError.OutOfMemory;
            } else if (std.mem.eql(u8, op_name, "/")) {
                writer.print("  - Quotient rule: d/dx(f/g) = (f'g - fg')/g^2\n", .{}) catch return BuiltinError.OutOfMemory;
            } else if (std.mem.eql(u8, op_name, "^") or std.mem.eql(u8, op_name, "pow")) {
                writer.print("  - Power rule: d/dx(x^n) = n*x^(n-1)\n", .{}) catch return BuiltinError.OutOfMemory;
            } else if (std.mem.eql(u8, op_name, "sin")) {
                writer.print("  - d/dx(sin(u)) = cos(u) * du/dx\n", .{}) catch return BuiltinError.OutOfMemory;
            } else if (std.mem.eql(u8, op_name, "cos")) {
                writer.print("  - d/dx(cos(u)) = -sin(u) * du/dx\n", .{}) catch return BuiltinError.OutOfMemory;
            } else if (std.mem.eql(u8, op_name, "tan")) {
                writer.print("  - d/dx(tan(u)) = sec^2(u) * du/dx\n", .{}) catch return BuiltinError.OutOfMemory;
            } else if (std.mem.eql(u8, op_name, "ln") or std.mem.eql(u8, op_name, "log")) {
                writer.print("  - d/dx(ln(u)) = (1/u) * du/dx\n", .{}) catch return BuiltinError.OutOfMemory;
            } else if (std.mem.eql(u8, op_name, "exp")) {
                writer.print("  - d/dx(e^u) = e^u * du/dx\n", .{}) catch return BuiltinError.OutOfMemory;
            }
        }
    } else if (expr.* == .symbol) {
        if (std.mem.eql(u8, expr.symbol, var_name)) {
            writer.print("  - d/dx(x) = 1\n", .{}) catch return BuiltinError.OutOfMemory;
        } else {
            writer.print("  - d/dx(constant) = 0\n", .{}) catch return BuiltinError.OutOfMemory;
        }
    } else if (expr.* == .number) {
        writer.print("  - d/dx(constant) = 0\n", .{}) catch return BuiltinError.OutOfMemory;
    }

    // Step 3: Show result before simplification
    const diff_str = stepExprToString(diff_result, allocator) catch return BuiltinError.OutOfMemory;
    defer allocator.free(diff_str);
    writer.print("\nStep 3: Raw derivative: {s}\n", .{diff_str}) catch return BuiltinError.OutOfMemory;

    // Step 4: Simplify
    const simplified = symbolic.simplify(diff_result, allocator) catch return BuiltinError.OutOfMemory;
    defer {
        simplified.deinit(allocator);
        allocator.destroy(simplified);
    }

    const simp_str = stepExprToString(simplified, allocator) catch return BuiltinError.OutOfMemory;
    defer allocator.free(simp_str);
    writer.print("\nStep 4: Simplified result: {s}\n", .{simp_str}) catch return BuiltinError.OutOfMemory;

    const steps_str = steps.toOwnedSlice() catch return BuiltinError.OutOfMemory;

    var step_result_list: std.ArrayList(*Expr) = .empty;
    const steps_sym = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    steps_sym.* = .{ .symbol = "steps" };
    step_result_list.append(allocator, steps_sym) catch return BuiltinError.OutOfMemory;

    const steps_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    steps_expr.* = .{ .owned_symbol = steps_str };
    step_result_list.append(allocator, steps_expr) catch return BuiltinError.OutOfMemory;

    const final_result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    final_result.* = .{ .list = step_result_list };
    return final_result;
}

pub fn builtin_integrate_steps(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (integrate-steps expr var) - Show step-by-step integration
    if (args.items.len < 2) return BuiltinError.InvalidArgument;

    const allocator = env.allocator;
    const expr = args.items[0];
    const var_expr = args.items[1];

    if (var_expr.* != .symbol) return BuiltinError.InvalidArgument;
    const var_name = var_expr.symbol;

    var steps: std.Io.Writer.Allocating = .init(allocator);
    errdefer steps.deinit();
    const writer = &steps.writer;

    // Step 1: Show original expression
    writer.print("Step 1: Find integral of ", .{}) catch return BuiltinError.OutOfMemory;
    const orig_str = stepExprToString(expr, allocator) catch return BuiltinError.OutOfMemory;
    defer allocator.free(orig_str);
    writer.print("{s} d{s}\n\n", .{ orig_str, var_name }) catch return BuiltinError.OutOfMemory;

    // Step 2: Identify integration technique
    writer.print("Step 2: Identify integration technique:\n", .{}) catch return BuiltinError.OutOfMemory;

    if (expr.* == .number or (expr.* == .symbol and !std.mem.eql(u8, expr.symbol, var_name))) {
        writer.print("  - Constant rule: integral(c) = c*x\n", .{}) catch return BuiltinError.OutOfMemory;
    } else if (expr.* == .symbol and std.mem.eql(u8, expr.symbol, var_name)) {
        writer.print("  - Power rule: integral(x) = x^2/2\n", .{}) catch return BuiltinError.OutOfMemory;
    } else if (expr.* == .list and expr.list.items.len > 0) {
        const op = expr.list.items[0];
        if (op.* == .symbol) {
            const op_name = op.symbol;
            if (std.mem.eql(u8, op_name, "+") or std.mem.eql(u8, op_name, "-")) {
                writer.print("  - Sum/Difference rule: integral(f + g) = integral(f) + integral(g)\n", .{}) catch return BuiltinError.OutOfMemory;
            } else if (std.mem.eql(u8, op_name, "*")) {
                writer.print("  - Check for constant multiple or substitution\n", .{}) catch return BuiltinError.OutOfMemory;
            } else if (std.mem.eql(u8, op_name, "^") or std.mem.eql(u8, op_name, "pow")) {
                writer.print("  - Power rule: integral(x^n) = x^(n+1)/(n+1) for n != -1\n", .{}) catch return BuiltinError.OutOfMemory;
            } else if (std.mem.eql(u8, op_name, "sin")) {
                writer.print("  - integral(sin(x)) = -cos(x)\n", .{}) catch return BuiltinError.OutOfMemory;
            } else if (std.mem.eql(u8, op_name, "cos")) {
                writer.print("  - integral(cos(x)) = sin(x)\n", .{}) catch return BuiltinError.OutOfMemory;
            } else if (std.mem.eql(u8, op_name, "exp")) {
                writer.print("  - integral(e^x) = e^x\n", .{}) catch return BuiltinError.OutOfMemory;
            }
        }
    }

    // Perform integration
    const int_result = symbolic.integrate(expr, var_name, allocator) catch return BuiltinError.OutOfMemory;
    defer {
        int_result.deinit(allocator);
        allocator.destroy(int_result);
    }

    // Step 3: Show result before simplification
    const int_str = stepExprToString(int_result, allocator) catch return BuiltinError.OutOfMemory;
    defer allocator.free(int_str);
    writer.print("\nStep 3: Raw antiderivative: {s}\n", .{int_str}) catch return BuiltinError.OutOfMemory;

    // Step 4: Simplify
    const simplified = symbolic.simplify(int_result, allocator) catch return BuiltinError.OutOfMemory;
    defer {
        simplified.deinit(allocator);
        allocator.destroy(simplified);
    }

    const simp_str = stepExprToString(simplified, allocator) catch return BuiltinError.OutOfMemory;
    defer allocator.free(simp_str);
    writer.print("\nStep 4: Simplified result: {s} + C\n", .{simp_str}) catch return BuiltinError.OutOfMemory;

    const steps_str = steps.toOwnedSlice() catch return BuiltinError.OutOfMemory;

    var step_result_list: std.ArrayList(*Expr) = .empty;
    const steps_sym = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    steps_sym.* = .{ .symbol = "steps" };
    step_result_list.append(allocator, steps_sym) catch return BuiltinError.OutOfMemory;

    const steps_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    steps_expr.* = .{ .owned_symbol = steps_str };
    step_result_list.append(allocator, steps_expr) catch return BuiltinError.OutOfMemory;

    const final_result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    final_result.* = .{ .list = step_result_list };
    return final_result;
}

pub fn builtin_simplify_steps(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (simplify-steps expr) - Show step-by-step simplification
    if (args.items.len < 1) return BuiltinError.InvalidArgument;

    const allocator = env.allocator;
    const expr = args.items[0];

    var steps: std.Io.Writer.Allocating = .init(allocator);
    errdefer steps.deinit();
    const writer = &steps.writer;

    // Step 1: Show original expression
    writer.print("Step 1: Original expression: ", .{}) catch return BuiltinError.OutOfMemory;
    const orig_str = stepExprToString(expr, allocator) catch return BuiltinError.OutOfMemory;
    defer allocator.free(orig_str);
    writer.print("{s}\n\n", .{orig_str}) catch return BuiltinError.OutOfMemory;

    // Step 2: List simplification rules that may apply
    writer.print("Step 2: Applicable simplification rules:\n", .{}) catch return BuiltinError.OutOfMemory;
    writer.print("  - Combine like terms\n", .{}) catch return BuiltinError.OutOfMemory;
    writer.print("  - Evaluate constant expressions\n", .{}) catch return BuiltinError.OutOfMemory;
    writer.print("  - Apply algebraic identities (x*0=0, x+0=x, x*1=x, etc.)\n", .{}) catch return BuiltinError.OutOfMemory;
    writer.print("  - Cancel common factors\n", .{}) catch return BuiltinError.OutOfMemory;

    // Perform simplification
    const simp_result = symbolic.simplify(expr, allocator) catch return BuiltinError.OutOfMemory;
    defer {
        simp_result.deinit(allocator);
        allocator.destroy(simp_result);
    }

    // Step 3: Show result
    const simp_str = stepExprToString(simp_result, allocator) catch return BuiltinError.OutOfMemory;
    defer allocator.free(simp_str);
    writer.print("\nStep 3: Simplified result: {s}\n", .{simp_str}) catch return BuiltinError.OutOfMemory;

    const steps_str = steps.toOwnedSlice() catch return BuiltinError.OutOfMemory;

    var step_result_list: std.ArrayList(*Expr) = .empty;
    const steps_sym = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    steps_sym.* = .{ .symbol = "steps" };
    step_result_list.append(allocator, steps_sym) catch return BuiltinError.OutOfMemory;

    const steps_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    steps_expr.* = .{ .owned_symbol = steps_str };
    step_result_list.append(allocator, steps_expr) catch return BuiltinError.OutOfMemory;

    const final_result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    final_result.* = .{ .list = step_result_list };
    return final_result;
}

pub fn builtin_solve_steps(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (solve-steps equation var) - Show step-by-step equation solving
    if (args.items.len < 2) return BuiltinError.InvalidArgument;

    const allocator = env.allocator;
    const eq_expr = args.items[0];
    const var_expr = args.items[1];

    if (var_expr.* != .symbol) return BuiltinError.InvalidArgument;
    const var_name = var_expr.symbol;

    var steps: std.Io.Writer.Allocating = .init(allocator);
    errdefer steps.deinit();
    const writer = &steps.writer;

    // Step 1: Show equation
    writer.print("Step 1: Solve for {s} in: ", .{var_name}) catch return BuiltinError.OutOfMemory;
    const orig_str = stepExprToString(eq_expr, allocator) catch return BuiltinError.OutOfMemory;
    defer allocator.free(orig_str);
    writer.print("{s} = 0\n\n", .{orig_str}) catch return BuiltinError.OutOfMemory;

    // Step 2: Identify equation type
    writer.print("Step 2: Identify equation type and method:\n", .{}) catch return BuiltinError.OutOfMemory;

    // Check if it's a polynomial
    if (eq_expr.* == .list and eq_expr.list.items.len > 0) {
        const op = eq_expr.list.items[0];
        if (op.* == .symbol) {
            const op_name = op.symbol;
            if (std.mem.eql(u8, op_name, "+") or std.mem.eql(u8, op_name, "-")) {
                writer.print("  - This appears to be a polynomial equation\n", .{}) catch return BuiltinError.OutOfMemory;
                writer.print("  - Method: Algebraic manipulation and factoring\n", .{}) catch return BuiltinError.OutOfMemory;
            } else if (std.mem.eql(u8, op_name, "*")) {
                writer.print("  - This is a product of terms\n", .{}) catch return BuiltinError.OutOfMemory;
                writer.print("  - Method: Set each factor to zero\n", .{}) catch return BuiltinError.OutOfMemory;
            } else if (std.mem.eql(u8, op_name, "^") or std.mem.eql(u8, op_name, "pow")) {
                writer.print("  - This involves powers\n", .{}) catch return BuiltinError.OutOfMemory;
                writer.print("  - Method: Take roots or use logarithms\n", .{}) catch return BuiltinError.OutOfMemory;
            }
        }
    }

    // Perform solve
    const solve_result = symbolic.solve(eq_expr, var_name, allocator) catch return BuiltinError.OutOfMemory;
    defer {
        solve_result.deinit(allocator);
        allocator.destroy(solve_result);
    }

    // Step 3: Show solution
    const sol_str = stepExprToString(solve_result, allocator) catch return BuiltinError.OutOfMemory;
    defer allocator.free(sol_str);
    writer.print("\nStep 3: Solution(s): {s} = {s}\n", .{ var_name, sol_str }) catch return BuiltinError.OutOfMemory;

    const steps_str = steps.toOwnedSlice() catch return BuiltinError.OutOfMemory;

    var step_result_list: std.ArrayList(*Expr) = .empty;
    const steps_sym = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    steps_sym.* = .{ .symbol = "steps" };
    step_result_list.append(allocator, steps_sym) catch return BuiltinError.OutOfMemory;

    const steps_expr = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    steps_expr.* = .{ .owned_symbol = steps_str };
    step_result_list.append(allocator, steps_expr) catch return BuiltinError.OutOfMemory;

    const final_result = allocator.create(Expr) catch return BuiltinError.OutOfMemory;
    final_result.* = .{ .list = step_result_list };
    return final_result;
}
