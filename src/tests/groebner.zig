const std = @import("std");
const testing = std.testing;
const h = @import("helpers.zig");
const builtins = h.builtins;

/// Evaluates `input` and checks its raw printed form.
fn expectEval(input: []const u8, expected: []const u8) !void {
    const allocator = testing.allocator;
    var env = try h.setupEnv(allocator);
    defer env.deinit();

    const expr = try h.parseExpr(allocator, input);
    defer {
        expr.deinit(allocator);
        allocator.destroy(expr);
    }
    const result = try h.eval(expr, &env);
    defer {
        result.deinit(allocator);
        allocator.destroy(result);
    }
    const s = try h.exprToString(allocator, result);
    defer allocator.free(s);
    try testing.expectEqualStrings(expected, s);
}

/// Evaluates `input`, expects an error, and checks the error message.
fn expectError(input: []const u8, message: []const u8) !void {
    const allocator = testing.allocator;
    var env = try h.setupEnv(allocator);
    defer env.deinit();

    const expr = try h.parseExpr(allocator, input);
    defer {
        expr.deinit(allocator);
        allocator.destroy(expr);
    }
    if (h.eval(expr, &env)) |result| {
        result.deinit(allocator);
        allocator.destroy(result);
        return error.TestExpectedError;
    } else |_| {}
    try testing.expect(std.mem.indexOf(u8, builtins.peekErrorMessage(), message) != null);
}

// ============================================================================
// groebner
// ============================================================================

test "groebner: circle meets line (lex eliminates x)" {
    try expectEval(
        "(groebner (list (+ (^ x 2) (^ y 2) -1) (- x y)) (list x y))",
        "(list (+ x (* -1 y)) (+ (^ y 2) (rational -1 2)))",
    );
}

test "groebner: xy = 1, y^2 = x" {
    try expectEval(
        "(groebner (list (- (* x y) 1) (- (^ y 2) x)) (list x y))",
        "(list (+ x (* -1 (^ y 2))) (+ (^ y 3) -1))",
    );
}

test "groebner: implicitization of the twisted cubic" {
    // Eliminating t from (t, t^2, t^3) yields the defining equations
    try expectEval(
        "(groebner (list (- t x) (- (^ t 2) y) (- (^ t 3) z)) (list t x y z))",
        "(list (+ t (* -1 x)) (+ (^ x 2) (* -1 y)) (+ (* x y) (* -1 z)) (+ (* x z) (* -1 (^ y 2))) (+ (^ y 3) (* -1 (^ z 2))))",
    );
}

test "groebner: grlex and grevlex orders" {
    // Cox, Little, O'Shea: <x^3 - 2xy, x^2 y - 2y^2 + x>
    try expectEval(
        "(groebner (list (- (^ x 3) (* 2 x y)) (+ (* (^ x 2) y) (* -2 (^ y 2)) x)) (list x y) grlex)",
        "(list (^ x 2) (* x y) (+ (^ y 2) (* (rational -1 2) x)))",
    );
    try expectEval(
        "(groebner (list (- (^ x 3) (* 2 x y)) (+ (* (^ x 2) y) (* -2 (^ y 2)) x)) (list x y) 'grevlex)",
        "(list (^ x 2) (* x y) (+ (^ y 2) (* (rational -1 2) x)))",
    );
    try expectEval(
        "(groebner (list (+ (^ x 2) y) (+ x (* x y))) (list x y) grevlex)",
        "(list (+ (^ x 2) y) (+ (* x y) x) (+ (^ y 2) y))",
    );
}

test "groebner: inconsistent system gives (list 1)" {
    try expectEval("(groebner (list (- (* x y) 1) x) (list x y))", "(list 1)");
}

test "groebner: rational coefficients and division by constants" {
    try expectEval("(groebner (list (- (* 2 x) 1/3)) (list x))", "(list (+ x (rational -1 6)))");
    try expectEval("(groebner (list (/ (- (^ x 2) 4) 3) (- x 2)) x)", "(list (+ x -2))");
}

test "groebner: univariate case is the monic gcd" {
    // gcd(x^2 - 1, x^2 + 2x + 1) = x + 1
    try expectEval("(groebner (list (- (^ x 2) 1) (+ (^ x 2) (* 2 x) 1)) (list x))", "(list (+ x 1))");
}

test "groebner: zero ideal and redundant generators" {
    try expectEval("(groebner (list 0) (list x y))", "(list)");
    try expectEval("(groebner (list (- x y) (* 2 (- x y)) (- (^ x 2) (* x y))) (list x y))", "(list (+ x (* -1 y)))");
}

test "groebner: four-variable lex basis (Lagrange multipliers)" {
    // Critical points of x^3 + 2xyz - z^2 on the unit sphere; matches sympy
    try expectEval(
        "(groebner (list (+ (* 3 (^ x 2)) (* 2 y z) (* -2 x w)) (+ (* 2 x z) (* -2 y w)) (+ (* 2 x y) (* -2 z) (* -2 z w)) (+ (^ x 2) (^ y 2) (^ z 2) -1)) (list x y z w))",
        "(list (+ x (* y z) (* (rational -352 221) (^ w 5)) (* (rational -10604 3315) (^ w 4)) (* (rational 1596 1105) (^ w 3)) (* (rational 7953 1105) (^ w 2)) (* (rational 13747 3315) w)) " ++
            "(+ (^ y 2) (* (rational -4448 3315) (^ w 5)) (* (rational -22556 9945) (^ w 4)) (* (rational 25232 9945) (^ w 3)) (* (rational 55171 9945) (^ w 2)) (* (rational 1198 1105) w) -1) " ++
            "(+ (* y z w) (* y z) (* (rational -432 1105) (^ w 5)) (* (rational -1398 1105) (^ w 4)) (* (rational 6 1105) (^ w 3)) (* (rational 6291 2210) (^ w 2)) (* (rational 4347 2210) w)) " ++
            "(+ (* y (^ w 2)) (* y w) (* (rational -1 5) z (^ w 2)) (* (rational 1 5) z w) (* (rational 2 5) z)) " ++
            "(+ (^ z 2) (* (rational 192 221) (^ w 5)) (* (rational 1928 1105) (^ w 4)) (* (rational -2076 1105) (^ w 3)) (* (rational -4338 1105) (^ w 2)) (* (rational -189 1105) w)) " ++
            "(+ (* z (^ w 3)) (* (rational 53 24) z (^ w 2)) (* (rational 25 24) z w) (* (rational -1 6) z)) " ++
            "(+ (^ w 6) (* (rational 53 24) (^ w 5)) (* (rational -29 24) (^ w 4)) (* (rational -493 96) (^ w 3)) (* (rational -75 32) (^ w 2)) (* (rational 3 8) w)))",
    );
}

test "groebner: errors" {
    try expectError("(groebner (list (+ x 0.5)) (list x))", "coefficients must be exact");
    try expectError("(groebner (list (+ x a)) (list x))", "symbol 'a' is not in the variable list");
    try expectError("(groebner (list (sin x)) (list x))", "'sin' is not a polynomial operation");
    try expectError("(groebner (list (^ x -1)) (list x))", "non-negative integers");
    try expectError("(groebner (list x) (list x) banana)", "unknown order 'banana'");
    try expectError("(groebner (list x) (list x x))", "duplicate variable");
}

// ============================================================================
// polyreduce
// ============================================================================

test "polyreduce: multivariate division remainder" {
    // Cox, Little, O'Shea Ch. 2 §3: x^2 y + x y^2 + y^2 by (xy - 1, y^2 - 1)
    try expectEval(
        "(polyreduce (+ (* (^ x 2) y) (* x (^ y 2)) (^ y 2)) (list (- (* x y) 1) (- (^ y 2) 1)) (list x y))",
        "(+ x y 1)",
    );
    // Divisor order matters when the list is not a Gröbner basis
    try expectEval(
        "(polyreduce (+ (* (^ x 2) y) (* x (^ y 2)) (^ y 2)) (list (- (^ y 2) 1) (- (* x y) 1)) (list x y))",
        "(+ (* 2 x) 1)",
    );
}

test "polyreduce: ideal membership via a Groebner basis" {
    // x^3 - y^3 = (x - y)(x^2 + xy + y^2) lies in <x - y>
    try expectEval("(polyreduce (- (^ x 3) (^ y 3)) (groebner (list (- x y)) (list x y)) (list x y))", "0");
    // y^2 - 1/2 vanishes on circle ∩ line, x^2 + 1 does not
    try expectEval(
        "(polyreduce (- (* 2 (^ x 2)) 1) (groebner (list (+ (^ x 2) (^ y 2) -1) (- x y)) (list x y)) (list x y))",
        "0",
    );
    try expectEval(
        "(polyreduce (+ (^ x 2) 1) (groebner (list (+ (^ x 2) (^ y 2) -1) (- x y)) (list x y)) (list x y))",
        "(rational 3 2)",
    );
}

test "polyreduce: errors" {
    try expectError("(polyreduce x x (list x))", "divisors must be a list");
}
