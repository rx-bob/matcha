const std = @import("std");
const form_mod = @import("../../../src/loop/tui/form.zig");
const options = @import("../../../src/loop/loop_options.zig");

fn makeForm(mode: form_mod.FormMode) form_mod.FormState {
    return form_mod.FormState.init(.{ .backend = .codex, .prompt = "objective" }, .{}, mode);
}

test "launch form validates prompt and edits prompt inline" {
    var form = form_mod.FormState.init(.{ .backend = .codex, .prompt = "" }, .{}, .launch);
    defer form.deinit(std.testing.allocator);
    form.cursor = 0;
    try std.testing.expectEqual(form_mod.FormAction.none, form.handleKey(.enter));
    try std.testing.expectEqual(form_mod.ValidationError.missing_prompt, form.validate().?);
    try std.testing.expectEqual(form_mod.View.text_input, form.view);
    _ = form.handleKey(.{ .char = 'b' });
    _ = form.handleKey(.{ .char = 'u' });
    _ = form.handleKey(.{ .char = 'i' });
    _ = form.handleKey(.enter);
    try std.testing.expectEqualStrings("bui", form.run.prompt);
    form.cursor = form.rowCount() - 1;
    try std.testing.expectEqual(form_mod.FormAction.start, form.handleKey(.enter));
}

test "launch starts immediately when prompt is already present" {
    var form = makeForm(.launch);
    defer form.deinit(std.testing.allocator);
    try std.testing.expectEqual(form_mod.FormAction.start, form.handleKey(.enter));
}

test "startup saves defaults without a prompt but validates policy" {
    var form = form_mod.FormState.init(.{ .backend = .codex, .prompt = "" }, .{}, .launch);
    defer form.deinit(std.testing.allocator);
    try std.testing.expectEqual(.save_defaults, form.handleKey(.{ .char = 's' }));
    form.run.sandbox = .@"read-only";
    try std.testing.expectEqual(.none, form.handleKey(.{ .char = 's' }));
    try std.testing.expect(form.error_message != null);
}

test "fresh mode disables compaction and restores continue mode" {
    var form = makeForm(.launch);
    defer form.deinit(std.testing.allocator);
    form.run.compact_threshold_pct = 75;
    form.cursor = 4;
    _ = form.handleKey(.enter);
    try std.testing.expectEqual(options.ContextMode.fresh, form.run.context_mode);
    form.cursor = 5;
    _ = form.handleKey(.enter);
    try std.testing.expectEqual(form_mod.View.main, form.view);
    try std.testing.expectEqual(@as(?u8, 75), form.run.compact_threshold_pct);
    form.cursor = 4;
    _ = form.handleKey(.enter);
    try std.testing.expectEqual(options.ContextMode.@"continue", form.run.context_mode);
    form.cursor = 5;
    _ = form.handleKey(.enter);
    for (0..2) |_| _ = form.handleKey(.backspace);
    _ = form.handleKey(.{ .char = '8' });
    _ = form.handleKey(.{ .char = '1' });
    _ = form.handleKey(.enter);
    try std.testing.expectEqual(@as(?u8, 81), form.run.compact_threshold_pct);
}

test "limits accept numeric and duration edits" {
    var form = makeForm(.launch);
    defer form.deinit(std.testing.allocator);
    form.cursor = 6;
    _ = form.handleKey(.enter);
    for ("25") |char| _ = form.handleKey(.{ .char = char });
    _ = form.handleKey(.enter);
    try std.testing.expectEqual(@as(?u32, 25), form.run.max_turns);
    form.cursor = 7;
    _ = form.handleKey(.enter);
    for ("10m") |char| _ = form.handleKey(.{ .char = char });
    _ = form.handleKey(.enter);
    try std.testing.expectEqual(@as(?u64, 600), form.run.turn_timeout_seconds);
}

test "invalid edits stay open without clearing the previous limit" {
    var form = makeForm(.launch);
    defer form.deinit(std.testing.allocator);
    form.run.compact_threshold_pct = 75;
    form.cursor = 5;
    _ = form.handleKey(.enter);
    for ("101") |char| _ = form.handleKey(.{ .char = char });
    _ = form.handleKey(.enter);
    try std.testing.expectEqual(form_mod.View.text_input, form.view);
    try std.testing.expectEqual(@as(?u8, 75), form.run.compact_threshold_pct);
    try std.testing.expect(form.error_message != null);
}

test "list editing preserves existing entries and accepts additions" {
    var form = makeForm(.launch);
    defer form.deinit(std.testing.allocator);
    form.run.env_files = &.{ "first,one.env", "second\\two.env" };
    form.view = .advanced;
    form.cursor = 6;
    _ = form.handleKey(.enter);
    _ = form.handleKey(.{ .char = ',' });
    for ("third.env") |char| _ = form.handleKey(.{ .char = char });
    _ = form.handleKey(.enter);
    try std.testing.expectEqual(@as(usize, 3), form.run.env_files.len);
    try std.testing.expectEqualStrings("first,one.env", form.run.env_files[0]);
    try std.testing.expectEqualStrings("second\\two.env", form.run.env_files[1]);
    try std.testing.expectEqualStrings("third.env", form.run.env_files[2]);
}

test "resume verifier settings are unavailable when verify is disabled" {
    var form = makeForm(.@"resume");
    defer form.deinit(std.testing.allocator);
    form.run.verify_enabled = false;
    form.cursor = 6;
    _ = form.handleKey(.enter);
    try std.testing.expectEqual(form_mod.View.main, form.view);
    try std.testing.expect(form.error_message != null);
    _ = form.handleKey(.tab);
    try std.testing.expectEqual(form_mod.View.main, form.view);
}

test "verifier backend changes clear inherited model selection and wrap to worker" {
    var form = makeForm(.launch);
    defer form.deinit(std.testing.allocator);
    form.run.verifier = .codex;
    form.run.verifier_options.model = "codex-model";
    form.run.verifier_options.model_explicit = true;
    form.view = .verifier;
    form.cursor = 1;
    _ = form.handleKey(.enter);
    try std.testing.expectEqual(options.BackendKind.droid, form.run.verifier.?);
    try std.testing.expect(form.run.verifier_options.model == null);
    try std.testing.expect(!form.run.verifier_options.model_explicit);
    form.run.verifier = .agy;
    _ = form.handleKey(.enter);
    try std.testing.expect(form.run.verifier == null);
}

test "prompt replacement clears prompt-file provenance" {
    var form = makeForm(.launch);
    defer form.deinit(std.testing.allocator);
    form.run.prompt_file = "objective.md";
    form.cursor = 0;
    _ = form.handleKey(.enter);
    for (0.."objective".len) |_| _ = form.handleKey(.backspace);
    _ = form.handleKey(.{ .char = 'n' });
    _ = form.handleKey(.enter);
    try std.testing.expectEqualStrings("n", form.run.prompt);
    try std.testing.expect(form.run.prompt_file == null);
}

test "verifier and advanced drill-ins edit settings" {
    var form = makeForm(.launch);
    defer form.deinit(std.testing.allocator);
    form.cursor = 12;
    _ = form.handleKey(.enter);
    try std.testing.expectEqual(form_mod.View.verifier, form.view);
    form.cursor = 0;
    _ = form.handleKey(.enter);
    try std.testing.expect(!form.run.verify_enabled);
    _ = form.handleKey(.escape);
    form.cursor = 13;
    _ = form.handleKey(.enter);
    try std.testing.expectEqual(form_mod.View.advanced, form.view);
    form.cursor = 3;
    _ = form.handleKey(.enter);
    try std.testing.expectEqual(options.OutputMode.quiet, form.run.output_mode);
}

test "defaults conversion includes config fields and omits run prompt" {
    var form = makeForm(.defaults_only);
    defer form.deinit(std.testing.allocator);
    form.run.context_mode = .fresh;
    form.run.env_files = &.{ "first.env", "second.env" };
    form.run.context_window = 1234;
    const defaults = form.toUserConfig();
    try std.testing.expectEqual(options.ContextMode.fresh, defaults.context_mode);
    try std.testing.expectEqual(@as(u64, 1234), defaults.context_window.?);
    try std.testing.expectEqual(@as(usize, 2), defaults.env_files.len);
    try std.testing.expect(defaults.prompt_file == null);
}

test "resume form exposes only resumable main controls" {
    var form = makeForm(.@"resume");
    defer form.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 9), form.rowCount());
    form.cursor = 2;
    _ = form.handleKey(.enter);
    try std.testing.expectEqual(options.ContextMode.fresh, form.run.context_mode);
    form.run.yolo = true;
    form.run.sandbox = .@"workspace-write";
    try std.testing.expectEqual(form_mod.ValidationError.invalid_policy, form.validate().?);
}

test "project override provenance and output copy are retained" {
    var form = form_mod.FormState.init(
        .{ .backend = .codex, .prompt = "objective" },
        .{ .model = true },
        .launch,
    );
    defer form.deinit(std.testing.allocator);
    try std.testing.expect(form.overrides.model);
    const copied = form.toRunOptions();
    try std.testing.expectEqualStrings("objective", copied.prompt);
}

test "model picker offers default and custom model entries" {
    var form = makeForm(.launch);
    defer form.deinit(std.testing.allocator);
    form.cursor = 2;
    _ = form.handleKey(.enter);
    try std.testing.expectEqual(form_mod.View.picker, form.view);
    try std.testing.expectEqual(@as(usize, 2), form.pickerCount());
    form.picker_cursor = 1;
    _ = form.handleKey(.enter);
    try std.testing.expectEqual(form_mod.View.text_input, form.view);
    _ = form.handleKey(.{ .char = 'x' });
    _ = form.handleKey(.enter);
    try std.testing.expectEqualStrings("x", form.run.model.?);
    try std.testing.expectEqual(form_mod.View.main, form.view);
}

test "policy cycle reaches every value and wraps back to default" {
    var form = makeForm(.launch);
    defer form.deinit(std.testing.allocator);
    form.cursor = 10;
    const steps = [_]struct { sandbox: ?options.SandboxPolicy, yolo: bool }{
        .{ .sandbox = .@"workspace-write", .yolo = false },
        .{ .sandbox = .@"danger-full-access", .yolo = false },
        .{ .sandbox = .@"backend-default", .yolo = false },
        .{ .sandbox = null, .yolo = true },
        .{ .sandbox = null, .yolo = false },
    };
    for (steps) |step| {
        _ = form.handleKey(.right);
        try std.testing.expectEqual(step.sandbox, form.run.sandbox);
        try std.testing.expectEqual(step.yolo, form.run.yolo);
    }
    try std.testing.expectEqual(@as(?options.SandboxPolicy, null), form.run.sandbox);
    try std.testing.expect(!form.run.yolo);
    try std.testing.expect(form.validate() == null);
}

test "policy cycle skips sandbox values the backend cannot enforce" {
    var form = form_mod.FormState.init(.{ .backend = .droid, .prompt = "objective" }, .{}, .launch);
    defer form.deinit(std.testing.allocator);
    form.cursor = 10;
    _ = form.handleKey(.right);
    try std.testing.expectEqual(options.SandboxPolicy.@"backend-default", form.run.sandbox.?);
    _ = form.handleKey(.right);
    try std.testing.expect(form.run.sandbox == null);
    try std.testing.expect(form.run.yolo);
    _ = form.handleKey(.right);
    try std.testing.expect(form.run.sandbox == null);
    try std.testing.expect(!form.run.yolo);
    try std.testing.expect(form.validate() == null);
}

test "start rejects fresh context combined with a compact threshold" {
    var form = makeForm(.launch);
    defer form.deinit(std.testing.allocator);
    form.run.compact_threshold_pct = 75;
    form.run.context_mode = .fresh;
    try std.testing.expectEqual(form_mod.ValidationError.invalid_context, form.validate().?);
    try std.testing.expectEqual(form_mod.FormAction.none, form.handleKey(.{ .char = 'r' }));
    try std.testing.expect(form.error_message != null);
    try std.testing.expectEqual(@as(?u8, 75), form.run.compact_threshold_pct);
    form.run.context_mode = .@"continue";
    try std.testing.expect(form.validate() == null);
    try std.testing.expectEqual(form_mod.FormAction.start, form.handleKey(.{ .char = 'r' }));
}

test "saving defaults rejects fresh context combined with a compact threshold" {
    var form = makeForm(.defaults_only);
    defer form.deinit(std.testing.allocator);
    form.run.compact_threshold_pct = 75;
    form.run.context_mode = .fresh;
    try std.testing.expectEqual(form_mod.FormAction.none, form.handleKey(.{ .char = 's' }));
    try std.testing.expect(form.error_message != null);
    form.run.context_mode = .@"continue";
    try std.testing.expectEqual(
        form_mod.FormAction.save_defaults,
        form.handleKey(.{ .char = 's' }),
    );
}

test "fresh conversions drop the compact threshold and restore it for continue" {
    var form = makeForm(.launch);
    defer form.deinit(std.testing.allocator);
    form.run.compact_threshold_pct = 75;
    form.run.context_mode = .fresh;
    try std.testing.expect(form.toRunOptions().compact_threshold_pct == null);
    try std.testing.expect(form.toUserConfig().compact_threshold_pct == null);
    try std.testing.expectEqual(@as(?u8, 75), form.run.compact_threshold_pct);
    form.run.context_mode = .@"continue";
    try std.testing.expectEqual(@as(?u8, 75), form.toRunOptions().compact_threshold_pct.?);
    try std.testing.expectEqual(@as(?u8, 75), form.toUserConfig().compact_threshold_pct.?);
}

test "etiquette interval editor opens prefilled and submits unchanged" {
    var form = makeForm(.launch);
    defer form.deinit(std.testing.allocator);
    form.run.etiquette_reminder_every = 5;
    form.view = .advanced;
    form.cursor = 4;
    _ = form.handleKey(.enter);
    try std.testing.expectEqual(form_mod.View.text_input, form.view);
    try std.testing.expectEqualStrings("5", form.edit_buffer[0..form.edit_len]);
    try std.testing.expectEqual(form_mod.FormAction.none, form.handleKey(.enter));
    try std.testing.expect(form.error_message == null);
    try std.testing.expectEqual(@as(u32, 5), form.run.etiquette_reminder_every);
    try std.testing.expectEqual(form_mod.View.advanced, form.view);
}
