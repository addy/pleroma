//! Test support for the server and client tests: an in-memory appender, a
//! recording sink, a manual clock, a running API server on port 0, and helpers
//! that run the built exe (serve, and any command) on a data folder of their own.

const std = @import("std");
const rt = @import("../rt.zig");
const core = @import("../core/core.zig");
const event = @import("../core/event.zig");
const identity = @import("../core/identity.zig");
const state_mod = @import("../core/state.zig");
const http = @import("../net/http.zig");
const log = @import("../log.zig");
const hub_mod = @import("hub.zig");
const api_mod = @import("api.zig");
const store = @import("store.zig");
const types = @import("../kamea/types.zig");
const billing = @import("../billing/module.zig");

const Allocator = std.mem.Allocator;
const gpa = std.testing.allocator;

pub const t0: i64 = 1795802460000;

/// Horos's home, as serve's preflight gives it for a missing Horos.
pub const horos_home = "C:\\Users\\u\\projects\\pleroma-aeons\\horos";

pub const RecordingAppender = struct {
    lines: std.ArrayList([]u8) = .empty,
    fail_on: ?usize = null,
    calls: usize = 0,

    pub fn appender(self: *RecordingAppender) hub_mod.Appender {
        return .{ .ctx = self, .appendFn = append };
    }

    fn append(ctx: ?*anyopaque, scratch: Allocator, lines: []const event.Line) anyerror!void {
        const self: *RecordingAppender = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        if (self.fail_on) |n| if (self.calls >= n) return error.NoSpaceLeft;
        for (lines) |l| try self.lines.append(gpa, try gpa.dupe(u8, try event.encode(scratch, l)));
    }

    pub fn deinit(self: *RecordingAppender) void {
        for (self.lines.items) |l| gpa.free(l);
        self.lines.deinit(gpa);
    }
};

/// Records effect tags, and the latest launch token per agent.
pub const RecordingSink = struct {
    mutex: std.Io.Mutex = .init,
    tags: std.ArrayList(std.meta.Tag(core.Effect)) = .empty,
    tokens: std.StringHashMapUnmanaged([identity.token_len]u8) = .empty,

    pub fn sink(self: *RecordingSink) hub_mod.Sink {
        return .{ .ctx = self, .run = run };
    }

    fn run(ctx: ?*anyopaque, hub: *hub_mod.Hub, effect: core.Effect) void {
        _ = hub;
        const self: *RecordingSink = @ptrCast(@alignCast(ctx.?));
        const io = rt.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.tags.append(gpa, effect) catch @panic("oom");
        if (effect == .launch) {
            const gop = self.tokens.getOrPut(gpa, effect.launch.agent) catch @panic("oom");
            if (!gop.found_existing) gop.key_ptr.* = gpa.dupe(u8, effect.launch.agent) catch @panic("oom");
            gop.value_ptr.* = effect.launch.token;
        }
    }

    /// The latest launch token for agent_id. Call after hub.drain().
    pub fn token(self: *RecordingSink, agent_id: []const u8) [identity.token_len]u8 {
        return self.tokens.get(agent_id) orelse std.debug.panic("no launch token for {s}", .{agent_id});
    }

    pub fn deinit(self: *RecordingSink) void {
        var it = self.tokens.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        self.tokens.deinit(gpa);
        self.tags.deinit(gpa);
    }
};

pub const ManualClock = struct {
    now: std.atomic.Value(i64) = .init(t0),

    pub fn clock(self: *ManualClock) hub_mod.Clock {
        return .{ .ctx = self, .nowFn = read };
    }

    fn read(ctx: ?*anyopaque) i64 {
        const self: *ManualClock = @ptrCast(@alignCast(ctx.?));
        return self.now.load(.acquire);
    }
};

const ServeFuture = std.Io.Future(@typeInfo(@TypeOf(http.Server.serve)).@"fn".return_type.?);

/// A Hub behind a real http.Server on 127.0.0.1, port 0. Initialise in place.
pub const TestServer = struct {
    st: state_mod.State,
    appender: RecordingAppender = .{},
    sink: RecordingSink = .{},
    clock: ManualClock = .{},
    prng: std.Random.DefaultPrng,
    mlog: log.MemoryLog,
    hub: hub_mod.Hub = undefined,
    server: http.Server,
    api: api_mod.Api = undefined,
    admin_token: [identity.token_len]u8,
    port: u16 = 0,
    task: ?ServeFuture = null,
    /// The billing module, made only when StartOptions.billing_data is set; api.billing points at it.
    billing_module: billing.Module = undefined,
    /// The module's environment: empty, so an ambient PLEROMA_API_BILLING can't reach a test.
    billing_env: std.process.Environ.Map = undefined,
    billing_on: bool = false,

    pub fn start(self: *TestServer) !void {
        return self.startWith(&.{});
    }

    /// As start, with extra sinks registered after the RecordingSink and before hub.start().
    pub fn startWith(self: *TestServer, sinks: []const hub_mod.Sink) !void {
        return self.startOpts(.{ .sinks = sinks });
    }

    /// quantum null (the default) keeps the Kamea off, as before it existed; a test
    /// passes a FixedEntropy's entropy() to turn it on. It must outlive the server.
    /// billing_data, when set, is a data folder (absolute, outliving the server) that a
    /// billing.Module reads its config.json and api-spend.json from, with offset -360.
    pub const StartOptions = struct {
        sinks: []const hub_mod.Sink = &.{},
        quantum: ?types.Entropy = null,
        web_dir: ?[]const u8 = null,
        allow_origins: []const []const u8 = &.{},
        billing_data: ?[]const u8 = null,
    };

    pub fn startOpts(self: *TestServer, o: StartOptions) !void {
        const sinks = o.sinks;
        self.* = .{
            .st = state_mod.State.init(gpa),
            .prng = .init(42),
            .mlog = .init(gpa),
            .server = http.Server.init(gpa, .{}),
            .admin_token = undefined,
        };
        self.admin_token = identity.mint(self.prng.random());
        self.hub = hub_mod.Hub.init(gpa, &self.st, self.appender.appender(), self.clock.clock(), self.prng.random(), self.mlog.log(), .{ .tick_ms = 0, .quantum = o.quantum }, 0);
        try self.hub.addSink(self.sink.sink());
        for (sinks) |s| try self.hub.addSink(s);
        try self.hub.start();
        self.api = .{
            .hub = &self.hub,
            .admin_hash = identity.hash(&self.admin_token),
            .port = 0,
            .log = self.mlog.log(),
            .utc_offset_min = -360,
            .version = "0.0.0",
            .pid = 4242,
            .keepalive_ms = 200,
            .web_dir = o.web_dir,
            .allow_origins = o.allow_origins,
        };
        if (o.billing_data) |data| {
            self.billing_env = std.process.Environ.Map.init(gpa);
            self.billing_module = billing.Module.init(gpa, rt.io(), &self.billing_env, data, &self.hub, self.mlog.log(), -360);
            self.billing_on = true;
            self.api.billing = &self.billing_module;
        }
        try self.api.register(&self.server);
        self.port = try self.server.listen();
        self.api.port = self.port;
        self.task = try rt.io().concurrent(http.Server.serve, .{&self.server});
    }

    pub fn stop(self: *TestServer) void {
        if (self.task) |*t| {
            self.server.stop();
            t.await(rt.io()) catch |err| std.debug.panic("serve returned {t}", .{err});
        }
        self.server.deinit();
        if (self.billing_on) {
            self.billing_module.deinit();
            self.billing_env.deinit();
            self.billing_on = false;
        }
        self.hub.stop();
        self.hub.deinit();
        self.sink.deinit();
        self.appender.deinit();
        self.mlog.deinit();
        self.st.deinit();
    }

    pub const Reply = struct { status: u16, body: []const u8 };

    /// One request; extra holds "Name: value" header lines. The body lives in arena.
    pub fn request(self: *TestServer, arena: Allocator, method: std.http.Method, path: []const u8, token: ?[]const u8, agent: ?[]const u8, extra: []const std.http.Header, body: ?[]const u8) !Reply {
        var client: std.http.Client = .{ .allocator = gpa, .io = rt.io() };
        defer client.deinit();
        const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}{s}", .{ self.port, path });
        var headers: std.ArrayList(std.http.Header) = .empty;
        if (token) |t| try headers.append(arena, .{ .name = "Authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{t}) });
        if (agent) |id| try headers.append(arena, .{ .name = "X-Pleroma-Agent", .value = id });
        try headers.appendSlice(arena, extra);
        var out: std.Io.Writer.Allocating = .init(arena);
        const res = try client.fetch(.{
            .location = .{ .url = url },
            .method = method,
            .payload = body,
            .extra_headers = headers.items,
            .response_writer = &out.writer,
            .keep_alive = false,
        });
        return .{ .status = @backingInt(res.status), .body = out.written() };
    }

    /// As the user, with the admin token.
    pub fn user(self: *TestServer, arena: Allocator, method: std.http.Method, path: []const u8, body: ?[]const u8) !Reply {
        return self.request(arena, method, path, &self.admin_token, null, &.{}, body);
    }

    /// As an agent, with its latest launch token.
    pub fn as(self: *TestServer, arena: Allocator, agent_id: []const u8, method: std.http.Method, path: []const u8, body: ?[]const u8) !Reply {
        self.hub.drain();
        const tok = self.sink.token(agent_id);
        return self.request(arena, method, path, &tok, agent_id, &.{}, body);
    }

    /// Submits straight to the hub and expects acceptance.
    pub fn ok(self: *TestServer, caller: @import("../core/routing.zig").Caller, cmd: core.Command) !void {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        switch (try self.hub.submit(arena_state.allocator(), caller, cmd)) {
            .accepted => {},
            .refused => |r| {
                std.debug.print("refused {t}: {s}\n", .{ r.code, r.message });
                return error.TestUnexpectedResult;
            },
        }
        self.hub.drain();
    }

    /// Sabaoth with fix-auth (claude, working) and tests (claude).
    pub fn world(self: *TestServer) !void {
        try self.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "ship the login redesign", .cwd = "C:\\w" } });
        try self.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "fix-auth", .agent = .claude } });
        try self.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "tests", .agent = .claude } });
        try self.ok(.system, .{ .program_status = .{ .agent = "sabaoth/fix-auth", .status = .{ .state = .working } } });
    }

    /// Creates and launches Horos, standing in for serve's preflight (which a
    /// TestServer doesn't have) by giving his home as cwd.
    pub fn horos(self: *TestServer) !void {
        try self.ok(.user, .{ .wake_aeon = .{ .aeon = "horos", .cwd = horos_home } });
    }

    /// Writes <dir>/server.json pointing at this server, as serve would.
    pub fn writeServerJson(self: *TestServer, dir: std.Io.Dir) !void {
        var buf: [256]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "{{\"port\":{d},\"pid\":4242,\"admin_token\":\"{s}\",\"version\":\"0.0.0\",\"started_ms\":{d}}}", .{ self.port, self.admin_token, t0 });
        try dir.writeFile(rt.io(), .{ .sub_path = "server.json", .data = text });
    }
};

// ---- a listener that proves a process never connected --------------------------

/// A 127.0.0.1 listener on port 0 that never answers, and a server.json pointing at
/// it. A relay that must open no socket is run against it; connected() then says
/// whether a connection arrived.
pub const Tripwire = struct {
    listener: std.Io.net.Server,

    pub fn open() !Tripwire {
        const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        return .{ .listener = try addr.listen(rt.io(), .{}) };
    }

    pub fn deinit(self: *Tripwire) void {
        self.listener.deinit(rt.io());
    }

    pub fn port(self: *const Tripwire) u16 {
        return self.listener.socket.address.getPort();
    }

    /// Writes <dir>/server.json pointing at this listener.
    pub fn writeServerJson(self: *const Tripwire, dir: std.Io.Dir) !void {
        var buf: [256]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "{{\"port\":{d},\"pid\":1,\"admin_token\":\"a\",\"version\":\"0.0.0\",\"started_ms\":1}}", .{self.port()});
        try dir.writeFile(rt.io(), .{ .sub_path = "server.json", .data = text });
    }

    /// Whether a connection arrives within wait_ms (the backlog holds one that nobody
    /// accepted yet). The accept is raced against a sleep, and the loser canceled.
    pub fn connected(self: *Tripwire, wait_ms: u32) bool {
        const io = rt.io();
        const Race = union(enum) { conn: anyerror!std.Io.net.Stream, timer: std.Io.Cancelable!void };
        var buf: [2]Race = undefined;
        var race: std.Io.Select(Race) = .init(io, &buf);
        defer race.cancelDiscard();
        race.concurrent(.conn, acceptOne, .{ self, io }) catch return false;
        race.concurrent(.timer, sleepFor, .{ io, wait_ms }) catch return false;
        const got = race.await() catch return false;
        switch (got) {
            .conn => |r| {
                const stream = r catch return false;
                stream.close(io);
                return true;
            },
            .timer => return false,
        }
    }

    fn acceptOne(self: *Tripwire, io: std.Io) anyerror!std.Io.net.Stream {
        return self.listener.accept(io);
    }

    fn sleepFor(io: std.Io, ms: u32) std.Io.Cancelable!void {
        try io.sleep(.fromMilliseconds(ms), .awake);
    }
};

// ---- spawning the built exe ----------------------------------------------------

const build_options = @import("build_options");
const builtin = @import("builtin");

const win32 = struct {
    const win = std.os.windows;
    pub extern "kernel32" fn WaitForSingleObject(handle: win.HANDLE, ms: win.DWORD) callconv(.winapi) win.DWORD;
    pub extern "kernel32" fn GetProcessId(process: win.HANDLE) callconv(.winapi) win.DWORD;
};

pub const WaitForSingleObject = if (builtin.os.tag == .windows) win32.WaitForSingleObject else {};
pub const GetProcessId = if (builtin.os.tag == .windows) win32.GetProcessId else {};

/// Waits up to ms for child to exit, returning its exit code or error.Timeout.
pub fn waitExitWithin(child: *std.process.Child, ms: u32) !u8 {
    if (builtin.os.tag == .windows) {
        if (win32.WaitForSingleObject(child.id.?, ms) != 0) return error.Timeout;
        return switch (try child.wait(rt.io())) {
            .exited => |code| code,
            else => error.UnexpectedTerm,
        };
    } else {
        const io = rt.io();
        const pid = child.id orelse return error.UnexpectedTerm;
        const deadline = std.Io.Timestamp.now(io, .awake).toMilliseconds() + @as(i96, ms);
        while (true) {
            var status: c_int = 0;
            const rc = std.c.waitpid(pid, &status, std.c.W.NOHANG);
            if (rc == pid) {
                child.id = null;
                const s: u32 = @bitCast(status);
                if (std.c.W.IFEXITED(s)) return std.c.W.EXITSTATUS(s);
                return error.UnexpectedTerm;
            }
            if (rc < 0 and std.c.errno(rc) != .INTR) return error.UnexpectedTerm;
            if (std.Io.Timestamp.now(io, .awake).toMilliseconds() >= deadline) return error.Timeout;
            io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
    }
}

/// A tmpDir holding a data folder (data/) and the files spawned children write.
pub const ExeDir = struct {
    tmp: std.testing.TmpDir,
    /// Absolute path of the tmpDir.
    root: [:0]const u8,
    /// Absolute path of the data folder, passed to every child as PLEROMA_DATA.
    data: []const u8,
    /// A rex.com path that doesn't exist, every child's PLEROMA_REX (P3: tests fail closed).
    no_rex: []const u8,

    pub fn init() !ExeDir {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(rt.io(), "data");
        const root = try tmp.dir.realPathFileAlloc(rt.io(), ".", gpa);
        errdefer gpa.free(root);
        const data = try std.fs.path.join(gpa, &.{ root, "data" });
        errdefer gpa.free(data);
        const no_rex = try std.fs.path.join(gpa, &.{ root, "no-rex", if (builtin.os.tag == .windows) "rex.com" else "rex" });
        return .{ .tmp = tmp, .root = root, .data = data, .no_rex = no_rex };
    }

    pub fn deinit(self: *ExeDir) void {
        gpa.free(self.no_rex);
        gpa.free(self.data);
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    /// sub_path is relative to the tmpDir.
    pub fn read(self: *ExeDir, arena: Allocator, sub_path: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(rt.io(), sub_path, arena, .limited(4 << 20));
    }

    pub fn exists(self: *ExeDir, sub_path: []const u8) bool {
        self.tmp.dir.access(rt.io(), sub_path, .{}) catch return false;
        return true;
    }

    /// Waits up to 5 s for sub_path to exist.
    pub fn waitFile(self: *ExeDir, sub_path: []const u8) !void {
        var waited: u32 = 0;
        while (waited < 5000) : (waited += 20) {
            if (self.exists(sub_path)) return;
            try rt.io().sleep(.fromMilliseconds(20), .awake);
        }
        return error.Timeout;
    }

    /// Waits up to 5 s for a server.json whose pid isn't not_pid.
    pub fn waitServerJson(self: *ExeDir, arena: Allocator, not_pid: ?u32) !store.ServerInfo {
        var waited: u32 = 0;
        while (waited < 5000) : (waited += 20) {
            if (store.readServerInfo(arena, rt.io(), self.data)) |info| {
                if (not_pid == null or info.pid != not_pid.?) return info;
            } else |_| {}
            try rt.io().sleep(.fromMilliseconds(20), .awake);
        }
        return error.Timeout;
    }
};

/// The environment for a child of the test: the test's own, without any Pleroma
/// agent identity, with PLEROMA_DATA set to the ExeDir's data folder, Rex off
/// (PLEROMA_NO_REX=1) and PLEROMA_REX at a path that doesn't exist, the QRNG
/// off (PLEROMA_NO_QRNG=1) and no PLEROMA_ANU_QRNG_KEY, then extra.
fn childEnv(d: *ExeDir, extra: []const [2][]const u8) !std.process.Environ.Map {
    var env = try rt.env().clone(gpa);
    errdefer env.deinit();
    for ([_][]const u8{ "PLEROMA_AGENT", "PLEROMA_TOKEN", "PLEROMA_ROLE" }) |k| _ = env.swapRemove(k);
    try env.put("PLEROMA_DATA", d.data);
    try env.put("PLEROMA_NO_REX", "1");
    try env.put("PLEROMA_REX", d.no_rex);
    // P4 call 15: a child serve never launches agents unless a test unsets this.
    try env.put("PLEROMA_NO_AGENTS", "1");
    // The Kamea: no child reaches ANU or sees the user's key (a test may put one back).
    try env.put("PLEROMA_NO_QRNG", "1");
    _ = env.swapRemove("PLEROMA_ANU_QRNG_KEY");
    for (extra) |kv| try env.put(kv[0], kv[1]);
    return env;
}

/// A pleroma serve child on an ExeDir. Its stderr goes to a file in the tmpDir.
pub const ServeProc = struct {
    child: std.process.Child,
    stderr_name: []const u8,

    pub fn start(d: *ExeDir, stderr_name: []const u8) !ServeProc {
        return startEnv(d, stderr_name, &.{}, &.{});
    }

    /// As start, with env pairs put after childEnv's, and keys removed afterwards.
    pub fn startEnv(d: *ExeDir, stderr_name: []const u8, env_pairs: []const [2][]const u8, unset: []const []const u8) !ServeProc {
        return startArgs(d, stderr_name, env_pairs, unset, &.{});
    }

    /// As startEnv, with serve_args after "serve".
    pub fn startArgs(d: *ExeDir, stderr_name: []const u8, env_pairs: []const [2][]const u8, unset: []const []const u8, serve_args: []const []const u8) !ServeProc {
        var env = try childEnv(d, env_pairs);
        defer env.deinit();
        for (unset) |k| _ = env.swapRemove(k);
        const err_file = try d.tmp.dir.createFile(rt.io(), stderr_name, .{});
        defer err_file.close(rt.io());
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.appendSlice(gpa, &.{ build_options.pleroma_exe, "serve" });
        try argv.appendSlice(gpa, serve_args);
        const child = try std.process.spawn(rt.io(), .{
            .argv = argv.items,
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .{ .file = err_file },
        });
        return .{ .child = child, .stderr_name = stderr_name };
    }

    /// Idempotent; a no-op once exitWithin has reaped the child.
    pub fn kill(self: *ServeProc) void {
        self.child.kill(rt.io());
    }

    pub fn pid(self: *ServeProc) u32 {
        if (builtin.os.tag == .windows) return win32.GetProcessId(self.child.id.?);
        return @intCast(self.child.id.?);
    }

    /// The exit code, or error.Timeout when the child is still running after ms.
    pub fn exitWithin(self: *ServeProc, ms: u32) !u8 {
        return waitExitWithin(&self.child, ms);
    }

    pub fn stderr(self: *ServeProc, d: *ExeDir, arena: Allocator) ![]u8 {
        return d.read(arena, self.stderr_name);
    }
};

pub const ExeResult = struct { code: u8, out: []const u8, err: []const u8 };

pub const ExeRun = struct {
    /// Extra environment, after the agent identity is cleared and PLEROMA_DATA set.
    env: []const [2][]const u8 = &.{},
    stdin: ?[]const u8 = null,
    wait_ms: u32 = 10_000,
    /// The child's working folder; the test's own when null.
    cwd: ?[]const u8 = null,
};

/// Runs the built exe with args to completion, stdout and stderr in files of the tmpDir.
pub fn runExe(arena: Allocator, d: *ExeDir, args: []const []const u8, run: ExeRun) !ExeResult {
    const io = rt.io();
    var env = try childEnv(d, run.env);
    defer env.deinit();
    var argv: std.ArrayList([]const u8) = .empty;
    // A relative exe path would be looked up from the child's folder.
    try argv.append(arena, if (run.cwd != null) try std.Io.Dir.cwd().realPathFileAlloc(io, build_options.pleroma_exe, arena) else build_options.pleroma_exe);
    try argv.appendSlice(arena, args);
    {
        const out_file = try d.tmp.dir.createFile(io, "exe.out", .{});
        defer out_file.close(io);
        const err_file = try d.tmp.dir.createFile(io, "exe.err", .{});
        defer err_file.close(io);
        var child = try std.process.spawn(io, .{
            .argv = argv.items,
            .environ_map = &env,
            .cwd = if (run.cwd) |p| .{ .path = p } else .inherit,
            .stdin = if (run.stdin != null) .pipe else .ignore,
            .stdout = .{ .file = out_file },
            .stderr = .{ .file = err_file },
        });
        defer child.kill(io);
        if (run.stdin) |bytes| {
            // The child may exit without reading; a broken pipe then is fine.
            child.stdin.?.writeStreamingAll(io, bytes) catch {};
            child.stdin.?.close(io);
            child.stdin = null;
        }
        const code = try waitExitWithin(&child, run.wait_ms);
        return .{ .code = code, .out = try d.read(arena, "exe.out"), .err = try d.read(arena, "exe.err") };
    }
}

/// One request to a spawned server on 127.0.0.1:port; the body lives in arena.
pub fn fetch(arena: Allocator, port: u16, method: std.http.Method, path: []const u8, token: ?[]const u8, body: ?[]const u8) !TestServer.Reply {
    var client: std.http.Client = .{ .allocator = gpa, .io = rt.io() };
    defer client.deinit();
    const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}{s}", .{ port, path });
    var headers: std.ArrayList(std.http.Header) = .empty;
    if (token) |tok| try headers.append(arena, .{ .name = "Authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{tok}) });
    var out: std.Io.Writer.Allocating = .init(arena);
    const res = try client.fetch(.{
        .location = .{ .url = url },
        .method = method,
        .payload = body,
        .extra_headers = headers.items,
        .response_writer = &out.writer,
        .keep_alive = false,
    });
    return .{ .status = @backingInt(res.status), .body = out.written() };
}
