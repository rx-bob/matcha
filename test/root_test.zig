const std = @import("std");
const root = @import("../src/root.zig");

test "root cli module exposes placeholder version" {
    try std.testing.expect(root.version.len > 0);
}

test "root imports CLI modules without dependency cycles" {
    std.testing.refAllDecls(root.render_html);
    std.testing.refAllDecls(root.nav_index);
    std.testing.refAllDecls(root.scip_proto);
    std.testing.refAllDecls(root.scip_compile);
    std.testing.refAllDecls(root.nav_store);
    std.testing.refAllDecls(root.nav_slice);
    std.testing.refAllDecls(root.scip_runner);
    try std.testing.expectEqualStrings("map.css", root.assets.map_css.name);
    try std.testing.expect(root.path.hasParentDirectory("dist/map.html"));
    try std.testing.expectEqualStrings(
        "examples/sample_map.json",
        root.render_html.defaultInput(.map),
    );
    try std.testing.expectEqual(@as(usize, 256), root.render_toon.MAX_DEPTH);
    try std.testing.expectEqual(@as(u16, 27004), root.serve_options.default_port);
}
