const std = @import("std");
const archive = @import("../../src/lsp/lsp_archive.zig");
const client = @import("../../src/lsp/lsp_client.zig");

test "Java archive source reads only the selected bounded member" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const encoded = "UEsDBBQAAAAIACVJfl3V4Je4LwAAAC0AAAAYAAAAb3JnL2V4YW1wbGUvTGlicmFyeS5qYXZhK0hMzk5MT1XIL0rXS61IzC3ISbXmKihNyslMVkjOSSwuVvDJTCpKLKpUqK7lAgBQSwECFAMUAAAACAAlSX5d1eCXuC8AAAAtAAAAGAAAAAAAAAAAAAAAgAEAAAAAb3JnL2V4YW1wbGUvTGlicmFyeS5qYXZhUEsFBgAAAAABAAEARgAAAGUAAAAAAA==";
    const decoder = std.base64.standard.Decoder;
    var buffer: [256]u8 = undefined;
    const bytes = buffer[0..try decoder.calcSizeForSlice(encoded)];
    try decoder.decode(bytes, encoded);
    try tmp.dir.writeFile(io, .{ .sub_path = "library-sources.jar", .data = bytes });
    try tmp.dir.symLink(io, "library-sources.jar", "linked.jar", .{});

    var path: [std.fs.max_path_bytes]u8 = undefined;
    const root = path[0..try tmp.dir.realPath(io, &path)];
    const deadline = client.deadlineAfter(io, 3000);
    const source = try archive.readJavaSourceAlloc(allocator, io, root, "library-sources.jar", "org/example/Library.java", deadline);
    defer allocator.free(source);
    try std.testing.expectEqualStrings("package org.example;\npublic class Library {}\n", source);
    try std.testing.expectError(error.ArchiveMemberNotFound, archive.readJavaSourceAlloc(allocator, io, root, "library-sources.jar", "Other.java", deadline));
    try std.testing.expectError(error.ParentTraversal, archive.readJavaSourceAlloc(allocator, io, root, "library-sources.jar", "../Library.java", deadline));
    try std.testing.expectError(error.FileNotFound, archive.readJavaSourceAlloc(allocator, io, root, "linked.jar", "org/example/Library.java", deadline));
}
