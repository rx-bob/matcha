const std = @import("std");
pub const c = std.c;
pub const options = @import("loop_options.zig");
const store = @import("loop_store.zig");

pub const BackendKind = options.BackendKind;

pub const ToolSummary = struct {
    name: []const u8,
    detail: []const u8 = "",
    id: ?[]const u8 = null,
};

pub const TokenUsage = struct {
    input_tokens: u64 = 0,
    input_tokens_present: bool = false,
    output_tokens: u64 = 0,
    total_tokens: u64 = 0,
};

pub const NormalizedEvent = union(enum) {
    session_id: []const u8,
    thinking: void,
    tool_call: ToolSummary,
    assistant_text: []const u8,
    token_usage: TokenUsage,
    error_message: []const u8,
    ignored: void,
};

pub const ActivityState = enum {
    idle,
    starting,
    thinking,
    verifying,
    running_command,
    reading_files,
    editing_files,
    searching,
    running_tool,
    responding,
    completed,
    failed,

    pub fn label(self: ActivityState) []const u8 {
        const text = switch (self) {
            .idle => "Idle",
            .starting => "Starting loop...",
            .thinking => "Thinking...",
            .verifying => "Verifying...",
            .running_command => "Running command...",
            .reading_files => "Reading files...",
            .editing_files => "Editing files...",
            .searching => "Searching...",
            .running_tool => "Running tool...",
            .responding => "Responding...",
            .completed => "Turn completed",
            .failed => "Error encountered",
        };
        std.debug.assert(text.len > 0);
        std.debug.assert(text.len <= 32);
        return text;
    }

    pub fn isAnimated(self: ActivityState) bool {
        const animated = switch (self) {
            .starting,
            .thinking,
            .verifying,
            .running_command,
            .reading_files,
            .editing_files,
            .searching,
            .running_tool,
            .responding,
            => true,
            .idle, .completed, .failed => false,
        };
        std.debug.assert(animated or self == .idle or self == .completed or self == .failed);
        return animated;
    }

    pub fn glyph(self: ActivityState, frame: usize) []const u8 {
        const frames = [_][]const u8{
            "⠋",
            "⠙",
            "⠹",
            "⠸",
            "⠼",
            "⠴",
            "⠦",
            "⠧",
            "⠇",
            "⠏",
        };
        std.debug.assert(frames.len > 0);
        if (self.isAnimated()) return frames[frame % frames.len];
        const symbol = switch (self) {
            .completed => "✓",
            .failed => "✗",
            .idle => "·",
            else => "●",
        };
        std.debug.assert(symbol.len > 0);
        return symbol;
    }

    pub fn escape(self: ActivityState) []const u8 {
        const sequence = switch (self) {
            .completed => "\x1b[38;2;144;238;144m",
            .failed => "\x1b[38;2;243;139;168m",
            .idle => "\x1b[38;2;130;148;135m",
            else => "\x1b[38;2;144;238;144m",
        };
        std.debug.assert(sequence.len > 0);
        return sequence;
    }
};

pub const TurnAccumulator = struct {
    session_id: ?[]const u8 = null,
    tokens_used: u64 = 0,
    last_input_tokens: u64 = 0,
    last_assistant_message: ?[]const u8 = null,
    had_error: bool = false,

    pub fn deinit(self: *TurnAccumulator, allocator: std.mem.Allocator) void {
        if (self.session_id) |value| allocator.free(value);
        if (self.last_assistant_message) |value| allocator.free(value);
        self.* = .{};
    }
};

pub const EventHandler = *const fn (?*anyopaque, NormalizedEvent) void;
pub const RawHandler = *const fn (?*anyopaque, []const u8) anyerror!void;

pub const StreamError = std.Io.Reader.StreamError || std.mem.Allocator.Error;

pub const TextStyle = enum {
    state,
    meta,
    separator,
    green,
    assistant,
    command_latest,
    command_old,
    err,

    fn escape(self: TextStyle) []const u8 {
        const sequence = switch (self) {
            .state => "\x1b[38;2;163;217;165m",
            .meta => "\x1b[38;2;130;148;135m",
            .separator => "\x1b[38;2;68;92;74m",
            .green => "\x1b[38;2;144;238;144m",
            .command_latest => "\x1b[38;2;232;240;234m",
            .command_old => "\x1b[38;2;138;154;142m",
            .assistant => "\x1b[38;2;242;247;243m",
            .err => "\x1b[38;2;243;139;168m",
        };
        std.debug.assert(sequence.len > 0);
        return sequence;
    }
};

pub const StyleSpan = struct {
    start: usize,
    end: usize,
    style: TextStyle = .state,
    hidden: bool = false,
};

pub const Presenter = struct {
    writer: *std.Io.Writer,
    mode: options.OutputMode,
    loop_id: []const u8,
    backend: BackendKind,
    turn_number: u32 = 0,
    role: store.TurnRole = .worker,
    pending_error: ?anyerror = null,
    last_error_message: ?[]const u8 = null,
    final_summary: ?[]const u8 = null,
    io: ?std.Io = null,
    model: ?[]const u8 = null,
    owned_role_model: ?[]const u8 = null,
    max_turns: ?u32 = null,
    elapsed_base_seconds: u64 = 0,
    status_started_at: ?std.Io.Timestamp = null,
    context_mode: options.ContextMode = .@"continue",
    compact_threshold_pct: ?u8 = null,
    context_window_tokens: ?u64 = null,
    turn_timeout_seconds: ?u64 = null,
    turn_started_at: ?std.Io.Timestamp = null,
    latest_input_tokens: u64 = 0,
    terminal_ui: bool = false,
    terminal_rows: usize = 0,
    output_mutex: std.Io.Mutex = .init,
    stop_status_ticker: std.atomic.Value(bool) = .init(false),
    status_ticker: ?std.Thread = null,
    original_stdin_termios: c.termios = undefined,
    stdin_raw: bool = false,
    stop_input_reader: std.atomic.Value(bool) = .init(false),
    input_reader: ?std.Thread = null,
    history: ?std.Io.Writer.Allocating = null,
    view_top: ?usize = null,
    style_spans: std.ArrayList(StyleSpan) = .empty,

    command_spans: [3]usize = undefined,
    command_count: usize = 0,
    command_ids: std.ArrayList([]const u8) = .empty,
    plain_commands: std.ArrayList([]const u8) = .empty,
    activity: ActivityState = .idle,
    activity_detail: ?[]const u8 = null,
    spinner_frame: usize = 0,

    pub fn init(
        writer: *std.Io.Writer,
        mode: options.OutputMode,
        loop_id: []const u8,
        backend: BackendKind,
    ) Presenter {
        std.debug.assert(loop_id.len > 0);
        return .{ .writer = writer, .mode = mode, .loop_id = loop_id, .backend = backend };
    }

    pub fn deinit(self: *Presenter, allocator: std.mem.Allocator) void {
        std.debug.assert(!self.terminal_ui or self.history != null);
        self.stopStatusTicker();
        self.stopInputReader();
        defer if (self.owned_role_model) |model| allocator.free(model);
        if (self.io) |io| self.output_mutex.lockUncancelable(io);
        self.endTerminalUi(allocator) catch {};
        std.debug.assert(!self.terminal_ui);
        if (self.io) |io| self.output_mutex.unlock(io);
        if (self.last_error_message) |message| allocator.free(message);
        self.last_error_message = null;
        if (self.activity_detail) |detail| allocator.free(detail);
        self.activity_detail = null;
        if (self.history) |*history| history.deinit();
        self.style_spans.deinit(allocator);
        for (self.command_ids.items) |id| allocator.free(id);
        self.command_ids.deinit(allocator);
        for (self.plain_commands.items) |command| allocator.free(command);
        self.plain_commands.deinit(allocator);
    }

    pub fn configureStatus(
        self: *Presenter,
        io: std.Io,
        model: ?[]const u8,
        max_turns: ?u32,
        elapsed_base_seconds: u64,
        context_mode: options.ContextMode,
        compact_threshold_pct: ?u8,
        context_window_tokens: ?u64,
        turn_timeout_seconds: ?u64,
        initial_input_tokens: u64,
    ) void {
        std.debug.assert(self.loop_id.len > 0);
        self.io = io;
        self.model = model;
        self.max_turns = max_turns;
        self.elapsed_base_seconds = elapsed_base_seconds;
        self.context_mode = context_mode;
        self.compact_threshold_pct = compact_threshold_pct;
        self.context_window_tokens = context_window_tokens;
        self.turn_timeout_seconds = turn_timeout_seconds;
        self.latest_input_tokens = initial_input_tokens;
        self.status_started_at = std.Io.Clock.awake.now(io);
        std.debug.assert(self.status_started_at != null);
    }

    pub fn configureExecution(
        self: *Presenter,
        allocator: std.mem.Allocator,
        role: store.TurnRole,
        backend: BackendKind,
        model: ?[]const u8,
    ) !void {
        const owned = if (model) |value| try allocator.dupe(u8, value) else null;
        errdefer if (owned) |value| allocator.free(value);
        std.debug.assert(self.loop_id.len > 0);
        try self.lockOutput();
        defer self.unlockOutput();
        if (self.owned_role_model) |previous| allocator.free(previous);
        self.owned_role_model = owned;
        self.model = owned;
        self.backend = backend;
        self.role = role;
        if (owned) |selected| {
            std.debug.assert(self.model.?.ptr == selected.ptr);
            std.debug.assert(self.model.?.len == selected.len);
        } else std.debug.assert(self.model == null);
    }

    fn setActivity(
        self: *Presenter,
        allocator: std.mem.Allocator,
        next: ActivityState,
        detail: ?[]const u8,
    ) !void {
        const owned = if (detail) |text|
            if (text.len > 0) try allocator.dupe(u8, text) else null
        else
            null;
        std.debug.assert(self.loop_id.len > 0);
        if (self.activity_detail) |previous| allocator.free(previous);
        self.activity_detail = owned;
        self.activity = next;
        std.debug.assert(self.activity == next);
        if (owned) |selected| {
            std.debug.assert(self.activity_detail.?.len == selected.len);
        } else std.debug.assert(self.activity_detail == null);
    }

    pub fn loopStarted(self: *Presenter, allocator: std.mem.Allocator) !void {
        std.debug.assert(self.loop_id.len > 0);
        std.debug.assert(self.turn_number == 0);
        try self.lockOutput();
        defer self.unlockOutput();
        try self.setActivity(allocator, .starting, null);
        switch (self.mode) {
            .live => {
                try self.beginTerminalUi(allocator);
                try self.printState(
                    allocator,
                    "=== [loop {s} started | {s}] ===\n",
                    .{ self.loop_id, @tagName(self.backend) },
                );
                try self.updateStatusBar(allocator);
                try self.flush(allocator);
            },
            .quiet => {},
            .json => try self.writeJson(allocator, .{
                .type = "loop.started",
                .loop_id = self.loop_id,
                .backend = @tagName(self.backend),
            }),
        }
        std.debug.assert(self.activity == .starting);
    }

    pub fn turnStarted(
        self: *Presenter,
        allocator: std.mem.Allocator,
        turn_number: u32,
        role: store.TurnRole,
        tokens_used: u64,
    ) !void {
        std.debug.assert(turn_number > 0);
        std.debug.assert(turn_number >= self.turn_number);
        std.debug.assert(self.loop_id.len > 0);
        try self.lockOutput();
        defer self.unlockOutput();
        if (self.last_error_message) |message| allocator.free(message);
        self.last_error_message = null;
        if (turn_number > 1 and self.mode != .json) try self.writeTurnSeparator(allocator);
        self.turn_number = turn_number;
        self.role = role;
        if (self.io) |io| self.turn_started_at = std.Io.Clock.awake.now(io);
        try self.setActivity(allocator, if (role == .verifier) .verifying else .thinking, null);
        try self.updateStatusBar(allocator);
        switch (self.mode) {
            .live => {
                try self.printState(
                    allocator,
                    "=== [loop {s} | turn {d} | {s}:{s} | model={s} | {d} tok] ===\n",
                    .{
                        self.loop_id,
                        turn_number,
                        @tagName(role),
                        @tagName(self.backend),
                        self.model orelse "default",
                        tokens_used,
                    },
                );
                try self.flush(allocator);
            },
            .quiet => {
                try self.printState(allocator, "[turn {d}]\n", .{turn_number});
                try self.flush(allocator);
            },
            .json => try self.writeJson(allocator, .{
                .type = "turn.started",
                .loop_id = self.loop_id,
                .turn = turn_number,
                .role = @tagName(role),
                .backend = @tagName(self.backend),
                .model = self.model,
                .tokens_used = tokens_used,
            }),
        }
        std.debug.assert(self.turn_number == turn_number);
    }

    fn writeTurnSeparator(self: *Presenter, allocator: std.mem.Allocator) !void {
        std.debug.assert(!self.terminal_ui or self.history != null);
        std.debug.assert(self.mode != .json);
        const width = terminalColumns();
        std.debug.assert(width > 0);
        const start = if (self.terminal_ui) self.history.?.written().len else 0;
        std.debug.assert(self.history == null or self.history.?.written().len >= start);
        const direct_color = !self.terminal_ui and c.isatty(c.STDOUT_FILENO) == 1;
        if (direct_color) try self.writer.writeAll(TextStyle.separator.escape());
        for (0..width) |_| {
            try self.bodyWriter().writeAll("─");
        }
        try self.bodyWriter().writeByte('\n');
        if (self.terminal_ui) {
            try self.style_spans.append(allocator, .{
                .start = start,
                .end = self.history.?.written().len,
                .style = .separator,
            });
        }
        if (direct_color) try self.writer.writeAll("\x1b[0m");
        try self.flush(allocator);
    }

    pub fn handleEvent(
        self: *Presenter,
        allocator: std.mem.Allocator,
        event: NormalizedEvent,
    ) !void {
        std.debug.assert(self.loop_id.len > 0);
        std.debug.assert(self.style_spans.items.len <= self.style_spans.capacity);
        try self.lockOutput();
        defer self.unlockOutput();
        switch (event) {
            .session_id => |session_id| try self.handleSessionEvent(allocator, session_id),
            .thinking => try self.handleThinkingEvent(allocator),
            .tool_call => |tool| try self.handleToolCallEvent(allocator, tool),
            .assistant_text => |text| try self.handleAssistantTextEvent(allocator, text),
            .token_usage => |usage| {
                if (self.role == .worker and usage.input_tokens_present)
                    self.latest_input_tokens = usage.input_tokens;
                try self.updateStatusBar(allocator);
            },
            .ignored => try self.updateStatusBar(allocator),
            .error_message => |message| try self.handleErrorMessageEvent(allocator, message),
        }
    }

    fn handleSessionEvent(
        self: *Presenter,
        allocator: std.mem.Allocator,
        session_id: []const u8,
    ) !void {
        std.debug.assert(self.loop_id.len > 0);
        std.debug.assert(!self.terminal_ui or self.history != null);
        try self.updateStatusBar(allocator);
        switch (self.mode) {
            .live => {
                try self.printStyled(allocator, .meta, "  session: {s}\n", .{session_id});
                try self.flush(allocator);
            },
            .quiet => {},
            .json => try self.writeJson(allocator, .{
                .type = "turn.session",
                .loop_id = self.loop_id,
                .turn = self.turn_number,
                .session_id = session_id,
            }),
        }
    }

    fn handleThinkingEvent(self: *Presenter, allocator: std.mem.Allocator) !void {
        std.debug.assert(self.loop_id.len > 0);
        std.debug.assert(!self.terminal_ui or self.history != null);
        try self.setActivity(
            allocator,
            if (self.role == .verifier) .verifying else .thinking,
            null,
        );
        try self.updateStatusBar(allocator);
    }

    fn handleToolCallEvent(
        self: *Presenter,
        allocator: std.mem.Allocator,
        tool: ToolSummary,
    ) !void {
        std.debug.assert(self.loop_id.len > 0);
        std.debug.assert(!self.terminal_ui or self.history != null);
        const shown_detail = if (isCommand(tool.name))
            stripShellWrapper(tool.detail)
        else
            tool.detail;
        const detail = if (shown_detail.len > 0) shown_detail else tool.name;
        try self.setActivity(allocator, classifyToolActivity(tool.name), detail);
        try self.updateStatusBar(allocator);
        switch (self.mode) {
            .live => {
                if (isCommand(tool.name)) try self.recordCommand(allocator, tool);
            },
            .quiet => {},
            .json => try self.writeJson(allocator, .{
                .type = "turn.tool",
                .loop_id = self.loop_id,
                .turn = self.turn_number,
                .tool = tool.name,
                .detail = tool.detail,
            }),
        }
    }

    fn handleAssistantTextEvent(
        self: *Presenter,
        allocator: std.mem.Allocator,
        text: []const u8,
    ) !void {
        std.debug.assert(self.loop_id.len > 0);
        std.debug.assert(!self.terminal_ui or self.history != null);
        try self.setActivity(allocator, .responding, null);
        try self.updateStatusBar(allocator);
        switch (self.mode) {
            .live => {
                try self.finishCommandGroup(allocator);
                try self.printStyled(allocator, .meta, "  assistant: ", .{});
                try self.printStyled(allocator, .green, "\"", .{});
                const trimmed = std.mem.trimEnd(u8, text, "\r\n");
                try self.printStyled(allocator, .assistant, "{s}", .{trimmed});
                try self.printStyled(allocator, .green, "\"", .{});
                try self.bodyWriter().writeByte('\n');
                try self.flush(allocator);
            },
            .quiet => {},
            .json => try self.writeJson(allocator, .{
                .type = "turn.assistant",
                .loop_id = self.loop_id,
                .turn = self.turn_number,
                .text = text,
            }),
        }
    }

    fn handleErrorMessageEvent(
        self: *Presenter,
        allocator: std.mem.Allocator,
        message: []const u8,
    ) !void {
        std.debug.assert(self.loop_id.len > 0);
        std.debug.assert(!self.terminal_ui or self.history != null);
        const copy = try allocator.dupe(u8, message);
        if (self.last_error_message) |old| allocator.free(old);
        self.last_error_message = copy;
        try self.setActivity(allocator, .failed, message);
        try self.updateStatusBar(allocator);
        switch (self.mode) {
            .live => {
                var err_line: std.Io.Writer.Allocating = .init(allocator);
                defer err_line.deinit();
                try err_line.writer.writeAll("  error: ");
                try writeOneLine(&err_line.writer, message, 240);
                try err_line.writer.writeByte('\n');
                try self.printStyled(allocator, .err, "{s}", .{err_line.written()});
                try self.flush(allocator);
            },
            .quiet, .json => {},
        }
    }

    pub const EventContext = struct {
        presenter: *Presenter,
        allocator: std.mem.Allocator,
    };

    pub fn eventHandler(context: ?*anyopaque, event: NormalizedEvent) void {
        std.debug.assert(context != null);
        const self: *EventContext = @ptrCast(@alignCast(context.?));
        std.debug.assert(self.presenter.loop_id.len > 0);
        if (self.presenter.pending_error != null) return;
        self.presenter.handleEvent(self.allocator, event) catch |err| {
            self.presenter.pending_error = err;
        };
    }

    pub fn checkError(self: *Presenter) anyerror!void {
        if (self.pending_error) |err| {
            self.pending_error = null;
            std.debug.assert(self.pending_error == null);
            return err;
        }
    }

    pub fn turnCompleted(
        self: *Presenter,
        allocator: std.mem.Allocator,
        status: store.LoopStatus,
        tokens_used: u64,
        elapsed_ms: u64,
    ) !void {
        std.debug.assert(self.turn_number >= 1);
        try self.lockOutput();
        defer self.unlockOutput();
        try self.finishCommandGroup(allocator);
        std.debug.assert(self.command_count == 0);
        try self.setActivity(allocator, .completed, @tagName(status));
        try self.updateStatusBar(allocator);
        self.turn_started_at = null;
        switch (self.mode) {
            .live => {
                try self.printState(
                    allocator,
                    "=== [turn {d} completed | {s} | {d} tok | {d} ms] ===\n",
                    .{ self.turn_number, @tagName(status), tokens_used, elapsed_ms },
                );
                try self.flush(allocator);
            },
            .quiet => {
                try self.printState(
                    allocator,
                    "[turn {d}] status={s} tokens={d} elapsed={d}ms\n",
                    .{ self.turn_number, @tagName(status), tokens_used, elapsed_ms },
                );
                try self.flush(allocator);
            },
            .json => try self.writeJson(allocator, .{
                .type = "turn.completed",
                .loop_id = self.loop_id,
                .turn = self.turn_number,
                .role = @tagName(self.role),
                .backend = @tagName(self.backend),
                .model = self.model,
                .status = @tagName(status),
                .tokens_used = tokens_used,
                .elapsed_ms = elapsed_ms,
                .error_message = self.last_error_message,
            }),
        }
    }

    pub fn compactionRotated(
        self: *Presenter,
        allocator: std.mem.Allocator,
        used_tokens: u64,
        window_tokens: u64,
        pct: u8,
        fallback_used: bool,
    ) !void {
        std.debug.assert(window_tokens > 0);
        std.debug.assert(pct > 0 and pct <= 100);
        try self.lockOutput();
        defer self.unlockOutput();
        self.latest_input_tokens = 0;
        try self.updateStatusBar(allocator);
        switch (self.mode) {
            .live => {
                try self.printStyled(
                    allocator,
                    .meta,
                    "  context compacted at {d}/{d} tokens ({d}% threshold){s}; " ++
                        "starting a fresh session\n",
                    .{
                        used_tokens,
                        window_tokens,
                        pct,
                        if (fallback_used) " (handoff fallback summary)" else "",
                    },
                );
                try self.flush(allocator);
            },
            .quiet => {},
            .json => try self.writeJson(allocator, .{
                .type = "context.compaction_rotated",
                .loop_id = self.loop_id,
                .used_tokens = used_tokens,
                .window_tokens = window_tokens,
                .threshold_pct = pct,
                .fallback_used = fallback_used,
            }),
        }
    }

    pub fn turnTimedOut(
        self: *Presenter,
        allocator: std.mem.Allocator,
        timeout_seconds: u64,
        will_pause: bool,
    ) !void {
        std.debug.assert(self.turn_number > 0);
        std.debug.assert(timeout_seconds > 0);
        try self.lockOutput();
        defer self.unlockOutput();
        const message = if (will_pause)
            try std.fmt.allocPrint(
                allocator,
                "Turn {d} timed out after {d}s; pausing after 2 consecutive timeouts\n",
                .{ self.turn_number, timeout_seconds },
            )
        else
            try std.fmt.allocPrint(
                allocator,
                "Turn {d} timed out after {d}s; continuing\n",
                .{ self.turn_number, timeout_seconds },
            );
        defer allocator.free(message);
        switch (self.mode) {
            .live => {
                try self.printStyled(allocator, .meta, "  {s}", .{message});
                try self.flush(allocator);
            },
            .quiet => {
                try self.printState(allocator, "[loop {s}] {s}", .{ self.loop_id, message });
                try self.flush(allocator);
            },
            .json => try self.writeJson(allocator, .{
                .type = "turn.timed_out",
                .loop_id = self.loop_id,
                .turn = self.turn_number,
                .timeout_seconds = timeout_seconds,
                .will_pause = will_pause,
            }),
        }
    }

    pub fn statusChanged(
        self: *Presenter,
        allocator: std.mem.Allocator,
        previous: store.LoopStatus,
        next: store.LoopStatus,
    ) !void {
        std.debug.assert(previous != next);
        std.debug.assert(self.loop_id.len > 0);
        try self.lockOutput();
        defer self.unlockOutput();
        try self.updateStatusBar(allocator);
        switch (self.mode) {
            .live => {
                try self.printStyled(
                    allocator,
                    .meta,
                    "  status: {s} -> {s}\n",
                    .{ @tagName(previous), @tagName(next) },
                );
                try self.flush(allocator);
            },
            .quiet => {
                try self.printState(
                    allocator,
                    "[loop {s}] status: {s} -> {s}\n",
                    .{ self.loop_id, @tagName(previous), @tagName(next) },
                );
                try self.flush(allocator);
            },
            .json => try self.writeJson(allocator, .{
                .type = "loop.status_changed",
                .loop_id = self.loop_id,
                .from = @tagName(previous),
                .to = @tagName(next),
            }),
        }
    }

    pub fn loopFinished(
        self: *Presenter,
        allocator: std.mem.Allocator,
        status: store.LoopStatus,
        turns_completed: u32,
        tokens_used: u64,
        outcome: []const u8,
    ) !void {
        std.debug.assert(self.loop_id.len > 0);
        self.stopStatusTicker();
        self.stopInputReader();
        std.debug.assert(self.status_ticker == null);
        std.debug.assert(self.input_reader == null);
        try self.lockOutput();
        defer self.unlockOutput();
        try self.finishCommandGroup(allocator);
        try self.setActivity(allocator, .idle, null);
        try self.endTerminalUi(allocator);
        switch (self.mode) {
            .live => {
                try self.printState(
                    allocator,
                    "=== [loop {s} finished | {s} | {d} turns | {d} tok] ===\n",
                    .{ self.loop_id, @tagName(status), turns_completed, tokens_used },
                );
                try self.bodyWriter().print("{s}\n", .{outcome});
                if (self.final_summary) |summary| {
                    try self.printState(allocator, "\nSummary\n", .{});
                    try self.bodyWriter().print("{s}\n", .{summary});
                }
                try self.flush(allocator);
            },
            .quiet => {
                try self.printState(
                    allocator,
                    "[loop {s}] finished status={s} turns={d} tokens={d}: {s}\n",
                    .{ self.loop_id, @tagName(status), turns_completed, tokens_used, outcome },
                );
                if (self.final_summary) |summary| {
                    try self.bodyWriter().print("Summary: {s}\n", .{summary});
                }
                try self.flush(allocator);
            },
            .json => try self.writeJson(allocator, .{
                .type = "loop.finished",
                .loop_id = self.loop_id,
                .status = @tagName(status),
                .turns_completed = turns_completed,
                .tokens_used = tokens_used,
                .outcome = outcome,
                .summary = self.final_summary,
            }),
        }
    }

    fn writeJson(self: *Presenter, allocator: std.mem.Allocator, value: anytype) !void {
        std.debug.assert(self.mode == .json);
        std.debug.assert(self.loop_id.len > 0);
        const encoded = try std.json.Stringify.valueAlloc(allocator, value, .{});
        defer allocator.free(encoded);
        std.debug.assert(encoded.len > 0);
        std.debug.assert(encoded[encoded.len - 1] != '\n');
        try self.bodyWriter().writeAll(encoded);
        try self.bodyWriter().writeByte('\n');
        try self.flush(allocator);
    }

    fn recordCommand(self: *Presenter, allocator: std.mem.Allocator, tool: ToolSummary) !void {
        std.debug.assert(self.command_count <= 3);
        std.debug.assert(self.command_count <= self.command_spans.len);
        if (tool.id) |id| {
            for (self.command_ids.items) |seen| if (std.mem.eql(u8, seen, id)) return;
            const copy = try allocator.dupe(u8, id);
            errdefer allocator.free(copy);
            try self.command_ids.append(allocator, copy);
        }
        var text = std.Io.Writer.Allocating.init(allocator);
        defer text.deinit();
        try text.writer.writeAll("Ran ");
        const command = stripShellWrapper(tool.detail);
        try writeOneLine(&text.writer, if (command.len > 0) command else tool.name, 512);
        try text.writer.writeByte('\n');
        if (self.terminal_ui) {
            if (self.command_count == 3) {
                self.style_spans.items[self.command_spans[0]].hidden = true;
                self.command_spans[0] = self.command_spans[1];
                self.command_spans[1] = self.command_spans[2];
                self.command_count = 2;
            }
            for (self.command_spans[0..self.command_count]) |index| {
                self.style_spans.items[index].style = .command_old;
            }
            self.command_spans[self.command_count] = self.style_spans.items.len;
            try self.printStyled(allocator, .command_latest, "{s}", .{text.written()});
            self.command_count += 1;
            std.debug.assert(self.command_count <= 3);
            try self.flush(allocator);
        } else {
            const copy = try allocator.dupe(u8, text.written());
            errdefer allocator.free(copy);
            try self.plain_commands.append(allocator, copy);
            if (self.plain_commands.items.len > 3) {
                allocator.free(self.plain_commands.orderedRemove(0));
            }
        }
    }

    fn finishCommandGroup(self: *Presenter, allocator: std.mem.Allocator) !void {
        std.debug.assert(self.command_count <= 3);
        std.debug.assert(self.plain_commands.items.len <= 3);
        for (self.plain_commands.items, 0..) |command, index| {
            const style: TextStyle = if (index + 1 == self.plain_commands.items.len)
                .command_latest
            else
                .command_old;
            try self.printStyled(allocator, style, "{s}", .{command});
        }
        for (self.plain_commands.items) |command| allocator.free(command);
        self.plain_commands.clearRetainingCapacity();
        self.command_count = 0;
        for (self.command_ids.items) |id| allocator.free(id);
        self.command_ids.clearRetainingCapacity();
    }

    pub fn visibleHistoryRows(
        self: *Presenter,
        allocator: std.mem.Allocator,
    ) !std.ArrayList([]const u8) {
        std.debug.assert(self.history != null);
        var rows = try historyRows(allocator, self.history.?.written(), terminalColumns());
        var kept: usize = 0;
        var span_index: usize = 0;
        for (rows.items) |row| {
            const offset = @intFromPtr(row.ptr) - @intFromPtr(self.history.?.written().ptr);
            while (span_index < self.style_spans.items.len and
                self.style_spans.items[span_index].end <= offset)
            {
                span_index += 1;
            }
            if (span_index < self.style_spans.items.len) {
                const span = self.style_spans.items[span_index];
                if (span.hidden and offset >= span.start) continue;
            }
            rows.items[kept] = row;
            kept += 1;
        }
        rows.items.len = kept;
        std.debug.assert(kept <= rows.capacity);
        std.debug.assert(self.style_spans.items.len <= self.style_spans.capacity);
        return rows;
    }

    fn printState(
        self: *Presenter,
        allocator: std.mem.Allocator,
        comptime format: []const u8,
        args: anytype,
    ) !void {
        std.debug.assert(!self.terminal_ui or self.history != null);
        try self.printStyled(allocator, .state, format, args);
    }

    fn printStyled(
        self: *Presenter,
        allocator: std.mem.Allocator,
        style: TextStyle,
        comptime format: []const u8,
        args: anytype,
    ) !void {
        std.debug.assert(!self.terminal_ui or self.history != null);
        std.debug.assert(self.style_spans.items.len <= self.style_spans.capacity);
        if (self.terminal_ui) {
            const start = self.history.?.written().len;
            try self.bodyWriter().print(format, args);
            try self.style_spans.append(allocator, .{
                .start = start,
                .end = self.history.?.written().len,
                .style = style,
            });
            std.debug.assert(self.style_spans.items.len > 0);
            std.debug.assert(self.style_spans.items[self.style_spans.items.len - 1].end >= start);
        } else {
            const color = c.isatty(c.STDOUT_FILENO) == 1;
            if (color) try self.writer.writeAll(style.escape());
            try self.writer.print(format, args);
            if (color) try self.writer.writeAll("\x1b[0m");
        }
    }

    pub fn bodyWriter(self: *Presenter) *std.Io.Writer {
        std.debug.assert(!self.terminal_ui or self.history != null);
        std.debug.assert(self.loop_id.len > 0);
        if (self.terminal_ui) return &self.history.?.writer;
        return self.writer;
    }

    pub fn flush(self: *Presenter, allocator: std.mem.Allocator) !void {
        std.debug.assert(!self.terminal_ui or self.history != null);
        std.debug.assert(self.loop_id.len > 0);
        if (self.terminal_ui) {
            try self.writer.writeAll("\x1b[?2026h");
            try self.drawHistory(allocator);
            try self.writer.writeAll("\x1b[?2026l");
        }
        try self.writer.flush();
    }

    fn historyHeight(self: *const Presenter) usize {
        const height = @max(self.terminal_rows -| 2, 1);
        std.debug.assert(height >= 1);
        std.debug.assert(self.terminal_rows == 0 or height <= self.terminal_rows);
        return height;
    }

    fn drawHistory(self: *Presenter, allocator: std.mem.Allocator) !void {
        std.debug.assert(self.history != null);
        std.debug.assert(self.terminal_rows >= 3);
        var rows = try self.visibleHistoryRows(allocator);
        defer rows.deinit(allocator);
        const height = self.historyHeight();
        std.debug.assert(height >= 1);
        const last_top = rows.items.len -| height;
        const top = @min(self.view_top orelse last_top, last_top);
        for (0..height) |row| {
            try self.writer.print("\x1b[{d};1H\x1b[2K", .{row + 1});
            if (top + row < rows.items.len) {
                const text = rows.items[top + row];
                const offset = @intFromPtr(text.ptr) - @intFromPtr(self.history.?.written().ptr);
                var position: usize = 0;
                while (position < text.len) {
                    var end = offset + text.len;
                    var color: ?[]const u8 = null;
                    for (self.style_spans.items) |span| {
                        if (span.end <= offset + position) continue;
                        if (span.start > offset + position) {
                            end = @min(end, span.start);
                        } else {
                            end = @min(end, span.end);
                            color = span.style.escape();
                        }
                        break;
                    }
                    if (color) |sequence| try self.writer.writeAll(sequence);
                    const slice = text[position .. end - offset];
                    var byte_index: usize = 0;
                    while (byte_index < slice.len) {
                        const byte = slice[byte_index];
                        if (byte < 32 or byte == 127) {
                            try self.writer.writeByte(' ');
                            byte_index += 1;
                        } else {
                            const seq_len = std.unicode.utf8ByteSequenceLength(byte) catch 1;
                            const count = @min(seq_len, slice.len - byte_index);
                            try self.writer.writeAll(slice[byte_index .. byte_index + count]);
                            byte_index += count;
                        }
                    }
                    if (color != null) try self.writer.writeAll("\x1b[0m");
                    position = end - offset;
                }
            }
        }
    }

    pub fn navigate(self: *Presenter, allocator: std.mem.Allocator, action: Navigation) !void {
        std.debug.assert(self.history != null);
        var rows = try self.visibleHistoryRows(allocator);
        defer rows.deinit(allocator);
        const height = self.historyHeight();
        const bottom = rows.items.len -| height;
        std.debug.assert(bottom <= rows.items.len);
        const top = self.view_top orelse bottom;
        self.view_top = switch (action) {
            .up => top -| 3,
            .down => @min(top + 3, bottom),
            .page_up => top -| height,
            .page_down => @min(top + height, bottom),
            .home => 0,
            .end => null,
        };
        if (self.view_top != null and self.view_top.? >= bottom) self.view_top = null;
        std.debug.assert(self.view_top == null or self.view_top.? < bottom);
        try self.drawHistory(allocator);
        try self.updateStatusBar(allocator);
    }

    fn beginTerminalUi(self: *Presenter, allocator: std.mem.Allocator) !void {
        std.debug.assert(!self.terminal_ui);
        if (c.isatty(c.STDOUT_FILENO) != 1) return;
        var window: c.winsize = undefined;
        if (c.ioctl(c.STDOUT_FILENO, c.T.IOCGWINSZ, &window) != 0 or
            window.row < 3 or
            window.col == 0)
        {
            return;
        }
        self.terminal_rows = window.row;
        std.debug.assert(self.terminal_rows >= 3);
        self.history = std.Io.Writer.Allocating.init(allocator);
        self.terminal_ui = true;
        std.debug.assert(self.history != null);
        try self.writer.print(
            "\x1b[?1049h\x1b[?25l\x1b[?1000h\x1b[?1006h\x1b[2J\x1b[H\x1b[1;{d}r\x1b[1;1H",
            .{self.historyHeight()},
        );
        try self.updateStatusBar(allocator);
        try self.beginInputReader(allocator);
        self.stop_status_ticker.store(false, .release);
        self.status_ticker = try std.Thread.spawn(.{}, statusTicker, .{ self, allocator });
    }

    fn updateStatusBar(self: *Presenter, allocator: std.mem.Allocator) !void {
        std.debug.assert(self.loop_id.len > 0);
        std.debug.assert(!self.terminal_ui or self.terminal_rows >= 3);
        if (!self.terminal_ui) return;
        var window: c.winsize = undefined;
        const width_known = c.ioctl(c.STDOUT_FILENO, c.T.IOCGWINSZ, &window) == 0 and
            window.col > 0;
        const columns: usize = if (width_known) window.col else 80;
        std.debug.assert(columns > 0);
        const elapsed_seconds: u64 = self.elapsed_base_seconds + elapsedSince(self);
        const turn_number_text = try std.fmt.allocPrint(allocator, "{d}", .{self.turn_number});
        defer allocator.free(turn_number_text);
        const limit_text = if (self.max_turns) |limit|
            try std.fmt.allocPrint(allocator, "{d}", .{limit})
        else
            "∞";
        defer if (self.max_turns != null) allocator.free(limit_text);
        const elapsed_text = try std.fmt.allocPrint(
            allocator,
            "{d:0>2}:{d:0>2}:{d:0>2}",
            .{
                elapsed_seconds / 3600,
                (elapsed_seconds / 60) % 60,
                elapsed_seconds % 60,
            },
        );
        defer allocator.free(elapsed_text);
        const context_text: []const u8 = if (self.context_mode == .fresh)
            " | [fresh]"
        else if (self.compact_threshold_pct) |threshold|
            if (self.context_window_tokens) |window_tokens| if (window_tokens > 0)
                try std.fmt.allocPrint(
                    allocator,
                    " | ctx {d}%/{d}%",
                    .{
                        @divTrunc(@as(u128, self.latest_input_tokens) * 100, window_tokens),
                        threshold,
                    },
                )
            else
                "" else ""
        else
            "";
        defer if (self.context_mode != .fresh and self.compact_threshold_pct != null and
            self.context_window_tokens != null and self.context_window_tokens.? > 0)
        {
            allocator.free(context_text);
        };
        const turn_timer_text: []const u8 = if (self.turn_timeout_seconds) |limit|
            if (self.turn_started_at) |started|
                if (self.io) |io| blk: {
                    const duration = started.durationTo(std.Io.Clock.awake.now(io));
                    const seconds: u64 = @intCast(@max(
                        @as(i96, 0),
                        @divTrunc(duration.nanoseconds, std.time.ns_per_s),
                    ));
                    break :blk try std.fmt.allocPrint(
                        allocator,
                        " | turn {d:0>2}:{d:0>2}/{d:0>2}:{d:0>2}",
                        .{ seconds / 60, seconds % 60, limit / 60, limit % 60 },
                    );
                } else ""
            else
                ""
        else
            "";
        defer if (self.turn_timeout_seconds != null and
            self.turn_started_at != null and
            self.io != null)
        {
            allocator.free(turn_timer_text);
        };
        var line_buffer: [1024]u8 = undefined;
        const line = try std.fmt.bufPrint(
            &line_buffer,
            " matcha » TURN {s}/{s} | {s} | {s}{s}{s} | ELAPSED {s} | {s} ",
            .{
                turn_number_text,
                limit_text,
                @tagName(self.backend),
                self.model orelse "default",
                context_text,
                if (self.turn_timeout_seconds != null and self.turn_started_at != null)
                    turn_timer_text
                else
                    "",
                elapsed_text,
                if (self.view_top == null) "LIVE" else "SCROLLED (End: live)",
            },
        );
        try self.writer.writeAll("\x1b[?2026h\x1b[s");
        if (self.terminal_rows >= 3) {
            try self.drawActivityRow(allocator, columns);
        }
        var shown_bytes: usize = 0;
        var shown_columns: usize = 0;
        while (shown_bytes < line.len and shown_columns < columns) : (shown_columns += 1) {
            const char_bytes = std.unicode.utf8ByteSequenceLength(line[shown_bytes]) catch 1;
            shown_bytes += @min(char_bytes, line.len - shown_bytes);
        }
        const shown = line[0..shown_bytes];
        std.debug.assert(shown.len <= line.len);
        try self.writer.print(
            "\x1b[{d};1H\x1b[0;38;2;0;0;0;48;2;144;238;144m",
            .{self.terminal_rows},
        );
        try self.writer.writeAll(shown);
        for (shown_columns..columns) |_| try self.writer.writeByte(' ');
        try self.writer.writeAll("\x1b[0m\x1b[u\x1b[?2026l");
        try self.writer.flush();
    }

    fn drawActivityRow(self: *Presenter, allocator: std.mem.Allocator, columns: usize) !void {
        std.debug.assert(columns > 0);
        std.debug.assert(self.terminal_rows >= 2);
        const prefix = self.activity.glyph(self.spinner_frame);
        const label = self.activity.label();
        std.debug.assert(label.len > 0);
        std.debug.assert(prefix.len > 0);
        try self.writer.print("\x1b[{d};1H\x1b[2K{s} {s} {s}\x1b[0m", .{
            self.terminal_rows - 1,
            self.activity.escape(),
            prefix,
            label,
        });
        const detail = self.activity_detail orelse return;
        if (detail.len == 0) return;
        var used_columns: usize = 3 + utf8Columns(label);
        std.debug.assert(used_columns >= 3);
        if (used_columns + 3 >= columns) return;
        var detail_writer: std.Io.Writer.Allocating = .init(allocator);
        defer detail_writer.deinit();
        try detail_writer.writer.writeAll(" — ");
        try writeOneLine(&detail_writer.writer, detail, 160);
        const detail_line = detail_writer.written();
        var detail_bytes: usize = 0;
        while (detail_bytes < detail_line.len and used_columns < columns) {
            const seq_len = std.unicode.utf8ByteSequenceLength(
                detail_line[detail_bytes],
            ) catch 1;
            detail_bytes += @min(seq_len, detail_line.len - detail_bytes);
            used_columns += 1;
        }
        try self.writer.writeAll("\x1b[38;2;130;148;135m");
        try self.writer.writeAll(detail_line[0..detail_bytes]);
        try self.writer.writeAll("\x1b[0m");
    }

    fn endTerminalUi(self: *Presenter, allocator: std.mem.Allocator) !void {
        if (!self.terminal_ui) return;
        self.stopStatusTicker();
        self.stopInputReader();
        self.terminal_ui = false;
        std.debug.assert(self.status_ticker == null);
        std.debug.assert(self.input_reader == null);
        std.debug.assert(!self.terminal_ui);
        try self.writer.writeAll("\x1b[?2026l\x1b[?25h\x1b[?1000l\x1b[?1006l\x1b[r\x1b[?1049l");
        try self.flush(allocator);
    }

    fn beginInputReader(self: *Presenter, allocator: std.mem.Allocator) !void {
        std.debug.assert(!self.stdin_raw);
        std.debug.assert(self.input_reader == null);
        if (c.isatty(c.STDIN_FILENO) != 1) return;
        std.debug.assert(self.io != null);
        if (c.tcgetattr(c.STDIN_FILENO, &self.original_stdin_termios) != 0) {
            return error.TerminalSetupFailed;
        }
        var raw = self.original_stdin_termios;
        raw.lflag.ICANON = false;
        raw.lflag.ECHO = false;
        raw.cc[@backingInt(c.V.MIN)] = 0;
        raw.cc[@backingInt(c.V.TIME)] = 0;
        if (c.tcsetattr(c.STDIN_FILENO, .NOW, &raw) != 0) return error.TerminalSetupFailed;
        self.stdin_raw = true;
        self.stop_input_reader.store(false, .release);
        self.input_reader = try std.Thread.spawn(.{}, inputReader, .{ self, allocator });
        std.debug.assert(!self.stop_input_reader.load(.acquire));
    }

    fn stopInputReader(self: *Presenter) void {
        self.stop_input_reader.store(true, .release);
        std.debug.assert(self.stop_input_reader.load(.acquire));
        if (self.input_reader) |thread| {
            thread.join();
            self.input_reader = null;
        }
        if (self.stdin_raw) {
            _ = c.tcsetattr(c.STDIN_FILENO, .NOW, &self.original_stdin_termios);
            self.stdin_raw = false;
        }
        std.debug.assert(self.input_reader == null);
        std.debug.assert(!self.stdin_raw);
    }

    fn lockOutput(self: *Presenter) !void {
        std.debug.assert(self.loop_id.len > 0);
        if (self.io) |io| try self.output_mutex.lock(io);
    }

    fn unlockOutput(self: *Presenter) void {
        std.debug.assert(self.loop_id.len > 0);
        if (self.io) |io| self.output_mutex.unlock(io);
    }

    fn stopStatusTicker(self: *Presenter) void {
        self.stop_status_ticker.store(true, .release);
        std.debug.assert(self.stop_status_ticker.load(.acquire));
        if (self.status_ticker) |thread| {
            thread.join();
            self.status_ticker = null;
        }
        std.debug.assert(self.status_ticker == null);
    }
};

fn statusTicker(presenter: *Presenter, allocator: std.mem.Allocator) void {
    const io = presenter.io orelse return;
    std.debug.assert(presenter.loop_id.len > 0);
    std.debug.assert(presenter.io != null);
    while (!presenter.stop_status_ticker.load(.acquire)) {
        io.sleep(.{ .nanoseconds = 100 * std.time.ns_per_ms }, .awake) catch return;
        if (presenter.stop_status_ticker.load(.acquire)) return;
        presenter.output_mutex.lockUncancelable(io);
        if (!presenter.stop_status_ticker.load(.acquire)) {
            presenter.spinner_frame +%= 1;
            presenter.updateStatusBar(allocator) catch {};
        }
        presenter.output_mutex.unlock(io);
    }
}

pub const Navigation = enum { up, down, page_up, page_down, home, end };

pub fn navigation(sequence: []const u8) ?Navigation {
    if (std.mem.eql(u8, sequence, "[A")) return .up;
    if (std.mem.eql(u8, sequence, "[B")) return .down;
    if (std.mem.eql(u8, sequence, "[5~")) return .page_up;
    if (std.mem.eql(u8, sequence, "[6~")) return .page_down;
    if (std.mem.eql(u8, sequence, "[H") or std.mem.eql(u8, sequence, "[1~")) return .home;
    if (std.mem.eql(u8, sequence, "[F") or std.mem.eql(u8, sequence, "[4~")) return .end;
    if (std.mem.startsWith(u8, sequence, "[<") and std.mem.endsWith(u8, sequence, "M")) {
        const end = std.mem.indexOfScalar(u8, sequence, ';') orelse return null;
        std.debug.assert(end < sequence.len);
        const button = std.fmt.parseInt(u16, sequence[2..end], 10) catch return null;
        if (button & 0b11000011 == 64) return .up;
        if (button & 0b11000011 == 65) return .down;
    }
    return null;
}

pub fn historyRows(
    allocator: std.mem.Allocator,
    text: []const u8,
    width: usize,
) !std.ArrayList([]const u8) {
    var rows: std.ArrayList([]const u8) = .empty;
    errdefer rows.deinit(allocator);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var consumed: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0 and consumed == text.len) break;
        consumed += line.len + 1;
        if (line.len == 0) try rows.append(allocator, line);
        var remaining = line;
        while (remaining.len > 0) {
            var count = @min(remaining.len, @max(width, 4));
            while (count < remaining.len and remaining[count] & 0xc0 == 0x80) count -= 1;
            std.debug.assert(count <= remaining.len);
            std.debug.assert(count <= @max(width, 4));
            std.debug.assert(count > 0);
            try rows.append(allocator, remaining[0..count]);
            remaining = remaining[count..];
        }
    }
    std.debug.assert(consumed <= text.len + 1);
    std.debug.assert(rows.items.len <= rows.capacity);
    return rows;
}

fn inputReader(presenter: *Presenter, allocator: std.mem.Allocator) void {
    const io = presenter.io orelse return;
    std.debug.assert(presenter.loop_id.len > 0);
    std.debug.assert(presenter.io != null);
    var sequence: [64]u8 = undefined;
    var length: usize = 0;
    var escape = false;
    while (!presenter.stop_input_reader.load(.acquire)) {
        var poll_fd = c.pollfd{ .fd = c.STDIN_FILENO, .events = c.POLL.IN, .revents = 0 };
        const ready = c.poll((&poll_fd)[0..1], 1, 100);
        if (ready <= 0 or (poll_fd.revents & c.POLL.IN) == 0) continue;
        var byte: u8 = 0;
        if (c.read(c.STDIN_FILENO, (&byte)[0..1], 1) != 1) continue;
        if (byte == 27) {
            escape = true;
            length = 0;
            continue;
        }
        if (!escape) continue;
        if (length == sequence.len) {
            escape = false;
            continue;
        }
        sequence[length] = byte;
        length += 1;
        std.debug.assert(length <= sequence.len);
        if (length < 2 or byte < 0x40 or byte > 0x7e) continue;
        escape = false;
        const action = navigation(sequence[0..length]) orelse continue;
        presenter.output_mutex.lockUncancelable(io);
        if (!presenter.stop_input_reader.load(.acquire)) {
            presenter.navigate(allocator, action) catch {};
        }
        presenter.output_mutex.unlock(io);
    }
}

fn isCommand(name: []const u8) bool {
    const commands = [_][]const u8{
        "command_execution",
        "Execute",
        "Bash",
        "exec_command",
        "run_command",
        "run_shell_command",
        "shell",
        "terminal",
    };
    for (commands) |candidate| {
        std.debug.assert(candidate.len > 0);
        if (std.ascii.eqlIgnoreCase(name, candidate)) return true;
    }
    std.debug.assert(commands.len > 0);
    return false;
}

pub fn stripShellWrapper(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const space = std.mem.indexOfScalar(u8, trimmed, ' ') orelse return trimmed;
    std.debug.assert(space < trimmed.len);
    const program = std.fs.path.basename(trimmed[0..space]);
    std.debug.assert(program.len <= space);
    std.debug.assert(program.len <= trimmed.len);
    const shells = [_][]const u8{ "sh", "bash", "zsh", "dash", "fish", "ksh" };
    var is_shell = false;
    for (shells) |shell| {
        if (std.mem.eql(u8, program, shell)) is_shell = true;
    }
    if (!is_shell) return trimmed;
    var rest = std.mem.trimStart(u8, trimmed[space..], " ");
    var saw_command_flag = false;
    while (rest.len > 0 and rest[0] == '-') {
        const end = std.mem.indexOfScalar(u8, rest, ' ') orelse return trimmed;
        if (std.mem.indexOfScalar(u8, rest[1..end], 'c') != null) saw_command_flag = true;
        rest = std.mem.trimStart(u8, rest[end..], " ");
    }
    if (!saw_command_flag or rest.len == 0) return trimmed;
    std.debug.assert(rest.len <= trimmed.len);
    if (rest.len >= 2 and (rest[0] == '"' or rest[0] == '\'') and rest[rest.len - 1] == rest[0]) {
        return rest[1 .. rest.len - 1];
    }
    return rest;
}

pub fn classifyToolActivity(name: []const u8) ActivityState {
    if (isCommand(name)) return .running_command;
    const readers = [_][]const u8{
        "read",
        "read_file",
        "view_file",
        "cat",
        "open_file",
        "list_dir",
        "ls",
    };
    std.debug.assert(readers.len > 0);
    for (readers) |candidate| {
        if (std.ascii.eqlIgnoreCase(name, candidate)) return .reading_files;
    }
    const editors = [_][]const u8{
        "edit",
        "edit_file",
        "write",
        "write_file",
        "apply_patch",
        "patch",
        "file_change",
        "create_file",
        "replace_file_content",
        "multi_replace_file_content",
    };
    std.debug.assert(editors.len > 0);
    for (editors) |candidate| {
        if (std.ascii.eqlIgnoreCase(name, candidate)) return .editing_files;
    }
    const searchers = [_][]const u8{
        "grep",
        " grep_search",
        "rg",
        "search",
        "find",
        "find_by_name",
        "glob",
        "web_search",
        "search_web",
    };
    std.debug.assert(searchers.len > 0);
    for (searchers) |candidate| {
        if (std.ascii.eqlIgnoreCase(name, std.mem.trim(u8, candidate, " "))) return .searching;
    }
    return .running_tool;
}

fn terminalColumns() usize {
    if (c.isatty(c.STDOUT_FILENO) != 1) return 80;
    var window: c.winsize = undefined;
    if (c.ioctl(c.STDOUT_FILENO, c.T.IOCGWINSZ, &window) != 0 or window.col == 0) return 80;
    std.debug.assert(window.col > 0);
    return window.col;
}

fn writeOneLine(writer: *std.Io.Writer, text: []const u8, limit: usize) !void {
    std.debug.assert(limit > 0);
    const clipped = truncateUtf8(text, limit);
    std.debug.assert(clipped.len <= text.len);
    std.debug.assert(clipped.len <= limit);
    for (clipped) |byte| {
        try writer.writeByte(if (byte == '\n' or byte == '\r' or byte == '\t') ' ' else byte);
    }
    if (clipped.len < text.len) try writer.writeAll("…");
}

fn truncateUtf8(text: []const u8, limit: usize) []const u8 {
    if (text.len <= limit) return text;
    std.debug.assert(text.len > limit);
    var end = limit;
    while (end > 0 and end < text.len and (text[end] & 0xc0) == 0x80) : (end -= 1) {}
    std.debug.assert(end <= limit);
    std.debug.assert(end <= text.len);
    return text[0..end];
}

fn utf8Columns(text: []const u8) usize {
    var index: usize = 0;
    var count: usize = 0;
    while (index < text.len) : (count += 1) {
        std.debug.assert(index < text.len);
        const char_bytes = std.unicode.utf8ByteSequenceLength(text[index]) catch 1;
        index += @min(char_bytes, text.len - index);
    }
    std.debug.assert(count <= text.len);
    std.debug.assert(index == text.len);
    return count;
}

pub fn readStream(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    backend: BackendKind,
    accumulator: *TurnAccumulator,
    context: ?*anyopaque,
    handler: EventHandler,
) anyerror!void {
    return readStreamRaw(allocator, reader, backend, accumulator, context, handler, null, null);
}

pub fn readStreamRaw(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    backend: BackendKind,
    accumulator: *TurnAccumulator,
    context: ?*anyopaque,
    handler: EventHandler,
    raw_context: ?*anyopaque,
    raw_handler: ?RawHandler,
) anyerror!void {
    if (raw_handler) |raw| {
        return readStreamBounded(
            allocator,
            reader,
            backend,
            accumulator,
            context,
            handler,
            raw_context,
            raw,
        );
    }
    var line_arena = std.heap.ArenaAllocator.init(allocator);
    defer line_arena.deinit();

    while (true) {
        _ = line_arena.reset(.retain_capacity);
        var line_writer = std.Io.Writer.Allocating.init(line_arena.allocator());
        const line_result = reader.streamDelimiter(&line_writer.writer, '\n');
        const at_eof = if (line_result) |_| false else |err| switch (err) {
            error.EndOfStream => true,
            error.ReadFailed, error.WriteFailed => return err,
        };
        if (!at_eof) {
            const delimiter = reader.takeByte() catch |err| switch (err) {
                error.EndOfStream => return error.ReadFailed,
                else => |e| return e,
            };
            if (delimiter != '\n') return error.ReadFailed;
        }

        const line = std.mem.trimEnd(u8, line_writer.written(), "\r");
        std.debug.assert(line.len <= line_writer.written().len);
        if (at_eof and line.len == 0) return;
        std.debug.assert(!at_eof or line.len > 0);
        if (raw_handler) |raw| {
            const bytes = line_writer.written();
            try raw(raw_context, bytes);
            if (!at_eof) try raw(raw_context, "\n");
        }
        try processLine(
            allocator,
            line_arena.allocator(),
            line,
            backend,
            accumulator,
            context,
            handler,
        );
        if (at_eof) return;
    }
}

fn readStreamBounded(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    backend: BackendKind,
    accumulator: *TurnAccumulator,
    context: ?*anyopaque,
    handler: EventHandler,
    raw_context: ?*anyopaque,
    raw: RawHandler,
) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var line: [64 * 1024]u8 = undefined;
    var raw_bytes: [3072]u8 = undefined;
    var line_len: usize = 0;
    var raw_len: usize = 0;
    var oversized = false;
    while (true) {
        std.debug.assert(raw_len < raw_bytes.len);
        std.debug.assert(line_len <= line.len);
        const byte = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        raw_bytes[raw_len] = byte;
        raw_len += 1;
        if (raw_len == raw_bytes.len) {
            try raw(raw_context, &raw_bytes);
            raw_len = 0;
        }
        if (byte == '\n') {
            if (!oversized) {
                _ = arena.reset(.retain_capacity);
                const trimmed = std.mem.trimEnd(u8, line[0..line_len], "\r");
                try processLine(
                    allocator,
                    arena.allocator(),
                    trimmed,
                    backend,
                    accumulator,
                    context,
                    handler,
                );
            }
            line_len = 0;
            oversized = false;
        } else if (!oversized) {
            if (line_len == line.len) {
                oversized = true;
            } else {
                line[line_len] = byte;
                line_len += 1;
            }
        }
    }
    if (raw_len > 0) try raw(raw_context, raw_bytes[0..raw_len]);
    if (!oversized and line_len > 0) {
        _ = arena.reset(.retain_capacity);
        const trimmed = std.mem.trimEnd(u8, line[0..line_len], "\r");
        try processLine(
            allocator,
            arena.allocator(),
            trimmed,
            backend,
            accumulator,
            context,
            handler,
        );
    }
}

fn processLine(
    accumulator_allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    line: []const u8,
    backend: BackendKind,
    accumulator: *TurnAccumulator,
    context: ?*anyopaque,
    handler: EventHandler,
) std.mem.Allocator.Error!void {
    std.debug.assert(std.mem.indexOfScalar(u8, line, '\n') == null);
    std.debug.assert(line.len == 0 or line[line.len - 1] != '\r');
    if (line.len == 0) {
        handler(context, .ignored);
        return;
    }
    var parsed = std.json.parseFromSlice(
        std.json.Value,
        arena,
        line,
        .{ .allocate = .alloc_always },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            handler(context, .ignored);
            return;
        },
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        handler(context, .ignored);
        return;
    }
    std.debug.assert(parsed.value == .object);

    var emitted = false;
    if (findSessionId(parsed.value)) |session_id| {
        const changed = accumulator.session_id == null or
            !std.mem.eql(u8, accumulator.session_id.?, session_id);
        if (changed) {
            const owned = try accumulator_allocator.dupe(u8, session_id);
            if (accumulator.session_id) |old| accumulator_allocator.free(old);
            accumulator.session_id = owned;
            handler(context, .{ .session_id = session_id });
            emitted = true;
        }
    }

    try dispatchBackend(
        accumulator_allocator,
        parsed.value,
        backend,
        accumulator,
        context,
        handler,
        &emitted,
    );
    if (!emitted) handler(context, .ignored);
}

fn dispatchBackend(
    allocator: std.mem.Allocator,
    root: std.json.Value,
    backend: BackendKind,
    accumulator: *TurnAccumulator,
    context: ?*anyopaque,
    handler: EventHandler,
    emitted: *bool,
) std.mem.Allocator.Error!void {
    std.debug.assert(root == .object);
    switch (backend) {
        .codex => try processCodex(allocator, root, accumulator, context, handler, emitted),
        .droid => try processDroid(allocator, root, accumulator, context, handler, emitted),
        .agy => try processAgy(allocator, root, accumulator, context, handler, emitted),
    }
}

fn processCodex(
    allocator: std.mem.Allocator,
    root: std.json.Value,
    accumulator: *TurnAccumulator,
    context: ?*anyopaque,
    handler: EventHandler,
    emitted: *bool,
) std.mem.Allocator.Error!void {
    std.debug.assert(root == .object);
    const kind = stringField(root, "type") orelse return;
    if (std.mem.eql(u8, kind, "thread.started")) return;
    if (std.mem.startsWith(u8, kind, "item.")) {
        const item = field(root, "item") orelse return;
        const item_type = stringField(item, "type") orelse "";
        if (std.mem.eql(u8, item_type, "reasoning")) {
            handler(context, .thinking);
            emitted.* = true;
        } else if (std.mem.eql(u8, item_type, "agent_message")) {
            if (std.mem.eql(u8, kind, "item.completed")) {
                if (stringField(item, "text")) |text| {
                    try emitAssistant(
                        allocator,
                        accumulator,
                        text,
                        false,
                        context,
                        handler,
                        emitted,
                    );
                }
            }
        } else if (std.mem.eql(u8, item_type, "error")) {
            const message = stringField(item, "message") orelse "Codex item failed";
            accumulator.had_error = true;
            handler(context, .{ .error_message = message });
            emitted.* = true;
        } else if (isCodexTool(item_type)) {
            const name = stringField(item, "tool_name") orelse item_type;
            const detail = stringField(item, "command") orelse
                stringField(item, "title") orelse
                stringField(item, "path") orelse
                stringField(item, "query") orelse "";
            handler(context, .{ .tool_call = .{
                .name = name,
                .detail = detail,
                .id = stringField(item, "id"),
            } });
            emitted.* = true;
        }
        return;
    }
    if (std.mem.eql(u8, kind, "turn.completed")) {
        if (field(root, "usage")) |usage_value| {
            emitUsage(usage_value, accumulator, context, handler, emitted);
        }
        return;
    }
    if (std.mem.eql(u8, kind, "turn.failed") or std.mem.eql(u8, kind, "error")) {
        const error_value = field(root, "error") orelse root;
        const message = stringField(error_value, "message") orelse "Codex turn failed";
        accumulator.had_error = true;
        handler(context, .{ .error_message = message });
        emitted.* = true;
    }
}

fn processDroid(
    allocator: std.mem.Allocator,
    root: std.json.Value,
    accumulator: *TurnAccumulator,
    context: ?*anyopaque,
    handler: EventHandler,
    emitted: *bool,
) std.mem.Allocator.Error!void {
    std.debug.assert(root == .object);
    const kind = stringField(root, "type") orelse return;
    if (std.mem.eql(u8, kind, "system")) return;
    if (std.mem.eql(u8, kind, "thinking") or std.mem.eql(u8, kind, "reasoning")) {
        handler(context, .thinking);
        emitted.* = true;
        return;
    }

    const is_tool_event = std.mem.eql(u8, kind, "tool_call") or
        std.mem.eql(u8, kind, "tool_use") or
        std.mem.eql(u8, kind, "tool_result");
    if (is_tool_event) {
        emitToolFromObject(root, context, handler, emitted);
        return;
    }
    if (std.mem.eql(u8, kind, "assistant") or std.mem.eql(u8, kind, "message")) {
        const message = field(root, "message") orelse root;
        if (stringField(message, "role") orelse stringField(root, "role")) |role| {
            if (!std.mem.eql(u8, role, "assistant")) return;
        }
        try emitMessageContent(allocator, message, accumulator, context, handler, emitted, false);
        return;
    }
    if (std.mem.eql(u8, kind, "error")) {
        const message = stringField(root, "message") orelse "Droid turn failed";
        accumulator.had_error = true;
        handler(context, .{ .error_message = message });
        emitted.* = true;
        return;
    }
    if (std.mem.eql(u8, kind, "completion") or std.mem.eql(u8, kind, "result")) {
        const result = field(root, "result") orelse root;
        if (stringValue(result)) |text| {
            try emitAssistant(allocator, accumulator, text, false, context, handler, emitted);
        } else if (stringField(result, "response") orelse stringField(result, "finalText")) |text| {
            try emitAssistant(allocator, accumulator, text, false, context, handler, emitted);
        }
        if (field(root, "usage") orelse field(result, "usage")) |usage_value| {
            emitUsage(usage_value, accumulator, context, handler, emitted);
        }
        const is_error = boolField(root, "is_error") orelse
            boolField(result, "is_error") orelse false;
        if (is_error) {
            const error_value = field(result, "error") orelse field(root, "error");
            const message = stringValue(error_value orelse .null) orelse
                stringField(error_value orelse .null, "message") orelse
                stringValue(result) orelse "Droid turn failed";
            accumulator.had_error = true;
            handler(context, .{ .error_message = message });
            emitted.* = true;
        }
        return;
    }
    if (std.mem.eql(u8, kind, "usage")) {
        emitUsage(field(root, "usage") orelse root, accumulator, context, handler, emitted);
    }
}

fn processAgy(
    allocator: std.mem.Allocator,
    root: std.json.Value,
    accumulator: *TurnAccumulator,
    context: ?*anyopaque,
    handler: EventHandler,
    emitted: *bool,
) std.mem.Allocator.Error!void {
    std.debug.assert(root == .object);
    const kind = stringField(root, "event") orelse stringField(root, "type") orelse return;
    if (std.mem.eql(u8, kind, "init") or std.mem.eql(u8, kind, "heartbeat")) return;
    if (std.mem.eql(u8, kind, "step_update")) {
        const step = field(root, "step_update") orelse root;
        const step_type = stringField(step, "step_type") orelse "";
        if (std.mem.eql(u8, step_type, "thinking") or std.mem.eql(u8, step_type, "reasoning")) {
            handler(context, .thinking);
            emitted.* = true;
            return;
        }
        if (std.mem.eql(u8, step_type, "tool") or field(step, "tool_info") != null) {
            const info = field(step, "tool_info") orelse step;
            const name = stringField(info, "name") orelse
                stringField(info, "tool_name") orelse "tool";
            const detail = stringField(info, "description") orelse
                stringField(info, "command") orelse
                stringField(info, "path") orelse
                stringField(info, "file_path") orelse "";
            handler(context, .{ .tool_call = .{ .name = name, .detail = detail } });
            emitted.* = true;
        }
        if (std.mem.eql(u8, step_type, "agent_response")) {
            if (stringField(step, "text_delta")) |text| {
                try emitAssistant(allocator, accumulator, text, true, context, handler, emitted);
            } else if (stringField(step, "text")) |text| {
                try emitAssistant(allocator, accumulator, text, false, context, handler, emitted);
            }
        }
        return;
    }
    if (std.mem.eql(u8, kind, "result")) {
        const result = field(root, "result") orelse root;
        if (stringField(result, "response")) |text| {
            try emitAssistant(allocator, accumulator, text, false, context, handler, emitted);
        }
        if (field(result, "usage")) |usage_value| {
            emitUsage(usage_value, accumulator, context, handler, emitted);
        }
        const status = stringField(result, "status") orelse "";
        if (std.mem.eql(u8, status, "ERROR") or field(result, "error") != null) {
            const error_value = field(result, "error");
            const message = stringValue(error_value orelse .null) orelse
                stringField(error_value orelse .null, "message") orelse "Antigravity turn failed";
            accumulator.had_error = true;
            handler(context, .{ .error_message = message });
            emitted.* = true;
        }
        return;
    }
    if (std.mem.eql(u8, kind, "usage")) {
        emitUsage(field(root, "usage") orelse root, accumulator, context, handler, emitted);
    }
}

fn emitAssistant(
    allocator: std.mem.Allocator,
    accumulator: *TurnAccumulator,
    text: []const u8,
    append: bool,
    context: ?*anyopaque,
    handler: EventHandler,
    emitted: *bool,
) std.mem.Allocator.Error!void {
    if (append and accumulator.last_assistant_message != null) {
        const old = accumulator.last_assistant_message.?;
        const joined_len = std.math.add(usize, old.len, text.len) catch return error.OutOfMemory;
        const joined = try allocator.alloc(u8, joined_len);
        @memcpy(joined[0..old.len], old);
        @memcpy(joined[old.len..], text);
        allocator.free(old);
        accumulator.last_assistant_message = joined;
        std.debug.assert(accumulator.last_assistant_message.?.len == joined_len);
    } else {
        const owned = try allocator.dupe(u8, text);
        if (accumulator.last_assistant_message) |old| allocator.free(old);
        accumulator.last_assistant_message = owned;
    }
    std.debug.assert(accumulator.last_assistant_message != null);
    std.debug.assert(text.len <= accumulator.last_assistant_message.?.len);
    handler(context, .{ .assistant_text = text });
    emitted.* = true;
}

fn emitUsage(
    value: std.json.Value,
    accumulator: *TurnAccumulator,
    context: ?*anyopaque,
    handler: EventHandler,
    emitted: *bool,
) void {
    const reported_input = numberField(value, "input_tokens") orelse
        numberField(value, "inputTokens") orelse
        numberField(value, "prompt_tokens");
    const input = reported_input orelse 0;
    const output = numberField(value, "output_tokens") orelse
        numberField(value, "outputTokens") orelse
        numberField(value, "completion_tokens") orelse 0;
    const total = numberField(value, "total_tokens") orelse
        numberField(value, "totalTokens") orelse
        input +| output;
    if (input == 0 and output == 0 and total == 0) return;
    if (reported_input) |tokens| {
        accumulator.last_input_tokens = tokens;
    } else if (accumulator.last_input_tokens == 0) {
        accumulator.last_input_tokens = total;
    }
    accumulator.tokens_used = @max(accumulator.tokens_used, total);
    std.debug.assert(accumulator.tokens_used >= total);
    handler(context, .{ .token_usage = .{
        .input_tokens = input,
        .input_tokens_present = reported_input != null,
        .output_tokens = output,
        .total_tokens = total,
    } });
    emitted.* = true;
}

fn emitToolFromObject(
    value: std.json.Value,
    context: ?*anyopaque,
    handler: EventHandler,
    emitted: *bool,
) void {
    const name = stringField(value, "tool_name") orelse
        stringField(value, "toolName") orelse
        stringField(value, "name") orelse
        stringField(value, "tool") orelse "tool";
    const input = field(value, "input") orelse field(value, "arguments") orelse .null;
    const detail = stringField(value, "command") orelse
        stringField(input, "command") orelse
        stringField(value, "description") orelse
        stringField(input, "file_path") orelse
        stringField(input, "path") orelse
        stringField(input, "query") orelse
        stringField(input, "pattern") orelse "";
    const id = stringField(value, "tool_use_id") orelse stringField(value, "id");
    handler(context, .{ .tool_call = .{ .name = name, .detail = detail, .id = id } });
    emitted.* = true;
}

fn emitMessageContent(
    allocator: std.mem.Allocator,
    message: std.json.Value,
    accumulator: *TurnAccumulator,
    context: ?*anyopaque,
    handler: EventHandler,
    emitted: *bool,
    append: bool,
) std.mem.Allocator.Error!void {
    if (stringValue(message)) |text| {
        try emitAssistant(allocator, accumulator, text, append, context, handler, emitted);
        return;
    }
    if (stringField(message, "text")) |text| {
        try emitAssistant(allocator, accumulator, text, append, context, handler, emitted);
    }
    const content = field(message, "content") orelse return;
    if (content == .array) {
        for (content.array.items) |part| {
            const part_type = stringField(part, "type") orelse "";
            const is_tool = std.mem.eql(u8, part_type, "tool_use") or
                std.mem.eql(u8, part_type, "tool_call");
            if (is_tool) {
                emitToolFromObject(part, context, handler, emitted);
            } else if (std.mem.eql(u8, part_type, "text")) {
                if (stringField(part, "text")) |text| {
                    try emitAssistant(
                        allocator,
                        accumulator,
                        text,
                        append,
                        context,
                        handler,
                        emitted,
                    );
                }
            }
        }
    } else if (stringValue(content)) |text| {
        try emitAssistant(allocator, accumulator, text, append, context, handler, emitted);
    }
}

fn findSessionId(root: std.json.Value) ?[]const u8 {
    const keys = [_][]const u8{
        "thread_id",
        "session_id",
        "sessionId",
        "conversation_id",
        "conversationId",
    };
    std.debug.assert(keys.len == 5);
    if (stringFieldAny(root, &keys)) |id| return id;
    const nested_keys = [_][]const u8{ "system", "step_update", "result" };
    std.debug.assert(nested_keys.len == 3);
    for (nested_keys) |key| if (field(root, key)) |nested| {
        if (stringFieldAny(nested, &keys)) |id| return id;
    };
    return null;
}

fn isCodexTool(item_type: []const u8) bool {
    return std.mem.eql(u8, item_type, "command_execution") or
        std.mem.eql(u8, item_type, "mcp_tool_call") or
        std.mem.eql(u8, item_type, "collab_tool_call") or
        std.mem.eql(u8, item_type, "file_change") or
        std.mem.eql(u8, item_type, "web_search") or
        std.mem.eql(u8, item_type, "tool_call");
}

fn field(value: std.json.Value, key: []const u8) ?std.json.Value {
    std.debug.assert(key.len > 0);
    if (value != .object) return null;
    return value.object.get(key);
}

fn stringValue(value: std.json.Value) ?[]const u8 {
    return if (value == .string) value.string else null;
}

fn stringField(value: std.json.Value, key: []const u8) ?[]const u8 {
    std.debug.assert(key.len > 0);
    const found = field(value, key) orelse return null;
    return stringValue(found);
}

fn stringFieldAny(value: std.json.Value, keys: []const []const u8) ?[]const u8 {
    std.debug.assert(keys.len > 0);
    for (keys) |key| if (stringField(value, key)) |result| return result;
    return null;
}

fn numberField(value: std.json.Value, key: []const u8) ?u64 {
    const found = field(value, key) orelse return null;
    return switch (found) {
        .integer => |number| if (number >= 0) @as(u64, @intCast(number)) else null,
        .number_string => |text| std.fmt.parseInt(u64, text, 10) catch null,
        else => null,
    };
}

fn boolField(value: std.json.Value, key: []const u8) ?bool {
    const found = field(value, key) orelse return null;
    return if (found == .bool) found.bool else null;
}

fn elapsedSince(presenter: *Presenter) u64 {
    const io = presenter.io orelse return 0;
    const started = presenter.status_started_at orelse return 0;
    std.debug.assert(presenter.io != null);
    std.debug.assert(presenter.status_started_at != null);
    const elapsed = started.durationTo(std.Io.Clock.awake.now(io));
    const seconds = @divTrunc(elapsed.nanoseconds, std.time.ns_per_s);
    return @intCast(@max(@as(i96, 0), seconds));
}
