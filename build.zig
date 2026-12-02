const std = @import("std");

const tree_sitter_include_dirs = [_][]const u8{
    "vendor/tree-sitter/grammars/typescript/src",
    "vendor/tree-sitter/grammars/tsx/src",
    "vendor/tree-sitter/grammars/javascript/src",
    "vendor/tree-sitter/grammars/java/src",
    "vendor/tree-sitter/grammars/ruby/src",
    "vendor/tree-sitter/grammars/zig/src",
    "vendor/tree-sitter/grammars/goose/src",
    "vendor/tree-sitter/runtime/lib/src",
    "vendor/tree-sitter/runtime/lib/include",
};

const tree_sitter_source_files = [_][]const u8{
    "vendor/tree-sitter/runtime/lib/src/lib.c",
    "vendor/tree-sitter/grammars/typescript/src/parser.c",
    "vendor/tree-sitter/grammars/typescript/src/scanner.c",
    "vendor/tree-sitter/grammars/tsx/src/parser.c",
    "vendor/tree-sitter/grammars/tsx/src/scanner.c",
    "vendor/tree-sitter/grammars/javascript/src/parser.c",
    "vendor/tree-sitter/grammars/javascript/src/scanner.c",
    "vendor/tree-sitter/grammars/java/src/parser.c",
    "vendor/tree-sitter/grammars/ruby/src/parser.c",
    "vendor/tree-sitter/grammars/ruby/src/scanner.c",
    "vendor/tree-sitter/grammars/zig/src/parser.c",
    "vendor/tree-sitter/grammars/goose/src/parser.c",
    "vendor/tree-sitter/grammars/goose/src/scanner.c",
};

const tree_sitter_c_flags = [_][]const u8{
    "-std=c11",
    "-D_POSIX_C_SOURCE=200112L",
    "-D_DEFAULT_SOURCE",
};

fn attachTreeSitter(b: *std.Build, mod: *std.Build.Module) void {
    for (tree_sitter_include_dirs) |dir| {
        mod.addIncludePath(b.path(dir));
    }
    mod.addCSourceFiles(.{
        .files = &tree_sitter_source_files,
        .flags = &tree_sitter_c_flags,
    });
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const matcha_module = b.addModule("matcha", .{
        .root_source_file = b.path("root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    attachTreeSitter(b, matcha_module);
    const exe = b.addExecutable(.{
        .name = "matcha",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "matcha", .module = matcha_module },
            },
        }),
    });
    b.installArtifact(exe);

    const release_module = b.addModule("matcha-release", .{
        .root_source_file = b.path("root.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    attachTreeSitter(b, release_module);

    const release_exe = b.addExecutable(.{
        .name = "matcha",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .imports = &.{
                .{ .name = "matcha", .module = release_module },
            },
        }),
    });

    const release_install = b.addInstallArtifact(release_exe, .{
        .dest_sub_path = "matcha-release",
    });
    const release_step = b.step("release", "Build the release executable");
    release_step.dependOn(&release_install.step);

    const run_step = b.step("run", "Run the app");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    run_step.dependOn(&run_cmd.step);

    const cli_loop_test_module = b.createModule(.{
        .root_source_file = b.path("test_cli_root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    attachTreeSitter(b, cli_loop_test_module);
    const cli_loop_tests = b.addTest(.{
        .root_module = cli_loop_test_module,
        .filters = &.{
            "usage includes embedded plan and map format instructions",
            "plan read fixture output is stable and stdout-only",
            "loop CLI",
            "loop resume CLI",
            "configured CLI captures winning prompt",
            "CLI verifier overrides",
            "unavailable verifier",
            "CLI resume sandbox",
            "CLI rejects unsupported enabled verifier policy",
            "etiquette codex hook delivers startup once per direct session",
            "etiquette codex hook reminds on sixth prompt and dedupes turn IDs",
            "etiquette droid hook preserves lifecycle identity",
            "etiquette droid hook reminds on direct submits and preserves resume",
            "etiquette agy hook delivers startup and user-turn reminders",
            "etiquette agy CLI replays the 1.5.17 observation fixture",
            "etiquette agy hook stays neutral for a managed child",
            "interactive line reads consume the delimiter between prompts",
            "interactive loop config saves backend model turns and interval",
            "etiquette enable writes codex hooks and git exclusion once",
            "etiquette enable writes droid hooks and preserves effective handlers",
            "etiquette enable writes codex droid and agy hooks once",
            "etiquette enable rejects malformed hooks and unknown harness before writes",
            "etiquette enable rejects malformed droid hooks before writes",
            "etiquette disable removes hooks and git exclusion",
        },
    });
    const run_cli_loop_tests = b.addRunArtifact(cli_loop_tests);

    const serve_http_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/serve/serve_http_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "matcha", .module = matcha_module }},
        }),
        .filters = &.{
            "handleConnection answers a normal request with headers",
            "handleConnection drains request headers",
            "handleConnection bounds and validates review POST framing",
        },
    });
    const run_serve_http_tests = b.addRunArtifact(serve_http_tests);

    const workflow_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/cli_workflow_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "matcha", .module = matcha_module }},
        }),
        .filters = &.{
            "offline project config drives real worker verifier logs and durable resume repairs",
            "loop help documents project configuration and resume controls",
        },
    });
    const run_workflow_tests = b.addRunArtifact(workflow_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_cli_loop_tests.step);
    test_step.dependOn(&run_serve_http_tests.step);
    test_step.dependOn(&run_workflow_tests.step);

    const grouped_test_module = b.createModule(.{
        .root_source_file = b.path("test_root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    attachTreeSitter(b, grouped_test_module);
    const grouped_module_tests = b.addTest(.{
        .root_module = grouped_test_module,
    });
    const run_grouped_module_tests = b.addRunArtifact(grouped_module_tests);
    test_step.dependOn(&run_grouped_module_tests.step);

    const leak_audit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/leak_audit_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "matcha", .module = matcha_module }},
        }),
        .filters = &.{
            "toon rendering releases partial allocations",
            "prompt rendering releases allocations",
            "route encoding and parsing release allocations",
            "home path expansion releases allocations",
            "backend argument construction releases partial allocations",
            "loop option parsing releases partial prompt allocations",
            "JSON document reading releases allocations",
            "plan read parsing releases allocations",
            "catalog scanning releases partial allocations",
            "catalog JSON rendering releases the transferred buffer on OOM",
            "JSONL stream processing releases partial allocations",
            "loop config path allocation releases partial allocations",
            "loop summary rendering releases partial allocations",
        },
    });
    const run_leak_audit_tests = b.addRunArtifact(leak_audit_tests);
    test_step.dependOn(&run_leak_audit_tests.step);
}
