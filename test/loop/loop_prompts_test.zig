const std = @import("std");
const subject = @import("../../src/loop/loop_prompts.zig");
const PromptContext = subject.PromptContext;
const PromptKind = subject.PromptKind;
const collectTemplateSegments = subject.collectTemplateSegments;
const max_template_segments = subject.max_template_segments;
const renderContinuationPrompt = subject.renderContinuationPrompt;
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

test "renders all five prompt kinds with unlimited and bounded budget context" {
    const allocator = std.testing.allocator;
    const context = testContext("finish implementation");
    const kinds = [_]PromptKind{
        .initial,
        .continuation,
        .verifier,
        .objective_updated,
        .budget_limit,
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
