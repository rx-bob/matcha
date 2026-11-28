const std = @import("std");
const subject = @import("../../src/render/assets.zig");
const TextAsset = subject.TextAsset;
const assetByName = subject.assetByName;
const llm_output_format = subject.llm_output_format;
const llm_uml_output_format = subject.llm_uml_output_format;
const loop_budget_limit = subject.loop_budget_limit;
const loop_continuation = subject.loop_continuation;
const loop_fresh = subject.loop_fresh;
const loop_handoff = subject.loop_handoff;
const loop_initial = subject.loop_initial;
const loop_objective_updated = subject.loop_objective_updated;
const loop_verifier = subject.loop_verifier;
const optionalServeCss = subject.optionalServeCss;
const optionalServeJs = subject.optionalServeJs;
const required_assets = subject.required_assets;
const serve_css = subject.serve_css;
const serve_js = subject.serve_js;
const theme = subject.theme;
const themeCssByteLength = subject.themeCssByteLength;
const themes = subject.themes;
const writeThemeCss = subject.writeThemeCss;

test "required embedded assets are non-empty" {
    for (required_assets) |asset| {
        try std.testing.expect(asset.name.len > 0);
        try std.testing.expect(asset.contents.len > 0);
    }
}

test "theme assets are non-empty and in CLI order" {
    const expected = [_][]const u8{
        "catppuccin-latte",
        "catppuccin",
        "dracula",
        "gruvbox",
        "gruvbox-light",
        "kanagawa",
        "kanagawa-lotus",
        "nord",
        "one-dark",
        "one-light",
        "rose-pine",
        "rose-pine-dawn",
        "solarized",
        "solarized-light",
        "terminal",
        "tokyo-night",
        "tokyo-night-day",
        "vesper",
    };

    try std.testing.expectEqual(expected.len, themes.len);
    for (expected, themes) |expected_name, theme_asset| {
        try std.testing.expectEqualStrings(expected_name, theme_asset.name);
        try std.testing.expect(theme_asset.css.len > 0);
    }
}

test "format documents are available without file IO" {
    try expectContains(llm_output_format.contents, "schemaVersion");
    try expectContains(llm_output_format.contents, "Output exactly one JSON object");
    try expectContains(llm_output_format.contents, "\"heroTitle\"");
    try expectContains(llm_output_format.contents, "\"firstStorySummary\"");
    try expectContains(llm_output_format.contents, "\"shortTitle\"");
    try expectMissing(llm_output_format.contents, "\"workflows\"");
    try expectMissing(llm_output_format.contents, "\"commandsToRun\"");
    try std.testing.expect(std.mem.indexOf(u8, llm_output_format.contents, "\"blockers\"") == null);
    try expectContains(llm_uml_output_format.contents, "diagramKind");
    try expectContains(llm_uml_output_format.contents, "Output exactly one JSON object");
}

test "embedded serve assets are non-empty and lookup-able" {
    try std.testing.expect(serve_js.contents.len > 0);
    try std.testing.expect(serve_css.contents.len > 0);
    try std.testing.expectEqualStrings("serve.js", serve_js.name);
    try std.testing.expectEqualStrings("serve.css", serve_css.name);

    const looked_up_js = assetByName("serve.js").?;
    try std.testing.expectEqualStrings(serve_js.contents, looked_up_js.contents);
    const looked_up_css = assetByName("serve.css").?;
    try std.testing.expectEqualStrings(serve_css.contents, looked_up_css.contents);

    try std.testing.expect(optionalServeJs() != null);
    try std.testing.expect(optionalServeCss() != null);
}

test "embedded loop prompts are non-empty, registered, and contain required guardrails" {
    const prompts = [_]TextAsset{
        loop_initial,
        loop_continuation,
        loop_fresh,
        loop_verifier,
        loop_objective_updated,
        loop_budget_limit,
        loop_handoff,
    };
    for (prompts) |prompt| {
        try std.testing.expect(prompt.contents.len > 0);
        const registered = assetByName(prompt.name).?;
        try std.testing.expectEqualStrings(prompt.contents, registered.contents);
    }
    try std.testing.expect(std.mem.indexOf(u8, loop_initial.contents, "<loop_objective>") != null);
    try expectContains(loop_continuation.contents, "<loop_objective>");
    try expectContains(loop_continuation.contents, "{{ budget_section }}");
    try expectContains(loop_continuation.contents, "{{ verifier_section }}");
    try expectContains(loop_continuation.contents, "{{ timeout_section }}");
    try expectContains(loop_continuation.contents, "<verifier_rejection>");
    try expectContains(loop_continuation.contents, "{{ blocked_strikes }}/50");
    try expectContains(loop_fresh.contents, "<loop_objective>");
    try expectContains(loop_fresh.contents, "{{ budget_section }}");
    try expectContains(loop_fresh.contents, "{{ verifier_section }}");
    try expectContains(loop_fresh.contents, "{{ timeout_section }}");
    try expectContains(loop_fresh.contents, "{{ blocked_strikes }}/50");
    try expectContains(loop_fresh.contents, "matcha loop update");
    try expectContains(loop_initial.contents, "matcha loop update");
    try expectContains(loop_continuation.contents, "matcha loop update");
    try expectContains(loop_verifier.contents, "matcha loop verify --pass");
    try expectContains(loop_verifier.contents, "matcha loop verify --fail --reason");
    try expectContains(loop_verifier.contents, "Do not modify tracked project files");
}

test "theme css can be streamed in manifest order" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();

    try writeThemeCss(&output.writer);
    try std.testing.expect(output.written().len > 0);
    try std.testing.expectEqual(themeCssByteLength(), output.written().len);
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) != null);
}

fn expectMissing(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) == null);
}
