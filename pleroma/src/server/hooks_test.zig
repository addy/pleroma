const std = @import("std");
const testing = std.testing;
const model = @import("../core/model.zig");
const core = @import("../core/core.zig");
const event = @import("../core/event.zig");
const state_mod = @import("../core/state.zig");
const routing = @import("../core/routing.zig");
const hooks = @import("hooks.zig");
const roles = @import("../agents/roles.zig");
const State = state_mod.State;

const t0: i64 = 1795802460000;

/// Sabaoth with fix-auth (claude) and tests (agy), built through core.handle.
const World = struct {
    st: State,
    prng: std.Random.DefaultPrng,
    arena_state: std.heap.ArenaAllocator,

    fn init(w: *World) !void {
        w.* = .{ .st = State.init(testing.allocator), .prng = .init(42), .arena_state = .init(testing.allocator) };
        try w.ok(.user, .{ .summon = .{ .name = "Sabaoth", .goal = "ship it", .cwd = "C:\\w" } });
        try w.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "fix-auth", .agent = .claude, .cwd = "C:\\wt\\fix-auth", .verify = "v" } });
        try w.ok(.{ .agent = "sabaoth" }, .{ .spawn = .{ .slug = "tests", .agent = .agy, .cwd = "C:\\wt\\tests", .verify = "v" } });
        try w.ok(.system, .{ .program_status = .{ .agent = "sabaoth/fix-auth", .status = .{ .state = .working } } });
        try w.ok(.system, .{ .program_status = .{ .agent = "sabaoth/tests", .status = .{ .state = .working } } });
    }

    fn deinit(w: *World) void {
        w.arena_state.deinit();
        w.st.deinit();
    }

    fn a(w: *World) std.mem.Allocator {
        return w.arena_state.allocator();
    }

    fn ok(w: *World, caller: routing.Caller, cmd: core.Command) !void {
        switch (try core.handle(&w.st, w.a(), .{ .now_ms = t0, .random = w.prng.random() }, caller, cmd)) {
            .accepted => {},
            .refused => |r| {
                std.debug.print("refused {t}: {s}\n", .{ r.code, r.message });
                return error.TestUnexpectedResult;
            },
        }
    }

    fn agent(w: *World, id: []const u8) *const state_mod.Agent {
        return w.st.get(id).?;
    }

    fn input(w: *World, json: []const u8) !std.json.Value {
        return std.json.parseFromSliceLeaky(std.json.Value, w.a(), json, .{});
    }

    fn decide(w: *World, id: []const u8, mem: hooks.Memory, kind: hooks.Kind, ev: hooks.Event, json: []const u8) !hooks.Decision {
        return hooks.decide(w.a(), &w.st, w.agent(id), mem, kind, ev, try w.input(json));
    }

    fn mailTo(w: *World, from: routing.Caller, to: []const u8, text: []const u8) !void {
        try w.ok(from, .{ .send = .{ .to = to, .text = text } });
    }
};

test "parseEvent knows each kind's events" {
    try testing.expectEqual(@as(?hooks.Event, .post_tool), hooks.parseEvent(.claude, "post-tool"));
    try testing.expectEqual(@as(?hooks.Event, .prompt), hooks.parseEvent(.claude, "prompt"));
    try testing.expectEqual(@as(?hooks.Event, null), hooks.parseEvent(.claude, "pre-invocation"));
    try testing.expectEqual(@as(?hooks.Event, .session_start), hooks.parseEvent(.agy, "session-start"));
    try testing.expectEqual(@as(?hooks.Event, null), hooks.parseEvent(.agy, "prompt"));
    try testing.expectEqual(@as(?hooks.Event, null), hooks.parseEvent(.agy, "nope"));
}

test "inert outputs" {
    for ([_]hooks.Event{ .pre_tool, .post_tool, .stop, .prompt }) |e| try testing.expectEqualStrings("", hooks.inertOutput(.claude, e));
    try testing.expectEqualStrings("", hooks.inertOutput(.agy, .pre_tool));
    for ([_]hooks.Event{ .post_tool, .stop, .pre_invocation, .post_invocation, .session_start }) |e| try testing.expectEqualStrings("{}", hooks.inertOutput(.agy, e));
}

test "post-tool announces new mail once" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.mailTo(.{ .agent = "sabaoth" }, "fix-auth", "one");
    try w.mailTo(.{ .agent = "sabaoth" }, "fix-auth", "two");
    const d = try w.decide("sabaoth/fix-auth", .{}, .claude, .post_tool, "{\"tool_name\":\"Bash\"}");
    try testing.expectEqualStrings("{\"hookSpecificOutput\":{\"hookEventName\":\"PostToolUse\",\"additionalContext\":\"📬 2 new messages from Sabaoth. Call pleroma_inbox.\"}}", d.output);
    try testing.expectEqual(w.st.nextSeq() - 1, d.memory.announced_through);
    const again = try w.decide("sabaoth/fix-auth", d.memory, .claude, .post_tool, "{}");
    try testing.expectEqualStrings("", again.output);
    try w.mailTo(.{ .agent = "sabaoth" }, "fix-auth", "three");
    const third = try w.decide("sabaoth/fix-auth", again.memory, .claude, .post_tool, "{}");
    try testing.expect(std.mem.find(u8, third.output, "📬 3 new messages from Sabaoth.") != null);
}

test "the notice names senders in order" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    // A system mail first: pause makes one, to the Familiar, from pleroma.
    try w.ok(.{ .agent = "sabaoth" }, .{ .pause = .{ .familiar = "fix-auth" } });
    try w.mailTo(.{ .agent = "sabaoth" }, "fix-auth", "hi");
    const d = try w.decide("sabaoth/fix-auth", .{}, .claude, .post_tool, "{}");
    try testing.expect(std.mem.find(u8, d.output, "from Pleroma, Sabaoth.") != null);

    var w2: World = undefined;
    try w2.init();
    defer w2.deinit();
    try w2.mailTo(.{ .agent = "sabaoth" }, "fix-auth", "one");
    const one = try w2.decide("sabaoth/fix-auth", .{}, .claude, .post_tool, "{}");
    try testing.expect(std.mem.find(u8, one.output, "📬 1 new message from Sabaoth.") != null);
}

test "stop blocks at most twice while mail is unread" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.mailTo(.{ .agent = "sabaoth" }, "fix-auth", "one");
    const s1 = try w.decide("sabaoth/fix-auth", .{}, .claude, .stop, "{\"stop_hook_active\":false}");
    try testing.expectEqualStrings("{\"decision\":\"block\",\"reason\":\"📬 You have 1 unread message from Sabaoth. Call pleroma_inbox before you stop.\"}", s1.output);
    try testing.expectEqual(@as(u8, 1), s1.memory.stop_blocks);
    const s2 = try w.decide("sabaoth/fix-auth", s1.memory, .claude, .stop, "{\"stop_hook_active\":false}");
    try testing.expectEqual(@as(u8, 2), s2.memory.stop_blocks);
    try testing.expect(s2.output.len > 0);
    const s3 = try w.decide("sabaoth/fix-auth", s2.memory, .claude, .stop, "{\"stop_hook_active\":false}");
    try testing.expectEqualStrings("", s3.output);
    const active = try w.decide("sabaoth/fix-auth", .{}, .claude, .stop, "{\"stop_hook_active\":true}");
    try testing.expectEqualStrings("", active.output);

    try w.ok(.{ .agent = "sabaoth/fix-auth" }, .{ .mark_read = .{ .through = w.st.nextSeq() - 1 } });
    const none = try w.decide("sabaoth/fix-auth", s2.memory, .claude, .stop, "{}");
    try testing.expectEqualStrings("", none.output);
    try testing.expectEqual(@as(u8, 0), none.memory.stop_blocks);

    try w.mailTo(.{ .agent = "sabaoth" }, "fix-auth", "two");
    try w.ok(.{ .agent = "sabaoth" }, .{ .pause = .{ .familiar = "fix-auth" } });
    const pausing = try w.decide("sabaoth/fix-auth", .{}, .claude, .stop, "{}");
    try testing.expectEqualStrings("", pausing.output);

    try w.ok(.{ .agent = "sabaoth" }, .{ .ask = .{ .text = "which?" } });
    try w.mailTo(.{ .agent = "sabaoth/tests" }, "archon", "news");
    const asking = try w.decide("sabaoth", .{}, .claude, .stop, "{}");
    try testing.expectEqualStrings("", asking.output);
}

test "agy stop continues twice, even with invocations between" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.mailTo(.{ .agent = "sabaoth" }, "tests", "one");
    const want = "{\"decision\":\"continue\",\"reason\":\"📬 You have 1 unread message from Sabaoth. Call pleroma_inbox before you stop.\"}";
    var mem: hooks.Memory = .{};
    const s1 = try w.decide("sabaoth/tests", mem, .agy, .stop, "{}");
    try testing.expectEqualStrings(want, s1.output);
    mem = s1.memory;
    mem = (try w.decide("sabaoth/tests", mem, .agy, .pre_invocation, "{}")).memory;
    const s2 = try w.decide("sabaoth/tests", mem, .agy, .stop, "{}");
    try testing.expectEqualStrings(want, s2.output);
    mem = s2.memory;
    mem = (try w.decide("sabaoth/tests", mem, .agy, .pre_invocation, "{}")).memory;
    const s3 = try w.decide("sabaoth/tests", mem, .agy, .stop, "{}");
    try testing.expectEqualStrings("{}", s3.output);
}

test "a typed prompt clears the Archon's ask" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    // Unread mail, so the "nothing unread resets the count" rule doesn't hide what a prompt does.
    try w.mailTo(.{ .agent = "sabaoth/fix-auth" }, "archon", "news");
    const d = try w.decide("sabaoth", .{ .stop_blocks = 2 }, .claude, .prompt, "{\"prompt\":\"Clerk\"}");
    try testing.expectEqual(@as(usize, 1), d.commands.len);
    try testing.expect(d.commands[0] == .prompt_submitted);
    try testing.expectEqual(@as(u8, 0), d.memory.stop_blocks);
    const nudge = try w.decide("sabaoth", .{ .stop_blocks = 2 }, .claude, .prompt, "{\"prompt\":\"  📬 New mail from fix-auth. Call pleroma_inbox\"}");
    try testing.expectEqual(@as(usize, 0), nudge.commands.len);
    try testing.expectEqual(@as(u8, 2), nudge.memory.stop_blocks);
    const report = try w.decide("sabaoth", .{}, .claude, .prompt, "{\"prompt\":\"<task-notification>done</task-notification>\"}");
    try testing.expectEqual(@as(usize, 0), report.commands.len);
    const fam = try w.decide("sabaoth/fix-auth", .{}, .claude, .prompt, "{\"prompt\":\"go\"}");
    try testing.expectEqual(@as(usize, 0), fam.commands.len);
    try testing.expectEqualStrings("", fam.output);
}

test "AskUserQuestion is filed for an Archon and denied for a Familiar" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const q = "{\"tool_name\":\"AskUserQuestion\",\"tool_input\":{\"questions\":[{\"question\":\"Clerk or Auth.js?\",\"options\":[{\"label\":\"Clerk\"},{\"label\":\"Auth.js\"}]}]}}";
    const d = try w.decide("sabaoth", .{}, .claude, .pre_tool, q);
    try testing.expectEqualStrings("", d.output);
    try testing.expectEqual(@as(usize, 1), d.commands.len);
    try testing.expectEqualStrings("Clerk or Auth.js?", d.commands[0].ask.text);
    try testing.expectEqual(@as(usize, 2), d.commands[0].ask.choices.len);
    try testing.expectEqualStrings("Auth.js", d.commands[0].ask.choices[1]);
    const f = try w.decide("sabaoth/fix-auth", .{}, .claude, .pre_tool, q);
    try testing.expectEqualStrings("{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"Familiars don't ask the user. Message your Archon with pleroma_send, then end your turn.\"}}", f.output);
    const other = try w.decide("sabaoth/fix-auth", .{}, .claude, .pre_tool, "{\"tool_name\":\"Bash\"}");
    try testing.expectEqualStrings("", other.output);
}

test "the picker returning clears the Archon's ask" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.ok(.{ .agent = "sabaoth" }, .{ .ask = .{ .text = "Clerk or Auth.js?" } });
    const d = try w.decide("sabaoth", .{}, .claude, .post_tool, "{\"tool_name\":\"AskUserQuestion\"}");
    try testing.expectEqual(@as(usize, 1), d.commands.len);
    try testing.expectEqual(model.AgentState.working, d.commands[0].set_state.state);
}

test "agy binds its conversation" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const d = try w.decide("sabaoth/tests", .{}, .agy, .post_tool, "{\"conversationId\":\"c-1\"}");
    try testing.expectEqualStrings("{}", d.output);
    try testing.expectEqual(@as(usize, 1), d.commands.len);
    try testing.expectEqualStrings("c-1", d.commands[0].bind_conversation.conversation_id);
    try w.ok(.{ .agent = "sabaoth/tests" }, d.commands[0]);
    const bound = try w.decide("sabaoth/tests", .{}, .agy, .post_tool, "{\"conversationId\":\"c-1\"}");
    try testing.expectEqual(@as(usize, 0), bound.commands.len);
}

test "an agy conversation mismatch gets the inert output" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.ok(.{ .agent = "sabaoth/tests" }, .{ .bind_conversation = .{ .conversation_id = "c-1" } });
    try w.mailTo(.{ .agent = "sabaoth" }, "tests", "one");
    const d = try w.decide("sabaoth/tests", .{}, .agy, .pre_invocation, "{\"conversationId\":\"c-2\"}");
    try testing.expectEqualStrings("{}", d.output);
    try testing.expectEqual(@as(usize, 0), d.commands.len);
    const pre = try w.decide("sabaoth/tests", .{}, .agy, .pre_tool, "{\"conversationId\":\"c-2\"}");
    try testing.expectEqualStrings("", pre.output);
}

test "agy pre-invocation injects the notice" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.mailTo(.{ .agent = "sabaoth" }, "tests", "one");
    const d = try w.decide("sabaoth/tests", .{}, .agy, .pre_invocation, "{}");
    try testing.expectEqualStrings("{\"injectSteps\":[{\"systemMessage\":{\"systemMessage\":\"📬 1 new message from Sabaoth. Call pleroma_inbox.\"}}]}", d.output);
    const quiet = try w.decide("sabaoth/tests", d.memory, .agy, .pre_invocation, "{}");
    try testing.expectEqualStrings("{}", quiet.output);
}

test "malformed input never fails" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const inputs = [_][]const u8{ "42", "null", "{}", "{\"tool_name\":7,\"tool_input\":\"x\",\"stop_hook_active\":\"yes\",\"conversationId\":5,\"prompt\":[]}", "{\"tool_name\":\"AskUserQuestion\",\"tool_input\":{\"questions\":[{\"options\":[{\"label\":3}]}]}}" };
    for (inputs) |in| {
        for ([_]hooks.Event{ .pre_tool, .post_tool, .stop, .prompt }) |e| _ = try w.decide("sabaoth", .{}, .claude, e, in);
        for ([_]hooks.Event{ .pre_tool, .post_tool, .stop, .pre_invocation, .post_invocation, .session_start }) |e| _ = try w.decide("sabaoth/tests", .{}, .agy, e, in);
    }
}

test "mailNotice names counts and senders" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.mailTo(.{ .agent = "sabaoth/fix-auth" }, "archon", "one");
    try testing.expectEqualStrings("📬 1 new message from fix-auth. Call pleroma_inbox.", try hooks.mailNotice(w.a(), &w.st, try w.st.unread(w.a(), "sabaoth")));
    try w.mailTo(.{ .agent = "sabaoth/fix-auth" }, "archon", "two");
    try w.ok(.system, .{ .gone = .{ .agent = "sabaoth/tests" } }); // pleroma mails Sabaoth that tests is lost
    try testing.expectEqualStrings("📬 3 new messages from fix-auth, Pleroma. Call pleroma_inbox.", try hooks.mailNotice(w.a(), &w.st, try w.st.unread(w.a(), "sabaoth")));
}

test "agy session start injects the role" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const d = try w.decide("sabaoth/tests", .{}, .agy, .session_start, "{}");
    const Out = struct { injectSteps: []const struct { systemMessage: struct { systemMessage: []const u8 } } };
    const parsed = try std.json.parseFromSliceLeaky(Out, w.a(), d.output, .{});
    try testing.expectEqual(@as(usize, 1), parsed.injectSteps.len);
    const msg = parsed.injectSteps[0].systemMessage.systemMessage;
    try testing.expect(std.mem.startsWith(u8, msg, roles.familiar));
    try testing.expect(std.mem.endsWith(u8, msg, "\n\nYour Archon is Sabaoth."));
    // A Claude Archon gets nothing from an agy session-start hook.
    const arch = try w.decide("sabaoth", .{}, .agy, .session_start, "{}");
    try testing.expectEqualStrings("{}", arch.output);

    // An agy Archon gets the Archon role and concise output style.
    try w.ok(.user, .{ .summon = .{ .name = "Iao", .goal = "neon", .cwd = "C:\\w", .agent = .agy, .level = .xhigh } });
    const agy_arch = try w.decide("iao", .{}, .agy, .session_start, "{}");
    const parsed_arch = try std.json.parseFromSliceLeaky(Out, w.a(), agy_arch.output, .{});
    try testing.expectEqual(@as(usize, 1), parsed_arch.injectSteps.len);
    const arch_msg = parsed_arch.injectSteps[0].systemMessage.systemMessage;
    try testing.expect(std.mem.startsWith(u8, arch_msg, roles.archon));
    try testing.expect(std.mem.find(u8, arch_msg, "You are Archon Iao.") != null);
    try testing.expect(std.mem.find(u8, arch_msg, "## Output style\n") != null);
    try testing.expect(std.mem.find(u8, arch_msg, "ADHD") == null);
}

test "claude has no session start" {
    try testing.expectEqual(@as(?hooks.Event, null), hooks.parseEvent(.claude, "session-start"));
}

test "a Familiar in review is never held at stop and hears no mail notice" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.st.apply(.{ .v = event.format_version, .seq = w.st.nextSeq(), .ts = t0, .ev = .{ .state_changed = .{ .agent = "sabaoth/fix-auth", .from = .working, .to = .in_review, .cause = .submit } } });
    try w.mailTo(.{ .agent = "sabaoth" }, "fix-auth", "one");
    const stop = try w.decide("sabaoth/fix-auth", .{}, .claude, .stop, "{}");
    try testing.expectEqualStrings("", stop.output);
    try testing.expectEqual(@as(u8, 0), stop.memory.stop_blocks);
    const post = try w.decide("sabaoth/fix-auth", .{}, .claude, .post_tool, "{\"tool_name\":\"Bash\"}");
    try testing.expectEqualStrings("", post.output);
    try testing.expectEqual(@as(u64, 0), post.memory.announced_through);
    try w.mailTo(.{ .agent = "sabaoth" }, "tests", "two");
    try w.st.apply(.{ .v = event.format_version, .seq = w.st.nextSeq(), .ts = t0, .ev = .{ .state_changed = .{ .agent = "sabaoth/tests", .from = .working, .to = .in_review, .cause = .submit } } });
    const pre = try w.decide("sabaoth/tests", .{}, .agy, .pre_invocation, "{}");
    try testing.expectEqualStrings("{}", pre.output);
    const astop = try w.decide("sabaoth/tests", .{}, .agy, .stop, "{}");
    try testing.expectEqualStrings("{}", astop.output);
}

test "AskUserQuestion is denied for an Aeon" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.st.apply(.{ .v = event.format_version, .seq = w.st.nextSeq(), .ts = t0, .ev = .{ .aeon_created = .{ .id = "horos", .name = "Horos", .cwd = "C:\\Users\\u\\projects\\pleroma-aeons\\horos" } } });
    const q = "{\"tool_name\":\"AskUserQuestion\",\"tool_input\":{\"questions\":[{\"question\":\"Clerk or Auth.js?\",\"options\":[{\"label\":\"Clerk\"},{\"label\":\"Auth.js\"}]}]}}";
    const d = try w.decide("horos", .{}, .claude, .pre_tool, q);
    try testing.expectEqualStrings("{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"Aeons don't ask the user. Finish your work, then end your turn.\"}}", d.output);
    try testing.expectEqual(@as(usize, 0), d.commands.len);
    try testing.expectEqual(@as(usize, 0), (try w.st.openAsks(w.a())).len);
}

/// A World with Horos holding fix-auth's round 1 review.
fn reviewingWorld(w: *World) !void {
    try w.init();
    try w.st.apply(.{ .v = event.format_version, .seq = w.st.nextSeq(), .ts = t0, .ev = .{ .aeon_created = .{ .id = "horos", .name = "Horos", .cwd = "C:\\h" } } });
    try w.st.apply(.{ .v = event.format_version, .seq = w.st.nextSeq(), .ts = t0, .ev = .{ .review_started = .{ .agent = "sabaoth/fix-auth", .round = 1, .aeon = "horos" } } });
}

test "stop holds back a Horos who holds a review, at most max_stop_blocks times" {
    var w: World = undefined;
    try reviewingWorld(&w);
    defer w.deinit();
    const stop = "{\"stop_hook_active\":false}";
    const want = "{\"decision\":\"block\",\"reason\":\"You hold the review of Sabaoth's fix-auth, round 1. Give your pleroma_verdict (pass or fix) before you stop.\"}";
    const s1 = try w.decide("horos", .{}, .claude, .stop, stop);
    try testing.expectEqualStrings(want, s1.output);
    try testing.expectEqual(@as(u8, 1), s1.memory.stop_blocks);
    const s2 = try w.decide("horos", s1.memory, .claude, .stop, stop);
    try testing.expectEqualStrings(want, s2.output);
    try testing.expectEqual(@as(u8, 2), s2.memory.stop_blocks);
    const s3 = try w.decide("horos", s2.memory, .claude, .stop, stop);
    try testing.expectEqualStrings("", s3.output);
}

test "stop names the verdict first when a reviewing Horos also has mail" {
    var w: World = undefined;
    try reviewingWorld(&w);
    defer w.deinit();
    try w.st.apply(.{ .v = event.format_version, .seq = w.st.nextSeq(), .ts = t0, .ev = .{ .mail_sent = .{ .from = "sabaoth", .to = "horos", .text = "hi" } } });
    const s = try w.decide("horos", .{}, .claude, .stop, "{}");
    try testing.expect(std.mem.find(u8, s.output, "You hold the review of Sabaoth's fix-auth, round 1. Give your pleroma_verdict") != null);
    try testing.expect(std.mem.find(u8, s.output, "You also have 1 unread message from Sabaoth.") != null);
}

test "stop lets a Horos with no review end his turn, and a reviewed Familiar too" {
    var w: World = undefined;
    try reviewingWorld(&w);
    defer w.deinit();
    try w.st.apply(.{ .v = event.format_version, .seq = w.st.nextSeq(), .ts = t0, .ev = .{ .review_queued = .{ .agent = "sabaoth/fix-auth", .round = 1 } } });
    const s = try w.decide("horos", .{}, .claude, .stop, "{}");
    try testing.expectEqualStrings("", s.output);
    try w.st.apply(.{ .v = event.format_version, .seq = w.st.nextSeq(), .ts = t0, .ev = .{ .state_changed = .{ .agent = "sabaoth/fix-auth", .from = .working, .to = .in_review, .cause = .submit } } });
    try w.mailTo(.{ .agent = "sabaoth" }, "fix-auth", "hi");
    const f = try w.decide("sabaoth/fix-auth", .{}, .claude, .stop, "{}");
    try testing.expectEqualStrings("", f.output);
}

test "an Aeon's prompt is reported" {
    var w: World = undefined;
    try reviewingWorld(&w);
    defer w.deinit();
    const typed = try w.decide("horos", .{ .stop_blocks = 2 }, .claude, .prompt, "{\"prompt\":\"Read your review at C:\\\\D\\\\review.md and start.\"}");
    try testing.expectEqualStrings("", typed.output);
    try testing.expectEqual(@as(usize, 1), typed.commands.len);
    try testing.expect(typed.commands[0] == .prompt_submitted);
    try testing.expectEqual(@as(u8, 0), typed.memory.stop_blocks);
    // A mail notice or a task notification is not his prompt.
    const mail = try w.decide("horos", .{ .stop_blocks = 2 }, .claude, .prompt, "{\"prompt\":\"📬 You have mail.\"}");
    try testing.expectEqual(@as(usize, 0), mail.commands.len);
    try testing.expectEqual(@as(u8, 2), mail.memory.stop_blocks);
    const note = try w.decide("horos", .{}, .claude, .prompt, "{\"prompt\":\"<task-notification>x</task-notification>\"}");
    try testing.expectEqual(@as(usize, 0), note.commands.len);
    // A Familiar's typed prompt resets its stop count and reports nothing.
    const fam = try w.decide("sabaoth/fix-auth", .{ .stop_blocks = 2 }, .claude, .prompt, "{\"prompt\":\"hi\"}");
    try testing.expectEqual(@as(usize, 0), fam.commands.len);
    try testing.expectEqual(@as(u8, 0), fam.memory.stop_blocks);
}
