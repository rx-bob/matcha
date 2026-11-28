const std = @import("std");
const subject = @import("../../src/loop/loop_store.zig");
const LoopState = subject.LoopState;
const LoopStatus = subject.LoopStatus;
const Store = subject.Store;
const TurnOutcome = subject.TurnOutcome;
const TurnRecord = subject.TurnRecord;
const TurnRole = subject.TurnRole;
const etiquette = subject.etiquette;
const options = subject.options;
const validLoopId = subject.validLoopId;

test "listLoopIds frees allocations when ID collection fails" {
    const fail_indices = [_]usize{ 1, 2 };
    for (fail_indices) |fail_index| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try std.fmt.allocPrint(
            std.testing.allocator,
            ".zig-cache/tmp/{s}",
            .{tmp.sub_path},
        );
        defer std.testing.allocator.free(root);
        try tmp.dir.createDir(std.testing.io, "aaa", .default_dir);
        try tmp.dir.createDir(std.testing.io, "bbb", .default_dir);

        var failing = std.testing.FailingAllocator.init(
            std.testing.allocator,
            .{ .fail_index = fail_index },
        );
        var store: Store = .{
            .io = std.testing.io,
            .root = root,
        };
        try std.testing.expectError(error.OutOfMemory, store.listLoopIds(failing.allocator()));
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "store creates and round-trips every state field with atomic overwrite" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(
        std.testing.allocator,
        ".zig-cache/tmp/{s}",
        .{tmp.sub_path},
    );
    defer std.testing.allocator.free(root);
    var store = try Store.init(std.testing.allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    const state: LoopState = .{
        .id = "6722c1a0-9f3b",
        .backend = .codex,
        .verifier_backend = .agy,
        .verifier_override_present = true,
        .separate_verifier_settings = true,
        .verifier_options = .{
            .model_explicit = true,
            .backend_bin = "/verifier tool",
            .backend_bin_explicit = true,
            .args = &.{"--verify-only"},
            .args_explicit = true,
        },
        .backend_bin = "/tools/my backend",
        .model = "model \"quoted\"",
        .output_mode = .quiet,
        .sandbox = .@"workspace-write",
        .policy_validation_enabled = true,
        .cwd = "/work/tree",
        .objective = "line one\nline \"two\" \\ end",
        .worker_session_id = "sess-1",
        .turns_completed = 3,
        .etiquette_active = true,
        .etiquette_initialized = true,
        .etiquette_interval = 2,
        .etiquette_submissions = 3,
        .tokens_used = 456,
        .max_turns = 12,
        .token_budget = 900,
        .timeout_seconds = 300,
        .started_at_ms = 100,
        .updated_at_ms = 200,
        .blocked_strikes = 2,
        .last_blocker_summary = "block\nsummary",
        .last_verifier_feedback = "missing \"edge\"",
        .completion_summary = "done",
        .extra_args = &.{ "--flag", "value with spaces" },
    };
    try store.createLoop(std.testing.allocator, state);
    var loaded = try store.loadState(std.testing.allocator, state.id);
    defer loaded.deinit();
    try std.testing.expectEqual(state.schema_version, loaded.value.schema_version);
    try std.testing.expectEqual(state.status, loaded.value.status);
    try std.testing.expectEqual(state.backend, loaded.value.backend);
    try std.testing.expectEqualStrings(state.backend_bin.?, loaded.value.backend_bin.?);
    try std.testing.expectEqual(state.verifier_backend, loaded.value.verifier_backend);
    try std.testing.expectEqual(
        state.verifier_override_present,
        loaded.value.verifier_override_present,
    );
    try std.testing.expect(loaded.value.separate_verifier_settings);
    try std.testing.expect(loaded.value.verifier_options.model_explicit);
    try std.testing.expect(loaded.value.verifier_options.model == null);
    try std.testing.expectEqualStrings(
        "/verifier tool",
        loaded.value.verifier_options.backend_bin.?,
    );
    try std.testing.expect(loaded.value.verifier_options.backend_bin_explicit);
    try std.testing.expectEqualStrings("--verify-only", loaded.value.verifier_options.args[0]);
    try std.testing.expect(loaded.value.verifier_options.args_explicit);
    try std.testing.expectEqual(state.output_mode, loaded.value.output_mode);
    try std.testing.expectEqual(state.verify_enabled, loaded.value.verify_enabled);
    try std.testing.expectEqualStrings(state.model.?, loaded.value.model.?);
    try std.testing.expectEqual(state.yolo, loaded.value.yolo);
    try std.testing.expectEqual(state.sandbox, loaded.value.sandbox);
    try std.testing.expectEqual(
        state.policy_validation_enabled,
        loaded.value.policy_validation_enabled,
    );
    try std.testing.expectEqualStrings(state.cwd, loaded.value.cwd);
    try std.testing.expectEqualStrings(state.objective, loaded.value.objective);
    try std.testing.expectEqualStrings(state.worker_session_id.?, loaded.value.worker_session_id.?);
    try std.testing.expectEqual(state.turns_completed, loaded.value.turns_completed);
    try std.testing.expectEqual(state.etiquette_active, loaded.value.etiquette_active);
    try std.testing.expectEqual(state.etiquette_initialized, loaded.value.etiquette_initialized);
    try std.testing.expectEqual(state.etiquette_interval, loaded.value.etiquette_interval);
    try std.testing.expectEqual(state.etiquette_submissions, loaded.value.etiquette_submissions);
    try std.testing.expectEqual(state.tokens_used, loaded.value.tokens_used);
    try std.testing.expectEqual(state.max_turns, loaded.value.max_turns);
    try std.testing.expectEqual(state.token_budget, loaded.value.token_budget);
    try std.testing.expectEqual(state.timeout_seconds, loaded.value.timeout_seconds);
    try std.testing.expectEqual(state.started_at_ms, loaded.value.started_at_ms);
    try std.testing.expectEqual(state.updated_at_ms, loaded.value.updated_at_ms);
    try std.testing.expectEqual(state.blocked_strikes, loaded.value.blocked_strikes);
    try std.testing.expectEqualStrings(
        state.last_blocker_summary.?,
        loaded.value.last_blocker_summary.?,
    );
    try std.testing.expectEqualStrings(
        state.last_verifier_feedback.?,
        loaded.value.last_verifier_feedback.?,
    );
    try std.testing.expectEqualStrings(
        state.completion_summary.?,
        loaded.value.completion_summary.?,
    );
    try std.testing.expectEqual(@as(usize, state.extra_args.len), loaded.value.extra_args.len);
    for (state.extra_args, loaded.value.extra_args) |expected, actual|
        try std.testing.expectEqualStrings(
            expected,
            actual,
        );

    var updated = state;
    updated.status = .verifying;
    updated.updated_at_ms = 300;
    try store.saveState(std.testing.allocator, updated);
    var reloaded = try store.loadState(std.testing.allocator, state.id);
    defer reloaded.deinit();
    try std.testing.expectEqual(LoopStatus.verifying, reloaded.value.status);
    try std.testing.expectEqual(@as(u64, 300), reloaded.value.updated_at_ms);

    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.openFile(std.testing.io, "6722c1a0-9f3b/state.json.tmp", .{}),
    );
}

test "store reads legacy version one snapshots with historical shared execution fields" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(
        std.testing.allocator,
        ".zig-cache/tmp/{s}",
        .{tmp.sub_path},
    );
    defer std.testing.allocator.free(root);
    var store = try Store.init(std.testing.allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    try tmp.dir.createDir(std.testing.io, "legacy-0001", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "legacy-0001/state.json",
        .data = "{\"id\":\"legacy-0001\",\"status\":\"paused\",\"backend\":\"codex\",\"verifier_" ++
            "backend\":\"agy\",\"model\":\"shared-model\",\"cwd\":\"/old/tree\",\"objective\":\"" ++
            "saved objective\",\"started_at_ms\":1,\"updated_at_ms\":2,\"extra_args\":[\"shared" ++
            "-arg\"]}",
    });
    var legacy = try store.loadState(std.testing.allocator, "legacy-0001");
    defer legacy.deinit();
    try std.testing.expectEqual(@as(u32, 1), legacy.value.schema_version);
    try std.testing.expect(legacy.value.sandbox == null);
    try std.testing.expect(!legacy.value.policy_validation_enabled);
    try std.testing.expectEqual(options.BackendKind.agy, legacy.value.verifier_backend.?);
    try std.testing.expectEqualStrings("shared-model", legacy.value.model.?);
    try std.testing.expectEqualStrings("shared-arg", legacy.value.extra_args[0]);
    try std.testing.expect(legacy.value.verify_enabled);
    try std.testing.expect(!legacy.value.separate_verifier_settings);
    try std.testing.expectEqual(@as(u32, 0), legacy.value.turns_completed);
    try std.testing.expect(!legacy.value.etiquette_active);
    try std.testing.expect(!legacy.value.etiquette_initialized);
    try std.testing.expectEqual(etiquette.default_reminder_every, legacy.value.etiquette_interval);
    try std.testing.expectEqual(@as(u32, 0), legacy.value.etiquette_submissions);
    try std.testing.expectEqual(options.ContextMode.@"continue", legacy.value.context_mode);
    try std.testing.expect(legacy.value.compact_threshold_pct == null);
    try std.testing.expect(legacy.value.context_window == null);
    try std.testing.expect(legacy.value.turn_timeout_seconds == null);
    try std.testing.expectEqual(@as(u8, 0), legacy.value.consecutive_turn_timeouts);
    try std.testing.expectEqual(@as(u8, 0), legacy.value.consecutive_verifier_timeouts);
    try std.testing.expectEqual(@as(u64, 0), legacy.value.last_turn_input_tokens);
    try std.testing.expect(legacy.value.pending_handoff == null);
    try std.testing.expect(!legacy.value.last_turn_timed_out);
    try tmp.dir.createDir(std.testing.io, "legacy-0002", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "legacy-0002/state.json",
        .data = "{\"schema_version\":2,\"id\":\"legacy-0002\",\"status\":\"active\"," ++
            "\"backend\":\"droid\",\"cwd\":\"/new/tree\",\"objective\":\"v2 objective\"," ++
            "\"started_at_ms\":3,\"updated_at_ms\":4}",
    });
    var legacy_two = try store.loadState(std.testing.allocator, "legacy-0002");
    defer legacy_two.deinit();
    try std.testing.expectEqual(@as(u32, 2), legacy_two.value.schema_version);
    try std.testing.expectEqual(options.ContextMode.@"continue", legacy_two.value.context_mode);
    try std.testing.expect(legacy_two.value.compact_threshold_pct == null);
    try std.testing.expect(legacy_two.value.context_window == null);
    try std.testing.expect(legacy_two.value.turn_timeout_seconds == null);
    try std.testing.expectEqual(@as(u8, 0), legacy_two.value.consecutive_turn_timeouts);
    try std.testing.expectEqual(@as(u8, 0), legacy_two.value.consecutive_verifier_timeouts);
    try std.testing.expectEqual(@as(u64, 0), legacy_two.value.last_turn_input_tokens);
    try std.testing.expect(legacy_two.value.pending_handoff == null);
    try std.testing.expect(!legacy_two.value.last_turn_timed_out);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "legacy-0001/state.json",
        .data = "{\"schema_version\":99,\"id\":\"legacy-0001\",\"backend\":\"codex\",\"cwd\":\"" ++
            "/\",\"objective\":\"x\",\"started_at_ms\":1,\"updated_at_ms\":2}",
    });
    try std.testing.expectError(
        error.UnsupportedStateVersion,
        store.loadState(std.testing.allocator, "legacy-0001"),
    );
}

test "turn log appends worker and verifier records and latest id sorts lexically" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(
        std.testing.allocator,
        ".zig-cache/tmp/{s}",
        .{tmp.sub_path},
    );
    defer std.testing.allocator.free(root);
    var store = try Store.init(std.testing.allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    const first_dir = try std.fmt.allocPrint(std.testing.allocator, "{s}/6722c1a0-0001", .{root});
    defer std.testing.allocator.free(first_dir);
    const second_dir = try std.fmt.allocPrint(std.testing.allocator, "{s}/6722c1a0-0002", .{root});
    defer std.testing.allocator.free(second_dir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, first_dir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, second_dir);
    try store.appendTurnLog(
        std.testing.allocator,
        "6722c1a0-0001",
        .{
            .turn = 1,
            .role = .worker,
            .backend = .codex,
            .session_id = "s1",
            .tokens_delta = 40,
            .duration_ms = 80,
            .outcome = .continued,
            .summary = "worker",
        },
    );
    try store.appendTurnLog(
        std.testing.allocator,
        "6722c1a0-0001",
        .{
            .turn = 1,
            .role = .verifier,
            .backend = .agy,
            .session_id = "v1",
            .outcome = .verifier_pass,
            .summary = "passed",
        },
    );
    const contents = try tmp.dir.readFileAlloc(
        std.testing.io,
        "6722c1a0-0001/turns.jsonl",
        std.testing.allocator,
        .unlimited,
    );
    defer std.testing.allocator.free(contents);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, contents, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, contents, "\"role\":\"verifier\"") != null);
    const tail = try store.readRecentTurnLog(std.testing.allocator, "6722c1a0-0001", 1);
    defer std.testing.allocator.free(tail);
    try std.testing.expect(std.mem.indexOf(u8, tail, "passed") != null);
    try std.testing.expect(std.mem.indexOf(u8, tail, "worker") == null);
    const ids = try store.listLoopIds(
        std.testing.allocator,
    );
    defer {
        for (ids) |id| std.testing.allocator.free(id);
        std.testing.allocator.free(ids);
    }
    try std.testing.expectEqual(@as(usize, 2), ids.len);
    try std.testing.expectEqualStrings("6722c1a0-0001", ids[0]);
    const latest = (try store.resolveLatestLoopId(
        std.testing.allocator,
    )).?;
    defer std.testing.allocator.free(latest);
    try std.testing.expectEqualStrings("6722c1a0-0002", latest);
}

test "loop IDs use sortable timestamp and random suffix" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(
        std.testing.allocator,
        ".zig-cache/tmp/{s}",
        .{tmp.sub_path},
    );
    defer std.testing.allocator.free(root);
    var store = try Store.init(std.testing.allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    const first = try store.generateLoopId(
        std.testing.allocator,
    );
    defer std.testing.allocator.free(first);
    const second = try store.generateLoopId(
        std.testing.allocator,
    );
    defer std.testing.allocator.free(second);
    try std.testing.expect(std.mem.indexOfScalar(u8, first, '-') != null);
    try std.testing.expect(validLoopId(first));
    try std.testing.expect(validLoopId(second));
}

test "failed candidate saves leave durable snapshot readable and release allocations" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    const initial: LoopState = .{
        .schema_version = 2,
        .id = "durable-0001",
        .backend = .codex,
        .verifier_override_present = true,
        .model = "saved-model",
        .cwd = "/saved/work",
        .objective = "original objective",
        .worker_session_id = "saved-session",
        .turns_completed = 5,
        .tokens_used = 500,
        .started_at_ms = 1,
        .updated_at_ms = 2,
        .extra_args = &.{ "--saved", "arg" },
    };
    try store.createLoop(std.testing.allocator, initial);
    var candidate = initial;
    candidate.objective = "candidate objective";
    var succeeded = false;
    for (0..64) |fail_index| {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        const failing_store: Store = .{ .io = std.testing.io, .root = root };
        if (failing_store.saveState(failing.allocator(), candidate)) |_| {
            succeeded = true;
            try store.saveState(std.testing.allocator, initial);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        var durable = try store.loadState(std.testing.allocator, initial.id);
        defer durable.deinit();
        try std.testing.expectEqualStrings(initial.objective, durable.value.objective);
        try std.testing.expectEqualStrings(
            initial.worker_session_id.?,
            durable.value.worker_session_id.?,
        );
        try std.testing.expectEqual(initial.turns_completed, durable.value.turns_completed);
        if (succeeded and !failing.has_induced_failure) break;
    }
    try std.testing.expect(succeeded);
    try tmp.dir.createDir(std.testing.io, "durable-0001/state.json.tmp", .default_dir);
    if (store.saveState(
        std.testing.allocator,
        candidate,
    )) |_| return error.ExpectedCandidateSaveFailure else |_| {}
    var durable = try store.loadState(std.testing.allocator, initial.id);
    defer durable.deinit();
    try std.testing.expectEqualStrings(initial.objective, durable.value.objective);
    try std.testing.expectEqualStrings(initial.model.?, durable.value.model.?);
    try std.testing.expect(durable.value.verifier_override_present);
    try std.testing.expectEqual(initial.tokens_used, durable.value.tokens_used);
    try std.testing.expectEqualStrings(initial.extra_args[1], durable.value.extra_args[1]);
}

test "load snapshot releases all partial parsed allocations" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try Store.init(allocator, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    try store.createLoop(std.testing.allocator, .{
        .id = "owned-0001",
        .backend = .droid,
        .model = "owned-model",
        .cwd = "/work",
        .objective = "multiline\nobjective",
        .started_at_ms = 1,
        .updated_at_ms = 2,
        .extra_args = &.{ "one", "two" },
    });
    var succeeded = false;
    for (0..128) |fail_index| {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        const failing_store: Store = .{ .io = std.testing.io, .root = root };
        if (failing_store.loadState(failing.allocator(), "owned-0001")) |parsed| {
            var owned = parsed;
            try std.testing.expectEqualStrings("owned-model", owned.value.model.?);
            owned.deinit();
            succeeded = true;
        } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (succeeded and !failing.has_induced_failure) break;
    }
    try std.testing.expect(succeeded);
}

test "store round-trips context settings timeout counters and pending handoff" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try Store.init(allocator, std.testing.io, root);
    defer store.deinit(allocator);
    const state: LoopState = .{
        .schema_version = 2,
        .id = "ctx-0001",
        .backend = .codex,
        .cwd = "/work",
        .objective = "context objective",
        .started_at_ms = 1,
        .updated_at_ms = 2,
        .context_mode = .fresh,
        .compact_threshold_pct = 85,
        .context_window = 200_000,
        .turn_timeout_seconds = 900,
        .consecutive_turn_timeouts = 1,
        .consecutive_verifier_timeouts = 2,
        .last_turn_input_tokens = 123_456,
        .pending_handoff = "handoff \"quoted\"\nbody",
        .last_turn_timed_out = true,
    };
    try store.createLoop(allocator, state);
    var loaded = try store.loadState(allocator, state.id);
    defer loaded.deinit();
    try std.testing.expectEqual(options.ContextMode.fresh, loaded.value.context_mode);
    try std.testing.expectEqual(@as(?u8, 85), loaded.value.compact_threshold_pct);
    try std.testing.expectEqual(@as(?u64, 200_000), loaded.value.context_window);
    try std.testing.expectEqual(@as(?u64, 900), loaded.value.turn_timeout_seconds);
    try std.testing.expectEqual(@as(u8, 1), loaded.value.consecutive_turn_timeouts);
    try std.testing.expectEqual(@as(u8, 2), loaded.value.consecutive_verifier_timeouts);
    try std.testing.expectEqual(@as(u64, 123_456), loaded.value.last_turn_input_tokens);
    try std.testing.expectEqualStrings(state.pending_handoff.?, loaded.value.pending_handoff.?);
    try std.testing.expect(loaded.value.last_turn_timed_out);

    var cleared = state;
    cleared.context_mode = .@"continue";
    cleared.compact_threshold_pct = null;
    cleared.context_window = null;
    cleared.turn_timeout_seconds = null;
    cleared.consecutive_turn_timeouts = 0;
    cleared.consecutive_verifier_timeouts = 0;
    cleared.last_turn_input_tokens = 0;
    cleared.pending_handoff = null;
    cleared.last_turn_timed_out = false;
    try store.saveState(allocator, cleared);
    var reloaded = try store.loadState(allocator, state.id);
    defer reloaded.deinit();
    try std.testing.expectEqual(options.ContextMode.@"continue", reloaded.value.context_mode);
    try std.testing.expect(reloaded.value.compact_threshold_pct == null);
    try std.testing.expect(reloaded.value.context_window == null);
    try std.testing.expect(reloaded.value.turn_timeout_seconds == null);
    try std.testing.expectEqual(@as(u8, 0), reloaded.value.consecutive_turn_timeouts);
    try std.testing.expectEqual(@as(u8, 0), reloaded.value.consecutive_verifier_timeouts);
    try std.testing.expectEqual(@as(u64, 0), reloaded.value.last_turn_input_tokens);
    try std.testing.expect(reloaded.value.pending_handoff == null);
    try std.testing.expect(!reloaded.value.last_turn_timed_out);
}

test "turn log records timed out outcomes and handoff roles" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(root);
    var store = try Store.init(allocator, std.testing.io, root);
    defer store.deinit(allocator);
    try store.createLoop(allocator, .{
        .id = "turns-0001",
        .backend = .codex,
        .cwd = "/work",
        .objective = "turn log objective",
        .started_at_ms = 1,
        .updated_at_ms = 2,
    });
    try store.appendTurnLog(allocator, "turns-0001", .{
        .turn = 1,
        .role = .worker,
        .backend = .codex,
        .session_id = "s1",
        .tokens_delta = 10,
        .duration_ms = 20,
        .outcome = .timed_out,
        .summary = "worker timed out",
    });
    try store.appendTurnLog(allocator, "turns-0001", .{
        .turn = 1,
        .role = .handoff,
        .backend = .codex,
        .session_id = "s1",
        .tokens_delta = 7,
        .duration_ms = 9,
        .outcome = .continued,
        .summary = "handoff summary",
    });
    const contents = try tmp.dir.readFileAlloc(
        std.testing.io,
        "turns-0001/turns.jsonl",
        allocator,
        .unlimited,
    );
    defer allocator.free(contents);
    try std.testing.expect(std.mem.indexOf(u8, contents, "\"outcome\":\"timed_out\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, contents, "\"role\":\"handoff\"") != null);
    var lines = std.mem.tokenizeScalar(u8, contents, '\n');
    const first_line = lines.next().?;
    var parsed = try std.json.parseFromSlice(
        TurnRecord,
        allocator,
        first_line,
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    try std.testing.expectEqual(TurnRole.worker, parsed.value.role);
    try std.testing.expectEqual(TurnOutcome.timed_out, parsed.value.outcome);
    const second_line = lines.next().?;
    var handoff = try std.json.parseFromSlice(
        TurnRecord,
        allocator,
        second_line,
        .{ .ignore_unknown_fields = true },
    );
    defer handoff.deinit();
    try std.testing.expectEqual(TurnRole.handoff, handoff.value.role);
    try std.testing.expectEqual(TurnOutcome.continued, handoff.value.outcome);
    try std.testing.expect(lines.next() == null);
}
