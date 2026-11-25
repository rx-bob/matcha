const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const matcha_module = b.addModule("matcha", .{
        .root_source_file = b.path("root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const regular_test_gate = b.addOptions();
    regular_test_gate.addOption(bool, "enabled", false);
    matcha_module.addOptions("cli_test_gate", regular_test_gate);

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

    const module_tests = b.addTest(.{
        .root_module = matcha_module,
    });
    const run_module_tests = b.addRunArtifact(module_tests);

    const cli_loop_gate = b.addOptions();
    cli_loop_gate.addOption(bool, "enabled", true);
    const cli_loop_module = b.createModule(.{
        .root_source_file = b.path("root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    cli_loop_module.addOptions("cli_test_gate", cli_loop_gate);
    const cli_loop_tests = b.addTest(.{
        .root_module = cli_loop_module,
        .filters = &.{
            "CLI loop declarations are included when enabled",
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
            "etiquette install writes codex hooks and git exclusion once",
            "etiquette install writes droid hooks and preserves effective handlers",
            "etiquette install writes codex droid and agy hooks once",
            "etiquette install rejects malformed hooks and unknown harness before writes",
            "etiquette install rejects malformed droid hooks before writes",
        },
    });
    const run_cli_loop_tests = b.addRunArtifact(cli_loop_tests);

    const serve_http_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/serve_http_test.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "matcha", .module = matcha_module }},
        }),
        .filters = &.{
            "handleConnection answers a normal request with headers",
            "handleConnection drains request headers",
        },
    });
    const run_serve_http_tests = b.addRunArtifact(serve_http_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const ownership_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/scan_ownership.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const run_ownership_tests = b.addRunArtifact(ownership_tests);

    const toon_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/render_toon.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const run_toon_tests = b.addRunArtifact(toon_tests);

    const workflow_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/cli_workflow_test.zig"),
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
    test_step.dependOn(&run_module_tests.step);
    test_step.dependOn(&run_cli_loop_tests.step);
    test_step.dependOn(&run_serve_http_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_ownership_tests.step);
    test_step.dependOn(&run_toon_tests.step);
    test_step.dependOn(&run_workflow_tests.step);

    const leak_sensitive_test_roots = .{
        "src/loop_backend.zig",
        "src/loop_log.zig",
        "src/loop_stream.zig",
        "src/loop_store.zig",
        "src/loop_options.zig",
        "src/loop_config.zig",
        "src/loop_models.zig",
        "src/loop_summary.zig",
        "src/path.zig",
        "src/serve_routes.zig",
    };
    inline for (leak_sensitive_test_roots) |source| {
        const module_tests_for_source = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(source),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        const run_module_tests_for_source = b.addRunArtifact(module_tests_for_source);
        test_step.dependOn(&run_module_tests_for_source.step);
    }

    // The agy adapter and the installer carry their own fixture, handler and
    // merge tests. Compile each root directly so `zig build test` runs them.
    const etiquette_test_roots = .{
        "src/etiquette_agy.zig",
        "src/etiquette_install.zig",
    };
    inline for (etiquette_test_roots) |source| {
        const etiquette_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(source),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        const run_etiquette_tests = b.addRunArtifact(etiquette_tests);
        test_step.dependOn(&run_etiquette_tests.step);
    }

    const leak_audit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/leak_audit_test.zig"),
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
