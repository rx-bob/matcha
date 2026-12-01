const std = @import("std");
const schema = @import("../../../src/review/signals/schema.zig");
const review_schema = @import("../../../src/review/review_schema.zig");

const fixture_json =
    \\{
    \\  "summary": {
    \\    "highRiskFiles": 1,
    \\    "mediumRiskFiles": 1,
    \\    "lowRiskFiles": 1,
    \\    "noiseFiles": 1,
    \\    "complexitySpikes": 2,
    \\    "missingCoChanges": [
    \\      { "changedPath": "src/OrderService.java", "expectedPath": "src/OrderServiceTest.java", "confidencePct": 72, "coChangeCount": 18, "totalTouches": 25 }
    \\    ],
    \\    "untestedFiles": 1,
    \\    "weakenedTests": 0,
    \\    "escapeHatches": 1,
    \\    "highRiskPaths": 1,
    \\    "historyAvailable": true,
    \\    "historyDays": 365,
    \\    "historyCommitCap": 2000
    \\  },
    \\  "files": [
    \\    {
    \\      "path": "src/OrderService.java",
    \\      "riskTier": "high",
    \\      "riskScore": 68,
    \\      "riskReasons": ["CC +7", "Hotspot (18 touches)"],
    \\      "noiseKind": null,
    \\      "churnTouches": 18,
    \\      "isHotspot": true,
    \\      "highRiskPathCategory": "auth",
    \\      "hasMatchingTestChange": false,
    \\      "escapeHatchCount": 1,
    \\      "maxFanIn": 12,
    \\      "functions": [
    \\        {
    \\          "name": "capture",
    \\          "startLine": 40,
    \\          "endLine": 96,
    \\          "cyclomaticBefore": 4,
    \\          "cyclomaticAfter": 11,
    \\          "cyclomaticDelta": 7,
    \\          "maxNestingBefore": 2,
    \\          "maxNestingAfter": 5,
    \\          "maxNestingDelta": 3,
    \\          "lineCountBefore": 30,
    \\          "lineCountAfter": 57,
    \\          "lineCountDelta": 27,
    \\          "paramCountBefore": 1,
    \\          "paramCountAfter": 2,
    \\          "signatureChanged": true,
    \\          "isPublic": true,
    \\          "emptyCatchAdded": 0
    \\        }
    \\      ],
    \\      "changedSymbols": [
    \\        { "symbolName": "OrderService#capture", "file": "src/OrderService.java", "line": 40, "callerFiles": 12, "totalRefs": 31, "signatureOrDefChanged": true }
    \\      ]
    \\    },
    \\    {
    \\      "path": "assets/generated/client.js",
    \\      "riskTier": "noise",
    \\      "riskScore": 0,
    \\      "riskReasons": [],
    \\      "noiseKind": "formatting_only",
    \\      "churnTouches": 3,
    \\      "isHotspot": false,
    \\      "highRiskPathCategory": null,
    \\      "hasMatchingTestChange": null,
    \\      "escapeHatchCount": 0,
    \\      "maxFanIn": null,
    \\      "functions": [],
    \\      "changedSymbols": []
    \\    }
    \\  ],
    \\  "items": [
    \\    {
    \\      "id": "sig:complexity:src/OrderService.java:capture",
    \\      "category": "complexity",
    \\      "severity": "warning",
    \\      "title": "Cyclomatic complexity +7 in capture",
    \\      "reason": "Complexity grew from 4 to 11.",
    \\      "anchor": { "file": "src/OrderService.java", "side": "new", "startLine": 12, "endLine": 12 },
    \\      "relatedPaths": ["src/OrderService.java"]
    \\    },
    \\    {
    \\      "id": "sig:missing_co_change:src/OrderService.java:src/OrderServiceTest.java",
    \\      "category": "missing_co_change",
    \\      "severity": "suggestion",
    \\      "title": "Missing co-change for OrderServiceTest",
    \\      "reason": "Edited together in 72% of 25 touches.",
    \\      "anchor": null,
    \\      "relatedPaths": ["src/OrderServiceTest.java"]
    \\    }
    \\  ]
    \\}
;

fn parseFixture(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(schema.ReviewSignals) {
    return std.json.parseFromSlice(schema.ReviewSignals, allocator, bytes, .{ .allocate = .alloc_always });
}

test "signals round trip preserves the camel case wire contract" {
    const allocator = std.testing.allocator;
    var parsed = try parseFixture(allocator, fixture_json);
    defer parsed.deinit();
    try schema.validateSignals(&parsed.value);

    try std.testing.expectEqual(@as(usize, 2), parsed.value.files.len);
    try std.testing.expectEqual(schema.RiskTier.high, parsed.value.files[0].riskTier);
    try std.testing.expectEqual(schema.RiskTier.noise, parsed.value.files[1].riskTier);
    try std.testing.expectEqual(schema.NoiseKind.formatting_only, parsed.value.files[1].noiseKind.?);
    try std.testing.expectEqual(schema.HighRiskPathKind.auth, parsed.value.files[0].highRiskPathCategory.?);
    try std.testing.expectEqual(@as(usize, 1), parsed.value.files[0].functions.len);
    try std.testing.expectEqual(@as(i32, 7), parsed.value.files[0].functions[0].cyclomaticDelta);
    try std.testing.expectEqual(@as(usize, 1), parsed.value.files[0].changedSymbols.len);
    try std.testing.expectEqual(@as(u32, 12), parsed.value.files[0].changedSymbols[0].callerFiles);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.items.len);
    try std.testing.expectEqual(schema.SignalCategory.missing_co_change, parsed.value.items[1].category);
    try std.testing.expectEqual(review_schema.FindingSeverity.warning, parsed.value.items[0].severity);
    try std.testing.expectEqual(@as(u8, 72), parsed.value.summary.missingCoChanges[0].confidencePct);

    const serialized = try std.json.Stringify.valueAlloc(allocator, parsed.value, .{ .emit_null_optional_fields = true });
    defer allocator.free(serialized);
    try std.testing.expect(std.mem.indexOf(u8, serialized, "\"formatting_only\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, serialized, "\"missing_co_change\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, serialized, "\"highRiskPathCategory\":\"auth\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, serialized, "\"hasMatchingTestChange\":null") != null);

    var reparsed = try parseFixture(allocator, serialized);
    defer reparsed.deinit();
    try schema.validateSignals(&reparsed.value);
    try std.testing.expectEqual(parsed.value.files.len, reparsed.value.files.len);
    try std.testing.expectEqual(parsed.value.items.len, reparsed.value.items.len);
    try std.testing.expectEqualStrings(parsed.value.files[0].path, reparsed.value.files[0].path);
    try std.testing.expectEqualStrings(parsed.value.files[0].functions[0].name, reparsed.value.files[0].functions[0].name);
    try std.testing.expectEqualStrings(parsed.value.items[0].id, reparsed.value.items[0].id);
    try std.testing.expectEqual(@as(i32, 27), reparsed.value.files[0].functions[0].lineCountDelta);
}

test "signals validator rejects invalid confidence and anchor bounds" {
    const allocator = std.testing.allocator;

    const bad_confidence = try std.mem.replaceOwned(u8, allocator, fixture_json, "\"confidencePct\": 72", "\"confidencePct\": 150");
    defer allocator.free(bad_confidence);
    var confidence_parsed = try parseFixture(allocator, bad_confidence);
    defer confidence_parsed.deinit();
    try std.testing.expectError(error.InvalidDocument, schema.validateSignals(&confidence_parsed.value));

    const bad_anchor = try std.mem.replaceOwned(u8, allocator, fixture_json, "\"startLine\": 12, \"endLine\": 12", "\"startLine\": 0, \"endLine\": 0");
    defer allocator.free(bad_anchor);
    var anchor_parsed = try parseFixture(allocator, bad_anchor);
    defer anchor_parsed.deinit();
    try std.testing.expectError(error.InvalidDocument, schema.validateSignals(&anchor_parsed.value));

    const inverted_anchor = try std.mem.replaceOwned(u8, allocator, fixture_json, "\"startLine\": 12, \"endLine\": 12", "\"startLine\": 12, \"endLine\": 9");
    defer allocator.free(inverted_anchor);
    var inverted_parsed = try parseFixture(allocator, inverted_anchor);
    defer inverted_parsed.deinit();
    try std.testing.expectError(error.InvalidDocument, schema.validateSignals(&inverted_parsed.value));

    const inverted_function = try std.mem.replaceOwned(u8, allocator, fixture_json, "\"startLine\": 40,", "\"startLine\": 120,");
    defer allocator.free(inverted_function);
    var function_parsed = try parseFixture(allocator, inverted_function);
    defer function_parsed.deinit();
    try std.testing.expectError(error.InvalidDocument, schema.validateSignals(&function_parsed.value));
}

test "signals validator rejects empty identifiers and unknown enums" {
    const allocator = std.testing.allocator;

    const empty_id = try std.mem.replaceOwned(u8, allocator, fixture_json, "\"id\": \"sig:complexity:src/OrderService.java:capture\"", "\"id\": \"\"");
    defer allocator.free(empty_id);
    var id_parsed = try parseFixture(allocator, empty_id);
    defer id_parsed.deinit();
    try std.testing.expectError(error.InvalidDocument, schema.validateSignals(&id_parsed.value));

    const empty_title = try std.mem.replaceOwned(u8, allocator, fixture_json, "\"title\": \"Cyclomatic complexity +7 in capture\"", "\"title\": \"\"");
    defer allocator.free(empty_title);
    var title_parsed = try parseFixture(allocator, empty_title);
    defer title_parsed.deinit();
    try std.testing.expectError(error.InvalidDocument, schema.validateSignals(&title_parsed.value));

    const empty_path = try std.mem.replaceOwned(u8, allocator, fixture_json, "\"path\": \"src/OrderService.java\"", "\"path\": \"\"");
    defer allocator.free(empty_path);
    var path_parsed = try parseFixture(allocator, empty_path);
    defer path_parsed.deinit();
    try std.testing.expectError(error.InvalidDocument, schema.validateSignals(&path_parsed.value));

    const bad_enum = try std.mem.replaceOwned(u8, allocator, fixture_json, "\"formatting_only\"", "\"formatting\"");
    defer allocator.free(bad_enum);
    if (parseFixture(allocator, bad_enum)) |parsed| {
        parsed.deinit();
        return error.TestUnexpectedResult;
    } else |_| {}
}

test "signals validator rejects oversized collections" {
    const allocator = std.testing.allocator;
    var parsed = try parseFixture(allocator, fixture_json);
    defer parsed.deinit();

    const oversized_files = try allocator.alloc(schema.FileSignals, review_schema.max_records + 1);
    defer allocator.free(oversized_files);
    const files_overflow = schema.ReviewSignals{
        .summary = parsed.value.summary,
        .files = oversized_files,
        .items = parsed.value.items,
    };
    try std.testing.expectError(error.InvalidDocument, schema.validateSignals(&files_overflow));

    const oversized_items = try allocator.alloc(schema.SignalItem, review_schema.max_records + 1);
    defer allocator.free(oversized_items);
    const items_overflow = schema.ReviewSignals{
        .summary = parsed.value.summary,
        .files = parsed.value.files,
        .items = oversized_items,
    };
    try std.testing.expectError(error.InvalidDocument, schema.validateSignals(&items_overflow));
}
