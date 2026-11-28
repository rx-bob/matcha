const std = @import("std");
const root = @import("../root.zig");

test "loop runtime declarations are included" {
    std.testing.refAllDecls(root.loop);
}

test "native etiquette hooks are included" {
    std.testing.refAllDecls(root.etiquette_hooks);
    std.testing.refAllDecls(root.etiquette_codex);
    std.testing.refAllDecls(root.etiquette_droid);
    std.testing.refAllDecls(root.etiquette_install);
}

test "CLI loop declarations are included" {
    std.testing.refAllDecls(root.cli);
}

test "module exposes a version" {
    try std.testing.expect(root.version.len > 0);
}
