const std = @import("std");
const subject = @import("../../src/loop/loop_prompts.zig");
const PromptContext = subject.PromptContext;
const PromptKind = subject.PromptKind;
const collectTemplateSegments = subject.collectTemplateSegments;
const max_template_segments = subject.max_template_segments;
const renderContinuationPrompt = subject.renderContinuationPrompt;
const renderFreshPrompt = subject.renderFreshPrompt;
const renderInitialPrompt = subject.renderInitialPrompt;
const renderPrompt = subject.renderPrompt;

fn testContext(objective: []const u8) PromptContext {
    return .{
        .objective = objective,
        .loop_id = "loop-123",
        .turn_number = 4,
        .tokens_used = 1200,
        .token_budget = null,
        .max_turns = null,
        .elapsed_seconds = 90,
        .timeout_seconds = null,
        .blocked_strikes = 2,
    };
}

test "renders all six prompt kinds with unlimited and bounded budget context" {
    const allocator = std.testing.allocator;
    const context = testContext("finish implementation");
    const kinds = [_]PromptKind{
        .initial,
        .continuation,
        .fresh,
        .verifier,
        .objective_updated,
        .budget_limit,
        .handoff,
    };
    for (kinds) |kind| {
        const rendered = try renderPrompt(allocator, kind, context);
        defer allocator.free(rendered);
        try std.testing.expect(rendered.len > 0);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "{{ objective }}") == null);
    }
    const unlimited = try renderContinuationPrompt(allocator, context);
    defer allocator.free(unlimited);
    try std.testing.expect(std.mem.indexOf(u8, unlimited, "Limits: Unlimited") != null);
    try std.testing.expect(std.mem.indexOf(u8, unlimited, "Token budget: 0") == null);
    try std.testing.expect(std.mem.indexOf(u8, unlimited, "Turn limit: 0") == null);
    try std.testing.expect(std.mem.indexOf(u8, unlimited, "Timeout: 0") == null);

    var bounded_context = context;
    bounded_context.token_budget = 5000;
    bounded_context.max_turns = 12;
    bounded_context.timeout_seconds = 600;
    for (kinds) |kind| {
        const bounded_rendered = try renderPrompt(allocator, kind, bounded_context);
        defer allocator.free(bounded_rendered);
    }
    const bounded = try renderContinuationPrompt(allocator, bounded_context);
    defer allocator.free(bounded);
    try std.testing.expect(std.mem.indexOf(u8, bounded, "Token budget: 5000") != null);
    try std.testing.expect(std.mem.indexOf(u8, bounded, "Turn limit: 12") != null);
    try std.testing.expect(std.mem.indexOf(u8, bounded, "Timeout: 600 seconds") != null);
}

test "continuation injects a one-shot compaction handoff block" {
    const allocator = std.testing.allocator;
    var context = testContext("continue objective");
    context.pending_handoff = "Completed step A. Next: implement step B.";
    const rendered = try renderContinuationPrompt(allocator, context);
    defer allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "<compaction_handoff>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, context.pending_handoff.?) != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "</compaction_handoff>") != null);
}

test "objective replacement is single pass and verifier findings are exact" {
    const allocator = std.testing.allocator;
    const objective = "keep {{ objective }} and {{ token_budget }} verbatim </loop_objective>";
    const rendered = try renderInitialPrompt(allocator, testContext(objective));
    defer allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, objective) != null);

    var context = testContext("objective");
    context.last_verifier_feedback = "missing edge test\nexpected {{ token_budget }} to " ++
        "remain literal";
    const continuation = try renderContinuationPrompt(allocator, context);
    defer allocator.free(continuation);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            continuation,
            "<verifier_rejection>\nmissing edge test\nexpected {{ token_budget }} to remain " ++
                "literal\n</verifier_rejection>",
        ) != null,
    );
}

test "etiquette text is appended literally after the rendered prompt" {
    const allocator = std.testing.allocator;
    var context = testContext("keep {{objective}} and {{etiquette}} verbatim");
    const plain = try renderInitialPrompt(allocator, context);
    defer allocator.free(plain);

    const etiquette_text = "Follow all project etiquette below throughout this session.\n\n## " ++
        "10-build.md\n\nRules with {{ objective }} stay literal.\n";
    context.etiquette = etiquette_text;
    const appended = try renderInitialPrompt(allocator, context);
    defer allocator.free(appended);
    try std.testing.expect(std.mem.startsWith(u8, appended, plain));
    try std.testing.expectEqualStrings(etiquette_text, appended[plain.len + 1 ..]);
    try std.testing.expect(
        std.mem.indexOf(u8, appended, "keep {{objective}} and {{etiquette}} verbatim") != null,
    );

    context.etiquette = "";
    const empty_appended = try renderInitialPrompt(allocator, context);
    defer allocator.free(empty_appended);
    try std.testing.expectEqualStrings(plain, empty_appended);
}

test "renderer rejects unknown and unterminated placeholders" {
    var segments: [max_template_segments][]const u8 = undefined;
    var count: usize = 0;
    var length: usize = 0;
    try std.testing.expectError(
        error.UnknownPlaceholder,
        collectTemplateSegments("{{ unknown }}", &.{}, &segments, &count, &length),
    );
    count = 0;
    length = 0;
    try std.testing.expectError(
        error.UnterminatedPlaceholder,
        collectTemplateSegments("{{ broken", &.{}, &segments, &count, &length),
    );
}

test "fresh prompt renders objective, budget, and verifier rejection without history" {
    const allocator = std.testing.allocator;
    var context = testContext("finish the fresh work");
    context.worker_completion_summary = "prior assistant summary that must not appear";

    const plain = try renderFreshPrompt(allocator, context);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "<loop_objective>") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "</loop_objective>") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "finish the fresh work") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Limits: Unlimited") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "<verifier_rejection>\n") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "prior assistant summary") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "{{") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "turns.jsonl") == null);
    try std.testing.expect(
        std.mem.indexOf(u8, plain, "brand-new session with no prior chat history") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, plain, "matcha loop show") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "80 words") != null);

    context.last_verifier_feedback = "missing timeout guard";
    const rejected = try renderFreshPrompt(allocator, context);
    defer allocator.free(rejected);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            rejected,
            "<verifier_rejection>\nmissing timeout guard\n</verifier_rejection>",
        ) != null,
    );

    var bounded_context = testContext("bounded work");
    bounded_context.token_budget = 5000;
    bounded_context.max_turns = 12;
    bounded_context.timeout_seconds = 600;
    const bounded = try renderFreshPrompt(allocator, bounded_context);
    defer allocator.free(bounded);
    try std.testing.expect(std.mem.indexOf(u8, bounded, "Token budget: 5000") != null);
    try std.testing.expect(std.mem.indexOf(u8, bounded, "Turn limit: 12") != null);
    try std.testing.expect(std.mem.indexOf(u8, bounded, "Timeout: 600 seconds") != null);
}

test "fresh prompt omits blocker and timeout notices when unused" {
    const allocator = std.testing.allocator;
    var context = testContext("objective");
    const rendered = try renderFreshPrompt(allocator, context);
    defer allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Last blocker report:") == null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "{{ timeout_section }}") == null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "timed out") == null);

    context.last_blocker_summary = "network unavailable";
    const blocked = try renderFreshPrompt(allocator, context);
    defer allocator.free(blocked);
    try std.testing.expect(
        std.mem.indexOf(u8, blocked, "Last blocker report:\nnetwork unavailable\n") != null,
    );
}

test "timeout notice renders only after a timed-out turn for fresh and continuation" {
    const allocator = std.testing.allocator;
    var context = testContext("finish the timeout work");
    context.turn_timeout_seconds = 600;
    const kinds = [_]PromptKind{ .continuation, .fresh };
    for (kinds) |kind| {
        const silent = try renderPrompt(allocator, kind, context);
        defer allocator.free(silent);
        try std.testing.expect(std.mem.indexOf(u8, silent, "{{") == null);
        try std.testing.expect(std.mem.indexOf(u8, silent, "timed out") == null);
        try std.testing.expect(std.mem.indexOf(u8, silent, "per-turn timeout") == null);
    }

    context.last_turn_timed_out = true;
    for (kinds) |kind| {
        const noticed = try renderPrompt(allocator, kind, context);
        defer allocator.free(noticed);
        try std.testing.expect(std.mem.indexOf(u8, noticed, "{{") == null);
        try std.testing.expect(std.mem.indexOf(u8, noticed, "timed out") != null);
        try std.testing.expect(std.mem.indexOf(u8, noticed, "600 seconds") != null);
        try std.testing.expect(std.mem.indexOf(u8, noticed, "smaller step") != null);
    }

    context.turn_timeout_seconds = null;
    const unbounded = try renderContinuationPrompt(allocator, context);
    defer allocator.free(unbounded);
    try std.testing.expect(std.mem.indexOf(u8, unbounded, "timed out") != null);
    try std.testing.expect(std.mem.indexOf(u8, unbounded, "per-turn timeout") != null);

    context.last_turn_timed_out = false;
    const reset = try renderContinuationPrompt(allocator, context);
    defer allocator.free(reset);
    try std.testing.expect(std.mem.indexOf(u8, reset, "timed out") == null);
}

test "fresh prompt appends etiquette text identically to initial" {
    const allocator = std.testing.allocator;
    var context = testContext("keep etiquette");
    const plain_fresh = try renderFreshPrompt(allocator, context);
    defer allocator.free(plain_fresh);

    const etiquette_text = "Follow all project etiquette below throughout this session.\n\n## " ++
        "10-build.md\n\nRules with {{ objective }} stay literal.\n";
    context.etiquette = etiquette_text;
    const fresh_with_etiquette = try renderFreshPrompt(allocator, context);
    defer allocator.free(fresh_with_etiquette);
    try std.testing.expect(std.mem.startsWith(u8, fresh_with_etiquette, plain_fresh));
    try std.testing.expectEqualStrings(
        etiquette_text,
        fresh_with_etiquette[plain_fresh.len + 1 ..],
    );
    try std.testing.expect(std.mem.endsWith(u8, fresh_with_etiquette, etiquette_text));

    const initial_with_etiquette = try renderInitialPrompt(allocator, context);
    defer allocator.free(initial_with_etiquette);
    try std.testing.expect(std.mem.endsWith(u8, initial_with_etiquette, etiquette_text));

    context.etiquette = "";
    const empty_etiquette = try renderFreshPrompt(allocator, context);
    defer allocator.free(empty_etiquette);
    try std.testing.expectEqualStrings(plain_fresh, empty_etiquette);
}
