const std = @import("std");
const subject = @import("../../src/render/render_html.zig");
const assets = subject.assets;
const defaultInput = subject.defaultInput;
const defaultOutput = subject.defaultOutput;
const writeMapHtml = subject.writeMapHtml;
const writeMapHtmlWithAssets = subject.writeMapHtmlWithAssets;
const writePlanHtml = subject.writePlanHtml;
const writeReviewHtml = subject.writeReviewHtml;

test "html renderer defaults match current CLI" {
    try std.testing.expectEqualStrings("examples/sample_plan.json", defaultInput(.plan));
    try std.testing.expectEqualStrings("dist/map.html", defaultOutput(.map));
}

test "plan HTML render emits required markers and title" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const output_path = try std.fmt.allocPrint(
        allocator,
        ".zig-cache/tmp/{s}/plan.html",
        .{tmp.sub_path},
    );
    defer allocator.free(output_path);

    try writePlanHtml(
        std.testing.io,
        output_path,
        "Plan Fixture",
        "{\"title\":\"Plan Fixture\",\"extra_field\":\"kept\"}",
    );

    const html = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        output_path,
        allocator,
        .limited(2 * 1024 * 1024),
    );
    defer allocator.free(html);

    try std.testing.expect(std.mem.indexOf(u8, html, "<title>Plan Fixture</title>") != null);
    try expectContains(html, "<html lang=\"en\" data-design=\"uji\" data-theme=\"light\">");
    try std.testing.expect(std.mem.indexOf(u8, html, "<div id=\"plan-root\"></div>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "id=\"plan-data\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "window.PLAN_DATA") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "id=\"dynamic-favicon\"") != null);
    inline for (.{ "coral", "chonk", "eva-01", "uji" }) |design| {
        try expectContains(html, "data-favicon-" ++ design ++ "=\"data:image/png;base64,");
    }
    try std.testing.expect(std.mem.indexOf(u8, html, "matcha-plan-design") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "matcha-eva-theme") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "\"extra_field\":\"kept\"") != null);

    try std.testing.expect(std.mem.indexOf(u8, html, "matcha-plan-theme") == null);
    try std.testing.expect(std.mem.indexOf(u8, html, "var themes = new Set([") == null);
    for (assets.themes) |theme| {
        const theme_path = try std.fmt.allocPrint(allocator, "themes/{s}.css", .{theme.name});
        defer allocator.free(theme_path);
        try std.testing.expect(std.mem.indexOf(u8, html, theme_path) == null);
    }

    const plan_data_pos = std.mem.indexOf(u8, html, "id=\"plan-data\"").?;
    try std.testing.expect(plan_data_pos < 4096);
    const style_pos = std.mem.indexOf(u8, html, "<style>").?;
    try std.testing.expect(plan_data_pos < style_pos);
}

test "plan HTML renderer escapes script-like JSON" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const output_path = try std.fmt.allocPrint(
        allocator,
        ".zig-cache/tmp/{s}/plan.html",
        .{tmp.sub_path},
    );
    defer allocator.free(output_path);

    try writePlanHtml(
        std.testing.io,
        output_path,
        "</script><script>alert(1)</script>",
        "{\"title\":\"</script><script>alert(1)</script>\"}",
    );

    const html = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        output_path,
        allocator,
        .limited(2 * 1024 * 1024),
    );
    defer allocator.free(html);

    try expectContains(html, "\\u003c/script>\\u003cscript>alert(1)\\u003c/script>");
    try std.testing.expect(std.mem.indexOf(u8, html, "<script>alert(1)</script>") == null);
}

test "map HTML render emits required markers and title" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const output_path = try std.fmt.allocPrint(
        allocator,
        ".zig-cache/tmp/{s}/map.html",
        .{tmp.sub_path},
    );
    defer allocator.free(output_path);

    try writeMapHtml(
        std.testing.io,
        output_path,
        "Map Fixture",
        "{\"title\":\"Map Fixture\",\"kind\":\"class\",\"elements\":[]}",
    );

    const html = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        output_path,
        allocator,
        .limited(1024 * 1024),
    );
    defer allocator.free(html);

    try std.testing.expect(std.mem.indexOf(u8, html, "<title>Map Fixture</title>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<div id=\"map-root\"></div>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "id=\"map-data\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "window.MAP_DATA") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "matcha-map-theme") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, assets.themes[0].name) != null);
}

test "map HTML renderer escapes script-like JSON" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const output_path = try std.fmt.allocPrint(
        allocator,
        ".zig-cache/tmp/{s}/map.html",
        .{tmp.sub_path},
    );
    defer allocator.free(output_path);

    try writeMapHtml(
        std.testing.io,
        output_path,
        "Scripty Map",
        "{\"title\":\"</script><script>alert(1)</script>\",\"kind\":\"class\"}",
    );

    const html = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        output_path,
        allocator,
        .limited(1024 * 1024),
    );
    defer allocator.free(html);

    try expectContains(html, "\\u003c/script>\\u003cscript>alert(1)\\u003c/script>");
    try std.testing.expect(std.mem.indexOf(u8, html, "<script>alert(1)</script>") == null);
}

test "map renderer supports optional map assets" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const output_path = try std.fmt.allocPrint(
        allocator,
        ".zig-cache/tmp/{s}/map.html",
        .{tmp.sub_path},
    );
    defer allocator.free(output_path);

    const css_fixture = assets.TextAsset{
        .name = "map-fixture.css",
        .contents = ".fixture-map-style { color: red; }",
    };
    const js_fixture = assets.TextAsset{
        .name = "map-fixture.js",
        .contents = "window.__MATCHA_MAP_FIXTURE__ = true;",
    };

    try writeMapHtmlWithAssets(
        std.testing.io,
        output_path,
        "Optional Asset Map",
        "{\"title\":\"Optional Asset Map\",\"kind\":\"class\"}",
        &css_fixture,
        &js_fixture,
    );

    const with_fixture = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        output_path,
        allocator,
        .limited(1024 * 1024),
    );
    defer allocator.free(with_fixture);

    try expectContains(with_fixture, "window.__MATCHA_MAP_FIXTURE__ = true;");
    try expectContains(with_fixture, ".fixture-map-style { color: red; }");

    try writeMapHtmlWithAssets(
        std.testing.io,
        output_path,
        "Optional Asset Map",
        "{\"title\":\"Optional Asset Map\",\"kind\":\"class\"}",
        null,
        null,
    );

    const without_fixture = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        output_path,
        allocator,
        .limited(1024 * 1024),
    );
    defer allocator.free(without_fixture);

    try expectMissing(without_fixture, ".fixture-map-style { color: red; }");
    try expectMissing(without_fixture, "window.__MATCHA_MAP_FIXTURE__ = true;");
    try expectMissing(without_fixture, ".map-viewport.svelte-o9f9lq");
    try std.testing.expect(std.mem.indexOf(u8, without_fixture, "window.__svelte") == null);
}

test "review HTML render embeds review JSON and client bundle" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const output_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/review.html", .{tmp.sub_path});
    defer allocator.free(output_path);

    try writeReviewHtml(std.testing.io, output_path, "Review Fixture", "{\"schemaVersion\":1,\"title\":\"Review Fixture\"}", null);
    const html = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, output_path, allocator, .limited(32 * 1024 * 1024));
    defer allocator.free(html);

    try expectContains(html, "<title>Review Fixture</title>");
    try expectContains(html, "id=\"review-data\"");
    try expectMissing(html, "id=\"nav-data\"");
    try expectContains(html, "id=\"review-root\"");
    try expectContains(html, "window.REVIEW_DATA");
    try expectContains(html, "matcha-review-theme");
    try expectContains(html, "review-app");
    const marker_pos = std.mem.indexOf(u8, html, "type=\"application/json\" id=\"review-data\"").?;
    try std.testing.expect(marker_pos < 64 * 1024);
}

test "review HTML renders sample review payload with early marker and safe patch text" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const output_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/sample-review.html", .{tmp.sub_path});
    defer allocator.free(output_path);

    try writeReviewHtml(std.testing.io, output_path, "Order review", @embedFile("../../examples/sample_review.json"), null);
    const html = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, output_path, allocator, .limited(32 * 1024 * 1024));
    defer allocator.free(html);
    const marker_pos = std.mem.indexOf(u8, html, "type=\"application/json\" id=\"review-data\"").?;
    try std.testing.expect(marker_pos < 64 * 1024);
    try expectContains(html, "window.REVIEW_DATA = JSON.parse");
    try expectContains(html, "review-app");
    try expectMissing(html, "<script>alert(1)</script>");
    try expectMissing(html, "id=\"nav-data\"");
}

test "review HTML renderer escapes script-like JSON" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const output_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/review.html", .{tmp.sub_path});
    defer allocator.free(output_path);

    try writeReviewHtml(std.testing.io, output_path, "Review", "{\"title\":\"</script><script>alert(1)</script>\"}", null);
    const html = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, output_path, allocator, .limited(32 * 1024 * 1024));
    defer allocator.free(html);

    try expectContains(html, "\\u003c/script>\\u003cscript>alert(1)\\u003c/script>");
    try expectMissing(html, "<script>alert(1)</script>");
    try expectMissing(html, "id=\"nav-data\"");
}

test "review HTML embeds nav-data script right after review-data when provided" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const output_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/review-nav.html", .{tmp.sub_path});
    defer allocator.free(output_path);

    const sample_b64 = "H4sIAAAAAAAAA6tWKkktLlGyUlAqS8wpTtVRKi1OLUpVslIyNDQAAJ+h8rQdAAAA";
    try writeReviewHtml(
        std.testing.io,
        output_path,
        "Review With Nav",
        "{\"schemaVersion\":1,\"title\":\"Review With Nav\"}",
        sample_b64,
    );
    const html = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, output_path, allocator, .limited(32 * 1024 * 1024));
    defer allocator.free(html);

    const expected_tag = "  <script type=\"application/gzip+base64\" id=\"nav-data\">" ++ sample_b64 ++ "</script>\n";
    try expectContains(html, expected_tag);

    const review_pos = std.mem.indexOf(u8, html, "id=\"review-data\"").?;
    const nav_pos = std.mem.indexOf(u8, html, "id=\"nav-data\"").?;
    const title_pos = std.mem.indexOf(u8, html, "<title>Review With Nav</title>").?;
    try std.testing.expect(review_pos < nav_pos);
    try std.testing.expect(nav_pos < title_pos);
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) != null);
}

fn expectMissing(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) == null);
}
