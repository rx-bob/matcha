const std = @import("std");
const subject = @import("../../src/render/render_html.zig");
const assets = subject.assets;
const defaultInput = subject.defaultInput;
const defaultOutput = subject.defaultOutput;
const writeMapHtml = subject.writeMapHtml;
const writeMapHtmlWithAssets = subject.writeMapHtmlWithAssets;
const writePlanHtml = subject.writePlanHtml;

test "html renderer defaults match current CLI" {
    try std.testing.expectEqualStrings("examples/sample_plan.json", defaultInput(.plan));
    try std.testing.expectEqualStrings("dist/map.html", defaultOutput(.map));
}

test "plan HTML render emits required markers and title" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const output_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/plan.html", .{tmp.sub_path});
    defer allocator.free(output_path);

    try writePlanHtml(
        std.testing.io,
        output_path,
        "Plan Fixture",
        "{\"title\":\"Plan Fixture\",\"extra_field\":\"kept\"}",
    );

    var file = try tmp.dir.openFile(std.testing.io, "plan.html", .{});
    defer file.close(std.testing.io);

    const html = try file.readToEndAlloc(std.testing.io, allocator, 2 * 1024 * 1024);
    defer allocator.free(html);

    try std.testing.expect(std.mem.indexOf(u8, html, "<title>Plan Fixture</title>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<html lang=\"en\" data-design=\"uji\" data-theme=\"light\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<div id=\"plan-root\"></div>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "id=\"plan-data\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "window.PLAN_DATA") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "id=\"dynamic-favicon\"") != null);
    inline for (.{ "coral", "chonk", "eva-01", "uji" }) |design| {
        try std.testing.expect(std.mem.indexOf(u8, html, "data-favicon-" ++ design ++ "=\"data:image/png;base64,") != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, html, "matcha-plan-design") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "matcha-eva-theme") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "\"extra_field\":\"kept\"") != null);

    try std.testing.expect(std.mem.indexOf(u8, html, "matcha-plan-theme") == null);
    for (assets.themes) |theme| {
        try std.testing.expect(std.mem.indexOf(u8, html, theme.name) == null);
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

    const output_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/plan.html", .{tmp.sub_path});
    defer allocator.free(output_path);

    try writePlanHtml(
        std.testing.io,
        output_path,
        "</script><script>alert(1)</script>",
        "{\"title\":\"</script><script>alert(1)</script>\"}",
    );

    var file = try tmp.dir.openFile(std.testing.io, "plan.html", .{});
    defer file.close(std.testing.io);

    const html = try file.readToEndAlloc(std.testing.io, allocator, 2 * 1024 * 1024);
    defer allocator.free(html);

    try std.testing.expect(std.mem.indexOf(u8, html, "\\u003c/script\\u003e\\u003cscript\\u003ealert(1)\\u003c/script\\u003e") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<script>alert(1)</script>") == null);
}

test "map HTML render emits required markers and title" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const output_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/map.html", .{tmp.sub_path});
    defer allocator.free(output_path);

    try writeMapHtml(
        std.testing.io,
        output_path,
        "Map Fixture",
        "{\"title\":\"Map Fixture\",\"kind\":\"class\",\"elements\":[]}",
    );

    var file = try tmp.dir.openFile(std.testing.io, "map.html", .{});
    defer file.close(std.testing.io);

    const html = try file.readToEndAlloc(std.testing.io, allocator, 1024 * 1024);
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

    const output_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/map.html", .{tmp.sub_path});
    defer allocator.free(output_path);

    try writeMapHtml(
        std.testing.io,
        output_path,
        "Scripty Map",
        "{\"title\":\"</script><script>alert(1)</script>\",\"kind\":\"class\"}",
    );

    var file = try tmp.dir.openFile(std.testing.io, "map.html", .{});
    defer file.close(std.testing.io);

    const html = try file.readToEndAlloc(std.testing.io, allocator, 1024 * 1024);
    defer allocator.free(html);

    try std.testing.expect(std.mem.indexOf(u8, html, "\\u003c/script\\u003e\\u003cscript\\u003ealert(1)\\u003c/script\\u003e") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<script>alert(1)</script>") == null);
}

test "map renderer supports optional map assets" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const output_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/map.html", .{tmp.sub_path});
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

    var file = try tmp.dir.openFile(std.testing.io, "map.html", .{});
    defer file.close(std.testing.io);

    const with_fixture = try file.readToEndAlloc(std.testing.io, allocator, 1024 * 1024);
    defer allocator.free(with_fixture);

    try std.testing.expect(std.mem.indexOf(u8, with_fixture, "window.__MATCHA_MAP_FIXTURE__ = true;") != null);
    try std.testing.expect(std.mem.indexOf(u8, with_fixture, ".fixture-map-style { color: red; }") != null);

    try writeMapHtmlWithAssets(
        std.testing.io,
        output_path,
        "Optional Asset Map",
        "{\"title\":\"Optional Asset Map\",\"kind\":\"class\"}",
        null,
        null,
    );

    file = try tmp.dir.openFile(std.testing.io, "map.html", .{});
    const without_fixture = try file.readToEndAlloc(std.testing.io, allocator, 1024 * 1024);
    defer allocator.free(without_fixture);

    try std.testing.expect(std.mem.indexOf(u8, without_fixture, ".fixture-map-style { color: red; }") == null);
    try std.testing.expect(std.mem.indexOf(u8, without_fixture, "window.__MATCHA_MAP_FIXTURE__ = true;") == null);
    try std.testing.expect(std.mem.indexOf(u8, without_fixture, ".map-viewport.svelte-o9f9lq") == null);
    try std.testing.expect(std.mem.indexOf(u8, without_fixture, "window.__svelte") == null);
}
