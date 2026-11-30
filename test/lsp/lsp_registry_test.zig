const std = @import("std");
const registry = @import("../../src/lsp/lsp_registry.zig");

test "LSP dialects and Java workspace paths use the checkout identity" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqualStrings("jdtls", registry.forPath("src/Order.java").?.program);
    try std.testing.expectEqualStrings("ruby-lsp", registry.forPath("controller.rb").?.program);
    try std.testing.expectEqualStrings("zls", registry.forPath("build.zig").?.program);
    try std.testing.expect(registry.forPath("readme.md") == null);
    const first = try registry.workspaceAlloc(allocator, "/cache", "/src/main");
    defer allocator.free(first);
    const second = try registry.workspaceAlloc(allocator, "/cache", "/src/other");
    defer allocator.free(second);
    try std.testing.expect(std.mem.startsWith(u8, first, "/cache/lsp/jdtls/"));
    try std.testing.expect(!std.mem.eql(u8, first, second));
}
