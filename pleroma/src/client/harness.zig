//! `pleroma harness`: list, add, remove, and set default agent harnesses in `<data>/config.json`.
//!
//!   pleroma harness list [--data D] [--json]
//!   pleroma harness add <name> [--cmd "<cmdline>"] [--resume "<cmdline>"]
//!                       [--model-flag <flag>] [--add-dir-flag <flag>]
//!                       [--glyph <g>] [--desc "<text>"] [--data D] [--json]
//!   pleroma harness remove <name> [--data D] [--json]
//!   pleroma harness default <name> [--data D] [--json]

const std = @import("std");
const rt = @import("../rt.zig");
const paths = @import("../paths.zig");
const config = @import("../config.zig");

const Allocator = std.mem.Allocator;
const Map = std.process.Environ.Map;

pub const usage =
    \\usage:
    \\  pleroma harness list [--data D] [--json]
    \\  pleroma harness add <name> [--cmd "<cmdline>"] [--resume "<cmdline>"]
    \\                      [--model-flag <flag>] [--effort-flag <flag>] [--add-dir-flag <flag>]
    \\                      [--model <default>] [--effort <default>]
    \\                      [--glyph <g>] [--desc "<text>"] [--data D] [--json]
    \\  pleroma harness remove <name> [--data D] [--json]
    \\  pleroma harness default <name> [--familiar|--aeon] [--data D] [--json]
    \\
;

pub const Result = struct {
    code: u8,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
};

pub fn cli(gpa: Allocator, args: []const []const u8) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const res = try execute(arena, rt.io(), rt.env(), args);
    if (res.stdout.len > 0) {
        var buf: [4096]u8 = undefined;
        var stdout = rt.stdout().writerStreaming(rt.io(), &buf);
        stdout.interface.writeAll(res.stdout) catch return stdout.err orelse error.WriteFailed;
        stdout.interface.flush() catch return stdout.err orelse error.WriteFailed;
    }
    if (res.stderr.len > 0) std.debug.print("{s}", .{res.stderr});
    return res.code;
}

pub fn execute(arena: Allocator, io: std.Io, env: *const Map, args: []const []const u8) !Result {
    if (args.len == 0) {
        return .{ .code = 2, .stderr = usage };
    }
    const sub = args[0];
    const rest = args[1..];
    var data_override: ?[]const u8 = null;
    var json_out = false;
    var familiar_role = false;
    var aeon_role = false;
    var cmd: ?[]const u8 = null;
    var resume_cmd: ?[]const u8 = null;
    var model_flag: ?[]const u8 = null;
    var effort_flag: ?[]const u8 = null;
    var add_dir_flag: ?[]const u8 = null;
    var default_model: ?[]const u8 = null;
    var default_effort: ?[]const u8 = null;
    var glyph: ?[]const u8 = null;
    var desc: ?[]const u8 = null;
    var pos: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const arg = rest[i];
        if (std.mem.eql(u8, arg, "--json")) {
            json_out = true;
        } else if (std.mem.eql(u8, arg, "--familiar")) {
            familiar_role = true;
        } else if (std.mem.eql(u8, arg, "--aeon")) {
            aeon_role = true;
        } else if (std.mem.eql(u8, arg, "--data") and i + 1 < rest.len) {
            i += 1;
            data_override = rest[i];
        } else if (std.mem.eql(u8, arg, "--cmd") and i + 1 < rest.len) {
            i += 1;
            cmd = rest[i];
        } else if (std.mem.eql(u8, arg, "--resume") and i + 1 < rest.len) {
            i += 1;
            resume_cmd = rest[i];
        } else if (std.mem.eql(u8, arg, "--model-flag") and i + 1 < rest.len) {
            i += 1;
            model_flag = rest[i];
        } else if (std.mem.eql(u8, arg, "--effort-flag") and i + 1 < rest.len) {
            i += 1;
            effort_flag = rest[i];
        } else if (std.mem.eql(u8, arg, "--add-dir-flag") and i + 1 < rest.len) {
            i += 1;
            add_dir_flag = rest[i];
        } else if ((std.mem.eql(u8, arg, "--model") or std.mem.eql(u8, arg, "--default-model")) and i + 1 < rest.len) {
            i += 1;
            default_model = rest[i];
        } else if ((std.mem.eql(u8, arg, "--effort") or std.mem.eql(u8, arg, "--default-effort")) and i + 1 < rest.len) {
            i += 1;
            default_effort = rest[i];
        } else if (std.mem.eql(u8, arg, "--glyph") and i + 1 < rest.len) {
            i += 1;
            glyph = rest[i];
        } else if ((std.mem.eql(u8, arg, "--desc") or std.mem.eql(u8, arg, "--description")) and i + 1 < rest.len) {
            i += 1;
            desc = rest[i];
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return .{ .code = 2, .stderr = try std.fmt.allocPrint(arena, "pleroma harness: unknown or incomplete flag {s}\n{s}", .{ arg, usage }) };
        } else {
            try pos.append(arena, arg);
        }
    }

    const has_add_flags = cmd != null or resume_cmd != null or model_flag != null or effort_flag != null or add_dir_flag != null or default_model != null or default_effort != null or glyph != null or desc != null;

    const data_dir = blk: {
        const raw = data_override orelse (paths.dataDir(arena, env) catch {
            return .{ .code = 1, .stderr = "pleroma harness: can't find the data folder; set PLEROMA_DATA.\n" };
        });
        break :blk try paths.absolute(arena, io, raw);
    };

    if (std.mem.eql(u8, sub, "list")) {
        if (pos.items.len != 0 or has_add_flags or familiar_role or aeon_role) {
            return .{ .code = 2, .stderr = usage };
        }
        const cfg = config.load(arena, io, data_dir) catch |err| {
            return .{ .code = 1, .stderr = try std.fmt.allocPrint(arena, "pleroma harness: can't read config.json: {t}\n", .{err}) };
        };
        const view = try config.buildHarnessesView(arena, io, env, cfg);
        return .{ .code = 0, .stdout = if (json_out) try formatViewJson(arena, view) else try formatListText(arena, view) };
    }

    if (std.mem.eql(u8, sub, "add")) {
        if (pos.items.len != 1 or familiar_role or aeon_role) return .{ .code = 2, .stderr = usage };
        const name = pos.items[0];
        var cfg = config.load(arena, io, data_dir) catch |err| {
            return .{ .code = 1, .stderr = try std.fmt.allocPrint(arena, "pleroma harness: can't read config.json: {t}\n", .{err}) };
        };
        config.addPresetOrCustom(arena, &cfg, .{
            .name = name,
            .cmd = cmd,
            .resume_cmd = resume_cmd,
            .model_flag = model_flag,
            .effort_flag = effort_flag,
            .add_dir_flag = add_dir_flag,
            .default_model = default_model,
            .default_effort = default_effort,
            .glyph = glyph,
            .description = desc,
        }) catch |err| {
            const msg = switch (err) {
                error.Empty => "Harness name is empty.",
                error.TooLong => "Harness name is longer than 24 characters.",
                error.BadChar => "Harness name must use only a-z, 0-9 and -.",
                error.BadEdge => "Harness name can't start or end with -.",
                error.Reserved => "That harness name is reserved.",
                error.MissingCommand => "Unknown preset: pass --cmd \"<cmdline>\" for a custom harness.",
                error.EmptyCommand => "Command is empty.",
                error.UnclosedQuote => "Command has an unclosed quote.",
                else => "Invalid harness configuration.",
            };
            return .{ .code = 1, .stderr = try std.fmt.allocPrint(arena, "pleroma harness add: {s}\n", .{msg}) };
        };
        try config.save(arena, io, data_dir, cfg);
        const view = try config.buildHarnessesView(arena, io, env, cfg);
        if (json_out) return .{ .code = 0, .stdout = try formatViewJson(arena, view) };
        const is_preset = config.findPreset(name) != null and cmd == null;
        return .{
            .code = 0,
            .stdout = try std.fmt.allocPrint(arena, "Added {s}harness '{s}'. Use it with: pleroma summon --agent {s} --goal \"...\" --cwd <dir>\n", .{
                if (is_preset) "preset " else "",
                name,
                name,
            }),
        };
    }

    if (std.mem.eql(u8, sub, "remove")) {
        if (pos.items.len != 1 or has_add_flags or familiar_role or aeon_role) {
            return .{ .code = 2, .stderr = usage };
        }
        const name = pos.items[0];
        var cfg = config.load(arena, io, data_dir) catch |err| {
            return .{ .code = 1, .stderr = try std.fmt.allocPrint(arena, "pleroma harness: can't read config.json: {t}\n", .{err}) };
        };
        const removed = config.removeHarness(arena, &cfg, name) catch |err| switch (err) {
            error.BuiltinHarness => return .{ .code = 1, .stderr = "pleroma harness remove: built-in harness (claude) can't be removed.\n" },
            else => return err,
        };
        if (!removed) {
            return .{ .code = 1, .stderr = try std.fmt.allocPrint(arena, "pleroma harness remove: harness '{s}' isn't configured.\n", .{name}) };
        }
        try config.save(arena, io, data_dir, cfg);
        const view = try config.buildHarnessesView(arena, io, env, cfg);
        if (json_out) return .{ .code = 0, .stdout = try formatViewJson(arena, view) };
        return .{ .code = 0, .stdout = try std.fmt.allocPrint(arena, "Removed harness '{s}'.\n", .{name}) };
    }

    if (std.mem.eql(u8, sub, "default")) {
        if (pos.items.len != 1 or has_add_flags or (familiar_role and aeon_role)) {
            return .{ .code = 2, .stderr = usage };
        }
        const name = pos.items[0];
        var cfg = config.load(arena, io, data_dir) catch |err| {
            return .{ .code = 1, .stderr = try std.fmt.allocPrint(arena, "pleroma harness: can't read config.json: {t}\n", .{err}) };
        };
        const res_set = if (familiar_role)
            config.setDefaultFamiliar(arena, &cfg, name)
        else if (aeon_role)
            config.setDefaultAeon(arena, &cfg, name)
        else
            config.setDefaultAgent(arena, &cfg, name);
        res_set catch |err| switch (err) {
            error.UnknownHarness => return .{ .code = 1, .stderr = try std.fmt.allocPrint(arena, "pleroma harness default: harness '{s}' isn't enabled. Run: pleroma harness add {s}\n", .{ name, name }) },
            else => return err,
        };
        try config.save(arena, io, data_dir, cfg);
        const view = try config.buildHarnessesView(arena, io, env, cfg);
        if (json_out) return .{ .code = 0, .stdout = try formatViewJson(arena, view) };
        if (familiar_role) {
            return .{ .code = 0, .stdout = try std.fmt.allocPrint(arena, "Default familiar set to '{s}'.\n", .{name}) };
        }
        if (aeon_role) {
            return .{ .code = 0, .stdout = try std.fmt.allocPrint(arena, "Default aeon set to '{s}'.\n", .{name}) };
        }
        return .{ .code = 0, .stdout = try std.fmt.allocPrint(arena, "Default agent set to '{s}'.\n", .{name}) };
    }

    return .{ .code = 2, .stderr = try std.fmt.allocPrint(arena, "pleroma harness: unknown subcommand '{s}'\n{s}", .{ sub, usage }) };
}

fn formatViewJson(arena: Allocator, view: config.HarnessesView) ![]const u8 {
    return std.fmt.allocPrint(arena, "{f}\n", .{std.json.fmt(view, .{})});
}

pub fn formatListText(arena: Allocator, view: config.HarnessesView) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.print("Default agent: {s}\nDefault familiar: {s}\nDefault aeon: {s}\n\n", .{ view.default_agent, view.default_familiar, view.default_aeon });
    for (view.harnesses) |h| {
        const is_archon = std.mem.eql(u8, h.name, view.default_agent);
        const is_fam = std.mem.eql(u8, h.name, view.default_familiar);
        const is_aeon = std.mem.eql(u8, h.name, view.default_aeon);
        const count: u8 = @as(u8, @intFromBool(is_archon)) + @as(u8, @intFromBool(is_fam)) + @as(u8, @intFromBool(is_aeon));
        const star: []const u8 = if (count >= 2) "*" else if (is_archon) "A" else if (is_fam) "F" else if (is_aeon) "H" else " ";
        const status: []const u8 = if (h.builtin)
            "built-in"
        else if (h.enabled)
            "enabled "
        else
            "preset  ";
        const avail: []const u8 = if (h.available) "ready" else "not found";
        try w.print("{s} {s:<12} {s}  [{s:<9}]", .{ star, h.name, status, avail });
        if (h.glyph.len > 0) try w.print("  {s}", .{h.glyph});
        if (h.default_model != null or h.default_effort != null) {
            try w.writeAll("  (");
            if (h.default_model) |m| try w.writeAll(m);
            if (h.default_model != null and h.default_effort != null) try w.writeAll(" · ");
            if (h.default_effort) |e| try w.print("effort={s}", .{e});
            try w.writeByte(')');
        }
        if (h.description.len > 0) try w.print("  {s}", .{h.description});
        try w.writeByte('\n');
    }
    try w.writeAll("\nTip: pleroma harness add agy --model gemini-4-neon-high  |  pleroma harness add proteus --model gemini-helium --effort high\n");
    return out.written();
}
