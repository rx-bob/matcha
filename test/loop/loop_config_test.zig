const std = @import("std");
const subject = @import("../../src/loop/loop_config.zig");
const Config = subject.Config;
const ProjectOverrides = subject.ProjectOverrides;
const applyEnvFile = subject.applyEnvFile;
const etiquette = subject.etiquette;
const load = subject.load;
const loadAtPath = subject.loadAtPath;
const loadAtPathWithDiagnostic = subject.loadAtPathWithDiagnostic;
const loadEtiquetteReminderEveryAtPath = subject.loadEtiquetteReminderEveryAtPath;
const options = subject.options;
const path = subject.path;
const resolve = subject.resolve;
const resolveExecutablePath = subject.resolveExecutablePath;
const save = subject.save;
const saveAtPath = subject.saveAtPath;

test "config load releases allocations at every OOM point" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const config_path = try std.fmt.allocPrint(
        allocator,
        ".zig-cache/tmp/{s}/loop.json",
        .{tmp.sub_path},
    );
    defer allocator.free(config_path);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "loop.json",
        .data = "{\"schema_version\":1,\"backend\":\"codex\",\"model\":\"audit-model\",\"max_tu" ++
            "rns\":4}",
    });

    var saw_success = false;
    for (0..64) |fail_index| {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        if (loadAtPath(failing.allocator(), std.testing.io, config_path)) |parsed| {
            var owned = parsed;
            owned.deinit();
            saw_success = true;
        } else |_| {}
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (saw_success and !failing.has_induced_failure) break;
    }
    try std.testing.expect(saw_success);
}

test "dotenv keeps literal values and reports malformed source lines" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try std.fmt.allocPrint(
        allocator,
        ".zig-cache/tmp/{s}/values.env",
        .{tmp.sub_path},
    );
    defer allocator.free(file);
    try tmp.dir.writeFile(
        std.testing.io,
        .{
            .sub_path = "values.env",
            .data = "# comment\nexport JAVA_HOME=\"/opt/jdk " ++
                "21\"\r\nPATH='$HOME/bin'\nEMPTY=\nA=one=two\nA=last\n",
        },
    );
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var entries: []const options.EnvEntry = &.{};
    var diagnostic = std.Io.Writer.Allocating.init(allocator);
    defer diagnostic.deinit();
    try applyEnvFile(arena.allocator(), std.testing.io, &entries, file, &diagnostic.writer);
    try std.testing.expectEqual(@as(usize, 4), entries.len);
    try std.testing.expectEqualStrings("/opt/jdk 21", entries[0].value);
    try std.testing.expectEqualStrings("$HOME/bin", entries[1].value);
    try std.testing.expectEqualStrings("", entries[2].value);
    try std.testing.expectEqualStrings("last", entries[3].value);
    try tmp.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "values.env", .data = "GOOD=one\nBROKEN=\"unterminated\n" },
    );
    try std.testing.expectError(
        error.InvalidEnvFile,
        applyEnvFile(arena.allocator(), std.testing.io, &entries, file, &diagnostic.writer),
    );
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.written(), ":2:") != null);
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.written(), "unterminated") == null);
}

test "README project loop example resolves through real config path" {
    const readme = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "README.md",
        std.testing.allocator,
        .limited(256 * 1024),
    );
    defer std.testing.allocator.free(readme);
    const heading = std.mem.indexOf(
        u8,
        readme,
        "### Loops",
    ) orelse return error.MissingDocumentation;
    const open_fence = std.mem.indexOfPos(
        u8,
        readme,
        heading,
        "```json\n",
    ) orelse return error.MissingDocumentation;
    const json_start = open_fence + "```json\n".len;
    const json_end = std.mem.indexOfPos(
        u8,
        readme,
        json_start,
        "\n```",
    ) orelse return error.MissingDocumentation;
    const readme_example = readme[json_start..json_end];

    var readme_tmp = std.testing.tmpDir(.{});
    defer readme_tmp.cleanup();
    try readme_tmp.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "project.json", .data = readme_example },
    );
    const readme_project = try std.fmt.allocPrint(
        std.testing.allocator,
        ".zig-cache/tmp/{s}/project.json",
        .{readme_tmp.sub_path},
    );
    defer std.testing.allocator.free(readme_project);
    var buffer: [1024]u8 = undefined;
    var diagnostic: std.Io.Writer = .fixed(&buffer);
    var readme_resolved = try resolve(
        std.testing.allocator,
        std.testing.io,
        .{ .backend = .codex, .prompt = "" },
        null,
        readme_project,
        &diagnostic,
    );
    defer readme_resolved.deinit();
    try std.testing.expectEqual(@as(?u32, 50), readme_resolved.run.max_turns);
    try std.testing.expect(
        std.mem.endsWith(u8, readme_resolved.run.prompt_file.?, "/prompts/task.md"),
    );

    const example =
        \\{
        \\  "schema_version": 1,
        \\  "loop": {
        \\    "backend": "codex",
        \\    "prompt_file": "prompts/task.md",
        \\    "max_turns": 50,
        \\    "env_files": [".matcha.env"],
        \\    "env": { "TOOLCHAIN_HOME": "/opt/toolchains/current" },
        \\    "path_prepend": ["tools/bin"],
        \\    "log_dir": "build/agent-logs",
        \\    "verifier": { "backend": "codex", "args": [] }
        \\  }
        \\}
    ;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project.json", .data = example });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".matcha.env", .data = "LANGUAGE=en\n" });
    const project = try std.fmt.allocPrint(
        std.testing.allocator,
        ".zig-cache/tmp/{s}/project.json",
        .{tmp.sub_path},
    );
    defer std.testing.allocator.free(project);
    diagnostic = .fixed(&buffer);
    var resolved = try resolve(
        std.testing.allocator,
        std.testing.io,
        .{ .backend = .codex, .prompt = "" },
        null,
        project,
        &diagnostic,
    );
    defer resolved.deinit();
    try std.testing.expectEqual(@as(?u32, 50), resolved.run.max_turns);
    try std.testing.expectEqualStrings("en", resolved.run.env[0].value);
    try std.testing.expectEqualStrings("/opt/toolchains/current", resolved.run.env[1].value);
    try std.testing.expect(std.mem.endsWith(u8, resolved.run.prompt_file.?, "/prompts/task.md"));
    try std.testing.expect(std.mem.endsWith(u8, resolved.run.path_prepend[0], "/tools/bin"));
    try std.testing.expect(std.mem.endsWith(u8, resolved.run.log_dir.?, "/build/agent-logs"));
    try std.testing.expect(resolved.run.verifier_options.args_explicit);
    try std.testing.expectEqual(@as(usize, 0), resolved.run.verifier_options.args.len);
}

test "config and cli environment layers flatten with source-relative path prefixes" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const user = try std.fmt.allocPrint(a, "{s}/user.json", .{root});
    defer a.free(user);
    const project = try std.fmt.allocPrint(a, "{s}/project.json", .{root});
    defer a.free(project);
    const cli_file = try std.fmt.allocPrint(a, "{s}/cli.env", .{root});
    defer a.free(cli_file);
    try tmp.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "user.env", .data = "X=user-file\nU=user\n" },
    );
    try tmp.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "project.env", .data = "X=project-file\nP=project\n" },
    );
    try tmp.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "cli.env", .data = "X=cli-file\nC=cli\n" },
    );
    try tmp.dir.writeFile(
        std.testing.io,
        .{
            .sub_path = "user.json",
            .data = "{\"env_files\":[\"user.env\"],\"env\":{\"X\":\"user-direct\"}" ++
                ",\"path_prepend\":[\"user-bin\"]}",
        },
    );
    try tmp.dir.writeFile(
        std.testing.io,
        .{
            .sub_path = "project.json",
            .data = "{\"schema_version\":1,\"loop\":{\"env_files\":[\"project.env\"]" ++
                ",\"env\":{\"X\":\"project-direct\"},\"path_prepend\":[\"project-bin\"]}}",
        },
    );
    var diagnostic = std.Io.Writer.Allocating.init(a);
    defer diagnostic.deinit();
    var resolved = try resolve(
        a,
        std.testing.io,
        .{
            .backend = .codex,
            .prompt = "task",
            .env_files = &.{cli_file},
            .env = &.{.{ .key = "X", .value = "cli-direct" }},
        },
        user,
        project,
        &diagnostic.writer,
    );
    defer resolved.deinit();
    try std.testing.expectEqual(@as(usize, 4), resolved.run.env.len);
    for (resolved.run.env) |entry| {
        if (std.mem.eql(u8, entry.key, "X")) try std.testing.expectEqualStrings(
            "cli-direct",
            entry.value,
        );
    }
    try std.testing.expectEqualStrings("U", resolved.run.env[1].key);
    try std.testing.expectEqualStrings(
        "project-bin",
        std.fs.path.basename(resolved.run.path_prepend[0]),
    );
    try std.testing.expect(std.fs.path.isAbsolute(resolved.run.path_prepend[0]));
    var with_cli_paths = try resolve(
        a,
        std.testing.io,
        .{
            .backend = .codex,
            .prompt = "task",
            .path_prepend = &.{ "first-bin", "second-bin" },
            .path_prepend_explicit = true,
        },
        user,
        project,
        &diagnostic.writer,
    );
    defer with_cli_paths.deinit();
    try std.testing.expectEqual(@as(usize, 2), with_cli_paths.run.path_prepend.len);
    try std.testing.expectEqualStrings(
        "first-bin",
        std.fs.path.basename(with_cli_paths.run.path_prepend[0]),
    );
    try std.testing.expectEqualStrings(
        "second-bin",
        std.fs.path.basename(with_cli_paths.run.path_prepend[1]),
    );
}

test "config save releases allocations at every OOM point" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var saw_success = false;
    for (0..64) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            std.testing.allocator,
            .{ .fail_index = fail_index },
        );
        const config_path = std.fmt.allocPrint(
            failing.allocator(),
            ".zig-cache/tmp/{s}/matcha/loop.json",
            .{tmp.sub_path},
        ) catch {
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            continue;
        };
        if (saveAtPath(
            failing.allocator(),
            std.testing.io,
            config_path,
            .{ .model = "audit-model", .max_turns = 4 },
        )) |saved_path| {
            failing.allocator().free(saved_path);
            saw_success = true;
        } else |_| {}
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (saw_success and !failing.has_induced_failure) break;
    }
    try std.testing.expect(saw_success);
}

test "resolution preserves field presence, clears, path origins, and CLI precedence" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "user", .default_dir);
    try tmp.dir.createDir(std.testing.io, "project", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "user/loop.json",
        .data = "{\"backend\":\"droid\",\"model\":\"user-model\",\"max_turns\":9," ++
            "\"prompt_file\":\"tasks/user.md\",\"yolo\":true,\"verify_enabled\":true," ++
            "\"extra_backend_args\":[\"--user\"],\"token_budget\":500,\"timeout_seconds\":90}",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "project/.matcha.json",
        .data = "{\"schema_version\":1,\"loop\":{\"backend\":\"agy\",\"model\":null,\"max_turn" ++
            "s\":null," ++
            "\"yolo\":false,\"verify_enabled\":false,\"extra_backend_args\":[]," ++
            "\"token_budget\":null}}",
    });
    const user = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/user/loop.json", .{tmp.sub_path});
    defer a.free(user);
    const project = try std.fmt.allocPrint(
        a,
        ".zig-cache/tmp/{s}/project/.matcha.json",
        .{tmp.sub_path},
    );
    defer a.free(project);
    var diag: std.Io.Writer.Allocating = .init(a);
    defer diag.deinit();
    var inherited = try resolve(
        a,
        std.testing.io,
        .{ .backend = .codex, .prompt = "explicit" },
        user,
        project,
        &diag.writer,
    );
    defer inherited.deinit();
    try std.testing.expectEqual(options.BackendKind.agy, inherited.run.backend);
    try std.testing.expect(inherited.run.model == null);
    try std.testing.expect(inherited.run.max_turns == null);
    try std.testing.expect(inherited.run.token_budget == null);
    try std.testing.expect(!inherited.run.yolo);
    try std.testing.expect(!inherited.run.verify_enabled);
    try std.testing.expectEqual(@as(usize, 0), inherited.run.extra_backend_args.len);
    try std.testing.expectEqual(@as(u64, 90), inherited.run.timeout_seconds.?);
    const expected_prompt = try std.fs.path.resolve(
        a,
        &.{ std.fs.path.dirname(user).?, "tasks/user.md" },
    );
    defer a.free(expected_prompt);
    try std.testing.expectEqualStrings(expected_prompt, inherited.run.prompt_file.?);

    var overridden = try resolve(a, std.testing.io, .{
        .backend = .codex,
        .backend_explicit = true,
        .prompt = "explicit",
        .model = "cli-model",
        .max_turns = null,
        .turn_limit_explicit = true,
        .prompt_file = "cli.md",
        .yolo = true,
        .verifier = .codex,
        .token_budget = 12,
        .extra_args_explicit = true,
        .extra_backend_args = &.{"--cli"},
    }, user, project, &diag.writer);
    defer overridden.deinit();
    try std.testing.expectEqual(options.BackendKind.codex, overridden.run.backend);
    try std.testing.expectEqualStrings("cli-model", overridden.run.model.?);
    try std.testing.expect(overridden.run.max_turns == null);
    try std.testing.expect(overridden.run.yolo);
    try std.testing.expect(overridden.run.verify_enabled);
    try std.testing.expectEqual(@as(u64, 12), overridden.run.token_budget.?);
    try std.testing.expectEqualStrings("--cli", overridden.run.extra_backend_args[0]);
    try std.testing.expectEqualStrings("cli.md", overridden.run.prompt_file.?);
}

test "resolution only opens selected files and diagnoses invalid explicit sources" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const selected = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/selected.json", .{tmp.sub_path});
    defer a.free(selected);
    var diag: std.Io.Writer.Allocating = .init(a);
    defer diag.deinit();
    var absent = try resolve(
        a,
        std.testing.io,
        .{ .backend = .codex, .prompt = "x" },
        null,
        selected,
        &diag.writer,
    );
    absent.deinit();
    try std.testing.expectError(
        error.FileNotFound,
        resolve(
            a,
            std.testing.io,
            .{ .backend = .codex, .prompt = "x", .config_path = selected },
            null,
            selected,
            &diag.writer,
        ),
    );
    const cases = [_]struct { json: []const u8, err: anyerror }{
        .{ .json = "{\"schema_version\":99,\"loop\":{}}", .err = error.UnsupportedSchemaVersion },
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"backend\":\"1\"}}",
            .err = error.InvalidEnumTag,
        },
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"model\":[65]}}",
            .err = error.InvalidFieldType,
        },
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"extra_backend_args\":[[65]]}}",
            .err = error.InvalidFieldType,
        },
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"max_turns\":\"5\"}}",
            .err = error.InvalidFieldType,
        },
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"max_turns\":5.0}}",
            .err = error.InvalidFieldType,
        },
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"backend\":1}}",
            .err = error.InvalidFieldType,
        },
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"verifier\":2}}",
            .err = error.InvalidFieldType,
        },
        .{ .json = "{\"loop\":{}}", .err = error.MissingSchemaVersion },
        .{ .json = "{\"bogus\":1}", .err = error.MissingSchemaVersion },
        .{
            .json = "{\"loop\":{},\"review\":{}}",
            .err = error.MissingSchemaVersion,
        },
        .{
            .json = "{\"review\":{},\"bogus\":1}",
            .err = error.UnknownField,
        },
        .{
            .json = "{\"schema_version\":1,\"bogus\":1}",
            .err = error.UnknownField,
        },
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"mispelled\":true}}",
            .err = error.UnknownField,
        },
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"yolo\":\"true\"}}",
            .err = error.InvalidFieldType,
        },
        .{ .json = "{\"schema_version\":1,\"loop\":{\"max_turns\":0}}", .err = error.InvalidLimit },
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"etiquette\":{\"reminder_every\":2}}}",
            .err = error.UnknownField,
        },
    };
    for (cases) |case| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "selected.json", .data = case.json });
        try std.testing.expectError(
            case.err,
            resolve(
                a,
                std.testing.io,
                .{ .backend = .codex, .prompt = "x", .config_path = selected },
                null,
                selected,
                &diag.writer,
            ),
        );
    }
    try std.testing.expect(std.mem.indexOf(u8, diag.written(), selected) != null);
}

test "project review-only configs are accepted and loop-bearing configs stay versioned" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const selected = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/selected.json", .{tmp.sub_path});
    defer a.free(selected);
    var diag: std.Io.Writer.Allocating = .init(a);
    defer diag.deinit();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "selected.json", .data = "{\"review\":{\"auto\":true}}" });
    var review_only = try resolve(
        a,
        std.testing.io,
        .{ .backend = .codex, .prompt = "x", .config_path = selected },
        null,
        selected,
        &diag.writer,
    );
    review_only.deinit();
    try std.testing.expectEqual(@as(usize, 0), diag.written().len);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "selected.json", .data = "{\"schema_version\":1,\"loop\":{},\"review\":{\"auto\":true}}" });
    var versioned = try resolve(
        a,
        std.testing.io,
        .{ .backend = .codex, .prompt = "x", .config_path = selected },
        null,
        selected,
        &diag.writer,
    );
    versioned.deinit();
    try std.testing.expectEqual(@as(usize, 0), diag.written().len);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "selected.json", .data = "{\"review\":{\"auto\":true},\"loop\":{\"backend\":\"codex\"}}" });
    try std.testing.expectError(
        error.MissingSchemaVersion,
        resolve(
            a,
            std.testing.io,
            .{ .backend = .codex, .prompt = "x", .config_path = selected },
            null,
            selected,
            &diag.writer,
        ),
    );
}

test "resolved layer ownership cleans all partial allocation failures" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(
        std.testing.io,
        .{
            .sub_path = "user.json",
            .data = "{\"model\":\"user\",\"backend_bin\":\"./user " ++
                "tool\",\"prompt_file\":\"user.md\",\"extra_backend_args\":[\"--one\",\"two\"]}",
        },
    );
    try tmp.dir.writeFile(
        std.testing.io,
        .{
            .sub_path = "project.json",
            .data = "{\"schema_version\":1,\"loop\":{\"model\":\"project\",\"prompt_file\":\"pro" ++
                "ject.md\",\"extra_backend_args\":[\"replacement\"]}}",
        },
    );
    const user = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/user.json", .{tmp.sub_path});
    defer a.free(user);
    const project = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/project.json", .{tmp.sub_path});
    defer a.free(project);
    var diag: std.Io.Writer.Allocating = .init(a);
    defer diag.deinit();
    var succeeded = false;
    for (0..128) |fail_index| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        if (resolve(
            failing.allocator(),
            std.testing.io,
            .{ .backend = .codex, .prompt = "explicit" },
            user,
            project,
            &diag.writer,
        )) |resolved| {
            var owned = resolved;
            owned.deinit();
            succeeded = true;
        } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (succeeded and !failing.has_induced_failure) break;
    }
    try std.testing.expect(succeeded);
}

test "legacy user config editing preserves fields outside interactive controls" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(
        std.testing.io,
        .{
            .sub_path = "loop.json",
            .data = "{\"backend\":\"droid\",\"prompt_file\":\"task." ++
                "md\",\"verifier\":\"agy\",\"yolo\":true,\"verify_enabled\":false,\"extra_backen" ++
                "d_args\":[\"--flag\"]" ++
                ",\"token_budget\":500,\"timeout_seconds\":30,\"output_mode\":\"quiet\",\"etique" ++
                "tte\":{\"reminder_every\":2}}",
        },
    );
    const source = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/loop.json", .{tmp.sub_path});
    defer a.free(source);
    var loaded = try loadAtPath(a, std.testing.io, source);
    defer loaded.deinit();
    var edited = loaded.value;
    edited.backend = .codex;
    edited.model = "new-model";
    edited.max_turns = 20;
    const saved = try saveAtPath(a, std.testing.io, try a.dupe(u8, source), edited);
    defer a.free(saved);
    var reread = try loadAtPath(a, std.testing.io, source);
    defer reread.deinit();
    try std.testing.expectEqual(options.BackendKind.codex, reread.value.backend);
    try std.testing.expectEqualStrings("new-model", reread.value.model.?);
    try std.testing.expectEqualStrings("task.md", reread.value.prompt_file.?);
    try std.testing.expectEqual(options.BackendKind.agy, reread.value.verifier.?);
    try std.testing.expect(reread.value.yolo);
    try std.testing.expect(!reread.value.verify_enabled);
    try std.testing.expectEqualStrings("--flag", reread.value.extra_backend_args[0]);
    try std.testing.expectEqual(@as(u64, 500), reread.value.token_budget.?);
    try std.testing.expectEqual(@as(u64, 30), reread.value.timeout_seconds.?);
    try std.testing.expectEqual(options.OutputMode.quiet, reread.value.output_mode);
    try std.testing.expectEqual(@as(u32, 2), reread.value.etiquette_reminder_every);
}

test "interactive save preserves absence of verifier override" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = std.testing.allocator;
    const source = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/loop.json", .{tmp.sub_path});
    defer a.free(source);
    const saved = try saveAtPath(a, std.testing.io, try a.dupe(u8, source), .{ .model = "edited" });
    defer a.free(saved);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, source, a, .limited(4096));
    defer a.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "verifier") == null);
}

test "backend executable resolution preserves source base and bare names" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const user = try std.fs.path.join(a, &.{ root, "user.json" });
    defer a.free(user);
    const project = try std.fs.path.join(a, &.{ root, "project.json" });
    defer a.free(project);
    try tmp.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "user.json", .data = "{\"backend_bin\":\"./tools/worker with spaces\"}" },
    );
    try tmp.dir.writeFile(
        std.testing.io,
        .{
            .sub_path = "project.json",
            .data = "{\"schema_version\":1,\"loop\":{\"model\":\"project-model\"}}",
        },
    );
    var diag: std.Io.Writer.Allocating = .init(a);
    defer diag.deinit();
    var inherited = try resolve(
        a,
        std.testing.io,
        .{ .backend = .codex, .prompt = "x" },
        user,
        project,
        &diag.writer,
    );
    defer inherited.deinit();
    const expected = try resolveExecutablePath(
        a,
        std.testing.io,
        root,
        "./tools/worker with spaces",
    );
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, inherited.run.backend_bin.?);
    for ([_][]const u8{ "worker-name", "./worker with spaces" }) |binary| {
        var cli = try resolve(
            a,
            std.testing.io,
            .{ .backend = .codex, .backend_bin = binary, .prompt = "x" },
            user,
            project,
            &diag.writer,
        );
        defer cli.deinit();
        const resolved = try resolveExecutablePath(a, std.testing.io, ".", binary);
        defer a.free(resolved);
        try std.testing.expectEqualStrings(resolved, cli.run.backend_bin.?);
        if (std.mem.startsWith(u8, binary, "./")) try std.testing.expect(
            std.fs.path.isAbsolute(cli.run.backend_bin.?),
        ) else try std.testing.expectEqualStrings(binary, cli.run.backend_bin.?);
    }
    try tmp.dir.writeFile(
        std.testing.io,
        .{
            .sub_path = "project.json",
            .data = "{\"schema_version\":1,\"loop\":{\"backend_bin\":null}}",
        },
    );
    var cleared = try resolve(
        a,
        std.testing.io,
        .{ .backend = .codex, .prompt = "x" },
        user,
        project,
        &diag.writer,
    );
    defer cleared.deinit();
    try std.testing.expect(cleared.run.backend_bin == null);
    try std.testing.expectError(
        error.InvalidExecutable,
        resolveExecutablePath(a, std.testing.io, ".", ""),
    );
    try std.testing.expectError(
        error.InvalidExecutable,
        resolveExecutablePath(a, std.testing.io, ".", "bad\x00name"),
    );
}

test "nested verifier patches retain presence source paths and replacement args" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const user = try std.fs.path.join(a, &.{ root, "user.json" });
    defer a.free(user);
    const project = try std.fs.path.join(a, &.{ root, "project.json" });
    defer a.free(project);
    try tmp.dir.writeFile(
        std.testing.io,
        .{
            .sub_path = "user.json",
            .data = "{\"model\":\"worker\",\"verifier\":{\"backend\":\"agy\",\"model\":\"user-ve" ++
                "rifier\",\"backend_bin\":\"./tools/verifier with spaces\",\"args\":[\"--user\"]}}",
        },
    );
    try tmp.dir.writeFile(
        std.testing.io,
        .{
            .sub_path = "project.json",
            .data = "{\"schema_version\":1,\"loop\":{\"verifier\":{\"model\":null,\"args\":[]}}}",
        },
    );
    var diagnostic: std.Io.Writer.Allocating = .init(a);
    defer diagnostic.deinit();
    var resolved = try resolve(
        a,
        std.testing.io,
        .{ .backend = .codex, .prompt = "task" },
        user,
        project,
        &diagnostic.writer,
    );
    defer resolved.deinit();
    try std.testing.expectEqual(options.BackendKind.agy, resolved.run.verifier.?);
    try std.testing.expect(resolved.run.verifier_options.model_explicit);
    try std.testing.expect(resolved.run.verifier_options.model == null);
    try std.testing.expectEqual(@as(usize, 0), resolved.run.verifier_options.args.len);
    try std.testing.expect(resolved.run.verifier_options.args_explicit);
    const expected = try resolveExecutablePath(
        a,
        std.testing.io,
        root,
        "./tools/verifier with spaces",
    );
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, resolved.run.verifier_options.backend_bin.?);
    const parsed = options.parseLoopCommand(
        a,
        &.{
            "task",
            "--verifier-model=cli",
            "--verifier-bin=",
            "--verifier-arg=--cli",
            "--verifier-arg",
            "value",
            "--",
            "--worker",
        },
        true,
        "",
    );
    defer options.deinitParsedRun(a, parsed.ok.run);
    var overridden = try resolve(
        a,
        std.testing.io,
        parsed.ok.run,
        user,
        project,
        &diagnostic.writer,
    );
    defer overridden.deinit();
    try std.testing.expectEqualStrings("cli", overridden.run.verifier_options.model.?);
    try std.testing.expect(overridden.run.verifier_options.backend_bin_explicit);
    try std.testing.expect(overridden.run.verifier_options.backend_bin == null);
    try std.testing.expectEqual(@as(usize, 2), overridden.run.verifier_options.args.len);
    try std.testing.expectEqualStrings("--cli", overridden.run.verifier_options.args[0]);
    try std.testing.expectEqualStrings("--worker", overridden.run.extra_backend_args[0]);
    try tmp.dir.writeFile(
        std.testing.io,
        .{
            .sub_path = "project.json",
            .data = "{\"schema_version\":1,\"loop\":{\"verifier\":null}}",
        },
    );
    var cleared = try resolve(
        a,
        std.testing.io,
        .{ .backend = .codex, .prompt = "task" },
        user,
        project,
        &diagnostic.writer,
    );
    defer cleared.deinit();
    try std.testing.expect(cleared.run.verifier == null);
    try std.testing.expect(!cleared.run.verifier_options.model_explicit);
    try std.testing.expect(!cleared.run.verifier_options.backend_bin_explicit);
}

test "nested verifier validation is strict and interactive edits preserve raw paths" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/loop.json", .{tmp.sub_path});
    defer a.free(source);
    try tmp.dir.writeFile(
        std.testing.io,
        .{
            .sub_path = "loop.json",
            .data = "{\"verifier\":{\"backend\":\"droid\",\"model\":null,\"backend_bin\":\"." ++
                "/relative tool\",\"args\":[\"--literal\"]}}",
        },
    );
    var loaded = try loadAtPath(a, std.testing.io, source);
    defer loaded.deinit();
    try std.testing.expectEqualStrings(
        "./relative tool",
        loaded.value.verifier_options.backend_bin.?,
    );
    var edited = loaded.value;
    edited.model = "worker-edit";
    const saved = try saveAtPath(a, std.testing.io, try a.dupe(u8, source), edited);
    defer a.free(saved);
    var after = try loadAtPath(a, std.testing.io, source);
    defer after.deinit();
    try std.testing.expect(after.value.verifier_options.model_explicit);
    try std.testing.expect(after.value.verifier_options.model == null);
    try std.testing.expectEqualStrings(
        "./relative tool",
        after.value.verifier_options.backend_bin.?,
    );
    try std.testing.expectEqualStrings("--literal", after.value.verifier_options.args[0]);
    const cases = [_]struct { json: []const u8, err: anyerror }{
        .{ .json = "{\"verifier\":{\"bogus\":true}}", .err = error.UnknownField },
        .{ .json = "{\"verifier\":{\"model\":[65]}}", .err = error.InvalidFieldType },
        .{ .json = "{\"verifier\":{\"backend\":\"1\"}}", .err = error.InvalidEnumTag },
        .{ .json = "{\"verifier\":{\"args\":[12]}}", .err = error.InvalidFieldType },
        .{ .json = "{\"verifier\":{\"reasoning_effort\":12}}", .err = error.InvalidFieldType },
    };
    for (cases) |case| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "loop.json", .data = case.json });
        try std.testing.expectError(case.err, loadAtPath(a, std.testing.io, source));
    }
}

test "user etiquette interval defaults validates and survives save" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/loop.json", .{tmp.sub_path});
    defer a.free(source);
    var diagnostic = std.Io.Writer.Allocating.init(a);
    defer diagnostic.deinit();

    try std.testing.expectEqual(
        etiquette.default_reminder_every,
        try loadEtiquetteReminderEveryAtPath(a, std.testing.io, source, &diagnostic.writer),
    );
    try tmp.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "loop.json", .data = "{\"prompt_file\":\"task.md\",\"token_budget\":500}" },
    );
    try std.testing.expectEqual(
        etiquette.default_reminder_every,
        try loadEtiquetteReminderEveryAtPath(a, std.testing.io, source, &diagnostic.writer),
    );

    try tmp.dir.writeFile(
        std.testing.io,
        .{
            .sub_path = "loop.json",
            .data = "{\"prompt_file\":\"task." ++
                "md\",\"token_budget\":500,\"etiquette\":{\"reminder_every\":5}}",
        },
    );
    var loaded = try loadAtPath(a, std.testing.io, source);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(u32, 5), loaded.value.etiquette_reminder_every);
    try std.testing.expectEqualStrings("task.md", loaded.value.prompt_file.?);
    var edited = loaded.value;
    edited.etiquette_reminder_every = 2;
    const saved = try saveAtPath(a, std.testing.io, try a.dupe(u8, source), edited);
    defer a.free(saved);
    var reread = try loadAtPath(a, std.testing.io, source);
    defer reread.deinit();
    try std.testing.expectEqual(@as(u32, 2), reread.value.etiquette_reminder_every);
    try std.testing.expectEqualStrings("task.md", reread.value.prompt_file.?);
    try std.testing.expectEqual(@as(u64, 500), reread.value.token_budget.?);

    const invalid = [_]struct { json: []const u8, err: anyerror, field: []const u8 }{
        .{
            .json = "{\"etiquette\":{\"reminder_every\":0}}",
            .err = error.InvalidFieldType,
            .field = "etiquette.reminder_every",
        },
        .{
            .json = "{\"etiquette\":{\"reminder_every\":-1}}",
            .err = error.InvalidFieldType,
            .field = "etiquette.reminder_every",
        },
        .{
            .json = "{\"etiquette\":{\"reminder_every\":1.5}}",
            .err = error.InvalidFieldType,
            .field = "etiquette.reminder_every",
        },
        .{
            .json = "{\"etiquette\":{\"reminder_every\":\"2\"}}",
            .err = error.InvalidFieldType,
            .field = "etiquette.reminder_every",
        },
        .{
            .json = "{\"etiquette\":{\"bogus\":2}}",
            .err = error.UnknownField,
            .field = "etiquette.bogus",
        },
        .{ .json = "{\"etiquette\":2}", .err = error.InvalidFieldType, .field = "etiquette" },
    };
    for (invalid) |case| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "loop.json", .data = case.json });
        var case_diagnostic = std.Io.Writer.Allocating.init(a);
        defer case_diagnostic.deinit();
        try std.testing.expectError(
            case.err,
            loadAtPathWithDiagnostic(a, std.testing.io, source, &case_diagnostic.writer),
        );
        try std.testing.expect(std.mem.indexOf(u8, case_diagnostic.written(), case.field) != null);
    }

    try tmp.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "loop.json", .data = "{\"etiquette\":{\"reminder_every\":2}}" },
    );
    const project = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/project.json", .{tmp.sub_path});
    defer a.free(project);
    try tmp.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "project.json", .data = "{\"schema_version\":1,\"loop\":{}}" },
    );
    var resolved = try resolve(
        a,
        std.testing.io,
        .{ .backend = .codex, .prompt = "x" },
        source,
        project,
        &diagnostic.writer,
    );
    defer resolved.deinit();
    try std.testing.expectEqual(@as(u32, 2), resolved.run.etiquette_reminder_every);
}

test "nested verifier resolved allocations clean partial failures" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/loop.json", .{tmp.sub_path});
    defer a.free(source);
    try tmp.dir.writeFile(
        std.testing.io,
        .{
            .sub_path = "loop.json",
            .data = "{\"schema_version\":1,\"loop\":{\"verifier\":{\"model\":\"verifier\",\"back" ++
                "end_bin\":\"./tool\",\"args\":[\"--one\",\"two\"]}}}",
        },
    );
    var diagnostic: std.Io.Writer.Allocating = .init(a);
    defer diagnostic.deinit();
    var succeeded = false;
    for (0..128) |fail_index| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        if (resolve(
            failing.allocator(),
            std.testing.io,
            .{ .backend = .codex, .prompt = "task" },
            null,
            source,
            &diagnostic.writer,
        )) |result| {
            var owned = result;
            owned.deinit();
            succeeded = true;
        } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (succeeded and !failing.has_induced_failure) break;
    }
    try std.testing.expect(succeeded);
}

test "policy layers replace inherited sandbox or yolo as one choice" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const user = try std.fs.path.join(a, &.{ root, "user.json" });
    defer a.free(user);
    const project = try std.fs.path.join(a, &.{ root, "project.json" });
    defer a.free(project);
    var diagnostic: std.Io.Writer.Allocating = .init(a);
    defer diagnostic.deinit();
    const cases = [_]struct {
        user: []const u8,
        project: []const u8,
        sandbox: ?options.SandboxPolicy,
        yolo: bool,
    }{
        .{
            .user = "{\"yolo\":true}",
            .project = "{\"sandbox\":\"workspace-write\"}",
            .sandbox = .@"workspace-write",
            .yolo = false,
        },
        .{
            .user = "{\"sandbox\":\"workspace-write\"}",
            .project = "{\"yolo\":true}",
            .sandbox = null,
            .yolo = true,
        },
        .{
            .user = "{\"yolo\":true}",
            .project = "{\"sandbox\":null}",
            .sandbox = .@"backend-default",
            .yolo = false,
        },
        .{
            .user = "{\"sandbox\":\"danger-full-access\"}",
            .project = "{\"yolo\":false}",
            .sandbox = .@"danger-full-access",
            .yolo = false,
        },
        .{
            .user = "{\"yolo\":true}",
            .project = "{\"yolo\":false}",
            .sandbox = null,
            .yolo = false,
        },
        .{ .user = "{}", .project = "{}", .sandbox = null, .yolo = false },
    };
    for (cases) |case| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "user.json", .data = case.user });
        const encoded = try std.fmt.allocPrint(
            a,
            "{{\"schema_version\":1,\"loop\":{s}}}",
            .{case.project},
        );
        defer a.free(encoded);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project.json", .data = encoded });
        var resolved = try resolve(
            a,
            std.testing.io,
            .{ .backend = .codex, .prompt = "task" },
            user,
            project,
            &diagnostic.writer,
        );
        defer resolved.deinit();
        try std.testing.expectEqual(case.sandbox, resolved.run.sandbox);
        try std.testing.expectEqual(case.yolo, resolved.run.yolo);
        var cli_sandbox = try resolve(
            a,
            std.testing.io,
            .{ .backend = .codex, .prompt = "task", .sandbox = .@"read-only" },
            user,
            project,
            &diagnostic.writer,
        );
        defer cli_sandbox.deinit();
        try std.testing.expectEqual(options.SandboxPolicy.@"read-only", cli_sandbox.run.sandbox.?);
        try std.testing.expect(!cli_sandbox.run.yolo);
        var cli_yolo = try resolve(
            a,
            std.testing.io,
            .{ .backend = .codex, .prompt = "task", .yolo = true },
            user,
            project,
            &diagnostic.writer,
        );
        defer cli_yolo.deinit();
        try std.testing.expect(cli_yolo.run.sandbox == null);
        try std.testing.expect(cli_yolo.run.yolo);
    }
    const invalid = [_]struct { json: []const u8, err: anyerror }{
        .{
            .json = "{\"sandbox\":\"workspace-write\",\"yolo\":true}",
            .err = error.ConflictingPolicy,
        },
        .{ .json = "{\"yolo\":false,\"sandbox\":null}", .err = error.ConflictingPolicy },
        .{ .json = "{\"sandbox\":1}", .err = error.InvalidFieldType },
        .{ .json = "{\"sandbox\":\"1\"}", .err = error.InvalidEnumTag },
        .{ .json = "{\"sandbox\":\"full\"}", .err = error.InvalidEnumTag },
    };
    for (invalid) |case| {
        const encoded = try std.fmt.allocPrint(
            a,
            "{{\"schema_version\":1,\"loop\":{s}}}",
            .{case.json},
        );
        defer a.free(encoded);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project.json", .data = encoded });
        try std.testing.expectError(
            case.err,
            resolve(
                a,
                std.testing.io,
                .{ .backend = .codex, .prompt = "task" },
                null,
                project,
                &diagnostic.writer,
            ),
        );
    }
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.written(), project) != null);
}

test "config round-trips context mode compaction window and turn timeout" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/loop.json", .{tmp.sub_path});
    defer a.free(source);

    const configured: Config = .{
        .context_mode = .fresh,
        .compact_threshold_pct = 80,
        .context_window = 200_000,
        .turn_timeout_seconds = 600,
    };
    const saved = try saveAtPath(a, std.testing.io, try a.dupe(u8, source), configured);
    defer a.free(saved);
    try std.testing.expectEqualStrings(source, saved);
    var reread = try loadAtPath(a, std.testing.io, source);
    defer reread.deinit();
    try std.testing.expectEqual(options.ContextMode.fresh, reread.value.context_mode);
    try std.testing.expectEqual(@as(?u8, 80), reread.value.compact_threshold_pct);
    try std.testing.expectEqual(@as(?u64, 200_000), reread.value.context_window);
    try std.testing.expectEqual(@as(?u64, 600), reread.value.turn_timeout_seconds);

    const cleared = try saveAtPath(a, std.testing.io, try a.dupe(u8, source), .{});
    defer a.free(cleared);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, source, a, .limited(4096));
    defer a.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "compact_threshold_pct") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "context_window") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "turn_timeout_seconds") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "context_mode") != null);
    var cleared_read = try loadAtPath(a, std.testing.io, source);
    defer cleared_read.deinit();
    try std.testing.expectEqual(options.ContextMode.@"continue", cleared_read.value.context_mode);
    try std.testing.expect(cleared_read.value.compact_threshold_pct == null);
    try std.testing.expect(cleared_read.value.context_window == null);
    try std.testing.expect(cleared_read.value.turn_timeout_seconds == null);

    const huge: Config = .{ .context_window = std.math.maxInt(u64) };
    const huge_saved = try saveAtPath(a, std.testing.io, try a.dupe(u8, source), huge);
    defer a.free(huge_saved);
    var huge_read = try loadAtPath(a, std.testing.io, source);
    defer huge_read.deinit();
    try std.testing.expectEqual(
        @as(?u64, std.math.maxInt(u64)),
        huge_read.value.context_window,
    );
}

test "config rejects out-of-range context settings" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const project = try std.fmt.allocPrint(
        a,
        ".zig-cache/tmp/{s}/project.json",
        .{tmp.sub_path},
    );
    defer a.free(project);
    const cases = [_]struct {
        json: []const u8,
        err: anyerror,
        field: []const u8,
        message: ?[]const u8 = null,
    }{
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"compact_threshold_pct\":0}}",
            .err = error.InvalidLimit,
            .field = "compact_threshold_pct",
        },
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"compact_threshold_pct\":101}}",
            .err = error.InvalidLimit,
            .field = "compact_threshold_pct",
        },
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"compact_threshold_pct\":-1}}",
            .err = error.InvalidLimit,
            .field = "compact_threshold_pct",
            .message = "expected positive integer or null",
        },
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"compact_threshold_pct\":\"80%\"}}",
            .err = error.InvalidFieldType,
            .field = "compact_threshold_pct",
        },
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"context_window\":0}}",
            .err = error.InvalidLimit,
            .field = "context_window",
        },
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"context_window\":-5}}",
            .err = error.InvalidLimit,
            .field = "context_window",
            .message = "expected positive integer or null",
        },
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"context_window\":1.5}}",
            .err = error.InvalidFieldType,
            .field = "context_window",
        },
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"turn_timeout_seconds\":0}}",
            .err = error.InvalidLimit,
            .field = "turn_timeout_seconds",
        },
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"turn_timeout_seconds\":-1}}",
            .err = error.InvalidLimit,
            .field = "turn_timeout_seconds",
            .message = "expected positive integer or null",
        },
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"turn_timeout_seconds\":[1]}}",
            .err = error.InvalidFieldType,
            .field = "turn_timeout_seconds",
        },
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"context_mode\":\"bogus\"}}",
            .err = error.InvalidEnumTag,
            .field = "context_mode",
        },
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"context_mode\":7}}",
            .err = error.InvalidEnumTag,
            .field = "context_mode",
            .message = "expected continue or fresh",
        },
        .{
            .json = "{\"schema_version\":1,\"loop\":{\"context_mode\":null}}",
            .err = error.InvalidEnumTag,
            .field = "context_mode",
            .message = "expected continue or fresh",
        },
    };
    for (cases) |case| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project.json", .data = case.json });
        var diagnostic: std.Io.Writer.Allocating = .init(a);
        defer diagnostic.deinit();
        try std.testing.expectError(
            case.err,
            resolve(
                a,
                std.testing.io,
                .{ .backend = .codex, .prompt = "task" },
                null,
                project,
                &diagnostic.writer,
            ),
        );
        try std.testing.expect(std.mem.indexOf(u8, diagnostic.written(), case.field) != null);
        if (case.message) |message| {
            try std.testing.expect(std.mem.indexOf(u8, diagnostic.written(), message) != null);
        }
    }
}

test "resolution layers context settings and honors explicit clearing" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const user = try std.fs.path.join(a, &.{ root, "user.json" });
    defer a.free(user);
    const project = try std.fs.path.join(a, &.{ root, "project.json" });
    defer a.free(project);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "user.json",
        .data = "{\"context_mode\":\"fresh\",\"compact_threshold_pct\":90," ++
            "\"context_window\":100000,\"turn_timeout_seconds\":500}",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "project.json",
        .data = "{\"schema_version\":1,\"loop\":{\"context_mode\":\"continue\"," ++
            "\"compact_threshold_pct\":50}}",
    });
    var diagnostic: std.Io.Writer.Allocating = .init(a);
    defer diagnostic.deinit();
    var inherited = try resolve(
        a,
        std.testing.io,
        .{ .backend = .codex, .prompt = "task" },
        user,
        project,
        &diagnostic.writer,
    );
    defer inherited.deinit();
    try std.testing.expectEqual(options.ContextMode.@"continue", inherited.run.context_mode);
    try std.testing.expectEqual(@as(?u8, 50), inherited.run.compact_threshold_pct);
    try std.testing.expectEqual(@as(?u64, 100_000), inherited.run.context_window);
    try std.testing.expectEqual(@as(?u64, 500), inherited.run.turn_timeout_seconds);

    var cleared = try resolve(
        a,
        std.testing.io,
        .{
            .backend = .codex,
            .prompt = "task",
            .context_mode = .fresh,
            .context_mode_explicit = true,
            .compact_threshold_pct = null,
            .compact_threshold_explicit = true,
            .context_window = 320_000,
            .context_window_explicit = true,
            .turn_timeout_seconds = null,
            .turn_timeout_explicit = true,
        },
        user,
        project,
        &diagnostic.writer,
    );
    defer cleared.deinit();
    try std.testing.expectEqual(options.ContextMode.fresh, cleared.run.context_mode);
    try std.testing.expect(cleared.run.compact_threshold_pct == null);
    try std.testing.expectEqual(@as(?u64, 320_000), cleared.run.context_window);
    try std.testing.expect(cleared.run.turn_timeout_seconds == null);
    try std.testing.expect(cleared.run.context_mode_explicit);
    try std.testing.expect(cleared.run.compact_threshold_explicit);
    try std.testing.expect(cleared.run.context_window_explicit);
    try std.testing.expect(cleared.run.turn_timeout_explicit);
}

test "project overrides flag every project layer key and nothing else" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const user = try std.fs.path.join(a, &.{ root, "user.json" });
    defer a.free(user);
    const project = try std.fs.path.join(a, &.{ root, "project.json" });
    defer a.free(project);
    const missing_project = try std.fs.path.join(a, &.{ root, "absent.json" });
    defer a.free(missing_project);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "user.json",
        .data = "{\"backend\":\"droid\",\"model\":\"user-model\",\"context_mode\":\"fresh\"," ++
            "\"compact_threshold_pct\":90,\"context_window\":100000," ++
            "\"turn_timeout_seconds\":500,\"yolo\":true," ++
            "\"etiquette\":{\"reminder_every\":2}}",
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project.env", .data = "P=one\n" });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "project.json",
        .data = "{\"schema_version\":1,\"loop\":{" ++
            "\"backend\":\"agy\",\"backend_bin\":\"tool\",\"model\":\"project-model\"," ++
            "\"reasoning_effort\":\"high\",\"max_turns\":20,\"prompt_file\":\"task.md\"," ++
            "\"verify_enabled\":false,\"sandbox\":\"workspace-write\",\"token_budget\":1000," ++
            "\"timeout_seconds\":60,\"output_mode\":\"json\",\"log_dir\":\"logs\"," ++
            "\"extra_backend_args\":[\"--project\"],\"env\":{\"K\":\"V\"}," ++
            "\"env_files\":[\"project.env\"],\"path_prepend\":[\"bin\"]," ++
            "\"context_mode\":\"fresh\",\"compact_threshold_pct\":75," ++
            "\"context_window\":200000,\"turn_timeout_seconds\":900," ++
            "\"verifier\":{\"model\":\"verifier-model\",\"backend_bin\":\"verify-tool\"," ++
            "\"reasoning_effort\":\"low\",\"args\":[\"--verify\"]}}}",
    });
    var diagnostic: std.Io.Writer.Allocating = .init(a);
    defer diagnostic.deinit();
    var resolved = try resolve(
        a,
        std.testing.io,
        .{ .backend = .codex, .prompt = "task" },
        user,
        project,
        &diagnostic.writer,
    );
    defer resolved.deinit();
    const expected: ProjectOverrides = .{
        .backend = true,
        .backend_bin = true,
        .model = true,
        .reasoning_effort = true,
        .max_turns = true,
        .prompt_file = true,
        .verify_enabled = true,
        .sandbox = true,
        .token_budget = true,
        .timeout_seconds = true,
        .output_mode = true,
        .log_dir = true,
        .extra_backend_args = true,
        .env = true,
        .env_files = true,
        .path_prepend = true,
        .verifier = true,
        .verifier_model = true,
        .verifier_backend_bin = true,
        .verifier_reasoning_effort = true,
        .verifier_args = true,
        .context_mode = true,
        .compact_threshold_pct = true,
        .context_window = true,
        .turn_timeout_seconds = true,
    };
    try std.testing.expectEqualDeep(expected, resolved.project_overrides);
    try std.testing.expect(!resolved.project_overrides.yolo);
    try std.testing.expect(!resolved.project_overrides.etiquette_reminder_every);
    try std.testing.expectEqual(options.ContextMode.fresh, resolved.run.context_mode);
    try std.testing.expectEqual(@as(?u8, 75), resolved.run.compact_threshold_pct);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "project.json",
        .data = "{\"schema_version\":1,\"loop\":{\"model\":null," ++
            "\"context_mode\":\"fresh\",\"compact_threshold_pct\":null}}",
    });
    var partial = try resolve(
        a,
        std.testing.io,
        .{ .backend = .codex, .prompt = "task" },
        user,
        project,
        &diagnostic.writer,
    );
    defer partial.deinit();
    try std.testing.expectEqualDeep(
        ProjectOverrides{ .model = true, .context_mode = true, .compact_threshold_pct = true },
        partial.project_overrides,
    );
    try std.testing.expect(partial.run.model == null);
    try std.testing.expect(partial.run.compact_threshold_pct == null);
    try std.testing.expect(partial.run.yolo);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "project.json",
        .data = "{\"schema_version\":1,\"loop\":{\"yolo\":true}}",
    });
    var yolo_only = try resolve(
        a,
        std.testing.io,
        .{ .backend = .codex, .prompt = "task" },
        user,
        project,
        &diagnostic.writer,
    );
    defer yolo_only.deinit();
    try std.testing.expectEqualDeep(ProjectOverrides{ .yolo = true }, yolo_only.project_overrides);

    var absent = try resolve(
        a,
        std.testing.io,
        .{ .backend = .codex, .prompt = "task" },
        user,
        missing_project,
        &diagnostic.writer,
    );
    defer absent.deinit();
    try std.testing.expectEqualDeep(ProjectOverrides{}, absent.project_overrides);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "project.json",
        .data = "{\"schema_version\":1,\"loop\":{}}",
    });
    var empty_project = try resolve(
        a,
        std.testing.io,
        .{ .backend = .codex, .prompt = "task" },
        user,
        project,
        &diagnostic.writer,
    );
    defer empty_project.deinit();
    try std.testing.expectEqualDeep(ProjectOverrides{}, empty_project.project_overrides);
    try std.testing.expectEqual(options.ContextMode.fresh, empty_project.run.context_mode);
    try std.testing.expectEqual(@as(?u64, 100_000), empty_project.run.context_window);
}
