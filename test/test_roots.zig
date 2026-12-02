test {
    _ = @import("etiquette/etiquette_agy_test.zig");
    _ = @import("etiquette/etiquette_codex_test.zig");
    _ = @import("etiquette/etiquette_droid_test.zig");
    _ = @import("etiquette/etiquette_hooks_test.zig");
    _ = @import("etiquette/etiquette_install_test.zig");
    _ = @import("etiquette/etiquette_test.zig");
    _ = @import("json_input_test.zig");
    _ = @import("loop/loop_backend_test.zig");
    _ = @import("loop/loop_config_test.zig");
    _ = @import("loop/loop_log_test.zig");
    _ = @import("loop/loop_models_test.zig");
    _ = @import("loop/loop_options_test.zig");
    _ = @import("loop/loop_prompts_test.zig");
    _ = @import("loop/loop_test.zig");
    _ = @import("loop/loop_store_test.zig");
    _ = @import("loop/loop_stream_test.zig");
    _ = @import("loop/tui/form_test.zig");
    _ = @import("loop/tui/render_test.zig");
    _ = @import("loop/loop_summary_test.zig");
    _ = @import("module_root_test.zig");
    _ = @import("path_test.zig");
    _ = @import("plan_read_test.zig");
    _ = @import("root_test.zig");
    _ = @import("render/render_html_test.zig");
    _ = @import("render/render_toon_test.zig");
    _ = @import("review/review_schema_test.zig");
    _ = @import("review/signals/schema_test.zig");
    _ = @import("review/signals/ts_runtime_test.zig");
    _ = @import("review/signals/ts_metrics_test.zig");
    _ = @import("review/signals/config_test.zig");
    _ = @import("review/signals/scorer_test.zig");
    _ = @import("review/signals/diff_heuristics_test.zig");
    _ = @import("review/signals/git_history_test.zig");
    _ = @import("review/signals/pipeline_test.zig");
    _ = @import("review/signals/scip_fanin_test.zig");
    _ = @import("review/review_personas_test.zig");
    _ = @import("review/review_git_test.zig");
    _ = @import("review/review_discuss_test.zig");
    _ = @import("review/review_runner_test.zig");
    _ = @import("review/review_options_test.zig");
    _ = @import("review/review_progress_test.zig");
    _ = @import("review/review_test.zig");
    _ = @import("serve/scan_ownership_test.zig");
    _ = @import("serve/serve_catalog_test.zig");
    _ = @import("serve/serve_integration_test.zig");
    _ = @import("serve/serve_test.zig");
    _ = @import("serve/serve_options_test.zig");
    _ = @import("serve/serve_routes_test.zig");
    _ = @import("serve/serve_review_api_test.zig");
}

test {
    _ = @import("review/review_pr_test.zig");
    _ = @import("review/review_worktree_test.zig");
}

test {
    _ = @import("nav/nav_index_test.zig");
    _ = @import("nav/scip_proto_test.zig");
    _ = @import("nav/scip_compile_test.zig");
    _ = @import("nav/nav_store_test.zig");
    _ = @import("nav/nav_slice_test.zig");
    _ = @import("nav/scip_runner_test.zig");
}
