//! pleroma serve [--port N]: the Pleroma server. It runs the Hub behind the
//! HTTP API on 127.0.0.1 until Ctrl+C, Ctrl+Break or POST /v1/shutdown, then
//! stops cleanly. See "Task 7" and "Reference: the data folder" in the P2 plan.
//!
//! Exit codes: 0 after a clean stop, 3 when another server holds the data
//! folder, 4 for a corrupt or newer events.jsonl, 70 after a fatal error
//! (the event log can't be written, or the HTTP server stopped by itself).

const std = @import("std");
const platform = @import("../platform.zig");
const rt = @import("../rt.zig");
const paths = @import("../paths.zig");
const config = @import("../config.zig");
const abraxas = @import("../abraxas.zig");
const log = @import("../log.zig");
const http = @import("../net/http.zig");
const identity = @import("../core/identity.zig");
const event = @import("../core/event.zig");
const state_mod = @import("../core/state.zig");
const hub_mod = @import("hub.zig");
const store_mod = @import("store.zig");
const sinks = @import("sinks.zig");
const verify = @import("verify.zig");
const api_mod = @import("api.zig");
const clock = @import("clock.zig");
const rex_stack = @import("../rex/stack.zig");
const sink_mod = @import("../rex/sink.zig");
const agent_stack = @import("../agents/stack.zig");
const qrng = @import("../kamea/qrng.zig");
const types = @import("../kamea/types.zig");
const billing = @import("../billing/module.zig");
const approvals = @import("../approvals/runner.zig");
const run_mod = @import("../rex/run.zig");

const Allocator = std.mem.Allocator;
const Log = log.Log;
const Store = store_mod.Store;

pub const version = @import("../main.zig").version;

const usage = "usage: pleroma serve [--port N] [--data D]\n";

/// Exit codes.
const exit_ok = 0;
const exit_usage = 2;
pub const exit_already_running = 3;
const exit_bad_log = 4;
const exit_fatal = 70;

/// How often the main thread checks for a reason to stop.
const poll_ms = 100;

/// pleroma serve [--port N] [--data D]. --data overrides PLEROMA_DATA for everything serve opens.
/// Runs until Ctrl+C or Ctrl+Break, then stops cleanly.
pub fn cli(gpa: Allocator, args: []const []const u8) !u8 {
    var port: u16 = 0;
    var data: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--port") and i + 1 < args.len) {
            i += 1;
            port = std.fmt.parseInt(u16, args[i], 10) catch return usageError();
            continue;
        }
        if (std.mem.eql(u8, args[i], "--data") and i + 1 < args.len) {
            i += 1;
            data = args[i];
            continue;
        }
        return usageError();
    }

    const io = rt.io();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    // Absolute, so the agent tabs (which start in Rex's folder) never get a relative PLEROMA_DATA.
    const given = data orelse try paths.dataDir(arena_state.allocator(), rt.env());
    const root = paths.absolute(arena_state.allocator(), io, given) catch |err| {
        std.debug.print("pleroma serve: can't find the data folder {s}: {t}\n", .{ given, err });
        return err;
    };

    // 1. The data folder and pleroma.log. Store.open creates the rest of the layout.
    var file_log = blk: {
        var dir = std.Io.Dir.cwd().createDirPathOpen(io, root, .{}) catch |err| {
            std.debug.print("pleroma serve: can't create the data folder {s}: {t}\n", .{ root, err });
            return err;
        };
        defer dir.close(io);
        break :blk log.FileLog.open(io, dir, "pleroma.log") catch |err| {
            std.debug.print("pleroma serve: can't open {s}{c}pleroma.log: {t}\n", .{ root, std.fs.path.sep, err });
            return err;
        };
    };
    defer file_log.close();
    const logger = file_log.log();
    return run(gpa, root, port, logger) catch |err| {
        logger.write(.err, "serve failed: {t}", .{err});
        return err;
    };
}

fn usageError() u8 {
    std.debug.print("{s}", .{usage});
    return exit_usage;
}

/// Steps 2-8 of the start-up order. Teardown is by defer, so it runs in the
/// plan's order on every path: remove server.json, stop HTTP, stop the hub,
/// close the store. A clean stop first puts the Aeons to sleep (sleepAeons).
fn run(gpa: Allocator, root: []const u8, port: u16, logger: Log) !u8 {
    const io = rt.io();

    // 2. The store: the lock, then the replayed log.
    var st = state_mod.State.init(gpa);
    defer st.deinit();
    var diag: store_mod.OpenDiag = .{};
    var store = Store.open(gpa, io, root, &st, &diag) catch |err| switch (err) {
        error.AlreadyRunning => {
            std.debug.print("pleroma serve: already running (see {s}{c}server.json)\n", .{ root, std.fs.path.sep });
            logger.write(.warn, "start refused: another server holds the data folder", .{});
            return exit_already_running;
        },
        error.CorruptLog, error.NewerLog => {
            const what = if (err == error.CorruptLog) "is corrupt" else "was written by a newer Pleroma";
            const line = diag.bad_line orelse 0;
            std.debug.print("pleroma serve: events.jsonl line {d} {s}; events.jsonl was left as it is\n", .{ line, what });
            logger.write(.err, "start refused: events.jsonl line {d} {s}; the file was left as it is", .{ line, what });
            return exit_bad_log;
        },
        else => |e| return e,
    };
    defer store.close();
    // A killed server leaves its server.json behind; nobody should find it now.
    store.removeServerInfo();
    logger.write(.info, "serve {s} starting: {d} log lines, data in {s}", .{ version, diag.lines, root });
    if (diag.truncated_bytes > 0) logger.write(.warn, "cut a torn last line from events.jsonl ({d} bytes)", .{diag.truncated_bytes});
    if (diag.added_newline) logger.write(.warn, "added the missing final newline to events.jsonl", .{});

    // 2b. The Kamea's entropy: the ANU pool, now that the lock makes this the
    // only writer of qrng-pool.bin. Declared before the hub, so it never moves
    // and is torn down after hub.stop(). Nothing here blocks or fails start-up.
    var key_arena = std.heap.ArenaAllocator.init(gpa);
    defer key_arena.deinit();
    const key: qrng.Key = qrng.resolveKey(key_arena.allocator(), rt.env(), root) catch |err| blk: {
        logger.write(.warn, "qrng: can't read the key: {t}; draws come from the OS", .{err});
        break :blk .{ .value = null, .source = .none };
    };
    defer if (key.value) |v| std.crypto.secureZero(u8, @constCast(v));
    const network = qrng.networkEnabled(rt.env()) and key.value != null;
    var anu: qrng.AnuSource = .{ .key = key.value orelse "" };
    var pool: qrng.Pool = undefined;
    var pool_ok = true;
    pool = qrng.Pool.init(gpa, root, .{ .network = network, .key_source = key.source, .log = logger }) catch |err| blk: {
        logger.write(.warn, "qrng: the pool can't open: {t}; draws come from the OS", .{err});
        pool_ok = false;
        break :blk undefined;
    };
    defer if (pool_ok) pool.deinit();
    const entropy: types.Entropy = if (pool_ok) pool.entropy() else qrng.osEntropy();
    logger.write(.info, "qrng: key {s}, network {s}, pool {s}", .{
        switch (key.source) {
            .env => "present (env)",
            .file => "present (file)",
            .none => "missing: os_fallback",
        },
        if (network) "on" else "off",
        if (pool_ok) "open" else "unavailable",
    });
    if (pool_ok and network) pool.startRefill(anu.source()) catch |err| logger.write(.warn, "qrng: the refill task can't start: {t}", .{err});

    // 3. The hub, over a CSPRNG seeded with SHA-256(OS seed ‖ 32 pool bytes when
    // they are quantum), so the admin token and every launch token come from it.
    comptime std.debug.assert(std.Random.DefaultCsprng.secret_seed_length == std.crypto.hash.sha2.Sha256.digest_length);
    var seed: [std.Random.DefaultCsprng.secret_seed_length]u8 = undefined;
    io.randomSecure(&seed) catch |err| {
        std.debug.print("pleroma serve: the OS gave no randomness: {t}\n", .{err});
        return err;
    };
    var quantum_seed: [32]u8 = undefined;
    const seed_provenance = entropy.draw(&quantum_seed);
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    sha.update(&seed);
    if (seed_provenance == .anu_qrng) sha.update(&quantum_seed);
    sha.final(&seed);
    std.crypto.secureZero(u8, &quantum_seed);
    var csprng = std.Random.DefaultCsprng.init(seed);
    std.crypto.secureZero(u8, &seed);
    logger.write(.info, "csprng seed: {s}", .{if (seed_provenance == .anu_qrng) "os and anu_qrng" else "os_fallback"});
    const random = csprng.random();
    var hub = hub_mod.Hub.init(gpa, &st, storeAppender(&store), clock.clock(), random, logger, .{ .quantum = entropy }, diag.last_ts);
    defer hub.deinit();

    // 3b. The API billing module, made even when it is off, so pleroma api-billing on and a
    // reload take effect without a restart. It never moves; its deinit runs before the hub's.
    var billing_module = billing.Module.init(gpa, io, rt.env(), root, &hub, logger, null);
    defer billing_module.deinit();

    // 4. The sinks, in the plan's order.
    var launch_sink: sinks.LaunchFileSink = .{ .store = &store, .log = logger };
    var codex_sink: sinks.CodexSink = .{ .store = &store, .log = logger };
    var seal_sink: sinks.SealSink = .{ .store = &store, .log = logger, .codex = &codex_sink };
    var log_sink: sinks.LogSink = .{ .log = logger };
    try hub.addSink(launch_sink.sink());
    try hub.addSink(codex_sink.sink());
    try hub.addSink(seal_sink.sink());
    try hub.addSink(log_sink.sink());

    // 4b. The verify runner: on even with Rex off, as it needs no Rex. Declared before the Rex
    // stack and the agents, so its stop runs before theirs and its deinit after hub.stop().
    const shared = try std.fs.path.join(gpa, &.{ root, "shared" });
    defer gpa.free(shared);
    var verify_runner: verify.VerifyRunner = undefined;
    try verify_runner.init(gpa, &hub, rt.env(), shared, logger);
    defer verify_runner.deinit();
    try hub.addSink(verify_runner.sink());

    // 4c. The approval runner, made even when approvals is off (like the billing module), so
    // turning it on needs no restart. Making it runs nothing. Its deinit runs after hub.stop().
    var approval_process: run_mod.ProcessRunner = .{};
    var approval_runner: approvals.ApprovalRunner = undefined;
    try approval_runner.init(gpa, &hub, approval_process.runner(), rt.env(), root, shared, logger);
    defer approval_runner.deinit();
    try hub.addSink(approval_runner.sink());

    // P3: Rex, after P2's sinks so a launch file exists before any tab opens.
    // Torn down after hub.stop() (declared earlier, so its defer runs later).
    const rex_on = rex_stack.enabled(rt.env());
    var stack: rex_stack.Stack = undefined;
    if (rex_on) {
        try stack.init(gpa, &hub, rt.env(), root, logger);
    }
    // Right after a successful init, so a failed register still frees the stack.
    defer if (rex_on) stack.deinit();
    if (rex_on) {
        try stack.register();
        logger.write(.info, "rex: on ({s})", .{stack.rex_path});
    } else logger.write(.info, "rex: off (PLEROMA_NO_REX)", .{});

    // P4: agents, after the Rex sink, only with Rex on and PLEROMA_NO_AGENTS unset (call 15).
    // Declared after the Rex stack, so its stop and deinit run first.
    const agents_on = rex_on and agent_stack.enabled(rt.env());
    var agents: agent_stack.AgentStack = undefined;
    if (agents_on) try agents.init(gpa, &hub, &stack.sink, rt.env(), root, logger);
    if (agents_on) agents.setBilling(&billing_module);
    defer if (agents_on) agents.deinit();
    if (agents_on) {
        try agents.register(&hub);
        logger.write(.info, "agents: on (claude {s}, pleroma {s})", .{ agents.exes.claude, agents.exes.pleroma });
    } else logger.write(.info, "agents: off", .{});

    // 5. The admin token, opt-in UI hosting config, then listen.
    var ui_arena = std.heap.ArenaAllocator.init(gpa);
    defer ui_arena.deinit();
    const ui_cfg = config.resolveUi(ui_arena.allocator(), rt.env(), config.loadBestEffort(ui_arena.allocator(), io, root)) catch |err| blk: {
        logger.write(.warn, "ui: invalid UI configuration ({t}); using defaults", .{err});
        break :blk config.UiConfig{};
    };
    if (ui_cfg.web_dir) |wd| {
        logger.write(.info, "ui: serving static web_dir {s} at /ui/", .{wd});
    }
    if (ui_cfg.allow_origins.len > 0) {
        logger.write(.info, "ui: CORS allow_origins enabled ({d})", .{ui_cfg.allow_origins.len});
    }
    var admin_token = identity.mint(random);
    defer std.crypto.secureZero(u8, &admin_token);
    const pid = platform.currentPid();
    var server = http.Server.init(gpa, .{ .port = port, .log = logger });
    defer server.deinit();
    var api: api_mod.Api = .{
        .hub = &hub,
        .admin_hash = identity.hash(&admin_token),
        .abraxas_hash = abraxas.loadHash(io, root),
        .port = 0,
        .log = logger,
        .version = version,
        .pid = pid,
        .jumper = if (rex_on) stack.jumper() else .{},
        .preflight = if (agents_on) agents.preflight() else .{},
        .data_dir = root,
        .env = rt.env(),
        .web_dir = ui_cfg.web_dir,
        .allow_origins = ui_cfg.allow_origins,
        .billing = &billing_module,
    };
    try api.register(&server);
    const bound = server.listen() catch |err| {
        std.debug.print("pleroma serve: can't listen on 127.0.0.1:{d}: {t}\n", .{ port, err });
        return err;
    };

    // 6. Port, hub, HTTP, and only then server.json, so no client finds a server that isn't ready.
    api.port = bound;
    defer hub.stop(); // safe even when start fails part-way
    try hub.start();
    // Stops before hub.stop() and after HTTP (call 16); safe even when start fails part-way.
    defer if (rex_on) stack.stop();
    if (rex_on) try stack.start();
    // The boot rule runs here, before HTTP serves (call 7). Its stop runs before the Rex stack's.
    defer if (agents_on) agents.stop();
    if (agents_on) try agents.start();
    // A verify that finished after the Rex sink stopped would have its effects dropped, so the
    // runner stops before the agents and the Rex stack, and reports nothing then.
    defer verify_runner.stop();
    try verify_runner.start();
    // Its boot rule settles the requests left running, before HTTP serves. It stops before the
    // verify runner, and before hub.stop().
    defer approval_runner.stop();
    try approval_runner.start();
    var http_ended: std.atomic.Value(bool) = .init(false);
    // Runs after HTTP stops, so no report comes after it, and before hub.stop().
    defer billing_module.flush();
    billing_module.sweepAtStart(clock.nowMs());
    var http_task = try io.concurrent(serveHttp, .{ &server, &http_ended, logger });
    defer {
        server.stop();
        http_task.await(io);
    }
    try store.writeServerInfo(.{ .port = bound, .pid = pid, .admin_token = &admin_token, .version = version, .started_ms = clock.nowMs() });
    defer store.removeServerInfo();
    logger.write(.info, "listening on 127.0.0.1:{d}, pid {d}", .{ bound, pid });
    std.debug.print("pleroma serve: listening on 127.0.0.1:{d}, data in {s}\n", .{ bound, root });

    // 7. Wait for a reason to stop.
    platform.installStopSignals(&interrupted);
    const why = waitForStop(&api, &hub, &http_ended);
    logger.write(if (why == .interrupted or why == .shutdown_requested) .info else .err, "stopping: {t}", .{why});

    // 7b. A clean stop puts the Aeons to sleep and closes their tabs, before any defer runs.
    // The Launcher stops first (waiting up to 3 s), so a tab it is opening binds while the Rex
    // sink is live.
    // The order matters: once stack.stop() has stopped the Rex sink, its drain returns at once
    // and it closes no tab, and a later wake_aeons would leave the old tab open, since a
    // sleeping Aeon's relaunch carries no tab ids. A fatal hub can't log, so it gets nothing;
    // after a crash the boot rule finds the Aeons lost.
    if (why == .interrupted or why == .shutdown_requested) {
        cleanStop(&hub, if (rex_on) &stack.sink else null, if (agents_on) &agents else null, logger);
    }

    // 8. The defers above shut down in order. The exit code comes back to main's thread.
    return switch (why) {
        .interrupted, .shutdown_requested => exit_ok,
        .fatal, .http_stopped => exit_fatal,
    };
}

/// serve's clean stop, before any defer runs.
/// The Launcher stops first and waits, up to launch_stop_ms, for an open in flight, which binds
/// while the Rex sink is still live: a tab for an Aeon still awake then closes with stop_aeons,
/// and one for an Aeon already asleep closes at its bind. An open still held up in Rex then is
/// logged at warn and left to the defers' stop. Then sleepAeons.
pub fn cleanStop(hub: *hub_mod.Hub, rex_sink: ?*sink_mod.RexSink, agents: ?*agent_stack.AgentStack, logger: Log) void {
    if (agents) |s| if (!s.stopLaunches()) logger.write(.warn, "stopping: a launch was still opening its tab after {d} ms; the Aeons sleep anyway", .{agent_stack.launch_stop_ms});
    sleepAeons(hub, rex_sink, logger);
}

/// serve's clean stop for the Aeons: a system stop_aeons (every Aeon not asleep sleeps, his
/// tab closing at once), then the hub's drain, then the Rex sink's when there is one, so the
/// close_tab effects have reached Rex, or aeon_drain_ms has passed. Call it before the Rex
/// sink stops. A refusal, an error or a drain that times out is logged at warn, and the
/// drains run anyway.
pub fn sleepAeons(hub: *hub_mod.Hub, rex_sink: ?*sink_mod.RexSink, logger: Log) void {
    var arena_state = std.heap.ArenaAllocator.init(hub.gpa);
    defer arena_state.deinit();
    if (hub.submit(arena_state.allocator(), .system, .stop_aeons)) |submitted| switch (submitted) {
        .accepted => {},
        .refused => |r| logger.write(.warn, "stop_aeons refused: {s}", .{r.message}),
    } else |err| logger.write(.warn, "stop_aeons failed: {t}", .{err});
    hub.drain();
    // pleroma down gives serve 10 s; each Rex call may take 5.
    if (rex_sink) |s| if (!s.drainFor(aeon_drain_ms)) logger.write(.warn, "stop_aeons: the Rex sink was stopping, or still had work after {d} ms", .{aeon_drain_ms});
}

/// How long serve's stop waits for the Aeons' tab closes to reach Rex.
const aeon_drain_ms = 5000;

const StopReason = enum { interrupted, shutdown_requested, fatal, http_stopped };

fn waitForStop(api: *const api_mod.Api, hub: *const hub_mod.Hub, http_ended: *const std.atomic.Value(bool)) StopReason {
    const io = rt.io();
    while (true) {
        if (interrupted.load(.acquire)) return .interrupted;
        if (api.shutdown_requested.load(.acquire)) return .shutdown_requested;
        if (hub.isFatal()) return .fatal;
        if (http_ended.load(.acquire)) return .http_stopped;
        io.sleep(.fromMilliseconds(poll_ms), .awake) catch {};
    }
}

fn serveHttp(server: *http.Server, ended: *std.atomic.Value(bool), logger: Log) void {
    defer ended.store(true, .release);
    server.serve() catch |err| logger.write(.err, "the HTTP server stopped: {t}", .{err});
}

fn storeAppender(store: *Store) hub_mod.Appender {
    return .{ .ctx = store, .appendFn = struct {
        fn append(ctx: ?*anyopaque, scratch: Allocator, lines: []const event.Line) anyerror!void {
            const s: *Store = @ptrCast(@alignCast(ctx.?));
            return s.append(scratch, lines);
        }
    }.append };
}

/// Set by the console/signal handler; the main thread acts on it.
var interrupted: std.atomic.Value(bool) = .init(false);
