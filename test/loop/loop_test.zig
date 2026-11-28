const std = @import("std");
const subject = @import("../../src/loop/loop.zig");
const Clock = subject.Clock;
const ExitCode = subject.ExitCode;
const Services = subject.Services;
const SignalGuard = subject.SignalGuard;
const Sleeper = subject.Sleeper;
const backend = subject.backend;
const etiquette = subject.etiquette;
const loopSignalHandler = subject.loopSignalHandler;
const loop_log = subject.loop_log;
const options = subject.options;
const resumeLoop = subject.resumeLoop;
const resumeLoopWithOptions = subject.resumeLoopWithOptions;
const resumeLoopWithPolicy = subject.resumeLoopWithPolicy;
const roleSettings = subject.roleSettings;
const run = subject.run;
const runExisting = subject.runExisting;
const runOptionsFromState = subject.runOptionsFromState;
const signalWasCaught = subject.signalWasCaught;
const store_mod = subject.store_mod;

test "resume options come only from captured snapshot, including legacy shared verifier settings" {
    const state: store_mod.LoopState = .{
        .schema_version = 1,
        .id = "legacy-0001",
        .backend = .codex,
        .verifier_backend = .agy,
        .model = "captured-model",
        .cwd = "/saved/project",
        .objective = "captured objective",
        .started_at_ms = 1,
        .updated_at_ms = 2,
        .max_turns = 7,
        .token_budget = 900,
        .timeout_seconds = 60,
        .context_mode = .fresh,
        .compact_threshold_pct = 75,
        .context_window = 120_000,
        .turn_timeout_seconds = 45,
        .extra_args = &.{ "--legacy", "value" },
    };
    const options_from_state = runOptionsFromState(state);
    try std.testing.expectEqual(options.BackendKind.codex, options_from_state.backend);
    try std.testing.expectEqual(options.BackendKind.agy, options_from_state.verifier.?);
    try std.testing.expectEqualStrings("captured-model", options_from_state.model.?);
    try std.testing.expectEqualStrings("captured objective", options_from_state.prompt);
    try std.testing.expectEqual(@as(u32, 7), options_from_state.max_turns.?);
    try std.testing.expectEqual(@as(u64, 900), options_from_state.token_budget.?);
    try std.testing.expectEqual(@as(u64, 60), options_from_state.timeout_seconds.?);
    try std.testing.expectEqualStrings("--legacy", options_from_state.extra_backend_args[0]);
    try std.testing.expectEqual(options.ContextMode.fresh, options_from_state.context_mode);
    try std.testing.expect(options_from_state.context_mode_explicit);
    try std.testing.expectEqual(@as(?u8, 75), options_from_state.compact_threshold_pct);
    try std.testing.expect(options_from_state.compact_threshold_explicit);
    try std.testing.expectEqual(@as(?u64, 120_000), options_from_state.context_window);
    try std.testing.expect(options_from_state.context_window_explicit);
    try std.testing.expectEqual(@as(?u64, 45), options_from_state.turn_timeout_seconds);
    try std.testing.expect(options_from_state.turn_timeout_explicit);
}

test "resume overrides persist across invocations and follow same-backend inheritance" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const store_dir = try std.fmt.allocPrint(a, "{s}/loops", .{root});
    defer a.free(store_dir);
    const log_dir = try std.fmt.allocPrint(a, "{s}/new-logs", .{root});
    defer a.free(log_dir);
    const old_log_dir = try std.fmt.allocPrint(a, "{s}/old-logs", .{root});
    defer a.free(old_log_dir);
    const env_file = try std.fmt.allocPrint(a, "{s}/new.env", .{root});
    defer a.free(env_file);
    try tmp.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "new.env", .data = "NEW_VAR=from-file\nJAVA_HOME=from-file\n" },
    );
    var store = try store_mod.Store.init(a, std.testing.io, store_dir);
    defer store.deinit(std.testing.allocator);
    const id = "resume-overrides";
    var prior_pair = try loop_log.open(a, std.testing.io, old_log_dir, id);
    try prior_pair.record(a, std.testing.io, id, "prior", "keep this invocation");
    try prior_pair.sync(std.testing.io, .final_sync);
    const prior_invocation = try a.dupe(u8, prior_pair.invocation_id);
    defer a.free(prior_invocation);
    prior_pair.deinit(a, std.testing.io);
    const old_event_path = try std.fmt.allocPrint(
        a,
        "{s}/{s}.jsonl",
        .{ old_log_dir, prior_invocation },
    );
    defer a.free(old_event_path);
    const old_events = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        old_event_path,
        a,
        .unlimited,
    );
    defer a.free(old_events);
    try store.createLoop(
        std.testing.allocator,
        .{
            .id = id,
            .status = .paused,
            .backend = .codex,
            .verifier_backend = .codex,
            .separate_verifier_settings = true,
            .backend_bin = "/bin/sh",
            .model = "old-model",
            .log_dir = old_log_dir,
            .last_invocation_id = prior_invocation,
            .cwd = "/saved/child",
            .objective = "old objective",
            .worker_session_id = "saved-session",
            .blocked_strikes = 2,
            .last_blocker_summary = "old blocker",
            .started_at_ms = 1,
            .updated_at_ms = 1,
            .env = &.{.{ .key = "JAVA_HOME", .value = "captured" }},
        },
    );
    var environment = std.process.Environ.Map.init(a);
    defer environment.deinit();
    try environment.put("PATH", "/bin:/usr/bin");
    try environment.put("UNRELATED", "first");
    try environment.put("JAVA_HOME", "ambient");
    var output = std.Io.Writer.Allocating.init(a);
    defer output.deinit();
    var diagnostic = std.Io.Writer.Allocating.init(a);
    defer diagnostic.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .worker_interrupted, .worker_interrupted },
    };
    defer fake.deinit(a);
    const services: Services = .{
        .allocator = a,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .stderr = &diagnostic.writer,
    };
    try std.testing.expectEqual(
        ExitCode.failure,
        try resumeLoopWithOptions(
            services,
            id,
            .{
                .objective = "new objective",
                .backend_bin = "/bin/cat",
                .model = "new-model",
                .model_explicit = true,
                .reasoning_effort = "high",
                .reasoning_explicit = true,
                .env_files = &.{env_file},
                .env = &.{.{ .key = "JAVA_HOME", .value = "/new-jdk" }},
                .path_prepend = &.{"./new-bin"},
                .path_prepend_explicit = true,
                .log_dir = log_dir,
            },
        ),
    );
    try std.testing.expectEqual(@as(usize, 1), fake.calls.items.len);
    try std.testing.expectEqualStrings("/new-jdk", fake.calls.items[0].java_home.?);
    try std.testing.expect(std.mem.indexOf(
        u8,
        fake.calls.items[0].prompt,
        "new objective",
    ) != null);
    try std.testing.expectEqualStrings("first", fake.calls.items[0].unrelated.?);
    try std.testing.expect(std.mem.indexOf(
        u8,
        fake.calls.items[0].child_path.?,
        "new-bin",
    ) != null);
    var first = try store.loadState(std.testing.allocator, id);
    defer first.deinit();
    try std.testing.expectEqualStrings("new objective", first.value.objective);
    try std.testing.expectEqual(@as(u8, 0), first.value.blocked_strikes);
    try std.testing.expectEqualStrings("saved-session", first.value.worker_session_id.?);
    try std.testing.expectEqualStrings("/saved/child", first.value.cwd);
    try std.testing.expectEqualStrings("/bin/cat", first.value.backend_bin.?);
    try std.testing.expectEqualStrings("new-model", roleSettings(first.value, .verifier).model.?);
    try std.testing.expectEqualStrings(
        "high",
        roleSettings(first.value, .verifier).reasoning_effort.?,
    );
    try std.testing.expectEqualStrings(
        "/bin/cat",
        roleSettings(first.value, .verifier).backend_bin.?,
    );
    const invocation_cwd = try std.process.currentPathAlloc(std.testing.io, a);
    defer a.free(invocation_cwd);
    const absolute_log_dir = try std.fs.path.resolve(a, &.{ invocation_cwd, log_dir });
    defer a.free(absolute_log_dir);
    try std.testing.expectEqualStrings(absolute_log_dir, first.value.log_dir.?);
    const old_events_after = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        old_event_path,
        a,
        .unlimited,
    );
    defer a.free(old_events_after);
    try std.testing.expectEqualStrings(old_events, old_events_after);
    try std.testing.expect(!std.mem.eql(u8, prior_invocation, first.value.last_invocation_id.?));
    try std.Io.Dir.cwd().deleteFile(std.testing.io, env_file);
    try environment.put("UNRELATED", "second");
    try environment.put("JAVA_HOME", "new-ambient");
    try environment.put("PATH", "/new-ambient-bin:/bin");
    try std.testing.expectEqual(
        ExitCode.failure,
        try resumeLoopWithOptions(
            services,
            id,
            .{ .verifier_reasoning_effort = "medium", .verifier_reasoning_explicit = true },
        ),
    );
    try std.testing.expectEqual(@as(usize, 2), fake.calls.items.len);
    try std.testing.expectEqualStrings("/new-jdk", fake.calls.items[1].java_home.?);
    try std.testing.expectEqualStrings("second", fake.calls.items[1].unrelated.?);
    try std.testing.expect(
        std.mem.indexOf(u8, fake.calls.items[1].child_path.?, "/new-ambient-bin") != null,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        fake.calls.items[1].child_path.?,
        "new-bin",
    ) != null);
    var second = try store.loadState(std.testing.allocator, id);
    defer second.deinit();
    try std.testing.expectEqualStrings(
        "medium",
        roleSettings(second.value, .verifier).reasoning_effort.?,
    );
    try std.testing.expectEqualStrings(
        "high",
        roleSettings(second.value, .worker).reasoning_effort.?,
    );
    try std.testing.expectEqual(options.BackendKind.codex, second.value.backend);
    try std.testing.expectEqual(options.BackendKind.codex, second.value.verifier_backend.?);
}

test "resume patches persist context mode compaction window and turn timeout" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const store_dir = try std.fmt.allocPrint(a, "{s}/loops", .{root});
    defer a.free(store_dir);
    var store = try store_mod.Store.init(a, std.testing.io, store_dir);
    defer store.deinit(std.testing.allocator);
    const cwd = try std.process.currentPathAlloc(std.testing.io, a);
    defer a.free(cwd);
    var environment = std.process.Environ.Map.init(a);
    defer environment.deinit();
    try environment.put("PATH", "/bin:/usr/bin");
    var output = std.Io.Writer.Allocating.init(a);
    defer output.deinit();
    var diagnostic = std.Io.Writer.Allocating.init(a);
    defer diagnostic.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .worker_complete, .worker_complete },
    };
    defer fake.deinit(a);
    const services: Services = .{
        .allocator = a,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .stderr = &diagnostic.writer,
    };
    try store.createLoop(std.testing.allocator, .{
        .id = "context-patch-01",
        .status = .paused,
        .backend = .codex,
        .backend_bin = "/bin/sh",
        .verify_enabled = false,
        .cwd = cwd,
        .objective = "patch context settings",
        .worker_session_id = "stale-continue-session",
        .last_turn_input_tokens = 4200,
        .turns_completed = 2,
        .started_at_ms = 1,
        .updated_at_ms = 1,
    });
    try std.testing.expectEqual(
        ExitCode.ok,
        try resumeLoopWithOptions(services, "context-patch-01", .{
            .context_mode = .fresh,
            .compact_threshold_pct = 70,
            .compact_threshold_explicit = true,
            .context_window = 150_000,
            .context_window_explicit = true,
            .turn_timeout_seconds = 120,
            .turn_timeout_explicit = true,
        }),
    );
    var patched = try store.loadState(std.testing.allocator, "context-patch-01");
    defer patched.deinit();
    try std.testing.expectEqual(options.ContextMode.fresh, patched.value.context_mode);
    try std.testing.expectEqual(@as(?u8, 70), patched.value.compact_threshold_pct);
    try std.testing.expectEqual(@as(?u64, 150_000), patched.value.context_window);
    try std.testing.expectEqual(@as(?u64, 120), patched.value.turn_timeout_seconds);
    try std.testing.expect(patched.value.worker_session_id == null);
    try std.testing.expectEqual(@as(u64, 0), patched.value.last_turn_input_tokens);

    try store.createLoop(std.testing.allocator, .{
        .id = "context-patch-02",
        .status = .paused,
        .backend = .codex,
        .backend_bin = "/bin/sh",
        .verify_enabled = false,
        .cwd = cwd,
        .objective = "clear context settings",
        .context_mode = .fresh,
        .compact_threshold_pct = 90,
        .context_window = 100_000,
        .turn_timeout_seconds = 60,
        .turns_completed = 2,
        .started_at_ms = 1,
        .updated_at_ms = 1,
    });
    try std.testing.expectEqual(
        ExitCode.ok,
        try resumeLoopWithOptions(services, "context-patch-02", .{
            .context_mode = .@"continue",
            .compact_threshold_pct = null,
            .compact_threshold_explicit = true,
            .context_window = null,
            .context_window_explicit = true,
            .turn_timeout_seconds = null,
            .turn_timeout_explicit = true,
        }),
    );
    var cleared = try store.loadState(std.testing.allocator, "context-patch-02");
    defer cleared.deinit();
    try std.testing.expectEqual(options.ContextMode.@"continue", cleared.value.context_mode);
    try std.testing.expect(cleared.value.compact_threshold_pct == null);
    try std.testing.expect(cleared.value.context_window == null);
    try std.testing.expect(cleared.value.turn_timeout_seconds == null);
    try std.testing.expectEqual(@as(usize, 2), fake.calls.items.len);
}

test "invalid resume candidate leaves durable snapshot and objective untouched" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const store_dir = try std.fmt.allocPrint(a, "{s}/loops", .{root});
    defer a.free(store_dir);
    const bad_env = try std.fmt.allocPrint(a, "{s}/bad.env", .{root});
    defer a.free(bad_env);
    const file_destination = try std.fmt.allocPrint(a, "{s}/regular-file", .{root});
    defer a.free(file_destination);
    try tmp.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "bad.env", .data = "BROKEN=\"unterminated\n" },
    );
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "regular-file", .data = "keep" });
    var store = try store_mod.Store.init(a, std.testing.io, store_dir);
    defer store.deinit(std.testing.allocator);
    const id = "invalid-resume";
    const cwd = try std.process.currentPathAlloc(std.testing.io, a);
    defer a.free(cwd);
    try store.createLoop(
        std.testing.allocator,
        .{
            .id = id,
            .status = .paused,
            .backend = .codex,
            .backend_bin = "/bin/sh",
            .verify_enabled = true,
            .cwd = cwd,
            .objective = "original objective",
            .worker_session_id = "original-session",
            .turns_completed = 2,
            .tokens_used = 42,
            .started_at_ms = 1,
            .updated_at_ms = 1,
        },
    );
    const state_path = try std.fmt.allocPrint(a, "{s}/{s}/state.json", .{ store_dir, id });
    defer a.free(state_path);
    const before = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, state_path, a, .unlimited);
    defer a.free(before);
    var environment = std.process.Environ.Map.init(a);
    defer environment.deinit();
    try environment.put("PATH", "/bin:/usr/bin");
    var output = std.Io.Writer.Allocating.init(a);
    defer output.deinit();
    var diagnostic = std.Io.Writer.Allocating.init(a);
    defer diagnostic.deinit();
    var fake = FakeRunner{ .store = &store, .script = &.{}, .validate_executables = true };
    defer fake.deinit(a);
    const services: Services = .{
        .allocator = a,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .stderr = &diagnostic.writer,
    };
    const Case = struct {
        patch: options.ResumeOptions,
        flag: ?[]const u8 = null,
    };
    const cases = [_]Case{
        .{ .patch = .{
            .objective = "wrong",
            .backend_bin = "/definitely/missing/matcha-backend",
        } },
        .{ .patch = .{
            .objective = "wrong",
            .verifier_bin = "/definitely/missing/matcha-verifier",
            .verifier_bin_explicit = true,
        } },
        .{ .patch = .{ .objective = "wrong", .sandbox = .@"read-only" } },
        .{ .patch = .{
            .objective = "wrong",
            .reasoning_effort = "unsupported",
            .reasoning_explicit = true,
        } },
        .{ .patch = .{ .objective = "wrong", .env_files = &.{bad_env} } },
        .{ .patch = .{ .objective = "wrong", .log_dir = file_destination } },
        .{ .patch = .{
            .compact_threshold_pct = 0,
            .compact_threshold_explicit = true,
        }, .flag = "--compact-threshold" },
        .{ .patch = .{
            .compact_threshold_pct = 101,
            .compact_threshold_explicit = true,
        }, .flag = "--compact-threshold" },
        .{ .patch = .{
            .context_window = 0,
            .context_window_explicit = true,
        }, .flag = "--context-window" },
        .{ .patch = .{
            .turn_timeout_seconds = 0,
            .turn_timeout_explicit = true,
        }, .flag = "--turn-timeout" },
    };
    for (cases) |case| {
        const written_before = diagnostic.written().len;
        try std.testing.expectEqual(
            ExitCode.failure,
            try resumeLoopWithOptions(services, id, case.patch),
        );
        if (case.flag) |flag| {
            try std.testing.expect(
                std.mem.indexOf(u8, diagnostic.written()[written_before..], flag) != null,
            );
        }
        const after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, state_path, a, .unlimited);
        defer a.free(after);
        try std.testing.expectEqualStrings(before, after);
    }
    try std.testing.expectEqual(@as(usize, 0), fake.calls.items.len);
}

test "resume candidate frees owned paths and env entries on allocation failure" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const store_dir = try std.fmt.allocPrint(a, "{s}/loops", .{root});
    defer a.free(store_dir);
    const bad_env = try std.fmt.allocPrint(a, "{s}/bad.env", .{root});
    defer a.free(bad_env);
    try tmp.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "bad.env", .data = "A=one\nB=\"broken\n" },
    );
    var store = try store_mod.Store.init(a, std.testing.io, store_dir);
    defer store.deinit(std.testing.allocator);
    const id = "resume-oom";
    const cwd = try std.process.currentPathAlloc(std.testing.io, a);
    defer a.free(cwd);
    try store.createLoop(
        std.testing.allocator,
        .{
            .id = id,
            .status = .paused,
            .backend = .codex,
            .backend_bin = "/bin/sh",
            .verify_enabled = false,
            .cwd = cwd,
            .objective = "original",
            .started_at_ms = 1,
            .updated_at_ms = 1,
        },
    );
    var environment = std.process.Environ.Map.init(a);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(a);
    defer output.deinit();
    var diagnostic = std.Io.Writer.Allocating.init(a);
    defer diagnostic.deinit();
    var fake = FakeRunner{ .store = &store, .script = &.{} };
    defer fake.deinit(a);
    var saw_complete = false;
    for (0..64) |fail_index| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        const services: Services = .{
            .allocator = failing.allocator(),
            .io = std.testing.io,
            .store = &store,
            .parent_environment = &environment,
            .runner = fake.runner(),
            .stdout = &output.writer,
            .stderr = &diagnostic.writer,
        };
        const result = resumeLoopWithOptions(
            services,
            id,
            .{
                .backend_bin = "/bin/cat",
                .env = &.{.{ .key = "JAVA_HOME", .value = "jdk" }},
                .env_files = &.{bad_env},
            },
        );
        if (result) |code| try std.testing.expectEqual(ExitCode.failure, code) else |_| {}
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (!failing.has_induced_failure) {
            saw_complete = true;
            break;
        }
    }
    try std.testing.expect(saw_complete);
    try std.testing.expectEqual(@as(usize, 0), fake.calls.items.len);
}

test "worker continuation, independent verifier rejection, repair, and pass" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("PATH", "/bin:/usr/bin");
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var fake = FakeRunner{ .store = &store, .script = &.{
        .worker_progress,
        .worker_complete,
        .verifier_reject,
        .worker_repaired,
        .verifier_pass,
    } };
    defer fake.deinit(allocator);
    const exit_code = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
    }, .{
        .backend = .codex,
        .verifier = .agy,
        .prompt = "Implement the feature and verify it.",
    });
    try std.testing.expectEqual(ExitCode.ok, exit_code);
    try std.testing.expectEqual(@as(usize, 5), fake.calls.items.len);
    try std.testing.expect(
        std.mem.indexOf(u8, output.written(), "\nSummary\nfake progress\n") != null,
    );
    for (fake.calls.items) |call| try std.testing.expect(
        std.mem.indexOf(u8, call.prompt, "soft wrap-up turn") == null,
    );
    try expectFakeCall(&fake.calls.items[0], .codex, false, "Implement the feature");
    try expectFakeCall(&fake.calls.items[1], .codex, true, "Implement the feature");
    try expectFakeCall(&fake.calls.items[2], .agy, false, "Implement the feature");
    try expectFakeCall(&fake.calls.items[3], .codex, true, "missing edge test");
    try expectFakeCall(&fake.calls.items[4], .agy, false, "Implement the feature");
    try std.testing.expect(fake.calls.items[2].session_id_absent);
    try std.testing.expect(fake.calls.items[4].session_id_absent);
    const final_id = try store.resolveLatestLoopId(
        std.testing.allocator,
    );
    defer allocator.free(final_id.?);
    var final_state = try store.loadState(std.testing.allocator, final_id.?);
    defer final_state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.complete, final_state.value.status);
    try std.testing.expectEqualStrings(
        "All requested checks pass.",
        final_state.value.completion_summary.?,
    );
    try std.testing.expectEqualStrings("worker-session", final_state.value.worker_session_id.?);
    try std.testing.expectEqual(@as(u32, 5), final_state.value.turns_completed);
    try std.testing.expectEqual(@as(u64, 50), final_state.value.tokens_used);
    const log = try store.readRecentTurnLog(std.testing.allocator, final_id.?, 5);
    defer allocator.free(log);
    try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, log, "\"role\""));
}

test "final audit failure pauses completed snapshot and prevents success" {
    const Fault = struct {
        fn check(_: *anyopaque, phase: loop_log.Pair.FaultPhase) anyerror!void {
            if (phase == .final_sync) return error.InjectedFinalSyncFailure;
        }
    };
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const log_dir = try std.fmt.allocPrint(allocator, "{s}/logs", .{root});
    defer allocator.free(log_dir);
    const store_dir = try std.fmt.allocPrint(allocator, "{s}/loops", .{root});
    defer allocator.free(store_dir);
    var store = try store_mod.Store.init(allocator, std.testing.io, store_dir);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var diagnostics = std.Io.Writer.Allocating.init(allocator);
    defer diagnostics.deinit();
    var fake = FakeRunner{ .store = &store, .script = &.{.worker_complete} };
    defer fake.deinit(allocator);
    var marker: u8 = 0;
    const result = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .stderr = &diagnostics.writer,
        .log_fault = .{ .context = &marker, .check = Fault.check },
    }, .{ .backend = .codex, .verify_enabled = false, .prompt = "complete", .log_dir = log_dir });
    try std.testing.expectEqual(ExitCode.failure, result);
    try std.testing.expectEqual(@as(usize, 1), fake.calls.items.len);
    const id = (try store.resolveLatestLoopId(
        std.testing.allocator,
    )).?;
    defer allocator.free(id);
    var state = try store.loadState(std.testing.allocator, id);
    defer state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.paused, state.value.status);
    try std.testing.expectEqualStrings("Ready for verification.", state.value.completion_summary.?);
    try std.testing.expect(std.mem.indexOf(u8, state.value.last_audit_failure.?, "sync") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, diagnostics.written(), "Resume: matcha loop resume") != null,
    );
}

test "open and turn audit faults prevent backend retry and verifier launch" {
    const Fault = struct {
        phase: loop_log.Pair.FaultPhase,
        fn check(context: *anyopaque, phase: loop_log.Pair.FaultPhase) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.phase == phase) return error.InjectedAuditFailure;
        }
    };
    const allocator = std.testing.allocator;
    for ([_]loop_log.Pair.FaultPhase{ .first_open, .second_open, .turn_sync }) |phase| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        defer allocator.free(root);
        const store_dir = try std.fmt.allocPrint(allocator, "{s}/loops", .{root});
        defer allocator.free(store_dir);
        const log_dir = try std.fmt.allocPrint(allocator, "{s}/logs", .{root});
        defer allocator.free(log_dir);
        var store = try store_mod.Store.init(allocator, std.testing.io, store_dir);
        defer store.deinit(std.testing.allocator);
        var environment = std.process.Environ.Map.init(allocator);
        defer environment.deinit();
        var output = std.Io.Writer.Allocating.init(allocator);
        defer output.deinit();
        var diagnostics = std.Io.Writer.Allocating.init(allocator);
        defer diagnostics.deinit();
        var fake = FakeRunner{ .store = &store, .script = &.{ .worker_complete, .verifier_pass } };
        defer fake.deinit(allocator);
        var fault = Fault{ .phase = phase };
        const result = try run(.{
            .allocator = allocator,
            .io = std.testing.io,
            .store = &store,
            .parent_environment = &environment,
            .runner = fake.runner(),
            .stdout = &output.writer,
            .stderr = &diagnostics.writer,
            .log_fault = .{ .context = &fault, .check = Fault.check },
        }, .{ .backend = .codex, .prompt = "complete", .log_dir = log_dir });
        try std.testing.expectEqual(ExitCode.failure, result);
        try std.testing.expectEqual(
            @as(usize, if (phase == .turn_sync) 1 else 0),
            fake.calls.items.len,
        );
        const id = (try store.resolveLatestLoopId(
            std.testing.allocator,
        )).?;
        defer allocator.free(id);
        var state = try store.loadState(std.testing.allocator, id);
        defer state.deinit();
        try std.testing.expectEqual(store_mod.LoopStatus.paused, state.value.status);
        try std.testing.expect(
            std.mem.indexOf(u8, diagnostics.written(), "Audit logging failed:") != null,
        );
        try std.testing.expect(
            std.mem.indexOf(u8, diagnostics.written(), "Resume: matcha loop resume") != null,
        );
    }
}

test "no-verify completes immediately after worker update" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var fake = FakeRunner{ .store = &store, .script = &.{.worker_complete} };
    defer fake.deinit(allocator);
    const exit_code = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
    }, .{ .backend = .codex, .verify_enabled = false, .prompt = "Do it." });
    try std.testing.expectEqual(ExitCode.ok, exit_code);
    try std.testing.expectEqual(@as(usize, 1), fake.calls.items.len);
    try std.testing.expect(!fake.calls.items[0].is_verifier);
    const id = try store.resolveLatestLoopId(
        std.testing.allocator,
    );
    defer allocator.free(id.?);
    var state = try store.loadState(std.testing.allocator, id.?);
    defer state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.complete, state.value.status);
}

test "verifier without a verdict retries once then feeds worker" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var fake = FakeRunner{ .store = &store, .script = &.{
        .worker_complete,
        .verifier_no_verdict,
        .verifier_no_verdict,
        .worker_repaired,
        .verifier_pass,
    } };
    defer fake.deinit(allocator);
    const exit_code = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
    }, .{ .backend = .codex, .verifier = .agy, .prompt = "Prove the change." });
    try std.testing.expectEqual(ExitCode.ok, exit_code);
    try std.testing.expectEqual(@as(usize, 5), fake.calls.items.len);
    try std.testing.expect(fake.calls.items[1].session_id_absent);
    try std.testing.expect(fake.calls.items[2].session_id_absent);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            fake.calls.items[3].prompt,
            "without calling 'matcha loop verify'",
        ) != null,
    );
}

test "blocker strikes count only consecutive reports" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var fake = FakeRunner{ .store = &store, .script = &.{
        .worker_blocked,
        .worker_progress,
        .worker_blocked,
        .worker_blocked,
        .worker_progress,
        .worker_complete,
    } };
    defer fake.deinit(allocator);
    const exit_code = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
    }, .{ .backend = .codex, .verify_enabled = false, .prompt = "Do it." });
    try std.testing.expectEqual(ExitCode.ok, exit_code);
    try std.testing.expectEqual(@as(usize, 6), fake.calls.items.len);
    const id = try store.resolveLatestLoopId(
        std.testing.allocator,
    );
    defer allocator.free(id.?);
    var state = try store.loadState(std.testing.allocator, id.?);
    defer state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.complete, state.value.status);
    try std.testing.expectEqual(@as(u8, 0), state.value.blocked_strikes);
}

test "consecutive blocker reports stop the loop" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    const script: [store_mod.max_blocked_strikes]FakeStep = @splat(.worker_blocked);
    var fake = FakeRunner{ .store = &store, .script = &script };
    defer fake.deinit(allocator);
    const exit_code = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
    }, .{ .backend = .codex, .verify_enabled = false, .prompt = "Do it." });
    try std.testing.expectEqual(ExitCode.failure, exit_code);
    try std.testing.expectEqual(@as(usize, store_mod.max_blocked_strikes), fake.calls.items.len);
    const id = try store.resolveLatestLoopId(
        std.testing.allocator,
    );
    defer allocator.free(id.?);
    var state = try store.loadState(std.testing.allocator, id.?);
    defer state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.blocked, state.value.status);
    try std.testing.expectEqual(
        @as(u8, store_mod.max_blocked_strikes),
        state.value.blocked_strikes,
    );
}

test "max turns runs one budget wrap-up and ends budget-limited" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .worker_progress, .worker_progress, .worker_budget_wrapup },
    };
    defer fake.deinit(allocator);
    const exit_code = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
    }, .{
        .backend = .codex,
        .verify_enabled = false,
        .max_turns = 2,
        .prompt = "Finish the work.",
    });
    try expectBudgetRun(&store, &fake, output.written(), allocator, exit_code, 3, 30);
}

test "token budget runs one budget wrap-up and ends budget-limited" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .worker_progress, .worker_progress, .worker_budget_wrapup },
        .tokens_per_turn = 25000,
    };
    defer fake.deinit(allocator);
    const exit_code = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
    }, .{
        .backend = .codex,
        .verify_enabled = false,
        .token_budget = 50000,
        .prompt = "Finish the work.",
    });
    try expectBudgetRun(&store, &fake, output.written(), allocator, exit_code, 3, 75000);
}

test "timeout uses the injected clock and runs one budget wrap-up" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var fake_clock = FakeClock{ .now_ms = 1000 };
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .worker_progress, .worker_budget_wrapup },
        .clock = &fake_clock,
        .advance_clock_ms = 2000,
    };
    defer fake.deinit(allocator);
    const exit_code = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .clock = fake_clock.reader(),
    }, .{
        .backend = .codex,
        .verify_enabled = false,
        .timeout_seconds = 1,
        .prompt = "Finish the work.",
    });
    try expectBudgetRun(&store, &fake, output.written(), allocator, exit_code, 2, 20);
}

test "budget wrap-up completion must pass the independent verifier" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .worker_progress, .worker_complete, .verifier_pass },
    };
    defer fake.deinit(allocator);
    const exit_code = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
    }, .{ .backend = .codex, .max_turns = 1, .prompt = "Finish the work." });
    try std.testing.expectEqual(ExitCode.ok, exit_code);
    try std.testing.expectEqual(@as(usize, 3), fake.calls.items.len);
    try std.testing.expect(
        std.mem.indexOf(u8, fake.calls.items[1].prompt, "soft wrap-up turn") != null,
    );
    try std.testing.expect(fake.calls.items[2].session_id_absent);
    const id = try store.resolveLatestLoopId(
        std.testing.allocator,
    );
    defer allocator.free(id.?);
    var state = try store.loadState(std.testing.allocator, id.?);
    defer state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.complete, state.value.status);
}

test "budget wrap-up cannot claim unverified completion when verification is disabled" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var fake = FakeRunner{ .store = &store, .script = &.{ .worker_progress, .worker_complete } };
    defer fake.deinit(allocator);
    const exit_code = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
    }, .{
        .backend = .codex,
        .verify_enabled = false,
        .max_turns = 1,
        .prompt = "Finish the work.",
    });
    try std.testing.expectEqual(ExitCode.failure, exit_code);
    const id = try store.resolveLatestLoopId(
        std.testing.allocator,
    );
    defer allocator.free(id.?);
    var state = try store.loadState(std.testing.allocator, id.?);
    defer state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.budget_limited, state.value.status);
}

test "transient backend failure recovers on retry after injectable backoff" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var sleeper = FakeSleeper{ .allocator = allocator };
    defer sleeper.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .worker_retry_fail, .worker_progress, .worker_complete },
    };
    defer fake.deinit(allocator);
    const exit_code = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .sleeper = sleeper.sleeper(),
    }, .{
        .backend = .codex,
        .verify_enabled = false,
        .prompt = "Recover from a transient error.",
    });
    try std.testing.expectEqual(ExitCode.ok, exit_code);
    try std.testing.expectEqual(@as(usize, 3), fake.calls.items.len);
    try std.testing.expectEqual(@as(usize, 1), sleeper.delays.items.len);
    try std.testing.expectEqual(@as(u64, 5000), sleeper.delays.items[0]);
}

test "three retry delays run before exhausted backend turn pauses with diagnostics" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var sleeper = FakeSleeper{ .allocator = allocator };
    defer sleeper.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{
            .worker_retry_fail,
            .worker_retry_fail,
            .worker_retry_fail,
            .worker_retry_fail,
        },
    };
    defer fake.deinit(allocator);
    const exit_code = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .sleeper = sleeper.sleeper(),
    }, .{
        .backend = .codex,
        .verify_enabled = false,
        .prompt = "Recover from a transient error.",
    });
    try std.testing.expectEqual(ExitCode.failure, exit_code);
    try std.testing.expectEqual(@as(usize, 4), fake.calls.items.len);
    try std.testing.expectEqualSlices(u64, &.{ 5000, 15000, 45000 }, sleeper.delays.items);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "matcha loop resume") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, output.written(), "codex resume worker-session") != null,
    );
    const id = try store.resolveLatestLoopId(
        std.testing.allocator,
    );
    defer allocator.free(id.?);
    var state = try store.loadState(std.testing.allocator, id.?);
    defer state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.paused, state.value.status);
    const log = try store.readRecentTurnLog(std.testing.allocator, id.?, 1);
    defer allocator.free(log);
    try std.testing.expect(std.mem.indexOf(u8, log, "transient backend outage") != null);
}

test "single worker turn timeout continues with a timeout notice and no backoff" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var sleeper = FakeSleeper{ .allocator = allocator };
    defer sleeper.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .worker_timeout, .worker_complete },
        .no_session_id = true,
    };
    defer fake.deinit(allocator);
    const exit_code = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .sleeper = sleeper.sleeper(),
    }, .{
        .backend = .codex,
        .verify_enabled = false,
        .prompt = "Recover from a stalled turn.",
        .turn_timeout_seconds = 120,
    });
    try std.testing.expectEqual(ExitCode.ok, exit_code);
    try std.testing.expectEqual(@as(usize, 2), fake.calls.items.len);
    try std.testing.expect(fake.calls.items[1].session_id_absent);
    try std.testing.expectEqual(@as(usize, 0), sleeper.delays.items.len);
    try std.testing.expectEqual(@as(?u64, 120_000), fake.calls.items[0].timeout_ms);
    try std.testing.expectEqual(@as(?u64, 120_000), fake.calls.items[1].timeout_ms);
    try std.testing.expect(std.mem.indexOf(u8, fake.calls.items[0].prompt, "timed out") == null);
    try std.testing.expect(std.mem.indexOf(u8, fake.calls.items[1].prompt, "timed out") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, fake.calls.items[1].prompt, "120 seconds") != null,
    );
    const id = (try store.resolveLatestLoopId(std.testing.allocator)).?;
    defer allocator.free(id);
    const log = try store.readRecentTurnLog(std.testing.allocator, id, 2);
    defer allocator.free(log);
    try std.testing.expect(std.mem.indexOf(u8, log, "\"outcome\":\"timed_out\"") != null);
    var state = try store.loadState(std.testing.allocator, id);
    defer state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.complete, state.value.status);
    try std.testing.expectEqual(@as(u8, 0), state.value.consecutive_turn_timeouts);
    try std.testing.expect(!state.value.last_turn_timed_out);
}

test "two consecutive worker turn timeouts pause with a resume hint" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var sleeper = FakeSleeper{ .allocator = allocator };
    defer sleeper.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .worker_timeout, .worker_timeout },
    };
    defer fake.deinit(allocator);
    const exit_code = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .sleeper = sleeper.sleeper(),
    }, .{
        .backend = .codex,
        .verify_enabled = false,
        .prompt = "Pause after stalled turns.",
        .turn_timeout_seconds = 45,
    });
    try std.testing.expectEqual(ExitCode.failure, exit_code);
    try std.testing.expectEqual(@as(usize, 2), fake.calls.items.len);
    try std.testing.expectEqual(@as(usize, 0), sleeper.delays.items.len);
    try std.testing.expect(
        std.mem.indexOf(u8, output.written(), "paused after 2 consecutive worker turn") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "matcha loop resume") != null);
    const id = (try store.resolveLatestLoopId(std.testing.allocator)).?;
    defer allocator.free(id);
    var state = try store.loadState(std.testing.allocator, id);
    defer state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.paused, state.value.status);
    try std.testing.expectEqual(@as(u8, 2), state.value.consecutive_turn_timeouts);
    try std.testing.expect(state.value.last_turn_timed_out);
}

test "worker success between timeouts resets the consecutive counter" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var sleeper = FakeSleeper{ .allocator = allocator };
    defer sleeper.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .worker_timeout, .worker_progress, .worker_timeout, .worker_complete },
    };
    defer fake.deinit(allocator);
    const exit_code = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .sleeper = sleeper.sleeper(),
    }, .{
        .backend = .droid,
        .verify_enabled = false,
        .prompt = "Recover between stalled turns.",
        .turn_timeout_seconds = 90,
    });
    try std.testing.expectEqual(ExitCode.ok, exit_code);
    try std.testing.expectEqual(@as(usize, 4), fake.calls.items.len);
    try std.testing.expectEqual(@as(usize, 0), sleeper.delays.items.len);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "paused after") == null);
    try std.testing.expect(std.mem.indexOf(u8, fake.calls.items[1].prompt, "timed out") != null);
    try std.testing.expect(std.mem.indexOf(u8, fake.calls.items[2].prompt, "timed out") == null);
    try std.testing.expect(std.mem.indexOf(u8, fake.calls.items[3].prompt, "timed out") != null);
    const id = (try store.resolveLatestLoopId(std.testing.allocator)).?;
    defer allocator.free(id);
    var state = try store.loadState(std.testing.allocator, id);
    defer state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.complete, state.value.status);
    try std.testing.expectEqual(@as(u8, 0), state.value.consecutive_turn_timeouts);
    try std.testing.expect(!state.value.last_turn_timed_out);
}

test "verifier timeout retries once then pauses instead of passing" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var sleeper = FakeSleeper{ .allocator = allocator };
    defer sleeper.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .worker_complete, .verifier_pass_timeout, .verifier_timeout },
    };
    defer fake.deinit(allocator);
    const exit_code = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .sleeper = sleeper.sleeper(),
    }, .{
        .backend = .codex,
        .verify_enabled = true,
        .prompt = "Verify a stalled turn.",
        .turn_timeout_seconds = 30,
    });
    try std.testing.expectEqual(ExitCode.failure, exit_code);
    try std.testing.expectEqual(@as(usize, 3), fake.calls.items.len);
    try std.testing.expectEqual(@as(usize, 0), sleeper.delays.items.len);
    try std.testing.expect(fake.calls.items[1].is_verifier);
    try std.testing.expect(fake.calls.items[2].is_verifier);
    try std.testing.expectEqual(@as(?u64, 30_000), fake.calls.items[1].timeout_ms);
    try std.testing.expectEqual(@as(?u64, 30_000), fake.calls.items[2].timeout_ms);
    try std.testing.expect(
        std.mem.indexOf(u8, output.written(), "paused after 2 consecutive verifier turn") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "matcha loop resume") != null);
    const id = (try store.resolveLatestLoopId(std.testing.allocator)).?;
    defer allocator.free(id);
    const log = try store.readRecentTurnLog(std.testing.allocator, id, 3);
    defer allocator.free(log);
    try std.testing.expect(std.mem.indexOf(u8, log, "\"outcome\":\"timed_out\"") != null);
    var state = try store.loadState(std.testing.allocator, id);
    defer state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.paused, state.value.status);
    try std.testing.expectEqual(@as(u8, 2), state.value.consecutive_verifier_timeouts);
    try std.testing.expect(!state.value.last_turn_timed_out);
}

test "verifier success after a timeout resets the consecutive counter" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var sleeper = FakeSleeper{ .allocator = allocator };
    defer sleeper.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .worker_complete, .verifier_timeout, .verifier_pass },
    };
    defer fake.deinit(allocator);
    const exit_code = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .sleeper = sleeper.sleeper(),
    }, .{
        .backend = .codex,
        .verify_enabled = true,
        .prompt = "Verify after a stalled verifier.",
        .turn_timeout_seconds = 30,
    });
    try std.testing.expectEqual(ExitCode.ok, exit_code);
    try std.testing.expectEqual(@as(usize, 3), fake.calls.items.len);
    try std.testing.expectEqual(@as(usize, 0), sleeper.delays.items.len);
    const id = (try store.resolveLatestLoopId(std.testing.allocator)).?;
    defer allocator.free(id);
    var state = try store.loadState(std.testing.allocator, id);
    defer state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.complete, state.value.status);
    try std.testing.expectEqual(@as(u8, 0), state.value.consecutive_verifier_timeouts);
}

test "unset turn timeout leaves worker and verifier requests unbounded" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .worker_complete, .verifier_pass },
    };
    defer fake.deinit(allocator);
    const exit_code = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
    }, .{
        .backend = .agy,
        .verify_enabled = true,
        .prompt = "Run without a turn timeout.",
    });
    try std.testing.expectEqual(ExitCode.ok, exit_code);
    try std.testing.expectEqual(@as(usize, 2), fake.calls.items.len);
    try std.testing.expect(fake.calls.items[0].timeout_ms == null);
    try std.testing.expect(fake.calls.items[1].timeout_ms == null);
}

test "interrupted turn pauses and prints both resume commands" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const store_dir = try std.fmt.allocPrint(allocator, "{s}/loops", .{root});
    defer allocator.free(store_dir);
    const log_dir = try std.fmt.allocPrint(allocator, "{s}/logs", .{root});
    defer allocator.free(log_dir);
    var store = try store_mod.Store.init(allocator, std.testing.io, store_dir);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var sleeper = FakeSleeper{ .allocator = allocator };
    defer sleeper.deinit();
    var fake = FakeRunner{ .store = &store, .script = &.{.worker_interrupted} };
    defer fake.deinit(allocator);
    const exit_code = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .sleeper = sleeper.sleeper(),
    }, .{
        .backend = .droid,
        .verify_enabled = false,
        .prompt = "Handle an interrupt.",
        .log_dir = log_dir,
    });
    try std.testing.expectEqual(ExitCode.failure, exit_code);
    try std.testing.expectEqual(@as(usize, 0), sleeper.delays.items.len);
    try std.testing.expect(
        std.mem.indexOf(u8, output.written(), "Loop paused by SIGINT or SIGTERM.") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "matcha loop resume") != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        output.written(),
        "droid -r worker-session",
    ) != null);
    const id = try store.resolveLatestLoopId(
        std.testing.allocator,
    );
    defer allocator.free(id.?);
    var state = try store.loadState(std.testing.allocator, id.?);
    defer state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.paused, state.value.status);
    const event_path = try std.fmt.allocPrint(
        allocator,
        "{s}/{s}.jsonl",
        .{ log_dir, state.value.last_invocation_id.? },
    );
    defer allocator.free(event_path);
    const events = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        event_path,
        allocator,
        .unlimited,
    );
    defer allocator.free(events);
    try std.testing.expect(std.mem.indexOf(u8, events, "\"kind\":\"final\"") != null);
}

test "signal guard records interrupt and terminate without child" {
    var guard = SignalGuard.install();
    defer guard.deinit();
    loopSignalHandler(.INT);
    try std.testing.expect(signalWasCaught());
    subject.caught_signal.store(0, .release);
    loopSignalHandler(.TERM);
    try std.testing.expect(signalWasCaught());
}

test "captured inputs survive deletion and legacy resume preserves shared execution choices" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    try tmp.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "task.md", .data = "  captured\nmultiline objective\n" },
    );
    try tmp.dir.writeFile(
        std.testing.io,
        .{
            .sub_path = ".matcha.json",
            .data = "{\"schema_version\":1,\"loop\":{\"prompt_file\":\"task.md\"}}",
        },
    );
    const objective = try tmp.dir.readFileAlloc(
        std.testing.io,
        "task.md",
        allocator,
        .limited(1024),
    );
    defer allocator.free(objective);
    const prompt_path = try std.fs.path.join(allocator, &.{ root, "task.md" });
    defer allocator.free(prompt_path);
    const config_path = try std.fs.path.join(allocator, &.{ root, ".matcha.json" });
    defer allocator.free(config_path);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .worker_interrupted, .worker_complete, .verifier_pass },
    };
    defer fake.deinit(allocator);
    const services: Services = .{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
    };
    try std.testing.expectEqual(ExitCode.failure, try run(services, .{
        .backend = .codex,
        .verifier = .agy,
        .backend_bin = "/captured/tool with spaces",
        .model = "captured-model",
        .yolo = true,
        .output_mode = .quiet,
        .max_turns = 12,
        .token_budget = 10000,
        .prompt = objective,
        .prompt_file = prompt_path,
        .config_path = config_path,
        .extra_backend_args = &.{"--captured-arg"},
    }));
    const id = (try store.resolveLatestLoopId(
        std.testing.allocator,
    )).?;
    defer allocator.free(id);
    var paused = try store.loadState(std.testing.allocator, id);
    defer paused.deinit();
    try std.testing.expectEqual(@as(u32, 2), paused.value.schema_version);
    try std.testing.expectEqual(store_mod.LoopStatus.paused, paused.value.status);
    var legacy = paused.value;
    legacy.schema_version = 1;
    legacy.turns_completed = 4;
    legacy.tokens_used = 123;
    try store.saveState(std.testing.allocator, legacy);
    try tmp.dir.deleteFile(std.testing.io, "task.md");
    try tmp.dir.deleteFile(std.testing.io, ".matcha.json");
    try std.testing.expectEqual(ExitCode.ok, try resumeLoop(services, id, null));
    var completed = try store.loadState(std.testing.allocator, id);
    defer completed.deinit();
    try std.testing.expectEqual(@as(u32, 2), completed.value.schema_version);
    try std.testing.expectEqualStrings(objective, completed.value.objective);
    try std.testing.expectEqualStrings(paused.value.cwd, completed.value.cwd);
    try std.testing.expectEqualStrings("captured-model", completed.value.model.?);
    try std.testing.expectEqualStrings("/captured/tool with spaces", completed.value.backend_bin.?);
    try std.testing.expectEqualStrings(
        "/captured/tool with spaces",
        fake.calls.items[1].executable,
    );
    try std.testing.expectEqualStrings("agy", fake.calls.items[2].executable);
    try std.testing.expectEqual(options.OutputMode.quiet, completed.value.output_mode);
    try std.testing.expectEqualStrings("--captured-arg", completed.value.extra_args[0]);
    try std.testing.expect(completed.value.yolo);
    try std.testing.expectEqual(@as(u32, 12), completed.value.max_turns.?);
    try std.testing.expectEqual(@as(u64, 10000), completed.value.token_budget.?);
    try std.testing.expectEqual(@as(u32, 6), completed.value.turns_completed);
    try std.testing.expectEqual(@as(u64, 143), completed.value.tokens_used);
    try std.testing.expectEqualStrings("worker-session", completed.value.worker_session_id.?);
    try expectFakeCall(&fake.calls.items[1], .codex, true, "captured\nmultiline objective");
    try expectFakeCall(&fake.calls.items[2], .agy, false, "captured\nmultiline objective");
}

test "custom executable survives retries continuation and resume with role isolation" {
    const a = std.testing.allocator;
    for ([_]options.BackendKind{ .codex, .droid, .agy }) |kind| {
        for ([_]bool{ false, true }) |different_verifier| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer a.free(root);
            var store = try store_mod.Store.init(a, std.testing.io, root);
            defer store.deinit(std.testing.allocator);
            var env = std.process.Environ.Map.init(a);
            defer env.deinit();
            var output: std.Io.Writer.Allocating = .init(a);
            defer output.deinit();
            var fake = FakeRunner{
                .store = &store,
                .script = &.{
                    .worker_retry_fail,
                    .worker_progress,
                    .worker_interrupted,
                    .worker_complete,
                    .verifier_pass,
                },
            };
            defer fake.deinit(a);
            var sleeper = FakeSleeper{ .allocator = a };
            defer sleeper.deinit();
            const verifier: options.BackendKind = if (!different_verifier)
                kind
            else if (kind == .codex)
                .agy
            else
                .codex;
            const services: Services = .{
                .allocator = a,
                .io = std.testing.io,
                .store = &store,
                .parent_environment = &env,
                .runner = fake.runner(),
                .stdout = &output.writer,
                .sleeper = sleeper.sleeper(),
            };
            try std.testing.expectEqual(
                ExitCode.failure,
                try run(
                    services,
                    .{
                        .backend = kind,
                        .backend_bin = "/custom/tool with spaces",
                        .verifier = verifier,
                        .prompt = "task",
                        .output_mode = .quiet,
                    },
                ),
            );
            const id = (try store.resolveLatestLoopId(
                std.testing.allocator,
            )).?;
            defer a.free(id);
            try std.testing.expectEqual(ExitCode.ok, try resumeLoop(services, id, null));
            try std.testing.expectEqual(@as(usize, 5), fake.calls.items.len);
            for (fake.calls.items[0..4]) |call| try std.testing.expectEqualStrings(
                "/custom/tool with spaces",
                call.executable,
            );
            try std.testing.expectEqualStrings(
                if (different_verifier) @tagName(verifier) else "/custom/tool with spaces",
                fake.calls.items[4].executable,
            );
            var state = try store.loadState(std.testing.allocator, id);
            defer state.deinit();
            try std.testing.expectEqualStrings(
                "/custom/tool with spaces",
                state.value.backend_bin.?,
            );
        }
    }
}

test "role settings distinguish inherited native and explicit choices with legacy compatibility" {
    var state: store_mod.LoopState = .{
        .id = "role",
        .backend = .codex,
        .backend_bin = "/worker",
        .model = "worker-model",
        .reasoning_effort = "high",
        .cwd = "/repo",
        .objective = "task",
        .started_at_ms = 1,
        .updated_at_ms = 1,
        .yolo = true,
        .extra_args = &.{"--worker-only"},
        .separate_verifier_settings = true,
    };
    const same = roleSettings(state, .verifier);
    try std.testing.expectEqualStrings("worker-model", same.model.?);
    try std.testing.expectEqualStrings("/worker", same.backend_bin.?);
    try std.testing.expectEqualStrings("high", same.reasoning_effort.?);
    try std.testing.expectEqual(@as(usize, 0), same.extra_args.len);
    state.model = "updated-worker";
    try std.testing.expectEqualStrings("updated-worker", roleSettings(state, .verifier).model.?);
    state.verifier_options = .{
        .model_explicit = true,
        .backend_bin_explicit = true,
        .reasoning_explicit = true,
        .args = &.{ "--verifier-only", "literal arg" },
        .args_explicit = true,
    };
    const native = roleSettings(state, .verifier);
    try std.testing.expect(native.model == null);
    try std.testing.expect(native.backend_bin == null);
    try std.testing.expect(native.reasoning_effort == null);
    try std.testing.expectEqualStrings("literal arg", native.extra_args[1]);
    state.verifier_options.model = "verifier-model";
    state.verifier_options.backend_bin = "/verifier";
    state.verifier_options.reasoning_effort = "medium";
    state.model = "changed-again";
    try std.testing.expectEqualStrings("verifier-model", roleSettings(state, .verifier).model.?);
    try std.testing.expectEqualStrings("medium", roleSettings(state, .verifier).reasoning_effort.?);
    state.verifier_backend = .agy;
    state.verifier_options = .{};
    const different = roleSettings(state, .verifier);
    try std.testing.expect(different.model == null and different.backend_bin == null);
    try std.testing.expect(different.reasoning_effort == null);
    try std.testing.expect(different.yolo);
    state.separate_verifier_settings = false;
    const legacy = roleSettings(state, .verifier);
    try std.testing.expectEqualStrings("changed-again", legacy.model.?);
    try std.testing.expectEqualStrings("--worker-only", legacy.extra_args[0]);
    try std.testing.expect(legacy.backend_bin == null);
}

test "new worker and verifier execute isolated arguments after preflight" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |different| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        defer a.free(root);
        var store = try store_mod.Store.init(a, std.testing.io, root);
        defer store.deinit(std.testing.allocator);
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        try env.put("ROLE_TEST", "shared-value");
        var output: std.Io.Writer.Allocating = .init(a);
        defer output.deinit();
        var fake = FakeRunner{ .store = &store, .script = &.{ .worker_complete, .verifier_pass } };
        defer fake.deinit(a);
        const services: Services = .{
            .allocator = a,
            .io = std.testing.io,
            .store = &store,
            .parent_environment = &env,
            .runner = fake.runner(),
            .stdout = &output.writer,
        };
        try std.testing.expectEqual(
            ExitCode.ok,
            try run(
                services,
                .{
                    .backend = .codex,
                    .backend_bin = "/worker",
                    .model = "worker-model",
                    .verifier = if (different) .agy else .codex,
                    .verifier_options = .{
                        .model = "verifier-model",
                        .model_explicit = true,
                        .backend_bin = "/verifier",
                        .backend_bin_explicit = true,
                        .args = &.{ "--example", "literal --value" },
                        .args_explicit = true,
                    },
                    .extra_backend_args = &.{"--worker-only"},
                    .prompt = "task",
                    .output_mode = .json,
                },
            ),
        );
        try std.testing.expectEqual(@as(usize, 2), fake.preflight_calls.items.len);
        try std.testing.expectEqual(@as(usize, 2), fake.calls.items.len);
        const worker = try std.json.parseFromSlice(
            []const []const u8,
            a,
            fake.calls.items[0].argv_json,
            .{},
        );
        defer worker.deinit();
        const verifier = try std.json.parseFromSlice(
            []const []const u8,
            a,
            fake.calls.items[1].argv_json,
            .{},
        );
        defer verifier.deinit();
        try std.testing.expect(argvHas(worker.value, "--worker-only"));
        try std.testing.expect(!argvHas(worker.value, "--example"));
        try std.testing.expect(!argvHas(verifier.value, "--worker-only"));
        try std.testing.expect(argvHas(verifier.value, "--example"));
        try std.testing.expect(argvHas(verifier.value, "literal --value"));
        try std.testing.expect(argvHas(verifier.value, "verifier-model"));
        try std.testing.expectEqualStrings("/verifier", verifier.value[0]);
        try std.testing.expect(fake.calls.items[1].session_id_absent);
        try std.testing.expect(
            std.mem.indexOf(u8, output.written(), "\"model\":\"verifier-model\"") != null,
        );
    }
}

test "disabled verifier skips preflight and failing enabled preflight creates no loop" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |enabled| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        defer a.free(root);
        var store = try store_mod.Store.init(a, std.testing.io, root);
        defer store.deinit(std.testing.allocator);
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        var output: std.Io.Writer.Allocating = .init(a);
        defer output.deinit();
        var fake = FakeRunner{
            .store = &store,
            .script = &.{.worker_complete},
            .fail_second_preflight = true,
        };
        defer fake.deinit(a);
        const services: Services = .{
            .allocator = a,
            .io = std.testing.io,
            .store = &store,
            .parent_environment = &env,
            .runner = fake.runner(),
            .stdout = &output.writer,
        };
        try std.testing.expectEqual(
            if (enabled) ExitCode.failure else ExitCode.ok,
            try run(
                services,
                .{
                    .backend = .codex,
                    .verifier = .agy,
                    .verify_enabled = enabled,
                    .prompt = "task",
                    .output_mode = .quiet,
                },
            ),
        );
        try std.testing.expectEqual(
            @as(usize, if (enabled) 2 else 1),
            fake.preflight_calls.items.len,
        );
        try std.testing.expectEqual(@as(usize, if (enabled) 0 else 1), fake.calls.items.len);
        const ids = try store.listLoopIds(
            std.testing.allocator,
        );
        defer {
            for (ids) |id| a.free(id);
            a.free(ids);
        }
        try std.testing.expectEqual(@as(usize, if (enabled) 0 else 1), ids.len);
    }
}

test "unsupported verifier policy prevents all preflight and worker calls unless disabled" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |enabled| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        defer a.free(root);
        var store = try store_mod.Store.init(a, std.testing.io, root);
        defer store.deinit(std.testing.allocator);
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        var output: std.Io.Writer.Allocating = .init(a);
        defer output.deinit();
        var fake = FakeRunner{ .store = &store, .script = &.{.worker_complete} };
        defer fake.deinit(a);
        const services: Services = .{
            .allocator = a,
            .io = std.testing.io,
            .store = &store,
            .parent_environment = &env,
            .runner = fake.runner(),
            .stdout = &output.writer,
            .stderr = &output.writer,
        };
        try std.testing.expectEqual(
            if (enabled) ExitCode.failure else ExitCode.ok,
            try run(
                services,
                .{
                    .backend = .codex,
                    .verifier = .agy,
                    .sandbox = .@"workspace-write",
                    .verify_enabled = enabled,
                    .prompt = "task",
                    .output_mode = .quiet,
                },
            ),
        );
        try std.testing.expectEqual(
            @as(usize, if (enabled) 0 else 1),
            fake.preflight_calls.items.len,
        );
        try std.testing.expectEqual(@as(usize, if (enabled) 0 else 1), fake.calls.items.len);
        if (enabled) try std.testing.expect(
            std.mem.indexOf(u8, output.written(), "verifier") != null,
        );
    }
}

test "unsupported worker and verifier efforts reject before any backend starts" {
    const a = std.testing.allocator;
    for ([_]options.BackendKind{ .codex, .droid, .agy }) |kind| {
        for ([_]bool{ false, true }) |invalid_verifier| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer a.free(root);
            var store = try store_mod.Store.init(a, std.testing.io, root);
            defer store.deinit(std.testing.allocator);
            var env = std.process.Environ.Map.init(a);
            defer env.deinit();
            var diagnostic: std.Io.Writer.Allocating = .init(a);
            defer diagnostic.deinit();
            var fake = FakeRunner{ .store = &store, .script = &.{} };
            defer fake.deinit(a);
            const services: Services = .{
                .allocator = a,
                .io = std.testing.io,
                .store = &store,
                .parent_environment = &env,
                .runner = fake.runner(),
                .stdout = &diagnostic.writer,
                .stderr = &diagnostic.writer,
            };
            const verifier_settings: options.VerifierOptions = .{
                .reasoning_effort = "unsupported",
                .reasoning_explicit = true,
            };
            const result = try run(services, .{
                .backend = kind,
                .verifier = kind,
                .verifier_options = if (invalid_verifier) verifier_settings else .{},
                .reasoning_effort = if (invalid_verifier) null else "unsupported",
                .prompt = "task",
                .output_mode = .quiet,
            });
            try std.testing.expectEqual(ExitCode.failure, result);
            try std.testing.expectEqual(@as(usize, 0), fake.preflight_calls.items.len);
            try std.testing.expectEqual(@as(usize, 0), fake.calls.items.len);
            try std.testing.expect(
                std.mem.indexOf(u8, diagnostic.written(), "Unsupported reasoning effort") != null,
            );
            const ids = try store.listLoopIds(
                std.testing.allocator,
            );
            defer {
                for (ids) |id| a.free(id);
                a.free(ids);
            }
            try std.testing.expectEqual(@as(usize, 0), ids.len);
        }
    }
}

test "resume sandbox candidate downgrades captured yolo and rejects invalid candidate" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |unsupported_verifier| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        defer a.free(root);
        var store = try store_mod.Store.init(a, std.testing.io, root);
        defer store.deinit(std.testing.allocator);
        const cwd = try std.process.currentPathAlloc(std.testing.io, a);
        defer a.free(cwd);
        const initial: store_mod.LoopState = .{
            .id = "saved-policy",
            .status = .paused,
            .backend = .codex,
            .verifier_backend = .agy,
            .verify_enabled = unsupported_verifier,
            .yolo = true,
            .cwd = cwd,
            .objective = "saved objective",
            .worker_session_id = "saved-session",
            .started_at_ms = 1,
            .updated_at_ms = 1,
        };
        try store.createLoop(std.testing.allocator, initial);
        const state_path = try std.fs.path.join(a, &.{ root, initial.id, "state.json" });
        defer a.free(state_path);
        const before = try std.Io.Dir.cwd().readFileAlloc(
            std.testing.io,
            state_path,
            a,
            .limited(65536),
        );
        defer a.free(before);
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        var output: std.Io.Writer.Allocating = .init(a);
        defer output.deinit();
        var fake = FakeRunner{ .store = &store, .script = &.{.worker_complete} };
        defer fake.deinit(a);
        const services: Services = .{
            .allocator = a,
            .io = std.testing.io,
            .store = &store,
            .parent_environment = &env,
            .runner = fake.runner(),
            .stdout = &output.writer,
            .stderr = &output.writer,
        };
        const result = try resumeLoopWithPolicy(
            services,
            initial.id,
            "candidate objective",
            .@"workspace-write",
            false,
        );
        try std.testing.expectEqual(
            if (unsupported_verifier) ExitCode.failure else ExitCode.ok,
            result,
        );
        var after = try store.loadState(std.testing.allocator, initial.id);
        defer after.deinit();
        if (unsupported_verifier) {
            const durable = try std.Io.Dir.cwd().readFileAlloc(
                std.testing.io,
                state_path,
                a,
                .limited(65536),
            );
            defer a.free(durable);
            try std.testing.expectEqualStrings(before, durable);
            try std.testing.expectEqual(@as(usize, 0), fake.preflight_calls.items.len);
            try std.testing.expectEqual(@as(usize, 0), fake.calls.items.len);
        } else {
            try std.testing.expect(!after.value.yolo);
            try std.testing.expectEqual(
                options.SandboxPolicy.@"workspace-write",
                after.value.sandbox.?,
            );
            try std.testing.expectEqualStrings("candidate objective", after.value.objective);
            const argv = try std.json.parseFromSlice(
                []const []const u8,
                a,
                fake.calls.items[0].argv_json,
                .{},
            );
            defer argv.deinit();
            try std.testing.expect(argvHas(argv.value, "workspace-write"));
            try std.testing.expect(
                !argvHas(argv.value, "--dangerously-bypass-approvals-and-sandbox"),
            );
        }
    }
}

test "contradictory structured native policy fails before runner preflight" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    var store = try store_mod.Store.init(a, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    var fake = FakeRunner{ .store = &store, .script = &.{} };
    defer fake.deinit(a);
    const services: Services = .{
        .allocator = a,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &env,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .stderr = &output.writer,
    };
    try std.testing.expectEqual(
        ExitCode.failure,
        try run(
            services,
            .{
                .backend = .codex,
                .sandbox = .@"workspace-write",
                .extra_backend_args = &.{"--sandbox=danger-full-access"},
                .prompt = "task",
            },
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), fake.preflight_calls.items.len);
    try std.testing.expectEqual(@as(usize, 0), fake.calls.items.len);
}

test "resume explicit yolo replaces saved sandbox and backend default clears saved bypass" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |select_yolo| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        defer a.free(root);
        var store = try store_mod.Store.init(a, std.testing.io, root);
        defer store.deinit(std.testing.allocator);
        const cwd = try std.process.currentPathAlloc(std.testing.io, a);
        defer a.free(cwd);
        const initial: store_mod.LoopState = .{
            .id = "policy-reset",
            .status = .paused,
            .backend = .codex,
            .verify_enabled = false,
            .yolo = !select_yolo,
            .sandbox = if (select_yolo) .@"workspace-write" else null,
            .cwd = cwd,
            .objective = "task",
            .worker_session_id = "saved-session",
            .started_at_ms = 1,
            .updated_at_ms = 1,
        };
        try store.createLoop(std.testing.allocator, initial);
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        var output: std.Io.Writer.Allocating = .init(a);
        defer output.deinit();
        var fake = FakeRunner{ .store = &store, .script = &.{.worker_complete} };
        defer fake.deinit(a);
        const services: Services = .{
            .allocator = a,
            .io = std.testing.io,
            .store = &store,
            .parent_environment = &env,
            .runner = fake.runner(),
            .stdout = &output.writer,
        };
        try std.testing.expectEqual(
            ExitCode.ok,
            try resumeLoopWithPolicy(
                services,
                initial.id,
                null,
                if (select_yolo) null else .@"backend-default",
                select_yolo,
            ),
        );
        var saved = try store.loadState(std.testing.allocator, initial.id);
        defer saved.deinit();
        try std.testing.expectEqual(select_yolo, saved.value.yolo);
        try std.testing.expectEqual(
            @as(?options.SandboxPolicy, if (select_yolo) null else .@"backend-default"),
            saved.value.sandbox,
        );
        const argv = try std.json.parseFromSlice(
            []const []const u8,
            a,
            fake.calls.items[0].argv_json,
            .{},
        );
        defer argv.deinit();
        try std.testing.expectEqual(
            select_yolo,
            argvHas(argv.value, "--dangerously-bypass-approvals-and-sandbox"),
        );
        try std.testing.expect(!argvHas(argv.value, "workspace-write"));
    }
}

test "legacy native policy passthrough survives ordinary resume but explicit selection is strict" {
    const a = std.testing.allocator;
    const Case = enum { legacy_resume, explicit_resume, new_loop };
    for ([_]Case{ .legacy_resume, .explicit_resume, .new_loop }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        defer a.free(root);
        var store = try store_mod.Store.init(a, std.testing.io, root);
        defer store.deinit(std.testing.allocator);
        const cwd = try std.process.currentPathAlloc(std.testing.io, a);
        defer a.free(cwd);
        const state: store_mod.LoopState = .{
            .id = "historical-policy",
            .status = .paused,
            .backend = .codex,
            .verify_enabled = false,
            .yolo = true,
            .extra_args = &.{"--sandbox=workspace-write"},
            .cwd = cwd,
            .objective = "saved",
            .worker_session_id = "saved-session",
            .started_at_ms = 1,
            .updated_at_ms = 1,
        };
        const state_path = try std.fs.path.join(a, &.{ root, state.id, "state.json" });
        defer a.free(state_path);
        var original: ?[]u8 = null;
        defer if (original) |bytes| a.free(bytes);
        if (case != .new_loop) {
            try store.createLoop(std.testing.allocator, state);
            original = try std.Io.Dir.cwd().readFileAlloc(
                std.testing.io,
                state_path,
                a,
                .limited(65536),
            );
        }
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        var output: std.Io.Writer.Allocating = .init(a);
        defer output.deinit();
        var fake = FakeRunner{ .store = &store, .script = &.{.worker_complete} };
        defer fake.deinit(a);
        const services: Services = .{
            .allocator = a,
            .io = std.testing.io,
            .store = &store,
            .parent_environment = &env,
            .runner = fake.runner(),
            .stdout = &output.writer,
            .stderr = &output.writer,
        };
        const result = switch (case) {
            .legacy_resume => try resumeLoop(services, state.id, null),
            .explicit_resume => try resumeLoopWithPolicy(services, state.id, null, null, true),
            .new_loop => try run(
                services,
                .{
                    .backend = .codex,
                    .verify_enabled = false,
                    .yolo = true,
                    .extra_backend_args = state.extra_args,
                    .prompt = "task",
                },
            ),
        };
        try std.testing.expectEqual(
            if (case == .legacy_resume) ExitCode.ok else ExitCode.failure,
            result,
        );
        try std.testing.expectEqual(
            @as(usize, if (case == .legacy_resume) 1 else 0),
            fake.calls.items.len,
        );
        try std.testing.expectEqual(
            @as(usize, if (case == .legacy_resume) 1 else 0),
            fake.preflight_calls.items.len,
        );
        if (case == .legacy_resume) {
            var saved = try store.loadState(std.testing.allocator, state.id);
            defer saved.deinit();
            try std.testing.expect(!saved.value.policy_validation_enabled);
            const argv = try std.json.parseFromSlice(
                []const []const u8,
                a,
                fake.calls.items[0].argv_json,
                .{},
            );
            defer argv.deinit();
            try std.testing.expect(argvHas(argv.value, "--sandbox=workspace-write"));
            try std.testing.expect(argvHas(
                argv.value,
                "--dangerously-bypass-approvals-and-sandbox",
            ));
        } else if (case == .explicit_resume) {
            const durable = try std.Io.Dir.cwd().readFileAlloc(
                std.testing.io,
                state_path,
                a,
                .limited(65536),
            );
            defer a.free(durable);
            try std.testing.expectEqualStrings(original.?, durable);
        }
    }
}

test "worker continuations receive reminders at default and configured intervals" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    try tmp.dir.createDirPath(io, etiquette.directory_name);
    try tmp.dir.writeFile(io, .{ .sub_path = "etiquette/10-build.md", .data = "Build cleanly.\n" });

    const cases = [_]ReminderCase{
        .{ .interval = 5, .calls = 11, .reminders = &.{ 5, 10 } },
        .{ .interval = 2, .calls = 5, .reminders = &.{ 2, 4 } },
        .{ .interval = 1, .calls = 3, .reminders = &.{ 1, 2 } },
        .{ .interval = 5, .calls = 5, .reminders = &.{} },
    };

    for (cases, 0..) |case, case_index| {
        for ([_]backend.BackendKind{ .codex, .droid, .agy }, 0..) |kind, backend_index| {
            try runReminderCase(allocator, io, root, case, kind, case_index, backend_index);
        }
    }
}

test "first worker turn carries project etiquette for every backend" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    try tmp.dir.createDirPath(io, etiquette.directory_name);
    const build_rule = "Build using {{objective}} and keep  double spaces.\n";
    try tmp.dir.writeFile(
        io,
        .{ .sub_path = "etiquette/20-style.md", .data = "Style applies after build.\n" },
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "etiquette/10-build.md", .data = build_rule });

    const expected_block = (try etiquette.loadBlock(allocator, io, root, null)).?;
    defer allocator.free(expected_block);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            expected_block,
            "10-build.md",
        ).? < std.mem.indexOf(u8, expected_block, "20-style.md").?,
    );

    const kinds = [_]backend.BackendKind{ .codex, .agy, .droid };
    for (kinds, 0..) |kind, index| {
        const store_dir = try std.fmt.allocPrint(allocator, "{s}/loops-{d}", .{ root, index });
        defer allocator.free(store_dir);
        var store = try store_mod.Store.init(allocator, io, store_dir);
        defer store.deinit(std.testing.allocator);
        const id = try std.fmt.allocPrint(allocator, "etiquette-{s}", .{@tagName(kind)});
        defer allocator.free(id);
        try store.createLoop(std.testing.allocator, .{
            .id = id,
            .status = .paused,
            .backend = kind,
            .verify_enabled = false,
            .cwd = root,
            .objective = "Ship {{objective}} verbatim.",
            .started_at_ms = 1,
            .updated_at_ms = 1,
        });
        var environment = std.process.Environ.Map.init(allocator);
        defer environment.deinit();
        try environment.put("PATH", "/bin:/usr/bin");
        var output = std.Io.Writer.Allocating.init(allocator);
        defer output.deinit();
        var diagnostics = std.Io.Writer.Allocating.init(allocator);
        defer diagnostics.deinit();
        var fake = FakeRunner{ .store = &store, .script = &.{.worker_complete} };
        defer fake.deinit(allocator);
        const result = try resumeLoopWithOptions(.{
            .allocator = allocator,
            .io = io,
            .store = &store,
            .parent_environment = &environment,
            .runner = fake.runner(),
            .stdout = &output.writer,
            .stderr = &diagnostics.writer,
        }, id, .{});
        try std.testing.expectEqual(ExitCode.ok, result);
        try std.testing.expectEqual(@as(usize, 1), fake.calls.items.len);
        const call = &fake.calls.items[0];
        try std.testing.expectEqual(kind, call.backend);
        try std.testing.expect(!call.is_verifier);
        try std.testing.expect(
            std.mem.indexOf(u8, call.prompt, "Ship {{objective}} verbatim.") != null,
        );
        try std.testing.expect(std.mem.indexOf(u8, call.prompt, build_rule) != null);
        try std.testing.expect(
            std.mem.indexOf(u8, call.prompt, "Style applies after build.") != null,
        );
        try std.testing.expect(std.mem.endsWith(u8, call.prompt, expected_block));
        try std.testing.expect(
            std.mem.indexOf(u8, diagnostics.written(), "Project etiquette") == null,
        );
    }
}

test "fresh verifier startup leaves the worker reminder position intact" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    try tmp.dir.createDirPath(io, etiquette.directory_name);
    try tmp.dir.writeFile(io, .{ .sub_path = "etiquette/10-build.md", .data = "Build cleanly.\n" });

    var store = try store_mod.Store.init(allocator, io, root);
    defer store.deinit(std.testing.allocator);
    const state: store_mod.LoopState = .{
        .id = "verifier-etiquette",
        .status = .verifying,
        .backend = .codex,
        .cwd = root,
        .objective = "Keep the worker moving.",
        .worker_session_id = "worker-session",
        .turns_completed = 5,
        .etiquette_active = true,
        .etiquette_initialized = true,
        .etiquette_interval = 5,
        .etiquette_submissions = 5,
        .started_at_ms = 1,
        .updated_at_ms = 1,
    };
    try store.createLoop(std.testing.allocator, state);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var diagnostics = std.Io.Writer.Allocating.init(allocator);
    defer diagnostics.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .verifier_reject, .worker_complete, .verifier_pass },
    };
    defer fake.deinit(allocator);
    const services: Services = .{
        .allocator = allocator,
        .io = io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .stderr = &diagnostics.writer,
    };
    try std.testing.expectEqual(
        ExitCode.ok,
        try runExisting(services, runOptionsFromState(state), state.id, false),
    );
    try std.testing.expectEqual(@as(usize, 3), fake.calls.items.len);
    try std.testing.expect(fake.calls.items[0].is_verifier);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            fake.calls.items[0].prompt,
            "Follow all project etiquette below",
        ) != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, fake.calls.items[0].prompt, etiquette.reminder_sentence) == null,
    );
    try std.testing.expect(!fake.calls.items[1].is_verifier);
    try std.testing.expect(
        std.mem.indexOf(u8, fake.calls.items[1].prompt, "missing edge test") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, fake.calls.items[1].prompt, etiquette.reminder_sentence) != null,
    );
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            fake.calls.items[1].prompt,
            "Follow all project etiquette below",
        ) == null,
    );
    try std.testing.expect(fake.calls.items[2].is_verifier);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            fake.calls.items[2].prompt,
            "Follow all project etiquette below",
        ) != null,
    );

    var final_state = try store.loadState(std.testing.allocator, state.id);
    defer final_state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.complete, final_state.value.status);
    try std.testing.expectEqual(@as(u32, 6), final_state.value.etiquette_submissions);
    try std.testing.expect(final_state.value.etiquette_initialized);
}

test "retry reuses etiquette and verifier feedback once and advances one submission" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    try tmp.dir.createDirPath(io, etiquette.directory_name);
    try tmp.dir.writeFile(io, .{ .sub_path = "etiquette/10-build.md", .data = "Build cleanly.\n" });

    var store = try store_mod.Store.init(allocator, io, root);
    defer store.deinit(std.testing.allocator);
    const state: store_mod.LoopState = .{
        .id = "retry-etiquette",
        .status = .paused,
        .backend = .codex,
        .verify_enabled = false,
        .cwd = root,
        .objective = "Keep retrying safely.",
        .worker_session_id = "worker-session",
        .turns_completed = 5,
        .etiquette_active = true,
        .etiquette_initialized = true,
        .etiquette_interval = 5,
        .etiquette_submissions = 5,
        .last_verifier_feedback = "repair the edge case",
        .started_at_ms = 1,
        .updated_at_ms = 1,
    };
    try store.createLoop(std.testing.allocator, state);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var diagnostics = std.Io.Writer.Allocating.init(allocator);
    defer diagnostics.deinit();
    var sleeper = FakeSleeper{ .allocator = allocator };
    defer sleeper.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .worker_retry_fail, .worker_progress, .worker_complete },
    };
    defer fake.deinit(allocator);
    const services: Services = .{
        .allocator = allocator,
        .io = io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .stderr = &diagnostics.writer,
        .sleeper = sleeper.sleeper(),
    };
    try std.testing.expectEqual(ExitCode.ok, try resumeLoopWithOptions(services, state.id, .{}));
    try std.testing.expectEqual(@as(usize, 3), fake.calls.items.len);
    try std.testing.expectEqualStrings(fake.calls.items[0].prompt, fake.calls.items[1].prompt);
    for (fake.calls.items[0..2]) |call| {
        try std.testing.expect(std.mem.indexOf(
            u8,
            call.prompt,
            etiquette.reminder_sentence,
        ) != null);
        try std.testing.expect(std.mem.indexOf(u8, call.prompt, "repair the edge case") != null);
    }
    try std.testing.expect(
        std.mem.indexOf(u8, fake.calls.items[2].prompt, "repair the edge case") == null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, fake.calls.items[2].prompt, etiquette.reminder_sentence) == null,
    );

    var final_state = try store.loadState(std.testing.allocator, state.id);
    defer final_state.deinit();
    try std.testing.expectEqual(@as(u32, 7), final_state.value.etiquette_submissions);
    try std.testing.expect(final_state.value.last_verifier_feedback == null);
}

test "pre-feature state activates from its saved cwd on the next worker turn" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const original_cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(original_cwd);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.resolve(
        allocator,
        &.{ original_cwd, ".zig-cache/tmp", tmp.sub_path[0..] },
    );
    defer allocator.free(root);
    try tmp.dir.createDirPath(io, etiquette.directory_name);
    try tmp.dir.writeFile(io, .{ .sub_path = "etiquette/10-build.md", .data = "Build cleanly.\n" });

    const LegacyState = struct {
        schema_version: u32 = 1,
        id: []const u8,
        status: store_mod.LoopStatus = .paused,
        backend: backend.BackendKind,
        cwd: []const u8,
        objective: []const u8,
        worker_session_id: ?[]const u8,
        turns_completed: u32,
        verify_enabled: bool = false,
        objective_update_pending: bool = true,
        started_at_ms: u64 = 1,
        updated_at_ms: u64 = 1,
    };
    const raw = try std.json.Stringify.valueAlloc(allocator, LegacyState{
        .id = "legacy-etiquette",
        .backend = .codex,
        .cwd = root,
        .objective = "Resume old work.",
        .worker_session_id = "legacy-session",
        .turns_completed = 3,
    }, .{});
    defer allocator.free(raw);
    try tmp.dir.createDir(io, "legacy-etiquette", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "legacy-etiquette/state.json", .data = raw });

    var store = try store_mod.Store.init(allocator, io, root);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var diagnostics = std.Io.Writer.Allocating.init(allocator);
    defer diagnostics.deinit();
    var fake = FakeRunner{ .store = &store, .script = &.{ .worker_progress, .worker_complete } };
    defer fake.deinit(allocator);
    const result = try resumeLoopWithOptions(.{
        .allocator = allocator,
        .io = io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .stderr = &diagnostics.writer,
    }, "legacy-etiquette", .{});
    try std.testing.expectEqual(ExitCode.ok, result);
    try std.testing.expectEqual(@as(usize, 2), fake.calls.items.len);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            fake.calls.items[0].prompt,
            "The active Matcha loop objective was updated",
        ) != null,
    );
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            fake.calls.items[0].prompt,
            "Follow all project etiquette below",
        ) != null,
    );
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            fake.calls.items[1].prompt,
            "Follow all project etiquette below",
        ) == null,
    );

    var final_state = try store.loadState(std.testing.allocator, "legacy-etiquette");
    defer final_state.deinit();
    try std.testing.expectEqual(@as(u32, 2), final_state.value.schema_version);
    try std.testing.expectEqualStrings(root, final_state.value.cwd);
    try std.testing.expectEqual(store_mod.LoopStatus.complete, final_state.value.status);
    try std.testing.expect(final_state.value.etiquette_active);
    try std.testing.expect(final_state.value.etiquette_initialized);
    try std.testing.expectEqual(@as(u32, 2), final_state.value.etiquette_submissions);
}

test "budget wrap-up at a reminder boundary suppresses etiquette and does not advance" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    try tmp.dir.createDirPath(io, etiquette.directory_name);
    try tmp.dir.writeFile(io, .{ .sub_path = "etiquette/10-build.md", .data = "Build cleanly.\n" });

    var store = try store_mod.Store.init(allocator, io, root);
    defer store.deinit(std.testing.allocator);
    const state: store_mod.LoopState = .{
        .id = "budget-etiquette",
        .status = .active,
        .backend = .codex,
        .verify_enabled = false,
        .cwd = root,
        .objective = "Finish within budget.",
        .worker_session_id = "worker-session",
        .turns_completed = 1,
        .max_turns = 1,
        .etiquette_active = true,
        .etiquette_initialized = true,
        .etiquette_interval = 5,
        .etiquette_submissions = 5,
        .started_at_ms = 1,
        .updated_at_ms = 1,
    };
    try store.createLoop(std.testing.allocator, state);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var diagnostics = std.Io.Writer.Allocating.init(allocator);
    defer diagnostics.deinit();
    var fake = FakeRunner{ .store = &store, .script = &.{.worker_budget_wrapup} };
    defer fake.deinit(allocator);
    const services: Services = .{
        .allocator = allocator,
        .io = io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .stderr = &diagnostics.writer,
    };
    try std.testing.expectEqual(
        ExitCode.failure,
        try runExisting(services, runOptionsFromState(state), state.id, false),
    );
    try std.testing.expectEqual(@as(usize, 1), fake.calls.items.len);
    try std.testing.expect(
        std.mem.indexOf(u8, fake.calls.items[0].prompt, "soft wrap-up turn") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, fake.calls.items[0].prompt, etiquette.reminder_sentence) == null,
    );
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            fake.calls.items[0].prompt,
            "Follow all project etiquette below",
        ) == null,
    );

    var final_state = try store.loadState(std.testing.allocator, state.id);
    defer final_state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.budget_limited, final_state.value.status);
    try std.testing.expectEqual(@as(u32, 5), final_state.value.etiquette_submissions);
    try std.testing.expect(final_state.value.etiquette_initialized);
}

test "completed and blocked loops start no child on resume" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, io, root);
    defer store.deinit(std.testing.allocator);
    var fake = FakeRunner{ .store = &store, .script = &.{} };
    defer fake.deinit(allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    const services: Services = .{
        .allocator = allocator,
        .io = io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
    };
    const cases = [_]struct { id: []const u8, status: store_mod.LoopStatus }{
        .{ .id = "complete-loop", .status = .complete },
        .{ .id = "blocked-loop", .status = .blocked },
    };
    for (cases) |case| {
        try store.createLoop(std.testing.allocator, .{
            .id = case.id,
            .status = case.status,
            .backend = .codex,
            .verify_enabled = false,
            .cwd = root,
            .objective = "Already done.",
            .started_at_ms = 1,
            .updated_at_ms = 1,
        });
        try std.testing.expectError(
            error.LoopCannotResume,
            resumeLoopWithOptions(services, case.id, .{}),
        );
    }
    try std.testing.expectEqual(@as(usize, 0), fake.calls.items.len);
}

pub fn expectBudgetRun(
    store: *store_mod.Store,
    fake: *const FakeRunner,
    output: []const u8,
    allocator: std.mem.Allocator,
    exit_code: ExitCode,
    expected_turns: u32,
    expected_tokens: u64,
) !void {
    try std.testing.expectEqual(ExitCode.failure, exit_code);
    try std.testing.expectEqual(
        @as(usize, if (expected_turns == 3) 3 else 2),
        fake.calls.items.len,
    );
    for (fake.calls.items, 0..) |call, index| {
        const is_wrapup = index + 1 == fake.calls.items.len;
        try std.testing.expectEqual(
            is_wrapup,
            std.mem.indexOf(u8, call.prompt, "soft wrap-up turn") != null,
        );
    }
    try std.testing.expect(std.mem.indexOf(u8, output, "matcha loop resume") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Turns:") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Tokens:") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Elapsed:") != null);
    const id = try store.resolveLatestLoopId(
        std.testing.allocator,
    );
    defer allocator.free(id.?);
    var state = try store.loadState(std.testing.allocator, id.?);
    defer state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.budget_limited, state.value.status);
    try std.testing.expectEqual(expected_turns, state.value.turns_completed);
    try std.testing.expectEqual(expected_tokens, state.value.tokens_used);
}

test "compaction handoff resets session and injects a one-shot prompt without consuming turns" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{
            .worker_progress,
            .handoff_progress,
            .worker_progress_below_threshold,
            .worker_complete,
        },
        .input_tokens_per_turn = 80,
    };
    defer fake.deinit(allocator);
    const exit_code = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
    }, .{
        .backend = .codex,
        .verify_enabled = false,
        .max_turns = 3,
        .context_window = 100,
        .compact_threshold_pct = 50,
        .prompt = "Finish the work.",
    });
    try std.testing.expectEqual(ExitCode.ok, exit_code);
    try std.testing.expectEqual(@as(usize, 4), fake.calls.items.len);
    try std.testing.expect(fake.calls.items[0].session_id_absent);
    try std.testing.expect(!fake.calls.items[1].session_id_absent);
    try std.testing.expect(
        std.mem.indexOf(u8, fake.calls.items[1].prompt, "concise handoff") != null,
    );
    try std.testing.expect(fake.calls.items[2].session_id_absent);
    try std.testing.expect(
        std.mem.indexOf(u8, fake.calls.items[2].prompt, "<compaction_handoff>") != null,
    );
    try std.testing.expect(!fake.calls.items[3].session_id_absent);
    try std.testing.expect(
        std.mem.indexOf(u8, fake.calls.items[3].prompt, "<compaction_handoff>") == null,
    );
    const id = try store.resolveLatestLoopId(allocator);
    defer allocator.free(id.?);
    var final_state = try store.loadState(allocator, id.?);
    defer final_state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.complete, final_state.value.status);
    try std.testing.expectEqual(@as(u32, 3), final_state.value.turns_completed);
    try std.testing.expectEqual(@as(u64, 40), final_state.value.tokens_used);
    try std.testing.expectEqual(@as(u64, 80), final_state.value.last_turn_input_tokens);
    try std.testing.expect(final_state.value.pending_handoff == null);
}

test "failed compaction handoff falls back to worker summary and still rotates" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .worker_progress, .handoff_timeout, .worker_complete },
        .input_tokens_per_turn = 80,
    };
    defer fake.deinit(allocator);
    const exit_code = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
    }, .{
        .backend = .codex,
        .verify_enabled = false,
        .context_window = 100,
        .compact_threshold_pct = 50,
        .turn_timeout_seconds = 1,
        .prompt = "Finish the work.",
    });
    try std.testing.expectEqual(ExitCode.ok, exit_code);
    try std.testing.expectEqual(@as(usize, 3), fake.calls.items.len);
    try std.testing.expect(fake.calls.items[2].session_id_absent);
    try std.testing.expect(
        std.mem.indexOf(u8, fake.calls.items[2].prompt, "fake progress") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, output.written(), "handoff fallback summary") != null,
    );
    const id = try store.resolveLatestLoopId(allocator);
    defer allocator.free(id.?);
    var final_state = try store.loadState(allocator, id.?);
    defer final_state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.complete, final_state.value.status);
    try std.testing.expectEqual(@as(u32, 2), final_state.value.turns_completed);
    try std.testing.expectEqual(@as(u64, 20), final_state.value.tokens_used);
}

test "compaction does not run when a worker enters verification or completes" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .worker_complete, .verifier_pass },
        .input_tokens_per_turn = 80,
    };
    defer fake.deinit(allocator);
    const exit_code = try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
    }, .{
        .backend = .codex,
        .context_window = 100,
        .compact_threshold_pct = 50,
        .prompt = "Finish the work.",
    });
    try std.testing.expectEqual(ExitCode.ok, exit_code);
    try std.testing.expectEqual(@as(usize, 2), fake.calls.items.len);
    try std.testing.expect(fake.calls.items[1].is_verifier);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "context compacted") == null);
}

test "compaction does not run in fresh mode or when threshold is unset" {
    const allocator = std.testing.allocator;
    const cases = [_]struct {
        name: []const u8,
        context_mode: options.ContextMode,
        threshold: ?u8,
    }{
        .{ .name = "fresh", .context_mode = .fresh, .threshold = 50 },
        .{ .name = "unset", .context_mode = .@"continue", .threshold = null },
    };
    for (cases, 0..) |case, index| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try std.fmt.allocPrint(
            allocator,
            ".zig-cache/tmp/{s}/{s}",
            .{ tmp.sub_path, case.name },
        );
        defer allocator.free(root);
        var store = try store_mod.Store.init(allocator, std.testing.io, root);
        defer store.deinit(std.testing.allocator);
        var environment = std.process.Environ.Map.init(allocator);
        defer environment.deinit();
        var output = std.Io.Writer.Allocating.init(allocator);
        defer output.deinit();
        var fake = FakeRunner{
            .store = &store,
            .script = &.{ .worker_progress, .worker_complete },
            .input_tokens_per_turn = 80,
        };
        defer fake.deinit(allocator);
        const exit_code = try run(.{
            .allocator = allocator,
            .io = std.testing.io,
            .store = &store,
            .parent_environment = &environment,
            .runner = fake.runner(),
            .stdout = &output.writer,
        }, .{
            .backend = .codex,
            .verify_enabled = false,
            .context_mode = case.context_mode,
            .context_window = 100,
            .compact_threshold_pct = case.threshold,
            .prompt = "Finish the work.",
        });
        try std.testing.expectEqual(ExitCode.ok, exit_code);
        try std.testing.expectEqual(@as(usize, 2), fake.calls.items.len);
        try std.testing.expect(fake.calls.items[0].session_id_absent);
        try std.testing.expectEqual(index == 0, fake.calls.items[1].session_id_absent);
        try std.testing.expect(std.mem.indexOf(u8, output.written(), "context compacted") == null);
    }
}

test "compaction does not run after a worker reaches blocked status" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try store_mod.Store.init(allocator, io, root);
    defer store.deinit(std.testing.allocator);
    const state: store_mod.LoopState = .{
        .id = "blocked-compaction",
        .status = .active,
        .backend = .codex,
        .verify_enabled = false,
        .cwd = root,
        .objective = "Finish the work.",
        .worker_session_id = "worker-session",
        .turns_completed = 1,
        .blocked_strikes = store_mod.max_blocked_strikes - 1,
        .compact_threshold_pct = 50,
        .context_window = 100,
        .started_at_ms = 1,
        .updated_at_ms = 1,
    };
    try store.createLoop(allocator, state);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{.worker_blocked},
        .input_tokens_per_turn = 80,
    };
    defer fake.deinit(allocator);
    const services: Services = .{
        .allocator = allocator,
        .io = io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
    };
    try std.testing.expectEqual(
        ExitCode.failure,
        try runExisting(services, runOptionsFromState(state), state.id, false),
    );
    try std.testing.expectEqual(@as(usize, 1), fake.calls.items.len);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "context compacted") == null);
    var final_state = try store.loadState(allocator, state.id);
    defer final_state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.blocked, final_state.value.status);
}

test "fresh context worker turns omit session ids for every backend" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const kinds = [_]backend.BackendKind{ .codex, .droid, .agy };
    for (kinds, 0..) |kind, index| {
        const store_dir = try std.fmt.allocPrint(
            allocator,
            "{s}/fresh-loops-{d}",
            .{ root, index },
        );
        defer allocator.free(store_dir);
        var store = try store_mod.Store.init(allocator, io, store_dir);
        defer store.deinit(std.testing.allocator);
        var environment = std.process.Environ.Map.init(allocator);
        defer environment.deinit();
        try environment.put("PATH", "/bin:/usr/bin");
        var output = std.Io.Writer.Allocating.init(allocator);
        defer output.deinit();
        var diagnostics = std.Io.Writer.Allocating.init(allocator);
        defer diagnostics.deinit();
        var fake = FakeRunner{
            .store = &store,
            .script = &.{ .worker_progress, .worker_progress, .worker_complete },
        };
        defer fake.deinit(allocator);
        const result = try run(.{
            .allocator = allocator,
            .io = io,
            .store = &store,
            .parent_environment = &environment,
            .runner = fake.runner(),
            .stdout = &output.writer,
            .stderr = &diagnostics.writer,
        }, .{
            .backend = kind,
            .verify_enabled = false,
            .prompt = "Land the fresh slice.",
            .context_mode = .fresh,
            .context_mode_explicit = true,
        });
        try std.testing.expectEqual(ExitCode.ok, result);
        const latest = try store.resolveLatestLoopId(allocator);
        try std.testing.expect(latest != null);
        const id = latest.?;
        defer allocator.free(id);
        try std.testing.expectEqual(@as(usize, 3), fake.calls.items.len);
        for (fake.calls.items, 0..) |call, call_index| {
            try std.testing.expectEqual(kind, call.backend);
            try std.testing.expect(call.session_id_absent);
            try std.testing.expect(
                std.mem.indexOf(u8, call.prompt, "Land the fresh slice.") != null,
            );
            const fresh_marker = std.mem.indexOf(
                u8,
                call.prompt,
                "This turn starts a brand-new session with no prior chat history.",
            ) != null;
            try std.testing.expectEqual(call_index > 0, fresh_marker);
        }
        try std.testing.expect(
            std.mem.indexOf(u8, output.written(), "cannot continue") == null,
        );
        var final_state = try store.loadState(std.testing.allocator, id);
        defer final_state.deinit();
        try std.testing.expectEqual(store_mod.LoopStatus.complete, final_state.value.status);
        try std.testing.expect(final_state.value.worker_session_id == null);
        const turns_path = try std.fmt.allocPrint(
            allocator,
            "{s}/{s}/turns.jsonl",
            .{ store_dir, id },
        );
        defer allocator.free(turns_path);
        const turns_log = try std.Io.Dir.cwd().readFileAlloc(
            io,
            turns_path,
            allocator,
            .unlimited,
        );
        defer allocator.free(turns_log);
        try std.testing.expectEqual(
            @as(usize, 3),
            std.mem.count(u8, turns_log, "\"worker-session\""),
        );
    }
}

test "fresh context tolerates a backend that emits no session id" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const store_dir = try std.fmt.allocPrint(allocator, "{s}/loops", .{root});
    defer allocator.free(store_dir);
    var store = try store_mod.Store.init(allocator, io, store_dir);
    defer store.deinit(std.testing.allocator);
    const id = "fresh-no-session";
    try store.createLoop(std.testing.allocator, .{
        .id = id,
        .status = .paused,
        .backend = .droid,
        .verify_enabled = false,
        .cwd = root,
        .objective = "Survive a stateless backend.",
        .context_mode = .fresh,
        .started_at_ms = 1,
        .updated_at_ms = 1,
    });
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("PATH", "/bin:/usr/bin");
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var diagnostics = std.Io.Writer.Allocating.init(allocator);
    defer diagnostics.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .worker_progress, .worker_progress, .worker_complete },
        .no_session_id = true,
    };
    defer fake.deinit(allocator);
    const result = try resumeLoopWithOptions(.{
        .allocator = allocator,
        .io = io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .stderr = &diagnostics.writer,
    }, id, .{});
    try std.testing.expectEqual(ExitCode.ok, result);
    try std.testing.expectEqual(@as(usize, 3), fake.calls.items.len);
    for (fake.calls.items) |call| {
        try std.testing.expect(call.session_id_absent);
    }
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            output.written(),
            "cannot continue: backend did not provide a worker session ID",
        ) == null,
    );
    var final_state = try store.loadState(std.testing.allocator, id);
    defer final_state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.complete, final_state.value.status);
}

test "continue mode reuses the worker session on every later turn" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const store_dir = try std.fmt.allocPrint(allocator, "{s}/loops", .{root});
    defer allocator.free(store_dir);
    var store = try store_mod.Store.init(allocator, io, store_dir);
    defer store.deinit(std.testing.allocator);
    const id = "continue-session";
    try store.createLoop(std.testing.allocator, .{
        .id = id,
        .status = .paused,
        .backend = .agy,
        .verify_enabled = false,
        .cwd = root,
        .objective = "Keep the shared session.",
        .started_at_ms = 1,
        .updated_at_ms = 1,
    });
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("PATH", "/bin:/usr/bin");
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var diagnostics = std.Io.Writer.Allocating.init(allocator);
    defer diagnostics.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .worker_progress, .worker_progress, .worker_complete },
    };
    defer fake.deinit(allocator);
    const result = try resumeLoopWithOptions(.{
        .allocator = allocator,
        .io = io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .stderr = &diagnostics.writer,
    }, id, .{});
    try std.testing.expectEqual(ExitCode.ok, result);
    try std.testing.expectEqual(@as(usize, 3), fake.calls.items.len);
    for (fake.calls.items, 0..) |call, call_index| {
        try std.testing.expectEqual(call_index == 0, call.session_id_absent);
        const fresh_marker = std.mem.indexOf(
            u8,
            call.prompt,
            "This turn starts a brand-new session with no prior chat history.",
        ) != null;
        try std.testing.expect(!fresh_marker);
    }
    var final_state = try store.loadState(std.testing.allocator, id);
    defer final_state.deinit();
    try std.testing.expectEqualStrings(
        "worker-session",
        final_state.value.worker_session_id.?,
    );
}

test "continue mode still fails when the backend never supplies a session id" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const store_dir = try std.fmt.allocPrint(allocator, "{s}/loops", .{root});
    defer allocator.free(store_dir);
    var store = try store_mod.Store.init(allocator, io, store_dir);
    defer store.deinit(std.testing.allocator);
    const id = "continue-no-session";
    try store.createLoop(std.testing.allocator, .{
        .id = id,
        .status = .paused,
        .backend = .codex,
        .verify_enabled = false,
        .cwd = root,
        .objective = "Require a resumable session.",
        .started_at_ms = 1,
        .updated_at_ms = 1,
    });
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("PATH", "/bin:/usr/bin");
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var diagnostics = std.Io.Writer.Allocating.init(allocator);
    defer diagnostics.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .worker_progress, .worker_progress },
        .no_session_id = true,
    };
    defer fake.deinit(allocator);
    const result = try resumeLoopWithOptions(.{
        .allocator = allocator,
        .io = io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .stderr = &diagnostics.writer,
    }, id, .{});
    try std.testing.expectEqual(ExitCode.failure, result);
    try std.testing.expectEqual(@as(usize, 1), fake.calls.items.len);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            output.written(),
            "cannot continue: backend did not provide a worker session ID",
        ) != null,
    );
}

test "fresh context delivers verifier rejection to exactly the next worker turn" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const store_dir = try std.fmt.allocPrint(allocator, "{s}/loops", .{root});
    defer allocator.free(store_dir);
    var store = try store_mod.Store.init(allocator, io, store_dir);
    defer store.deinit(std.testing.allocator);
    const id = "fresh-feedback";
    try store.createLoop(std.testing.allocator, .{
        .id = id,
        .status = .paused,
        .backend = .codex,
        .verify_enabled = true,
        .cwd = root,
        .objective = "Address the verifier findings.",
        .context_mode = .fresh,
        .started_at_ms = 1,
        .updated_at_ms = 1,
    });
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("PATH", "/bin:/usr/bin");
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var diagnostics = std.Io.Writer.Allocating.init(allocator);
    defer diagnostics.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{
            .worker_complete,
            .verifier_reject,
            .worker_progress,
            .worker_progress,
            .worker_complete,
            .verifier_pass,
        },
    };
    defer fake.deinit(allocator);
    const result = try resumeLoopWithOptions(.{
        .allocator = allocator,
        .io = io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .stderr = &diagnostics.writer,
    }, id, .{});
    try std.testing.expectEqual(ExitCode.ok, result);
    try std.testing.expectEqual(@as(usize, 6), fake.calls.items.len);
    try std.testing.expect(!fake.calls.items[0].is_verifier);
    try std.testing.expect(fake.calls.items[1].is_verifier);
    const first_rejected = &fake.calls.items[2];
    try std.testing.expect(!first_rejected.is_verifier);
    try std.testing.expect(first_rejected.session_id_absent);
    try std.testing.expect(
        std.mem.indexOf(u8, first_rejected.prompt, "missing edge test") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            first_rejected.prompt,
            "This turn starts a brand-new session with no prior chat history.",
        ) != null,
    );
    const second_rejected = &fake.calls.items[3];
    try std.testing.expect(!second_rejected.is_verifier);
    try std.testing.expect(
        std.mem.indexOf(u8, second_rejected.prompt, "missing edge test") == null,
    );
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            second_rejected.prompt,
            "This turn starts a brand-new session with no prior chat history.",
        ) != null,
    );
    var final_state = try store.loadState(std.testing.allocator, id);
    defer final_state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.complete, final_state.value.status);
    try std.testing.expect(final_state.value.last_verifier_feedback == null);
}

test "fresh context delivers the full etiquette block on every worker turn" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    try tmp.dir.createDirPath(io, etiquette.directory_name);
    try tmp.dir.writeFile(io, .{ .sub_path = "etiquette/10-build.md", .data = "Build cleanly.\n" });
    const store_dir = try std.fmt.allocPrint(allocator, "{s}/loops", .{root});
    defer allocator.free(store_dir);
    var store = try store_mod.Store.init(allocator, io, store_dir);
    defer store.deinit(std.testing.allocator);
    const id = "fresh-etiquette";
    try store.createLoop(std.testing.allocator, .{
        .id = id,
        .status = .paused,
        .backend = .codex,
        .verify_enabled = false,
        .cwd = root,
        .objective = "Always follow the project rules.",
        .context_mode = .fresh,
        .started_at_ms = 1,
        .updated_at_ms = 1,
    });
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("PATH", "/bin:/usr/bin");
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var diagnostics = std.Io.Writer.Allocating.init(allocator);
    defer diagnostics.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .worker_progress, .worker_progress, .worker_complete },
    };
    defer fake.deinit(allocator);
    const result = try resumeLoopWithOptions(.{
        .allocator = allocator,
        .io = io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .stderr = &diagnostics.writer,
    }, id, .{});
    try std.testing.expectEqual(ExitCode.ok, result);
    try std.testing.expectEqual(@as(usize, 3), fake.calls.items.len);
    for (fake.calls.items) |call| {
        try std.testing.expect(
            std.mem.indexOf(u8, call.prompt, etiquette.startup_sentence) != null,
        );
        try std.testing.expect(std.mem.indexOf(u8, call.prompt, "Build cleanly.") != null);
        try std.testing.expect(
            std.mem.indexOf(u8, call.prompt, etiquette.reminder_sentence) == null,
        );
    }
    var final_state = try store.loadState(std.testing.allocator, id);
    defer final_state.deinit();
    try std.testing.expectEqual(@as(u32, 3), final_state.value.etiquette_submissions);
    try std.testing.expect(final_state.value.etiquette_initialized);
}

test "fresh context keeps a pending rejection through an objective update" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const store_dir = try std.fmt.allocPrint(allocator, "{s}/loops", .{root});
    defer allocator.free(store_dir);
    var store = try store_mod.Store.init(allocator, io, store_dir);
    defer store.deinit(std.testing.allocator);
    const id = "fresh-objective-feedback";
    try store.createLoop(std.testing.allocator, .{
        .id = id,
        .status = .paused,
        .backend = .codex,
        .verify_enabled = false,
        .cwd = root,
        .objective = "old objective",
        .worker_session_id = "stale-session",
        .context_mode = .fresh,
        .turns_completed = 1,
        .last_verifier_feedback = "missing edge test",
        .started_at_ms = 1,
        .updated_at_ms = 1,
    });
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("PATH", "/bin:/usr/bin");
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var diagnostics = std.Io.Writer.Allocating.init(allocator);
    defer diagnostics.deinit();
    var fake = FakeRunner{
        .store = &store,
        .script = &.{ .worker_progress, .worker_progress, .worker_complete },
    };
    defer fake.deinit(allocator);
    const result = try resumeLoopWithOptions(.{
        .allocator = allocator,
        .io = io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .stderr = &diagnostics.writer,
    }, id, .{ .objective = "new objective" });
    try std.testing.expectEqual(ExitCode.ok, result);
    try std.testing.expectEqual(@as(usize, 3), fake.calls.items.len);
    const objective_turn = &fake.calls.items[0];
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            objective_turn.prompt,
            "The active Matcha loop objective was updated by the user.",
        ) != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, objective_turn.prompt, "new objective") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, objective_turn.prompt, "missing edge test") == null,
    );
    const delivered_turn = &fake.calls.items[1];
    try std.testing.expect(
        std.mem.indexOf(u8, delivered_turn.prompt, "missing edge test") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            delivered_turn.prompt,
            "This turn starts a brand-new session with no prior chat history.",
        ) != null,
    );
    try std.testing.expect(delivered_turn.session_id_absent);
    const settled_turn = &fake.calls.items[2];
    try std.testing.expect(
        std.mem.indexOf(u8, settled_turn.prompt, "missing edge test") == null,
    );
    var final_state = try store.loadState(std.testing.allocator, id);
    defer final_state.deinit();
    try std.testing.expectEqual(store_mod.LoopStatus.complete, final_state.value.status);
    try std.testing.expect(final_state.value.last_verifier_feedback == null);
}

test "resuming with fresh context clears the stale worker session id" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    const store_dir = try std.fmt.allocPrint(allocator, "{s}/loops", .{root});
    defer allocator.free(store_dir);
    var store = try store_mod.Store.init(allocator, io, store_dir);
    defer store.deinit(std.testing.allocator);
    const id = "fresh-clears-session";
    try store.createLoop(std.testing.allocator, .{
        .id = id,
        .status = .paused,
        .backend = .codex,
        .verify_enabled = false,
        .cwd = root,
        .objective = "Drop the replayed session.",
        .worker_session_id = "stale-session",
        .last_turn_input_tokens = 5000,
        .turns_completed = 3,
        .started_at_ms = 1,
        .updated_at_ms = 1,
    });
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("PATH", "/bin:/usr/bin");
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var diagnostics = std.Io.Writer.Allocating.init(allocator);
    defer diagnostics.deinit();
    var fake = FakeRunner{ .store = &store, .script = &.{.worker_interrupted} };
    defer fake.deinit(allocator);
    const result = try resumeLoopWithOptions(.{
        .allocator = allocator,
        .io = io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .stderr = &diagnostics.writer,
    }, id, .{ .context_mode = .fresh });
    try std.testing.expectEqual(ExitCode.failure, result);
    try std.testing.expectEqual(@as(usize, 1), fake.calls.items.len);
    try std.testing.expect(fake.calls.items[0].session_id_absent);
    try std.testing.expect(
        std.mem.indexOf(u8, output.written(), "Resume: matcha loop resume") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Attach:") == null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "stale-session") == null);
    var final_state = try store.loadState(std.testing.allocator, id);
    defer final_state.deinit();
    try std.testing.expectEqual(options.ContextMode.fresh, final_state.value.context_mode);
    try std.testing.expect(final_state.value.worker_session_id == null);
    try std.testing.expectEqual(@as(u64, 0), final_state.value.last_turn_input_tokens);
    try std.testing.expectEqual(store_mod.LoopStatus.paused, final_state.value.status);
}

pub const FakeStep = enum {
    worker_progress,
    worker_progress_below_threshold,
    worker_complete,
    verifier_reject,
    verifier_no_verdict,
    worker_repaired,
    verifier_pass,
    worker_blocked,
    worker_budget_wrapup,
    worker_retry_fail,
    worker_interrupted,
    worker_timeout,
    handoff_progress,
    handoff_timeout,
    verifier_timeout,
    verifier_pass_timeout,
};

pub const FakeSleeper = struct {
    allocator: std.mem.Allocator,
    delays: std.ArrayList(u64) = .empty,

    fn sleeper(self: *FakeSleeper) Sleeper {
        return .{ .context = @ptrCast(self), .sleepFn = FakeSleeper.sleep };
    }

    fn deinit(self: *FakeSleeper) void {
        self.delays.deinit(self.allocator);
    }

    fn sleep(context: *anyopaque, _: std.Io, milliseconds: u64) anyerror!void {
        const self: *FakeSleeper = @ptrCast(@alignCast(context));
        try self.delays.append(self.allocator, milliseconds);
    }
};

pub const FakeClock = struct {
    now_ms: u64,

    fn reader(self: *FakeClock) Clock {
        return .{ .context = @ptrCast(self), .nowMillisecondsFn = FakeClock.now };
    }

    fn now(context: *anyopaque) u64 {
        const self: *FakeClock = @ptrCast(@alignCast(context));
        return self.now_ms;
    }
};

const FakeCall = struct {
    argv_json: []u8,
    executable: []u8,
    backend: backend.BackendKind,
    is_verifier: bool,
    session_id_absent: bool,
    prompt: []u8,
    timeout_ms: ?u64 = null,
    java_home: ?[]u8 = null,
    unrelated: ?[]u8 = null,
    child_path: ?[]u8 = null,

    fn deinit(self: *FakeCall, allocator: std.mem.Allocator) void {
        if (self.java_home) |value| allocator.free(value);
        if (self.unrelated) |value| allocator.free(value);
        if (self.child_path) |value| allocator.free(value);
        allocator.free(self.prompt);
        allocator.free(self.executable);
        allocator.free(self.argv_json);
    }
};

pub const FakeRunner = struct {
    store: *store_mod.Store,
    script: []const FakeStep,
    calls: std.ArrayList(FakeCall) = .empty,
    next_step: usize = 0,
    preflight_calls: std.ArrayList(backend.BackendKind) = .empty,
    fail_second_preflight: bool = false,
    validate_executables: bool = false,
    tokens_per_turn: u64 = 10,
    input_tokens_per_turn: u64 = 0,
    no_session_id: bool = false,
    clock: ?*FakeClock = null,
    advance_clock_ms: u64 = 0,

    fn runner(self: *FakeRunner) backend.BackendRunner {
        return .{
            .context = @ptrCast(self),
            .runTurnFn = FakeRunner.runTurn,
            .preflightFn = FakeRunner.preflight,
        };
    }

    fn preflight(context: *anyopaque, request: backend.PreflightRequest) anyerror!void {
        const self: *FakeRunner = @ptrCast(@alignCast(context));
        try self.preflight_calls.append(request.allocator, request.config.backend);
        if (self.validate_executables) {
            var real: backend.RealBackendRunner = .{};
            try real.runner().preflight(request);
        }
        if (self.fail_second_preflight and self.preflight_calls.items.len == 2)
            return error.FakeVerifierUnavailable;
    }

    fn deinit(self: *FakeRunner, allocator: std.mem.Allocator) void {
        self.preflight_calls.deinit(allocator);
        for (self.calls.items) |*call| call.deinit(allocator);
        self.calls.deinit(allocator);
    }

    fn recordFakeCall(
        self: *FakeRunner,
        request: backend.TurnRequest,
        is_verifier: bool,
        has_session_flag: bool,
    ) !void {
        const executable = try request.allocator.dupe(u8, request.argv[0]);
        errdefer request.allocator.free(executable);
        const prompt = try request.allocator.dupe(u8, request.prompt);
        errdefer request.allocator.free(prompt);
        const argv_json = try std.json.Stringify.valueAlloc(request.allocator, request.argv, .{});
        errdefer request.allocator.free(argv_json);
        const java_home = if (request.environ_map.get("JAVA_HOME")) |value|
            try request.allocator.dupe(
                u8,
                value,
            )
        else
            null;
        errdefer if (java_home) |value| request.allocator.free(value);
        const unrelated = if (request.environ_map.get("UNRELATED")) |value|
            try request.allocator.dupe(
                u8,
                value,
            )
        else
            null;
        errdefer if (unrelated) |value| request.allocator.free(value);
        const child_path = if (request.environ_map.get("PATH")) |value| try request.allocator.dupe(
            u8,
            value,
        ) else null;
        errdefer if (child_path) |value| request.allocator.free(value);
        try self.calls.append(request.allocator, .{
            .argv_json = argv_json,
            .executable = executable,
            .backend = request.backend,
            .is_verifier = is_verifier,
            .session_id_absent = !has_session_flag,
            .prompt = prompt,
            .timeout_ms = request.timeout_ms,
            .java_home = java_home,
            .unrelated = unrelated,
            .child_path = child_path,
        });
        if (is_verifier or request.on_session_id == null) return;
        if (self.no_session_id) return;
        const state_parsed = try self.store.loadState(std.testing.allocator, request.loop_id);
        const has_existing_session = state_parsed.value.worker_session_id != null;
        state_parsed.deinit();
        if (!has_existing_session) try request.on_session_id.?(
            request.session_context,
            "worker-session",
        );
    }

    fn runTurn(
        context: *anyopaque,
        request: backend.TurnRequest,
    ) anyerror!backend.TurnExecutionResult {
        const self: *FakeRunner = @ptrCast(@alignCast(context));
        if (self.next_step >= self.script.len) return error.UnexpectedFakeTurn;
        const step = self.script[self.next_step];
        self.next_step += 1;
        const is_verifier = step == .verifier_reject or step == .verifier_no_verdict or
            step == .verifier_pass or step == .verifier_timeout or step == .verifier_pass_timeout;
        const is_handoff = step == .handoff_progress or step == .handoff_timeout;
        if (is_verifier or is_handoff) {
            try std.testing.expect(request.on_session_id == null);
            try std.testing.expect(request.session_context == null);
        } else {
            const attached = try self.store.loadState(std.testing.allocator, request.loop_id);
            defer attached.deinit();
            const fresh = attached.value.context_mode == .fresh;
            try std.testing.expectEqual(fresh, request.on_session_id == null);
            try std.testing.expectEqual(fresh, request.session_context == null);
        }
        try std.testing.expectEqualStrings(
            request.loop_id,
            request.environ_map.get("MATCHA_LOOP_ID").?,
        );
        if (request.environ_map.get("ROLE_TEST")) |value| try std.testing.expectEqualStrings(
            "shared-value",
            value,
        );
        const has_session_flag = switch (request.backend) {
            .codex => argvHas(request.argv, "resume"),
            .droid => argvHas(request.argv, "-s"),
            .agy => argvHas(request.argv, "--conversation"),
        };
        try self.recordFakeCall(request, is_verifier, has_session_flag);

        if (step == .worker_retry_fail or step == .worker_interrupted) {
            return .{
                .allocator = request.allocator,
                .exit_code = if (step == .worker_interrupted) -1 else 7,
                .session_id = try request.allocator.dupe(u8, "worker-session"),
                .tokens_used = 0,
                .last_assistant_text = null,
                .stderr_tail = try request.allocator.dupe(
                    u8,
                    if (step == .worker_interrupted) "" else "transient backend outage",
                ),
                .was_interrupted = step == .worker_interrupted,
            };
        }

        if (step == .verifier_pass_timeout) {
            var loaded = try self.store.loadState(std.testing.allocator, request.loop_id);
            defer loaded.deinit();
            var passed = loaded.value;
            passed.status = .complete;
            try self.store.saveState(std.testing.allocator, passed);
        }
        if (step == .worker_timeout or step == .verifier_timeout or
            step == .verifier_pass_timeout or step == .handoff_timeout)
        {
            return .{
                .allocator = request.allocator,
                .exit_code = -1,
                .session_id = if (is_verifier or is_handoff or self.no_session_id)
                    null
                else
                    try request.allocator.dupe(u8, "worker-session"),
                .tokens_used = 0,
                .last_assistant_text = null,
                .stderr_tail = try request.allocator.dupe(u8, ""),
                .was_interrupted = false,
                .timed_out = true,
            };
        }

        var loaded = try self.store.loadState(std.testing.allocator, request.loop_id);
        defer loaded.deinit();
        var state = loaded.value;
        switch (step) {
            .worker_progress, .worker_progress_below_threshold, .handoff_progress => {},
            .worker_complete, .worker_repaired => {
                state.status = if (state.verify_enabled) .verifying else .complete;
                state.completion_summary = if (step == .worker_repaired) "Fixed the verifier " ++
                    "finding." else "Ready for verification.";
            },
            .verifier_reject => {
                state.status = .active;
                state.blocked_strikes = 0;
                state.last_verifier_feedback = "missing edge test";
            },
            .verifier_no_verdict => {},
            .verifier_pass => {
                state.status = .complete;
                state.completion_summary = "All requested checks pass.";
            },
            .worker_blocked => {
                state.blocked_strikes = @min(
                    state.blocked_strikes +| 1,
                    store_mod.max_blocked_strikes,
                );
                state.last_blocker_summary = "Need another path.";
                state.status = if (state.blocked_strikes >= store_mod.max_blocked_strikes)
                    .blocked
                else
                    .active;
            },
            .worker_budget_wrapup => {},
            .worker_retry_fail, .worker_interrupted => unreachable,
            .worker_timeout,
            .handoff_timeout,
            .verifier_timeout,
            .verifier_pass_timeout,
            => unreachable,
        }
        try self.store.saveState(std.testing.allocator, state);
        if (self.clock) |clock| clock.now_ms +|= self.advance_clock_ms;
        if (request.event_handler) |handler| handler(
            request.event_context,
            .{ .assistant_text = "fake progress" },
        );
        return .{
            .allocator = request.allocator,
            .exit_code = 0,
            .session_id = if (is_verifier) try request.allocator.dupe(
                u8,
                "verifier-session",
            ) else if (self.no_session_id) null else try request.allocator.dupe(
                u8,
                "worker-session",
            ),
            .tokens_used = self.tokens_per_turn,
            .last_input_tokens = if (step == .worker_progress_below_threshold)
                10
            else
                self.input_tokens_per_turn,
            .last_assistant_text = try request.allocator.dupe(u8, "fake progress"),
            .stderr_tail = try request.allocator.dupe(u8, ""),
            .was_interrupted = false,
        };
    }
};

pub fn argvHas(argv: []const []const u8, needle: []const u8) bool {
    for (argv) |arg| if (std.mem.eql(u8, arg, needle)) return true;
    return false;
}

pub fn expectFakeCall(
    call: *const FakeCall,
    expected_backend: backend.BackendKind,
    expected_resume: bool,
    expected_prompt_fragment: []const u8,
) !void {
    try std.testing.expectEqual(expected_backend, call.backend);
    try std.testing.expectEqual(expected_backend == .agy, call.is_verifier);
    try std.testing.expectEqual(expected_resume, !call.session_id_absent);
    try std.testing.expect(std.mem.indexOf(u8, call.prompt, expected_prompt_fragment) != null);
}

pub const ReminderCase = struct {
    interval: u32,
    calls: usize,
    reminders: []const usize,
};

pub fn runReminderCase(
    allocator: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    case: ReminderCase,
    kind: backend.BackendKind,
    case_index: usize,
    backend_index: usize,
) !void {
    const store_dir = try std.fmt.allocPrint(
        allocator,
        "{s}/loops-{d}-{d}",
        .{ root, case_index, backend_index },
    );
    defer allocator.free(store_dir);
    var store = try store_mod.Store.init(allocator, io, store_dir);
    defer store.deinit(std.testing.allocator);
    const id = try std.fmt.allocPrint(
        allocator,
        "reminders-{d}-{s}",
        .{ case_index, @tagName(kind) },
    );
    defer allocator.free(id);
    try store.createLoop(std.testing.allocator, .{
        .id = id,
        .status = .paused,
        .backend = kind,
        .verify_enabled = false,
        .cwd = root,
        .objective = "Keep working.",
        .etiquette_interval = case.interval,
        .started_at_ms = 1,
        .updated_at_ms = 1,
    });

    const script = try allocator.alloc(FakeStep, case.calls);
    defer allocator.free(script);
    @memset(script, .worker_progress);
    script[case.calls - 1] = .worker_complete;

    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("PATH", "/bin:/usr/bin");
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var diagnostics = std.Io.Writer.Allocating.init(allocator);
    defer diagnostics.deinit();
    var fake = FakeRunner{ .store = &store, .script = script };
    defer fake.deinit(allocator);
    const result = try resumeLoopWithOptions(.{
        .allocator = allocator,
        .io = io,
        .store = &store,
        .parent_environment = &environment,
        .runner = fake.runner(),
        .stdout = &output.writer,
        .stderr = &diagnostics.writer,
    }, id, .{});
    try std.testing.expectEqual(ExitCode.ok, result);
    try std.testing.expectEqual(case.calls, fake.calls.items.len);

    try expectReminderCalls(fake.calls.items, kind, case);
    try expectReminderFinalState(&store, id, case);
}

test "compaction comparison stays exact beyond u64 multiplication overflow" {
    const huge_input: u64 = 2_000_000_000_000_000_000;
    try std.testing.expect(subject.compactionThresholdReached(huge_input, 1_000_000, 50));
    try std.testing.expect(subject.compactionThresholdReached(
        9_223_372_036_854_775_808,
        1_000_000,
        50,
    ));
    try std.testing.expect(!subject.compactionThresholdReached(
        100_000_000_000_000_000,
        200_000_000_000_000_000,
        100,
    ));
    try std.testing.expect(subject.compactionThresholdReached(500, 1_000, 50));
    try std.testing.expect(!subject.compactionThresholdReached(499, 1_000, 50));
    try std.testing.expect(subject.compactionThresholdReached(100, 100, 100));
}

test "fallback context window notice prints once only without a window or family match" {
    const a = std.testing.allocator;
    const cases = [_]struct {
        window: ?u64,
        model: []const u8,
        notices: usize,
    }{
        .{ .window = null, .model = "unknown-model", .notices = 1 },
        .{ .window = 100, .model = "unknown-model", .notices = 0 },
        .{ .window = null, .model = "claude-opus-4", .notices = 0 },
    };
    for (cases, 0..) |case, index| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const relative = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/{d}", .{
            tmp.sub_path,
            index,
        });
        defer a.free(relative);
        const root = try std.fmt.allocPrint(a, "{s}/loops", .{relative});
        defer a.free(root);
        var store = try store_mod.Store.init(a, std.testing.io, root);
        defer store.deinit(std.testing.allocator);
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        var output: std.Io.Writer.Allocating = .init(a);
        defer output.deinit();
        var fake = FakeRunner{ .store = &store, .script = &.{.worker_complete} };
        defer fake.deinit(a);
        const services: Services = .{
            .allocator = a,
            .io = std.testing.io,
            .store = &store,
            .parent_environment = &env,
            .runner = fake.runner(),
            .stdout = &output.writer,
            .stderr = &output.writer,
        };
        const exit_code = try run(services, .{
            .backend = .codex,
            .backend_bin = "/bin/sh",
            .model = case.model,
            .verify_enabled = false,
            .context_mode = .@"continue",
            .compact_threshold_pct = 50,
            .context_window = case.window,
            .prompt = "Finish the work.",
        });
        try std.testing.expectEqual(ExitCode.ok, exit_code);
        try std.testing.expectEqual(
            case.notices,
            std.mem.count(u8, output.written(), "300000-token fallback"),
        );
    }
}

fn expectReminderCalls(
    calls: []const FakeCall,
    kind: backend.BackendKind,
    case: ReminderCase,
) !void {
    for (calls, 0..) |call, index| {
        try std.testing.expectEqual(kind, call.backend);
        try std.testing.expect(!call.is_verifier);
        try std.testing.expect(std.mem.indexOf(u8, call.prompt, "Keep working.") != null);
        const has_startup = std.mem.indexOf(
            u8,
            call.prompt,
            "Follow all project etiquette below",
        ) != null;
        const has_reminder = std.mem.indexOf(u8, call.prompt, etiquette.reminder_sentence) != null;
        try std.testing.expectEqual(index == 0, has_startup);
        var expected_reminder = false;
        for (case.reminders) |boundary| {
            if (boundary == index) expected_reminder = true;
        }
        try std.testing.expectEqual(expected_reminder, has_reminder);
    }
}

fn expectReminderFinalState(store: *store_mod.Store, id: []const u8, case: ReminderCase) !void {
    var final_state = try store.loadState(std.testing.allocator, id);
    defer final_state.deinit();
    try std.testing.expect(final_state.value.etiquette_active);
    try std.testing.expect(final_state.value.etiquette_initialized);
    try std.testing.expectEqual(case.interval, final_state.value.etiquette_interval);
    try std.testing.expectEqual(
        @as(u32, @intCast(case.calls)),
        final_state.value.etiquette_submissions,
    );
}
