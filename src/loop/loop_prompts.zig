const std = @import("std");
const assets = @import("../render/assets.zig");

pub const PromptContext = struct {
    objective: []const u8,
    loop_id: []const u8,
    turn_number: u32,
    tokens_used: u64,
    token_budget: ?u64,
    max_turns: ?u32,
    elapsed_seconds: u64,
    timeout_seconds: ?u64,
    turn_timeout_seconds: ?u64 = null,
    blocked_strikes: u8,
    last_blocker_summary: ?[]const u8 = null,
    last_verifier_feedback: ?[]const u8 = null,
    pending_handoff: ?[]const u8 = null,
    worker_completion_summary: ?[]const u8 = null,
    etiquette: ?[]const u8 = null,
    last_turn_timed_out: bool = false,
};

pub const PromptKind = enum {
    initial,
    continuation,
    fresh,
    verifier,
    objective_updated,
    budget_limit,
    handoff,
};

pub const RenderError = std.mem.Allocator.Error || std.Io.Writer.Error || error{
    UnknownPlaceholder,
    UnterminatedPlaceholder,
    OutputLengthMismatch,
    TooManyTemplateSegments,
    NoSpaceLeft,
};

pub const max_template_segments = 256;

const Replacement = struct {
    key: []const u8,
    parts: [3][]const u8 = .{ "", "", "" },
    part_count: u2 = 1,

    fn value(key: []const u8, value_text: []const u8) Replacement {
        std.debug.assert(key.len > 0);
        return .{ .key = key, .parts = .{ value_text, "", "" } };
    }

    fn wrapped(
        key: []const u8,
        prefix: []const u8,
        value_text: []const u8,
        suffix: []const u8,
    ) Replacement {
        std.debug.assert(key.len > 0);
        std.debug.assert(prefix.len > 0);
        std.debug.assert(suffix.len > 0);
        return .{ .key = key, .parts = .{ prefix, value_text, suffix }, .part_count = 3 };
    }
};

const PromptBuffers = struct {
    turn: [16]u8 = undefined,
    tokens: [24]u8 = undefined,
    elapsed: [24]u8 = undefined,
    strikes: [8]u8 = undefined,
    token_budget: [24]u8 = undefined,
    turns_limit: [16]u8 = undefined,
    timeout: [24]u8 = undefined,
    budget: [384]u8 = undefined,
    timeout_section: [384]u8 = undefined,
};

fn buildReplacements(
    context: PromptContext,
    buffers: *PromptBuffers,
    replacements: *[18]Replacement,
) RenderError!usize {
    std.debug.assert(context.loop_id.len > 0);
    var count: usize = 0;
    count = try buildBasicReplacements(context, buffers, replacements, count);
    count = try buildLimitReplacements(context, buffers, replacements, count);
    const total = try buildSectionReplacements(context, buffers, replacements, count);
    std.debug.assert(total <= replacements.len);
    std.debug.assert(total >= 18);
    for (replacements[0..total]) |item| {
        std.debug.assert(item.key.len > 0);
    }
    for (replacements[0..total]) |item| {
        std.debug.assert(item.part_count >= 1);
    }
    return total;
}

fn buildBasicReplacements(
    context: PromptContext,
    buffers: *PromptBuffers,
    replacements: *[18]Replacement,
    start: usize,
) RenderError!usize {
    std.debug.assert(start + 6 <= replacements.len);
    var count = start;
    replacements[count] = .value("objective", context.objective);
    count += 1;
    replacements[count] = .value("loop_id", context.loop_id);
    count += 1;
    const turn_text = try std.fmt.bufPrint(&buffers.turn, "{d}", .{context.turn_number});
    std.debug.assert(turn_text.len > 0);
    replacements[count] = .value("turn_number", turn_text);
    count += 1;
    const tokens_text = try std.fmt.bufPrint(&buffers.tokens, "{d}", .{context.tokens_used});
    std.debug.assert(tokens_text.len > 0);
    replacements[count] = .value("tokens_used", tokens_text);
    count += 1;
    replacements[count] = .value(
        "elapsed_seconds",
        try std.fmt.bufPrint(&buffers.elapsed, "{d}", .{context.elapsed_seconds}),
    );
    count += 1;
    replacements[count] = .value(
        "blocked_strikes",
        try std.fmt.bufPrint(&buffers.strikes, "{d}", .{context.blocked_strikes}),
    );
    std.debug.assert(count == start + 5);
    return count + 1;
}

fn buildLimitReplacements(
    context: PromptContext,
    buffers: *PromptBuffers,
    replacements: *[18]Replacement,
    start: usize,
) RenderError!usize {
    std.debug.assert(start + 4 <= replacements.len);
    var count = start;
    const token_budget_text = if (context.token_budget) |v|
        try std.fmt.bufPrint(&buffers.token_budget, "{d}", .{v})
    else
        "Unlimited";
    replacements[count] = .value("token_budget", token_budget_text);
    count += 1;
    const max_turns_text = if (context.max_turns) |v|
        try std.fmt.bufPrint(&buffers.turns_limit, "{d}", .{v})
    else
        "Unlimited";
    replacements[count] = .value("max_turns", max_turns_text);
    count += 1;
    const timeout_text = if (context.timeout_seconds) |v|
        try std.fmt.bufPrint(&buffers.timeout, "{d}", .{v})
    else
        "Unlimited";
    replacements[count] = .value("timeout_seconds", timeout_text);
    count += 1;

    var budget_writer: std.Io.Writer = .fixed(&buffers.budget);
    try budget_writer.print(
        "Loop: {s}\nTurn: {d}\nTokens used: {d}\nElapsed: {d} seconds\n",
        .{ context.loop_id, context.turn_number, context.tokens_used, context.elapsed_seconds },
    );
    const unlimited = context.token_budget == null and
        context.max_turns == null and
        context.timeout_seconds == null;
    if (unlimited) {
        try budget_writer.writeAll("Limits: Unlimited\n");
    } else {
        try budget_writer.writeAll("Limits:\n");
        if (context.token_budget) |value| {
            try budget_writer.print("- Token budget: {d}\n", .{value});
        }
        if (context.max_turns) |value| {
            try budget_writer.print("- Turn limit: {d}\n", .{value});
        }
        if (context.timeout_seconds) |value| {
            try budget_writer.print("- Timeout: {d} seconds\n", .{value});
        }
    }
    replacements[count] = .value("budget_section", buffers.budget[0..budget_writer.end]);
    std.debug.assert(count == start + 3);
    return count + 1;
}

fn buildSectionReplacements(
    context: PromptContext,
    buffers: *PromptBuffers,
    replacements: *[18]Replacement,
    start: usize,
) RenderError!usize {
    std.debug.assert(start + 8 <= replacements.len);
    var count = start;
    replacements[count] = .value("last_blocker_summary", context.last_blocker_summary orelse "");
    count += 1;
    replacements[count] = .value(
        "last_verifier_feedback",
        context.last_verifier_feedback orelse "",
    );
    count += 1;
    replacements[count] = .value(
        "worker_completion_summary",
        context.worker_completion_summary orelse "",
    );
    count += 1;

    const verifier = context.last_verifier_feedback orelse "";
    replacements[count] = if (verifier.len == 0)
        .value("verifier_section", "")
    else
        .wrapped("verifier_section", "<verifier_rejection>\n", verifier, "\n</verifier_rejection>");
    std.debug.assert(replacements[count].part_count <= 3);
    count += 1;
    const blocker = context.last_blocker_summary orelse "";
    replacements[count] = if (blocker.len == 0)
        .value("blocker_section", "")
    else
        .wrapped("blocker_section", "Last blocker report:\n", blocker, "\n");
    std.debug.assert(replacements[count].part_count <= 3);
    count += 1;
    const completion = context.worker_completion_summary orelse "";
    replacements[count] = if (completion.len == 0)
        .value("worker_completion_section", "")
    else
        .wrapped(
            "worker_completion_section",
            "Previous worker completion claim:\n",
            completion,
            "\n",
        );
    std.debug.assert(count == start + 5);
    count += 1;
    replacements[count] = if (!context.last_turn_timed_out)
        .value("timeout_section", "")
    else blk: {
        var notice: std.Io.Writer = .fixed(&buffers.timeout_section);
        if (context.turn_timeout_seconds) |seconds| {
            std.debug.assert(seconds > 0);
            try notice.print(
                "Previous turn timed out: the per-turn timeout of {d} seconds was " ++
                    "exceeded and the watchdog stopped it. Continue with a smaller step, " ++
                    "or report a blocker if the same stall would recur.\n",
                .{seconds},
            );
        } else {
            try notice.writeAll(
                "Previous turn timed out: the per-turn timeout was exceeded and the " ++
                    "watchdog stopped it. Continue with a smaller step, or report a " ++
                    "blocker if the same stall would recur.\n",
            );
        }
        break :blk .value("timeout_section", buffers.timeout_section[0..notice.end]);
    };
    std.debug.assert(replacements[count].part_count >= 1);
    std.debug.assert(count == start + 6);
    count += 1;
    const handoff = context.pending_handoff orelse "";
    replacements[count] = if (handoff.len == 0)
        .value("handoff_section", "")
    else
        .wrapped(
            "handoff_section",
            "<compaction_handoff>\n",
            handoff,
            "\n</compaction_handoff>",
        );
    return count + 1;
}

pub fn renderPrompt(
    allocator: std.mem.Allocator,
    kind: PromptKind,
    context: PromptContext,
) RenderError![]u8 {
    const template = switch (kind) {
        .initial => assets.loop_initial.contents,
        .continuation => assets.loop_continuation.contents,
        .fresh => assets.loop_fresh.contents,
        .verifier => assets.loop_verifier.contents,
        .objective_updated => assets.loop_objective_updated.contents,
        .budget_limit => assets.loop_budget_limit.contents,
        .handoff => assets.loop_handoff.contents,
    };
    std.debug.assert(template.len > 0);
    var buffers: PromptBuffers = .{};
    var replacements: [18]Replacement = undefined;
    const count = try buildReplacements(context, &buffers, &replacements);
    std.debug.assert(count <= replacements.len);
    const active_replacements = replacements[0..count];
    var segments: [max_template_segments][]const u8 = undefined;
    var segment_count: usize = 0;
    var output_len: usize = 0;
    try collectTemplateSegments(
        template,
        active_replacements,
        &segments,
        &segment_count,
        &output_len,
    );
    std.debug.assert(segment_count <= max_template_segments);
    if (context.etiquette) |etiquette_text| {
        if (etiquette_text.len > 0) {
            try appendSegment(&segments, &segment_count, &output_len, "\n");
            try appendSegment(&segments, &segment_count, &output_len, etiquette_text);
        }
    }
    const output = try allocator.alloc(u8, output_len);
    errdefer allocator.free(output);
    var output_index: usize = 0;
    for (segments[0..segment_count]) |part| {
        const end = std.math.add(usize, output_index, part.len) catch
            return error.OutputLengthMismatch;
        if (end > output.len) return error.OutputLengthMismatch;
        @memcpy(output[output_index..end], part);
        output_index = end;
    }
    if (output_index != output_len) return error.OutputLengthMismatch;
    std.debug.assert(output_index == output_len);
    std.debug.assert(output.len == output_len);
    return output;
}

pub fn renderInitialPrompt(
    allocator: std.mem.Allocator,
    context: PromptContext,
) RenderError![]u8 {
    std.debug.assert(context.loop_id.len > 0);
    return renderPrompt(allocator, .initial, context);
}

pub fn renderContinuationPrompt(
    allocator: std.mem.Allocator,
    context: PromptContext,
) RenderError![]u8 {
    std.debug.assert(context.loop_id.len > 0);
    return renderPrompt(allocator, .continuation, context);
}

pub fn renderFreshPrompt(
    allocator: std.mem.Allocator,
    context: PromptContext,
) RenderError![]u8 {
    std.debug.assert(context.loop_id.len > 0);
    return renderPrompt(allocator, .fresh, context);
}

pub fn renderVerifierPrompt(
    allocator: std.mem.Allocator,
    context: PromptContext,
) RenderError![]u8 {
    std.debug.assert(context.loop_id.len > 0);
    return renderPrompt(allocator, .verifier, context);
}

pub fn renderObjectiveUpdatedPrompt(
    allocator: std.mem.Allocator,
    context: PromptContext,
) RenderError![]u8 {
    std.debug.assert(context.loop_id.len > 0);
    return renderPrompt(allocator, .objective_updated, context);
}

pub fn renderBudgetLimitPrompt(
    allocator: std.mem.Allocator,
    context: PromptContext,
) RenderError![]u8 {
    std.debug.assert(context.loop_id.len > 0);
    return renderPrompt(allocator, .budget_limit, context);
}

pub fn collectTemplateSegments(
    template: []const u8,
    replacements: []const Replacement,
    segments: *[max_template_segments][]const u8,
    segment_count: *usize,
    output_len: *usize,
) RenderError!void {
    var input_index: usize = 0;
    while (input_index < template.len) {
        const open = std.mem.indexOfPos(u8, template, input_index, "{{") orelse {
            try appendSegment(segments, segment_count, output_len, template[input_index..]);
            break;
        };
        std.debug.assert(open >= input_index);
        try appendSegment(segments, segment_count, output_len, template[input_index..open]);
        const after_open = open + 2;
        const close = std.mem.indexOfPos(u8, template, after_open, "}}") orelse
            return error.UnterminatedPlaceholder;
        std.debug.assert(close >= after_open);
        const key = std.mem.trim(u8, template[after_open..close], " \t\r\n");
        const replacement = findReplacement(replacements, key) orelse
            return error.UnknownPlaceholder;
        for (replacement.parts[0..replacement.part_count]) |part| {
            try appendSegment(segments, segment_count, output_len, part);
        }
        input_index = close + 2;
    }
}

fn appendSegment(
    segments: *[max_template_segments][]const u8,
    segment_count: *usize,
    output_len: *usize,
    bytes: []const u8,
) RenderError!void {
    if (bytes.len == 0) return;
    std.debug.assert(segment_count.* <= segments.len);
    if (segment_count.* == segments.len) return error.TooManyTemplateSegments;
    output_len.* = std.math.add(usize, output_len.*, bytes.len) catch
        return error.OutputLengthMismatch;
    segments[segment_count.*] = bytes;
    segment_count.* += 1;
    std.debug.assert(segment_count.* <= segments.len);
}

fn findReplacement(replacements: []const Replacement, key: []const u8) ?Replacement {
    for (replacements) |replacement| if (std.mem.eql(u8, replacement.key, key)) return replacement;
    return null;
}
