const std = @import("std");
const subject = @import("../../src/loop/loop_stream.zig");
const ActivityState = subject.ActivityState;
const Navigation = subject.Navigation;
const NormalizedEvent = subject.NormalizedEvent;
const Presenter = subject.Presenter;
const TextStyle = subject.TextStyle;
const TokenUsage = subject.TokenUsage;
const TurnAccumulator = subject.TurnAccumulator;
const c = subject.c;
const historyRows = subject.historyRows;
const navigation = subject.navigation;
const options = subject.options;
const readStream = subject.readStream;
const readStreamRaw = subject.readStreamRaw;
const stripShellWrapper = subject.stripShellWrapper;

test "raw stream preserves oversized invalid bytes and unterminated tail" {
    const RawCapture = struct {
        bytes: std.ArrayList(u8) = .empty,
        fn append(context: ?*anyopaque, incoming: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            try self.bytes.appendSlice(std.testing.allocator, incoming);
        }
        fn ignore(_: ?*anyopaque, _: NormalizedEvent) void {}
    };
    const input = try std.testing.allocator.alloc(u8, 100_003);
    defer std.testing.allocator.free(input);
    @memset(input, 'x');
    input[0] = 0xff;
    input[70_000] = '\n';
    var reader: std.Io.Reader = .fixed(input);
    var accumulator: TurnAccumulator = .{};
    defer accumulator.deinit(std.testing.allocator);
    var capture: RawCapture = .{};
    defer capture.bytes.deinit(std.testing.allocator);
    try readStreamRaw(
        std.testing.allocator,
        &reader,
        .codex,
        &accumulator,
        null,
        RawCapture.ignore,
        &capture,
        RawCapture.append,
    );
    try std.testing.expectEqualSlices(u8, input, capture.bytes.items);
}

test "normalizes Codex session, tool, assistant, token, and ignored events" {
    const input =
        \\{"type":"thread.started","thread_id":"thread-1"}
        \\{"type":"item.started","item":{"type":"command_execution","command":"zig test"}}
        \\{"type":"item.completed","item":{"type":"agent_message","text":"tests pass"}}
        \\{"type":"turn.completed","usage":{"input_tokens":12,"output_tokens":4}}
        \\{"type":"turn.completed","usage":{"input_tokens":18,"output_tokens":3}}
        \\{"type":"future.event","value":true}
        \\banner from shell
    ;
    var reader: std.Io.Reader = .fixed(input);
    var accumulator: TurnAccumulator = .{};
    defer accumulator.deinit(std.testing.allocator);
    var capture = Capture.init(std.testing.allocator);
    defer capture.deinit();
    try readStream(std.testing.allocator, &reader, .codex, &accumulator, &capture, Capture.handle);
    try std.testing.expectEqualStrings("thread-1", accumulator.session_id.?);
    try std.testing.expectEqual(@as(u64, 21), accumulator.tokens_used);
    try std.testing.expectEqual(@as(u64, 18), accumulator.last_input_tokens);
    try std.testing.expectEqualStrings("tests pass", accumulator.last_assistant_message.?);
    try std.testing.expect(capture.count(.session_id) == 1);
    try std.testing.expectEqual(
        @as(std.meta.Tag(NormalizedEvent), .session_id),
        capture.events.items[0].kind,
    );
    try std.testing.expect(capture.count(.tool_call) == 1);
    try std.testing.expect(capture.count(.token_usage) == 2);
    try std.testing.expect(capture.count(.ignored) == 2);
}

test "normalizes Droid final response, tool activity, session, and usage" {
    const input =
        "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"droid-1\"}\n" ++
        "{\"type\":\"tool_call\",\"toolName\":\"Read\",\"input\":{\"file_path\":\"a\"}}\n" ++
        "{\"type\":\"message\",\"message\":{\"role\":\"assistant\"," ++
        "\"content\":[{\"type\":\"text\",\"text\":\"working\"}]}}\n" ++
        "{\"type\":\"completion\",\"result\":\"finished\",\"usage\":{\"input_tokens\":9," ++
        "\"output_tokens\":3},\"session_id\":\"droid-1\"}";
    var reader: std.Io.Reader = .fixed(input);
    var accumulator: TurnAccumulator = .{};
    defer accumulator.deinit(std.testing.allocator);
    var capture = Capture.init(std.testing.allocator);
    defer capture.deinit();
    try readStream(std.testing.allocator, &reader, .droid, &accumulator, &capture, Capture.handle);
    try std.testing.expectEqualStrings("droid-1", accumulator.session_id.?);
    try std.testing.expectEqual(@as(u64, 12), accumulator.tokens_used);
    try std.testing.expectEqual(@as(u64, 9), accumulator.last_input_tokens);
    try std.testing.expectEqualStrings("finished", accumulator.last_assistant_message.?);
    try std.testing.expect(capture.count(.tool_call) == 1);
}

test "Droid ignores echoed user prompts and reports top-level errors and final text" {
    const input =
        \\{"type":"message","role":"user","text":"echoed prompt"}
        \\{"type":"error","message":"No active subscription found"}
    ;
    var reader: std.Io.Reader = .fixed(input);
    var capture = Capture.init(std.testing.allocator);
    defer capture.deinit();
    var accumulator: TurnAccumulator = .{};
    defer accumulator.deinit(std.testing.allocator);
    try readStream(std.testing.allocator, &reader, .droid, &accumulator, &capture, Capture.handle);
    try std.testing.expect(accumulator.last_assistant_message == null);
    try std.testing.expectEqual(@as(usize, 1), capture.count(.error_message));

    reader = .fixed("{\"type\":\"completion\",\"finalText\":\"review complete\"}");
    try readStream(std.testing.allocator, &reader, .droid, &accumulator, &capture, Capture.handle);
    try std.testing.expectEqualStrings("review complete", accumulator.last_assistant_message.?);
}

test "normalizes Antigravity chunked text and cumulative terminal usage" {
    const input =
        "{\"event\":\"init\",\"conversation_id\":\"agy-1\"}\n" ++
        "{\"event\":\"step_update\",\"step_update\":{\"conversation_id\":\"agy-1\"," ++
        "\"step_type\":\"tool\",\"tool_info\":{\"name\":\"read_file\"}}}\n" ++
        "{\"event\":\"step_update\",\"step_update\":{\"step_type\":\"agent_response\"," ++
        "\"text_delta\":\"hello \"}}\n" ++
        "{\"event\":\"step_update\",\"step_update\":{\"step_type\":\"agent_response\"," ++
        "\"text_delta\":\"world\"}}\n" ++
        "{\"event\":\"result\",\"result\":{\"conversation_id\":\"agy-1\",\"status\":\"SUCCESS\"," ++
        "\"response\":\"hello world\",\"usage\":{\"input_tokens\":20,\"output_tokens\":2," ++
        "\"total_tokens\":22}}}";
    var reader: std.Io.Reader = .fixed(input);
    var accumulator: TurnAccumulator = .{};
    defer accumulator.deinit(std.testing.allocator);
    var capture = Capture.init(std.testing.allocator);
    defer capture.deinit();
    try readStream(std.testing.allocator, &reader, .agy, &accumulator, &capture, Capture.handle);
    try std.testing.expectEqualStrings("agy-1", accumulator.session_id.?);
    try std.testing.expectEqual(@as(u64, 22), accumulator.tokens_used);
    try std.testing.expectEqual(@as(u64, 20), accumulator.last_input_tokens);
    try std.testing.expectEqualStrings("hello world", accumulator.last_assistant_message.?);
    try std.testing.expect(capture.count(.tool_call) == 1);
}

test "input token tracking keeps known input across totals and honors explicit zero" {
    const cases = [_]struct {
        input: []const u8,
        expected: u64,
    }{
        .{
            .input = "{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":12," ++
                "\"total_tokens\":16}}\n{\"type\":\"turn.completed\"," ++
                "\"usage\":{\"total_tokens\":22}}",
            .expected = 12,
        },
        .{
            .input = "{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":12," ++
                "\"total_tokens\":16}}\n{\"type\":\"turn.completed\",\"usage\":{" ++
                "\"input_tokens\":0," ++
                "\"total_tokens\":22}}",
            .expected = 0,
        },
        .{
            .input = "{\"type\":\"turn.completed\",\"usage\":{\"total_tokens\":77}}",
            .expected = 77,
        },
    };
    for (cases) |case| {
        var reader: std.Io.Reader = .fixed(case.input);
        var accumulator: TurnAccumulator = .{};
        defer accumulator.deinit(std.testing.allocator);
        var capture = Capture.init(std.testing.allocator);
        defer capture.deinit();
        try readStream(
            std.testing.allocator,
            &reader,
            .codex,
            &accumulator,
            &capture,
            Capture.handle,
        );
        try std.testing.expectEqual(case.expected, accumulator.last_input_tokens);
    }
}

test "streams oversized JSON lines through a small reader buffer" {
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(std.testing.allocator);
    try input.appendSlice(
        std.testing.allocator,
        "{\"type\":\"tool_result\",\"toolName\":\"Bash\",\"result\":\"",
    );
    try input.appendNTimes(std.testing.allocator, 'x', 128 * 1024);
    try input.appendSlice(std.testing.allocator, "\"}\nnot json\n");

    var fixed: std.Io.Reader = .fixed(input.items);
    var small_buffer: [32]u8 = undefined;
    var limited = fixed.limited(.unlimited, &small_buffer);
    var accumulator: TurnAccumulator = .{};
    defer accumulator.deinit(std.testing.allocator);
    var capture = Capture.init(std.testing.allocator);
    defer capture.deinit();
    try readStream(
        std.testing.allocator,
        &limited.interface,
        .droid,
        &accumulator,
        &capture,
        Capture.handle,
    );
    try std.testing.expect(capture.count(.tool_call) == 1);
    try std.testing.expect(capture.count(.ignored) == 1);
}

test "live, quiet, and json presenters format same turn events" {
    const allocator = std.testing.allocator;
    const live = try renderPresenterForTest(.live);
    defer allocator.free(live);
    const quiet = try renderPresenterForTest(.quiet);
    defer allocator.free(quiet);
    const json = try renderPresenterForTest(.json);
    defer allocator.free(json);

    try std.testing.expect(
        std.mem.indexOf(
            u8,
            live,
            "=== [loop loop-test | turn 2 | worker:codex | model=default | 100 tok] ===",
        ) != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, live, "  -> Read: /repo/src/main.zig") == null);
    try std.testing.expect(std.mem.indexOf(u8, live, "  assistant: \"done\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, live, "| 112 tok | 35 ms]") != null);
    try std.testing.expect(std.mem.indexOf(u8, live, "\n  -> Read: /repo/other") == null);

    try std.testing.expect(std.mem.indexOf(u8, quiet, "[turn 2]\n") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, quiet, "status=verifying tokens=112 elapsed=35ms") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, quiet, "status: active -> verifying") != null);
    try std.testing.expect(std.mem.indexOf(u8, quiet, "finished status=complete") != null);
    try std.testing.expect(std.mem.indexOf(u8, quiet, "-> Read") == null);
    try std.testing.expect(std.mem.indexOf(u8, quiet, "assistant:") == null);

    const expected_types = [_][]const u8{
        "loop.started",
        "turn.started",
        "turn.session",
        "turn.tool",
        "turn.assistant",
        "turn.completed",
        "loop.status_changed",
        "loop.finished",
    };
    var lines = std.mem.tokenizeScalar(u8, json, '\n');
    for (expected_types) |expected| {
        const line = lines.next() orelse return error.MissingJsonEvent;
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{});
        defer parsed.deinit();
        const actual = parsed.value.object.get("type").?.string;
        try std.testing.expectEqualStrings(expected, actual);
    }
    try std.testing.expect(lines.next() == null);
}

test "shell launcher wrappers are stripped from displayed commands" {
    try std.testing.expectEqualStrings(
        "zig build test",
        stripShellWrapper("/bin/zsh -lc \"zig build test\""),
    );
    try std.testing.expectEqualStrings("ls -la", stripShellWrapper("bash -c 'ls -la'"));
    try std.testing.expectEqualStrings("echo hi", stripShellWrapper("/bin/sh -c echo hi"));
    try std.testing.expectEqualStrings(
        "rg foo src",
        stripShellWrapper("/bin/bash --noprofile -lc \"rg foo src\""),
    );
    try std.testing.expectEqualStrings("zig build", stripShellWrapper("zig build"));
    try std.testing.expectEqualStrings(
        "/bin/zsh script.sh",
        stripShellWrapper("/bin/zsh script.sh"),
    );
}

test "scroll navigation accepts arrows pages and SGR wheel reports" {
    try std.testing.expectEqual(Navigation.up, navigation("[A").?);
    try std.testing.expectEqual(Navigation.down, navigation("[B").?);
    try std.testing.expectEqual(Navigation.page_up, navigation("[5~").?);
    try std.testing.expectEqual(Navigation.page_down, navigation("[6~").?);
    try std.testing.expectEqual(Navigation.end, navigation("[F").?);
    try std.testing.expectEqual(Navigation.up, navigation("[<64;12;9M").?);
    try std.testing.expectEqual(Navigation.down, navigation("[<65;12;9M").?);
    try std.testing.expect(navigation("[<0;12;9M") == null);
    try std.testing.expect(navigation("[<64;12;9m") == null);
}

test "scroll history wraps text and preserves blank lines without a trailing phantom row" {
    var rows = try historyRows(std.testing.allocator, "abcdefgh\n\nlast\n", 4);
    defer rows.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 4), rows.items.len);
    try std.testing.expectEqualStrings("abcd", rows.items[0]);
    try std.testing.expectEqualStrings("efgh", rows.items[1]);
    try std.testing.expectEqualStrings("", rows.items[2]);
    try std.testing.expectEqualStrings("last", rows.items[3]);
}

test "scroll viewport stays on older logs as new output arrives and End resumes following" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var presenter = Presenter.init(&output.writer, .live, "scroll", .codex);
    defer presenter.deinit(std.testing.allocator);
    presenter.history = std.Io.Writer.Allocating.init(std.testing.allocator);
    presenter.terminal_ui = true;
    presenter.terminal_rows = 5;
    try presenter.bodyWriter().writeAll("one\ntwo\nthree\nfour\nfive\nsix\n");
    try presenter.navigate(std.testing.allocator, .up);
    try std.testing.expectEqual(@as(?usize, 0), presenter.view_top);
    try presenter.bodyWriter().writeAll("seven\neight\n");
    try presenter.flush(std.testing.allocator);
    try std.testing.expectEqual(@as(?usize, 0), presenter.view_top);
    try presenter.navigate(std.testing.allocator, .page_down);
    try std.testing.expectEqual(@as(?usize, 3), presenter.view_top);
    try presenter.navigate(std.testing.allocator, .end);
    try std.testing.expect(presenter.view_top == null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "eight") != null);
}

test "pinned activity bar updates on turn lifecycle and tool events" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var presenter = Presenter.init(&output.writer, .live, "activity", .codex);
    defer presenter.deinit(std.testing.allocator);
    presenter.history = std.Io.Writer.Allocating.init(std.testing.allocator);
    presenter.terminal_ui = true;
    presenter.terminal_rows = 6;

    try presenter.turnStarted(std.testing.allocator, 1, .worker, 0);
    try std.testing.expectEqual(ActivityState.thinking, presenter.activity);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            output.written(),
            "\x1b[5;1H\x1b[2K\x1b[38;2;144;238;144m ⠋ Thinking...\x1b[0m",
        ) != null,
    );

    output.clearRetainingCapacity();
    presenter.spinner_frame = 1;
    try presenter.handleEvent(
        std.testing.allocator,
        .{ .tool_call = .{ .name = "command_execution", .detail = "zig build test" } },
    );
    try std.testing.expectEqual(ActivityState.running_command, presenter.activity);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            output.written(),
            "⠙ Running command...\x1b[0m\x1b[38;2;130;148;135m — zig build test\x1b[0m",
        ) != null,
    );

    output.clearRetainingCapacity();
    try presenter.handleEvent(
        std.testing.allocator,
        .{ .tool_call = .{ .name = "read_file", .detail = "src/loop_stream.zig" } },
    );
    try std.testing.expectEqual(ActivityState.reading_files, presenter.activity);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            output.written(),
            "⠙ Reading files...\x1b[0m\x1b[38;2;130;148;135m — src/loop_stream.zig\x1b[0m",
        ) != null,
    );

    output.clearRetainingCapacity();
    try presenter.handleEvent(
        std.testing.allocator,
        .{ .tool_call = .{ .name = "edit_file", .detail = "src/loop_stream.zig" } },
    );
    try std.testing.expectEqual(ActivityState.editing_files, presenter.activity);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            output.written(),
            "⠙ Editing files...\x1b[0m\x1b[38;2;130;148;135m — src/loop_stream.zig\x1b[0m",
        ) != null,
    );

    output.clearRetainingCapacity();
    try presenter.handleEvent(
        std.testing.allocator,
        .{ .tool_call = .{ .name = "web_search", .detail = "zig io writer" } },
    );
    try std.testing.expectEqual(ActivityState.searching, presenter.activity);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            output.written(),
            "⠙ Searching...\x1b[0m\x1b[38;2;130;148;135m — zig io writer\x1b[0m",
        ) != null,
    );

    output.clearRetainingCapacity();
    try presenter.handleEvent(std.testing.allocator, .thinking);
    try std.testing.expectEqual(ActivityState.thinking, presenter.activity);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "⠙ Thinking...") != null);

    output.clearRetainingCapacity();
    try presenter.handleEvent(std.testing.allocator, .{ .assistant_text = "All tests pass\n" });
    try std.testing.expectEqual(ActivityState.responding, presenter.activity);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "⠙ Responding...") != null);

    output.clearRetainingCapacity();
    try presenter.turnStarted(std.testing.allocator, 2, .verifier, 10);
    try std.testing.expectEqual(ActivityState.verifying, presenter.activity);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "⠙ Verifying...") != null);

    output.clearRetainingCapacity();
    try presenter.turnCompleted(std.testing.allocator, .complete, 20, 50);
    try std.testing.expectEqual(ActivityState.completed, presenter.activity);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            output.written(),
            "\x1b[38;2;144;238;144m ✓ Turn completed\x1b[0m\x1b[38;2;130;148;135m — " ++
                "complete\x1b[0m",
        ) != null,
    );
}

test "status bar shows context mode, usage threshold, and turn timer" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var presenter = Presenter.init(&output.writer, .live, "status-options", .codex);
    defer presenter.deinit(std.testing.allocator);
    presenter.history = std.Io.Writer.Allocating.init(std.testing.allocator);
    presenter.terminal_ui = true;
    presenter.terminal_rows = 4;
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    presenter.configureStatus(
        threaded.io(),
        null,
        null,
        0,
        .@"continue",
        null,
        null,
        null,
        0,
    );
    try presenter.turnStarted(std.testing.allocator, 1, .worker, 0);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "[fresh]") == null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "ctx ") == null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "turn 00:00/00:00") == null);

    presenter.context_mode = .fresh;
    output.clearRetainingCapacity();
    try presenter.handleEvent(std.testing.allocator, .ignored);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "[fresh]") != null);

    presenter.context_mode = .@"continue";
    presenter.compact_threshold_pct = 80;
    presenter.context_window_tokens = 1000;
    presenter.turn_timeout_seconds = 600;
    output.clearRetainingCapacity();
    try presenter.handleEvent(
        std.testing.allocator,
        .{
            .token_usage = .{
                .input_tokens = 420,
                .input_tokens_present = true,
                .output_tokens = 0,
                .total_tokens = 420,
            },
        },
    );
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "ctx 42%/80%") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "turn 00:00/10:00") != null);

    output.clearRetainingCapacity();
    try presenter.handleEvent(
        std.testing.allocator,
        .{ .token_usage = .{ .total_tokens = 720 } },
    );
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "ctx 42%/80%") != null);

    output.clearRetainingCapacity();
    try presenter.turnStarted(std.testing.allocator, 2, .verifier, 420);
    try presenter.handleEvent(
        std.testing.allocator,
        .{
            .token_usage = .{
                .input_tokens = 900,
                .input_tokens_present = true,
                .output_tokens = 20,
                .total_tokens = 920,
            },
        },
    );
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "ctx 42%/80%") != null);

    output.clearRetainingCapacity();
    try presenter.compactionRotated(std.testing.allocator, 800, 1000, 80, false);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "ctx 0%/80%") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "context compacted") != null);
}

test "compaction and timeout notices emit structured events" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var presenter = Presenter.init(&output.writer, .json, "structured-status", .codex);
    defer presenter.deinit(std.testing.allocator);
    try presenter.turnStarted(std.testing.allocator, 2, .worker, 0);
    try presenter.turnTimedOut(std.testing.allocator, 10, true);
    try presenter.compactionRotated(std.testing.allocator, 800, 1000, 80, true);
    try std.testing.expect(
        std.mem.indexOf(u8, output.written(), "\"type\":\"turn.timed_out\"") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"will_pause\":true") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, output.written(), "\"type\":\"context.compaction_rotated\"") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"fallback_used\":true") != null);

    output.clearRetainingCapacity();
    var live_presenter = Presenter.init(&output.writer, .live, "live-timeout", .codex);
    defer live_presenter.deinit(std.testing.allocator);
    try live_presenter.turnStarted(std.testing.allocator, 3, .worker, 0);
    try live_presenter.turnTimedOut(std.testing.allocator, 10, false);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            output.written(),
            "Turn 3 timed out after 10s; continuing",
        ) != null,
    );
}

test "assistant label and quotes have independent colors from message text" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var presenter = Presenter.init(&output.writer, .live, "colors", .codex);
    defer presenter.deinit(std.testing.allocator);
    presenter.history = std.Io.Writer.Allocating.init(std.testing.allocator);
    presenter.terminal_ui = true;
    presenter.terminal_rows = 4;
    try presenter.handleEvent(std.testing.allocator, .{ .assistant_text = "hello\n" });
    try std.testing.expectEqualStrings("  assistant: \"hello\"\n", presenter.history.?.written());
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            output.written(),
            "\x1b[38;2;130;148;135m  " ++
                "assistant: \x1b[0m\x1b[38;2;144;238;144m\"\x1b[0m\x1b[38;2;242;247;" ++
                "243mhello\x1b[0m\x1b[38;2;144;238;144m\"\x1b[0m",
        ) != null,
    );
}

test "command groups retain only three executions and preserve older groups" {
    const allocator = std.testing.allocator;
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var presenter = Presenter.init(&output.writer, .live, "commands", .codex);
    defer presenter.deinit(std.testing.allocator);
    presenter.history = std.Io.Writer.Allocating.init(allocator);
    presenter.terminal_ui = true;
    presenter.terminal_rows = 12;
    for ([_][]const u8{ "cmd-a", "cmd-b", "cmd-c", "cmd-d" }) |command| {
        try presenter.handleEvent(
            std.testing.allocator,
            .{ .tool_call = .{ .name = "command_execution", .detail = command, .id = command } },
        );
    }
    try presenter.handleEvent(
        std.testing.allocator,
        .{ .tool_call = .{ .name = "command_execution", .detail = "cmd-d", .id = "cmd-d" } },
    );
    try std.testing.expectEqual(@as(usize, 3), presenter.command_count);
    try std.testing.expectEqual(
        TextStyle.command_old,
        presenter.style_spans.items[presenter.command_spans[0]].style,
    );
    try std.testing.expectEqual(
        TextStyle.command_old,
        presenter.style_spans.items[presenter.command_spans[1]].style,
    );
    try std.testing.expectEqual(
        TextStyle.command_latest,
        presenter.style_spans.items[presenter.command_spans[2]].style,
    );
    var rows = try presenter.visibleHistoryRows(std.testing.allocator);
    defer rows.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), rows.items.len);
    try std.testing.expectEqualStrings("Ran cmd-b", rows.items[0]);
    try std.testing.expectEqualStrings("Ran cmd-d", rows.items[2]);
    try presenter.handleEvent(std.testing.allocator, .{ .assistant_text = "Continuing" });
    try presenter.handleEvent(
        std.testing.allocator,
        .{ .tool_call = .{ .name = "Bash", .detail = "cmd-e" } },
    );
    var next = try presenter.visibleHistoryRows(std.testing.allocator);
    defer next.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 5), next.items.len);
    try std.testing.expectEqualStrings("Ran cmd-b", next.items[0]);
    try std.testing.expectEqualStrings("Ran cmd-e", next.items[4]);
}

test "plain live command output flushes only the last three before assistant response" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var presenter = Presenter.init(&output.writer, .live, "commands", .codex);
    defer presenter.deinit(std.testing.allocator);
    for ([_][]const u8{ "a", "b", "c", "d" }) |command| {
        try presenter.handleEvent(
            std.testing.allocator,
            .{ .tool_call = .{ .name = "Execute", .detail = command } },
        );
    }
    try presenter.handleEvent(std.testing.allocator, .{ .assistant_text = "done" });
    try std.testing.expectEqualStrings(
        "Ran b\nRan c\nRan d\n  assistant: \"done\"\n",
        output.written(),
    );
}

test "presenter reflects role backend model and owns changing model text" {
    const a = std.testing.allocator;
    for ([_]options.OutputMode{ .live, .json }) |mode| {
        var output: std.Io.Writer.Allocating = .init(a);
        defer output.deinit();
        var presenter = Presenter.init(&output.writer, mode, "roles", .codex);
        defer presenter.deinit(std.testing.allocator);
        try presenter.configureExecution(std.testing.allocator, .worker, .codex, "worker-model");
        try presenter.turnStarted(std.testing.allocator, 1, .worker, 0);
        const model = try a.dupe(u8, "verifier-model");
        try presenter.configureExecution(std.testing.allocator, .verifier, .agy, model);
        @memset(model, 'x');
        a.free(model);
        try presenter.turnStarted(std.testing.allocator, 2, .verifier, 1);
        try presenter.turnCompleted(std.testing.allocator, .complete, 2, 10);
        try std.testing.expect(std.mem.indexOf(u8, output.written(), "verifier-model") != null);
        try std.testing.expect(
            std.mem.indexOf(
                u8,
                output.written(),
                if (mode == .json) "\"backend\":\"agy\"" else "verifier:agy",
            ) != null,
        );
    }
}

pub const Capture = struct {
    allocator: std.mem.Allocator,
    events: std.ArrayList(CapturedEvent) = .empty,
    failure: ?anyerror = null,

    const CapturedEvent = struct {
        kind: std.meta.Tag(NormalizedEvent),
        name: ?[]const u8 = null,
        text: ?[]const u8 = null,
        usage: TokenUsage = .{},
    };

    pub fn init(allocator: std.mem.Allocator) Capture {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Capture) void {
        for (self.events.items) |event| {
            if (event.name) |value| self.allocator.free(value);
            if (event.text) |value| self.allocator.free(value);
        }
        self.events.deinit(self.allocator);
    }

    pub fn handle(context: ?*anyopaque, event: NormalizedEvent) void {
        const self: *Capture = @ptrCast(@alignCast(context.?));
        self.capture(event) catch |err| {
            self.failure = err;
        };
    }

    fn capture(self: *Capture, event: NormalizedEvent) !void {
        var captured: CapturedEvent = .{ .kind = std.meta.activeTag(event) };
        errdefer {
            if (captured.name) |value| self.allocator.free(value);
            if (captured.text) |value| self.allocator.free(value);
        }
        switch (event) {
            .session_id => |id| captured.text = try self.allocator.dupe(u8, id),
            .thinking => {},
            .tool_call => |tool| {
                captured.name = try self.allocator.dupe(u8, tool.name);
                captured.text = try self.allocator.dupe(u8, tool.detail);
            },
            .assistant_text => |text| captured.text = try self.allocator.dupe(u8, text),
            .token_usage => |usage| captured.usage = usage,
            .error_message => |text| captured.text = try self.allocator.dupe(u8, text),
            .ignored => {},
        }
        try self.events.append(self.allocator, captured);
    }

    pub fn count(self: *const Capture, kind: std.meta.Tag(NormalizedEvent)) usize {
        var result: usize = 0;
        for (self.events.items) |event| if (event.kind == kind) {
            result += 1;
        };
        return result;
    }
};

pub fn renderPresenterForTest(mode: options.OutputMode) ![]u8 {
    const allocator = std.testing.allocator;
    var output = std.Io.Writer.Allocating.init(allocator);
    defer output.deinit();
    var presenter = Presenter.init(&output.writer, mode, "loop-test", .codex);
    defer presenter.deinit(std.testing.allocator);
    var long_detail: [4096]u8 = @splat('x');
    try presenter.loopStarted(std.testing.allocator);
    try presenter.turnStarted(std.testing.allocator, 2, .worker, 100);
    try presenter.handleEvent(std.testing.allocator, .{ .session_id = "session-1" });
    try presenter.handleEvent(
        std.testing.allocator,
        .{ .tool_call = .{ .name = "Read", .detail = "/repo/src/main.zig\n" ++ &long_detail } },
    );
    try presenter.handleEvent(std.testing.allocator, .{ .assistant_text = "done\n" });
    try presenter.handleEvent(
        std.testing.allocator,
        .{ .token_usage = .{ .input_tokens = 100, .output_tokens = 12, .total_tokens = 112 } },
    );
    try presenter.turnCompleted(std.testing.allocator, .verifying, 112, 35);
    try presenter.statusChanged(std.testing.allocator, .active, .verifying);
    try presenter.loopFinished(std.testing.allocator, .complete, 2, 112, "verified");
    return allocator.dupe(u8, output.written());
}
