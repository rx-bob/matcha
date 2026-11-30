const std = @import("std");
const subject = @import("../../src/loop/loop_backend.zig");
const Argv = subject.Argv;
const BackendKind = subject.BackendKind;
const BackendOptions = subject.BackendOptions;
const PreflightRequest = subject.PreflightRequest;
const RealBackendRunner = subject.RealBackendRunner;
const TurnRequest = subject.TurnRequest;
const TurnExecutionResult = subject.TurnExecutionResult;
const buildArgv = subject.buildArgv;
const buildChildEnvironmentWithBinaryDir = subject.buildChildEnvironmentWithBinaryDir;
const buildChildEnvironmentWithSettings = subject.buildChildEnvironmentWithSettings;
const executeTurn = subject.executeTurn;
const formatNativeResumeCommand = subject.formatNativeResumeCommand;
const loop_log = subject.loop_log;
const options = subject.options;
const stderr_tail_capacity = subject.stderr_tail_capacity;
const stream = subject.stream;
const validatePolicy = subject.validatePolicy;
const watchdog_grace_ns = subject.watchdog_grace_ns;

test "Codex argv orders sandbox flags before resume and forwards options" {
    const allocator = std.testing.allocator;
    const extra = [_][]const u8{ "--experimental", "value" };
    var first = try buildArgv(
        allocator,
        .{ .backend = .codex, .model = "o3", .extra_args = &extra },
        "/loops/id",
        null,
        "prompt.md",
    );
    defer first.deinit();
    try expectArgv(
        &first,
        &.{
            "codex",
            "exec",
            "-s",
            "workspace-write",
            "--add-dir",
            "/loops/id",
            "--model",
            "o3",
            "--experimental",
            "value",
            "--json",
            "-",
        },
    );

    var resumed = try buildArgv(
        allocator,
        .{ .backend = .codex, .yolo = true, .extra_args = &extra },
        "/loops/id",
        "sid",
        "prompt.md",
    );
    defer resumed.deinit();
    try expectArgv(
        &resumed,
        &.{
            "codex",
            "exec",
            "--dangerously-bypass-approvals-and-sandbox",
            "--experimental",
            "value",
            "resume",
            "--json",
            "sid",
            "-",
        },
    );

    const sandbox_override = [_][]const u8{
        "-s",
        "danger-full-access",
        "--model_reasoning_effort",
        "high",
    };
    var overridden = try buildArgv(
        allocator,
        .{ .backend = .codex, .extra_args = &sandbox_override },
        "/loops/id",
        null,
        "prompt.md",
    );
    defer overridden.deinit();
    try expectArgv(
        &overridden,
        &.{
            "codex",
            "exec",
            "--add-dir",
            "/loops/id",
            "-s",
            "danger-full-access",
            "--model_reasoning_effort",
            "high",
            "--json",
            "-",
        },
    );
}

test "Droid and Agy argv cover initial, resumed, and yolo modes" {
    const allocator = std.testing.allocator;
    const extra = [_][]const u8{"--extra"};
    var droid = try buildArgv(
        allocator,
        .{ .backend = .droid, .model = "sonnet", .extra_args = &extra },
        "/loops/id",
        "sid",
        "/loops/id/current_prompt.md",
    );
    defer droid.deinit();
    try expectArgv(
        &droid,
        &.{
            "droid",
            "exec",
            "--auto",
            "high",
            "-s",
            "sid",
            "-m",
            "sonnet",
            "--extra",
            "-o",
            "stream-json",
            "-f",
            "/loops/id/current_prompt.md",
        },
    );

    var droid_fresh = try buildArgv(
        allocator,
        .{ .backend = .droid },
        "/loops/id",
        null,
        "/loops/id/current_prompt.md",
    );
    defer droid_fresh.deinit();
    try expectArgv(
        &droid_fresh,
        &.{
            "droid",
            "exec",
            "--auto",
            "high",
            "-o",
            "stream-json",
            "-f",
            "/loops/id/current_prompt.md",
        },
    );

    var droid_yolo = try buildArgv(
        allocator,
        .{ .backend = .droid, .yolo = true },
        "/loops/id",
        null,
        "/loops/id/current_prompt.md",
    );
    defer droid_yolo.deinit();
    try expectArgv(
        &droid_yolo,
        &.{
            "droid",
            "exec",
            "--skip-permissions-unsafe",
            "-o",
            "stream-json",
            "-f",
            "/loops/id/current_prompt.md",
        },
    );

    var agy = try buildArgv(
        allocator,
        .{ .backend = .agy, .model = "gemini", .extra_args = &extra },
        "/loops/id",
        "sid",
        "prompt.md",
    );
    defer agy.deinit();
    try expectArgv(
        &agy,
        &.{
            "agy",
            "--mode",
            "auto",
            "--add-dir",
            "/loops/id",
            "--conversation",
            "sid",
            "--model",
            "gemini",
            "--extra",
            "--output-format",
            "stream-json",
        },
    );

    var agy_fresh = try buildArgv(allocator, .{ .backend = .agy }, "/loops/id", null, "prompt.md");
    defer agy_fresh.deinit();
    try expectArgv(
        &agy_fresh,
        &.{ "agy", "--mode", "auto", "--add-dir", "/loops/id", "--output-format", "stream-json" },
    );

    var agy_yolo = try buildArgv(
        allocator,
        .{ .backend = .agy, .yolo = true },
        "/loops/id",
        null,
        "prompt.md",
    );
    defer agy_yolo.deinit();
    try expectArgv(
        &agy_yolo,
        &.{
            "agy",
            "--dangerously-skip-permissions",
            "--add-dir",
            "/loops/id",
            "--output-format",
            "stream-json",
        },
    );
}

test "environment builder clones parent and prepends binary directory" {
    const allocator = std.testing.allocator;
    var parent = std.process.Environ.Map.init(allocator);
    defer parent.deinit();
    try parent.put("PATH", "/usr/bin:/bin");
    try parent.put("KEEP_ME", "present");

    var child = try buildChildEnvironmentWithBinaryDir(
        allocator,
        &parent,
        "loop-123",
        "/opt/matcha/bin",
    );
    defer child.deinit();
    const separator: u8 = if (@import("builtin").os.tag == .windows) ';' else ':';
    const expected_path = try std.mem.concat(
        allocator,
        u8,
        &.{ "/opt/matcha/bin", &.{separator}, "/usr/bin:/bin" },
    );
    defer allocator.free(expected_path);
    try std.testing.expectEqualStrings("loop-123", child.map.get("MATCHA_LOOP_ID").?);
    try std.testing.expectEqualStrings(expected_path, child.map.get("PATH").?);
    try std.testing.expectEqualStrings("present", child.map.get("KEEP_ME").?);
    try std.testing.expect(parent.get("MATCHA_LOOP_ID") == null);
    try std.testing.expectEqualStrings("/usr/bin:/bin", parent.get("PATH").?);
}

test "configured child environment preserves override and prefix order" {
    const a = std.testing.allocator;
    var parent = std.process.Environ.Map.init(a);
    defer parent.deinit();
    try parent.put("PATH", "/ambient");
    try parent.put("UNRELATED", "ambient-value");
    var child = try buildChildEnvironmentWithSettings(
        a,
        &parent,
        "current-id",
        "/matcha",
        &.{ .{ .key = "PATH", .value = "/literal" }, .{ .key = "JAVA_HOME", .value = "/jdk" } },
        &.{ "/first", "/second" },
    );
    defer child.deinit();
    try std.testing.expectEqualStrings("/matcha:/first:/second:/literal", child.map.get("PATH").?);
    try std.testing.expectEqualStrings("/jdk", child.map.get("JAVA_HOME").?);
    try std.testing.expectEqualStrings("ambient-value", child.map.get("UNRELATED").?);
    try std.testing.expectEqualStrings("/ambient", parent.get("PATH").?);
    try std.testing.expectError(
        error.InvalidEnvironmentKey,
        buildChildEnvironmentWithSettings(
            a,
            &parent,
            "current-id",
            "/matcha",
            &.{.{ .key = "MATCHA_LOOP_ID", .value = "wrong" }},
            &.{},
        ),
    );
    var empty = try buildChildEnvironmentWithSettings(
        a,
        &parent,
        "current-id",
        "/matcha",
        &.{.{ .key = "PATH", .value = "" }},
        &.{},
    );
    defer empty.deinit();
    try std.testing.expectEqualStrings("/matcha", empty.map.get("PATH").?);
}

test "reasoning efforts reach each backend and resumed codex turns" {
    const a = std.testing.allocator;
    for ([_]BackendKind{ .codex, .droid, .agy }) |kind| {
        var argv = try buildArgv(
            a,
            .{ .backend = kind, .reasoning_effort = "high" },
            "/loops/id",
            null,
            "prompt.md",
        );
        defer argv.deinit();
        const flag: []const u8 = switch (kind) {
            .codex => "model_reasoning_effort=\"high\"",
            .droid => "--reasoning-effort",
            .agy => "--effort",
        };
        var found = false;
        for (argv.items) |item| if (std.mem.eql(u8, item, flag)) {
            found = true;
            break;
        };
        try std.testing.expect(found);
    }
    var resumed = try buildArgv(
        a,
        .{ .backend = .codex, .reasoning_effort = "xhigh" },
        "/loops/id",
        "saved-session",
        "prompt.md",
    );
    defer resumed.deinit();
    var resume_effort_found = false;
    for (resumed.items) |item| if (std.mem.eql(u8, item, "model_reasoning_effort=\"xhigh\"")) {
        resume_effort_found = true;
        break;
    };
    try std.testing.expect(resume_effort_found);
    try std.testing.expectError(
        error.UnsupportedReasoningEffort,
        buildArgv(
            a,
            .{ .backend = .codex, .reasoning_effort = "none" },
            "/loops/id",
            null,
            "prompt.md",
        ),
    );
    try std.testing.expectError(
        error.ConflictingNativeReasoning,
        buildArgv(
            a,
            .{
                .backend = .codex,
                .reasoning_effort = "high",
                .extra_args = &.{ "-c", "model_reasoning_effort=\"low\"" },
            },
            "/loops/id",
            null,
            "prompt.md",
        ),
    );
}

test "native resume command uses backend attach syntax" {
    const allocator = std.testing.allocator;
    const expected = [_][]const u8{
        "codex resume s-1",
        "droid -r s-1",
        "agy --conversation s-1",
    };
    const backends = [_]BackendKind{ .codex, .droid, .agy };
    for (backends, 0..) |backend, i| {
        const command = try formatNativeResumeCommand(allocator, backend, null, "s-1");
        defer allocator.free(command);
        try std.testing.expectEqualStrings(expected[i], command);
    }
}

test "file prompt delivery writes the prompt file and closes stdin without copying it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const loop_dir = path_buffer[0..try tmp.dir.realPath(io, &path_buffer)];
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var result = try executeTurn(.{
        .allocator = allocator,
        .io = io,
        .backend = .droid,
        .argv = &.{ "/bin/sh", "-c", "read input && exit 9; [ -s current_prompt.md ] || exit 8; printf '%s\\n' '{\"type\":\"completion\",\"finalText\":\"reviewed\"}'" },
        .environ_map = &environment,
        .loop_id = "file-delivery",
        .loop_dir = loop_dir,
        .cwd = .{ .path = loop_dir },
        .prompt = "Read the fixture",
        .prompt_on_stdin = false,
        .timeout_ms = 5000,
    });
    defer result.deinit();
    try std.testing.expectEqual(@as(i32, 0), result.exit_code);
    try std.testing.expectEqualStrings("reviewed", result.last_assistant_text.?);
}

test "real runner streams events, captures early session, stdin, stderr, and exit status" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const loop_dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(loop_dir);
    const cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(cwd);
    const absolute_loop_dir = try std.fs.path.resolve(allocator, &.{ cwd, loop_dir });
    defer allocator.free(absolute_loop_dir);

    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    try environ.put("PATH", "/bin:/usr/bin");

    const script =
        \\payload=$(cat)
        \\[ "${#payload}" -eq 12000 ] || exit 9
        \\printf '{"type":"thread.started","thread_id":"sid-early"}\n'
        \\sleep 0.05
        \\printf '{"type":"item.completed","item":{"type":"agent_message","text":"answer"}}\n'
        \\printf '{"type":"turn.completed","usage":{"input_tokens":4,"output_tokens":2}}\n'
        \\printf 'begin-'
        \\i=0; while [ "$i" -lt 9000 ]; do printf x; i=$((i + 1)); done
        \\i=0; while [ "$i" -lt 9000 ]; do printf y >&2; i=$((i + 1)); done
        \\printf '%s\n' '-stderr-tail-marker' >&2
        \\exit 7
    ;
    const argv = [_][]const u8{ "/bin/sh", "-c", script };
    var events = RunnerEventCapture{};
    var callbacks = RunnerCallbackCapture{ .allocator = allocator };
    defer if (callbacks.session_id) |id| allocator.free(id);
    var runner_impl: RealBackendRunner = .{};
    var pair = try loop_log.open(allocator, std.testing.io, absolute_loop_dir, "loop-1");
    defer pair.deinit(std.testing.allocator, std.testing.io);
    const request = TurnRequest{
        .allocator = allocator,
        .io = std.testing.io,
        .backend = .codex,
        .argv = &argv,
        .environ_map = &environ,
        .loop_id = "loop-1",
        .loop_dir = absolute_loop_dir,
        .prompt = try allocator.alloc(u8, 12000),
        .event_context = &events,
        .event_handler = RunnerEventCapture.handle,
        .session_context = &callbacks,
        .on_session_id = RunnerCallbackCapture.session,
        .child_context = &callbacks,
        .on_child_id = RunnerCallbackCapture.child,
        .log_pair = &pair,
        .log_context = .{ .turn = 1, .role = "worker", .backend = "codex", .attempt = 1 },
    };
    @memset(@constCast(request.prompt), 'p');
    defer allocator.free(@constCast(request.prompt));

    var result = try runner_impl.runner().runTurn(request);
    defer result.deinit();
    try std.testing.expectEqual(@as(i32, 7), result.exit_code);
    try std.testing.expect(!result.was_interrupted);
    try std.testing.expectEqualStrings("sid-early", callbacks.session_id.?);
    try std.testing.expect(
        callbacks.child_started and callbacks.child_cleared and
            callbacks.session_arrived_while_running,
    );
    try std.testing.expectEqualStrings("answer", result.last_assistant_text.?);
    try std.testing.expectEqual(@as(u64, 6), result.tokens_used);
    try std.testing.expect(events.session_count == 1 and events.assistant_count == 1);
    try std.testing.expect(result.stderr_tail.len <= stderr_tail_capacity);
    try std.testing.expect(std.mem.endsWith(u8, result.stderr_tail, "-stderr-tail-marker\n"));
    const log_path = try std.fmt.allocPrint(
        allocator,
        "{s}/{s}.log",
        .{ absolute_loop_dir, pair.invocation_id },
    );
    defer allocator.free(log_path);
    const readable = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        log_path,
        allocator,
        .unlimited,
    );
    defer allocator.free(readable);
    try std.testing.expect(std.mem.indexOf(u8, readable, "assistant: answer") != null);
    try std.testing.expect(std.mem.indexOf(u8, readable, "-stderr-tail-marker") != null);
    const jsonl_path = try std.fmt.allocPrint(
        allocator,
        "{s}/{s}.jsonl",
        .{ absolute_loop_dir, pair.invocation_id },
    );
    defer allocator.free(jsonl_path);
    const jsonl = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        jsonl_path,
        allocator,
        .unlimited,
    );
    defer allocator.free(jsonl);
    var stdout_bytes: std.ArrayList(u8) = .empty;
    defer stdout_bytes.deinit(allocator);
    var stderr_bytes: std.ArrayList(u8) = .empty;
    defer stderr_bytes.deinit(allocator);
    var lines = std.mem.tokenizeScalar(u8, jsonl, '\n');
    while (lines.next()) |line| {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
        defer parsed.deinit();
        const value = parsed.value;
        if (!std.mem.eql(u8, value.object.get("kind").?.string, "raw")) continue;
        const encoded = value.object.get("payload").?.string;
        const decoded = try allocator.alloc(
            u8,
            try std.base64.standard.Decoder.calcSizeForSlice(encoded),
        );
        defer allocator.free(decoded);
        try std.base64.standard.Decoder.decode(decoded, encoded);
        const target = if (std.mem.eql(
            u8,
            value.object.get("stream").?.string,
            "stdout",
        )) &stdout_bytes else &stderr_bytes;
        try target.appendSlice(allocator, decoded);
        try std.testing.expectEqual(@as(i64, 1), value.object.get("attempt").?.integer);
    }
    try std.testing.expect(
        std.mem.startsWith(u8, stdout_bytes.items, "{\"type\":\"thread.started\""),
    );
    const stdout_padding: [9000]u8 = @splat('x');
    try std.testing.expect(std.mem.endsWith(u8, stdout_bytes.items, "begin-" ++ &stdout_padding));
    try std.testing.expectEqual(
        @as(usize, 9000 + "-stderr-tail-marker\n".len),
        stderr_bytes.items.len,
    );
    const stderr_padding: [9000]u8 = @splat('y');
    try std.testing.expect(std.mem.startsWith(u8, stderr_bytes.items, &stderr_padding));
    const prompt_path = try std.fmt.allocPrint(
        allocator,
        "{s}/current_prompt.md",
        .{absolute_loop_dir},
    );
    defer allocator.free(prompt_path);
    const saved_prompt = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        prompt_path,
        allocator,
        .limited(20000),
    );
    defer allocator.free(saved_prompt);
    try std.testing.expect(saved_prompt.len == 12000);

    const success_script = "cat >/dev/null; printf '{\"type\":\"turn.completed\"}\\n'; exit 0";
    const success_argv = [_][]const u8{ "/bin/sh", "-c", success_script };
    var success_request = request;
    success_request.argv = &success_argv;
    success_request.prompt = "short prompt";
    success_request.event_context = null;
    success_request.event_handler = null;
    success_request.session_context = null;
    success_request.on_session_id = null;
    success_request.child_context = null;
    success_request.on_child_id = null;
    var success = try runner_impl.runner().runTurn(success_request);
    defer success.deinit();
    try std.testing.expectEqual(@as(i32, 0), success.exit_code);
    try std.testing.expect(!success.was_interrupted);
}

test "audit stream failure kills child before blocked stdin and stderr joins" {
    const Fault = struct {
        phase: loop_log.Pair.FaultPhase,
        fn check(context: *anyopaque, phase: loop_log.Pair.FaultPhase) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.phase == phase) return error.InjectedStreamFailure;
        }
    };
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const loop_dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(loop_dir);
    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    try environ.put("PATH", "/bin:/usr/bin");
    const prompt = try allocator.alloc(u8, 1024 * 1024);
    defer allocator.free(prompt);
    @memset(prompt, 'p');
    for ([_]loop_log.Pair.FaultPhase{ .stdout_write, .stderr_write }) |phase| {
        var fault = Fault{ .phase = phase };
        var pair = try loop_log.openWithFault(
            allocator,
            std.testing.io,
            loop_dir,
            "stream-fault",
            .{ .context = &fault, .check = Fault.check },
        );
        defer pair.deinit(std.testing.allocator, std.testing.io);
        const script = if (phase == .stdout_write)
            "i=0; while [ $i -lt 100000 ]; do printf x; i=$((i+1)); done; cat >/dev/null"
        else
            "i=0; while [ $i -lt 100000 ]; do printf x >&2; i=$((i+1)); done; cat >/dev/null";
        const argv = [_][]const u8{ "/bin/sh", "-c", script };
        try std.testing.expectError(error.AuditLogFailure, executeTurn(.{
            .allocator = allocator,
            .io = std.testing.io,
            .backend = .codex,
            .argv = &argv,
            .environ_map = &environ,
            .loop_id = "stream-fault",
            .loop_dir = loop_dir,
            .prompt = prompt,
            .log_pair = &pair,
        }));
        try std.testing.expectEqual(error.InjectedStreamFailure, pair.failure.?.cause);
    }
}

test "real runner diagnoses a missing backend executable" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(cwd);
    const loop_dir = try std.fs.path.resolve(allocator, &.{ cwd, ".zig-cache/tmp", &tmp.sub_path });
    defer allocator.free(loop_dir);
    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    try environ.put("PATH", "/bin:/usr/bin");
    const argv = [_][]const u8{"/does/not/exist/matcha-test-backend"};
    var diagnostic = std.Io.Writer.Allocating.init(allocator);
    defer diagnostic.deinit();
    const request = TurnRequest{
        .allocator = allocator,
        .io = std.testing.io,
        .backend = .agy,
        .argv = &argv,
        .environ_map = &environ,
        .loop_id = "loop-1",
        .loop_dir = loop_dir,
        .prompt = "prompt",
        .diagnostics = &diagnostic.writer,
    };
    var runner_impl: RealBackendRunner = .{};
    try std.testing.expectError(error.BackendNotFound, runner_impl.runner().runTurn(request));
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.written(), argv[0]) != null);
}

test "custom executable changes only argv zero for every adapter and session form" {
    const a = std.testing.allocator;
    const bins = [_][]const u8{
        "custom-wrapper",
        "./relative-wrapper",
        "/tmp/path with spaces/agent",
    };
    for ([_]BackendKind{ .codex, .droid, .agy }) |backend| {
        for ([_]?[]const u8{ null, "saved-session" }) |session| {
            var standard = try buildArgv(
                a,
                .{ .backend = backend },
                "/loops/id",
                session,
                "/loops/id/prompt.md",
            );
            defer standard.deinit();
            for (bins) |bin| {
                var custom = try buildArgv(
                    a,
                    .{ .backend = backend, .backend_bin = bin },
                    "/loops/id",
                    session,
                    "/loops/id/prompt.md",
                );
                defer custom.deinit();
                try std.testing.expectEqualStrings(bin, custom.items[0]);
                try std.testing.expectEqual(standard.items.len, custom.items.len);
                for (standard.items[1..], custom.items[1..]) |expected, actual|
                    try std.testing.expectEqualStrings(
                        expected,
                        actual,
                    );
            }
        }
    }
}

test "native attach quotes executable and session as single literal shell words" {
    const a = std.testing.allocator;
    const command = try formatNativeResumeCommand(
        a,
        .codex,
        "/tmp/agent's $(literal)",
        "session; echo unsafe",
    );
    defer a.free(command);
    try std.testing.expectEqualStrings(
        "'/tmp/agent'\\''s $(literal)' resume 'session; echo unsafe'",
        command,
    );
}

test "custom wrapper launches through effective child PATH and reports permission errors" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(io, a);
    defer a.free(cwd);
    const dir = try std.fs.path.resolve(a, &.{ cwd, ".zig-cache/tmp", &tmp.sub_path });
    defer a.free(dir);
    const filename = "custom wrapper $(literal)";
    {
        const file = try tmp.dir.createFile(io, filename, .{ .permissions = .executable_file });
        defer file.close(io);
        try file.writeStreamingAll(
            io,
            "#!/bin/sh\n" ++
                "cat >/dev/null\n" ++
                "printf '%s\\n' \"$0\" \"$@\" > \"$RECORD_PATH\"\n" ++
                "printf '{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\"," ++
                "\"text\":\"custom wrapper ran\"}}\\n'\n" ++
                "printf '{\"type\":\"turn.completed\"}\\n'",
        );
    }
    const binary = try std.fs.path.join(a, &.{ dir, filename });
    defer a.free(binary);
    const record = try std.fs.path.join(a, &.{ dir, "record" });
    defer a.free(record);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const search_path = try std.fmt.allocPrint(a, "{s}:/bin:/usr/bin", .{dir});
    defer a.free(search_path);
    try env.put("PATH", search_path);
    try env.put("RECORD_PATH", record);
    var diag: std.Io.Writer.Allocating = .init(a);
    defer diag.deinit();
    for ([_][]const u8{ filename, binary }) |selection| {
        var argv = try buildArgv(
            a,
            .{ .backend = .codex, .backend_bin = selection },
            dir,
            null,
            "prompt.md",
        );
        defer argv.deinit();
        var result = try executeTurn(
            .{
                .allocator = a,
                .io = io,
                .backend = .codex,
                .argv = argv.items,
                .environ_map = &env,
                .loop_id = "fixture",
                .loop_dir = dir,
                .prompt = "literal prompt",
                .diagnostics = &diag.writer,
            },
        );
        defer result.deinit();
        try std.testing.expectEqual(@as(i32, 0), result.exit_code);
        try std.testing.expectEqualStrings("custom wrapper ran", result.last_assistant_text.?);
        const recorded = try std.Io.Dir.cwd().readFileAlloc(io, record, a, .limited(4096));
        defer a.free(recorded);
        try std.testing.expect(std.mem.startsWith(u8, recorded, binary));
        try std.testing.expect(std.mem.indexOf(u8, recorded, "\nexec\n") != null);
    }
    try tmp.dir.createDir(io, "saved-cwd", .default_dir);
    const saved_cwd = try std.fs.path.join(a, &.{ dir, "saved-cwd" });
    defer a.free(saved_cwd);
    try env.put("PATH", "..:/bin:/usr/bin");
    var relative_argv = try buildArgv(
        a,
        .{ .backend = .codex, .backend_bin = filename },
        dir,
        "saved-session",
        "prompt.md",
    );
    defer relative_argv.deinit();
    const relative_request: TurnRequest = .{
        .allocator = a,
        .io = io,
        .backend = .codex,
        .argv = relative_argv.items,
        .environ_map = &env,
        .loop_id = "fixture",
        .loop_dir = dir,
        .prompt = "resumed prompt",
        .cwd = .{ .path = saved_cwd },
        .diagnostics = &diag.writer,
    };
    var relative_result = try executeTurn(relative_request);
    defer relative_result.deinit();
    try std.testing.expectEqual(@as(i32, 0), relative_result.exit_code);
    const relative_record = try std.Io.Dir.cwd().readFileAlloc(io, record, a, .limited(4096));
    defer a.free(relative_record);
    const relative_prefix = try std.fmt.allocPrint(a, "../{s}\n", .{filename});
    defer a.free(relative_prefix);
    try std.testing.expect(std.mem.startsWith(u8, relative_record, relative_prefix));
    try std.testing.expect(
        std.mem.indexOf(u8, relative_record, "\nresume\n--json\nsaved-session\n") != null,
    );
    try env.put("PATH", "/bin:/usr/bin");
    try std.testing.expectError(error.BackendNotFound, executeTurn(relative_request));
    try tmp.dir.writeFile(io, .{ .sub_path = "not executable", .data = "#!/bin/sh\nexit 0\n" });
    const denied = try std.fs.path.join(a, &.{ dir, "not executable" });
    defer a.free(denied);
    const denied_argv = [_][]const u8{denied};
    try std.testing.expectError(
        error.AccessDenied,
        executeTurn(
            .{
                .allocator = a,
                .io = io,
                .backend = .codex,
                .argv = &denied_argv,
                .environ_map = &env,
                .loop_id = "fixture",
                .loop_dir = dir,
                .prompt = "prompt",
                .diagnostics = &diag.writer,
            },
        ),
    );
    try std.testing.expect(std.mem.indexOf(u8, diag.written(), denied) != null);
    try env.put("PATH", dir);
    const missing_argv = [_][]const u8{"sh"};
    try std.testing.expectError(
        error.BackendNotFound,
        executeTurn(
            .{
                .allocator = a,
                .io = io,
                .backend = .codex,
                .argv = &missing_argv,
                .environ_map = &env,
                .loop_id = "fixture",
                .loop_dir = dir,
                .prompt = "prompt",
                .diagnostics = &diag.writer,
            },
        ),
    );
}

test "preflight checks selected executable without running it" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(io, a);
    defer a.free(cwd);
    const root = try std.fs.path.resolve(a, &.{ cwd, ".zig-cache/tmp", &tmp.sub_path });
    defer a.free(root);
    const file = try tmp.dir.createFile(
        io,
        "verifier wrapper",
        .{ .permissions = .executable_file },
    );
    try file.writeStreamingAll(io, "#!/bin/sh\ntouch should-not-run\n");
    file.close(io);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", ".");
    var diagnostics: std.Io.Writer.Allocating = .init(a);
    defer diagnostics.deinit();
    var real: RealBackendRunner = .{};
    var request: PreflightRequest = .{
        .allocator = a,
        .io = io,
        .config = .{ .backend = .codex, .backend_bin = "verifier wrapper" },
        .environ_map = &env,
        .cwd = root,
        .diagnostics = &diagnostics.writer,
    };
    try real.runner().preflight(request);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "should-not-run", .{}));
    request.config.backend_bin = "missing verifier";
    try std.testing.expectError(error.FileNotFound, real.runner().preflight(request));
    try std.testing.expect(std.mem.indexOf(u8, diagnostics.written(), "missing verifier") != null);
    try tmp.dir.writeFile(io, .{ .sub_path = "no-execute", .data = "#!/bin/sh\n" });
    request.config.backend_bin = "./no-execute";
    try std.testing.expectError(error.AccessDenied, real.runner().preflight(request));
}

test "sandbox capability table covers initial and resumed argv without approval bypass" {
    const a = std.testing.allocator;
    const policies = [_]options.SandboxPolicy{
        .@"read-only",
        .@"workspace-write",
        .@"danger-full-access",
        .@"backend-default",
    };
    for ([_]BackendKind{ .codex, .droid, .agy }) |kind| {
        for (policies) |policy| {
            for ([_]?[]const u8{ null, "saved-session" }) |session| {
                const config: BackendOptions = .{ .backend = kind, .sandbox = policy };
                if (policy == .@"read-only") {
                    try std.testing.expectError(
                        error.ReadOnlyPreventsCallbacks,
                        buildArgv(a, config, "/loop/store", session, "prompt.md"),
                    );
                } else if (kind != .codex and policy != .@"backend-default") {
                    try std.testing.expectError(
                        error.UnsupportedSandboxPolicy,
                        buildArgv(a, config, "/loop/store", session, "prompt.md"),
                    );
                } else {
                    var argv = try buildArgv(a, config, "/loop/store", session, "prompt.md");
                    defer argv.deinit();
                    for (argv.items) |arg| {
                        try std.testing.expect(
                            !std.mem.eql(u8, arg, "--dangerously-bypass-approvals-and-sandbox"),
                        );
                        try std.testing.expect(!std.mem.eql(u8, arg, "--skip-permissions-unsafe"));
                        try std.testing.expect(
                            !std.mem.eql(u8, arg, "--dangerously-skip-permissions"),
                        );
                        try std.testing.expect(!std.mem.eql(u8, arg, "--auto"));
                        try std.testing.expect(!std.mem.eql(u8, arg, "--mode"));
                    }
                    if (policy == .@"backend-default") {
                        for (argv.items) |arg| try std.testing.expect(
                            !std.mem.eql(u8, arg, "--sandbox"),
                        );
                    } else {
                        try std.testing.expectEqualStrings("--sandbox", argv.items[2]);
                        try std.testing.expectEqualStrings(@tagName(policy), argv.items[3]);
                        if (session != null) {
                            const resume_index = for (argv.items, 0..) |arg, index| {
                                if (std.mem.eql(u8, arg, "resume")) break index;
                            } else unreachable;
                            try std.testing.expect(resume_index > 3);
                        }
                    }
                }
            }
        }
    }
}

test "structured permission choices reject known native conflicts and preserve unrelated flags" {
    const a = std.testing.allocator;
    const cases = [_]struct { kind: BackendKind, args: []const []const u8 }{
        .{ .kind = .codex, .args = &.{ "-s", "danger-full-access" } },
        .{ .kind = .codex, .args = &.{"--sandbox=workspace-write"} },
        .{ .kind = .codex, .args = &.{ "-c", "sandbox_mode=\"danger-full-access\"" } },
        .{ .kind = .codex, .args = &.{"--config=approval_policy=\"never\""} },
        .{ .kind = .codex, .args = &.{"-csandbox_workspace_write.network_access=true"} },
        .{ .kind = .codex, .args = &.{"-c=sandbox_mode=workspace-write"} },
        .{ .kind = .codex, .args = &.{ "-c", "sandbox_workspace_write={network_access=true}" } },
        .{ .kind = .codex, .args = &.{"--full-auto"} },
        .{ .kind = .codex, .args = &.{ "--add-dir", "/extra" } },
        .{ .kind = .droid, .args = &.{"--auto=high"} },
        .{ .kind = .droid, .args = &.{"--skip-permissions-unsafe"} },
        .{ .kind = .agy, .args = &.{"--sandbox"} },
        .{ .kind = .agy, .args = &.{"--mode=auto"} },
        .{ .kind = .agy, .args = &.{"--dangerously-skip-permissions"} },
    };
    for (cases) |case| {
        try std.testing.expectError(
            error.ConflictingNativePolicy,
            validatePolicy(
                .{ .backend = case.kind, .sandbox = .@"backend-default", .extra_args = case.args },
                null,
            ),
        );
        try std.testing.expectError(
            error.ConflictingNativePolicy,
            validatePolicy(.{ .backend = case.kind, .yolo = true, .extra_args = case.args }, null),
        );
        try validatePolicy(.{ .backend = case.kind, .extra_args = case.args }, null);
    }
    try std.testing.expectError(
        error.ConflictingPolicy,
        validatePolicy(.{ .backend = .codex, .yolo = true, .sandbox = .@"workspace-write" }, null),
    );
    var safe = try buildArgv(
        a,
        .{
            .backend = .codex,
            .sandbox = .@"workspace-write",
            .extra_args = &.{ "-c", "model_reasoning_effort=\"high\"" },
        },
        "/loop",
        null,
        "prompt",
    );
    defer safe.deinit();
    var diagnostic: std.Io.Writer.Allocating = .init(a);
    defer diagnostic.deinit();
    try std.testing.expectError(
        error.ReadOnlyPreventsCallbacks,
        validatePolicy(.{ .backend = .codex, .sandbox = .@"read-only" }, &diagnostic.writer),
    );
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.written(), "callbacks") != null);
    try std.testing.expectError(
        error.UnsupportedSandboxPolicy,
        validatePolicy(
            .{ .backend = .droid, .sandbox = .@"danger-full-access" },
            &diagnostic.writer,
        ),
    );
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            diagnostic.written(),
            "Supported sandbox choices: backend-default",
        ) != null,
    );
}

test "legacy yolo passthrough remains unchanged until an explicit policy override" {
    const a = std.testing.allocator;
    var legacy = try buildArgv(
        a,
        .{
            .backend = .codex,
            .yolo = true,
            .legacy_policy_passthrough = true,
            .extra_args = &.{ "-s", "workspace-write" },
        },
        "/loop",
        "saved",
        "prompt",
    );
    defer legacy.deinit();
    try expectArgv(
        &legacy,
        &.{
            "codex",
            "exec",
            "--dangerously-bypass-approvals-and-sandbox",
            "-s",
            "workspace-write",
            "resume",
            "--json",
            "saved",
            "-",
        },
    );
    try std.testing.expectError(
        error.ConflictingNativePolicy,
        buildArgv(
            a,
            .{ .backend = .codex, .yolo = true, .extra_args = &.{ "-s", "workspace-write" } },
            "/loop",
            "saved",
            "prompt",
        ),
    );
    try std.testing.expectError(
        error.ConflictingNativePolicy,
        buildArgv(
            a,
            .{
                .backend = .codex,
                .sandbox = .@"workspace-write",
                .legacy_policy_passthrough = true,
                .extra_args = &.{ "-s", "workspace-write" },
            },
            "/loop",
            "saved",
            "prompt",
        ),
    );
}

pub const RunnerEventCapture = struct {
    session_count: usize = 0,
    assistant_count: usize = 0,

    pub fn handle(context: ?*anyopaque, event: stream.NormalizedEvent) void {
        const self: *RunnerEventCapture = @ptrCast(@alignCast(context.?));
        switch (event) {
            .session_id => self.session_count += 1,
            .assistant_text => self.assistant_count += 1,
            else => {},
        }
    }
};

pub const RunnerCallbackCapture = struct {
    allocator: std.mem.Allocator,
    session_id: ?[]const u8 = null,
    child_started: bool = false,
    child_cleared: bool = false,
    session_arrived_while_running: bool = false,

    pub fn session(context: ?*anyopaque, id: []const u8) anyerror!void {
        const self: *RunnerCallbackCapture = @ptrCast(@alignCast(context.?));
        self.session_id = try self.allocator.dupe(u8, id);
        self.session_arrived_while_running = self.child_started and !self.child_cleared;
    }

    pub fn child(context: ?*anyopaque, id: ?std.process.Child.Id) void {
        const self: *RunnerCallbackCapture = @ptrCast(@alignCast(context.?));
        if (id == null) self.child_cleared = true else self.child_started = true;
    }
};

pub fn expectArgv(actual: *const Argv, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.items.len);
    for (expected, actual.items) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "watchdog terminates a child that outlives timeout_ms" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    const loop_dir = try std.fs.path.resolve(
        allocator,
        &.{ cwd, ".zig-cache/tmp", &tmp.sub_path },
    );
    defer allocator.free(loop_dir);
    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    try environ.put("PATH", "/bin:/usr/bin");
    var capture = WatchdogCapture{};
    const argv = [_][]const u8{ "/bin/sh", "-c", "exec sleep 30" };
    const started = std.Io.Clock.awake.now(io).nanoseconds;
    var result = try executeTurn(.{
        .allocator = allocator,
        .io = io,
        .backend = .codex,
        .argv = &argv,
        .environ_map = &environ,
        .loop_id = "watchdog-timeout",
        .loop_dir = loop_dir,
        .prompt = "prompt",
        .timeout_ms = 150,
        .child_context = &capture,
        .on_child_id = WatchdogCapture.child,
    });
    const elapsed_ns = std.Io.Clock.awake.now(io).nanoseconds - started;
    defer result.deinit();
    try std.testing.expect(result.timed_out);
    try std.testing.expect(!result.was_interrupted);
    try std.testing.expectEqual(@as(i32, -1), result.exit_code);
    try std.testing.expect(elapsed_ns >= 150 * std.time.ns_per_ms);
    try std.testing.expect(elapsed_ns < 800 * std.time.ns_per_ms);
    try std.testing.expect(capture.child_id != null);
    try std.testing.expect(capture.grouped);
    try expectGroupGone(capture.child_id.?);
}

test "watchdog terminates a hung child while the prompt is still draining" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    const loop_dir = try std.fs.path.resolve(
        allocator,
        &.{ cwd, ".zig-cache/tmp", &tmp.sub_path },
    );
    defer allocator.free(loop_dir);
    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    try environ.put("PATH", "/bin:/usr/bin");
    const prompt = try allocator.alloc(u8, 512 * 1024);
    defer allocator.free(prompt);
    @memset(prompt, 'p');
    var capture = WatchdogCapture{};
    const argv = [_][]const u8{ "/bin/sh", "-c", "exec sleep 30" };
    const started = std.Io.Clock.awake.now(io).nanoseconds;
    var result = try executeTurn(.{
        .allocator = allocator,
        .io = io,
        .backend = .codex,
        .argv = &argv,
        .environ_map = &environ,
        .loop_id = "watchdog-drain",
        .loop_dir = loop_dir,
        .prompt = prompt,
        .timeout_ms = 100,
        .child_context = &capture,
        .on_child_id = WatchdogCapture.child,
    });
    const elapsed_ns = std.Io.Clock.awake.now(io).nanoseconds - started;
    defer result.deinit();
    try std.testing.expect(result.timed_out);
    try std.testing.expect(!result.was_interrupted);
    try std.testing.expectEqual(@as(i32, -1), result.exit_code);
    try std.testing.expect(elapsed_ns < 800 * std.time.ns_per_ms);
    try std.testing.expect(capture.child_id != null);
    try expectGroupGone(capture.child_id.?);
}

test "watchdog kills the whole process group of a timed out child" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    const loop_dir = try std.fs.path.resolve(
        allocator,
        &.{ cwd, ".zig-cache/tmp", &tmp.sub_path },
    );
    defer allocator.free(loop_dir);
    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    try environ.put("PATH", "/bin:/usr/bin");
    var capture = WatchdogCapture{};
    const argv = [_][]const u8{ "/bin/sh", "-c", "sleep 30 & sleep 30" };
    const started = std.Io.Clock.awake.now(io).nanoseconds;
    var result = try executeTurn(.{
        .allocator = allocator,
        .io = io,
        .backend = .codex,
        .argv = &argv,
        .environ_map = &environ,
        .loop_id = "watchdog-group",
        .loop_dir = loop_dir,
        .prompt = "prompt",
        .timeout_ms = 100,
        .child_context = &capture,
        .on_child_id = WatchdogCapture.child,
    });
    const elapsed_ns = std.Io.Clock.awake.now(io).nanoseconds - started;
    defer result.deinit();
    try std.testing.expect(result.timed_out);
    try std.testing.expect(!result.was_interrupted);
    try std.testing.expectEqual(@as(i32, -1), result.exit_code);
    try std.testing.expect(elapsed_ns < 1 * std.time.ns_per_s);
    try std.testing.expect(capture.child_id != null);
    try std.testing.expect(capture.grouped);
    try expectGroupGone(capture.child_id.?);
}

test "watchdog reports a timed out child that exits zero as a failure" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    const loop_dir = try std.fs.path.resolve(
        allocator,
        &.{ cwd, ".zig-cache/tmp", &tmp.sub_path },
    );
    defer allocator.free(loop_dir);
    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    try environ.put("PATH", "/bin:/usr/bin");
    const argv = [_][]const u8{
        "/bin/sh",
        "-c",
        "trap 'exit 0' TERM; while :; do sleep 0.05; done",
    };
    var result = try executeTurn(.{
        .allocator = allocator,
        .io = io,
        .backend = .codex,
        .argv = &argv,
        .environ_map = &environ,
        .loop_id = "watchdog-exit-zero",
        .loop_dir = loop_dir,
        .prompt = "prompt",
        .timeout_ms = 150,
    });
    defer result.deinit();
    try std.testing.expect(result.timed_out);
    try std.testing.expect(!result.was_interrupted);
    try std.testing.expectEqual(@as(i32, -1), result.exit_code);
}

test "watchdog escalates to SIGKILL when the child ignores SIGTERM" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    const loop_dir = try std.fs.path.resolve(
        allocator,
        &.{ cwd, ".zig-cache/tmp", &tmp.sub_path },
    );
    defer allocator.free(loop_dir);
    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    try environ.put("PATH", "/bin:/usr/bin");
    const argv = [_][]const u8{
        "/bin/sh",
        "-c",
        "trap '' TERM; while :; do :; done",
    };
    const started = std.Io.Clock.awake.now(io).nanoseconds;
    var result = try executeTurn(.{
        .allocator = allocator,
        .io = io,
        .backend = .codex,
        .argv = &argv,
        .environ_map = &environ,
        .loop_id = "watchdog-escalation",
        .loop_dir = loop_dir,
        .prompt = "prompt",
        .timeout_ms = 100,
    });
    const elapsed_ns = std.Io.Clock.awake.now(io).nanoseconds - started;
    defer result.deinit();
    try std.testing.expect(result.timed_out);
    try std.testing.expect(!result.was_interrupted);
    try std.testing.expectEqual(@as(i32, -1), result.exit_code);
    try std.testing.expect(elapsed_ns >= @as(i96, watchdog_grace_ns));
    try std.testing.expect(elapsed_ns < 8 * std.time.ns_per_s);
}

test "watchdog returns immediately when the child finishes before timeout_ms" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    const loop_dir = try std.fs.path.resolve(
        allocator,
        &.{ cwd, ".zig-cache/tmp", &tmp.sub_path },
    );
    defer allocator.free(loop_dir);
    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    try environ.put("PATH", "/bin:/usr/bin");
    const argv = [_][]const u8{
        "/bin/sh",
        "-c",
        "cat >/dev/null; printf '{\"type\":\"turn.completed\"}\\n'",
    };
    const started = std.Io.Clock.awake.now(io).nanoseconds;
    var result = try executeTurn(.{
        .allocator = allocator,
        .io = io,
        .backend = .codex,
        .argv = &argv,
        .environ_map = &environ,
        .loop_id = "watchdog-fast",
        .loop_dir = loop_dir,
        .prompt = "fast prompt",
        .timeout_ms = 30_000,
    });
    const elapsed_ns = std.Io.Clock.awake.now(io).nanoseconds - started;
    defer result.deinit();
    try std.testing.expect(!result.timed_out);
    try std.testing.expect(!result.was_interrupted);
    try std.testing.expectEqual(@as(i32, 0), result.exit_code);
    try std.testing.expect(elapsed_ns < 50 * std.time.ns_per_ms);
}

test "watchdog stays disabled without timeout_ms" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    const loop_dir = try std.fs.path.resolve(
        allocator,
        &.{ cwd, ".zig-cache/tmp", &tmp.sub_path },
    );
    defer allocator.free(loop_dir);
    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    try environ.put("PATH", "/bin:/usr/bin");
    var capture = WatchdogCapture{};
    const argv = [_][]const u8{ "/bin/sh", "-c", "cat >/dev/null; exit 3" };
    var result = try executeTurn(.{
        .allocator = allocator,
        .io = io,
        .backend = .codex,
        .argv = &argv,
        .environ_map = &environ,
        .loop_id = "watchdog-disabled",
        .loop_dir = loop_dir,
        .prompt = "prompt",
        .child_context = &capture,
        .on_child_id = WatchdogCapture.child,
    });
    defer result.deinit();
    try std.testing.expect(!result.timed_out);
    try std.testing.expect(!result.was_interrupted);
    try std.testing.expectEqual(@as(i32, 3), result.exit_code);
    try std.testing.expect(capture.child_id != null);
    try std.testing.expect(capture.grouped);
    try expectGroupGone(capture.child_id.?);
}

const WatchdogCapture = struct {
    child_id: ?std.process.Child.Id = null,
    grouped: bool = false,

    pub fn child(context: ?*anyopaque, id: ?std.process.Child.Id) void {
        const self: *WatchdogCapture = @ptrCast(@alignCast(context.?));
        const value = id orelse return;
        std.debug.assert(value > 0);
        if (self.child_id) |existing| {
            std.debug.assert(existing == value);
            return;
        }
        self.child_id = value;
        self.grouped = waitForOwnGroup(@intCast(value));
    }
};

fn waitForOwnGroup(pid: std.posix.pid_t) bool {
    std.debug.assert(pid > 0);
    var attempts: u32 = 0;
    while (attempts < 100) : (attempts += 1) {
        const current = getpgid(pid);
        if (current == pid) return pid != getpgid(0);
        const slice: std.Io.Clock.Duration = .{
            .raw = .{ .nanoseconds = 1 * std.time.ns_per_ms },
            .clock = .awake,
        };
        slice.sleep(std.testing.io) catch {};
    }
    return false;
}

const SignalHarness = struct {
    request: TurnRequest,
    done: std.Io.Event = .unset,
    result: ?anyerror!TurnExecutionResult = null,

    fn run(self: *SignalHarness) void {
        std.debug.assert(!self.done.isSet());
        self.result = executeTurn(self.request);
        self.done.set(self.request.io);
    }
};

test "grouped child still receives signals forwarded to its process group" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    const loop_dir = try std.fs.path.resolve(
        allocator,
        &.{ cwd, ".zig-cache/tmp", &tmp.sub_path },
    );
    defer allocator.free(loop_dir);
    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    try environ.put("PATH", "/bin:/usr/bin");
    var capture = WatchdogCapture{};
    const marker = try std.fmt.allocPrint(allocator, "{s}/signal-ready", .{loop_dir});
    defer allocator.free(marker);
    const script = try std.fmt.allocPrint(
        allocator,
        "trap 'exit 7' INT; printf ready > '{s}'; while :; do sleep 0.05; done",
        .{marker},
    );
    defer allocator.free(script);
    const argv = [_][]const u8{ "/bin/sh", "-c", script };
    var harness = SignalHarness{ .request = .{
        .allocator = allocator,
        .io = io,
        .backend = .codex,
        .argv = &argv,
        .environ_map = &environ,
        .loop_id = "watchdog-signal",
        .loop_dir = loop_dir,
        .prompt = "prompt",
        .timeout_ms = 5000,
        .child_context = &capture,
        .on_child_id = WatchdogCapture.child,
    } };
    const thread = try std.Thread.spawn(.{}, SignalHarness.run, .{&harness});
    defer thread.join();
    try std.testing.expect(waitForFile(io, marker));
    try std.testing.expect(capture.child_id != null);
    try std.testing.expect(capture.grouped);
    const group: std.posix.pid_t = -@as(std.posix.pid_t, @intCast(capture.child_id.?));
    const interrupt: c_int = @intCast(@backingInt(std.posix.SIG.INT));
    try std.testing.expectEqual(@as(c_int, 0), kill(group, interrupt));
    harness.done.waitUncancelable(io);
    var result = try harness.result.?;
    defer result.deinit();
    try std.testing.expect(!result.timed_out);
    try std.testing.expect(!result.was_interrupted);
    try std.testing.expectEqual(@as(i32, 7), result.exit_code);
    try expectGroupGone(capture.child_id.?);
}

extern "c" fn getpgid(pid: std.posix.pid_t) std.posix.pid_t;
extern "c" fn kill(pid: std.posix.pid_t, signal_number: c_int) c_int;

fn waitForFile(io: std.Io, path: []const u8) bool {
    std.debug.assert(path.len > 0);
    var attempts: u32 = 0;
    while (attempts < 400) : (attempts += 1) {
        std.Io.Dir.cwd().access(io, path, .{}) catch {
            const slice: std.Io.Clock.Duration = .{
                .raw = .{ .nanoseconds = 5 * std.time.ns_per_ms },
                .clock = .awake,
            };
            slice.sleep(io) catch {};
            continue;
        };
        return true;
    }
    return false;
}

fn expectGroupGone(id: std.process.Child.Id) !void {
    std.debug.assert(id > 0);
    const group: std.posix.pid_t = -@as(std.posix.pid_t, @intCast(id));
    var attempts: u32 = 0;
    while (attempts < 100) : (attempts += 1) {
        const rc = kill(group, 0);
        if (rc == -1 and std.posix.errno(rc) == .SRCH) return;
        const slice: std.Io.Clock.Duration = .{
            .raw = .{ .nanoseconds = 5 * std.time.ns_per_ms },
            .clock = .awake,
        };
        slice.sleep(std.testing.io) catch {};
    }
    return error.TestProcessGroupStillAlive;
}
