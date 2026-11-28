pub const assets = @import("render/assets.zig");
pub const cli = @import("cli.zig");
pub const errors = @import("errors.zig");
pub const etiquette = @import("etiquette/etiquette.zig");
pub const etiquette_agy = @import("etiquette/etiquette_agy.zig");
pub const etiquette_codex = @import("etiquette/etiquette_codex.zig");
pub const etiquette_droid = @import("etiquette/etiquette_droid.zig");
pub const etiquette_hooks = @import("etiquette/etiquette_hooks.zig");
pub const etiquette_install = @import("etiquette/etiquette_install.zig");
pub const path = @import("path.zig");
pub const json_input = @import("json_input.zig");
pub const plan_read = @import("plan_read.zig");
pub const render_html = @import("render/render_html.zig");
pub const render_toon = @import("render/render_toon.zig");
pub const serve_options = @import("serve/serve_options.zig");
pub const serve_catalog = @import("serve/serve_catalog.zig");
pub const serve_routes = @import("serve/serve_routes.zig");
pub const serve = @import("serve/serve.zig");
pub const loop = @import("loop/loop.zig");
pub const loop_backend = @import("loop/loop_backend.zig");
pub const loop_options = @import("loop/loop_options.zig");
pub const loop_prompts = @import("loop/loop_prompts.zig");
pub const loop_config = @import("loop/loop_config.zig");
pub const loop_summary = @import("loop/loop_summary.zig");
pub const loop_store = @import("loop/loop_store.zig");
pub const loop_stream = @import("loop/loop_stream.zig");
pub const loop_tui_form = @import("loop/tui/form.zig");
pub const loop_tui_render = @import("loop/tui/render.zig");

pub const version = cli.version;

comptime {
    @import("std").debug.assert(version.len > 0);
    @import("std").debug.assert(version.len <= @import("std").math.maxInt(u32));
    @import("std").debug.assert(assets.required_assets.len > 0);
    @import("std").debug.assert(assets.themes.len > 0);
}
