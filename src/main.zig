const std = @import("std");
const matcha = @import("matcha");

pub fn main(init: std.process.Init) !void {
    std.debug.assert(matcha.version.len > 0);
    std.debug.assert(matcha.version.len <= std.math.maxInt(u32));
    try matcha.cli.run(init);
}
