//! Multivariate polynomials over Q: reduced Gröbner bases (Buchberger's
//! algorithm) and multivariate division (normal forms).
//!
//!   (groebner (list f1 f2 ...) (list x y ...) [order])
//!   (polyreduce f (list g1 g2 ...) (list x y ...) [order])
//!
//! Polynomials are ordinary symbolic expressions built from + - * ^ and
//! exact numbers (integers and rationals). The variable list fixes the
//! variable ranking (x > y > ...); order is lex (default), grlex, or
//! grevlex. Coefficients are exact i128 rationals; overflow is reported
//! as an error rather than silently rounded.

const std = @import("std");
const Expr = @import("parser.zig").Expr;
const Env = @import("environment.zig").Env;
const builtins = @import("builtins.zig");
const BuiltinError = builtins.BuiltinError;

const max_vars = 8;
/// Safety cap on the number of polynomials Buchberger may accumulate.
const max_basis = 400;

const Order = enum { lex, grlex, grevlex };

const GError = error{ Overflow, OutOfMemory, TooLarge };

// ----------------------------------------------------------------------------
// Exact rationals (i128, always normalized: d > 0, gcd(|n|, d) = 1)
// ----------------------------------------------------------------------------

const Q = struct {
    n: i128,
    d: i128,

    const zero: Q = .{ .n = 0, .d = 1 };
    const one: Q = .{ .n = 1, .d = 1 };

    fn make(n_in: i128, d_in: i128) GError!Q {
        var n = n_in;
        var d = d_in;
        if (d < 0) {
            n = std.math.negate(n) catch return error.Overflow;
            d = std.math.negate(d) catch return error.Overflow;
        }
        if (n == 0) return zero;
        const g = gcd(n, d);
        return .{ .n = @divExact(n, g), .d = @divExact(d, g) };
    }

    fn gcd(a: i128, b: i128) i128 {
        var x: u128 = @abs(a);
        var y: u128 = @abs(b);
        while (y != 0) {
            const t = y;
            y = x % y;
            x = t;
        }
        return @intCast(x);
    }

    fn add(a: Q, b: Q) GError!Q {
        const g = gcd(a.d, b.d);
        const bd = @divExact(b.d, g);
        const ad = @divExact(a.d, g);
        const l = std.math.mul(i128, a.n, bd) catch return error.Overflow;
        const r = std.math.mul(i128, b.n, ad) catch return error.Overflow;
        const n = std.math.add(i128, l, r) catch return error.Overflow;
        const d = std.math.mul(i128, a.d, bd) catch return error.Overflow;
        return make(n, d);
    }

    fn neg(a: Q) GError!Q {
        return .{ .n = std.math.negate(a.n) catch return error.Overflow, .d = a.d };
    }

    fn sub(a: Q, b: Q) GError!Q {
        return add(a, try neg(b));
    }

    fn mul(a: Q, b: Q) GError!Q {
        // Cross-cancel first to keep intermediates small
        const g1 = gcd(a.n, b.d);
        const g2 = gcd(b.n, a.d);
        const an = if (g1 == 0) a.n else @divExact(a.n, g1);
        const bd = if (g1 == 0) b.d else @divExact(b.d, g1);
        const bn = if (g2 == 0) b.n else @divExact(b.n, g2);
        const ad = if (g2 == 0) a.d else @divExact(a.d, g2);
        const n = std.math.mul(i128, an, bn) catch return error.Overflow;
        const d = std.math.mul(i128, ad, bd) catch return error.Overflow;
        return make(n, d);
    }

    fn div(a: Q, b: Q) GError!Q {
        return mul(a, .{ .n = b.d, .d = b.n });
    }
};

// ----------------------------------------------------------------------------
// Monomials, terms, polynomials
// ----------------------------------------------------------------------------

const Mono = [max_vars]u32;

const Term = struct { m: Mono, c: Q };

/// A polynomial: terms sorted strictly descending in the monomial order,
/// with no zero coefficients. The zero polynomial has no terms.
const Poly = []Term;

const Ctx = struct {
    nvars: usize,
    order: Order,
    alloc: std.mem.Allocator,

    fn deg(self: Ctx, m: Mono) u64 {
        var s: u64 = 0;
        for (m[0..self.nvars]) |e| s += e;
        return s;
    }

    fn cmp(self: Ctx, a: Mono, b: Mono) std.math.Order {
        const n = self.nvars;
        switch (self.order) {
            .lex => {},
            .grlex => {
                const o = std.math.order(self.deg(a), self.deg(b));
                if (o != .eq) return o;
            },
            .grevlex => {
                const o = std.math.order(self.deg(a), self.deg(b));
                if (o != .eq) return o;
                // Smaller exponent in the last differing variable wins
                var i = n;
                while (i > 0) {
                    i -= 1;
                    if (a[i] != b[i]) return std.math.order(b[i], a[i]);
                }
                return .eq;
            },
        }
        for (0..n) |i| {
            if (a[i] != b[i]) return std.math.order(a[i], b[i]);
        }
        return .eq;
    }

    fn sortTerms(self: Ctx, terms: []Term) void {
        std.mem.sort(Term, terms, self, struct {
            fn gt(c: Ctx, a: Term, b: Term) bool {
                return c.cmp(a.m, b.m) == .gt;
            }
        }.gt);
    }

    /// Sorts and merges like terms, dropping zeros.
    fn normalize(self: Ctx, terms: []Term) GError!Poly {
        self.sortTerms(terms);
        var out: std.ArrayList(Term) = .empty;
        for (terms) |t| {
            if (out.items.len > 0 and self.cmp(out.items[out.items.len - 1].m, t.m) == .eq) {
                const last = &out.items[out.items.len - 1];
                last.c = try last.c.add(t.c);
            } else {
                try out.append(self.alloc, t);
            }
            if (out.items[out.items.len - 1].c.n == 0) _ = out.pop();
        }
        return out.toOwnedSlice(self.alloc);
    }

    fn constant(self: Ctx, c: Q) GError!Poly {
        if (c.n == 0) return &.{};
        const p = try self.alloc.alloc(Term, 1);
        p[0] = .{ .m = @splat(0), .c = c };
        return p;
    }

    fn add(self: Ctx, a: Poly, b: Poly) GError!Poly {
        var out: std.ArrayList(Term) = .empty;
        var i: usize = 0;
        var j: usize = 0;
        while (i < a.len or j < b.len) {
            if (j >= b.len or (i < a.len and self.cmp(a[i].m, b[j].m) == .gt)) {
                try out.append(self.alloc, a[i]);
                i += 1;
            } else if (i >= a.len or self.cmp(a[i].m, b[j].m) == .lt) {
                try out.append(self.alloc, b[j]);
                j += 1;
            } else {
                const c = try a[i].c.add(b[j].c);
                if (c.n != 0) try out.append(self.alloc, .{ .m = a[i].m, .c = c });
                i += 1;
                j += 1;
            }
        }
        return out.toOwnedSlice(self.alloc);
    }

    /// c * x^m * p
    fn scaleShift(self: Ctx, p: Poly, c: Q, m: Mono) GError!Poly {
        if (c.n == 0) return &.{};
        const out = try self.alloc.alloc(Term, p.len);
        for (p, 0..) |t, k| {
            var mm = t.m;
            for (0..self.nvars) |i| mm[i] += m[i];
            out[k] = .{ .m = mm, .c = try t.c.mul(c) };
        }
        return out; // multiplying by a monomial preserves the order
    }

    fn mul(self: Ctx, a: Poly, b: Poly) GError!Poly {
        var terms: std.ArrayList(Term) = .empty;
        for (a) |s| {
            for (b) |t| {
                var mm = s.m;
                for (0..self.nvars) |i| mm[i] += t.m[i];
                try terms.append(self.alloc, .{ .m = mm, .c = try s.c.mul(t.c) });
            }
        }
        return self.normalize(terms.items);
    }

    fn monic(self: Ctx, p: Poly) GError!Poly {
        if (p.len == 0) return p;
        const lc = p[0].c;
        return self.scaleShift(p, try Q.one.div(lc), @splat(0));
    }

    fn divides(self: Ctx, a: Mono, b: Mono) bool {
        for (0..self.nvars) |i| if (a[i] > b[i]) return false;
        return true;
    }

    fn lcm(self: Ctx, a: Mono, b: Mono) Mono {
        var m: Mono = @splat(0);
        for (0..self.nvars) |i| m[i] = @max(a[i], b[i]);
        return m;
    }

    fn quo(self: Ctx, a: Mono, b: Mono) Mono {
        var m: Mono = @splat(0);
        for (0..self.nvars) |i| m[i] = a[i] - b[i];
        return m;
    }

    /// Full normal form of f modulo the list gs (multivariate division:
    /// every term, not just the leading one, is reduced).
    fn reduce(self: Ctx, f: Poly, gs: []const Poly) GError!Poly {
        var p = f;
        var rem: std.ArrayList(Term) = .empty;
        while (p.len > 0) {
            const lt = p[0];
            var divided = false;
            for (gs) |g| {
                if (g.len == 0) continue;
                if (self.divides(g[0].m, lt.m)) {
                    const c = try (try lt.c.div(g[0].c)).neg();
                    const sub = try self.scaleShift(g, c, self.quo(lt.m, g[0].m));
                    p = try self.add(p, sub);
                    divided = true;
                    break;
                }
            }
            if (!divided) {
                try rem.append(self.alloc, lt);
                p = p[1..];
            }
        }
        return rem.toOwnedSlice(self.alloc);
    }

    fn spoly(self: Ctx, f: Poly, g: Poly) GError!Poly {
        const l = self.lcm(f[0].m, g[0].m);
        const a = try self.scaleShift(f, try Q.one.div(f[0].c), self.quo(l, f[0].m));
        const b = try self.scaleShift(g, try (try Q.one.div(g[0].c)).neg(), self.quo(l, g[0].m));
        return self.add(a, b);
    }

    fn coprime(self: Ctx, a: Mono, b: Mono) bool {
        for (0..self.nvars) |i| if (a[i] != 0 and b[i] != 0) return false;
        return true;
    }

    /// Reduced Gröbner basis of the ideal generated by fs.
    fn groebner(self: Ctx, fs: []const Poly) GError![]Poly {
        var basis: std.ArrayList(Poly) = .empty;
        for (fs) |f| if (f.len > 0) try basis.append(self.alloc, try self.monic(f));

        const Pair = struct { i: usize, j: usize };
        var pairs: std.ArrayList(Pair) = .empty;
        for (0..basis.items.len) |j| {
            for (0..j) |i| try pairs.append(self.alloc, .{ .i = i, .j = j });
        }

        while (pairs.items.len > 0) {
            // Normal selection strategy: smallest lcm of leading monomials
            var best: usize = 0;
            for (pairs.items, 0..) |pr, k| {
                const lb = pairs.items[best];
                const l1 = self.lcm(basis.items[pr.i][0].m, basis.items[pr.j][0].m);
                const l2 = self.lcm(basis.items[lb.i][0].m, basis.items[lb.j][0].m);
                if (self.cmp(l1, l2) == .lt) best = k;
            }
            const pr = pairs.swapRemove(best);
            const f = basis.items[pr.i];
            const g = basis.items[pr.j];
            // Buchberger's first criterion: coprime leading monomials reduce to 0
            if (self.coprime(f[0].m, g[0].m)) continue;

            const h = try self.reduce(try self.spoly(f, g), basis.items);
            if (h.len == 0) continue;
            if (basis.items.len >= max_basis) return error.TooLarge;
            try basis.append(self.alloc, try self.monic(h));
            const n = basis.items.len - 1;
            for (0..n) |i| try pairs.append(self.alloc, .{ .i = i, .j = n });
        }

        // Minimize: drop elements whose leading monomial is divisible by
        // another's (keeping one copy of duplicates)
        var minimal: std.ArrayList(Poly) = .empty;
        for (basis.items, 0..) |g, i| {
            var redundant = false;
            for (basis.items, 0..) |o, j| {
                if (i == j) continue;
                if (self.divides(o[0].m, g[0].m)) {
                    const same = self.cmp(o[0].m, g[0].m) == .eq;
                    if (!same or j < i) {
                        redundant = true;
                        break;
                    }
                }
            }
            if (!redundant) try minimal.append(self.alloc, g);
        }

        // Interreduce: each element reduced by the others
        const items = minimal.items;
        for (0..items.len) |i| {
            var others: std.ArrayList(Poly) = .empty;
            for (items, 0..) |o, j| if (j != i) try others.append(self.alloc, o);
            const r = try self.reduce(items[i], others.items);
            items[i] = try self.monic(r);
        }

        // Present in descending order of leading monomial
        std.mem.sort(Poly, items, self, struct {
            fn gt(c: Ctx, a: Poly, b: Poly) bool {
                return c.cmp(a[0].m, b[0].m) == .gt;
            }
        }.gt);
        return items;
    }
};

// ----------------------------------------------------------------------------
// Expr <-> Poly
// ----------------------------------------------------------------------------

var msg_buf: [160]u8 = undefined;

fn fail(comptime fmt: []const u8, args: anytype) BuiltinError {
    const msg = std.fmt.bufPrint(&msg_buf, fmt, args) catch "invalid polynomial";
    builtins.setErrorMessage(msg);
    return BuiltinError.EvaluationError;
}

fn gerr(fname: []const u8, err: GError) BuiltinError {
    return switch (err) {
        error.OutOfMemory => BuiltinError.OutOfMemory,
        error.Overflow => fail("{s}: coefficient overflow (exceeds 128-bit rationals)", .{fname}),
        error.TooLarge => fail("{s}: basis grew past {d} polynomials", .{ fname, max_basis }),
    };
}

fn headIs(e: *const Expr, name: []const u8) bool {
    return e.* == .list and e.list.items.len > 0 and e.list.items[0].* == .symbol and
        std.mem.eql(u8, e.list.items[0].symbol, name);
}

fn symName(e: *const Expr) ?[]const u8 {
    return switch (e.*) {
        .symbol => |s| s,
        .owned_symbol => |s| s,
        else => null,
    };
}

/// Elements of a (list ...) or (vector ...) value.
fn seqItems(e: *const Expr) ?[]*Expr {
    if (headIs(e, "list") or headIs(e, "vector")) return e.list.items[1..];
    return null;
}

fn toPoly(e: *const Expr, ctx: Ctx, vars: []const []const u8, fname: []const u8) BuiltinError!Poly {
    return toPolyInner(e, ctx, vars, fname) catch |err| switch (err) {
        error.Overflow => gerr(fname, error.Overflow),
        error.TooLarge => gerr(fname, error.TooLarge),
        error.OutOfMemory => BuiltinError.OutOfMemory,
        error.InvalidArgument => BuiltinError.InvalidArgument,
        error.EvaluationError => BuiltinError.EvaluationError,
        error.Undefined => BuiltinError.Undefined,
    };
}

fn toPolyInner(e: *const Expr, ctx: Ctx, vars: []const []const u8, fname: []const u8) (GError || BuiltinError)!Poly {
    if (builtins.asRational(e)) |r| return ctx.constant(try Q.make(r.p, r.q));
    switch (e.*) {
        .number => return fail("{s}: coefficients must be exact (got {d}); use rationals like 1/2", .{ fname, e.number }),
        .big => return fail("{s}: coefficient too large", .{fname}),
        .symbol, .owned_symbol => {
            const s = symName(e).?;
            for (vars, 0..) |v, i| {
                if (std.mem.eql(u8, v, s)) {
                    const p = try ctx.alloc.alloc(Term, 1);
                    p[0] = .{ .m = @splat(0), .c = Q.one };
                    p[0].m[i] = 1;
                    return p;
                }
            }
            return fail("{s}: symbol '{s}' is not in the variable list", .{ fname, s });
        },
        .list => |lst| {
            const op = if (lst.items.len > 0) symName(lst.items[0]) else null;
            if (op == null) return fail("{s}: not a polynomial", .{fname});
            const args = lst.items[1..];
            if (std.mem.eql(u8, op.?, "+")) {
                var acc: Poly = &.{};
                for (args) |a| acc = try ctx.add(acc, try toPolyInner(a, ctx, vars, fname));
                return acc;
            }
            if (std.mem.eql(u8, op.?, "-") and args.len >= 1) {
                var acc = try toPolyInner(args[0], ctx, vars, fname);
                if (args.len == 1) return ctx.scaleShift(acc, try Q.one.neg(), @splat(0));
                for (args[1..]) |a| {
                    const p = try toPolyInner(a, ctx, vars, fname);
                    acc = try ctx.add(acc, try ctx.scaleShift(p, try Q.one.neg(), @splat(0)));
                }
                return acc;
            }
            if (std.mem.eql(u8, op.?, "*")) {
                var acc = try ctx.constant(Q.one);
                for (args) |a| acc = try ctx.mul(acc, try toPolyInner(a, ctx, vars, fname));
                return acc;
            }
            if ((std.mem.eql(u8, op.?, "^") or std.mem.eql(u8, op.?, "pow")) and args.len == 2) {
                const r = builtins.asRational(args[1]);
                if (r == null or r.?.q != 1 or r.?.p < 0 or r.?.p > 1000)
                    return fail("{s}: exponents must be non-negative integers", .{fname});
                const base = try toPolyInner(args[0], ctx, vars, fname);
                var acc = try ctx.constant(Q.one);
                var k: i64 = 0;
                while (k < r.?.p) : (k += 1) acc = try ctx.mul(acc, base);
                return acc;
            }
            if (std.mem.eql(u8, op.?, "/") and args.len == 2) {
                const r = builtins.asRational(args[1]);
                if (r == null or r.?.p == 0)
                    return fail("{s}: can only divide by a nonzero exact constant", .{fname});
                const num = try toPolyInner(args[0], ctx, vars, fname);
                return ctx.scaleShift(num, try Q.make(r.?.q, r.?.p), @splat(0));
            }
            return fail("{s}: '{s}' is not a polynomial operation", .{ fname, op.? });
        },
        else => return fail("{s}: not a polynomial", .{fname}),
    }
}

fn newExpr(alloc: std.mem.Allocator, v: Expr) BuiltinError!*Expr {
    const e = alloc.create(Expr) catch return BuiltinError.OutOfMemory;
    e.* = v;
    return e;
}

fn freeExpr(alloc: std.mem.Allocator, e: *Expr) void {
    e.deinit(alloc);
    alloc.destroy(e);
}

fn newList(alloc: std.mem.Allocator, items: []const *Expr) BuiltinError!*Expr {
    var lst: std.ArrayList(*Expr) = .empty;
    lst.appendSlice(alloc, items) catch {
        for (items) |it| freeExpr(alloc, it);
        return BuiltinError.OutOfMemory;
    };
    return newExpr(alloc, .{ .list = lst }) catch {
        for (items) |it| freeExpr(alloc, it);
        lst.deinit(alloc);
        return BuiltinError.OutOfMemory;
    };
}

fn coefExpr(alloc: std.mem.Allocator, c: Q, fname: []const u8) BuiltinError!*Expr {
    const lim: i128 = 9_000_000_000_000_000;
    if (@abs(c.n) > lim or c.d > lim) return fail("{s}: result coefficient too large to display", .{fname});
    return builtins.makeRationalOrInt(alloc, @intCast(c.n), @intCast(c.d));
}

fn termExpr(alloc: std.mem.Allocator, t: Term, vars: []const []const u8, fname: []const u8) BuiltinError!*Expr {
    var factors: std.ArrayList(*Expr) = .empty;
    defer factors.deinit(alloc);
    errdefer for (factors.items) |f| freeExpr(alloc, f);

    const is_const = for (t.m[0..vars.len]) |e| {
        if (e != 0) break false;
    } else true;

    if (is_const or !(t.c.n == 1 and t.c.d == 1)) {
        factors.append(alloc, try coefExpr(alloc, t.c, fname)) catch return BuiltinError.OutOfMemory;
    }
    for (vars, 0..) |v, i| {
        const e = t.m[i];
        if (e == 0) continue;
        const name = alloc.dupe(u8, v) catch return BuiltinError.OutOfMemory;
        const sym = newExpr(alloc, .{ .owned_symbol = name }) catch {
            alloc.free(name);
            return BuiltinError.OutOfMemory;
        };
        if (e == 1) {
            factors.append(alloc, sym) catch {
                freeExpr(alloc, sym);
                return BuiltinError.OutOfMemory;
            };
        } else {
            const op = newExpr(alloc, .{ .symbol = "^" }) catch {
                freeExpr(alloc, sym);
                return BuiltinError.OutOfMemory;
            };
            const ex = newExpr(alloc, .{ .number = @floatFromInt(e) }) catch {
                freeExpr(alloc, sym);
                freeExpr(alloc, op);
                return BuiltinError.OutOfMemory;
            };
            const pw = try newList(alloc, &.{ op, sym, ex });
            factors.append(alloc, pw) catch {
                freeExpr(alloc, pw);
                return BuiltinError.OutOfMemory;
            };
        }
    }
    if (factors.items.len == 1) {
        const only = factors.items[0];
        factors.clearRetainingCapacity();
        return only;
    }
    const star = try newExpr(alloc, .{ .symbol = "*" });
    factors.insert(alloc, 0, star) catch {
        freeExpr(alloc, star);
        return BuiltinError.OutOfMemory;
    };
    const r = try newList(alloc, factors.items);
    factors.clearRetainingCapacity();
    return r;
}

fn polyExpr(alloc: std.mem.Allocator, p: Poly, vars: []const []const u8, fname: []const u8) BuiltinError!*Expr {
    if (p.len == 0) return newExpr(alloc, .{ .number = 0 });
    if (p.len == 1) return termExpr(alloc, p[0], vars, fname);
    var items: std.ArrayList(*Expr) = .empty;
    defer items.deinit(alloc);
    errdefer for (items.items) |it| freeExpr(alloc, it);
    items.append(alloc, try newExpr(alloc, .{ .symbol = "+" })) catch return BuiltinError.OutOfMemory;
    for (p) |t| {
        const te = try termExpr(alloc, t, vars, fname);
        items.append(alloc, te) catch {
            freeExpr(alloc, te);
            return BuiltinError.OutOfMemory;
        };
    }
    const r = try newList(alloc, items.items);
    items.clearRetainingCapacity();
    return r;
}

// ----------------------------------------------------------------------------
// Argument parsing shared by both builtins
// ----------------------------------------------------------------------------

fn parseVars(e: *const Expr, buf: *[max_vars][]const u8, fname: []const u8) BuiltinError![]const []const u8 {
    if (symName(e)) |s| {
        buf[0] = s;
        return buf[0..1];
    }
    const items = seqItems(e) orelse return fail("{s}: variables must be a list like (list x y)", .{fname});
    if (items.len == 0) return fail("{s}: need at least one variable", .{fname});
    if (items.len > max_vars) return fail("{s}: at most {d} variables", .{ fname, max_vars });
    for (items, 0..) |it, i| {
        buf[i] = symName(it) orelse return fail("{s}: variables must be symbols", .{fname});
        for (buf[0..i]) |prev| {
            if (std.mem.eql(u8, prev, buf[i])) return fail("{s}: duplicate variable '{s}'", .{ fname, prev });
        }
    }
    return buf[0..items.len];
}

fn parseOrder(e: ?*const Expr, fname: []const u8) BuiltinError!Order {
    const arg = e orelse return .lex;
    const s = symName(arg) orelse {
        // 'lex evaluates to (quote lex) in some contexts
        if (headIs(arg, "quote") and arg.list.items.len == 2) return parseOrder(arg.list.items[1], fname);
        return fail("{s}: order must be lex, grlex, or grevlex", .{fname});
    };
    if (std.mem.eql(u8, s, "lex")) return .lex;
    if (std.mem.eql(u8, s, "grlex")) return .grlex;
    if (std.mem.eql(u8, s, "grevlex")) return .grevlex;
    return fail("{s}: unknown order '{s}' (use lex, grlex, or grevlex)", .{ fname, s });
}

pub fn builtin_groebner(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (groebner (list f1 f2 ...) (list x y ...) [order]) - reduced Gröbner basis
    const fname = "groebner";
    if (args.items.len < 2 or args.items.len > 3)
        return fail("groebner: expected (groebner (list f ...) (list x ...) [order])", .{});
    const polys = seqItems(args.items[0]) orelse
        return fail("groebner: polynomials must be a list like (list f1 f2)", .{});
    var vbuf: [max_vars][]const u8 = undefined;
    const vars = try parseVars(args.items[1], &vbuf, fname);
    const order = try parseOrder(if (args.items.len == 3) args.items[2] else null, fname);

    var arena = std.heap.ArenaAllocator.init(env.allocator);
    defer arena.deinit();
    const ctx: Ctx = .{ .nvars = vars.len, .order = order, .alloc = arena.allocator() };

    var fs: std.ArrayList(Poly) = .empty;
    for (polys) |pe| fs.append(ctx.alloc, try toPoly(pe, ctx, vars, fname)) catch return BuiltinError.OutOfMemory;

    const basis = ctx.groebner(fs.items) catch |err| return gerr(fname, err);

    var out: std.ArrayList(*Expr) = .empty;
    defer out.deinit(env.allocator);
    errdefer for (out.items) |it| freeExpr(env.allocator, it);
    out.append(env.allocator, try newExpr(env.allocator, .{ .symbol = "list" })) catch return BuiltinError.OutOfMemory;
    for (basis) |g| {
        const ge = try polyExpr(env.allocator, g, vars, fname);
        out.append(env.allocator, ge) catch {
            freeExpr(env.allocator, ge);
            return BuiltinError.OutOfMemory;
        };
    }
    const r = try newList(env.allocator, out.items);
    out.clearRetainingCapacity();
    return r;
}

pub fn builtin_polyreduce(args: std.ArrayList(*Expr), env: *Env) BuiltinError!*Expr {
    // (polyreduce f (list g1 g2 ...) (list x y ...) [order]) - remainder of
    // multivariate division of f by the g's (its normal form)
    const fname = "polyreduce";
    if (args.items.len < 3 or args.items.len > 4)
        return fail("polyreduce: expected (polyreduce f (list g ...) (list x ...) [order])", .{});
    const divisors = seqItems(args.items[1]) orelse
        return fail("polyreduce: divisors must be a list like (list g1 g2)", .{});
    var vbuf: [max_vars][]const u8 = undefined;
    const vars = try parseVars(args.items[2], &vbuf, fname);
    const order = try parseOrder(if (args.items.len == 4) args.items[3] else null, fname);

    var arena = std.heap.ArenaAllocator.init(env.allocator);
    defer arena.deinit();
    const ctx: Ctx = .{ .nvars = vars.len, .order = order, .alloc = arena.allocator() };

    const f = try toPoly(args.items[0], ctx, vars, fname);
    var gs: std.ArrayList(Poly) = .empty;
    for (divisors) |ge| gs.append(ctx.alloc, try toPoly(ge, ctx, vars, fname)) catch return BuiltinError.OutOfMemory;

    const r = ctx.reduce(f, gs.items) catch |err| return gerr(fname, err);
    return polyExpr(env.allocator, r, vars, fname);
}
