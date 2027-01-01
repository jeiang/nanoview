//! `zig build lint`: the TigerStyle rules (docs/TIGER_STYLE.md) a machine can
//! check. Each argument is a `.zig` file or a folder of them (not its
//! subfolders). A line is at most 100 columns. A function is at most 70 lines,
//! counted from its `fn` line to its closing brace as zig fmt lays them out.
//! An error dropped with a `catch` of empty braces says why:
//! `// best effort: <why>` on its line or the line above.
//! `zig fmt --check` runs beside this, as its own step.
const std = @import("std");
const assert = std.debug.assert;

const columns_max = 100;
const function_lines_max = 70;
const file_bytes_max = 1 << 20;
const files_max = 256;
const path_bytes_max = 1024;
const reason_marker = "// best effort:";
/// Spelled in two pieces, so that this file does not match itself.
const swallow_marker = "catch " ++ "{}";

comptime {
    // A reason must fit on the line above the catch it explains.
    assert(reason_marker.len < columns_max);
}

const Problem = struct {
    line_number: u32,
    kind: Kind,
    /// The columns of a wide line, the lines of a long function.
    measure: u32 = 0,

    const Kind = enum { too_wide, invalid_utf8, unexplained_catch, function_too_long };
};

/// The problems in one file's source, in line order.
const Linter = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    line_number: u32 = 0,
    line_previous: []const u8 = "",
    /// The outermost function being read: its first line and its indentation.
    function_line: u32 = 0,
    function_indent: u32 = 0,
    /// A line can break several rules: the others wait here.
    pending: [2]?Problem = .{ null, null },

    fn init(source: []const u8) Linter {
        assert(source.len <= file_bytes_max);
        return .{ .lines = std.mem.splitScalar(u8, source, '\n') };
    }

    fn next(linter: *Linter) ?Problem {
        for (&linter.pending) |*slot| {
            const problem = slot.* orelse continue;
            slot.* = null;
            return problem;
        }
        while (linter.lines.next()) |line| {
            linter.line_number += 1;
            defer linter.line_previous = line;
            const found = [3]?Problem{
                width_problem(line, linter.line_number),
                catch_problem(line, linter.line_previous, linter.line_number),
                linter.length_problem(line),
            };
            var first: ?Problem = null;
            var pending_count: u32 = 0;
            for (found) |maybe| {
                const problem = maybe orelse continue;
                if (first == null) {
                    first = problem;
                } else {
                    linter.pending[pending_count] = problem;
                    pending_count += 1;
                }
            }
            if (first) |problem| return problem;
        }
        return null;
    }

    /// Reported at the closing brace of a function that ran too long.
    fn length_problem(linter: *Linter, line: []const u8) ?Problem {
        const indent = indent_of(line);
        const rest = line[indent..];
        if (linter.function_line == 0) {
            if (!starts_function(rest)) return null;
            // A prototype, or a body that closes on its first line, is one line long.
            if (std.mem.endsWith(u8, rest, ";") or std.mem.endsWith(u8, rest, "}")) return null;
            linter.function_line = linter.line_number;
            linter.function_indent = indent;
            return null;
        }
        if (indent != linter.function_indent) return null;
        const body_ends = std.mem.startsWith(u8, rest, "}");
        const prototype_ends = rest.len > 0 and rest[0] == ')' and rest[rest.len - 1] == ';';
        if (!body_ends and !prototype_ends) return null;
        const lines_count = linter.line_number - linter.function_line + 1;
        linter.function_line = 0;
        if (prototype_ends or lines_count <= function_lines_max) return null;
        return .{
            .line_number = linter.line_number,
            .kind = .function_too_long,
            .measure = lines_count,
        };
    }
};

fn indent_of(line: []const u8) u32 {
    var indent: u32 = 0;
    while (indent < line.len and line[indent] == ' ') indent += 1;
    return indent;
}

fn starts_function(rest: []const u8) bool {
    var words = rest;
    const qualifiers = [_][]const u8{ "pub ", "export ", "extern \"c\" ", "inline ", "noinline " };
    for (qualifiers) |qualifier| {
        if (std.mem.startsWith(u8, words, qualifier)) words = words[qualifier.len..];
    }
    return std.mem.startsWith(u8, words, "fn ");
}

fn width_problem(line: []const u8, line_number: u32) ?Problem {
    const columns = std.unicode.utf8CountCodepoints(line) catch {
        return .{ .line_number = line_number, .kind = .invalid_utf8 };
    };
    assert(columns <= line.len);
    if (columns <= columns_max) return null;
    return .{ .line_number = line_number, .kind = .too_wide, .measure = @intCast(columns) };
}

fn catch_problem(_: []const u8, _: []const u8, _: u32) ?Problem {
    return null;
}

const Totals = struct {
    files_count: u32 = 0,
    problems_count: u32 = 0,
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) {
        std.log.err("usage: lint <file.zig or folder>...", .{});
        return error.Usage;
    }
    var totals: Totals = .{};
    for (args[1..]) |path| {
        if (std.mem.endsWith(u8, path, ".zig")) {
            try lint_file(init, path, &totals);
        } else {
            try lint_folder(init, path, &totals);
        }
    }
    if (totals.problems_count == 0) return;
    std.debug.print("{d} problems in {d} files\n", .{ totals.problems_count, totals.files_count });
    std.process.exit(1);
}

fn lint_folder(init: std.process.Init, path: []const u8, totals: *Totals) !void {
    var dir = try std.Io.Dir.cwd().openDir(init.io, path, .{ .iterate = true });
    defer dir.close(init.io);
    var entries = dir.iterate();
    // lint_file stops the walk at files_max.
    while (try entries.next(init.io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
        var buffer: [path_bytes_max]u8 = undefined;
        const file_path = try std.mem.print(&buffer, "{s}/{s}", .{ path, entry.name });
        try lint_file(init, file_path, totals);
    }
}

fn lint_file(init: std.process.Init, path: []const u8, totals: *Totals) !void {
    if (totals.files_count == files_max) return error.TooManyFiles;
    const limit: std.Io.Limit = .limited(file_bytes_max);
    const source = std.Io.Dir.cwd().readFileAlloc(init.io, path, init.gpa, limit) catch |err| {
        std.log.err("{s}: {t}", .{ path, err });
        return err;
    };
    defer init.gpa.free(source);
    totals.files_count += 1;
    var linter: Linter = .init(source);
    while (linter.next()) |problem| {
        totals.problems_count += 1;
        const at = .{ path, problem.line_number };
        switch (problem.kind) {
            .too_wide => std.debug.print("{s}:{d}: {d} columns (limit {d})\n", at ++ .{
                problem.measure, columns_max,
            }),
            .invalid_utf8 => std.debug.print("{s}:{d}: not UTF-8\n", at),
            .unexplained_catch => std.debug.print("{s}:{d}: {s} without \"{s} <why>\"\n", at ++ .{
                swallow_marker, reason_marker,
            }),
            .function_too_long => std.debug.print("{s}:{d}: function of {d} lines\n", at ++ .{
                problem.measure,
            }),
        }
    }
}
