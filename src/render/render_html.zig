const std = @import("std");

pub const assets = @import("assets.zig");

pub const RenderTarget = enum {
    plan,
    map,
};

pub fn defaultInput(target: RenderTarget) []const u8 {
    const input = switch (target) {
        .plan => "examples/sample_plan.json",
        .map => "examples/sample_map.json",
    };
    std.debug.assert(input.len > 0);
    return input;
}

pub fn defaultOutput(target: RenderTarget) []const u8 {
    const output = switch (target) {
        .plan => "dist/plan.html",
        .map => "dist/map.html",
    };
    std.debug.assert(output.len > 0);
    return output;
}

fn faviconDataUrl(comptime png: []const u8) []const u8 {
    return comptime blk: {
        std.debug.assert(png.len > 0);
        std.debug.assert(png.len <= std.math.maxInt(u32));
        @setEvalBranchQuota(100_000);
        var encoded: [std.base64.standard.Encoder.calcSize(png.len)]u8 = undefined;
        break :blk "data:image/png;base64," ++ std.base64.standard.Encoder.encode(&encoded, png);
    };
}

const coral_favicon_url = faviconDataUrl(@embedFile("../../assets/favicon-coral.png"));
const chonk_favicon_url = faviconDataUrl(@embedFile("../../assets/favicon-chonk.png"));
const uji_favicon_url = faviconDataUrl(@embedFile("../../assets/favicon-uji.png"));
const eva_favicon_url = faviconDataUrl(@embedFile("../../assets/favicon-eva-01.png"));

const plan_boot_script =
    \\<script>
    \\  (function() {
    \\    try {
    \\      var root = document.documentElement;
    \\      var pick = root.dataset.initialDesign || localStorage.getItem('matcha-plan-design');
    \\      if (pick === 'matcha') pick = 'uji';
    \\      var designs = ['coral', 'chonk', 'eva-01', 'uji'];
    \\      var design = (pick && designs.indexOf(pick) !== -1) ? pick : 'uji';
    \\      root.dataset.design = design;
    \\      var st = localStorage.getItem(root.dataset.evaThemeStorageKey || 'matcha-eva-theme');
    \\      if (st !== 'light' && st !== 'dark') st = root.dataset.initialEvaTheme;
    \\      var theme = st === 'light' || st === 'dark' ? st : 'dark';
    \\      if (design === 'coral' || design === 'uji') theme = 'light';
    \\      if (design === 'chonk') theme = 'dark';
    \\      root.dataset.theme = theme;
    \\      var fav = document.getElementById('dynamic-favicon');
    \\      if (fav) {
    \\        fav.href = fav.getAttribute('data-favicon-' + design);
    \\      }
    \\    } catch (e) {}
    \\  })();
    \\</script>
;

pub fn writePlanHtml(
    io: std.Io,
    output_path: []const u8,
    title: []const u8,
    payload: []const u8,
) !void {
    std.debug.assert(output_path.len > 0);
    std.debug.assert(title.len <= std.math.maxInt(u32));
    std.debug.assert(payload.len <= std.math.maxInt(u32));
    const file = try std.Io.Dir.cwd().createFile(io, output_path, .{ .truncate = true });
    defer file.close(io);

    try file.writeStreamingAll(io, "<!DOCTYPE html>\n");
    try file.writeStreamingAll(io, "<html lang=\"en\" data-design=\"uji\" data-theme=\"light\">\n");
    try file.writeStreamingAll(io, "<head>\n");
    try file.writeStreamingAll(io, "  <title>");
    try writeEscapedHtmlText(io, file, title);
    try file.writeStreamingAll(io, "</title>\n");
    try file.writeStreamingAll(io, "  <meta charset=\"UTF-8\">\n");
    try file.writeStreamingAll(io, "  <meta name=\"viewport\" content=");
    try file.writeStreamingAll(io, "\"width=device-width, initial-scale=1.0\">\n");
    try file.writeStreamingAll(io, "  <script type=\"application/json\" id=\"plan-data\">\n");
    try writeEmbeddedJson(io, file, payload);
    try file.writeStreamingAll(io, "\n  </script>\n");
    try file.writeStreamingAll(io, "  <script>\n");
    try file.writeStreamingAll(io, "    window.PLAN_DATA = JSON.parse(");
    try file.writeStreamingAll(io, "document.getElementById(\"plan-data\").textContent);\n");
    try file.writeStreamingAll(io, "  </script>\n");

    try file.writeStreamingAll(io, "  <link rel=\"icon\" id=\"dynamic-favicon\" ");
    try file.writeStreamingAll(io, "type=\"image/png\" href=\"");
    try file.writeStreamingAll(io, uji_favicon_url);
    try file.writeStreamingAll(io, "\" data-favicon-coral=\"");
    try file.writeStreamingAll(io, coral_favicon_url);
    try file.writeStreamingAll(io, "\" data-favicon-chonk=\"");
    try file.writeStreamingAll(io, chonk_favicon_url);
    try file.writeStreamingAll(io, "\" data-favicon-eva-01=\"");
    try file.writeStreamingAll(io, eva_favicon_url);
    try file.writeStreamingAll(io, "\" data-favicon-uji=\"");
    try file.writeStreamingAll(io, uji_favicon_url);
    try file.writeStreamingAll(io, "\">\n");
    try file.writeStreamingAll(io, "  ");
    try file.writeStreamingAll(io, plan_boot_script);
    try file.writeStreamingAll(io, "\n");

    try file.writeStreamingAll(io, "  <style>");
    try writeStyle(io, file, &assets.plan_css);
    try file.writeStreamingAll(io, "</style>\n");
    if (assets.plan_components_css.contents.len > 0) {
        try file.writeStreamingAll(io, "  <style>");
        try writeStyle(io, file, &assets.plan_components_css);
        try file.writeStreamingAll(io, "</style>\n");
    }
    try file.writeStreamingAll(io, "</head>\n");

    try file.writeStreamingAll(io, "<body>\n");
    try file.writeStreamingAll(io, "  <div id=\"plan-root\"></div>\n");
    try file.writeStreamingAll(io, "  <script>\n");
    try file.writeStreamingAll(io, assets.plan_js.contents);
    try file.writeStreamingAll(io, "\n  </script>\n");
    try file.writeStreamingAll(io, "</body>\n");
    try file.writeStreamingAll(io, "</html>\n");
}

pub fn writeMapHtml(
    io: std.Io,
    output_path: []const u8,
    title: []const u8,
    payload: []const u8,
) !void {
    std.debug.assert(output_path.len > 0);
    std.debug.assert(payload.len <= std.math.maxInt(u32));
    try writeMapHtmlWithAssets(
        io,
        output_path,
        title,
        payload,
        assets.optionalMapCss(),
        assets.optionalMapJs(),
    );
}

pub fn writeMapHtmlWithAssets(
    io: std.Io,
    output_path: []const u8,
    title: []const u8,
    payload: []const u8,
    map_css: ?*const assets.TextAsset,
    map_js: ?*const assets.TextAsset,
) !void {
    std.debug.assert(output_path.len > 0);
    std.debug.assert(title.len <= std.math.maxInt(u32));
    std.debug.assert(payload.len <= std.math.maxInt(u32));
    const file = try std.Io.Dir.cwd().createFile(io, output_path, .{ .truncate = true });
    defer file.close(io);

    try file.writeStreamingAll(io, "<!DOCTYPE html>\n");
    try file.writeStreamingAll(io, "<html lang=\"en\" data-theme=\"catppuccin-latte\">\n");
    try file.writeStreamingAll(io, "<head>\n");
    try file.writeStreamingAll(io, "  <title>");
    try writeEscapedHtmlText(io, file, title);
    try file.writeStreamingAll(io, "</title>\n");
    try file.writeStreamingAll(io, "  <meta charset=\"UTF-8\">\n");
    try file.writeStreamingAll(io, "  <meta name=\"viewport\" content=");
    try file.writeStreamingAll(io, "\"width=device-width, initial-scale=1.0\">\n");
    try writeThemeBootScript(io, file, "matcha-map-theme");
    try file.writeStreamingAll(io, "\n  <style>");
    for (assets.themes) |theme_asset| {
        try file.writeStreamingAll(io, theme_asset.css);
        try file.writeStreamingAll(io, "\n");
    }
    try file.writeStreamingAll(io, "</style>\n");
    if (map_css) |css| {
        if (css.contents.len > 0) {
            try file.writeStreamingAll(io, "  <style>");
            try writeStyle(io, file, css);
            try file.writeStreamingAll(io, "</style>\n");
        }
    }
    try file.writeStreamingAll(io, "</head>\n");

    try file.writeStreamingAll(io, "<body>\n");
    try file.writeStreamingAll(io, "  <div id=\"map-root\"></div>\n");
    try file.writeStreamingAll(io, "  <script type=\"application/json\" id=\"map-data\">\n");
    try writeEmbeddedJson(io, file, payload);
    try file.writeStreamingAll(io, "\n  </script>\n");
    try file.writeStreamingAll(io, "  <script>\n");
    try file.writeStreamingAll(io, "    window.MAP_DATA = JSON.parse(");
    try file.writeStreamingAll(io, "document.getElementById(\"map-data\").textContent);\n");
    try file.writeStreamingAll(io, "    ;\n");
    if (map_js) |js| {
        if (js.contents.len > 0) {
            try file.writeStreamingAll(io, js.contents);
        }
    }
    try file.writeStreamingAll(io, "\n  </script>\n");
    try file.writeStreamingAll(io, "</body>\n");
    try file.writeStreamingAll(io, "</html>\n");
}

pub fn writeReviewHtml(
    io: std.Io,
    output_path: []const u8,
    title: []const u8,
    payload: []const u8,
    nav_payload_b64: ?[]const u8,
) !void {
    std.debug.assert(output_path.len > 0);
    std.debug.assert(title.len <= std.math.maxInt(u32));
    std.debug.assert(payload.len <= std.math.maxInt(u32));
    const file = try std.Io.Dir.cwd().createFile(io, output_path, .{ .truncate = true });
    defer file.close(io);

    try file.writeStreamingAll(io, "<!DOCTYPE html>\n<html lang=\"en\" data-theme=\"catppuccin-latte\">\n<head>\n");
    try file.writeStreamingAll(io, "  <meta charset=\"UTF-8\">\n");
    try file.writeStreamingAll(io, "  <script type=\"application/json\" id=\"review-data\">\n");
    try writeEmbeddedJson(io, file, payload);
    try file.writeStreamingAll(io, "\n  </script>\n  <script>window.REVIEW_DATA = JSON.parse(document.getElementById(\"review-data\").textContent);</script>\n");
    if (nav_payload_b64) |nav_b64| {
        if (nav_b64.len > 0) {
            std.debug.assert(nav_b64.len <= std.math.maxInt(u32));
            std.debug.assert(std.mem.indexOfScalar(u8, nav_b64, '<') == null);
            try file.writeStreamingAll(io, "  <script type=\"application/gzip+base64\" id=\"nav-data\">");
            try file.writeStreamingAll(io, nav_b64);
            try file.writeStreamingAll(io, "</script>\n");
        }
    }
    try file.writeStreamingAll(io, "  <title>");
    try writeEscapedHtmlText(io, file, title);
    try file.writeStreamingAll(io, "</title>\n");
    try file.writeStreamingAll(io, "  <meta name=\"viewport\" content=\"width=device-width, initial-scale=1.0\">\n");
    try writeThemeBootScript(io, file, "matcha-review-theme");
    try file.writeStreamingAll(io, "\n  <style>");
    for (assets.themes) |theme_asset| {
        try file.writeStreamingAll(io, theme_asset.css);
        try file.writeStreamingAll(io, "\n");
    }
    try file.writeStreamingAll(io, "</style>\n");
    if (assets.optionalReviewCss()) |css| {
        try file.writeStreamingAll(io, "  <style>");
        try writeStyle(io, file, css);
        try file.writeStreamingAll(io, "</style>\n");
    }
    try file.writeStreamingAll(io, "</head>\n<body>\n  <div id=\"review-root\"></div>\n  <script>\n");
    if (assets.optionalReviewJs()) |js| try file.writeStreamingAll(io, js.contents);
    try file.writeStreamingAll(io, "\n  </script>\n</body>\n</html>\n");
}

fn writeEscapedHtmlText(io: std.Io, file: std.Io.File, text: []const u8) !void {
    std.debug.assert(text.len <= std.math.maxInt(u32));
    for (text) |byte| switch (byte) {
        '&' => try file.writeStreamingAll(io, "&amp;"),
        '<' => try file.writeStreamingAll(io, "&lt;"),
        '>' => try file.writeStreamingAll(io, "&gt;"),
        '"' => try file.writeStreamingAll(io, "&quot;"),
        '\'' => try file.writeStreamingAll(io, "&#39;"),
        else => try file.writeStreamingAll(io, &[_]u8{byte}),
    };
}

fn writeEmbeddedJson(io: std.Io, file: std.Io.File, payload: []const u8) !void {
    std.debug.assert(payload.len <= std.math.maxInt(u32));
    for (payload, 0..) |byte, index| {
        std.debug.assert(index < payload.len);
        if (byte == '<') {
            try file.writeStreamingAll(io, "\\u003c");
        } else {
            try file.writeStreamingAll(io, payload[index .. index + 1]);
        }
    }
}

fn writeStyle(io: std.Io, file: std.Io.File, text_asset: *const assets.TextAsset) !void {
    std.debug.assert(@intFromPtr(text_asset) != 0);
    std.debug.assert(text_asset.contents.len <= std.math.maxInt(u32));
    try file.writeStreamingAll(io, text_asset.contents);
}

fn writeThemeBootScript(io: std.Io, file: std.Io.File, storage_key: []const u8) !void {
    std.debug.assert(storage_key.len > 0);
    std.debug.assert(storage_key.len <= std.math.maxInt(u32));
    std.debug.assert(assets.themes.len > 0);
    try file.writeStreamingAll(io, "<script>\n");
    try file.writeStreamingAll(io, "  (function () {\n");
    try file.writeStreamingAll(io, "    var themes = new Set([");
    for (assets.themes, 0..) |theme_asset, index| {
        if (index > 0) {
            try file.writeStreamingAll(io, ",");
        }
        try file.writeStreamingAll(io, "\"");
        try file.writeStreamingAll(io, theme_asset.name);
        try file.writeStreamingAll(io, "\"");
    }
    try file.writeStreamingAll(io, "]);\n");
    try file.writeStreamingAll(io, "    try {\n");
    try file.writeStreamingAll(io, "      var saved = localStorage.getItem(\"");
    try file.writeStreamingAll(io, storage_key);
    try file.writeStreamingAll(io, "\");\n");
    try file.writeStreamingAll(io, "      if (themes.has(saved)) {\n");
    try file.writeStreamingAll(io, "        document.documentElement.setAttribute(");
    try file.writeStreamingAll(io, "\"data-theme\", saved);\n");
    try file.writeStreamingAll(io, "      }\n");
    try file.writeStreamingAll(io, "    } catch {}\n");
    try file.writeStreamingAll(io, "  })();\n");
    try file.writeStreamingAll(io, "</script>");
}
