//! pleroma ui: runs the configured UI (custom command, bundled pleroma-ui, or headless none),
//! configures UI settings (`set`, `show`, `reset`), and toggles the floating Rex pane (`toggle`).
//!
//!   pleroma ui [--data D]
//!   pleroma ui set <cmd|none> [--data D] [--web-dir DIR] [--rex-flavor F] [--allow-origin O]... [--external]
//!   pleroma ui show [--data D] [--json]
//!   pleroma ui reset [--data D]
//!   pleroma ui toggle [--session S] [--title T] [--data D]

const std = @import("std");
const platform = @import("../platform.zig");
const rt = @import("../rt.zig");
const exec = @import("../exec.zig");
const paths = @import("../paths.zig");
const config = @import("../config.zig");
const store = @import("../server/store.zig");
const client_mod = @import("../client/client.zig");
const run = @import("../rex/run.zig");
const toggle = @import("toggle.zig");

const Allocator = std.mem.Allocator;
const Map = std.process.Environ.Map;

fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// The first that exists: PLEROMA_UI_EXE; pleroma-ui(.exe) beside self_exe; and
/// <dir of self_exe>/../../../ui/dist/pleroma-ui(.exe) (a dev checkout run from pleroma/zig-out/bin).
pub fn findUiExe(arena: Allocator, io: std.Io, env: *const Map, self_exe: []const u8) !?[]const u8 {
    if (env.get("PLEROMA_UI_EXE")) |p| {
        if (p.len > 0 and exists(io, p)) return p;
    }
    const dir = std.fs.path.dirname(self_exe) orelse ".";
    const beside = try std.fs.path.join(arena, &.{ dir, platform.ui_exe_name });
    if (exists(io, beside)) return beside;
    const dev = try std.fs.path.join(arena, &.{ dir, "..", "..", "..", "ui", "dist", platform.ui_exe_name });
    if (exists(io, dev)) return dev;
    return null;
}

pub const usage =
    \\usage: pleroma ui [--data D]
    \\       pleroma ui set <cmd|none> [--data D] [--web-dir DIR] [--rex-flavor F] [--allow-origin O]... [--external]
    \\       pleroma ui show [--data D] [--json]
    \\       pleroma ui reset [--data D]
    \\       pleroma ui toggle [--session S] [--title T] [--data D]
    \\
;

pub const SubResult = struct {
    code: u8,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
};

pub const CommandLaunch = struct {
    argv: []const []const u8,
    env: []const exec.EnvPair,
    vars: config.UiExpandVars,
};

/// Builds UI template expansion variables from `<data>/server.json` (best-effort).
/// When `ui_cfg.web_dir != null` and `want_ticket` is true, mints a single-use bootstrap
/// ticket via `POST /v1/ui-ticket` so `{ui_url}` carries `?ticket=<t>` (never `admin_token`).
pub fn buildUiExpandVars(
    arena: Allocator,
    io: std.Io,
    data_dir: []const u8,
    self_exe: []const u8,
    ui_cfg: config.UiConfig,
    want_ticket: bool,
) !config.UiExpandVars {
    const server_json = try std.fs.path.join(arena, &.{ data_dir, "server.json" });
    var vars: config.UiExpandVars = .{
        .data = data_dir,
        .server_json = server_json,
        .pleroma = self_exe,
    };
    if (store.readServerInfo(arena, io, data_dir)) |info| {
        vars.port = try std.fmt.allocPrint(arena, "{d}", .{info.port});
        vars.url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{info.port});
        vars.ui_url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/ui/", .{info.port});
        if (ui_cfg.web_dir != null and want_ticket) {
            const c: client_mod.Client = .{
                .port = info.port,
                .identity = .{ .user = info.admin_token },
                .timeout_ms = 2000,
            };
            if (c.post(arena, "/v1/ui-ticket", "{}")) |rep| {
                if (rep.status == 200 and rep.json == .object) {
                    if (rep.json.object.get("url")) |uv| {
                        if (uv == .string and uv.string.len > 0) {
                            vars.ui_url = uv.string;
                        }
                    }
                }
            } else |_| {}
        }
    } else |_| {}
    return vars;
}

/// Expands a custom UI command and builds its safe child environment variables
/// (`PLEROMA_DATA`, `PLEROMA_SERVER_JSON`, and when live `PLEROMA_URL`, `PLEROMA_PORT`).
pub fn prepareCommandLaunch(
    arena: Allocator,
    io: std.Io,
    data_dir: []const u8,
    self_exe: []const u8,
    ui_cfg: config.UiConfig,
) !CommandLaunch {
    const want_ticket = config.uiUsesPlaceholder(ui_cfg.command, "{ui_url}");
    const vars = try buildUiExpandVars(arena, io, data_dir, self_exe, ui_cfg, want_ticket);
    const argv = try config.expandUiArgv(arena, ui_cfg.command, vars);

    var env_pairs: std.ArrayList(exec.EnvPair) = .empty;
    try env_pairs.append(arena, .{ .key = "PLEROMA_DATA", .value = vars.data });
    try env_pairs.append(arena, .{ .key = "PLEROMA_SERVER_JSON", .value = vars.server_json });
    if (vars.url.len > 0) {
        try env_pairs.append(arena, .{ .key = "PLEROMA_URL", .value = vars.url });
        try env_pairs.append(arena, .{ .key = "PLEROMA_PORT", .value = vars.port });
    }
    return .{ .argv = argv, .env = env_pairs.items, .vars = vars };
}

/// pleroma ui [set|show|reset|toggle] ...
pub fn cli(gpa: Allocator, args: []const []const u8) !u8 {
    var buf: [256]u8 = undefined;
    var err_file = std.Io.File.stderr().writerStreaming(rt.io(), &buf);
    defer err_file.interface.flush() catch {};
    return cliTo(gpa, args, &err_file.interface);
}

/// cli with the usage lines written to usage_out, so a test can read them.
pub fn cliTo(gpa: Allocator, args: []const []const u8, usage_out: *std.Io.Writer) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = rt.io();
    const env = rt.env();

    if (args.len > 0) {
        if (std.mem.eql(u8, args[0], "toggle")) return toggleCli(gpa, arena, args[1..], usage_out);
        if (std.mem.eql(u8, args[0], "set") or std.mem.eql(u8, args[0], "show") or std.mem.eql(u8, args[0], "reset")) {
            const self_exe = try std.process.executablePathAlloc(io, arena);
            const res = try executeSubcommand(arena, io, env, self_exe, args);
            if (res.stdout.len > 0) writeStdout(io, res.stdout);
            if (res.stderr.len > 0) {
                if (res.code == 2 and std.mem.eql(u8, res.stderr, usage)) {
                    usage_out.writeAll(usage) catch {};
                } else {
                    usage_out.writeAll(res.stderr) catch {};
                }
            }
            return res.code;
        }
    }

    var data: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--data") and i + 1 < args.len) {
            i += 1;
            data = args[i];
            continue;
        }
        usage_out.writeAll(usage) catch {};
        return 2;
    }

    const data_dir = resolveDataDir(arena, io, env, data) catch |err| {
        std.debug.print("pleroma ui: can't find the data folder: {t}\n", .{err});
        return 1;
    };
    const cfg = config.loadBestEffort(arena, io, data_dir);
    const ui_cfg = config.resolveUi(arena, env, cfg) catch |err| {
        std.debug.print("pleroma ui: invalid UI configuration: {t}\n", .{err});
        return 2;
    };

    switch (ui_cfg.mode) {
        .none => {
            writeStdout(io, "pleroma ui: UI is disabled (mode: none). Run 'pleroma ui set <cmd>' or 'pleroma ui reset'.\n");
            return 0;
        },
        .command => {
            if (ui_cfg.command.len == 0) {
                std.debug.print("pleroma ui: UI command is empty. Run 'pleroma ui set <cmd>' or 'pleroma ui reset'.\n", .{});
                return 2;
            }
            const self_exe = try std.process.executablePathAlloc(io, arena);
            const launch_plan = try prepareCommandLaunch(arena, io, data_dir, self_exe, ui_cfg);
            exec.ignoreConsoleInterrupts();
            const status = exec.runInJob(gpa, launch_plan.env, launch_plan.argv) catch |err| {
                std.debug.print("pleroma ui: can't run {s}: {t}\n", .{ launch_plan.argv[0], err });
                return 1;
            };
            return exec.exitCodeFor(status);
        },
        .auto => {
            const self_exe = try std.process.executablePathAlloc(io, arena);
            const ui_exe = (try findUiExe(arena, io, env, self_exe)) orelse {
                std.debug.print(
                    "pleroma ui: can't find {s}. Build it with \"bun run build\" in ui/, set PLEROMA_UI_EXE, or configure a custom UI with \"pleroma ui set <cmd|none>\".\n",
                    .{platform.ui_exe_name},
                );
                return 2;
            };
            var pairs: [1]exec.EnvPair = undefined;
            const env_pairs: []const exec.EnvPair = if (data) |d| blk: {
                pairs[0] = .{ .key = "PLEROMA_DATA", .value = d };
                break :blk pairs[0..1];
            } else &.{};

            // The UI handles Ctrl+C itself; this process only waits for it.
            exec.ignoreConsoleInterrupts();
            const status = exec.runInJob(gpa, env_pairs, &.{ui_exe}) catch |err| {
                std.debug.print("pleroma ui: can't run {s}: {t}\n", .{ ui_exe, err });
                return 1;
            };
            return exec.exitCodeFor(status);
        },
    }
}

/// Executes `pleroma ui set|show|reset` without writing directly to stdout/stderr, so unit tests
/// can drive all subcommands cleanly.
pub fn executeSubcommand(
    arena: Allocator,
    io: std.Io,
    env: *const Map,
    self_exe: []const u8,
    args: []const []const u8,
) !SubResult {
    if (args.len == 0) return .{ .code = 2, .stderr = usage };
    const sub = args[0];
    const rest = args[1..];

    if (std.mem.eql(u8, sub, "set")) {
        var data_override: ?[]const u8 = null;
        var web_dir: ?[]const u8 = null;
        var rex_flavor: ?[]const u8 = null;
        var allow_origins: std.ArrayList([]const u8) = .empty;
        var open_in_rex = true;
        var pos: std.ArrayList([]const u8) = .empty;

        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const a = rest[i];
            if (std.mem.eql(u8, a, "--data") and i + 1 < rest.len) {
                i += 1;
                data_override = rest[i];
            } else if (std.mem.eql(u8, a, "--web-dir") and i + 1 < rest.len) {
                i += 1;
                web_dir = rest[i];
            } else if (std.mem.eql(u8, a, "--rex-flavor") and i + 1 < rest.len) {
                i += 1;
                rex_flavor = rest[i];
            } else if (std.mem.eql(u8, a, "--allow-origin") and i + 1 < rest.len) {
                i += 1;
                if (rest[i].len > 0) try allow_origins.append(arena, rest[i]);
            } else if (std.mem.eql(u8, a, "--external")) {
                open_in_rex = false;
            } else if (std.mem.startsWith(u8, a, "--")) {
                return .{ .code = 2, .stderr = usage };
            } else {
                try pos.append(arena, a);
            }
        }
        if (pos.items.len != 1) return .{ .code = 2, .stderr = usage };

        const data_dir = resolveDataDir(arena, io, env, data_override) catch {
            return .{ .code = 1, .stderr = "pleroma ui set: can't find the data folder; set PLEROMA_DATA.\n" };
        };
        var cfg = config.load(arena, io, data_dir) catch |err| {
            return .{ .code = 1, .stderr = try std.fmt.allocPrint(arena, "pleroma ui set: can't read config.json: {t}\n", .{err}) };
        };

        const raw_cmd = std.mem.trim(u8, pos.items[0], " \t\r\n");
        var ui_cfg: config.UiConfig = .{
            .web_dir = web_dir,
            .allow_origins = allow_origins.items,
            .rex_flavor = rex_flavor,
            .open_in_rex = open_in_rex,
        };
        if (std.mem.eql(u8, raw_cmd, "none")) {
            ui_cfg.mode = .none;
        } else if (std.mem.eql(u8, raw_cmd, "auto")) {
            ui_cfg.mode = .auto;
        } else {
            const argv = config.splitCmdLine(arena, raw_cmd) catch |err| {
                return .{ .code = 1, .stderr = try std.fmt.allocPrint(arena, "pleroma ui set: invalid command ({t})\n", .{err}) };
            };
            if (argv.len == 0) {
                return .{ .code = 1, .stderr = "pleroma ui set: command is empty.\n" };
            }
            ui_cfg.mode = .command;
            ui_cfg.command = argv;
        }

        config.setUi(&cfg, ui_cfg);
        try config.save(arena, io, data_dir, cfg);

        const summary = switch (ui_cfg.mode) {
            .none => try std.fmt.allocPrint(arena, "UI set to disabled (none) in {s}.\n", .{data_dir}),
            .auto => try std.fmt.allocPrint(arena, "UI set to auto in {s}.\n", .{data_dir}),
            .command => try std.fmt.allocPrint(arena, "UI set to custom command ({s}) in {s}.\n", .{ ui_cfg.command[0], data_dir }),
        };
        return .{ .code = 0, .stdout = summary };
    }

    if (std.mem.eql(u8, sub, "show")) {
        var data_override: ?[]const u8 = null;
        var json_out = false;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const a = rest[i];
            if (std.mem.eql(u8, a, "--data") and i + 1 < rest.len) {
                i += 1;
                data_override = rest[i];
            } else if (std.mem.eql(u8, a, "--json")) {
                json_out = true;
            } else {
                return .{ .code = 2, .stderr = usage };
            }
        }
        const data_dir = resolveDataDir(arena, io, env, data_override) catch {
            return .{ .code = 1, .stderr = "pleroma ui show: can't find the data folder; set PLEROMA_DATA.\n" };
        };
        const cfg = config.load(arena, io, data_dir) catch |err| {
            return .{ .code = 1, .stderr = try std.fmt.allocPrint(arena, "pleroma ui show: can't read config.json: {t}\n", .{err}) };
        };
        const ui_cfg = config.resolveUi(arena, env, cfg) catch |err| {
            return .{ .code = 1, .stderr = try std.fmt.allocPrint(arena, "pleroma ui show: invalid UI configuration ({t})\n", .{err}) };
        };
        const bundled = try findUiExe(arena, io, env, self_exe);
        const server_url: ?[]const u8 = if (store.readServerInfo(arena, io, data_dir)) |info|
            try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{info.port})
        else |_|
            null;
        const ui_url: ?[]const u8 = if (server_url != null and ui_cfg.web_dir != null)
            try std.fmt.allocPrint(arena, "{s}/ui/", .{server_url.?})
        else
            null;

        if (json_out) {
            const payload = .{
                .mode = @tagName(ui_cfg.mode),
                .command = ui_cfg.command,
                .web_dir = ui_cfg.web_dir,
                .allow_origins = ui_cfg.allow_origins,
                .rex_flavor = ui_cfg.rex_flavor,
                .open_in_rex = ui_cfg.open_in_rex,
                .bundled_ui = bundled,
                .server_url = server_url,
                .ui_url = ui_url,
            };
            const out = try std.fmt.allocPrint(arena, "{f}\n", .{std.json.fmt(payload, .{})});
            return .{ .code = 0, .stdout = out };
        }

        var aw: std.Io.Writer.Allocating = .init(arena);
        const w = &aw.writer;
        try w.print("mode:         {s}\n", .{@tagName(ui_cfg.mode)});
        if (ui_cfg.command.len > 0) {
            try w.print("command:      {s}\n", .{try std.mem.join(arena, " ", ui_cfg.command)});
        }
        try w.print("open_in_rex:  {}\n", .{ui_cfg.open_in_rex});
        if (ui_cfg.web_dir) |wd| try w.print("web_dir:      {s}\n", .{wd});
        if (ui_cfg.allow_origins.len > 0) {
            try w.print("allow_origins:{s}\n", .{try std.fmt.allocPrint(arena, " {s}", .{try std.mem.join(arena, ", ", ui_cfg.allow_origins)})});
        }
        if (ui_cfg.rex_flavor) |rf| try w.print("rex_flavor:   {s}\n", .{rf});
        if (bundled) |b| {
            try w.print("bundled_ui:   {s}\n", .{b});
        } else {
            try w.print("bundled_ui:   not installed (optional)\n", .{});
        }
        if (server_url) |u| {
            try w.print("server_url:   {s}\n", .{u});
            if (ui_url) |uu| try w.print("ui_url:       {s}\n", .{uu});
        } else {
            try w.writeAll("server_url:   not running\n");
        }
        return .{ .code = 0, .stdout = aw.written() };
    }

    if (std.mem.eql(u8, sub, "reset")) {
        var data_override: ?[]const u8 = null;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const a = rest[i];
            if (std.mem.eql(u8, a, "--data") and i + 1 < rest.len) {
                i += 1;
                data_override = rest[i];
            } else {
                return .{ .code = 2, .stderr = usage };
            }
        }
        const data_dir = resolveDataDir(arena, io, env, data_override) catch {
            return .{ .code = 1, .stderr = "pleroma ui reset: can't find the data folder; set PLEROMA_DATA.\n" };
        };
        var cfg = config.load(arena, io, data_dir) catch |err| {
            return .{ .code = 1, .stderr = try std.fmt.allocPrint(arena, "pleroma ui reset: can't read config.json: {t}\n", .{err}) };
        };
        config.resetUi(&cfg);
        try config.save(arena, io, data_dir, cfg);
        return .{ .code = 0, .stdout = try std.fmt.allocPrint(arena, "Reset UI configuration to default (auto) in {s}.\n", .{data_dir}) };
    }

    return .{ .code = 2, .stderr = usage };
}

fn resolveDataDir(arena: Allocator, io: std.Io, env: *const Map, override: ?[]const u8) ![]const u8 {
    const raw = override orelse try paths.dataDir(arena, env);
    return paths.absolute(arena, io, raw) catch raw;
}

fn writeStdout(io: std.Io, text: []const u8) void {
    var buf: [1024]u8 = undefined;
    var stdout = rt.stdout().writerStreaming(io, &buf);
    stdout.interface.writeAll(text) catch {};
    stdout.interface.flush() catch {};
}

fn toggleCli(gpa: Allocator, arena: Allocator, args: []const []const u8, usage_out: *std.Io.Writer) !u8 {
    _ = gpa;
    var session: ?[]const u8 = null;
    var title: ?[]const u8 = null;
    var data_flag: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--session") and i + 1 < args.len) {
            i += 1;
            session = args[i];
        } else if (std.mem.eql(u8, a, "--title") and i + 1 < args.len) {
            i += 1;
            title = args[i];
        } else if (std.mem.eql(u8, a, "--data") and i + 1 < args.len) {
            i += 1;
            data_flag = args[i];
        } else {
            usage_out.writeAll(usage) catch {};
            return 2;
        }
    }

    const io = rt.io();
    const env = rt.env();
    const self_exe = try std.process.executablePathAlloc(io, arena);
    const data_opt = toggle.dataFolder(env, data_flag);
    const ui_argv = try toggle.uiArgv(arena, data_opt, self_exe);

    var flavor: ?[]const u8 = null;
    var options_json: ?std.json.Value = null;
    if (resolveDataDir(arena, io, env, data_opt)) |data_dir| {
        const cfg = config.loadBestEffort(arena, io, data_dir);
        if (config.resolveUi(arena, env, cfg)) |ui_cfg| {
            if (ui_cfg.rex_flavor != null or ui_cfg.rex_options != null) {
                flavor = ui_cfg.rex_flavor;
                if (ui_cfg.rex_options) |raw_opts| {
                    const want_ticket = config.uiJsonUsesPlaceholder(raw_opts, "{ui_url}");
                    const vars = try buildUiExpandVars(arena, io, data_dir, self_exe, ui_cfg, want_ticket);
                    options_json = try config.expandUiJsonValue(arena, raw_opts, vars);
                }
            }
        } else |_| {}
    } else |_| {}

    var pr: run.ProcessRunner = .{};
    var cli_rex: toggle.CliToggleRex = .{
        .runner = pr.runner(),
        .rex_path = try paths.rexPath(arena, env),
        .flavor = flavor,
        .options_json = options_json,
    };
    const out = toggle.toggle(arena, cli_rex.rex(), .{
        .session = session,
        .title = title,
        .ui_argv = ui_argv,
        .flavor = flavor,
        .options_json = options_json,
    });
    if (!out.changed) {
        std.debug.print("{s}\n", .{out.message});
        if (out.detail.len > 0) std.debug.print("{s}\n", .{out.detail});
        return 1;
    }
    var buf: [512]u8 = undefined;
    var stdout = rt.stdout().writerStreaming(io, &buf);
    stdout.interface.print("{s}\n", .{out.message}) catch {};
    if (out.detail.len > 0) stdout.interface.print("{s}\n", .{out.detail}) catch {};
    stdout.interface.flush() catch {};
    return 0;
}
