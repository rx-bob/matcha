const std = @import("std");
const subject = @import("../../src/review/review_schema.zig");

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
    const bad_version = try std.mem.replaceOwned(u8, allocator, sample, "\"schemaVersion\": 1", "\"schemaVersion\": 2");
    defer allocator.free(bad_version);
    try std.testing.expectError(error.InvalidDocument, subject.parseAndValidate(allocator, bad_version));

    const empty_id = try std.mem.replaceOwned(u8, allocator, sample, "\"id\": \"pr-42-order-validation\"", "\"id\": \"\"");
    defer allocator.free(empty_id);
    try std.testing.expectError(error.InvalidDocument, subject.parseAndValidate(allocator, empty_id));
}

test "review parser rejects unrecognized internal arena field" {
    const allocator = std.testing.allocator;
    const sample = @embedFile("../../examples/sample_review.json");
    const input = try std.mem.replaceOwned(u8, allocator, sample, "\"schemaVersion\": 1,", "\"schemaVersion\": 1, \"arena\": null,");
    defer allocator.free(input);
    try std.testing.expectError(error.InvalidJson, subject.parseAndValidate(allocator, input));
}
