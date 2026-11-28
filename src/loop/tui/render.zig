const std = @import("std");
const c = std.c;
const form_mod = @import("form.zig");
const FormState = form_mod.FormState;
const FormAction = form_mod.FormAction;
pub const Action = FormAction;

pub const SaveCallback = *const fn (
    ?*anyopaque,
    @import("../loop_options.zig").RunOptions,
) anyerror!void;

pub const escape_poll_ms: c_int = 80;

pub fn renderFrame(
    allocator: std.mem.Allocator,
    form: *const FormState,
    cols: usize,
    rows: usize,
    out_writer: *std.Io.Writer,
) !void {
    std.debug.assert(cols > 0);
    std.debug.assert(rows > 0);
    var frame: std.Io.Writer.Allocating = .init(allocator);
    defer frame.deinit();
    const writer = &frame.writer;
    try writer.writeAll("\x1b[H\x1b[2J");
    const width = cols -| 1;
    _ = try writeTruncated(writer, switch (form.view) {
        .main => "matcha loop",
        .verifier => "matcha loop > Verifier",
        .advanced => "matcha loop > Advanced",
        .picker => "matcha loop > Model",
        .text_input => "matcha loop > Edit",
    }, width);
    try writer.writeByte('\n');

    const message = form.error_message orelse form.toast_message;
    const visible = rows -| (if (message != null) @as(usize, 3) else 2);
    const focus = switch (form.view) {
        .picker => form.picker_cursor,
        .text_input => 0,
        else => form.cursor,
    };
    const first = (focus + 1) -| visible;
    const end = @min(form.rowCount(), first + visible);
    if (form.view == .text_input and visible > 0) {
        try writeInput(writer, form, width);
    } else {
        for (first..@max(first, end)) |index| {
            try writeRow(writer, form, index, focus, width);
        }
    }
    if (rows >= 3) {
        if (message) |value| {
            try writer.writeAll(if (form.error_message != null) "\x1b[31m" else "\x1b[2m");
            _ = try writeTruncated(writer, value, width);
            try writer.writeAll("\x1b[0m\n");
        }
    }
    if (rows >= 2) {
        const footer = switch (form.view) {
            .text_input => "Left/Right move  Enter apply  Esc back",
            .picker => "Up/Down move  Enter select  Esc back",
            .advanced, .verifier => "Up/Down move  Enter edit  Esc back",
            .main => switch (form.mode) {
                .launch => "↑/↓ move  ←/→/Enter edit  s save  r/Enter start  " ++
                    "Esc cancel",
                .@"resume" => "↑/↓ move  ←/→/Enter edit  r resume  Esc cancel",
                .defaults_only => "↑/↓ move  ←/→/Enter edit  s save  Esc cancel",
            },
        };
        _ = try writeTruncated(writer, footer, width);
        try writer.writeByte('\n');
    }
    try out_writer.writeAll(frame.written());
}

fn writeRow(
    writer: *std.Io.Writer,
    form: *const FormState,
    index: usize,
    focus: usize,
    width: usize,
) !void {
    const selected = index == focus;
    const dimmed = isDimmed(form, index);
    if (selected) try writer.writeAll("\x1b[7m");
    if (dimmed) try writer.writeAll("\x1b[2m");
    var scratch: [64]u8 = undefined;
    const row = rowText(form, index, &scratch);
    const prefix = try writeTruncated(writer, if (selected) "> " else "  ", width);
    const badge = " [.matcha.json]";
    const show_badge = row.overridden and width >= 38;
    const content = width -| prefix -| (if (show_badge) badge.len else 0);
    const label_width = @min(22, if (row.value.len == 0) content else content / 2);
    const label = try writeTruncated(writer, row.label, label_width);
    if (row.value.len > 0 and content > label_width + 2) {
        try writer.splatByteAll(' ', label_width + 2 - label);
        _ = try writeTruncated(writer, row.value, content - label_width - 2);
    }
    if (show_badge) {
        try writer.writeAll("\x1b[2m");
        try writer.writeAll(badge);
    }
    if (show_badge or dimmed or selected) try writer.writeAll("\x1b[0m");
    try writer.writeByte('\n');
}

fn writeInput(writer: *std.Io.Writer, form: *const FormState, width: usize) !void {
    std.debug.assert(form.edit_cursor <= form.edit_len);
    const prefix = try writeTruncated(writer, "> ", width);
    const available = width - prefix;
    const split = form.edit_cursor;
    var first = split -| (available -| 2) / 2;
    while (first < split and form.edit_buffer[first] & 0xc0 == 0x80) first += 1;
    const before = try writeTruncated(writer, form.edit_buffer[first..split], available -| 2);
    const next = form.nextEditCharacter();
    if (available > before) {
        try writer.writeAll("\x1b[7m");
        const cursor = if (split == next) " " else form.edit_buffer[split..next];
        const used = try writeTruncated(writer, cursor, available - before);
        try writer.writeAll("\x1b[0m");
        const rest = form.edit_buffer[next..form.edit_len];
        _ = try writeTruncated(writer, rest, available - before - used);
    }
    try writer.writeByte('\n');
}

const Row = struct { label: []const u8, value: []const u8, overridden: bool = false };

fn rowText(form: *const FormState, index: usize, scratch: *[64]u8) Row {
    if (form.view == .main) return mainRow(form, index, scratch);
    if (form.view == .verifier) return verifierRow(form, index);
    if (form.view == .advanced) return advancedRow(form, index, scratch);
    if (form.view == .text_input) {
        return .{ .label = "Value", .value = form.edit_buffer[0..form.edit_len] };
    }
    const backend = if (form.picker_for_verifier)
        form.run.verifier orelse form.run.backend
    else
        form.run.backend;
    const catalog = &form.catalogs[@backingInt(backend)];
    if (index == 0) return .{ .label = "Harness default", .value = "" };
    if (index == 1) return .{ .label = "Custom model ID", .value = "" };
    const model_index = index - 2;
    if (model_index < catalog.items.items.len) {
        const entry = catalog.items.items[model_index];
        return .{ .label = entry.name, .value = entry.id };
    }
    return .{ .label = "No catalog models", .value = "" };
}

fn mainRow(form: *const FormState, index: usize, scratch: *[64]u8) Row {
    if (form.mode == .@"resume") {
        return switch (index) {
            0 => .{
                .label = "Model",
                .value = form.run.model orelse "Harness default",
                .overridden = form.overrides.model,
            },
            1 => .{
                .label = "Reasoning Effort",
                .value = form.run.reasoning_effort orelse "default",
                .overridden = form.overrides.reasoning_effort,
            },
            2 => .{
                .label = "Context Mode",
                .value = @tagName(form.run.context_mode),
                .overridden = form.overrides.context_mode,
            },
            3 => .{
                .label = "Compact Threshold %",
                .value = if (form.run.compact_threshold_pct) |v|
                    std.fmt.bufPrint(scratch, "{d}%", .{v}) catch ""
                else
                    "off",
                .overridden = form.overrides.compact_threshold_pct,
            },
            4 => .{
                .label = "Turn Timeout",
                .value = if (form.run.turn_timeout_seconds) |v|
                    std.fmt.bufPrint(scratch, "{d}s", .{v}) catch ""
                else
                    "unlimited",
                .overridden = form.overrides.turn_timeout_seconds,
            },
            5 => .{
                .label = "Policy",
                .value = policyLabel(form.run),
                .overridden = form.overrides.sandbox or form.overrides.yolo,
            },
            6 => .{ .label = "Verifier options >", .value = "" },
            7 => .{ .label = "Advanced >", .value = "" },
            else => .{ .label = "[Resume]", .value = "" },
        };
    }
    var i = index;
    if (form.mode == .launch) {
        if (i == 0) {
            return .{
                .label = "Prompt",
                .value = if (form.run.prompt_file) |path| path else form.run.prompt,
            };
        }
        i -= 1;
    }
    return switch (i) {
        0 => .{
            .label = "Backend",
            .value = @tagName(form.run.backend),
            .overridden = form.overrides.backend,
        },
        1 => .{
            .label = "Model",
            .value = form.run.model orelse "Harness default",
            .overridden = form.overrides.model,
        },
        2 => .{
            .label = "Reasoning Effort",
            .value = form.run.reasoning_effort orelse "default",
            .overridden = form.overrides.reasoning_effort,
        },
        3 => .{
            .label = "Context Mode",
            .value = @tagName(form.run.context_mode),
            .overridden = form.overrides.context_mode,
        },
        4 => .{
            .label = "Compact Threshold %",
            .value = if (form.run.compact_threshold_pct) |v|
                std.fmt.bufPrint(scratch, "{d}%", .{v}) catch ""
            else
                "off",
            .overridden = form.overrides.compact_threshold_pct,
        },
        5 => .{
            .label = "Max Turns",
            .value = if (form.run.max_turns) |v|
                std.fmt.bufPrint(scratch, "{d}", .{v}) catch ""
            else
                "unlimited",
            .overridden = form.overrides.max_turns,
        },
        6 => .{
            .label = "Turn Timeout",
            .value = if (form.run.turn_timeout_seconds) |v|
                std.fmt.bufPrint(scratch, "{d}s", .{v}) catch ""
            else
                "unlimited",
            .overridden = form.overrides.turn_timeout_seconds,
        },
        7 => .{
            .label = "Total Timeout",
            .value = if (form.run.timeout_seconds) |v|
                std.fmt.bufPrint(scratch, "{d}s", .{v}) catch ""
            else
                "unlimited",
            .overridden = form.overrides.timeout_seconds,
        },
        8 => .{
            .label = "Token Budget",
            .value = if (form.run.token_budget) |v|
                std.fmt.bufPrint(scratch, "{d}", .{v}) catch ""
            else
                "unlimited",
            .overridden = form.overrides.token_budget,
        },
        9 => .{
            .label = "Policy",
            .value = policyLabel(form.run),
            .overridden = form.overrides.sandbox or form.overrides.yolo,
        },
        10 => .{
            .label = "Verify",
            .value = verifierSummary(form, scratch),
            .overridden = form.overrides.verify_enabled or
                form.overrides.verifier or
                form.overrides.verifier_model,
        },
        11 => .{ .label = "Verifier options >", .value = "" },
        12 => .{ .label = "Advanced >", .value = "" },
        else => .{
            .label = if (form.mode == .defaults_only) "[Save defaults]" else "[Start]",
            .value = "",
        },
    };
}

fn verifierSummary(form: *const FormState, scratch: *[64]u8) []const u8 {
    if (!form.run.verify_enabled) return "off";
    const backend = form.run.verifier orelse form.run.backend;
    const model = if (form.run.verifier_options.model_explicit)
        form.run.verifier_options.model
    else if (backend == form.run.backend)
        form.run.model
    else
        null;
    return std.fmt.bufPrint(scratch, "on / {s} / {s}", .{
        @tagName(backend), model orelse "default",
    }) catch @tagName(backend);
}

fn verifierRow(form: *const FormState, index: usize) Row {
    const row = if (form.mode == .@"resume") index + 1 else index;
    return switch (row) {
        0 => .{
            .label = "Verify Enabled",
            .value = if (form.run.verify_enabled) "on" else "off",
            .overridden = form.overrides.verify_enabled,
        },
        1 => .{
            .label = "Verifier Backend",
            .value = if (form.run.verifier) |v| @tagName(v) else "same as worker",
            .overridden = form.overrides.verifier,
        },
        2 => .{
            .label = "Verifier Model",
            .value = form.run.verifier_options.model orelse "Harness default",
            .overridden = form.overrides.verifier_model,
        },
        3 => .{
            .label = "Verifier Effort",
            .value = form.run.verifier_options.reasoning_effort orelse "default",
            .overridden = form.overrides.verifier_reasoning_effort,
        },
        4 => .{
            .label = "Verifier Bin",
            .value = form.run.verifier_options.backend_bin orelse "default",
            .overridden = form.overrides.verifier_backend_bin,
        },
        else => .{
            .label = "Verifier Extra Args",
            .value = if (form.run.verifier_options.args.len > 0)
                form.run.verifier_options.args[0]
            else
                "none",
            .overridden = form.overrides.verifier_args,
        },
    };
}

fn advancedRow(form: *const FormState, index: usize, scratch: *[64]u8) Row {
    if (form.mode == .@"resume") {
        return switch (index) {
            0 => .{
                .label = "Context Window",
                .value = if (form.run.context_window) |v|
                    std.fmt.bufPrint(scratch, "{d}", .{v}) catch ""
                else
                    "auto",
                .overridden = form.overrides.context_window,
            },
            1 => .{
                .label = "Log Dir",
                .value = form.run.log_dir orelse "default",
                .overridden = form.overrides.log_dir,
            },
            2 => .{
                .label = "Env",
                .value = if (form.run.env.len == 0) "none" else "configured",
                .overridden = form.overrides.env,
            },
            else => .{
                .label = "Path Prepend",
                .value = if (form.run.path_prepend.len == 0) "none" else "configured",
                .overridden = form.overrides.path_prepend,
            },
        };
    }
    return switch (index) {
        0 => .{
            .label = "Backend Bin",
            .value = form.run.backend_bin orelse "default",
            .overridden = form.overrides.backend_bin,
        },
        1 => .{
            .label = "Context Window",
            .value = if (form.run.context_window) |v|
                std.fmt.bufPrint(scratch, "{d}", .{v}) catch ""
            else
                "auto",
            .overridden = form.overrides.context_window,
        },
        2 => .{
            .label = "Log Dir",
            .value = form.run.log_dir orelse "default",
            .overridden = form.overrides.log_dir,
        },
        3 => .{
            .label = "Output Mode",
            .value = @tagName(form.run.output_mode),
            .overridden = form.overrides.output_mode,
        },
        4 => .{
            .label = "Etiquette Interval",
            .value = std.fmt.bufPrint(
                scratch,
                "{d}",
                .{form.run.etiquette_reminder_every},
            ) catch "",
            .overridden = form.overrides.etiquette_reminder_every,
        },
        5 => .{
            .label = "Env Entries",
            .value = if (form.run.env.len == 0) "none" else "configured",
            .overridden = form.overrides.env,
        },
        6 => .{
            .label = "Env Files",
            .value = if (form.run.env_files.len == 0) "none" else "configured",
            .overridden = form.overrides.env_files,
        },
        7 => .{
            .label = "Path Prepend",
            .value = if (form.run.path_prepend.len == 0) "none" else "configured",
            .overridden = form.overrides.path_prepend,
        },
        else => .{
            .label = "Extra Backend Args",
            .value = if (form.run.extra_backend_args.len == 0) "none" else "configured",
            .overridden = form.overrides.extra_backend_args,
        },
    };
}

fn isDimmed(form: *const FormState, index: usize) bool {
    const threshold_index: usize = if (form.mode == .launch)
        5
    else if (form.mode == .defaults_only)
        4
    else
        3;
    return form.view == .main and form.run.context_mode == .fresh and index == threshold_index;
}

fn policyLabel(run: @import("../loop_options.zig").RunOptions) []const u8 {
    if (run.yolo) return "yolo";
    return if (run.sandbox) |policy| @tagName(policy) else "default";
}

fn writeTruncated(writer: *std.Io.Writer, value: []const u8, width: usize) !usize {
    var offset: usize = 0;
    var columns: usize = 0;
    while (offset < value.len and columns < width) {
        const byte = value[offset];
        if (byte < 0x80) {
            try writer.writeByte(if (byte < 0x20 or byte == 0x7f) ' ' else byte);
            offset += 1;
            columns += 1;
            continue;
        }
        const length = std.unicode.utf8ByteSequenceLength(byte) catch 0;
        if (length == 0 or offset + length > value.len or
            !std.unicode.utf8ValidateSlice(value[offset..][0..length]))
        {
            try writer.writeByte('?');
            offset += 1;
            columns += 1;
            continue;
        }
        if (width - columns < 2) break;
        const codepoint = try std.unicode.utf8Decode(value[offset..][0..length]);
        if (codepoint >= 0x80 and codepoint <= 0x9f) {
            try writer.writeByte(' ');
        } else {
            try writer.writeAll(value[offset..][0..length]);
        }
        offset += length;
        columns += 2;
    }
    std.debug.assert(columns <= width);
    return columns;
}

pub fn decodeKeyBytes(bytes: []const u8) form_mod.Key {
    if (bytes.len == 0) return .escape;
    return switch (bytes[0]) {
        3 => .ctrl_c,
        '\r', '\n' => .enter,
        '\t' => .tab,
        0x7f, 8 => .backspace,
        0x1b => if (bytes.len == 3 and (bytes[1] == '[' or bytes[1] == 'O'))
            switch (bytes[2]) {
                'A' => .up,
                'B' => .down,
                'C' => .right,
                'D' => .left,
                else => .escape,
            }
        else
            .escape,
        else => .{ .char = bytes[0] },
    };
}

pub fn decodeKey(io: std.Io) !form_mod.Key {
    _ = io;
    var bytes: [3]u8 = undefined;
    if (c.read(c.STDIN_FILENO, bytes[0..1], 1) != 1) return error.TerminalReadFailed;
    if (bytes[0] != 0x1b) return decodeKeyBytes(bytes[0..1]);
    for (1..bytes.len) |index| {
        var poll_fd = c.pollfd{ .fd = c.STDIN_FILENO, .events = c.POLL.IN, .revents = 0 };
        if (c.poll((&poll_fd)[0..1], 1, escape_poll_ms) <= 0 or
            (poll_fd.revents & c.POLL.IN) == 0)
        {
            return .escape;
        }
        if (c.read(c.STDIN_FILENO, bytes[index..][0..1], 1) != 1) return .escape;
        if (index == 1 and bytes[1] != '[' and bytes[1] != 'O') return .escape;
    }
    return decodeKeyBytes(&bytes);
}

pub fn runInteractive(
    allocator: std.mem.Allocator,
    io: std.Io,
    form: *FormState,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    on_save: ?SaveCallback,
    context: ?*anyopaque,
) !Action {
    _ = stderr;
    var original: c.termios = undefined;
    if (c.tcgetattr(c.STDIN_FILENO, &original) != 0) return error.TerminalSetupFailed;
    var raw = original;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.cc[@backingInt(c.V.MIN)] = 1;
    raw.cc[@backingInt(c.V.TIME)] = 0;
    if (c.tcsetattr(c.STDIN_FILENO, .NOW, &raw) != 0) return error.TerminalSetupFailed;
    defer _ = c.tcsetattr(c.STDIN_FILENO, .NOW, &original);
    defer {
        stdout.writeAll("\x1b[H\x1b[2J") catch {};
        stdout.flush() catch {};
    }
    while (true) {
        if (form.view == .picker) try form.loadCatalog(allocator, io);
        var window: c.winsize = undefined;
        const ioctl_result = c.ioctl(c.STDOUT_FILENO, c.T.IOCGWINSZ, &window);
        if (ioctl_result != 0 or window.col == 0 or window.row == 0) {
            window = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
        }
        try renderFrame(allocator, form, @max(1, window.col), @max(1, window.row), stdout);
        try stdout.flush();
        const action = form.handleKey(try decodeKey(io));
        if (action == .save_defaults) {
            if (form.mode == .defaults_only) return .save_defaults;
            if (on_save) |callback| {
                callback(context, form.toRunOptions()) catch {
                    form.error_message = "Could not save defaults.";
                    continue;
                };
            }
            form.toast_message = "Saved defaults to ~/.config/matcha/loop.json";
        } else if (action != .none) {
            return action;
        }
    }
}
