//! pleroma, the Pleroma control plane. The first argument picks the command.

const std = @import("std");
const platform = @import("platform.zig");
const rt = @import("rt.zig");
const exec = @import("exec.zig");
const serve = @import("server/serve.zig");
const hook = @import("client/hook.zig");
const mcp = @import("client/mcp.zig");
const cli = @import("client/cli.zig");
const osc7501 = @import("osc7501.zig");
const ui_launch = @import("ui/launch.zig");
const ui_keys = @import("ui/keys.zig");
const up = @import("client/up.zig");
const doctor = @import("client/doctor.zig");
const harness = @import("client/harness.zig");
const abraxas_cli = @import("client/abraxas_cli.zig");
const install = @import("client/install.zig");
const billing_cli = @import("billing/cli.zig");
const spike_mcp = @import("spike/mcp.zig");
const spike_http = @import("spike/http.zig");
const spike_events = @import("spike/events.zig");

pub const version = "0.1.0";

const default_install_dir = if (platform.is_windows) "%USERPROFILE%\\.local\\bin" else "$HOME/.local/bin";
const keys_usage_line = if (platform.is_windows)
    "  keys [--data D]                                Ctrl+Shift+J toggles the pane while Rex is in front (pleroma down or Ctrl+C stops it)\n"
else
    "  keys [--data D]                                Windows-only hotkey daemon (on macOS, bind pleroma ui toggle in Rex)\n";
const up_usage_line = if (platform.is_windows)
    "  up [--data D] [--no-ui] [--json]               start serve and keys in the background, and the UI tab in the Rex session \"Pleroma\"\n"
else
    "  up [--data D] [--no-ui] [--json]               start serve in the background and open the UI tab in the Rex session \"Pleroma\"\n";
const down_usage_line = if (platform.is_windows)
    "  down [--data D] [--json]                       stop serve and keys; close Pleroma's tabs\n"
else
    "  down [--data D] [--json]                       stop serve and close Pleroma's tabs\n";

const usage =
    \\usage: pleroma <command> [args...]
    \\
    \\commands:
    \\  version                                        print the version
    \\  serve [--port N] [--data D]                    run the Pleroma server on 127.0.0.1
    \\  hook claude <event>                            relay an agent hook to the server (reads stdin)
    \\  mcp [--abraxas] [--data D]                     MCP stdio server (agent role via PLEROMA_ROLE, or external Abraxas)
    \\  exec [--env K=V]... -- <argv...>               run a child with extra environment
    \\  exec [--env K=V]... <agent-id> -- <argv...>    run an agent from its launch file
    \\  spike-mcp [--log <file>] [--channel]           MCP stdio server with probe tools
    \\  spike-http [--port N] [--port-file <path>]     127.0.0.1 HTTP and SSE probe server
    \\  spike-events --out <file> [--seconds N]        record rex events to a file
    \\  spike-osc --state S [--kind K] [--msg TEXT] [--id ID] [--hold-ms N]
    \\                                                 print an OSC 7501 sequence
    \\  ui [--data D]                                  open the configured UI (or bundled pleroma-ui)
    \\  ui set <cmd|none> [--web-dir DIR] ...          configure a custom UI command, static web dir, or headless mode
    \\  ui show [--data D] [--json]                    show resolved UI configuration
    \\  ui reset [--data D]                            reset UI configuration to default (auto)
    \\  ui toggle [--session S] [--title T] [--data D] open, hide or show the pane in the Rex tab in front
    \\
++ keys_usage_line ++ up_usage_line ++ down_usage_line ++
    "  doctor [--cwd D] [--data D] [--json]           check Rex, agents, trust, serve and keys (exit 1 on a fail)\n" ++
    "  harness list|add|remove|default ...            configure agent harnesses (copilot, codex, opencode, or custom CLI)\n" ++
    "  abraxas enable|disable|rotate|token|status|send|reply|inbox ...  manage & use external Abraxas orchestration\n" ++
    "  install [--to DIR]                             copy " ++ platform.pleroma_exe_name ++ " and " ++ platform.ui_exe_name ++ " to DIR (default " ++ default_install_dir ++ ")\n" ++
    "  api-key                                        print the API key from the data folder (Claude Code's apiKeyHelper)\n" ++
    "  headless -- <claude argv...>                   run an API Familiar's claude -p with a readable log (Pleroma launches it)\n" ++
    "  api-billing [on|off|budget <usd>] [--data D]   show or change API billing for this machine\n\n" ++
    "the CLI (talks to pleroma serve):\n\n" ++ cli.usage;

pub fn main(init: std.process.Init) u8 {
    rt.set(init.io, init.environ_map);
    platform.ignoreSigpipe();
    const arena = init.arena.allocator();

    const argv = init.minimal.args.toSlice(arena) catch |err| {
        std.debug.print("pleroma: cannot read the command line: {t}\n", .{err});
        return 1;
    };
    if (argv.len < 2) {
        std.debug.print("{s}", .{usage});
        return 2;
    }
    // Commands take []const []const u8; [:0]const u8 slices need copying into one.
    const rest = arena.alloc([]const u8, argv.len - 2) catch {
        std.debug.print("pleroma: out of memory\n", .{});
        return 1;
    };
    for (argv[2..], rest) |a, *r| r.* = a;

    const cmd = argv[1];
    return dispatch(init.gpa, cmd, rest) catch |err| {
        std.debug.print("pleroma {s}: {t}\n", .{ cmd, err });
        return 1;
    };
}

/// args are the arguments after the command name.
fn dispatch(gpa: std.mem.Allocator, cmd: []const u8, args: []const []const u8) !u8 {
    if (std.mem.eql(u8, cmd, "version")) return printVersion();
    if (std.mem.eql(u8, cmd, "serve")) return serve.cli(gpa, args);
    if (std.mem.eql(u8, cmd, "hook")) return hook.cli(gpa, args);
    if (std.mem.eql(u8, cmd, "mcp")) return mcp.cli(gpa, args);
    if (std.mem.eql(u8, cmd, "exec")) return exec.cli(gpa, args);
    if (std.mem.eql(u8, cmd, "spike-mcp")) return spike_mcp.cli(gpa, args);
    if (std.mem.eql(u8, cmd, "spike-http")) return spike_http.cli(gpa, args);
    if (std.mem.eql(u8, cmd, "spike-events")) return spike_events.cli(gpa, args);
    if (std.mem.eql(u8, cmd, "spike-osc")) return osc7501.cli(gpa, args);
    if (std.mem.eql(u8, cmd, "ui")) return ui_launch.cli(gpa, args);
    if (std.mem.eql(u8, cmd, "keys")) return ui_keys.cli(gpa, args);
    if (std.mem.eql(u8, cmd, "up")) return up.cliUp(gpa, args);
    if (std.mem.eql(u8, cmd, "down")) return up.cliDown(gpa, args);
    if (std.mem.eql(u8, cmd, "doctor")) return doctor.cli(gpa, args);
    if (std.mem.eql(u8, cmd, "harness")) return harness.cli(gpa, args);
    if (std.mem.eql(u8, cmd, "abraxas")) return abraxas_cli.cli(gpa, args);
    if (std.mem.eql(u8, cmd, "install")) return install.cli(gpa, args);
    if (billing_cli.handles(cmd)) return billing_cli.run(gpa, cmd, args);
    for (cli.names) |name| if (std.mem.eql(u8, cmd, name)) return cli.run(gpa, cmd, args);
    std.debug.print("pleroma: unknown command '{s}'\n{s}", .{ cmd, usage });
    return 2;
}

fn printVersion() !u8 {
    var buf: [64]u8 = undefined;
    var stdout = rt.stdout().writerStreaming(rt.io(), &buf);
    stdout.interface.print("pleroma {s}\n", .{version}) catch return stdout.err orelse error.WriteFailed;
    stdout.interface.flush() catch return stdout.err orelse error.WriteFailed;
    return 0;
}
