const std = @import("std");
const subject = @import("../../src/review/review_schema.zig");
const signals_subject = @import("../../src/review/signals/schema.zig");

const v1_document_json =
    \\{"schemaVersion":1,"id":"pr-41","title":"Legacy review","project":"billing","generatedAt":"2026-11-30T00:00:00Z","source":{"kind":"commit_range","repoRoot":"/r","checkoutRoot":"/r","baseRef":"main","baseSha":"a","headRef":"HEAD","headSha":"b","prUrl":null,"prNumber":null,"commits":[{"sha":"b","subject":"legacy"}]},"diff":{"rawPatch":"","files":[{"oldPath":"src/Legacy.java","newPath":"src/Legacy.java","status":"modified","additions":1,"deletions":1}]},"reviews":[]}
;

const v2_document_json =
    \\{"schemaVersion":2,"id":"pr-43","title":"Signals review","project":"billing","generatedAt":"2026-12-01T00:00:00Z","source":{"kind":"commit_range","repoRoot":"/r","checkoutRoot":"/r","baseRef":"main","baseSha":"a","headRef":"HEAD","headSha":"b","prUrl":null,"prNumber":null,"commits":[{"sha":"b","subject":"signals"}]},"diff":{"rawPatch":"","files":[{"oldPath":"src/OrderService.java","newPath":"src/OrderService.java","status":"modified","additions":9,"deletions":2}]},"reviews":[],
    \\"signals":{"summary":{"highRiskFiles":1,"mediumRiskFiles":0,"lowRiskFiles":0,"noiseFiles":0,"complexitySpikes":1,"missingCoChanges":[{"changedPath":"src/OrderService.java","expectedPath":"src/OrderServiceTest.java","confidencePct":72,"coChangeCount":18,"totalTouches":25}],"untestedFiles":1,"weakenedTests":0,"escapeHatches":0,"highRiskPaths":0,"historyAvailable":true,"historyDays":365,"historyCommitCap":2000},
    \\"files":[{"path":"src/OrderService.java","riskTier":"high","riskScore":68,"riskReasons":["CC +7","Hotspot (18 touches)"],"noiseKind":null,"churnTouches":18,"isHotspot":true,"highRiskPathCategory":"auth","hasMatchingTestChange":false,"escapeHatchCount":0,"maxFanIn":12,"functions":[{"name":"capture","startLine":40,"endLine":96,"cyclomaticBefore":4,"cyclomaticAfter":11,"cyclomaticDelta":7,"maxNestingBefore":2,"maxNestingAfter":5,"maxNestingDelta":3,"lineCountBefore":30,"lineCountAfter":57,"lineCountDelta":27,"paramCountBefore":1,"paramCountAfter":2,"signatureChanged":true,"isPublic":true,"emptyCatchAdded":0}],"changedSymbols":[{"symbolName":"OrderService#capture","file":"src/OrderService.java","line":40,"callerFiles":12,"totalRefs":31,"signatureOrDefChanged":true}]}],
    \\"items":[{"id":"sig:complexity:src/OrderService.java:capture","category":"complexity","severity":"warning","title":"Cyclomatic complexity +7 in capture","reason":"Complexity grew from 4 to 11.","anchor":{"file":"src/OrderService.java","side":"new","startLine":12,"endLine":12},"relatedPaths":["src/OrderService.java"]}]}}
;

test "sample review parses and round trips without changing contract fields" {
    const allocator = std.testing.allocator;
    const input = @embedFile("../../examples/sample_review.json");
    var document = try subject.parseAndValidate(allocator, input);
    defer document.deinit(allocator);

    try std.testing.expectEqual(@as(u32, 1), document.schemaVersion);
    try std.testing.expectEqualStrings("pr-42-order-validation", document.id);
    try std.testing.expectEqual(@as(usize, 4), document.reviews.len);
    try std.testing.expectEqual(subject.ReviewStatus.failed, document.reviews[3].status);
    try std.testing.expectEqualStrings("", document.reviews[3].summary);
    try std.testing.expectEqual(subject.DiffStatus.added, document.diff.files[3].status);
    try std.testing.expectEqualStrings("", document.diff.files[3].oldPath);
    try std.testing.expectEqual(subject.DiffStatus.deleted, document.diff.files[4].status);
    try std.testing.expectEqualStrings("", document.diff.files[4].newPath);

    const serialized = try subject.serializeAlloc(allocator, document);
    defer allocator.free(serialized);
    try std.testing.expect(std.mem.indexOf(u8, serialized, "\"arena\"") == null);
    var reparsed = try subject.parseAndValidate(allocator, serialized);
    defer reparsed.deinit(allocator);
    try std.testing.expectEqualStrings(document.id, reparsed.id);
    try std.testing.expectEqualStrings(document.diff.rawPatch, reparsed.diff.rawPatch);
    try std.testing.expectEqual(document.reviews.len, reparsed.reviews.len);
}

test "review parser rejects unknown properties" {
    const allocator = std.testing.allocator;
    const input = "{\"schemaVersion\":1,\"extra\":true}";
    try std.testing.expectError(error.InvalidJson, subject.parseAndValidate(allocator, input));
}

test "review parser rejects invalid finding line bounds" {
    const allocator = std.testing.allocator;
    const input =
        \\{"schemaVersion":1,"id":"x","title":"x","project":"x","generatedAt":"x","source":{"kind":"commit_range","repoRoot":"/r","checkoutRoot":"/r","baseRef":"b","baseSha":"a","headRef":"h","headSha":"z","prUrl":null,"prNumber":null,"commits":[]},"diff":{"rawPatch":"","files":[]},"reviews":[{"personaId":"p","personaName":"P","description":"d","backend":"b","model":"m","status":"ok","errorMessage":null,"durationMs":0,"summary":"","findings":[{"id":"f","severity":"warning","title":"t","reason":"r","anchor":{"file":"a.java","side":"new","startLine":9,"endLine":8},"suggestedFix":null,"relatedLocations":[]}]}]}
    ;
    try std.testing.expectError(error.InvalidDocument, subject.parseAndValidate(allocator, input));
}

test "review parser rejects invalid enums and missing checkout root" {
    const allocator = std.testing.allocator;
    const sample = @embedFile("../../examples/sample_review.json");
    const bad_severity = try std.mem.replaceOwned(u8, allocator, sample, "\"severity\": \"critical\"", "\"severity\": \"nonsense\"");
    defer allocator.free(bad_severity);
    try std.testing.expectError(error.InvalidJson, subject.parseAndValidate(allocator, bad_severity));

    const bad_kind = try std.mem.replaceOwned(u8, allocator, sample, "\"kind\": \"commit_range\"", "\"kind\": \"commit-range\"");
    defer allocator.free(bad_kind);
    try std.testing.expectError(error.InvalidJson, subject.parseAndValidate(allocator, bad_kind));

    const missing_root = try std.mem.replaceOwned(u8, allocator, sample, "\"checkoutRoot\": \"/work/billing-service\",\n", "");
    defer allocator.free(missing_root);
    try std.testing.expectError(error.InvalidJson, subject.parseAndValidate(allocator, missing_root));
}

test "review parser rejects unsupported version and empty identifiers" {
    const allocator = std.testing.allocator;
    const sample = @embedFile("../../examples/sample_review.json");
    const bad_version = try std.mem.replaceOwned(u8, allocator, sample, "\"schemaVersion\": 1", "\"schemaVersion\": 3");
    defer allocator.free(bad_version);
    try std.testing.expectError(error.InvalidDocument, subject.parseAndValidate(allocator, bad_version));

    const empty_id = try std.mem.replaceOwned(u8, allocator, sample, "\"id\": \"pr-42-order-validation\"", "\"id\": \"\"");
    defer allocator.free(empty_id);
    try std.testing.expectError(error.InvalidDocument, subject.parseAndValidate(allocator, empty_id));
}

test "review parser rejects duplicate finding ids inside one review" {
    const allocator = std.testing.allocator;
    const input =
        \\{"schemaVersion":1,"id":"x","title":"x","project":"x","generatedAt":"x","source":{"kind":"commit_range","repoRoot":"/r","checkoutRoot":"/r","baseRef":"b","baseSha":"a","headRef":"h","headSha":"z","prUrl":null,"prNumber":null,"commits":[]},"diff":{"rawPatch":"","files":[]},"reviews":[{"personaId":"p","personaName":"P","description":"d","backend":"b","model":"m","status":"ok","errorMessage":null,"durationMs":0,"summary":"","findings":[{"id":"ai-1","severity":"warning","title":"t","reason":"r","anchor":null,"suggestedFix":null,"relatedLocations":[]},{"id":"ai-1","severity":"warning","title":"t2","reason":"r2","anchor":null,"suggestedFix":null,"relatedLocations":[]}]}]}
    ;
    try std.testing.expectError(error.DuplicateFindingId, subject.parseAndValidate(allocator, input));
}

test "review parser accepts the same finding id from separate personas" {
    const allocator = std.testing.allocator;
    const input =
        \\{"schemaVersion":1,"id":"x","title":"x","project":"x","generatedAt":"x","source":{"kind":"commit_range","repoRoot":"/r","checkoutRoot":"/r","baseRef":"b","baseSha":"a","headRef":"h","headSha":"z","prUrl":null,"prNumber":null,"commits":[]},"diff":{"rawPatch":"","files":[]},"reviews":[{"personaId":"p","personaName":"P","description":"d","backend":"b","model":"m","status":"ok","errorMessage":null,"durationMs":0,"summary":"","findings":[{"id":"ai-1","severity":"warning","title":"t","reason":"r","anchor":null,"suggestedFix":null,"relatedLocations":[]}]},{"personaId":"q","personaName":"Q","description":"d","backend":"b","model":"m","status":"ok","errorMessage":null,"durationMs":0,"summary":"","findings":[{"id":"ai-1","severity":"warning","title":"t","reason":"r","anchor":null,"suggestedFix":null,"relatedLocations":[]}]}]}
    ;
    var document = try subject.parseAndValidate(allocator, input);
    defer document.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), document.reviews.len);
    try std.testing.expectEqualStrings("ai-1", document.reviews[1].findings[0].id);
}

test "review parser rejects unrecognized internal arena field" {
    const allocator = std.testing.allocator;
    const sample = @embedFile("../../examples/sample_review.json");
    const input = try std.mem.replaceOwned(u8, allocator, sample, "\"schemaVersion\": 1,", "\"schemaVersion\": 1, \"arena\": null,");
    defer allocator.free(input);
    try std.testing.expectError(error.InvalidJson, subject.parseAndValidate(allocator, input));
}

test "review v1 documents without signals validate with null signals" {
    const allocator = std.testing.allocator;
    var sample = try subject.parseAndValidate(allocator, @embedFile("../../examples/sample_review.json"));
    defer sample.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 1), sample.schemaVersion);
    try std.testing.expect(sample.signals == null);

    var document = try subject.parseAndValidate(allocator, v1_document_json);
    defer document.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 1), document.schemaVersion);
    try std.testing.expect(document.signals == null);

    const serialized = try subject.serializeAlloc(allocator, document);
    defer allocator.free(serialized);
    try std.testing.expect(std.mem.indexOf(u8, serialized, "\"signals\":null") != null);

    var reparsed = try subject.parseAndValidate(allocator, serialized);
    defer reparsed.deinit(allocator);
    try std.testing.expect(reparsed.signals == null);
}

test "review v2 documents with full signals round trip" {
    const allocator = std.testing.allocator;
    var document = try subject.parseAndValidate(allocator, v2_document_json);
    defer document.deinit(allocator);

    try std.testing.expectEqual(@as(u32, 2), document.schemaVersion);
    const signals = document.signals.?;
    try std.testing.expectEqual(@as(u32, 1), signals.summary.highRiskFiles);
    try std.testing.expectEqual(@as(usize, 1), signals.summary.missingCoChanges.len);
    try std.testing.expectEqual(@as(u8, 72), signals.summary.missingCoChanges[0].confidencePct);
    try std.testing.expectEqual(@as(usize, 1), signals.files.len);
    try std.testing.expectEqual(signals_subject.RiskTier.high, signals.files[0].riskTier);
    try std.testing.expectEqual(signals_subject.HighRiskPathKind.auth, signals.files[0].highRiskPathCategory.?);
    try std.testing.expectEqual(@as(u32, 12), signals.files[0].maxFanIn.?);
    try std.testing.expectEqual(@as(i32, 7), signals.files[0].functions[0].cyclomaticDelta);
    try std.testing.expectEqual(@as(u32, 12), signals.files[0].changedSymbols[0].callerFiles);
    try std.testing.expectEqual(@as(usize, 1), signals.items.len);
    try std.testing.expectEqual(signals_subject.SignalCategory.complexity, signals.items[0].category);
    try std.testing.expectEqual(subject.FindingSeverity.warning, signals.items[0].severity);

    const serialized = try subject.serializeAlloc(allocator, document);
    defer allocator.free(serialized);
    try std.testing.expect(std.mem.indexOf(u8, serialized, "\"schemaVersion\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, serialized, "\"category\":\"complexity\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, serialized, "\"callerFiles\":12") != null);

    var reparsed = try subject.parseAndValidate(allocator, serialized);
    defer reparsed.deinit(allocator);
    const reparsed_signals = reparsed.signals.?;
    try std.testing.expectEqualStrings(signals.files[0].path, reparsed_signals.files[0].path);
    try std.testing.expectEqualStrings(signals.files[0].functions[0].name, reparsed_signals.files[0].functions[0].name);
    try std.testing.expectEqualStrings(signals.items[0].id, reparsed_signals.items[0].id);
    try std.testing.expectEqual(@as(i32, 27), reparsed_signals.files[0].functions[0].lineCountDelta);
}

test "review parser rejects invalid signals payloads" {
    const allocator = std.testing.allocator;

    const bad_confidence = try std.mem.replaceOwned(u8, allocator, v2_document_json, "\"confidencePct\":72", "\"confidencePct\":150");
    defer allocator.free(bad_confidence);
    try std.testing.expectError(error.InvalidDocument, subject.parseAndValidate(allocator, bad_confidence));

    const empty_item_id = try std.mem.replaceOwned(u8, allocator, v2_document_json, "\"id\":\"sig:complexity:src/OrderService.java:capture\"", "\"id\":\"\"");
    defer allocator.free(empty_item_id);
    try std.testing.expectError(error.InvalidDocument, subject.parseAndValidate(allocator, empty_item_id));

    const bad_anchor = try std.mem.replaceOwned(u8, allocator, v2_document_json, "\"startLine\":12,\"endLine\":12", "\"startLine\":0,\"endLine\":0");
    defer allocator.free(bad_anchor);
    try std.testing.expectError(error.InvalidDocument, subject.parseAndValidate(allocator, bad_anchor));

    const bad_enum = try std.mem.replaceOwned(u8, allocator, v2_document_json, "\"riskTier\":\"high\"", "\"riskTier\":\"severe\"");
    defer allocator.free(bad_enum);
    try std.testing.expectError(error.InvalidJson, subject.parseAndValidate(allocator, bad_enum));
}
