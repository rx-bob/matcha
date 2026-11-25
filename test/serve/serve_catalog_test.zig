const std = @import("std");
const subject = @import("../../src/serve/serve_catalog.zig");
const ArtifactKind = subject.ArtifactKind;
const ArtifactMetadata = subject.ArtifactMetadata;
const Catalog = subject.Catalog;
const CatalogEntry = subject.CatalogEntry;
const ScanError = subject.ScanError;
const ScanResult = subject.ScanResult;
const ScanWarning = subject.ScanWarning;
const Scanner = subject.Scanner;
const buildCatalog = subject.buildCatalog;
const catalogJsonAlloc = subject.catalogJsonAlloc;
const classify = subject.classify;
const decodeScriptSafeJson = subject.decodeScriptSafeJson;
const freeEntries = subject.freeEntries;
const freeEntryMetadata = subject.freeEntryMetadata;
const freeScanResult = subject.freeScanResult;
const metadata_max_bytes = subject.metadata_max_bytes;
const scan = subject.scan;
const scan_ownership = subject.scan_ownership;
const writeCatalogJson = subject.writeCatalogJson;

test "classify detects plan marker" {
    try std.testing.expectEqual(ArtifactKind.plan, classify(
        \\<html><script type="application/json" id="plan-data">{"title":"x"}</script></html>
    ).?);
}

test "classify detects map marker" {
    try std.testing.expectEqual(ArtifactKind.map, classify(
        \\<html><script type="application/json" id="map-data">{"title":"x"}</script></html>
    ).?);
}

test "classify detects plan marker when id attribute comes first" {
    try std.testing.expectEqual(ArtifactKind.plan, classify(
        \\<html><script id="plan-data" type='application/json'>{"title":"x"}</script></html>
    ).?);
}

test "classify detects map marker in single-quoted script attributes" {
    try std.testing.expectEqual(ArtifactKind.map, classify(
        \\<html><script id='map-data' type='application/json'>{"title":"x"}</script></html>
    ).?);
}

test "classify accepts legacy id-only marker" {
    try std.testing.expectEqual(ArtifactKind.plan, classify(
        \\<html><script id="plan-data">{"title":"x"}</script></html>
    ).?);
}

test "classify prefers the first marker when both appear" {
    const html =
        \\<html><script type="application/json" id="plan-data"></script><script type="application/json" id="map-data"></script></html>
    ;
    try std.testing.expectEqual(ArtifactKind.plan, classify(html).?);
}

test "classify rejects unrelated html" {
    try std.testing.expect(classify("<html><body>nothing here</body></html>") == null);
}

test "classify rejects empty input" {
    try std.testing.expect(classify("") == null);
}

test "classify rejects false marker-like text outside the script element" {
    try std.testing.expect(classify("<p>id=\"plan-data\" but not in a script</p>") == null);
}

test "scan classifies nested plan and map html regardless of filename" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("project-a/sub");
    try tmp.dir.makePath("project-b");

    const plan_html =
        \\<!DOCTYPE html><html><head></head><body>
        \\  <script type="application/json" id="plan-data">{"title":"Plan A"}</script>
        \\</body></html>
    ;
    const map_html =
        \\<!DOCTYPE html><html><head></head><body>
        \\  <script type="application/json" id="map-data">{"title":"Map B"}</script>
        \\</body></html>
    ;

    try tmp.dir.writeFile("project-a/sub/anything.html", plan_html);
    try tmp.dir.writeFile("project-b/other.html", map_html);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    var saw_plan = false;
    var saw_map = false;
    for (entries) |entry| {
        if (std.mem.endsWith(u8, entry.rel_path, "anything.html")) {
            try std.testing.expectEqual(ArtifactKind.plan, entry.kind);
            saw_plan = true;
        } else if (std.mem.endsWith(u8, entry.rel_path, "other.html")) {
            try std.testing.expectEqual(ArtifactKind.map, entry.kind);
            saw_map = true;
        } else {
            try std.testing.expect(false);
        }
    }
    try std.testing.expect(saw_plan);
    try std.testing.expect(saw_map);
}

test "scan omits unrelated html and non-html files" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile("unrelated.html", "<html><body>no marker</body></html>");
    try tmp.dir.writeFile("notes.txt", "id=\"plan-data\" in a text file");
    try tmp.dir.writeFile("plan.html",
        \\<html><script type="application/json" id="plan-data">{}</script></html>
    );

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("plan.html", entries[0].rel_path);
    try std.testing.expectEqual(ArtifactKind.plan, entries[0].kind);
}

test "scan rejects marker-like text outside the embedded script element" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile("decoy.html",
        \\<html><body><p>id="plan-data"</p></body></html>
    );

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 0), entries.len);
}

test "scan applies case-insensitive html extension" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile("UPPER.HTML",
        \\<html><script type="application/json" id="plan-data">{}</script></html>
    );

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("UPPER.HTML", entries[0].rel_path);
}

test "scan normalizes relative paths with forward slashes" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("nested/deep");
    try tmp.dir.writeFile("nested/deep/plan.html",
        \\<html><script type="application/json" id="plan-data">{}</script></html>
    );

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("nested/deep/plan.html", entries[0].rel_path);
    try std.testing.expect(std.mem.indexOfScalar(u8, entries[0].rel_path, '\\') == null);
}

test "scan entries contain metadata only and no html body" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const body_payload = "UNIQUE_BODY_MARKER_SHOULD_NOT_LEAK";
    const html = "<html><script type=\"application/json\" id=\"plan-data\">{}</script><body>" ++
        body_payload ++ "</body></html>";
    try tmp.dir.writeFile("plan.html", html);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expect(entries[0].size > 0);
    for (entries) |entry| {
        try std.testing.expect(std.mem.indexOf(u8, entry.rel_path, body_payload) == null);
    }
}

test "scan skips hidden administrative directories" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath(".git");
    try tmp.dir.makePath("visible");
    try tmp.dir.writeFile(".git/hidden.html",
        \\<html><script type="application/json" id="plan-data">{}</script></html>
    );
    try tmp.dir.writeFile("visible/plan.html",
        \\<html><script type="application/json" id="plan-data">{}</script></html>
    );

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("visible/plan.html", entries[0].rel_path);
}

test "scan skips symlinks that point outside the root" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var outside = std.testing.tmpDir(.{});
    defer outside.cleanup();
    try outside.dir.writeFile("outside.html",
        \\<html><script type="application/json" id="plan-data">{}</script></html>
    );

    const target = try std.fmt.allocPrint(allocator, "{s}/outside.html", .{outside.dir.path.?});
    defer allocator.free(target);

    tmp.dir.symLink(target, "link.html", .{}) catch return;
    tmp.dir.symLink(outside.dir.path.?, "linkdir", .{}) catch return;

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    for (entries) |entry| {
        try std.testing.expect(!std.mem.eql(u8, entry.rel_path, "link.html"));
        try std.testing.expect(!std.mem.startsWith(u8, entry.rel_path, "linkdir"));
    }
}

test "scan does not retain artifact bodies in the catalog" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const leak_marker = "LEAK_CHECK_TOKEN";
    try tmp.dir.writeFile("plan.html", "<html><script type=\"application/json\" id=\"plan-data\">{}</script>" ++
        leak_marker ++ "</html>");
    try tmp.dir.writeFile("map.html", "<html><script type=\"application/json\" id=\"map-data\">{}</script>" ++
        leak_marker ++ "</html>");

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 2), entries.len);
    for (entries) |entry| {
        try std.testing.expect(std.mem.indexOf(u8, entry.rel_path, leak_marker) == null);
        try std.testing.expect(entry.rel_path.len > 0);
    }
}

test "scan extracts complete plan metadata" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload =
        \\{"title":"Plan Title","project":"alpha","status":"planned","generatedAt":"2026-07-24T10:00:00Z"}
    ;
    try writePlanFixture(tmp.dir, "plan.html", payload);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("Plan Title", entries[0].metadata.title.?);
    try std.testing.expectEqualStrings("alpha", entries[0].metadata.project.?);
    try std.testing.expectEqualStrings("planned", entries[0].metadata.status.?);
    try std.testing.expectEqualStrings("2026-07-24T10:00:00Z", entries[0].metadata.generated_at.?);
    try std.testing.expect(entries[0].metadata.diagram_kind == null);
}

test "scan extracts complete map metadata including diagram kind" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload =
        \\{"title":"Map Title","project":"beta","status":"draft","generatedAt":"2026-07-24T11:00:00Z","diagramKind":"class","elements":[]}
    ;
    try writeMapFixture(tmp.dir, "map.html", payload);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqual(ArtifactKind.map, entries[0].kind);
    try std.testing.expectEqualStrings("Map Title", entries[0].metadata.title.?);
    try std.testing.expectEqualStrings("beta", entries[0].metadata.project.?);
    try std.testing.expectEqualStrings("draft", entries[0].metadata.status.?);
    try std.testing.expectEqualStrings("2026-07-24T11:00:00Z", entries[0].metadata.generated_at.?);
    try std.testing.expectEqualStrings("class", entries[0].metadata.diagram_kind.?);
}

test "scan does not read diagramKind from plan artifacts" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload =
        \\{"title":"Plan","diagramKind":"class"}
    ;
    try writePlanFixture(tmp.dir, "plan.html", payload);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("Plan", entries[0].metadata.title.?);
    try std.testing.expect(entries[0].metadata.diagram_kind == null);
}

test "scan applies filename title fallback when title is missing" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload = "{}";
    try writePlanFixture(tmp.dir, "my-plan.html", payload);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("my-plan", entries[0].metadata.title.?);
    try std.testing.expect(entries[0].metadata.project == null);
    try std.testing.expect(entries[0].metadata.status == null);
}

test "scan applies filename title fallback when title is empty string" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload = "{\"title\":\"\"}";
    try writePlanFixture(tmp.dir, "empty-title.html", payload);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("empty-title", entries[0].metadata.title.?);
}

test "group follows embedded project before directory before ungrouped" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("nested/dir");

    try writePlanFixture(tmp.dir, "nested/dir/a.html",
        \\{"title":"A","project":"embedded-project"}
    );
    try writePlanFixture(tmp.dir, "nested/dir/b.html",
        \\{"title":"B"}
    );
    try writePlanFixture(tmp.dir, "c.html",
        \\{"title":"C"}
    );

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 3), entries.len);
    for (entries) |entry| {
        if (std.mem.endsWith(u8, entry.rel_path, "a.html")) {
            try std.testing.expectEqualStrings("embedded-project", entry.group());
        } else if (std.mem.endsWith(u8, entry.rel_path, "b.html")) {
            try std.testing.expectEqualStrings("nested", entry.group());
        } else if (std.mem.eql(u8, entry.rel_path, "c.html")) {
            try std.testing.expectEqualStrings("Ungrouped", entry.group());
        }
    }
}

test "group ignores empty embedded project and falls back to directory" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("real-dir");
    try writePlanFixture(tmp.dir, "real-dir/a.html",
        \\{"title":"A","project":""}
    );

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("real-dir", entries[0].group());
}

test "scan records a warning for malformed json metadata and keeps the entry" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload = "{not valid json";
    try writePlanFixture(tmp.dir, "bad.html", payload);
    try writePlanFixture(tmp.dir, "good.html",
        \\{"title":"Good"}
    );

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);

    try std.testing.expectEqual(@as(usize, 2), result.entries.len);
    try std.testing.expect(result.warnings.len >= 1);
    var saw_bad_warning = false;
    for (result.warnings) |warning| {
        if (std.mem.endsWith(u8, warning.rel_path, "bad.html")) {
            try std.testing.expect(warning.reason.len > 0);
            saw_bad_warning = true;
        }
    }
    try std.testing.expect(saw_bad_warning);
}

test "scan records a warning for missing closing script tag" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const html = "<html><script type=\"application/json\" id=\"plan-data\">{\"title\":\"X\"";
    try tmp.dir.writeFile("unclosed.html", html);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);

    try std.testing.expectEqual(@as(usize, 1), result.entries.len);
    try std.testing.expect(result.warnings.len >= 1);
}

test "scan decodes script-safe escaped less-than characters" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload = "{\"title\":\"has \\u003cscript\\u003e tag\",\"project\":\"p\"}";
    try writePlanFixture(tmp.dir, "escaped.html", payload);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("has <script> tag", entries[0].metadata.title.?);
    try std.testing.expectEqualStrings("p", entries[0].metadata.project.?);
}

test "scan ignores deceptive duplicate markers outside the metadata block" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload = "{\"title\":\"Real Title\"}";
    const html = "<html><body>" ++
        "<script type=\"application/json\" id=\"plan-data\">\n" ++ payload ++ "\n</script>" ++
        "<p>type=\"application/json\" id=\"plan-data\"</p></body></html>";
    try tmp.dir.writeFile("dup.html", html);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("Real Title", entries[0].metadata.title.?);
}

test "scan rejects oversized embedded metadata with a warning" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var huge_payload: std.ArrayList(u8) = .empty;
    defer huge_payload.deinit(allocator);
    try huge_payload.appendSlice(allocator, "{\"title\":\"Big\",\"junk\":\"");
    while (huge_payload.items.len < metadata_max_bytes + 1024) {
        try huge_payload.appendSlice(allocator, "x");
    }
    try huge_payload.appendSlice(allocator, "\"}");

    const html = "<html><body>" ++
        "<script type=\"application/json\" id=\"plan-data\">\n" ++
        huge_payload.items ++ "\n</script></body></html>";
    try tmp.dir.writeFile("huge.html", html);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);

    try std.testing.expectEqual(@as(usize, 1), result.entries.len);
    try std.testing.expect(result.warnings.len >= 1);
}

test "scan extracts metadata against renderer-produced plan fixture" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const output_path = try std.fmt.allocPrint(allocator, "{s}/rendered-plan.html", .{tmp.dir.path.?});
    defer allocator.free(output_path);

    const render_html = @import("../../src/render/render_html.zig");
    try render_html.writePlanHtml(
        std.testing.io,
        output_path,
        "Rendered Plan Title",
        "{\"title\":\"Rendered Plan Title\",\"project\":\"matcha\",\"status\":\"planned\",\"generatedAt\":\"2026-07-24T00:00:00Z\"}",
    );

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqual(ArtifactKind.plan, entries[0].kind);
    try std.testing.expectEqualStrings("Rendered Plan Title", entries[0].metadata.title.?);
    try std.testing.expectEqualStrings("matcha", entries[0].metadata.project.?);
    try std.testing.expectEqualStrings("planned", entries[0].metadata.status.?);
    try std.testing.expectEqualStrings("2026-07-24T00:00:00Z", entries[0].metadata.generated_at.?);
}

test "scan extracts metadata against renderer-produced map fixture" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const output_path = try std.fmt.allocPrint(allocator, "{s}/rendered-map.html", .{tmp.dir.path.?});
    defer allocator.free(output_path);

    const render_html = @import("../../src/render/render_html.zig");
    try render_html.writeMapHtml(
        std.testing.io,
        output_path,
        "Rendered Map Title",
        "{\"title\":\"Rendered Map Title\",\"project\":\"matcha\",\"status\":\"draft\",\"generatedAt\":\"2026-07-24T01:00:00Z\",\"diagramKind\":\"class\",\"elements\":[]}",
    );

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqual(ArtifactKind.map, entries[0].kind);
    try std.testing.expectEqualStrings("Rendered Map Title", entries[0].metadata.title.?);
    try std.testing.expectEqualStrings("matcha", entries[0].metadata.project.?);
    try std.testing.expectEqualStrings("draft", entries[0].metadata.status.?);
    try std.testing.expectEqualStrings("2026-07-24T01:00:00Z", entries[0].metadata.generated_at.?);
    try std.testing.expectEqualStrings("class", entries[0].metadata.diagram_kind.?);
}

test "scan skips nested arrays and objects while reading top-level keys" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);
    try payload.appendSlice(allocator,
        \\{"title":"Top","project":"p","status":"ready","generatedAt":"2026-01-01T00:00:00Z","bigNested":
    );
    try payload.appendSlice(allocator, "{\"a\":[");
    var i: usize = 0;
    while (i < 500) : (i += 1) {
        if (i > 0) try payload.appendSlice(allocator, ",");
        try payload.appendSlice(allocator, "{\"k\":[1,2,3]}");
    }
    try payload.appendSlice(allocator, "]} }");

    try writePlanFixture(tmp.dir, "nested.html", payload.items);

    const result = try scan(std.testing.io, allocator, tmp.dir.path.?);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("Top", entries[0].metadata.title.?);
    try std.testing.expectEqualStrings("p", entries[0].metadata.project.?);
    try std.testing.expectEqualStrings("ready", entries[0].metadata.status.?);
}

test "decodeScriptSafeJson reverses matcha escapes" {
    const allocator = std.testing.allocator;
    const input = "before\\u003cmid\\u003eafter\\u003C/script\\u003E";
    const decoded = try decodeScriptSafeJson(allocator, input);
    defer allocator.free(decoded);
    try std.testing.expectEqualStrings("before<mid>after</script>", decoded);
}

test "decodeScriptSafeJson passes through non-escaped content" {
    const allocator = std.testing.allocator;
    const input = "plain text with unicode \u{1f600} and backslash-n \\n";
    const decoded = try decodeScriptSafeJson(allocator, input);
    defer allocator.free(decoded);
    try std.testing.expectEqualStrings(input, decoded);
}

test "buildCatalog sorts entries by group, kind, then rel_path" {
    const allocator = std.testing.allocator;
    const result = try cannedResult(allocator, &.{
        .{ .rel_path = "z/top.html", .kind = .plan, .size = 1, .mtime = .zero },
        .{ .rel_path = "a/sub/plan.html", .kind = .plan, .size = 1, .mtime = .zero, .metadata = .{ .project = "alpha" } },
        .{ .rel_path = "a/sub/map.html", .kind = .map, .size = 1, .mtime = .zero, .metadata = .{ .project = "alpha" } },
        .{ .rel_path = "a/plan.html", .kind = .plan, .size = 1, .mtime = .zero },
    });
    const catalog = try buildCatalog(allocator, result);
    defer catalog.deinit(allocator);

    try std.testing.expectEqualStrings("alpha", catalog.entries[0].group());
    try std.testing.expectEqual(ArtifactKind.plan, catalog.entries[0].kind);
    try std.testing.expectEqualStrings("a/sub/plan.html", catalog.entries[0].rel_path);

    try std.testing.expectEqualStrings("alpha", catalog.entries[1].group());
    try std.testing.expectEqual(ArtifactKind.map, catalog.entries[1].kind);
    try std.testing.expectEqualStrings("a/sub/map.html", catalog.entries[1].rel_path);

    try std.testing.expectEqualStrings("a", catalog.entries[2].group());
    try std.testing.expectEqualStrings("a/plan.html", catalog.entries[2].rel_path);

    try std.testing.expectEqualStrings("Ungrouped", catalog.entries[3].group());
    try std.testing.expectEqualStrings("z/top.html", catalog.entries[3].rel_path);
}

test "writeCatalogJson produces sorted JSON with no absolute paths" {
    const allocator = std.testing.allocator;
    const result = try cannedResult(allocator, &.{
        .{ .rel_path = "proj/plan.html", .kind = .plan, .size = 4096, .mtime = .{ .nanoseconds = 1753000000000000000 }, .metadata = .{ .title = "Plan One", .project = "proj", .status = "planned", .generated_at = "2026-07-24T00:00:00Z" } },
        .{ .rel_path = "proj/map.html", .kind = .map, .size = 8192, .mtime = .{ .nanoseconds = 1753000000000000001 }, .metadata = .{ .title = "Map One", .project = "proj", .diagram_kind = "class" } },
    });
    const catalog = try buildCatalog(allocator, result);
    defer catalog.deinit(allocator);

    const json = try catalogJsonAlloc(allocator, catalog);
    defer allocator.free(json);

    try std.testing.expect(std.mem.indexOf(u8, json, "/tmp/") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "/Users/") == null);

    const plan_pos = std.mem.indexOf(u8, json, "plan.html").?;
    const map_pos = std.mem.indexOf(u8, json, "map.html").?;
    try std.testing.expect(plan_pos < map_pos);

    try std.testing.expect(std.mem.indexOf(u8, json, "\"projects\":[") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"name\":\"proj\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"kind\":\"plan\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"kind\":\"map\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"diagramKind\":\"class\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"generatedAt\":\"2026-07-24T00:00:00Z\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"warnings\":[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"url\":\"/artifacts/proj/plan.html\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"url\":\"/artifacts/proj/map.html\"") != null);
}

test "writeCatalogJson emits a valid empty projects shape" {
    const allocator = std.testing.allocator;
    const result = try cannedResult(allocator, &.{});
    const catalog = try buildCatalog(allocator, result);
    defer catalog.deinit(allocator);

    const json = try catalogJsonAlloc(allocator, catalog);
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"name\":\"Ungrouped\",\"artifacts\":[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"warnings\":[]") != null);
}

test "writeCatalogJson omits absent optional metadata" {
    const allocator = std.testing.allocator;
    const result = try cannedResult(allocator, &.{
        .{ .rel_path = "x/plan.html", .kind = .plan, .size = 1, .mtime = .zero },
    });
    const catalog = try buildCatalog(allocator, result);
    defer catalog.deinit(allocator);

    const json = try catalogJsonAlloc(allocator, catalog);
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"title\":\"plan\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"project\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"status\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"generatedAt\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"diagramKind\"") == null);
}

test "Catalog.findEntry locates recognized artifacts and rejects others" {
    const allocator = std.testing.allocator;
    const result = try cannedResult(allocator, &.{
        .{ .rel_path = "proj/plan.html", .kind = .plan, .size = 1, .mtime = .zero },
        .{ .rel_path = "proj/map.html", .kind = .map, .size = 1, .mtime = .zero },
        .{ .rel_path = "other/x.html", .kind = .plan, .size = 1, .mtime = .zero },
    });
    const catalog = try buildCatalog(allocator, result);
    defer catalog.deinit(allocator);

    try std.testing.expect(catalog.findEntry("proj/plan.html") != null);
    try std.testing.expect(catalog.findEntry("proj/map.html") != null);
    try std.testing.expect(catalog.findEntry("other/x.html") != null);
    try std.testing.expect(catalog.findEntry("plain.html") == null);
    try std.testing.expect(catalog.findEntry("proj/missing.html") == null);
    try std.testing.expect(catalog.findEntry("") == null);
    try std.testing.expect(catalog.findEntry("../escape.html") == null);
}

test "scanner publishes initial catalog before start" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResult(allocator, &.{
        .{ .rel_path = "a/plan.html", .kind = .plan, .size = 1, .mtime = .zero },
    });
    try source.results.append(allocator, r0);

    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.initialScan();
    defer scanner.stop();

    var guard = scanner.snapshotLock();
    defer guard.release();
    const catalog = guard.get() orelse return error.NoCatalog;
    try std.testing.expectEqual(@as(usize, 1), catalog.entries.len);
    try std.testing.expectEqualStrings("a/plan.html", catalog.entries[0].rel_path);
}

test "scanner reflects added, changed, and deleted artifacts across scans" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResult(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 10, .mtime = .zero, .metadata = .{ .title = "A" } },
    });
    try source.results.append(allocator, r0);
    const r1 = try cannedResult(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 99, .mtime = .zero, .metadata = .{ .title = "A" } },
        .{ .rel_path = "p/b.html", .kind = .map, .size = 20, .mtime = .zero, .metadata = .{ .title = "B" } },
    });
    try source.results.append(allocator, r1);
    const r2 = try cannedResult(allocator, &.{
        .{ .rel_path = "p/b.html", .kind = .map, .size = 20, .mtime = .zero, .metadata = .{ .title = "B" } },
    });
    try source.results.append(allocator, r2);

    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.initialScan();
    defer scanner.stop();

    {
        var guard = scanner.snapshotLock();
        defer guard.release();
        const catalog = guard.get().?;
        try std.testing.expectEqual(@as(usize, 1), catalog.entries.len);
        try std.testing.expectEqual(@as(u64, 10), catalog.entries[0].size);
    }

    scanner.runScan();
    {
        var guard = scanner.snapshotLock();
        defer guard.release();
        const catalog = guard.get().?;
        try std.testing.expectEqual(@as(usize, 2), catalog.entries.len);
        try std.testing.expectEqual(ArtifactKind.plan, catalog.entries[0].kind);
        try std.testing.expectEqual(@as(u64, 99), catalog.entries[0].size);
        try std.testing.expectEqual(ArtifactKind.map, catalog.entries[1].kind);
    }

    scanner.runScan();
    {
        var guard = scanner.snapshotLock();
        defer guard.release();
        const catalog = guard.get().?;
        try std.testing.expectEqual(@as(usize, 1), catalog.entries.len);
        try std.testing.expectEqual(ArtifactKind.map, catalog.entries[0].kind);
    }
}

test "scanner keeps prior catalog when a scan fails" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResult(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    });
    try source.results.append(allocator, r0);
    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.initialScan();
    defer scanner.stop();

    scanner.runScan();
    try std.testing.expect(scanner.last_scan_failed);

    var guard = scanner.snapshotLock();
    defer guard.release();
    const catalog = guard.get().?;
    try std.testing.expectEqual(@as(usize, 1), catalog.entries.len);
}

test "scanner does not overlap slow scans" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResult(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    });
    try source.results.append(allocator, r0);
    const r1 = try cannedResult(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 2, .mtime = .zero },
    });
    try source.results.append(allocator, r1);

    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.initialScan();
    defer scanner.stop();

    source.block_until_release.store(true, .release);

    try scanner.start();

    var waited: usize = 0;
    while (source.scan_count.load(.monotonic) < 2 and waited < 1000) : (waited += 1) {
        std.Thread.yield() catch {};
    }
    try std.testing.expect(source.in_progress.load(.acquire));

    source.released.broadcast(std.testing.io);
    scanner.stop();

    try std.testing.expect(source.scan_count.load(.monotonic) >= 2);
}

test "scanner stop joins the worker and releases the snapshot" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResult(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    });
    try source.results.append(allocator, r0);

    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.initialScan();
    try scanner.start();
    scanner.stop();

    try std.testing.expect(scanner.current == null);
    try std.testing.expect(scanner.thread == null);
}

test "scanner reports new warnings on first successful scan" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResultWithWarnings(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    }, &.{
        .{ .rel_path = "bad.html", .reason = "malformed json metadata" },
    });
    try source.results.append(allocator, r0);

    var cap = DiagCapture.init();
    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.enableDiagnostics(&cap.writer);
    scanner.initialScan();
    defer scanner.stop();

    const out = cap.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "matcha serve: warning: bad.html: malformed json metadata") != null);
}

test "scanner deduplicates unchanged warnings across scans" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResultWithWarnings(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    }, &.{
        .{ .rel_path = "bad.html", .reason = "malformed json metadata" },
    });
    try source.results.append(allocator, r0);
    const r1 = try cannedResultWithWarnings(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    }, &.{
        .{ .rel_path = "bad.html", .reason = "malformed json metadata" },
    });
    try source.results.append(allocator, r1);

    var cap = DiagCapture.init();
    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.enableDiagnostics(&cap.writer);
    scanner.initialScan();
    defer scanner.stop();

    const after_first = cap.writer.end;
    scanner.runScan();
    const after_second = cap.writer.end;

    const second_output = cap.buffer[after_first..after_second];
    try std.testing.expectEqual(@as(usize, 0), second_output.len);
}

test "scanner reports a warning that changes reason" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResultWithWarnings(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    }, &.{
        .{ .rel_path = "bad.html", .reason = "malformed json metadata" },
    });
    try source.results.append(allocator, r0);
    const r1 = try cannedResultWithWarnings(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    }, &.{
        .{ .rel_path = "bad.html", .reason = "missing closing script tag" },
    });
    try source.results.append(allocator, r1);

    var cap = DiagCapture.init();
    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.enableDiagnostics(&cap.writer);
    scanner.initialScan();
    defer scanner.stop();

    const after_first = cap.writer.end;
    scanner.runScan();
    const second_output = cap.buffer[after_first..cap.writer.end];
    try std.testing.expect(std.mem.indexOf(u8, second_output, "missing closing script tag") != null);
}

test "scanner reports a warning that reappears after disappearing" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResultWithWarnings(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    }, &.{
        .{ .rel_path = "bad.html", .reason = "malformed json metadata" },
    });
    try source.results.append(allocator, r0);
    const r1 = try cannedResultWithWarnings(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    }, &.{});
    try source.results.append(allocator, r1);
    const r2 = try cannedResultWithWarnings(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    }, &.{
        .{ .rel_path = "bad.html", .reason = "malformed json metadata" },
    });
    try source.results.append(allocator, r2);

    var cap = DiagCapture.init();
    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.enableDiagnostics(&cap.writer);
    scanner.initialScan();
    defer scanner.stop();

    const after_first = cap.writer.end;
    scanner.runScan();
    const after_second = cap.writer.end;
    scanner.runScan();
    const after_third = cap.writer.end;

    try std.testing.expectEqual(@as(usize, 0), cap.buffer[after_first..after_second].len);
    const third = cap.buffer[after_second..after_third];
    try std.testing.expect(std.mem.indexOf(u8, third, "warning: bad.html: malformed json metadata") != null);
}

test "scanner reports scan failure once and recovery once" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResult(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    });
    try source.results.append(allocator, r0);
    const r3 = try cannedResult(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 2, .mtime = .zero },
    });
    try source.results.append(allocator, r3);

    var cap = DiagCapture.init();
    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.enableDiagnostics(&cap.writer);
    scanner.initialScan();
    defer scanner.stop();

    const after_initial = cap.writer.end;
    scanner.runScan();
    const after_first_failure = cap.writer.end;
    scanner.runScan();
    const after_second_failure = cap.writer.end;
    scanner.runScan();
    const after_recovery = cap.writer.end;

    const failure_out = cap.buffer[after_initial..after_first_failure];
    try std.testing.expect(std.mem.indexOf(u8, failure_out, "matcha serve: scan failed") != null);
    try std.testing.expectEqual(@as(usize, 0), cap.buffer[after_first_failure..after_second_failure].len);
    const recovery_out = cap.buffer[after_second_failure..after_recovery];
    try std.testing.expect(std.mem.indexOf(u8, recovery_out, "matcha serve: scan recovered") != null);
}

test "scanner keeps prior catalog on scan failure and recovers automatically" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResult(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    });
    try source.results.append(allocator, r0);
    const r1 = try cannedResult(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 42, .mtime = .zero },
    });
    try source.results.append(allocator, r1);

    var cap = DiagCapture.init();
    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.enableDiagnostics(&cap.writer);
    scanner.initialScan();
    defer scanner.stop();

    scanner.runScan();
    try std.testing.expect(scanner.last_scan_failed);

    {
        var guard = scanner.snapshotLock();
        defer guard.release();
        const catalog = guard.get().?;
        try std.testing.expectEqual(@as(usize, 1), catalog.entries.len);
    }

    scanner.runScan();
    try std.testing.expect(!scanner.last_scan_failed);
    {
        var guard = scanner.snapshotLock();
        defer guard.release();
        const catalog = guard.get().?;
        try std.testing.expectEqual(@as(u64, 42), catalog.entries[0].size);
    }
}

test "scanner diagnostics never print embedded document contents" {
    const allocator = std.testing.allocator;
    var source: FakeScanSource = .{ .io = std.testing.io, .allocator = allocator };
    defer source.deinit();
    fake_scan_state = &source;
    defer fake_scan_state = null;

    const r0 = try cannedResultWithWarnings(allocator, &.{
        .{ .rel_path = "p/a.html", .kind = .plan, .size = 1, .mtime = .zero },
    }, &.{
        .{ .rel_path = "bad.html", .reason = "malformed json metadata" },
    });
    try source.results.append(allocator, r0);

    var cap = DiagCapture.init();
    var scanner = Scanner.init(std.testing.io, allocator, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.enableDiagnostics(&cap.writer);
    scanner.initialScan();
    defer scanner.stop();

    const out = cap.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "/tmp/test") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "{\"title\"") == null);
}

pub fn writePlanFixture(dir: std.Io.Dir, name: []const u8, json_payload: []const u8) !void {
    const html = "<html><head><title>x</title></head><body>" ++
        "<script type=\"application/json\" id=\"plan-data\">\n" ++
        json_payload ++
        "\n  </script></body></html>";
    try dir.writeFile(name, html);
}

pub fn writeMapFixture(dir: std.Io.Dir, name: []const u8, json_payload: []const u8) !void {
    const html = "<html><head><title>x</title></head><body>" ++
        "<script type=\"application/json\" id=\"map-data\">\n" ++
        json_payload ++
        "\n  </script></body></html>";
    try dir.writeFile(name, html);
}

pub const FakeScanSource = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    next: usize = 0,
    results: std.ArrayList(ScanResult) = .empty,
    in_progress: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    scan_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    block_until_release: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    released: std.Io.Condition = .init,

    fn deinit(self: *FakeScanSource) void {
        for (self.results.items) |r| freeScanResult(self.allocator, r);
        self.results.deinit(self.allocator);
    }

    fn scanFn(io: std.Io, allocator: std.mem.Allocator, root: []const u8) ScanError!ScanResult {
        _ = root;
        const self = fake_scan_state orelse return error.Unexpected;
        _ = io;
        _ = allocator;

        const prev = self.in_progress.swap(true, .acq_rel);
        if (prev) {
            std.debug.panic("overlapping scan detected", .{});
        }
        _ = self.scan_count.fetchAdd(1, .monotonic);

        if (self.block_until_release.load(.acquire)) {
            self.released.waitUncancelable(self.io, &overlap_mutex);
        }

        self.in_progress.store(false, .release);

        const idx = self.next;
        self.next += 1;
        if (idx >= self.results.items.len) return error.Unexpected;
        const canned = self.results.items[idx];
        return dupeScanResult(self.allocator, canned) catch return error.OutOfMemory;
    }
};

pub var fake_scan_state: ?*FakeScanSource = null;
var overlap_mutex: std.Io.Mutex = .init;

fn dupeScanResult(allocator: std.mem.Allocator, result: ScanResult) !ScanResult {
    var entries: std.ArrayList(CatalogEntry) = .empty;
    errdefer {
        for (entries.items) |e| {
            freeEntryMetadata(allocator, e);
            allocator.free(e.rel_path);
        }
        entries.deinit(allocator);
    }
    for (result.entries) |entry| {
        const rel = try allocator.dupe(u8, entry.rel_path);
        errdefer allocator.free(rel);
        var md: ArtifactMetadata = .{};
        errdefer freeEntryMetadata(allocator, .{ .rel_path = "", .kind = entry.kind, .size = entry.size, .mtime = entry.mtime, .metadata = md });
        if (entry.metadata.title) |s| md.title = try allocator.dupe(u8, s);
        if (entry.metadata.project) |s| md.project = try allocator.dupe(u8, s);
        if (entry.metadata.status) |s| md.status = try allocator.dupe(u8, s);
        if (entry.metadata.generated_at) |s| md.generated_at = try allocator.dupe(u8, s);
        if (entry.metadata.diagram_kind) |s| md.diagram_kind = try allocator.dupe(u8, s);
        try entries.append(allocator, .{
            .rel_path = rel,
            .kind = entry.kind,
            .size = entry.size,
            .mtime = entry.mtime,
            .metadata = md,
        });
    }

    var warnings: std.ArrayList(ScanWarning) = .empty;
    errdefer {
        for (warnings.items) |w| {
            allocator.free(w.rel_path);
            allocator.free(w.reason);
        }
        warnings.deinit(allocator);
    }
    for (result.warnings) |w| {
        const rel = try allocator.dupe(u8, w.rel_path);
        errdefer allocator.free(rel);
        const reason = try allocator.dupe(u8, w.reason);
        errdefer allocator.free(reason);
        try warnings.append(allocator, .{ .rel_path = rel, .reason = reason });
    }

    const owned = try scan_ownership.takeTwoSlices(allocator, &entries, &warnings, freeEntries);
    return .{ .entries = owned.first, .warnings = owned.second };
}

pub fn cannedResult(allocator: std.mem.Allocator, entries: []const CatalogEntry) !ScanResult {
    var owned: std.ArrayList(CatalogEntry) = .empty;
    errdefer {
        for (owned.items) |e| {
            freeEntryMetadata(allocator, e);
            allocator.free(e.rel_path);
        }
        owned.deinit(allocator);
    }
    for (entries) |entry| {
        const rel = try allocator.dupe(u8, entry.rel_path);
        errdefer allocator.free(rel);
        var md: ArtifactMetadata = .{};
        errdefer freeEntryMetadata(allocator, .{ .rel_path = "", .kind = entry.kind, .size = entry.size, .mtime = entry.mtime, .metadata = md });
        if (entry.metadata.title) |s| md.title = try allocator.dupe(u8, s);
        if (entry.metadata.project) |s| md.project = try allocator.dupe(u8, s);
        if (entry.metadata.status) |s| md.status = try allocator.dupe(u8, s);
        if (entry.metadata.generated_at) |s| md.generated_at = try allocator.dupe(u8, s);
        if (entry.metadata.diagram_kind) |s| md.diagram_kind = try allocator.dupe(u8, s);
        try owned.append(allocator, .{
            .rel_path = rel,
            .kind = entry.kind,
            .size = entry.size,
            .mtime = entry.mtime,
            .metadata = md,
        });
    }
    return .{ .entries = try owned.toOwnedSlice(allocator), .warnings = &.{} };
}

fn freeCannedResult(allocator: std.mem.Allocator, result: ScanResult) void {
    freeScanResult(allocator, result);
}

pub fn cannedResultWithWarnings(
    allocator: std.mem.Allocator,
    entries: []const CatalogEntry,
    warnings: []const ScanWarning,
) !ScanResult {
    var result = try cannedResult(allocator, entries);
    errdefer freeScanResult(allocator, result);
    var owned: std.ArrayList(ScanWarning) = .empty;
    errdefer {
        for (owned.items) |w| {
            allocator.free(w.rel_path);
            allocator.free(w.reason);
        }
        owned.deinit(allocator);
    }
    for (warnings) |w| {
        const rel = try allocator.dupe(u8, w.rel_path);
        errdefer allocator.free(rel);
        const reason = try allocator.dupe(u8, w.reason);
        errdefer allocator.free(reason);
        try owned.append(allocator, .{ .rel_path = rel, .reason = reason });
    }
    result.warnings = try owned.toOwnedSlice(allocator);
    return result;
}

pub const DiagCapture = struct {
    buffer: [4096]u8 = undefined,
    writer: std.Io.Writer = .{ .context = undefined },

    fn init() DiagCapture {
        var cap: DiagCapture = .{};
        cap.writer = .fixed(&cap.buffer);
        return cap;
    }

    fn written(self: *const DiagCapture) []const u8 {
        return self.buffer[0..self.writer.end];
    }
};
