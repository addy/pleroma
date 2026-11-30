//! The module's switch and budget: the api_billing key of <data>/config.json,
//! {"api_billing": {"enabled": true, "budget_usd": 100}}. Only that key is read
//! or written; every other key keeps its place and value. PLEROMA_API_BILLING
//! "0" or "1" overrides enabled. Missing means off, with a budget of $100.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Value = std.json.Value;
const money = @import("money.zig");
const store = @import("../server/store.zig");

pub const file_name = "config.json";
pub const env_var = "PLEROMA_API_BILLING";

/// config.json is read up to this size; past it, it counts as unreadable.
const max_bytes = 1 << 20;

pub const Source = enum { default, config, env };

pub const Config = struct {
    enabled: bool = false,
    budget_musd: u64 = money.default_budget_musd,
    source: Source = .default,
    /// Why config.json gave the defaults, naming its path; null when it didn't.
    problem: ?[]const u8 = null,
};

/// The switch and budget for data. Never fails: a missing file gives the
/// defaults, and a bad one gives the defaults with problem set.
pub fn load(arena: Allocator, io: std.Io, env: *const std.process.Environ.Map, data: []const u8) Config {
    var cfg = fromFile(arena, io, data);
    if (env.get(env_var)) |v| {
        if (std.mem.eql(u8, v, "0") or std.mem.eql(u8, v, "1")) {
            cfg.enabled = v[0] == '1';
            cfg.source = .env;
        }
    }
    return cfg;
}

fn fromFile(arena: Allocator, io: std.Io, data: []const u8) Config {
    const path = std.fs.path.join(arena, &.{ data, file_name }) catch return .{ .problem = "out of memory reading config.json" };
    const bytes = Dir.cwd().readFileAlloc(io, path, arena, .limited(max_bytes)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return bad(arena, "{s} can't be read ({t})", .{ path, err }),
    };
    const root = std.json.parseFromSliceLeaky(Value, arena, bytes, .{}) catch
        return bad(arena, "{s} isn't valid JSON", .{path});
    if (root != .object) return bad(arena, "{s} isn't a JSON object", .{path});
    const ab = root.object.get("api_billing") orelse return .{};
    if (ab != .object) return bad(arena, "api_billing in {s} isn't an object", .{path});

    var cfg: Config = .{ .source = .config };
    if (ab.object.get("enabled")) |v| {
        if (v != .bool) return bad(arena, "api_billing.enabled in {s} isn't true or false", .{path});
        cfg.enabled = v.bool;
    }
    if (ab.object.get("budget_usd")) |v| {
        cfg.budget_musd = budgetOf(v) orelse
            return bad(arena, "api_billing.budget_usd in {s} isn't a number from 0 to 1000000", .{path});
    }
    return cfg;
}

fn bad(arena: Allocator, comptime fmt: []const u8, args: anytype) Config {
    return .{ .problem = std.fmt.allocPrint(arena, fmt, args) catch "config.json is bad" };
}

fn budgetOf(v: Value) ?u64 {
    const usd: f64 = switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return null,
        else => return null,
    };
    const musd = money.musdFromUsd(usd) orelse return null;
    return if (musd > money.max_budget_musd) null else musd;
}

/// Sets api_billing.enabled, keeping every other key. error.BadConfig when
/// config.json isn't a JSON object; it is then left as it is.
pub fn setEnabled(arena: Allocator, io: std.Io, data: []const u8, on: bool) !void {
    try setField(arena, io, data, "enabled", .{ .bool = on });
}

/// Sets api_billing.budget_usd: an integer when it is whole, else a number.
/// error.BadConfig as for setEnabled.
pub fn setBudget(arena: Allocator, io: std.Io, data: []const u8, musd: u64) !void {
    const v: Value = if (musd % money.musd_per_usd == 0)
        .{ .integer = @intCast(musd / money.musd_per_usd) }
    else
        .{ .float = @as(f64, @floatFromInt(musd)) / @as(f64, @floatFromInt(money.musd_per_usd)) };
    try setField(arena, io, data, "budget_usd", v);
}

fn setField(arena: Allocator, io: std.Io, data: []const u8, name: []const u8, value: Value) !void {
    var dir = try Dir.cwd().createDirPathOpen(io, data, .{});
    defer dir.close(io);
    var root: Value = .{ .object = .empty };
    if (dir.readFileAlloc(io, file_name, arena, .limited(max_bytes))) |bytes| {
        root = std.json.parseFromSliceLeaky(Value, arena, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadConfig,
        };
        if (root != .object) return error.BadConfig;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    }

    const ab = try root.object.getOrPut(arena, "api_billing");
    if (!ab.found_existing) ab.value_ptr.* = .{ .object = .empty };
    // An api_billing that isn't an object holds something we can't keep.
    if (ab.value_ptr.* != .object) return error.BadConfig;
    try ab.value_ptr.object.put(arena, name, value);

    var out: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(root, .{ .whitespace = .indent_2 }, &out.writer);
    try out.writer.writeByte('\n');
    try store.writeAtomic(io, dir, file_name, out.written());
}
