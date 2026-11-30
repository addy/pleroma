const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "pleroma",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run pleroma with the arguments after --");
    run_step.dependOn(&run_cmd.step);

    // One test root for the whole tree. Zig forbids imports outside a module
    // root's directory, so the root must sit in src/. Every task that adds a
    // *_test.zig adds one import line to src/test_all.zig.
    const test_options = b.addOptions();
    test_options.addOptionPath("pleroma_exe", exe.getEmittedBin());
    const test_module = b.createModule(.{
        .root_source_file = b.path("src/test_all.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_module.addOptions("build_options", test_options);
    const tests = b.addTest(.{ .root_module = test_module });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run every test imported by src/test_all.zig");
    test_step.dependOn(&run_tests.step);

    // P3's live script: the only step that touches the real Rex, and only in
    // pleroma-test-* sessions it creates and kills. Never part of "test".
    const live_module = b.createModule(.{
        .root_source_file = b.path("src/rex_live.zig"),
        .target = target,
        .optimize = optimize,
    });
    live_module.addOptions("build_options", test_options);
    const live_tests = b.addTest(.{ .root_module = live_module });
    const run_live = b.addRunArtifact(live_tests);
    run_live.has_side_effects = true;
    const live_step = b.step("live-rex", "Run the live Rex script against scratch sessions (touches the real Rex)");
    live_step.dependOn(&run_live.step);

    // P4's live script: real Claude Code Familiars under a scratch serve, in
    // pleroma-test-* sessions only. Costs real model usage. Never part of "test".
    const agents_live_module = b.createModule(.{
        .root_source_file = b.path("src/agents_live.zig"),
        .target = target,
        .optimize = optimize,
    });
    agents_live_module.addOptions("build_options", test_options);
    const agents_live_tests = b.addTest(.{ .root_module = agents_live_module });
    const run_agents_live = b.addRunArtifact(agents_live_tests);
    run_agents_live.has_side_effects = true;
    const agents_live_step = b.step("live-agents", "Run the live agents script (real Claude Code; touches the real Rex)");
    agents_live_step.dependOn(&run_agents_live.step);

    // Task 14's live script: an API Familiar end to end under a scratch serve, in pleroma-test-*
    // sessions only. Spends real API money (Haiku, about $0.03 a run, under $0.50 in all);
    // PLEROMA_LIVE_BILLING_FREE=1 spends none (the refusal step, then a rehearsal on the
    // subscription). Never part of "test".
    const billing_live_module = b.createModule(.{
        .root_source_file = b.path("src/billing_live.zig"),
        .target = target,
        .optimize = optimize,
    });
    billing_live_module.addOptions("build_options", test_options);
    const billing_live_tests = b.addTest(.{ .root_module = billing_live_module });
    const run_billing_live = b.addRunArtifact(billing_live_tests);
    run_billing_live.has_side_effects = true;
    const billing_live_step = b.step("live-billing", "Run the live API billing script (real Claude Code on the user's API key; touches the real Rex)");
    billing_live_step.dependOn(&run_billing_live.step);

    // Task 12a's live script: approvals end to end against a scratch GitHub repo (real gh and git;
    // serve's pieces in-process, no Rex). It writes to the repo PLEROMA_LIVE_APPROVALS_REPO names
    // and refuses to run without it. Never part of "test".
    const approvals_live_module = b.createModule(.{
        .root_source_file = b.path("src/approvals_live.zig"),
        .target = target,
        .optimize = optimize,
    });
    approvals_live_module.addOptions("build_options", test_options);
    const approvals_live_tests = b.addTest(.{ .root_module = approvals_live_module });
    const run_approvals_live = b.addRunArtifact(approvals_live_tests);
    run_approvals_live.has_side_effects = true;
    const approvals_live_step = b.step("live-approvals", "Run the live approvals script against the scratch GitHub repo PLEROMA_LIVE_APPROVALS_REPO names (writes to it)");
    approvals_live_step.dependOn(&run_approvals_live.step);

    // The live ANU QRNG check: one real request, which costs one request of the
    // user's ANU quota, so the Archon asks the user first. Never part of "test".
    const qrng_live_module = b.createModule(.{
        .root_source_file = b.path("src/qrng_live.zig"),
        .target = target,
        .optimize = optimize,
    });
    const qrng_live_tests = b.addTest(.{ .root_module = qrng_live_module });
    const run_qrng_live = b.addRunArtifact(qrng_live_tests);
    run_qrng_live.has_side_effects = true;
    const qrng_live_step = b.step("live-qrng", "Make one real ANU QRNG request through the pool (uses the user's ANU quota)");
    qrng_live_step.dependOn(&run_qrng_live.step);

    // Cross-compilation gate: proves both the executable and the full test suite compile
    // cleanly for Apple Silicon (aarch64-macos) and Intel Mac (x86_64-macos).
    const check_macos = b.step("check-macos", "Cross-compile pleroma and its tests for aarch64-macos and x86_64-macos");
    const macos_targets = [_]std.Target.Query{
        .{ .cpu_arch = .aarch64, .os_tag = .macos },
        .{ .cpu_arch = .x86_64, .os_tag = .macos },
    };
    for (macos_targets) |q| {
        const mac_target = b.resolveTargetQuery(q);
        const mac_exe = b.addExecutable(.{
            .name = "pleroma",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/main.zig"),
                .target = mac_target,
                .optimize = optimize,
            }),
        });
        const mac_test_options = b.addOptions();
        mac_test_options.addOptionPath("pleroma_exe", mac_exe.getEmittedBin());
        const mac_test_module = b.createModule(.{
            .root_source_file = b.path("src/test_all.zig"),
            .target = mac_target,
            .optimize = optimize,
        });
        mac_test_module.addOptions("build_options", mac_test_options);
        const mac_tests = b.addTest(.{ .root_module = mac_test_module });
        mac_exe.getEmittedBin().addStepDependencies(check_macos);
        mac_tests.getEmittedBin().addStepDependencies(check_macos);
    }
}
