//! What serve owns when agents are on (P4 Task 8): the Launcher and the Preflight, built from
//! the environment (call 6), and (A3a) the ReviewPacker. serve runs it only when Rex is on and PLEROMA_NO_AGENTS isn't "1"
//! (call 15). Its stop raises the Rex sink's stop flag too, so an openAgentTab in flight gives
//! up at its next check instead of making more 5 s Rex calls.

const std = @import("std");
const paths = @import("../paths.zig");
const config = @import("../config.zig");
const rt = @import("../rt.zig");
const log = @import("../log.zig");
const hub_mod = @import("../server/hub.zig");
const api = @import("../server/api.zig");
const run = @import("../rex/run.zig");
const sink_mod = @import("../rex/sink.zig");
const launcher_mod = @import("launcher.zig");
const preflight_mod = @import("preflight.zig");
const recipe = @import("recipe.zig");
const configs = @import("configs.zig");
const billing = @import("../billing/module.zig");
const git_mod = @import("git.zig");
const review = @import("review.zig");

const Allocator = std.mem.Allocator;
const Map = std.process.Environ.Map;
const Hub = hub_mod.Hub;
const Log = log.Log;

/// False when PLEROMA_NO_AGENTS is "1" (call 15).
pub fn enabled(env: *const Map) bool {
    const v = env.get("PLEROMA_NO_AGENTS") orelse return true;
    return !std.mem.eql(u8, v, "1");
}

/// PLEROMA_ARCHON_ARGV as a list, or null when unset or empty; error.BadArchonArgv unless it
/// is a JSON array of strings with at least one element.
pub fn archonArgv(arena: Allocator, env: *const Map) error{ BadArchonArgv, OutOfMemory }!?[]const []const u8 {
    const v = env.get("PLEROMA_ARCHON_ARGV") orelse return null;
    if (v.len == 0) return null;
    const argv = std.json.parseFromSliceLeaky([]const []const u8, arena, v, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadArchonArgv,
    };
    if (argv.len == 0) return error.BadArchonArgv;
    return argv;
}

/// The exe paths: PLEROMA_EXE or this exe; claude, agy, and git via env -> config.json -> PATH -> OS default.
pub fn exesFromEnv(arena: Allocator, env: *const Map) !recipe.Exes {
    return exesFromEnvWithConfig(arena, env, .{});
}

pub fn exesFromEnvWithConfig(arena: Allocator, env: *const Map, cfg: config.Config) !recipe.Exes {
    const io = rt.io();
    const pleroma = if (nonEmpty(env, "PLEROMA_EXE")) |p| try arena.dupe(u8, p) else blk: {
        const self_path = try std.process.executablePathAlloc(io, arena);
        break :blk self_path[0..self_path.len];
    };
    const claude = paths.claudePath(arena, io, env, cfg.claude) catch |err| blk: {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        break :blk try arena.dupe(u8, "claude");
    };
    const agy = paths.agyPath(arena, io, env, cfg.agy) catch |err| blk: {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        break :blk try arena.dupe(u8, "agy");
    };
    const git = try paths.gitPath(arena, io, env);
    return .{ .pleroma = pleroma, .claude = claude, .agy = agy, .git = git };
}

/// How long serve's clean stop waits for an open in flight. With the Aeons' 5 s Rex drain it
/// stays under the 10 s pleroma down gives serve.
pub const launch_stop_ms = 3000;

pub const AgentStack = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    rex_sink: *sink_mod.RexSink,
    exes: recipe.Exes,
    runner: run.ProcessRunner = .{},
    /// git's own runner: a diff can be large, so its output cap is 64 MiB.
    git_runner: run.ProcessRunner = .{ .max_output = 64 << 20 },
    preflight_impl: preflight_mod.Preflight,
    launcher: launcher_mod.Launcher,
    /// Writes each review packet and makes Horos's home.
    packer: review.ReviewPacker,

    /// In place: the parts point at each other.
    pub fn init(self: *AgentStack, gpa: Allocator, hub: *Hub, rex_sink: *sink_mod.RexSink, env: *const Map, data: []const u8, logger: Log) !void {
        self.* = .{
            .gpa = gpa,
            .arena = .init(gpa),
            .rex_sink = rex_sink,
            .exes = undefined,
            .preflight_impl = undefined,
            .launcher = undefined,
            .packer = undefined,
        };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        const cfg = config.loadBestEffort(a, rt.io(), data);
        self.exes = try exesFromEnvWithConfig(a, env, cfg);
        // Call 5: every hook command quotes this path, so one it can't hold fails every launch.
        // Agents stay on; the log says why.
        if (configs.hookCommand(a, configs.agy_shell, self.exes.pleroma, &.{})) |_| {} else |err| switch (err) {
            error.UnsafePath => logger.write(.warn, "agents: the exe path {s} can't go in a hook command, so every launch will fail", .{self.exes.pleroma}),
            error.OutOfMemory => return error.OutOfMemory,
        }
        const archon_argv = try archonArgv(a, env);
        const homes = try preflight_mod.homesFromEnv(a, env);
        self.preflight_impl = preflight_mod.Preflight.init(gpa, homes, try a.dupe(u8, data), self.exes.agy, self.runner.runner(), logger);
        self.preflight_impl.env = env;
        self.preflight_impl.git = self.git();
        self.preflight_impl.skip_skill = archon_argv != null;
        errdefer self.preflight_impl.deinit();
        self.launcher = try launcher_mod.Launcher.init(gpa, hub, launcher_mod.rexOpener(rex_sink), self.exes, data, logger, .{ .archon_argv = archon_argv, .env = env });
        errdefer self.launcher.deinit();
        try self.packer.init(gpa, hub, self.git(), &self.preflight_impl, try std.fs.path.join(a, &.{ data, "shared" }), logger);
    }

    /// The Launcher's sink, after the Rex sink, then the packer's. Call before hub.start().
    pub fn register(self: *AgentStack, hub: *Hub) !void {
        try hub.addSink(self.launcher.sink());
        try hub.addSink(self.packer.sink());
    }

    /// Wires serve's billing module into the Preflight's API checks. m must outlive the stack.
    pub fn setBilling(self: *AgentStack, m: *billing.Module) void {
        self.preflight_impl.billing = m;
    }

    /// git, through its own runner (30 s per call).
    pub fn git(self: *AgentStack) git_mod.Git {
        return .{ .runner = self.git_runner.runner(), .exe = self.exes.git };
    }

    pub fn preflight(self: *AgentStack) api.Preflight {
        return self.preflight_impl.api();
    }

    /// The Launcher's start (the boot rule, call 7), the packer's (its boot rule: a packet left
    /// packing), then the Preflight's refresher. serve calls it after the Rex stack starts and
    /// before HTTP serves.
    pub fn start(self: *AgentStack) !void {
        try self.launcher.start();
        try self.packer.start();
        try self.preflight_impl.start();
    }

    /// serve's clean stop, before the Aeons sleep: stops the Launcher and waits up to
    /// launch_stop_ms for its open in flight, with the Rex sink still live, so that tab binds and
    /// can be closed. False when the open was still in flight then (a hung Rex): stop joins it
    /// later, and is still safe after it.
    pub fn stopLaunches(self: *AgentStack) bool {
        // No packet_written after this: one could create or relaunch Horos once the Aeons sleep,
        // with a launch the stopped Launcher drops. The next start's boot rule writes it again.
        self.packer.requestStop();
        return self.launcher.stopFor(launch_stop_ms);
    }

    /// Raises the packer's, the Launcher's, the Preflight's and the Rex sink's stop flags first,
    /// so an openAgentTab in flight gives up at its next check; then joins the packer (its job in
    /// flight may be in a git call, and uses the Preflight), the Launcher and the refresher. Safe
    /// to call twice.
    pub fn stop(self: *AgentStack) void {
        self.packer.requestStop();
        self.launcher.requestStop();
        self.preflight_impl.requestStop();
        self.rex_sink.requestStop();
        self.packer.stop();
        self.launcher.stop();
        self.preflight_impl.stop();
    }

    /// After stop.
    pub fn deinit(self: *AgentStack) void {
        self.packer.deinit();
        self.launcher.deinit();
        self.preflight_impl.deinit();
        self.arena.deinit();
    }
};

fn nonEmpty(env: *const Map, key: []const u8) ?[]const u8 {
    const v = env.get(key) orelse return null;
    return if (v.len == 0) null else v;
}
