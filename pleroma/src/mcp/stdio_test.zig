//! Spawns the built exe's spike-mcp over real pipes and checks the stdio framing.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

const testing = std.testing;
const io = testing.io;

const initialize_line =
    \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"0"}}}
;
const tools_list_line =
    \\{"jsonrpc":"2.0","id":2,"method":"tools/list"}
;

/// A spike-mcp child with piped stdin and stdout.
const Spike = struct {
    child: std.process.Child,
    buf: [64 * 1024]u8 = undefined,
    reader: std.Io.File.Reader = undefined,

    fn start(extra: []const []const u8, cwd: std.process.Child.Cwd) !*Spike {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(testing.allocator);
        try argv.appendSlice(testing.allocator, &.{ build_options.pleroma_exe, "spike-mcp" });
        try argv.appendSlice(testing.allocator, extra);
        const self = try testing.allocator.create(Spike);
        errdefer testing.allocator.destroy(self);
        self.child = try std.process.spawn(io, .{
            .argv = argv.items,
            .cwd = cwd,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        self.reader = self.child.stdout.?.readerStreaming(io, &self.buf);
        return self;
    }

    fn send(self: *Spike, bytes: []const u8) !void {
        try self.child.stdin.?.writeStreamingAll(io, bytes);
    }

    fn closeStdin(self: *Spike) void {
        self.child.stdin.?.close(io);
        self.child.stdin = null;
    }

    /// The next reply line, without its newline. Valid until the next call.
    fn readLine(self: *Spike) ![]const u8 {
        const r = &self.reader.interface;
        const line = try r.takeDelimiterExclusive('\n');
        r.toss(1); // takeDelimiterExclusive leaves the newline
        return line;
    }

    fn finish(self: *Spike) !std.process.Child.Term {
        return self.child.wait(io);
    }

    fn destroy(self: *Spike) void {
        self.child.kill(io);
        testing.allocator.destroy(self);
    }
};

fn expectProtocolVersion(reply: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, reply, .{});
    defer parsed.deinit();
    const result = parsed.value.object.get("result") orelse return error.NoResult;
    try testing.expect(result.object.get("protocolVersion").? == .string);
}

fn expectErrorCode(reply: []const u8, a: i64, b: i64) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, reply, .{});
    defer parsed.deinit();
    const err = parsed.value.object.get("error") orelse return error.NoError;
    const code = err.object.get("code").?.integer;
    try testing.expect(code == a or code == b);
}

test "a CRLF-terminated request is answered" {
    const s = try Spike.start(&.{}, .inherit);
    defer s.destroy();
    try s.send(initialize_line ++ "\r\n");
    try expectProtocolVersion(try s.readLine());
    s.closeStdin();
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try s.finish());
}

test "an oversized line gets an error and the server goes on" {
    const s = try Spike.start(&.{ "--max-line", "1024" }, .inherit);
    defer s.destroy();
    var long_line: [2000]u8 = undefined;
    @memset(&long_line, 'x');
    try s.send(&long_line);
    try s.send("\n" ++ tools_list_line ++ "\n");
    try expectErrorCode(try s.readLine(), -32600, -32700);
    const reply = try s.readLine();
    try testing.expect(std.mem.indexOf(u8, reply, "\"tools\"") != null);
    s.closeStdin();
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try s.finish());
}

test "a last request without a newline is answered at end of input" {
    const s = try Spike.start(&.{}, .inherit);
    defer s.destroy();
    try s.send(tools_list_line);
    s.closeStdin();
    const reply = try s.readLine();
    try testing.expect(std.mem.indexOf(u8, reply, "\"tools\"") != null);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try s.finish());
}

test "two log taps on one file keep every line" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dir_path);
    const log_path = try std.fs.path.join(testing.allocator, &.{ dir_path, "tap.log" });
    defer testing.allocator.free(log_path);
    const a = try Spike.start(&.{ "--log", log_path }, .inherit);
    defer a.destroy();
    const b = try Spike.start(&.{ "--log", log_path }, .inherit);
    defer b.destroy();

    const count = 100;
    var line_buf: [96]u8 = undefined;
    for (0..count) |i| {
        const line = try std.fmt.bufPrint(&line_buf, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"ping\"}}\n", .{i});
        try a.send(line);
        try b.send(line);
        _ = try a.readLine();
        _ = try b.readLine();
    }
    a.closeStdin();
    b.closeStdin();
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try a.finish());
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try b.finish());

    const text = try tmp.dir.readFileAlloc(io, "tap.log", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(text);
    var seen: [count]u8 = @splat(0);
    var lines: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (l.len == 0) continue;
        lines += 1;
        const prefix = "{\"jsonrpc\":\"2.0\",\"id\":";
        const suffix = ",\"method\":\"ping\"}";
        try testing.expect(std.mem.startsWith(u8, l, prefix) and std.mem.endsWith(u8, l, suffix));
        const id = try std.fmt.parseInt(usize, l[prefix.len .. l.len - suffix.len], 10);
        seen[id] += 1;
    }
    try testing.expectEqual(2 * count, lines);
    for (seen) |n| try testing.expectEqual(2, n);
}

const OverlappedPipe = struct {
    /// The parent's end, overlapped.
    parent: std.Io.File,
    /// The child's end, overlapped.
    child: std.Io.File,
};

const win = std.os.windows;
extern "kernel32" fn CreateNamedPipeW(name: [*:0]const u16, open_mode: u32, pipe_mode: u32, max_instances: u32, out_size: u32, in_size: u32, timeout: u32, sa: ?*anyopaque) callconv(.winapi) win.HANDLE;
extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, sa: ?*anyopaque, disposition: u32, flags: u32, template: ?win.HANDLE) callconv(.winapi) win.HANDLE;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;

var pipe_serial: u32 = 0;

/// A named pipe with FILE_FLAG_OVERLAPPED on both ends. The parent reads when
/// parent_reads, else writes.
fn overlappedPipe(parent_reads: bool) !OverlappedPipe {
    const FILE_FLAG_OVERLAPPED: u32 = 0x40000000;
    const PIPE_ACCESS_INBOUND: u32 = 1;
    const PIPE_ACCESS_OUTBOUND: u32 = 2;
    const GENERIC_READ: u32 = 0x80000000;
    const GENERIC_WRITE: u32 = 0x40000000;
    const OPEN_EXISTING: u32 = 3;

    pipe_serial += 1;
    var name_buf: [96]u8 = undefined;
    const name8 = try std.fmt.bufPrint(&name_buf, "\\\\.\\pipe\\pleroma-test-{d}-{d}", .{ GetCurrentProcessId(), pipe_serial });
    var name_w: [96:0]u16 = undefined;
    const n = try std.unicode.utf8ToUtf16Le(&name_w, name8);
    name_w[n] = 0;

    const server = CreateNamedPipeW(&name_w, (if (parent_reads) PIPE_ACCESS_INBOUND else PIPE_ACCESS_OUTBOUND) | FILE_FLAG_OVERLAPPED, 0, 1, 64 * 1024, 64 * 1024, 0, null);
    if (server == win.INVALID_HANDLE_VALUE) return error.CreatePipeFailed;
    errdefer win.CloseHandle(server);
    const client = CreateFileW(&name_w, if (parent_reads) GENERIC_WRITE else GENERIC_READ, 0, null, OPEN_EXISTING, FILE_FLAG_OVERLAPPED, null);
    if (client == win.INVALID_HANDLE_VALUE) return error.OpenPipeFailed;
    return .{
        .parent = .{ .handle = server, .flags = .{ .nonblocking = true } },
        .child = .{ .handle = client, .flags = .{ .nonblocking = true } },
    };
}

test "spike-mcp works over overlapped pipes" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const in_pipe = try overlappedPipe(false);
    const out_pipe = try overlappedPipe(true);
    // spawn re-opens a .file stdio handle without FILE_FLAG_OVERLAPPED, so the
    // child would not see an overlapped pipe. Instead make the parent's own
    // std handles the overlapped ones, let the child inherit them, and restore.
    const old_in = win.peb().ProcessParameters.hStdInput;
    const old_out = win.peb().ProcessParameters.hStdOutput;
    win.peb().ProcessParameters.hStdInput = in_pipe.child.handle;
    win.peb().ProcessParameters.hStdOutput = out_pipe.child.handle;
    var child = std.process.spawn(io, .{
        .argv = &.{ build_options.pleroma_exe, "spike-mcp" },
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .ignore,
        .inherit_files = &.{ in_pipe.child, out_pipe.child },
    }) catch |err| {
        win.peb().ProcessParameters.hStdInput = old_in;
        win.peb().ProcessParameters.hStdOutput = old_out;
        return err;
    };
    win.peb().ProcessParameters.hStdInput = old_in;
    win.peb().ProcessParameters.hStdOutput = old_out;
    defer child.kill(io);
    in_pipe.child.close(io);
    out_pipe.child.close(io);
    defer out_pipe.parent.close(io);

    try in_pipe.parent.writeStreamingAll(io, initialize_line ++ "\n");
    var buf: [4096]u8 = undefined;
    var reader = out_pipe.parent.readerStreaming(io, &buf);
    try expectProtocolVersion(try reader.interface.takeDelimiterExclusive('\n'));
    in_pipe.parent.close(io);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
}
