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

fn tmpRoot(allocator: std.mem.Allocator, tmp: *const std.testing.TmpDir) ![]u8 {
    const cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(cwd);
    return std.fmt.allocPrint(allocator, "{s}/.zig-cache/tmp/{s}", .{ cwd, tmp.sub_path });
}

fn makePath(tmp: *const std.testing.TmpDir, path: []const u8) !void {
    try tmp.dir.createDirPath(std.testing.io, path);
}

fn writeFile(tmp: *const std.testing.TmpDir, path: []const u8, data: []const u8) !void {
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
}

fn scanTmp(allocator: std.mem.Allocator, tmp: *const std.testing.TmpDir) !ScanResult {
    const root = try tmpRoot(allocator, tmp);
    defer allocator.free(root);
    return scan(std.testing.io, allocator, root);
}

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

test "classify detects review marker" {
    try std.testing.expectEqual(ArtifactKind.review, classify(
        \\<html><script type="application/json" id="review-data">{"schemaVersion":1}</script></html>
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
        \\<html><script type="application/json" id="plan-data">{}</script>
        \\<script type="application/json" id="map-data">{}</script></html>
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

    try makePath(&tmp, "project-a/sub");
    try makePath(&tmp, "project-b");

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

    try writeFile(&tmp, "project-a/sub/anything.html", plan_html);
    try writeFile(&tmp, "project-b/other.html", map_html);

    const result = try scanTmp(allocator, &tmp);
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

test "review scan caches validated checkout and primary language privately" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmpRoot(allocator, &tmp);
    defer allocator.free(root);
    const raw_patch = try allocator.alloc(u8, metadata_max_bytes + 1024);
    defer allocator.free(raw_patch);
    @memset(raw_patch, 'x');
    const json = try std.fmt.allocPrint(
        allocator,
        "{{\"title\":\"Review\",\"project\":\"billing-service\",\"generatedAt\":\"2026-11-30T00:00:00Z\",\"source\":{{\"checkoutRoot\":\"{s}\",\"prNumber\":42}},\"diff\":{{\"rawPatch\":\"{s}\",\"files\":[{{\"newPath\":\"src/Order.java\"}},{{\"newPath\":\"src/Controller.java\"}},{{\"newPath\":\"scripts/check.rb\"}}]}},\"reviews\":[{{\"findings\":[{{}},{{}}]}}]}}",
        .{ root, raw_patch },
    );
    defer allocator.free(json);
    const html = try std.fmt.allocPrint(allocator, "<script type=\"application/json\" id=\"review-data\">{s}</script>", .{json});
    defer allocator.free(html);
    try writeFile(&tmp, "review.html", html);

    const result = try scanTmp(allocator, &tmp);
    try std.testing.expectEqual(@as(usize, 1), result.entries.len);
    const entry = result.entries[0];
    try std.testing.expectEqual(ArtifactKind.review, entry.kind);
    try std.testing.expectEqualStrings(root, entry.metadata.checkout_root.?);
    try std.testing.expectEqualStrings("java", entry.metadata.review_language.?);
    try std.testing.expectEqualStrings("src/Order.java", entry.metadata.review_language_path.?);
    try std.testing.expectEqual(@as(?u32, 42), entry.metadata.pr_number);
    try std.testing.expectEqual(@as(?u32, 2), entry.metadata.finding_count);
    try std.testing.expectEqualStrings("2026-11-30T00:00:00Z", entry.metadata.generated_at.?);

    const catalog = try buildCatalog(allocator, result);
    defer catalog.deinit(allocator);
    const catalog_json = try catalogJsonAlloc(allocator, catalog);
    defer allocator.free(catalog_json);
    try std.testing.expect(std.mem.indexOf(u8, catalog_json, root) == null);
    try std.testing.expect(std.mem.indexOf(u8, catalog_json, "\"kind\":\"review\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, catalog_json, "\"prNumber\":42") != null);
    try std.testing.expect(std.mem.indexOf(u8, catalog_json, "\"findingCount\":2") != null);
}

test "scan omits unrelated html and non-html files" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(&tmp, "unrelated.html", "<html><body>no marker</body></html>");
    try writeFile(&tmp, "notes.txt", "id=\"plan-data\" in a text file");
    try writeFile(&tmp, "plan.html",
        \\<html><script type="application/json" id="plan-data">{}</script></html>
    );

    const result = try scanTmp(allocator, &tmp);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("plan.html", entries[0].rel_path);
    try std.testing.expectEqual(ArtifactKind.plan, entries[0].kind);
}

test "malformed review JSON adds a scan warning and preserves classification" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(&tmp, "review.html", "<script type=\"application/json\" id=\"review-data\">{broken}</script>");
    const result = try scanTmp(allocator, &tmp);
    defer freeScanResult(allocator, result);
    try std.testing.expectEqual(@as(usize, 1), result.entries.len);
    try std.testing.expectEqual(@as(usize, 1), result.warnings.len);
    try std.testing.expectEqualStrings("malformed json metadata", result.warnings[0].reason);
}

test "scan rejects marker-like text outside the embedded script element" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(&tmp, "decoy.html",
        \\<html><body><p>id="plan-data"</p></body></html>
    );

    const result = try scanTmp(allocator, &tmp);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 0), entries.len);
}

test "scan applies case-insensitive html extension" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(&tmp, "UPPER.HTML",
        \\<html><script type="application/json" id="plan-data">{}</script></html>
    );

    const result = try scanTmp(allocator, &tmp);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("UPPER.HTML", entries[0].rel_path);
}

test "scan normalizes relative paths with forward slashes" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try makePath(&tmp, "nested/deep");
    try writeFile(&tmp, "nested/deep/plan.html",
        \\<html><script type="application/json" id="plan-data">{}</script></html>
    );

    const result = try scanTmp(allocator, &tmp);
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
    try writeFile(&tmp, "plan.html", html);

    const result = try scanTmp(allocator, &tmp);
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

    try makePath(&tmp, ".git");
    try makePath(&tmp, "visible");
    try writeFile(&tmp, ".git/hidden.html",
        \\<html><script type="application/json" id="plan-data">{}</script></html>
    );
    try writeFile(&tmp, "visible/plan.html",
        \\<html><script type="application/json" id="plan-data">{}</script></html>
    );

    const result = try scanTmp(allocator, &tmp);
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
    try outside.dir.writeFile(std.testing.io, .{
        .sub_path = "outside.html",
        .data = "<html><script type=\"application/json\" id=\"plan-data\">{}</script></html>",
    });

    const target = try std.fmt.allocPrint(allocator, "../{s}/outside.html", .{outside.sub_path});
    defer allocator.free(target);
    const dir_target = try std.fmt.allocPrint(allocator, "../{s}", .{outside.sub_path});
    defer allocator.free(dir_target);

    tmp.dir.symLink(std.testing.io, target, "link.html", .{}) catch return;
    tmp.dir.symLink(std.testing.io, dir_target, "linkdir", .{}) catch return;

    const result = try scanTmp(allocator, &tmp);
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
    try writeFile(
        &tmp,
        "plan.html",
        "<html><script type=\"application/json\" id=\"plan-data\">" ++
            "{}</script>" ++ leak_marker ++ "</html>",
    );
    try writeFile(
        &tmp,
        "map.html",
        "<html><script type=\"application/json\" id=\"map-data\">" ++
            "{}</script>" ++ leak_marker ++ "</html>",
    );

    const result = try scanTmp(allocator, &tmp);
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
        \\{"title":"Plan Title",
        \\"project":"alpha",
        \\"status":"planned",
        \\"generatedAt":"2026-07-24T10:00:00Z"}
    ;
    try writePlanFixture(tmp.dir, "plan.html", payload);

    const result = try scanTmp(allocator, &tmp);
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
        \\{"title":"Map Title",
        \\"project":"beta",
        \\"status":"draft",
        \\"generatedAt":"2026-07-24T11:00:00Z",
        \\"diagramKind":"class",
        \\"elements":[]}
    ;
    try writeMapFixture(tmp.dir, "map.html", payload);

    const result = try scanTmp(allocator, &tmp);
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

    const result = try scanTmp(allocator, &tmp);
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

    const result = try scanTmp(allocator, &tmp);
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

    const result = try scanTmp(allocator, &tmp);
    defer freeScanResult(allocator, result);
    const entries = result.entries;

    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("empty-title", entries[0].metadata.title.?);
}

test "group follows embedded project before directory before ungrouped" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try makePath(&tmp, "nested/dir");

    try writePlanFixture(tmp.dir, "nested/dir/a.html",
        \\{"title":"A","project":"embedded-project"}
    );
    try writePlanFixture(tmp.dir, "nested/dir/b.html",
        \\{"title":"B"}
    );
    try writePlanFixture(tmp.dir, "c.html",
        \\{"title":"C"}
    );

    const result = try scanTmp(allocator, &tmp);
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

    try makePath(&tmp, "real-dir");
    try writePlanFixture(tmp.dir, "real-dir/a.html",
        \\{"title":"A","project":""}
    );

    const result = try scanTmp(allocator, &tmp);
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

    const result = try scanTmp(allocator, &tmp);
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
    try writeFile(&tmp, "unclosed.html", html);

    const result = try scanTmp(allocator, &tmp);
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

    const result = try scanTmp(allocator, &tmp);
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
    try writeFile(&tmp, "dup.html", html);

    const result = try scanTmp(allocator, &tmp);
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

    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(allocator);
    try html.appendSlice(
        allocator,
        "<html><body><script type=\"application/json\" id=\"plan-data\">\n",
    );
    try html.appendSlice(allocator, huge_payload.items);
    try html.appendSlice(allocator, "\n</script></body></html>");
    try writeFile(&tmp, "huge.html", html.items);

    const result = try scanTmp(allocator, &tmp);
    defer freeScanResult(allocator, result);

    try std.testing.expectEqual(@as(usize, 1), result.entries.len);
    try std.testing.expect(result.warnings.len >= 1);
}

test "scan extracts metadata against renderer-produced plan fixture" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const output_path = try std.fmt.allocPrint(
        allocator,
        ".zig-cache/tmp/{s}/rendered-plan.html",
        .{tmp.sub_path},
    );
    defer allocator.free(output_path);

    const render_html = @import("../../src/render/render_html.zig");
    try render_html.writePlanHtml(
        std.testing.io,
        output_path,
        "Rendered Plan Title",
        "{\"title\":\"Rendered Plan Title\"," ++
            "\"project\":\"matcha\"," ++
            "\"status\":\"planned\"," ++
            "\"generatedAt\":\"2026-07-24T00:00:00Z\"}",
    );

    const result = try scanTmp(allocator, &tmp);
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

    const output_path = try std.fmt.allocPrint(
        allocator,
        ".zig-cache/tmp/{s}/rendered-map.html",
        .{tmp.sub_path},
    );
    defer allocator.free(output_path);

    const render_html = @import("../../src/render/render_html.zig");
    try render_html.writeMapHtml(
        std.testing.io,
        output_path,
        "Rendered Map Title",
        "{\"title\":\"Rendered Map Title\"," ++
            "\"project\":\"matcha\"," ++
            "\"status\":\"draft\"," ++
            "\"generatedAt\":\"2026-07-24T01:00:00Z\"," ++
            "\"diagramKind\":\"class\"," ++
            "\"elements\":[]}",
    );

    const result = try scanTmp(allocator, &tmp);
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
        \\{"title":"Top",
        \\"project":"p",
        \\"status":"ready",
        \\"generatedAt":"2026-01-01T00:00:00Z",
        \\"bigNested":
    );
    try payload.appendSlice(allocator, "{\"a\":[");
    var i: usize = 0;
    while (i < 500) : (i += 1) {
        if (i > 0) try payload.appendSlice(allocator, ",");
        try payload.appendSlice(allocator, "{\"k\":[1,2,3]}");
    }
    try payload.appendSlice(allocator, "]} }");

    try writePlanFixture(tmp.dir, "nested.html", payload.items);

    const result = try scanTmp(allocator, &tmp);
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
        .{
            .rel_path = "a/sub/plan.html",
            .kind = .plan,
            .size = 1,
            .mtime = .zero,
            .metadata = .{ .project = "alpha" },
        },
        .{
            .rel_path = "a/sub/map.html",
            .kind = .map,
            .size = 1,
            .mtime = .zero,
            .metadata = .{ .project = "alpha" },
        },
        .{ .rel_path = "a/plan.html", .kind = .plan, .size = 1, .mtime = .zero },
    });
    const catalog = try buildCatalog(allocator, result);
    defer catalog.deinit(allocator);

    try std.testing.expectEqualStrings("a", catalog.entries[0].group());
    try std.testing.expectEqual(ArtifactKind.plan, catalog.entries[0].kind);
    try std.testing.expectEqualStrings("a/plan.html", catalog.entries[0].rel_path);

    try std.testing.expectEqualStrings("alpha", catalog.entries[1].group());
    try std.testing.expectEqual(ArtifactKind.plan, catalog.entries[1].kind);
    try std.testing.expectEqualStrings("a/sub/plan.html", catalog.entries[1].rel_path);

    try std.testing.expectEqualStrings("alpha", catalog.entries[2].group());
    try std.testing.expectEqual(ArtifactKind.map, catalog.entries[2].kind);
    try std.testing.expectEqualStrings("a/sub/map.html", catalog.entries[2].rel_path);

    try std.testing.expectEqualStrings("z", catalog.entries[3].group());
    try std.testing.expectEqualStrings("z/top.html", catalog.entries[3].rel_path);
}

test "writeCatalogJson produces sorted JSON with no absolute paths" {
    const allocator = std.testing.allocator;
    const result = try cannedResult(allocator, &.{
        .{
            .rel_path = "proj/plan.html",
            .kind = .plan,
            .size = 4096,
            .mtime = .{ .nanoseconds = 1753000000000000000 },
            .metadata = .{
                .title = "Plan One",
                .project = "proj",
                .status = "planned",
                .generated_at = "2026-07-24T00:00:00Z",
            },
        },
        .{
            .rel_path = "proj/map.html",
            .kind = .map,
            .size = 8192,
            .mtime = .{ .nanoseconds = 1753000000000000001 },
            .metadata = .{
                .title = "Map One",
                .project = "proj",
                .diagram_kind = "class",
            },
        },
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
    try expectContains(json, "\"generatedAt\":\"2026-07-24T00:00:00Z\"");
    try std.testing.expect(std.mem.indexOf(u8, json, "\"warnings\":[]") != null);
    try expectContains(json, "\"url\":\"/artifacts/proj/plan.html\"");
    try expectContains(json, "\"url\":\"/artifacts/proj/map.html\"");
}

test "writeCatalogJson emits a valid empty projects shape" {
    const allocator = std.testing.allocator;
    const result = try cannedResult(allocator, &.{});
    const catalog = try buildCatalog(allocator, result);
    defer catalog.deinit(allocator);

    const json = try catalogJsonAlloc(allocator, catalog);
    defer allocator.free(json);
    try expectContains(json, "\"name\":\"Ungrouped\",\"artifacts\":[]");
    try std.testing.expect(std.mem.indexOf(u8, json, "\"warnings\":[]") != null);
}

test "writeCatalogJson omits absent optional metadata" {
    const allocator = std.testing.allocator;
    const result = try cannedResult(allocator, &.{
        .{
            .rel_path = "x/plan.html",
            .kind = .plan,
            .size = 1,
            .mtime = .zero,
            .metadata = .{ .title = "plan" },
        },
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

    var scanner = Scanner.init(std.testing.io, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.initialScan(std.testing.allocator);
    defer scanner.stop(std.testing.allocator);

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
        .{
            .rel_path = "p/a.html",
            .kind = .plan,
            .size = 10,
            .mtime = .zero,
            .metadata = .{ .title = "A" },
        },
    });
    try source.results.append(allocator, r0);
    const r1 = try cannedResult(allocator, &.{
        .{
            .rel_path = "p/a.html",
            .kind = .plan,
            .size = 99,
            .mtime = .zero,
            .metadata = .{ .title = "A" },
        },
        .{
            .rel_path = "p/b.html",
            .kind = .map,
            .size = 20,
            .mtime = .zero,
            .metadata = .{ .title = "B" },
        },
    });
    try source.results.append(allocator, r1);
    const r2 = try cannedResult(allocator, &.{
        .{
            .rel_path = "p/b.html",
            .kind = .map,
            .size = 20,
            .mtime = .zero,
            .metadata = .{ .title = "B" },
        },
    });
    try source.results.append(allocator, r2);

    var scanner = Scanner.init(std.testing.io, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.initialScan(std.testing.allocator);
    defer scanner.stop(std.testing.allocator);

    {
        var guard = scanner.snapshotLock();
        defer guard.release();
        const catalog = guard.get().?;
        try std.testing.expectEqual(@as(usize, 1), catalog.entries.len);
        try std.testing.expectEqual(@as(u64, 10), catalog.entries[0].size);
    }

    scanner.runScan(std.testing.allocator);
    {
        var guard = scanner.snapshotLock();
        defer guard.release();
        const catalog = guard.get().?;
        try std.testing.expectEqual(@as(usize, 2), catalog.entries.len);
        try std.testing.expectEqual(ArtifactKind.plan, catalog.entries[0].kind);
        try std.testing.expectEqual(@as(u64, 99), catalog.entries[0].size);
        try std.testing.expectEqual(ArtifactKind.map, catalog.entries[1].kind);
    }

    scanner.runScan(std.testing.allocator);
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
    var scanner = Scanner.init(std.testing.io, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.initialScan(std.testing.allocator);
    defer scanner.stop(std.testing.allocator);

    scanner.runScan(std.testing.allocator);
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

    var scanner = Scanner.init(std.testing.io, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.initialScan(std.testing.allocator);
    defer scanner.stop(std.testing.allocator);

    source.block_until_release.store(true, .release);

    try scanner.start(std.testing.allocator);

    var waited: usize = 0;
    while (source.scan_count.load(.monotonic) < 2 and waited < 500) : (waited += 1) {
        std.testing.io.sleep(.{ .nanoseconds = 10 * std.time.ns_per_ms }, .awake) catch {};
    }
    try std.testing.expect(source.in_progress.load(.acquire));

    overlap_mutex.lockUncancelable(std.testing.io);
    source.released.broadcast(std.testing.io);
    overlap_mutex.unlock(std.testing.io);
    scanner.stop(std.testing.allocator);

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

    var scanner = Scanner.init(std.testing.io, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.initialScan(std.testing.allocator);
    try scanner.start(std.testing.allocator);
    scanner.stop(std.testing.allocator);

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

    var cap: DiagCapture = .{};
    cap.init();
    var scanner = Scanner.init(std.testing.io, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.enableDiagnostics(&cap.writer);
    scanner.initialScan(std.testing.allocator);
    defer scanner.stop(std.testing.allocator);

    const out = cap.written();
    try expectContains(out, "matcha serve: warning: bad.html: malformed json metadata");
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

    var cap: DiagCapture = .{};
    cap.init();
    var scanner = Scanner.init(std.testing.io, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.enableDiagnostics(&cap.writer);
    scanner.initialScan(std.testing.allocator);
    defer scanner.stop(std.testing.allocator);

    const after_first = cap.writer.end;
    scanner.runScan(std.testing.allocator);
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

    var cap: DiagCapture = .{};
    cap.init();
    var scanner = Scanner.init(std.testing.io, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.enableDiagnostics(&cap.writer);
    scanner.initialScan(std.testing.allocator);
    defer scanner.stop(std.testing.allocator);

    const after_first = cap.writer.end;
    scanner.runScan(std.testing.allocator);
    const second_output = cap.buffer[after_first..cap.writer.end];
    try expectContains(second_output, "missing closing script tag");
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

    var cap: DiagCapture = .{};
    cap.init();
    var scanner = Scanner.init(std.testing.io, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.enableDiagnostics(&cap.writer);
    scanner.initialScan(std.testing.allocator);
    defer scanner.stop(std.testing.allocator);

    const after_first = cap.writer.end;
    scanner.runScan(std.testing.allocator);
    const after_second = cap.writer.end;
    scanner.runScan(std.testing.allocator);
    const after_third = cap.writer.end;

    try std.testing.expectEqual(@as(usize, 0), cap.buffer[after_first..after_second].len);
    const third = cap.buffer[after_second..after_third];
    try expectContains(third, "warning: bad.html: malformed json metadata");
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

    var cap: DiagCapture = .{};
    cap.init();
    var scanner = Scanner.init(std.testing.io, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.enableDiagnostics(&cap.writer);
    scanner.initialScan(std.testing.allocator);
    defer scanner.stop(std.testing.allocator);

    const after_initial = cap.writer.end;
    source.fail_remaining = 2;
    scanner.runScan(std.testing.allocator);
    const after_first_failure = cap.writer.end;
    scanner.runScan(std.testing.allocator);
    const after_second_failure = cap.writer.end;
    scanner.runScan(std.testing.allocator);
    const after_recovery = cap.writer.end;

    const failure_out = cap.buffer[after_initial..after_first_failure];
    try std.testing.expect(std.mem.indexOf(u8, failure_out, "matcha serve: scan failed") != null);
    try std.testing.expectEqual(
        @as(usize, 0),
        cap.buffer[after_first_failure..after_second_failure].len,
    );
    const recovery_out = cap.buffer[after_second_failure..after_recovery];
    try expectContains(recovery_out, "matcha serve: scan recovered");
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

    var cap: DiagCapture = .{};
    cap.init();
    var scanner = Scanner.init(std.testing.io, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.enableDiagnostics(&cap.writer);
    scanner.initialScan(std.testing.allocator);
    defer scanner.stop(std.testing.allocator);

    source.fail_remaining = 1;
    scanner.runScan(std.testing.allocator);
    try std.testing.expect(scanner.last_scan_failed);

    {
        var guard = scanner.snapshotLock();
        defer guard.release();
        const catalog = guard.get().?;
        try std.testing.expectEqual(@as(usize, 1), catalog.entries.len);
    }

    scanner.runScan(std.testing.allocator);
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

    var cap: DiagCapture = .{};
    cap.init();
    var scanner = Scanner.init(std.testing.io, "/tmp/test", 1, FakeScanSource.scanFn);
    scanner.enableDiagnostics(&cap.writer);
    scanner.initialScan(std.testing.allocator);
    defer scanner.stop(std.testing.allocator);

    const out = cap.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "/tmp/test") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "{\"title\"") == null);
}

pub fn writePlanFixture(dir: std.Io.Dir, name: []const u8, json_payload: []const u8) !void {
    const html = try std.fmt.allocPrint(
        std.testing.allocator,
        "<html><head><title>x</title></head><body>" ++
            "<script type=\"application/json\" id=\"plan-data\">\n{s}\n" ++
            "  </script></body></html>",
        .{json_payload},
    );
    defer std.testing.allocator.free(html);
    try dir.writeFile(std.testing.io, .{ .sub_path = name, .data = html });
}

pub fn writeMapFixture(dir: std.Io.Dir, name: []const u8, json_payload: []const u8) !void {
    const html = try std.fmt.allocPrint(
        std.testing.allocator,
        "<html><head><title>x</title></head><body>" ++
            "<script type=\"application/json\" id=\"map-data\">\n{s}\n" ++
            "  </script></body></html>",
        .{json_payload},
    );
    defer std.testing.allocator.free(html);
    try dir.writeFile(std.testing.io, .{ .sub_path = name, .data = html });
}

pub const FakeScanSource = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    next: usize = 0,
    results: std.ArrayList(ScanResult) = .empty,
    in_progress: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    scan_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    block_until_release: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    fail_remaining: u32 = 0,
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
            overlap_mutex.lockUncancelable(self.io);
            self.released.waitUncancelable(self.io, &overlap_mutex);
            overlap_mutex.unlock(self.io);
        }

        self.in_progress.store(false, .release);

        if (self.fail_remaining > 0) {
            self.fail_remaining -= 1;
            return error.Unexpected;
        }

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
        errdefer freeEntryMetadata(allocator, .{
            .rel_path = "",
            .kind = entry.kind,
            .size = entry.size,
            .mtime = entry.mtime,
            .metadata = md,
        });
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
        errdefer freeEntryMetadata(allocator, .{
            .rel_path = "",
            .kind = entry.kind,
            .size = entry.size,
            .mtime = entry.mtime,
            .metadata = md,
        });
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
    writer: std.Io.Writer = undefined,

    fn init(self: *DiagCapture) void {
        self.* = .{};
        self.writer = .fixed(&self.buffer);
    }

    fn written(self: *const DiagCapture) []const u8 {
        return self.buffer[0..self.writer.end];
    }
};

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) != null);
}

test "review metadata scan stops before the embedded client bundle" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const file = try tmp.dir.createFile(io, "large-review.html", .{});
        defer file.close(io);
        try file.writeStreamingAll(io, "<script type=\"application/json\" id=\"review-data\">{\"title\":\"Large review\",\"project\":\"billing\"}</script>");
        try file.setLength(io, subject.artifact_max_bytes + 4096);
    }
    const result = try scanTmp(allocator, &tmp);
    defer freeScanResult(allocator, result);
    try std.testing.expectEqual(@as(usize, 0), result.warnings.len);
    try std.testing.expectEqual(@as(usize, 1), result.entries.len);
    try std.testing.expectEqualStrings("Large review", result.entries[0].metadata.title.?);
    try std.testing.expectEqualStrings("billing", result.entries[0].metadata.project.?);
}
