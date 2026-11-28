const std = @import("std");
const subject = @import("../../src/loop/loop_options.zig");
const BackendKind = subject.BackendKind;
const ContextMode = subject.ContextMode;
const OutputMode = subject.OutputMode;
const SandboxPolicy = subject.SandboxPolicy;
const deinitParsedResume = subject.deinitParsedResume;
const deinitParsedRun = subject.deinitParsedRun;
const parseCompactPercent = subject.parseCompactPercent;
const parseLoopCommand = subject.parseLoopCommand;
const validCompactThreshold = subject.validCompactThreshold;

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

test "run context mode flags record explicit selections" {
    const a = std.testing.allocator;
    for ([_][]const []const u8{
        &.{ "task", "--context-mode", "fresh" },
        &.{ "task", "--context-mode=fresh" },
        &.{ "task", "--fresh-context" },
    }) |args| {
        const parsed = parseLoopCommand(a, args, true, "");
        try std.testing.expect(parsed == .ok);
        const run_options = parsed.ok.run;
        defer deinitParsedRun(a, run_options);
        try std.testing.expectEqual(ContextMode.fresh, run_options.context_mode);
        try std.testing.expect(run_options.context_mode_explicit);
        try std.testing.expect(run_options.compact_threshold_pct == null);
        try std.testing.expect(!run_options.compact_threshold_explicit);
        try std.testing.expect(!run_options.skip_tui);
    }
    const continued = parseLoopCommand(a, &.{ "task", "--context-mode=continue" }, true, "");
    try std.testing.expect(continued == .ok);
    defer deinitParsedRun(a, continued.ok.run);
    try std.testing.expectEqual(ContextMode.@"continue", continued.ok.run.context_mode);
    try std.testing.expect(continued.ok.run.context_mode_explicit);
}

test "run without context flags keeps continue defaults" {
    const a = std.testing.allocator;
    const parsed = parseLoopCommand(a, &.{"task"}, true, "");
    try std.testing.expect(parsed == .ok);
    const run_options = parsed.ok.run;
    defer deinitParsedRun(a, run_options);
    try std.testing.expectEqual(ContextMode.@"continue", run_options.context_mode);
    try std.testing.expect(!run_options.context_mode_explicit);
    try std.testing.expect(run_options.compact_threshold_pct == null);
    try std.testing.expect(!run_options.compact_threshold_explicit);
    try std.testing.expect(run_options.context_window == null);
    try std.testing.expect(!run_options.context_window_explicit);
    try std.testing.expect(run_options.turn_timeout_seconds == null);
    try std.testing.expect(!run_options.turn_timeout_explicit);
    try std.testing.expect(!run_options.skip_tui);
}

test "compact threshold parsing accepts percents and rejects out of range" {
    try std.testing.expectEqual(@as(?u8, 1), parseCompactPercent("1"));
    try std.testing.expectEqual(@as(?u8, 1), parseCompactPercent("1%"));
    try std.testing.expectEqual(@as(?u8, 75), parseCompactPercent("75"));
    try std.testing.expectEqual(@as(?u8, 75), parseCompactPercent("75%"));
    try std.testing.expectEqual(@as(?u8, 100), parseCompactPercent("100"));
    try std.testing.expectEqual(@as(?u8, 100), parseCompactPercent("100%"));
    try std.testing.expect(parseCompactPercent("0") == null);
    try std.testing.expect(parseCompactPercent("0%") == null);
    try std.testing.expect(parseCompactPercent("101") == null);
    try std.testing.expect(parseCompactPercent("-5") == null);
    try std.testing.expect(parseCompactPercent("%") == null);
    try std.testing.expect(parseCompactPercent("") == null);
    try std.testing.expect(parseCompactPercent("7x") == null);
    try std.testing.expect(parseCompactPercent("75%%") == null);
    try std.testing.expect(validCompactThreshold(1));
    try std.testing.expect(validCompactThreshold(100));
    try std.testing.expect(!validCompactThreshold(0));
    try std.testing.expect(!validCompactThreshold(101));
}

test "run compact threshold parses numbers percents and clear tokens" {
    const a = std.testing.allocator;
    for ([_][]const []const u8{
        &.{ "task", "--compact-threshold", "80" },
        &.{ "task", "--compact-threshold=80" },
        &.{ "task", "--compact-threshold", "80%" },
        &.{ "task", "--compact-threshold=80%" },
    }) |args| {
        const parsed = parseLoopCommand(a, args, true, "");
        try std.testing.expect(parsed == .ok);
        const run_options = parsed.ok.run;
        defer deinitParsedRun(a, run_options);
        try std.testing.expectEqual(@as(?u8, 80), run_options.compact_threshold_pct);
        try std.testing.expect(run_options.compact_threshold_explicit);
        try std.testing.expectEqual(ContextMode.@"continue", run_options.context_mode);
    }
    for ([_][]const []const u8{
        &.{ "task", "--compact-threshold", "off" },
        &.{ "task", "--compact-threshold=none" },
    }) |args| {
        const parsed = parseLoopCommand(a, args, true, "");
        try std.testing.expect(parsed == .ok);
        const run_options = parsed.ok.run;
        defer deinitParsedRun(a, run_options);
        try std.testing.expect(run_options.compact_threshold_pct == null);
        try std.testing.expect(run_options.compact_threshold_explicit);
    }
    const fresh_clear = parseLoopCommand(
        a,
        &.{ "task", "--fresh-context", "--compact-threshold", "off" },
        true,
        "",
    );
    try std.testing.expect(fresh_clear == .ok);
    defer deinitParsedRun(a, fresh_clear.ok.run);
    try std.testing.expectEqual(ContextMode.fresh, fresh_clear.ok.run.context_mode);
    try std.testing.expect(fresh_clear.ok.run.compact_threshold_pct == null);
    try std.testing.expect(fresh_clear.ok.run.compact_threshold_explicit);
}

test "context mode and compact threshold combinations respect flag order" {
    const a = std.testing.allocator;
    const repeated = parseLoopCommand(
        a,
        &.{ "task", "--context-mode", "fresh", "--fresh-context" },
        true,
        "",
    );
    try std.testing.expect(repeated == .ok);
    defer deinitParsedRun(a, repeated.ok.run);
    try std.testing.expectEqual(ContextMode.fresh, repeated.ok.run.context_mode);
    try std.testing.expect(repeated.ok.run.context_mode_explicit);
    try std.testing.expect(repeated.ok.run.compact_threshold_pct == null);
    try std.testing.expect(!repeated.ok.run.compact_threshold_explicit);

    const continued = parseLoopCommand(
        a,
        &.{ "task", "--context-mode=continue", "--compact-threshold", "80" },
        true,
        "",
    );
    try std.testing.expect(continued == .ok);
    defer deinitParsedRun(a, continued.ok.run);
    try std.testing.expectEqual(ContextMode.@"continue", continued.ok.run.context_mode);
    try std.testing.expectEqual(@as(?u8, 80), continued.ok.run.compact_threshold_pct);
    try std.testing.expect(continued.ok.run.compact_threshold_explicit);

    try std.testing.expect(switch (parseLoopCommand(
        a,
        &.{ "task", "--compact-threshold", "80", "--fresh-context" },
        true,
        "",
    )) {
        .err => |e| e == .invalid_loop_arguments,
        else => false,
    });
}

test "run turn timeout parses durations and clear tokens" {
    const a = std.testing.allocator;
    for ([_][]const []const u8{
        &.{ "task", "--turn-timeout", "5m" },
        &.{ "task", "--turn-timeout=5m" },
        &.{ "task", "--turn-timeout", "90s" },
        &.{ "task", "--turn-timeout=2h" },
    }) |args| {
        const parsed = parseLoopCommand(a, args, true, "");
        try std.testing.expect(parsed == .ok);
        const run_options = parsed.ok.run;
        defer deinitParsedRun(a, run_options);
        try std.testing.expect(run_options.turn_timeout_seconds != null);
        try std.testing.expect(run_options.turn_timeout_seconds.? > 0);
        try std.testing.expect(run_options.turn_timeout_explicit);
        try std.testing.expect(run_options.timeout_seconds == null);
    }
    const five_minutes = parseLoopCommand(a, &.{ "task", "--turn-timeout", "5m" }, true, "");
    try std.testing.expect(five_minutes == .ok);
    defer deinitParsedRun(a, five_minutes.ok.run);
    try std.testing.expectEqual(@as(?u64, 300), five_minutes.ok.run.turn_timeout_seconds);
    for ([_][]const []const u8{
        &.{ "task", "--turn-timeout", "off" },
        &.{ "task", "--turn-timeout=unlimited" },
    }) |args| {
        const parsed = parseLoopCommand(a, args, true, "");
        try std.testing.expect(parsed == .ok);
        const run_options = parsed.ok.run;
        defer deinitParsedRun(a, run_options);
        try std.testing.expect(run_options.turn_timeout_seconds == null);
        try std.testing.expect(run_options.turn_timeout_explicit);
    }
}

test "run context window accepts positive token counts" {
    const a = std.testing.allocator;
    for ([_][]const []const u8{
        &.{ "task", "--context-window", "200000" },
        &.{ "task", "--context-window=200000" },
    }) |args| {
        const parsed = parseLoopCommand(a, args, true, "");
        try std.testing.expect(parsed == .ok);
        const run_options = parsed.ok.run;
        defer deinitParsedRun(a, run_options);
        try std.testing.expectEqual(@as(?u64, 200000), run_options.context_window);
        try std.testing.expect(run_options.context_window_explicit);
    }
}

test "run yes flags skip the startup tui" {
    const a = std.testing.allocator;
    for ([_][]const []const u8{
        &.{ "task", "-y" },
        &.{ "task", "--yes" },
        &.{ "-y", "task" },
    }) |args| {
        const parsed = parseLoopCommand(a, args, true, "");
        try std.testing.expect(parsed == .ok);
        const run_options = parsed.ok.run;
        defer deinitParsedRun(a, run_options);
        try std.testing.expect(run_options.skip_tui);
        try std.testing.expectEqual(ContextMode.@"continue", run_options.context_mode);
    }
}

test "invalid context and timeout values return usage errors" {
    const a = std.testing.allocator;
    for ([_][]const []const u8{
        &.{ "task", "--compact-threshold", "0" },
        &.{ "task", "--compact-threshold=0%" },
        &.{ "task", "--compact-threshold", "101" },
        &.{ "task", "--compact-threshold=101%" },
        &.{ "task", "--compact-threshold=bogus" },
        &.{ "task", "--turn-timeout", "0s" },
        &.{ "task", "--turn-timeout=0m" },
        &.{ "task", "--turn-timeout=bogus" },
        &.{ "task", "--context-window", "0" },
        &.{ "task", "--context-window=bogus" },
        &.{ "task", "--context-mode=bogus" },
        &.{ "task", "--context-mode", "" },
        &.{ "task", "--fresh-context", "--compact-threshold", "80" },
        &.{ "task", "--context-mode=fresh", "--compact-threshold=80%" },
        &.{ "task", "--fresh-context", "--context-mode", "continue" },
        &.{ "task", "--context-mode=continue", "--fresh-context" },
    }) |args| {
        const parsed = parseLoopCommand(a, args, true, "");
        try std.testing.expect(parsed == .err);
    }
    try std.testing.expect(switch (parseLoopCommand(
        a,
        &.{ "task", "--context-mode=sideways" },
        true,
        "",
    )) {
        .err => |e| e == .invalid_loop_arguments,
        else => false,
    });
    try std.testing.expect(switch (parseLoopCommand(
        a,
        &.{ "task", "--turn-timeout", "0s" },
        true,
        "",
    )) {
        .err => |e| e == .invalid_duration,
        else => false,
    });
    try std.testing.expect(switch (parseLoopCommand(
        a,
        &.{ "task", "--fresh-context", "--compact-threshold", "80" },
        true,
        "",
    )) {
        .err => |e| e == .invalid_loop_arguments,
        else => false,
    });
}

test "context and timeout flags reject missing trailing values" {
    const a = std.testing.allocator;
    for ([_][]const u8{
        "--context-mode",
        "--compact-threshold",
        "--turn-timeout",
        "--context-window",
    }) |flag| {
        try std.testing.expect(switch (parseLoopCommand(
            a,
            &.{ "task", flag },
            true,
            "",
        )) {
            .err => |e| e == .missing_value,
            else => false,
        });
        try std.testing.expect(switch (parseLoopCommand(
            a,
            &.{ "resume", "id", flag },
            true,
            "",
        )) {
            .err => |e| e == .missing_value,
            else => false,
        });
    }
}

test "resume parses configure and context patches" {
    const a = std.testing.allocator;
    const parsed = parseLoopCommand(
        a,
        &.{
            "resume",
            "--last",
            "-i",
            "--turn-timeout",
            "10m",
            "--context-mode",
            "fresh",
            "--compact-threshold",
            "off",
            "--context-window=200000",
        },
        true,
        "",
    );
    try std.testing.expect(parsed == .ok);
    const resume_options = parsed.ok.@"resume";
    defer deinitParsedResume(a, resume_options);
    try std.testing.expect(resume_options.last);
    try std.testing.expect(resume_options.configure);
    try std.testing.expect(resume_options.context_mode != null);
    try std.testing.expectEqual(ContextMode.fresh, resume_options.context_mode.?);
    try std.testing.expectEqual(@as(?u64, 600), resume_options.turn_timeout_seconds);
    try std.testing.expect(resume_options.turn_timeout_explicit);
    try std.testing.expect(resume_options.compact_threshold_pct == null);
    try std.testing.expect(resume_options.compact_threshold_explicit);
    try std.testing.expectEqual(@as(?u64, 200000), resume_options.context_window);
    try std.testing.expect(resume_options.context_window_explicit);
}

test "resume defaults leave context patches untouched" {
    const a = std.testing.allocator;
    const parsed = parseLoopCommand(a, &.{ "resume", "id" }, true, "");
    try std.testing.expect(parsed == .ok);
    const resume_options = parsed.ok.@"resume";
    defer deinitParsedResume(a, resume_options);
    try std.testing.expect(!resume_options.configure);
    try std.testing.expect(resume_options.context_mode == null);
    try std.testing.expect(resume_options.compact_threshold_pct == null);
    try std.testing.expect(!resume_options.compact_threshold_explicit);
    try std.testing.expect(resume_options.turn_timeout_seconds == null);
    try std.testing.expect(!resume_options.turn_timeout_explicit);
    try std.testing.expect(resume_options.context_window == null);
    try std.testing.expect(!resume_options.context_window_explicit);
}

test "resume configure long form and percent threshold parse" {
    const a = std.testing.allocator;
    const parsed = parseLoopCommand(
        a,
        &.{
            "resume",
            "id",
            "--configure",
            "--compact-threshold",
            "60%",
            "--context-mode=continue",
        },
        true,
        "",
    );
    try std.testing.expect(parsed == .ok);
    const resume_options = parsed.ok.@"resume";
    defer deinitParsedResume(a, resume_options);
    try std.testing.expect(resume_options.configure);
    try std.testing.expectEqual(@as(?u8, 60), resume_options.compact_threshold_pct);
    try std.testing.expect(resume_options.compact_threshold_explicit);
    try std.testing.expectEqual(ContextMode.@"continue", resume_options.context_mode.?);
}

test "resume rejects invalid context and timeout patches" {
    const a = std.testing.allocator;
    for ([_][]const []const u8{
        &.{ "resume", "id", "--context-mode", "bogus" },
        &.{ "resume", "id", "--compact-threshold=0" },
        &.{ "resume", "id", "--compact-threshold=101" },
        &.{ "resume", "id", "--turn-timeout=0s" },
        &.{ "resume", "id", "--context-window=0" },
        &.{ "resume", "id", "--context-window=nope" },
    }) |args| {
        const parsed = parseLoopCommand(a, args, true, "");
        try std.testing.expect(parsed == .err);
    }
}
