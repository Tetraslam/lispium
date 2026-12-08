//! Raw-mode line editor for the REPL (POSIX terminals).
//!
//! Features: UTF-8-aware cursor movement (left/right/home/end/word),
//! backspace/delete, kill-line (Ctrl+K/U), delete-word (Ctrl+W),
//! Tab completion, Ctrl+R reverse history search, history navigation
//! (up/down), Ctrl+C cancels the line, Ctrl+D on an empty line is EOF.
//! Falls back to plain line reading on Windows and non-TTY stdin.

const std = @import("std");
const builtin = @import("builtin");

pub const supported = builtin.os.tag != .windows and builtin.os.tag != .freestanding;

pub const Result = union(enum) {
    /// A completed input line (owned by the caller's allocator)
    line: []u8,
    /// Ctrl+D on an empty line
    eof,
    /// Ctrl+C: cancel current input
    cancelled,
};

pub const Completer = struct {
    ctx: ?*anyopaque = null,
    completeFn: *const fn (ctx: ?*anyopaque, prefix: []const u8, out: *std.ArrayList([]const u8), allocator: std.mem.Allocator) void,
};

fn isUtf8Continuation(b: u8) bool {
    return (b & 0xC0) == 0x80;
}

fn prevCharIndex(slice: []const u8, pos: usize) usize {
    if (pos == 0) return 0;
    var p = pos - 1;
    while (p > 0 and isUtf8Continuation(slice[p])) p -= 1;
    return p;
}

fn nextCharIndex(slice: []const u8, pos: usize) usize {
    if (pos >= slice.len) return slice.len;
    var p = pos + 1;
    while (p < slice.len and isUtf8Continuation(slice[p])) p += 1;
    return p;
}

fn utf8CodepointCount(slice: []const u8) usize {
    var count: usize = 0;
    for (slice) |b| {
        if (!isUtf8Continuation(b)) count += 1;
    }
    return count;
}

fn isWordDelim(c: u8) bool {
    return c == ' ' or c == '\t' or c == '(' or c == ')' or c == '"' or c == '\'' or c == ';';
}

fn prevWordIndex(slice: []const u8, pos: usize) usize {
    var p = pos;
    while (p > 0 and isWordDelim(slice[p - 1])) p -= 1;
    while (p > 0 and !isWordDelim(slice[p - 1])) p -= 1;
    return p;
}

fn nextWordIndex(slice: []const u8, pos: usize) usize {
    var p = pos;
    while (p < slice.len and isWordDelim(slice[p])) p += 1;
    while (p < slice.len and !isWordDelim(slice[p])) p += 1;
    return p;
}

/// Reads one line with editing. `history` is ordered oldest-first.
pub fn readLine(
    allocator: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    prompt: []const u8,
    history: []const []const u8,
) !Result {
    return readLineWithCompleter(allocator, io, out, prompt, history, null);
}

/// Reads one line with editing and optional Tab completion.
pub fn readLineWithCompleter(
    allocator: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    prompt: []const u8,
    history: []const []const u8,
    completer: ?Completer,
) !Result {
    if (comptime !supported) return error.Unsupported;

    const stdin_file: std.Io.File = .stdin();
    const fd = stdin_file.handle;

    // Enter raw mode (restore on exit)
    const original = try std.posix.tcgetattr(fd);
    var raw = original;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.cc[@intFromEnum(std.posix.V.MIN)] = 1;
    raw.cc[@intFromEnum(std.posix.V.TIME)] = 0;
    try std.posix.tcsetattr(fd, .FLUSH, raw);
    defer std.posix.tcsetattr(fd, .FLUSH, original) catch {};

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var cursor: usize = 0;
    var hist_idx: usize = history.len; // one past the end = editing new line
    var saved_line: std.ArrayList(u8) = .empty;
    defer saved_line.deinit(allocator);

    try redraw(out, prompt, buf.items, cursor);

    var byte_buf: [1]u8 = undefined;
    while (true) {
        const n = stdin_file.readStreaming(io, &.{&byte_buf}) catch return .eof;
        if (n == 0) return .eof;
        const c = byte_buf[0];

        switch (c) {
            '\r', '\n' => {
                out.writeAll("\n") catch {};
                out.flush() catch {};
                return .{ .line = try buf.toOwnedSlice(allocator) };
            },
            3 => { // Ctrl+C
                out.writeAll("^C\n") catch {};
                out.flush() catch {};
                return .cancelled;
            },
            4 => { // Ctrl+D
                if (buf.items.len == 0) {
                    out.writeAll("\n") catch {};
                    out.flush() catch {};
                    return .eof;
                }
            },
            '\t' => { // Tab completion
                if (completer) |comp| {
                    var word_start = cursor;
                    while (word_start > 0 and !isWordDelim(buf.items[word_start - 1])) {
                        word_start -= 1;
                    }
                    const prefix = buf.items[word_start..cursor];
                    if (prefix.len > 0) {
                        var matches: std.ArrayList([]const u8) = .empty;
                        defer matches.deinit(allocator);
                        comp.completeFn(comp.ctx, prefix, &matches, allocator);
                        if (matches.items.len == 1) {
                            const suffix = matches.items[0][prefix.len..];
                            try buf.insertSlice(allocator, cursor, suffix);
                            cursor += suffix.len;
                        } else if (matches.items.len > 1) {
                            // Compute longest common prefix
                            var common_len = matches.items[0].len;
                            for (matches.items[1..]) |m| {
                                var k: usize = 0;
                                while (k < common_len and k < m.len and matches.items[0][k] == m[k]) : (k += 1) {}
                                common_len = k;
                            }
                            if (common_len > prefix.len) {
                                const suffix = matches.items[0][prefix.len..common_len];
                                try buf.insertSlice(allocator, cursor, suffix);
                                cursor += suffix.len;
                            } else {
                                out.writeAll("\n") catch {};
                                for (matches.items, 0..) |m, idx| {
                                    if (idx > 0) out.writeAll("  ") catch {};
                                    out.writeAll(m) catch {};
                                    if (idx >= 29) {
                                        out.print("  ... (+{d} more)", .{matches.items.len - 30}) catch {};
                                        break;
                                    }
                                }
                                out.writeAll("\n") catch {};
                            }
                        }
                    }
                }
            },
            18 => { // Ctrl+R: reverse history search
                var query: std.ArrayList(u8) = .empty;
                defer query.deinit(allocator);
                var matched: ?[]const u8 = null;
                while (true) {
                    matched = null;
                    if (query.items.len > 0) {
                        var hi = history.len;
                        while (hi > 0) {
                            hi -= 1;
                            if (std.mem.indexOf(u8, history[hi], query.items) != null) {
                                matched = history[hi];
                                break;
                            }
                        }
                    }
                    out.writeAll("\r\x1b[K(reverse-i-search)`") catch {};
                    out.writeAll(query.items) catch {};
                    out.writeAll("': ") catch {};
                    if (matched) |m| out.writeAll(m) catch {};
                    out.flush() catch {};

                    const rn = stdin_file.readStreaming(io, &.{&byte_buf}) catch break;
                    if (rn == 0) break;
                    const rc = byte_buf[0];
                    if (rc == '\r' or rc == '\n') {
                        if (matched) |m| {
                            buf.clearRetainingCapacity();
                            try buf.appendSlice(allocator, m);
                            cursor = buf.items.len;
                        }
                        break;
                    } else if (rc == 3 or rc == 7 or rc == 27) { // Ctrl+C / Ctrl+G / Esc
                        break;
                    } else if (rc == 127 or rc == 8) {
                        if (query.items.len > 0) _ = query.pop();
                    } else if (rc >= 32 and rc < 127) {
                        try query.append(allocator, rc);
                    }
                }
            },
            127, 8 => { // Backspace (UTF-8 aware)
                if (cursor > 0) {
                    const prev = prevCharIndex(buf.items, cursor);
                    const removed = cursor - prev;
                    std.mem.copyForwards(u8, buf.items[prev..], buf.items[cursor..]);
                    buf.shrinkRetainingCapacity(buf.items.len - removed);
                    cursor = prev;
                }
            },
            1 => cursor = 0, // Ctrl+A
            5 => cursor = buf.items.len, // Ctrl+E
            11 => buf.shrinkRetainingCapacity(cursor), // Ctrl+K
            21 => { // Ctrl+U: kill to start
                const remaining = buf.items.len - cursor;
                std.mem.copyForwards(u8, buf.items[0..remaining], buf.items[cursor..]);
                buf.shrinkRetainingCapacity(remaining);
                cursor = 0;
            },
            23 => { // Ctrl+W: delete previous word
                const start = prevWordIndex(buf.items, cursor);
                const removed = cursor - start;
                std.mem.copyForwards(u8, buf.items[start..], buf.items[cursor..]);
                buf.shrinkRetainingCapacity(buf.items.len - removed);
                cursor = start;
            },
            12 => { // Ctrl+L: clear screen
                out.writeAll("\x1b[2J\x1b[H") catch {};
            },
            27 => { // Escape sequence
                var seq: [2]u8 = undefined;
                if ((stdin_file.readStreaming(io, &.{seq[0..1]}) catch 0) == 0) continue;
                if (seq[0] == 'b' or seq[0] == 'B') { // Alt+B: word left
                    cursor = prevWordIndex(buf.items, cursor);
                    try redraw(out, prompt, buf.items, cursor);
                    continue;
                }
                if (seq[0] == 'f' or seq[0] == 'F') { // Alt+F: word right
                    cursor = nextWordIndex(buf.items, cursor);
                    try redraw(out, prompt, buf.items, cursor);
                    continue;
                }
                if (seq[0] != '[' and seq[0] != 'O') continue;
                if ((stdin_file.readStreaming(io, &.{seq[1..2]}) catch 0) == 0) continue;
                switch (seq[1]) {
                    'A' => { // Up: older history
                        if (hist_idx > 0) {
                            if (hist_idx == history.len) {
                                saved_line.clearRetainingCapacity();
                                try saved_line.appendSlice(allocator, buf.items);
                            }
                            hist_idx -= 1;
                            buf.clearRetainingCapacity();
                            try buf.appendSlice(allocator, history[hist_idx]);
                            cursor = buf.items.len;
                        }
                    },
                    'B' => { // Down: newer history
                        if (hist_idx < history.len) {
                            hist_idx += 1;
                            buf.clearRetainingCapacity();
                            if (hist_idx == history.len) {
                                try buf.appendSlice(allocator, saved_line.items);
                            } else {
                                try buf.appendSlice(allocator, history[hist_idx]);
                            }
                            cursor = buf.items.len;
                        }
                    },
                    'C' => cursor = nextCharIndex(buf.items, cursor), // Right
                    'D' => cursor = prevCharIndex(buf.items, cursor), // Left
                    'H' => cursor = 0, // Home
                    'F' => cursor = buf.items.len, // End
                    '1' => { // Ctrl+Left/Right: ESC [ 1 ; 5 C/D
                        var ext: [3]u8 = undefined;
                        if ((stdin_file.readStreaming(io, &.{ext[0..1]}) catch 0) > 0 and ext[0] == ';') {
                            if ((stdin_file.readStreaming(io, &.{ext[1..2]}) catch 0) > 0 and
                                (stdin_file.readStreaming(io, &.{ext[2..3]}) catch 0) > 0)
                            {
                                if (ext[2] == 'C') cursor = nextWordIndex(buf.items, cursor);
                                if (ext[2] == 'D') cursor = prevWordIndex(buf.items, cursor);
                            }
                        }
                    },
                    '3' => { // Delete (UTF-8 aware): consume trailing '~'
                        var tilde: [1]u8 = undefined;
                        _ = stdin_file.readStreaming(io, &.{&tilde}) catch 0;
                        if (cursor < buf.items.len) {
                            const next = nextCharIndex(buf.items, cursor);
                            const removed = next - cursor;
                            std.mem.copyForwards(u8, buf.items[cursor..], buf.items[next..]);
                            buf.shrinkRetainingCapacity(buf.items.len - removed);
                        }
                    },
                    else => {},
                }
            },
            else => {
                if (c >= 32 or c >= 128) { // printable (UTF-8 continuation bytes included)
                    try buf.insert(allocator, cursor, c);
                    cursor += 1;
                }
            },
        }
        try redraw(out, prompt, buf.items, cursor);
    }
}

fn redraw(out: *std.Io.Writer, prompt: []const u8, line: []const u8, cursor: usize) !void {
    // Clear the line, print prompt + buffer, put the cursor in place
    out.writeAll("\r\x1b[K") catch {};
    out.writeAll(prompt) catch {};
    out.writeAll(line) catch {};
    const tail = utf8CodepointCount(line[cursor..]);
    if (tail > 0) {
        out.print("\x1b[{d}D", .{tail}) catch {};
    }
    out.flush() catch {};
}
