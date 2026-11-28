const std = @import("std");

pub const TextAsset = struct {
    name: []const u8,
    contents: []const u8,
};

pub const ThemeAsset = struct {
    name: []const u8,
    path: []const u8,
    css: []const u8,
};

pub const plan_js: TextAsset = .{
    .name = "plan.js",
    .contents = @embedFile("../../assets/client/plan.js"),
};

pub const plan_css: TextAsset = .{
    .name = "plan.css",
    .contents = @embedFile("../../assets/plan.css"),
};

pub const plan_components_css: TextAsset = .{
    .name = "plan-components.css",
    .contents = @embedFile("../../assets/client/plan-components.css"),
};

pub const map_js: TextAsset = .{
    .name = "map.js",
    .contents = @embedFile("../../assets/client/map.js"),
};

pub const map_css: TextAsset = .{
    .name = "map.css",
    .contents = @embedFile("../../assets/client/map.css"),
};

pub const serve_js: TextAsset = .{
    .name = "serve.js",
    .contents = @embedFile("../../assets/client/serve.js"),
};

pub const serve_css: TextAsset = .{
    .name = "serve.css",
    .contents = @embedFile("../../assets/client/serve.css"),
};

pub const llm_output_format: TextAsset = .{
    .name = "llm_output_format.txt",
    .contents = @embedFile("../../schemas/llm_output_format.txt"),
};

pub const llm_uml_output_format: TextAsset = .{
    .name = "llm_uml_output_format.txt",
    .contents = @embedFile("../../schemas/llm_uml_output_format.txt"),
};

pub const loop_initial: TextAsset = .{
    .name = "loop_initial.md",
    .contents = @embedFile("../../prompts/loop_initial.md"),
};

pub const loop_continuation: TextAsset = .{
    .name = "loop_continuation.md",
    .contents = @embedFile("../../prompts/loop_continuation.md"),
};

pub const loop_fresh: TextAsset = .{
    .name = "loop_fresh.md",
    .contents = @embedFile("../../prompts/loop_fresh.md"),
};

pub const loop_verifier: TextAsset = .{
    .name = "loop_verifier.md",
    .contents = @embedFile("../../prompts/loop_verifier.md"),
};

pub const loop_objective_updated: TextAsset = .{
    .name = "loop_objective_updated.md",
    .contents = @embedFile("../../prompts/loop_objective_updated.md"),
};

pub const loop_budget_limit: TextAsset = .{
    .name = "loop_budget_limit.md",
    .contents = @embedFile("../../prompts/loop_budget_limit.md"),
};

pub const loop_handoff: TextAsset = .{
    .name = "loop_handoff.md",
    .contents = @embedFile("../../prompts/loop_handoff.md"),
};

pub const required_assets = [_]TextAsset{
    plan_js,
    plan_css,
    plan_components_css,
    map_js,
    map_css,
    serve_js,
    serve_css,
    llm_output_format,
    llm_uml_output_format,
    loop_initial,
    loop_continuation,
    loop_fresh,
    loop_verifier,
    loop_objective_updated,
    loop_budget_limit,
    loop_handoff,
};

pub const themes = [_]ThemeAsset{
    theme("catppuccin-latte"),
    theme("catppuccin"),
    theme("dracula"),
    theme("gruvbox"),
    theme("gruvbox-light"),
    theme("kanagawa"),
    theme("kanagawa-lotus"),
    theme("nord"),
    theme("one-dark"),
    theme("one-light"),
    theme("rose-pine"),
    theme("rose-pine-dawn"),
    theme("solarized"),
    theme("solarized-light"),
    theme("terminal"),
    theme("tokyo-night"),
    theme("tokyo-night-day"),
    theme("vesper"),
};

pub fn assetByName(name: []const u8) ?TextAsset {
    std.debug.assert(name.len <= std.math.maxInt(u32));
    std.debug.assert(required_assets.len > 0);
    for (required_assets) |asset| {
        if (std.mem.eql(u8, asset.name, name)) {
            return asset;
        }
    }

    return null;
}

pub fn themeByName(name: []const u8) ?ThemeAsset {
    std.debug.assert(name.len <= std.math.maxInt(u32));
    std.debug.assert(themes.len > 0);
    for (themes) |theme_asset| {
        if (std.mem.eql(u8, theme_asset.name, name)) {
            return theme_asset;
        }
    }

    return null;
}

pub fn optionalMapCss() ?*const TextAsset {
    std.debug.assert(map_css.name.len > 0);
    std.debug.assert(map_css.contents.len <= std.math.maxInt(u32));
    if (map_css.contents.len == 0) {
        return null;
    }

    return &map_css;
}

pub fn optionalMapJs() ?*const TextAsset {
    std.debug.assert(map_js.name.len > 0);
    std.debug.assert(map_js.contents.len <= std.math.maxInt(u32));
    if (map_js.contents.len == 0) {
        return null;
    }

    return &map_js;
}

pub fn optionalServeJs() ?*const TextAsset {
    std.debug.assert(serve_js.name.len > 0);
    std.debug.assert(serve_js.contents.len <= std.math.maxInt(u32));
    if (serve_js.contents.len == 0) {
        return null;
    }

    return &serve_js;
}

pub fn optionalServeCss() ?*const TextAsset {
    std.debug.assert(serve_css.name.len > 0);
    std.debug.assert(serve_css.contents.len <= std.math.maxInt(u32));
    if (serve_css.contents.len == 0) {
        return null;
    }

    return &serve_css;
}

pub fn writeThemeCss(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    std.debug.assert(themes.len > 0);
    std.debug.assert(themes.len <= std.math.maxInt(u32));
    for (themes) |theme_asset| {
        try writer.writeAll(theme_asset.css);
        try writer.writeByte('\n');
    }
}

pub fn themeCssByteLength() usize {
    var total: usize = 0;

    for (themes) |theme_asset| {
        total += theme_asset.css.len + 1;
        std.debug.assert(total >= theme_asset.css.len);
    }

    std.debug.assert(total >= themes.len);
    return total;
}

pub fn theme(comptime name: []const u8) ThemeAsset {
    std.debug.assert(name.len > 0);
    std.debug.assert(name.len <= std.math.maxInt(u32));
    return .{
        .name = name,
        .path = "themes/" ++ name ++ ".css",
        .css = @embedFile("../../themes/" ++ name ++ ".css"),
    };
}
