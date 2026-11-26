const std = @import("std");
const subject = @import("../../src/loop/loop_options.zig");
const BackendKind = subject.BackendKind;
const OutputMode = subject.OutputMode;
const SandboxPolicy = subject.SandboxPolicy;
const deinitParsedResume = subject.deinitParsedResume;
const deinitParsedRun = subject.deinitParsedRun;
const parseLoopCommand = subject.parseLoopCommand;

test "loop run parses backend, limits, prompt, and passthrough" {
    const r = parseLoopCommand(
        std.testing.allocator,
        &.{
            "--backend=agy",
            "--verifier",
            "codex",
            "--model=x",
            "--yolo",
            "--max-turns=2",
            "--token-budget",
            "42",
            "--timeout=45m",
            "--json",
            "fix",
            "the bug",
            "--",
            "--danger",
            "x",
        },
        true,
        "",
    );
    const o = switch (r) {
        .ok => |c| c.run,
        .err => unreachable,
    };
    defer std.testing.allocator.free(o.prompt);
    try std.testing.expectEqual(BackendKind.agy, o.backend);
    try std.testing.expectEqual(@as(u32, 2), o.max_turns.?);
    try std.testing.expectEqual(@as(u64, 2700), o.timeout_seconds.?);
    try std.testing.expectEqualStrings("fix the bug", o.prompt);
    try std.testing.expectEqualStrings("--danger", o.extra_backend_args[0]);
}

test "loop run defaults to Codex and still rejects invalid backends and conflicting modes" {
    const default_result = parseLoopCommand(std.testing.allocator, &.{"fix"}, true, "");
    const default_options = switch (default_result) {
        .ok => |command| command.run,
        .err => unreachable,
    };
    defer std.testing.allocator.free(default_options.prompt);
    try std.testing.expectEqual(BackendKind.codex, default_options.backend);

    try std.testing.expect(switch (parseLoopCommand(
        std.testing.allocator,
        &.{ "-b", "nope", "fix" },
        true,
        "",
    )) {
        .err => |e| e == .unknown_backend,
        else => false,
    });
    try std.testing.expect(switch (parseLoopCommand(
        std.testing.allocator,
        &.{ "-b", "codex", "--quiet", "--json", "fix" },
        true,
        "",
    )) {
        .err => |e| e == .invalid_loop_arguments,
        else => false,
    });
}

test "loop run accepts piped prompt and parses duration suffixes" {
    const r = parseLoopCommand(
        std.testing.allocator,
        &.{ "-b", "droid", "--timeout", "8h" },
        false,
        " piped prompt \n",
    );
    const o = switch (r) {
        .ok => |c| c.run,
        .err => unreachable,
    };
    defer std.testing.allocator.free(o.prompt);
    try std.testing.expectEqual(@as(u64, 28800), o.timeout_seconds.?);
    try std.testing.expectEqualStrings("piped prompt", o.prompt);
}

test "loop run parses options around positional prompt and prompt file" {
    const parsed = parseLoopCommand(
        std.testing.allocator,
        &.{ "fix", "the", "build", "--max-turns", "5", "--quiet" },
        true,
        "",
    );
    const o = switch (parsed) {
        .ok => |command| command.run,
        .err => unreachable,
    };
    defer std.testing.allocator.free(o.prompt);
    try std.testing.expectEqualStrings("fix the build", o.prompt);
    try std.testing.expectEqual(@as(u32, 5), o.max_turns.?);
    try std.testing.expectEqual(OutputMode.quiet, o.output_mode);

    const file = parseLoopCommand(
        std.testing.allocator,
        &.{ "--prompt-file=task.md", "--yolo" },
        true,
        "",
    );
    const file_options = switch (file) {
        .ok => |command| command.run,
        .err => unreachable,
    };
    try std.testing.expectEqualStrings("task.md", file_options.prompt_file.?);
    try std.testing.expect(file_options.yolo);
    try std.testing.expectEqualStrings("", file_options.prompt);
    try std.testing.expect(switch (parseLoopCommand(
        std.testing.allocator,
        &.{ "text", "--prompt-file", "task.md" },
        true,
        "",
    )) {
        .err => true,
        else => false,
    });
    try std.testing.expect(switch (parseLoopCommand(
        std.testing.allocator,
        &.{ "text", "--misspelled" },
        true,
        "",
    )) {
        .err => |e| e == .unknown_option,
        else => false,
    });
    const literal = parseLoopCommand(std.testing.allocator, &.{"@task.md"}, true, "");
    const literal_options = switch (literal) {
        .ok => |command| command.run,
        .err => unreachable,
    };
    defer std.testing.allocator.free(literal_options.prompt);
    try std.testing.expectEqualStrings("@task.md", literal_options.prompt);
}

test "loop subcommands validate update and verify combinations" {
    try std.testing.expect(switch (parseLoopCommand(
        std.testing.allocator,
        &.{ "update", "--status", "blocked" },
        true,
        "",
    )) {
        .ok => |c| c == .update,
        else => false,
    });
    try std.testing.expect(switch (parseLoopCommand(
        std.testing.allocator,
        &.{ "verify", "--pass", "--fail" },
        true,
        "",
    )) {
        .err => |e| e == .invalid_loop_arguments,
        else => false,
    });
    try std.testing.expect(switch (parseLoopCommand(
        std.testing.allocator,
        &.{ "verify", "--fail", "--reason", "bad" },
        true,
        "",
    )) {
        .ok => |c| c == .verify,
        else => false,
    });
}

test "backend binary is one argument in both option forms" {
    for ([_][]const []const u8{
        &.{ "task", "--backend-bin", "/tool with spaces" },
        &.{ "--backend-bin=/tool with spaces", "task" },
    }) |args| {
        const parsed = parseLoopCommand(std.testing.allocator, args, true, "");
        const run_options = parsed.ok.run;
        defer std.testing.allocator.free(run_options.prompt);
        try std.testing.expectEqualStrings("/tool with spaces", run_options.backend_bin.?);
    }
    try std.testing.expect(
        parseLoopCommand(std.testing.allocator, &.{"--backend-bin="}, true, "") == .err,
    );
    try std.testing.expect(
        parseLoopCommand(std.testing.allocator, &.{"--backend-bin"}, true, "") == .err,
    );
}

test "verifier CLI arguments remain isolated and preserve native-default selections" {
    const a = std.testing.allocator;
    const parsed = parseLoopCommand(
        a,
        &.{
            "task",
            "--verifier-model=",
            "--verifier-bin=",
            "--verifier-arg=--example",
            "--verifier-arg",
            "literal value",
            "--",
            "--worker-only",
        },
        true,
        "",
    );
    const run_options = parsed.ok.run;
    defer deinitParsedRun(a, run_options);
    try std.testing.expect(run_options.verifier_options.model_explicit);
    try std.testing.expect(run_options.verifier_options.model == null);
    try std.testing.expect(run_options.verifier_options.backend_bin_explicit);
    try std.testing.expect(run_options.verifier_options.backend_bin == null);
    try std.testing.expectEqual(@as(usize, 2), run_options.verifier_options.args.len);
    try std.testing.expectEqualStrings("--example", run_options.verifier_options.args[0]);
    try std.testing.expectEqualStrings("literal value", run_options.verifier_options.args[1]);
    try std.testing.expectEqualStrings("--worker-only", run_options.extra_backend_args[0]);
    for ([_][]const u8{
        "--verifier=agy",
        "--verifier-model=m",
        "--verifier-bin=tool",
        "--verifier-arg=--foo",
    }) |flag| {
        try std.testing.expect(
            parseLoopCommand(a, &.{ "task", "--no-verify", flag }, true, "") == .err,
        );
    }
}

test "verifier argument allocation cleans success and every parser failure" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |malformed| {
        var completed = false;
        for (0..32) |fail_index| {
            var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
            const args: []const []const u8 = if (malformed) &.{
                "--verifier-arg=a",
                "--verifier-arg=b",
                "--unknown",
            } else &.{ "task", "words", "--verifier-arg=a", "--verifier-arg=b" };
            const parsed = parseLoopCommand(failing.allocator(), args, true, "");
            switch (parsed) {
                .ok => |command| deinitParsedRun(failing.allocator(), command.run),
                .err => {},
            }
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            if (!failing.has_induced_failure) {
                completed = true;
                break;
            }
        }
        try std.testing.expect(completed);
    }
}

test "run and resume parse explicit sandbox without approval bypass" {
    for (std.meta.tags(SandboxPolicy)) |policy| {
        const flag = try std.fmt.allocPrint(
            std.testing.allocator,
            "--sandbox={s}",
            .{@tagName(policy)},
        );
        defer std.testing.allocator.free(flag);
        const parsed = parseLoopCommand(std.testing.allocator, &.{ "task", flag }, true, "");
        try std.testing.expect(parsed == .ok);
        defer deinitParsedRun(std.testing.allocator, parsed.ok.run);
        try std.testing.expectEqual(policy, parsed.ok.run.sandbox.?);
        try std.testing.expect(!parsed.ok.run.yolo);
        const resumed = parseLoopCommand(
            std.testing.allocator,
            &.{ "resume", "--last", "--sandbox", @tagName(policy) },
            true,
            "",
        );
        try std.testing.expect(resumed == .ok);
        try std.testing.expectEqual(policy, resumed.ok.@"resume".sandbox.?);
        try std.testing.expect(!resumed.ok.@"resume".yolo);
    }
    const yolo = parseLoopCommand(
        std.testing.allocator,
        &.{ "resume", "saved-id", "--yolo" },
        true,
        "",
    );
    try std.testing.expect(yolo.ok.@"resume".yolo);
    try std.testing.expect(yolo.ok.@"resume".sandbox == null);
    for ([_][]const []const u8{
        &.{ "task", "--sandbox=workspace-write", "--yolo" },
        &.{ "--yolo", "--sandbox", "read-only", "task" },
        &.{ "resume", "--sandbox=backend-default", "--yolo" },
        &.{ "resume", "--yolo", "--sandbox", "danger-full-access" },
        &.{ "--sandbox=1", "task" },
        &.{ "--sandbox", "full", "task" },
        &.{ "resume", "--sandbox" },
        &.{ "resume", "--sandbox=" },
    }) |args| try std.testing.expect(parseLoopCommand(
        std.testing.allocator,
        args,
        true,
        "",
    ) == .err);
}

test "resume accepts only presence-aware execution overrides" {
    const a = std.testing.allocator;
    const parsed = parseLoopCommand(
        a,
        &.{
            "resume",
            "--last",
            "--objective",
            "repair",
            "--env",
            "JAVA_HOME=/jdk=a",
            "--env=EMPTY=",
            "--env-file",
            "one.env",
            "--env-file=two.env",
            "--path-prepend",
            "bin1",
            "--path-prepend=bin2",
            "--backend-bin=./worker",
            "--verifier-bin=",
            "--model=",
            "--verifier-model=check",
            "--reasoning-effort=high",
            "--verifier-reasoning-effort=",
            "--log-dir=logs",
        },
        true,
        "",
    );
    try std.testing.expect(parsed == .ok);
    const value = parsed.ok.@"resume";
    defer deinitParsedResume(a, value);
    try std.testing.expect(value.last);
    try std.testing.expectEqualStrings("repair", value.objective.?);
    try std.testing.expectEqualStrings("/jdk=a", value.env[0].value);
    try std.testing.expectEqualStrings("", value.env[1].value);
    try std.testing.expectEqual(@as(usize, 2), value.env_files.len);
    try std.testing.expectEqual(@as(usize, 2), value.path_prepend.len);
    try std.testing.expect(value.path_prepend_explicit);
    try std.testing.expectEqualStrings("./worker", value.backend_bin.?);
    try std.testing.expect(value.verifier_bin_explicit and value.verifier_bin == null);
    try std.testing.expect(value.model_explicit and value.model == null);
    try std.testing.expectEqualStrings("check", value.verifier_model.?);
    try std.testing.expectEqualStrings("high", value.reasoning_effort.?);
    try std.testing.expect(
        value.verifier_reasoning_explicit and value.verifier_reasoning_effort == null,
    );
    try std.testing.expectEqualStrings("logs", value.log_dir.?);
    for ([_][]const u8{
        "--config=x",
        "--prompt-file=x",
        "--backend=agy",
        "--verifier=droid",
        "--max-turns=2",
        "--token-budget=2",
        "new prompt",
    }) |flag| {
        try std.testing.expect(parseLoopCommand(a, &.{ "resume", "id", flag }, true, "") == .err);
    }
    try std.testing.expect(
        parseLoopCommand(a, &.{ "resume", "id", "--env=MATCHA_LOOP_ID=other" }, true, "") == .err,
    );
    try std.testing.expect(
        parseLoopCommand(a, &.{ "resume", "id", "--env=BAD-NAME=value" }, true, "") == .err,
    );
    try std.testing.expect(parseLoopCommand(a, &.{ "resume", "id", "--env" }, true, "") == .err);
    try std.testing.expect(parseLoopCommand(a, &.{ "resume", "id", "--last" }, true, "") == .err);
}

test "resume parser frees partial override arrays on allocation failure" {
    const a = std.testing.allocator;
    var completed = false;
    for (0..64) |fail_index| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        const parsed = parseLoopCommand(
            failing.allocator(),
            &.{ "resume", "id", "--env=A=1", "--env=B=2", "--env-file=one", "--path-prepend=bin" },
            true,
            "",
        );
        switch (parsed) {
            .ok => |command| deinitParsedResume(failing.allocator(), command.@"resume"),
            .err => {},
        }
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (!failing.has_induced_failure) {
            completed = true;
            break;
        }
    }
    try std.testing.expect(completed);
}

test "run parser accepts repeatable environment and reasoning settings" {
    const a = std.testing.allocator;
    const parsed = parseLoopCommand(
        a,
        &.{
            "task",
            "--env=A=first",
            "--env=A=second",
            "--env-file=one.env",
            "--path-prepend=bin-one",
            "--path-prepend=bin-two",
            "--reasoning-effort=high",
            "--verifier-reasoning-effort=medium",
        },
        true,
        "",
    );
    try std.testing.expect(parsed == .ok);
    const run_options = parsed.ok.run;
    defer deinitParsedRun(a, run_options);
    try std.testing.expectEqual(@as(usize, 2), run_options.env.len);
    try std.testing.expectEqualStrings("second", run_options.env[1].value);
    try std.testing.expectEqualStrings("one.env", run_options.env_files[0]);
    try std.testing.expectEqualStrings("bin-two", run_options.path_prepend[1]);
    try std.testing.expectEqualStrings("high", run_options.reasoning_effort.?);
    try std.testing.expectEqualStrings("medium", run_options.verifier_options.reasoning_effort.?);
}
