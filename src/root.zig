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
pub const review_schema = @import("review/review_schema.zig");
pub const review_signals_schema = @import("review/signals/schema.zig");
pub const review_signals_ts_runtime = @import("review/signals/ts_runtime.zig");
pub const review_signals_config = @import("review/signals/config.zig");
pub const review_signals_scorer = @import("review/signals/scorer.zig");
pub const review_signals_diff_heuristics = @import("review/signals/diff_heuristics.zig");
pub const review_signals_git_history = @import("review/signals/git_history.zig");
pub const review_signals_pipeline = @import("review/signals/pipeline.zig");
pub const review_signals_scip_fanin = @import("review/signals/scip_fanin.zig");
pub const review_signals_ts_metrics = @import("review/signals/ts_metrics.zig");
pub const review_personas = @import("review/review_personas.zig");
pub const review_git = @import("review/review_git.zig");
pub const review_runner = @import("review/review_runner.zig");
pub const review_options = @import("review/review_options.zig");
pub const review_progress = @import("review/review_progress.zig");
pub const review = @import("review/review.zig");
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

pub const review_pr = @import("review/review_pr.zig");

pub const review_worktree = @import("review/review_worktree.zig");

pub const serve_review_api = @import("serve/serve_review_api.zig");

pub const nav_index = @import("nav/nav_index.zig");
pub const scip_proto = @import("nav/scip_proto.zig");
pub const scip_compile = @import("nav/scip_compile.zig");
pub const nav_store = @import("nav/nav_store.zig");
pub const nav_slice = @import("nav/nav_slice.zig");
pub const scip_runner = @import("nav/scip_runner.zig");
