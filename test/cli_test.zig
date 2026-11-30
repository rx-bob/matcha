const std = @import("std");
const subject = @import("../src/cli.zig");
const DirectoryAcquireResult = subject.DirectoryAcquireResult;
const DirectoryAcquirer = subject.DirectoryAcquirer;
const ExitCode = subject.ExitCode;
const RenderOptions = subject.RenderOptions;
const RenderOptionsResult = subject.RenderOptionsResult;
const ServerRunner = subject.ServerRunner;
const assets = subject.assets;
const c = subject.c;
const errors = subject.errors;
const etiquette = subject.etiquette;
const etiquette_hooks = subject.etiquette_hooks;
const etiquette_install = subject.etiquette_install;
const loop_backend = subject.loop_backend;
const loop_config = subject.loop_config;
const loop_options = subject.loop_options;
const loop_store = subject.loop_store;
const normalizeRenderPaths = subject.normalizeRenderPaths;
const parseRenderOptions = subject.parseRenderOptions;
const path = subject.path;
const render_html = subject.render_html;
const render_toon = subject.render_toon;
const run = subject.run;
const runArgs = subject.runArgs;
const runArgsRuntime = subject.runArgsRuntime;
const runArgsRuntimeWithInputs = subject.runArgsRuntimeWithInputs;
const runLoopCommandWithInputs = subject.runLoopCommandWithInputs;
const runLoopConfigWith = subject.runLoopConfigWith;
const runServeCommandAcquired = subject.runServeCommandAcquired;
const serve = subject.serve;
const serve_options = subject.serve_options;
const takeInputLine = subject.takeInputLine;
const updateLoop = subject.updateLoop;
const verifyLoop = subject.verifyLoop;
const version = subject.version;

pub fn runArgsWithLoopStoreRoot(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    io: std.Io,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    store_root: ?[]const u8,
) !ExitCode {
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    if (std.c.getenv("PATH")) |path_value| try environment.put("PATH", std.mem.span(path_value));
    return runArgsRuntime(allocator, args, io, stdout, stderr, store_root, &environment, null);
}

test "interactive line reads consume the delimiter between prompts" {
    const a = std.testing.allocator;
    var reader = std.Io.Reader.fixed("7\r\n2\n\nlast");

    const readings = [_][]const u8{ "7", "2", "", "last" };
    for (readings) |expected| {
        const result = takeInputLine(a, &reader);
        switch (result) {
            .ok => |line| {
                defer a.free(line);
                try std.testing.expectEqualStrings(expected, line);
            },
            .err => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expectEqual(
        std.meta.Tag(DirectoryAcquireResult).err,
        std.meta.activeTag(takeInputLine(a, &reader)),
    );
}

test "render path normalization returns owned copies for ordinary paths" {
    const allocator = std.testing.allocator;
    var options: RenderOptions = .{
        .target = .plan,
        .input = "relative/input.json",
        .output = "dist/output.html",
    };
    const normalized = normalizeRenderPaths(allocator, &options);
    try std.testing.expect(normalized == .ok);
    defer allocator.free(options.input);
    defer allocator.free(options.output);
    try std.testing.expectEqualStrings("relative/input.json", options.input);
    try std.testing.expectEqualStrings("dist/output.html", options.output);
}

test "command module imports all CLI responsibility modules" {
    try std.testing.expectEqualStrings("plan.js", assets.plan_js.name);
    try std.testing.expect(path.isHomeRelative("~/sample_plan.json"));
    try std.testing.expectEqualStrings("dist/plan.html", render_html.defaultOutput(.plan));
    try std.testing.expectEqual(@as(usize, 256), render_toon.MAX_DEPTH);
}

test "root help aliases print help" {
    const aliases = [_][]const u8{ "help", "--help", "-h" };

    for (aliases) |alias| {
        var stdout_buffer: [2048]u8 = undefined;
        var stderr_buffer: [128]u8 = undefined;
        var stdout: std.Io.Writer = .fixed(&stdout_buffer);
        var stderr: std.Io.Writer = .fixed(&stderr_buffer);
        const code = try runArgs(
            std.testing.allocator,
            &.{alias},
            std.testing.io,
            &stdout,
            &stderr,
        );
        const output = stdout_buffer[0..stdout.end];

        try std.testing.expectEqual(ExitCode.ok, code);
        try std.testing.expect(std.mem.indexOf(u8, output, "matcha plan --help") != null);
        try std.testing.expect(std.mem.indexOf(u8, output, "matcha map --help") != null);
        try std.testing.expect(
            std.mem.indexOf(u8, output, "Print a matcha plan as TOON to stdout") != null,
        );
        try std.testing.expect(std.mem.indexOf(u8, output, "help, --help, -h") != null);
        try std.testing.expect(std.mem.indexOf(u8, output, "matcha review --help") != null);
        try std.testing.expectEqual(@as(usize, 0), stderr.end);
    }
}

test "root version aliases print current CLI version" {
    const aliases = [_][]const u8{ "version", "--version", "-V" };

    for (aliases) |alias| {
        var stdout_buffer: [64]u8 = undefined;
        var stderr_buffer: [128]u8 = undefined;
        var stdout: std.Io.Writer = .fixed(&stdout_buffer);
        var stderr: std.Io.Writer = .fixed(&stderr_buffer);
        const code = try runArgs(
            std.testing.allocator,
            &.{alias},
            std.testing.io,
            &stdout,
            &stderr,
        );

        try std.testing.expectEqual(ExitCode.ok, code);
        try std.testing.expectEqualStrings("matcha 0.1.0\n", stdout_buffer[0..stdout.end]);
        try std.testing.expectEqual(@as(usize, 0), stderr.end);
    }
}

test "usage includes embedded plan and map format instructions" {
    var stdout_buffer: [32768]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);
    const code = try runArgs(std.testing.allocator, &.{"usage"}, std.testing.io, &stdout, &stderr);
    const output = stdout_buffer[0..stdout.end];

    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, output, "matcha usage for LLMs") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Reading plans as TOON:") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Plan input format:") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, output, "  Output exactly one JSON object and nothing else.") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, output, "\"heroTitle\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"firstStorySummary\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"shortTitle\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"workflows\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"commandsToRun\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"blockers\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Map input format:") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"diagramKind\"") != null);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);
}

test "render command defaults match current CLI" {
    const plan_options = expectRenderOptions(parseRenderOptions(.plan, &.{}));
    try std.testing.expectEqual(render_html.RenderTarget.plan, plan_options.target);
    try std.testing.expectEqualStrings("examples/sample_plan.json", plan_options.input);
    try std.testing.expectEqualStrings("dist/plan.html", plan_options.output);

    const map_options = expectRenderOptions(parseRenderOptions(.map, &.{}));
    try std.testing.expectEqual(render_html.RenderTarget.map, map_options.target);
    try std.testing.expectEqualStrings("examples/sample_map.json", map_options.input);
    try std.testing.expectEqualStrings("dist/map.html", map_options.output);
}

test "render command parses separated input and output flags" {
    const plan_options = expectRenderOptions(parseRenderOptions(.plan, &.{
        "-i",
        "plans/input.json",
        "-o",
        "dist/custom-plan.html",
    }));
    try std.testing.expectEqualStrings("plans/input.json", plan_options.input);
    try std.testing.expectEqualStrings("dist/custom-plan.html", plan_options.output);

    const map_options = expectRenderOptions(parseRenderOptions(.map, &.{
        "--input",
        "maps/input.json",
        "--output",
        "dist/custom-map.html",
    }));
    try std.testing.expectEqualStrings("maps/input.json", map_options.input);
    try std.testing.expectEqualStrings("dist/custom-map.html", map_options.output);
}

test "render command parses equals-style input and output flags" {
    const plan_options = expectRenderOptions(parseRenderOptions(.plan, &.{
        "--input=plans/input.json",
        "--output=dist/custom-plan.html",
    }));
    try std.testing.expectEqualStrings("plans/input.json", plan_options.input);
    try std.testing.expectEqualStrings("dist/custom-plan.html", plan_options.output);

    const map_options = expectRenderOptions(parseRenderOptions(.map, &.{
        "--output=dist/custom-map.html",
        "--input=maps/input.json",
    }));
    try std.testing.expectEqualStrings("maps/input.json", map_options.input);
    try std.testing.expectEqualStrings("dist/custom-map.html", map_options.output);
}

test "plan read accepts raw JSON input path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const input_path = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}/plan.json",
        .{tmp.dir.path.?},
    );
    defer std.testing.allocator.free(input_path);
    try tmp.dir.writeFile("plan.json", "{\"title\":\"Raw JSON Plan\",\"schemaVersion\":1}\n");

    var stdout_buffer: [256]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(
        std.testing.allocator,
        &.{ "plan", "read", input_path },
        std.testing.io,
        &stdout,
        &stderr,
    );
    const output = stdout_buffer[0..stdout.end];

    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, output, "title: Raw JSON Plan") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "schemaVersion: 1") != null);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);
}

test "plan read accepts generated plan HTML input path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const input_path = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}/plan.html",
        .{tmp.dir.path.?},
    );
    defer std.testing.allocator.free(input_path);
    try tmp.dir.writeFile("plan.html",
        \\<html><body>
        \\  <script type="application/json" id="plan-data">
        \\    {"title":"HTML Fixture","schemaVersion":1}
        \\  </script>
        \\</body></html>
    );

    var stdout_buffer: [256]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(
        std.testing.allocator,
        &.{ "plan", "read", input_path },
        std.testing.io,
        &stdout,
        &stderr,
    );
    const output = stdout_buffer[0..stdout.end];

    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, output, "title: HTML Fixture") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "schemaVersion: 1") != null);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);
}

test "plan read rejects missing and extra arguments with usage" {
    var stdout_buffer: [256]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const missing_arg_code = try runArgs(
        std.testing.allocator,
        &.{ "plan", "read" },
        std.testing.io,
        &stdout,
        &stderr,
    );
    try std.testing.expectEqual(ExitCode.usage, missing_arg_code);
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Usage: matcha plan read <path>") != null,
    );

    stdout.end = 0;
    stderr.end = 0;
    const extra_arg_code = try runArgs(
        &.{ "plan", "read", "one.json", "two.json" },
        std.testing.io,
        &stdout,
        &stderr,
    );
    try std.testing.expectEqual(ExitCode.usage, extra_arg_code);
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Usage: matcha plan read <path>") != null,
    );
    try std.testing.expectEqual(@as(usize, 0), stdout.end);
}

test "plan read rejects unsupported non-json non-plan-html input" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const input_path = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}/unsupported.txt",
        .{tmp.dir.path.?},
    );
    defer std.testing.allocator.free(input_path);
    try tmp.dir.writeFile("unsupported.txt", "this is not json or plan html");

    var stdout_buffer: [256]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(
        std.testing.allocator,
        &.{ "plan", "read", input_path },
        std.testing.io,
        &stdout,
        &stderr,
    );
    try std.testing.expectEqual(ExitCode.failure, code);
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Unsupported input:") != null,
    );
    try std.testing.expectEqual(@as(usize, 0), stdout.end);
}

test "plan read rejects flag-like arguments" {
    var stdout_buffer: [256]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(
        std.testing.allocator,
        &.{ "plan", "read", "--output", "ignored.md" },
        std.testing.io,
        &stdout,
        &stderr,
    );

    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Usage: matcha plan read <path>") != null,
    );
    try std.testing.expectEqual(@as(usize, 0), stdout.end);
}

test "plan read fixture output is stable and stdout-only" {
    const allocator = std.testing.allocator;

    const cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(cwd);

    const sample_plan_path = try std.fmt.allocPrint(
        allocator,
        "{s}/examples/sample_plan.json",
        .{cwd},
    );
    defer allocator.free(sample_plan_path);

    const expected_path = try std.fmt.allocPrint(
        allocator,
        "{s}/testdata/sample_plan.toon",
        .{cwd},
    );
    defer allocator.free(expected_path);

    const expected_toon = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        expected_path,
        allocator,
        .limited(1024 * 1024),
    );
    defer allocator.free(expected_toon);

    const plan_contents = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        sample_plan_path,
        allocator,
        .limited(1024 * 1024),
    );
    defer allocator.free(plan_contents);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const input_path = try std.fmt.allocPrint(
        allocator,
        ".zig-cache/tmp/{s}/sample_plan.json",
        .{tmp.sub_path},
    );
    defer allocator.free(input_path);
    try tmp.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "sample_plan.json", .data = plan_contents },
    );

    var start_count: usize = 0;
    var initial_entry_iterator = tmp.dir.iterate();
    while (try initial_entry_iterator.next(std.testing.io)) |_| {
        start_count += 1;
    }

    var stdout_buffer: [262144]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    try std.testing.expect(expected_toon.len < stdout_buffer.len);

    const first_code = try runArgs(
        std.testing.allocator,
        &.{ "plan", "read", input_path },
        std.testing.io,
        &stdout,
        &stderr,
    );
    const first_output = stdout_buffer[0..stdout.end];
    try std.testing.expectEqual(ExitCode.ok, first_code);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);
    try std.testing.expectEqualStrings(expected_toon, first_output);

    stdout.end = 0;
    stderr.end = 0;
    const second_code = try runArgs(
        std.testing.allocator,
        &.{ "plan", "read", input_path },
        std.testing.io,
        &stdout,
        &stderr,
    );
    const second_output = stdout_buffer[0..stdout.end];
    try std.testing.expectEqual(ExitCode.ok, second_code);
    try std.testing.expectEqualStrings(first_output, second_output);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);

    var final_entry_iterator = tmp.dir.iterate();
    var final_count: usize = 0;
    while (try final_entry_iterator.next(std.testing.io)) |_| {
        final_count += 1;
    }

    try std.testing.expectEqual(start_count, final_count);
}

test "render command rejects missing flag values" {
    try expectMissingValue("-i", parseRenderOptions(.plan, &.{"-i"}));
    try expectMissingValue(
        "--input",
        parseRenderOptions(.plan, &.{ "--input", "--output", "dist/plan.html" }),
    );
    try expectMissingValue("-o", parseRenderOptions(.map, &.{"-o"}));
    try expectMissingValue(
        "--output",
        parseRenderOptions(.map, &.{ "--output", "-i", "sample_map.json" }),
    );
}

test "render command rejects unknown options" {
    try expectUnknownOption("--theme", parseRenderOptions(.plan, &.{ "--theme", "dracula" }));
    try expectUnknownOption("sample_map.json", parseRenderOptions(.map, &.{"sample_map.json"}));
}

test "runArgs reports render option errors to stderr" {
    var stdout_buffer: [2048]u8 = undefined;
    var stderr_buffer: [256]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(
        std.testing.allocator,
        &.{ "plan", "--wat" },
        std.testing.io,
        &stdout,
        &stderr,
    );

    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expectEqual(@as(usize, 0), stdout.end);
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Unknown option: --wat") != null,
    );
}

test "render command help aliases print subcommand help" {
    var stdout_buffer: [32768]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const plan_code = try runArgs(
        std.testing.allocator,
        &.{ "plan", "--help" },
        std.testing.io,
        &stdout,
        &stderr,
    );
    const plan_output = stdout_buffer[0..stdout.end];
    try std.testing.expectEqual(ExitCode.ok, plan_code);
    try std.testing.expect(std.mem.indexOf(u8, plan_output, "matcha plan") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan_output, "Plan input format:") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, plan_output, "Print a matcha plan as TOON to stdout") != null,
    );

    stdout = .fixed(&stdout_buffer);
    stderr = .fixed(&stderr_buffer);
    const map_code = try runArgs(
        std.testing.allocator,
        &.{ "map", "-h" },
        std.testing.io,
        &stdout,
        &stderr,
    );
    const map_output = stdout_buffer[0..stdout.end];
    try std.testing.expectEqual(ExitCode.ok, map_code);
    try std.testing.expect(std.mem.indexOf(u8, map_output, "matcha map") != null);
    try std.testing.expect(std.mem.indexOf(u8, map_output, "Map input format:") != null);
}

test "unknown root command prints help then error and exits non-zero" {
    var stdout_buffer: [4096]u8 = undefined;
    var stderr_buffer: [256]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{"nope"}, std.testing.io, &stdout, &stderr);
    const output = stdout_buffer[0..stdout.end];
    const error_output = stderr_buffer[0..stderr.end];

    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(std.mem.indexOf(u8, output, "Commands:") != null);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            output,
            "usage            Explain CLI usage and input formats for LLMs",
        ) != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, error_output, "Unknown command: nope") != null);
}

test "runArgs validates input file JSON before writing output" {
    const work_dir = "/tmp/matcha-zig-e2s4";
    const valid_input = "/tmp/matcha-zig-e2s4/valid.json";
    const output_path = "/tmp/matcha-zig-e2s4/nested/plan.html";

    defer std.fs.cwd().deleteTree(work_dir) catch {};
    std.fs.cwd().deleteTree(work_dir) catch {};
    try std.fs.cwd().makePath(work_dir);

    var input_file = try std.fs.cwd().createFile(valid_input, .{ .truncate = true });
    defer input_file.close();
    try input_file.writeAll("{}");

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(
        std.testing.allocator,
        &.{ "plan", "--input", valid_input, "--output", output_path },
        std.testing.io,
        &stdout,
        &stderr,
    );

    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, stdout_buffer[0..stdout.end], "Wrote " ++
        output_path) != null);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);
}

test "runArgs reports missing input files as user-facing errors" {
    const missing_input = "/tmp/matcha-zig-e2s4/missing.json";
    const output_path = "/tmp/matcha-zig-e2s4/output.html";

    defer std.fs.cwd().deleteTree("/tmp/matcha-zig-e2s4") catch {};
    try std.fs.cwd().makePath("/tmp/matcha-zig-e2s4");

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [256]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(
        std.testing.allocator,
        &.{ "plan", "--input", missing_input, "--output", output_path },
        std.testing.io,
        &stdout,
        &stderr,
    );

    try std.testing.expectEqual(ExitCode.failure, code);
    try std.testing.expectEqual(@as(usize, 0), stdout.end);
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Cannot read ") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], missing_input) != null,
    );
}

test "runArgs reports invalid JSON as user-facing errors" {
    const work_dir = "/tmp/matcha-zig-e2s4";
    const invalid_input = "/tmp/matcha-zig-e2s4/invalid.json";
    const output_path = "/tmp/matcha-zig-e2s4/invalid-output.html";

    defer std.fs.cwd().deleteTree(work_dir) catch {};
    std.fs.cwd().deleteTree(work_dir) catch {};
    try std.fs.cwd().makePath(work_dir);

    var input_file = try std.fs.cwd().createFile(invalid_input, .{ .truncate = true });
    defer input_file.close();
    try input_file.writeAll("not json");

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [256]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(
        std.testing.allocator,
        &.{ "plan", "--input", invalid_input, "--output", output_path },
        std.testing.io,
        &stdout,
        &stderr,
    );

    try std.testing.expectEqual(ExitCode.failure, code);
    try std.testing.expectEqual(@as(usize, 0), stdout.end);
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Invalid JSON in ") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], invalid_input) != null,
    );
}

test "runArgs uses default plan path contract in temporary working directory" {
    const allocator = std.testing.allocator;

    const original_cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(original_cwd);

    const sample_plan_path = try std.fmt.allocPrint(
        allocator,
        "{s}/examples/sample_plan.json",
        .{original_cwd},
    );
    defer allocator.free(sample_plan_path);
    const sample_plan = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        sample_plan_path,
        allocator,
        .limited(1024 * 1024),
    );
    defer allocator.free(sample_plan);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try std.fmt.allocPrint(allocator, "{s}", .{tmp.dir.path.?});
    defer allocator.free(tmp_path);

    try tmp.dir.createDirPath(std.testing.io, "examples");
    try tmp.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "examples/sample_plan.json", .data = sample_plan },
    );
    defer _ = std.Io.chdir(original_cwd) catch {};
    try std.Io.chdir(tmp_path);

    var stdout_buffer: [256]u8 = undefined;
    var stderr_buffer: [64]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{"plan"}, std.testing.io, &stdout, &stderr);
    const output = stdout_buffer[0..stdout.end];

    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, output, "Wrote dist/plan.html") != null);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);

    var file = try std.Io.Dir.cwd().openFile("dist/plan.html", .{});
    defer file.close();
    const html = try file.readToEndAlloc(allocator, 1024 * 1024);
    defer allocator.free(html);

    try std.testing.expect(
        std.mem.indexOf(u8, html, "<title>SwiftUI Calculator Implementation Plan</title>") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, html, "id=\"plan-data\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "window.PLAN_DATA") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "matcha-plan-theme") != null);
}

test "runArgs uses default map path contract in temporary working directory" {
    const allocator = std.testing.allocator;

    const original_cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(original_cwd);

    const sample_map_path = try std.fmt.allocPrint(
        allocator,
        "{s}/examples/sample_map.json",
        .{original_cwd},
    );
    defer allocator.free(sample_map_path);
    const sample_map = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        sample_map_path,
        allocator,
        .limited(1024 * 1024),
    );
    defer allocator.free(sample_map);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try std.fmt.allocPrint(allocator, "{s}", .{tmp.dir.path.?});
    defer allocator.free(tmp_path);

    try tmp.dir.createDirPath(std.testing.io, "examples");
    try tmp.dir.writeFile(
        std.testing.io,
        .{ .sub_path = "examples/sample_map.json", .data = sample_map },
    );
    defer _ = std.Io.chdir(original_cwd) catch {};
    try std.Io.chdir(tmp_path);

    var stdout_buffer: [256]u8 = undefined;
    var stderr_buffer: [64]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{"map"}, std.testing.io, &stdout, &stderr);
    const output = stdout_buffer[0..stdout.end];

    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, output, "Wrote dist/map.html") != null);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);

    var file = try std.Io.Dir.cwd().openFile("dist/map.html", .{});
    defer file.close();
    const html = try file.readToEndAlloc(allocator, 1024 * 1024);
    defer allocator.free(html);

    try std.testing.expect(
        std.mem.indexOf(u8, html, "<title>Matcha Plan And Map Renderer</title>") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, html, "id=\"map-data\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "window.MAP_DATA") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "matcha-map-theme") != null);
}

test "runArgs explicit input/output paths for plan and map write expected HTML markers" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = tmp.dir.path.?;
    const plan_input = try std.fmt.allocPrint(allocator, "{s}/plan-input.json", .{root});
    defer allocator.free(plan_input);
    const plan_output = try std.fmt.allocPrint(allocator, "{s}/nested/plan-output.html", .{root});
    defer allocator.free(plan_output);
    const map_input = try std.fmt.allocPrint(allocator, "{s}/map-input.json", .{root});
    defer allocator.free(map_input);
    const map_output = try std.fmt.allocPrint(allocator, "{s}/nested/map-output.html", .{root});
    defer allocator.free(map_output);

    const plan_input_file = try tmp.dir.createFile("plan-input.json", .{ .truncate = true });
    defer plan_input_file.close();
    try plan_input_file.writeAll("{\"title\":\"Plan Explicit Fixture\",\"schemaVersion\":1}\n");

    const map_input_file = try tmp.dir.createFile("map-input.json", .{ .truncate = true });
    defer map_input_file.close();
    try map_input_file.writeAll(
        "{\"title\":\"Map Explicit Fixture\",\"schemaVersion\":1,\"diagramKind\":\"mixed\"}\n",
    );

    var stdout_buffer: [256]u8 = undefined;
    var stderr_buffer: [64]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const plan_code = try runArgs(
        std.testing.allocator,
        &.{ "plan", "--input", plan_input, "--output", plan_output },
        std.testing.io,
        &stdout,
        &stderr,
    );
    try std.testing.expectEqual(ExitCode.ok, plan_code);
    try std.testing.expect(std.mem.indexOf(u8, stdout_buffer[0..stdout.end], "Wrote " ++
        plan_output) != null);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);

    const plan_file = try std.Io.Dir.openFileAbsolute(std.testing.io, plan_output, .{});
    defer plan_file.close();
    const plan_html = try plan_file.readToEndAlloc(allocator, 1024 * 1024);
    defer allocator.free(plan_html);
    try std.testing.expect(
        std.mem.indexOf(u8, plan_html, "<title>Plan Explicit Fixture</title>") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, plan_html, "id=\"sidebar\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan_html, "window.PLAN_DATA") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan_html, "matcha-plan-theme") != null);

    stdout = .fixed(&stdout_buffer);
    stderr = .fixed(&stderr_buffer);
    const map_code = try runArgs(
        std.testing.allocator,
        &.{ "map", "--input", map_input, "--output", map_output },
        std.testing.io,
        &stdout,
        &stderr,
    );
    try std.testing.expectEqual(ExitCode.ok, map_code);
    try std.testing.expect(std.mem.indexOf(u8, stdout_buffer[0..stdout.end], "Wrote " ++
        map_output) != null);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);

    const map_file = try std.Io.Dir.openFileAbsolute(std.testing.io, map_output, .{});
    defer map_file.close();
    const map_html = try map_file.readToEndAlloc(allocator, 1024 * 1024);
    defer allocator.free(map_html);
    try std.testing.expect(
        std.mem.indexOf(u8, map_html, "<title>Map Explicit Fixture</title>") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, map_html, "id=\"map-root\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, map_html, "window.MAP_DATA") != null);
    try std.testing.expect(std.mem.indexOf(u8, map_html, "matcha-map-theme") != null);
}

test "serve --help prints subcommand help" {
    var stdout_buffer: [8192]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(
        std.testing.allocator,
        &.{ "serve", "--help" },
        std.testing.io,
        &stdout,
        &stderr,
    );
    const output = stdout_buffer[0..stdout.end];
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, output, "matcha serve") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Usage:") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--host") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--port") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "--interval") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "27004") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "default: 5") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "plan-data") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "map-data") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "0.0.0.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "127.0.0.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "read-only") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Ungrouped") != null);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);
}

test "serve -h alias prints subcommand help" {
    var stdout_buffer: [8192]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(
        std.testing.allocator,
        &.{ "serve", "-h" },
        std.testing.io,
        &stdout,
        &stderr,
    );
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(
        std.mem.indexOf(u8, stdout_buffer[0..stdout.end], "matcha serve") != null,
    );
}

test "serve accepts a real directory and reports validation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    var runner = FakeServerRunner{};
    const code = try runServeCommandAcquired(
        std.testing.allocator,
        std.testing.io,
        &.{tmp.dir.path.?},
        &stdout,
        &stderr,
        nonInteractiveAcquirer().acquirer(),
        runner.runner(),
    );
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(runner.last_options != null);
    try std.testing.expect(runner.last_options.?.directory_set);
    try std.testing.expectEqualStrings(tmp.dir.path.?, runner.last_options.?.directory);
}

test "serve rejects a missing directory with usage in non-interactive mode" {
    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    var harness = nonInteractiveAcquirer();
    var runner = FakeServerRunner{};
    const code = try runServeCommandAcquired(
        std.testing.allocator,
        std.testing.io,
        &.{},
        &stdout,
        &stderr,
        harness.acquirer(),
        runner.runner(),
    );
    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Missing value for directory") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Usage: matcha serve") != null,
    );
    try std.testing.expectEqual(@as(usize, 0), stdout.end);
    try std.testing.expect(!harness.readLineCalled());
    try std.testing.expect(runner.last_options == null);
}

test "serve non-interactive missing directory returns usage without reading input" {
    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    var harness = nonInteractiveAcquirer();
    harness.line = "should-not-be-read";
    var runner = FakeServerRunner{};
    const code = try runServeCommandAcquired(
        std.testing.allocator,
        std.testing.io,
        &.{},
        &stdout,
        &stderr,
        harness.acquirer(),
        runner.runner(),
    );
    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(!harness.readLineCalled());
}

test "serve prompts interactively and accepts a valid entered directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    var harness = interactiveAcquirer(std.testing.allocator);
    defer harness.deinit(std.testing.allocator);
    harness.line = try std.testing.allocator.dupe(u8, tmp.dir.path.?);
    defer std.testing.allocator.free(harness.line.?);

    var runner = FakeServerRunner{};
    const code = try runServeCommandAcquired(
        std.testing.allocator,
        std.testing.io,
        &.{},
        &stdout,
        &stderr,
        harness.acquirer(),
        runner.runner(),
    );
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(harness.readLineCalled());
    try std.testing.expect(
        std.mem.indexOf(u8, stdout_buffer[0..stdout.end], "Directory to serve:") != null,
    );
    try std.testing.expect(runner.last_options != null);
    try std.testing.expectEqualStrings(tmp.dir.path.?, runner.last_options.?.directory);
}

test "serve prompted path supports home expansion" {
    const allocator = std.testing.allocator;
    const home = path.expandHomePath(allocator, "~") catch return;
    defer allocator.free(home);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    var harness = interactiveAcquirer(allocator);
    defer harness.deinit(allocator);

    const tmp_name = try std.fs.path.basename(allocator, tmp.dir.path.?);
    defer allocator.free(tmp_name);
    const prompted_path = try std.fmt.allocPrint(allocator, "~/{s}", .{tmp_name});
    defer allocator.free(prompted_path);

    const home_target = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ home, tmp_name });
    defer allocator.free(home_target);
    std.fs.cwd().deletePath(home_target) catch {};
    defer std.fs.cwd().deletePath(home_target) catch {};
    try std.fs.cwd().makePath(home_target);
    defer std.fs.cwd().deletePath(home_target) catch {};

    harness.line = try allocator.dupe(u8, prompted_path);
    defer allocator.free(harness.line.?);

    var runner = FakeServerRunner{};
    const code = try runServeCommandAcquired(
        std.testing.allocator,
        std.testing.io,
        &.{},
        &stdout,
        &stderr,
        harness.acquirer(),
        runner.runner(),
    );
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(runner.last_options != null);
    try std.testing.expectEqualStrings(home_target, runner.last_options.?.directory);
}

test "serve interactive empty response fails without re-prompting" {
    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    var harness = interactiveAcquirer(std.testing.allocator);
    defer harness.deinit(std.testing.allocator);
    harness.line = try std.testing.allocator.dupe(u8, "");
    defer std.testing.allocator.free(harness.line.?);

    var runner = FakeServerRunner{};
    const code = try runServeCommandAcquired(
        std.testing.allocator,
        std.testing.io,
        &.{},
        &stdout,
        &stderr,
        harness.acquirer(),
        runner.runner(),
    );
    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(harness.readLineCalled());
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Missing value for directory") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Usage: matcha serve") != null,
    );
}

test "serve interactive end-of-file fails without re-prompting" {
    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    var harness = interactiveAcquirer(std.testing.allocator);
    defer harness.deinit(std.testing.allocator);
    harness.end_of_file = true;

    var runner = FakeServerRunner{};
    const code = try runServeCommandAcquired(
        std.testing.allocator,
        std.testing.io,
        &.{},
        &stdout,
        &stderr,
        harness.acquirer(),
        runner.runner(),
    );
    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(harness.readLineCalled());
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Missing value for directory") != null,
    );
}

test "serve interactive invalid entered directory fails with not a directory" {
    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    var harness = interactiveAcquirer(std.testing.allocator);
    defer harness.deinit(std.testing.allocator);
    harness.line = try std.testing.allocator.dupe(u8, "/tmp/matcha-interactive-nonexistent-xyz");
    defer std.testing.allocator.free(harness.line.?);

    var runner = FakeServerRunner{};
    const code = try runServeCommandAcquired(
        std.testing.allocator,
        std.testing.io,
        &.{},
        &stdout,
        &stderr,
        harness.acquirer(),
        runner.runner(),
    );
    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Not a directory:") != null,
    );
}

test "serve explicit directory never triggers a prompt" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    var harness = nonInteractiveAcquirer();
    harness.line = "should-not-be-read";
    var runner = FakeServerRunner{};
    const code = try runServeCommandAcquired(
        std.testing.allocator,
        std.testing.io,
        &.{tmp.dir.path.?},
        &stdout,
        &stderr,
        harness.acquirer(),
        runner.runner(),
    );
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(!harness.readLineCalled());
    try std.testing.expectEqual(@as(usize, 0), stdout.end);
    try std.testing.expect(runner.last_options != null);
    try std.testing.expectEqualStrings(tmp.dir.path.?, runner.last_options.?.directory);
}

test "serve rejects an invalid directory with not a directory error" {
    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(
        std.testing.allocator,
        &.{ "serve", "/tmp/matcha-nonexistent-xyz-12345" },
        std.testing.io,
        &stdout,
        &stderr,
    );
    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Not a directory:") != null,
    );
    try std.testing.expectEqual(@as(usize, 0), stdout.end);
}

test "serve rejects extra positional arguments" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(
        std.testing.allocator,
        &.{ "serve", tmp.dir.path.?, "/extra" },
        std.testing.io,
        &stdout,
        &stderr,
    );
    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Unexpected argument:") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Usage: matcha serve") != null,
    );
}

test "serve rejects invalid port" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(
        std.testing.allocator,
        &.{ "serve", "--port", "abc", tmp.dir.path.? },
        std.testing.io,
        &stdout,
        &stderr,
    );
    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Invalid port:") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Usage: matcha serve") != null,
    );
}

test "serve rejects invalid interval" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(
        std.testing.allocator,
        &.{ "serve", "--interval", "0", tmp.dir.path.? },
        std.testing.io,
        &stdout,
        &stderr,
    );
    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Invalid interval:") != null,
    );
}

test "serve rejects unknown flag" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(
        std.testing.allocator,
        &.{ "serve", "--theme", "dracula", tmp.dir.path.? },
        std.testing.io,
        &stdout,
        &stderr,
    );
    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Unknown option:") != null,
    );
}

test "serve rejects a file path as directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file_path = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}/not-a-dir.txt",
        .{tmp.dir.path.?},
    );
    defer std.testing.allocator.free(file_path);
    try tmp.dir.writeFile("not-a-dir.txt", "data");

    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(
        std.testing.allocator,
        &.{ "serve", file_path },
        std.testing.io,
        &stdout,
        &stderr,
    );
    try std.testing.expectEqual(ExitCode.usage, code);
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Not a directory:") != null,
    );
}

test "root help mentions serve command" {
    var stdout_buffer: [4096]u8 = undefined;
    var stderr_buffer: [128]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runArgs(std.testing.allocator, &.{"help"}, std.testing.io, &stdout, &stderr);
    const output = stdout_buffer[0..stdout.end];
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            output,
            "serve            Serve generated Matcha HTML artifacts on the local network",
        ) != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, output, "matcha serve --help") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "matcha review --help") != null);
}

test "review help dispatch prints usage without resolving a repository" {
    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [256]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);
    const code = try runArgs(std.testing.allocator, &.{ "review", "--help" }, std.testing.io, &stdout, &stderr);
    const output = stdout_buffer[0..stdout.end];
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(std.mem.indexOf(u8, output, "Usage: matcha review <start-commit|pr-url>") != null);
    try std.testing.expectEqual(@as(usize, 0), stderr.end);
}

test "existing plan and map behavior unchanged by serve addition" {
    {
        var stdout_buffer: [64]u8 = undefined;
        var stderr_buffer: [128]u8 = undefined;
        var stdout: std.Io.Writer = .fixed(&stdout_buffer);
        var stderr: std.Io.Writer = .fixed(&stderr_buffer);
        const code = try runArgs(
            std.testing.allocator,
            &.{"version"},
            std.testing.io,
            &stdout,
            &stderr,
        );
        try std.testing.expectEqual(ExitCode.ok, code);
        try std.testing.expectEqualStrings("matcha 0.1.0\n", stdout_buffer[0..stdout.end]);
    }

    {
        var stdout_buffer: [4096]u8 = undefined;
        var stderr_buffer: [128]u8 = undefined;
        var stdout: std.Io.Writer = .fixed(&stdout_buffer);
        var stderr: std.Io.Writer = .fixed(&stderr_buffer);
        const code = try runArgs(
            std.testing.allocator,
            &.{ "plan", "--wat" },
            std.testing.io,
            &stdout,
            &stderr,
        );
        try std.testing.expectEqual(ExitCode.usage, code);
        try std.testing.expect(
            std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Unknown option: --wat") != null,
        );
    }

    {
        var stdout_buffer: [4096]u8 = undefined;
        var stderr_buffer: [128]u8 = undefined;
        var stdout: std.Io.Writer = .fixed(&stdout_buffer);
        var stderr: std.Io.Writer = .fixed(&stderr_buffer);
        const code = try runArgs(
            std.testing.allocator,
            &.{ "map", "--wat" },
            std.testing.io,
            &stdout,
            &stderr,
        );
        try std.testing.expectEqual(ExitCode.usage, code);
        try std.testing.expect(
            std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Unknown option: --wat") != null,
        );
    }

    {
        var stdout_buffer: [4096]u8 = undefined;
        var stderr_buffer: [128]u8 = undefined;
        var stdout: std.Io.Writer = .fixed(&stdout_buffer);
        var stderr: std.Io.Writer = .fixed(&stderr_buffer);
        const code = try runArgs(
            std.testing.allocator,
            &.{"nope"},
            std.testing.io,
            &stdout,
            &stderr,
        );
        try std.testing.expectEqual(ExitCode.usage, code);
        try std.testing.expect(
            std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Unknown command: nope") != null,
        );
    }
}

test "loop CLI help, list, show, update, and verify callbacks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store_root = try std.fmt.allocPrint(
        std.testing.allocator,
        ".zig-cache/tmp/{s}",
        .{tmp.sub_path},
    );
    defer std.testing.allocator.free(store_root);
    var store = try loop_store.Store.init(std.testing.allocator, std.testing.io, store_root);
    defer store.deinit(std.testing.allocator);
    const state: loop_store.LoopState = .{
        .id = "6722c1a0-0001",
        .backend = .codex,
        .cwd = "/work",
        .objective = "repair the edge case",
        .started_at_ms = 100,
        .updated_at_ms = 100,
        .turns_completed = 2,
        .tokens_used = 99,
        .blocked_strikes = 0,
    };
    try store.createLoop(std.testing.allocator, state);
    try store.appendTurnLog(
        std.testing.allocator,
        state.id,
        .{
            .turn = 1,
            .role = .worker,
            .backend = .codex,
            .outcome = .continued,
            .summary = "implemented core",
        },
    );

    var stdout_buffer: [4096]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);
    var code = try runArgsWithLoopStoreRoot(
        std.testing.allocator,
        &.{ "loop", "--help" },
        std.testing.io,
        &stdout,
        &stderr,
        store_root,
    );
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(
        std.mem.indexOf(u8, stdout_buffer[0..stdout.end], "matcha loop") != null,
    );
    for ([_][]const u8{
        "piped stdin",
        "--prompt-file",
        "--verifier-arg",
        "--reasoning-effort",
        "--env-file",
        "--path-prepend",
        "--log-dir",
        "--sandbox",
        "--yolo",
        "current ambient env",
        "logging failures",
    }) |fragment| {
        try std.testing.expect(std.mem.indexOf(u8, stdout_buffer[0..stdout.end], fragment) != null);
    }

    stdout = .fixed(&stdout_buffer);
    stderr = .fixed(&stderr_buffer);
    code = try runArgsWithLoopStoreRoot(
        std.testing.allocator,
        &.{ "loop", "list" },
        std.testing.io,
        &stdout,
        &stderr,
        store_root,
    );
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(
        std.mem.indexOf(u8, stdout_buffer[0..stdout.end], "repair the edge case") != null,
    );

    stdout = .fixed(&stdout_buffer);
    stderr = .fixed(&stderr_buffer);
    code = try runArgsWithLoopStoreRoot(
        std.testing.allocator,
        &.{ "loop", "show", state.id },
        std.testing.io,
        &stdout,
        &stderr,
        store_root,
    );
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(
        std.mem.indexOf(u8, stdout_buffer[0..stdout.end], "implemented core") != null,
    );

    var strike: u8 = 1;
    while (strike <= loop_store.max_blocked_strikes) : (strike += 1) {
        stdout = .fixed(&stdout_buffer);
        stderr = .fixed(&stderr_buffer);
        code = try runArgsWithLoopStoreRoot(
            std.testing.allocator,
            &.{ "loop", "update", state.id, "--status", "blocked", "--summary", "blocked step" },
            std.testing.io,
            &stdout,
            &stderr,
            store_root,
        );
        try std.testing.expectEqual(ExitCode.ok, code);
        var loaded = try store.loadState(std.testing.allocator, state.id);
        defer loaded.deinit();
        try std.testing.expectEqual(
            if (strike == loop_store.max_blocked_strikes)
                loop_store.LoopStatus.blocked
            else
                loop_store.LoopStatus.active,
            loaded.value.status,
        );
        try std.testing.expectEqual(strike, loaded.value.blocked_strikes);
    }

    var loaded = try store.loadState(std.testing.allocator, state.id);
    defer loaded.deinit();
    var active = loaded.value;
    active.status = .active;
    active.verify_enabled = true;
    active.blocked_strikes = 2;
    try store.saveState(std.testing.allocator, active);
    stdout = .fixed(&stdout_buffer);
    stderr = .fixed(&stderr_buffer);
    code = try runArgsWithLoopStoreRoot(
        std.testing.allocator,
        &.{ "loop", "update", state.id, "--status", "complete", "--summary", "ready" },
        std.testing.io,
        &stdout,
        &stderr,
        store_root,
    );
    try std.testing.expectEqual(ExitCode.ok, code);
    var verifying = try store.loadState(std.testing.allocator, state.id);
    defer verifying.deinit();
    try std.testing.expectEqual(loop_store.LoopStatus.verifying, verifying.value.status);
    try std.testing.expectEqualStrings("ready", verifying.value.completion_summary.?);

    stdout = .fixed(&stdout_buffer);
    stderr = .fixed(&stderr_buffer);
    code = try runArgsWithLoopStoreRoot(
        std.testing.allocator,
        &.{ "loop", "verify", state.id, "--fail", "--reason", "missing edge test" },
        std.testing.io,
        &stdout,
        &stderr,
        store_root,
    );
    try std.testing.expectEqual(ExitCode.ok, code);
    var rejected = try store.loadState(std.testing.allocator, state.id);
    defer rejected.deinit();
    try std.testing.expectEqual(loop_store.LoopStatus.active, rejected.value.status);
    try std.testing.expectEqual(@as(u8, 0), rejected.value.blocked_strikes);
    try std.testing.expectEqualStrings(
        "missing edge test",
        rejected.value.last_verifier_feedback.?,
    );
}

test "loop resume CLI accepts last and injects the changed objective" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store_root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(store_root);
    var store = try loop_store.Store.init(allocator, std.testing.io, store_root);
    defer store.deinit(std.testing.allocator);
    const cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(cwd);
    const state: loop_store.LoopState = .{
        .id = "6722c1a0-0002",
        .status = .paused,
        .backend = .codex,
        .cwd = cwd,
        .objective = "old objective",
        .worker_session_id = "saved-session",
        .started_at_ms = 100,
        .updated_at_ms = 100,
        .blocked_strikes = 2,
    };
    try store.createLoop(std.testing.allocator, state);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    var fake = ResumeCliFake{ .allocator = allocator, .store = &store };
    defer fake.deinit();
    var stdout_buffer: [4096]u8 = undefined;
    var stderr_buffer: [4096]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);
    const code = try runArgsRuntime(
        std.testing.allocator,
        &.{ "loop", "resume", "--last", "--objective", "updated objective" },
        std.testing.io,
        &stdout,
        &stderr,
        store_root,
        &env,
        fake.runner(),
    );
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(fake.resumed);
    try std.testing.expect(std.mem.indexOf(u8, fake.prompt.?, "updated objective") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, fake.prompt.?, "objective was updated by the user") != null,
    );
    var after = try store.loadState(std.testing.allocator, state.id);
    defer after.deinit();
    try std.testing.expectEqualStrings("updated objective", after.value.objective);
    try std.testing.expectEqual(@as(u8, 0), after.value.blocked_strikes);
    try std.testing.expect(!after.value.objective_update_pending);
}

test "loop resume CLI accepts an explicit loop id" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store_root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(store_root);
    var store = try loop_store.Store.init(allocator, std.testing.io, store_root);
    defer store.deinit(std.testing.allocator);
    const cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(cwd);
    const state: loop_store.LoopState = .{
        .id = "6722c1a0-0003",
        .status = .paused,
        .backend = .codex,
        .cwd = cwd,
        .objective = "resume by ID",
        .worker_session_id = "saved-session",
        .started_at_ms = 100,
        .updated_at_ms = 100,
    };
    try store.createLoop(std.testing.allocator, state);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    var fake = ResumeCliFake{ .allocator = allocator, .store = &store };
    defer fake.deinit();
    var stdout_buffer: [4096]u8 = undefined;
    var stderr_buffer: [4096]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);
    const code = try runArgsRuntime(
        std.testing.allocator,
        &.{ "loop", "resume", state.id },
        std.testing.io,
        &stdout,
        &stderr,
        store_root,
        &env,
        fake.runner(),
    );
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(fake.resumed);
}

test "etiquette codex hook delivers startup once per direct session" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project with spaces/etiquette");
    try tmp.dir.createDirPath(io, "empty project");
    try tmp.dir.writeFile(
        io,
        .{
            .sub_path = "project with spaces/etiquette/10-build.md",
            .data = "Build \"cleanly\".\n",
        },
    );
    try tmp.dir.writeFile(
        io,
        .{ .sub_path = "project with spaces/etiquette/20-style.md", .data = "Use short lines.\n" },
    );

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const project = try std.fs.path.join(a, &.{ repo, relative_root, "project with spaces" });
    defer a.free(project);
    const empty_project = try std.fs.path.join(a, &.{ repo, relative_root, "empty project" });
    defer a.free(empty_project);
    const state_root = try std.fs.path.join(a, &.{ repo, relative_root, "state" });
    defer a.free(state_root);
    const config_path = try std.fs.path.join(a, &.{ repo, relative_root, "loop.json" });
    defer a.free(config_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "loop.json",
        .data = "{\"etiquette\":{\"reminder_every\":5}}",
    });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");

    const event = struct {
        const Fixture = struct {
            session_id: []const u8,
            transcript_path: ?[]const u8 = null,
            cwd: []const u8,
            hook_event_name: []const u8,
            model: []const u8 = "gpt-5",
            source: []const u8,
            permission_mode: []const u8 = "default",
        };

        fn make(
            allocator: std.mem.Allocator,
            session_id: []const u8,
            cwd: []const u8,
            name: []const u8,
            source: []const u8,
        ) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, Fixture{
                .session_id = session_id,
                .cwd = cwd,
                .hook_event_name = name,
                .source = source,
            }, .{});
        }
    }.make;

    const start_a = try event(a, "session-a", project, "SessionStart", "startup");
    defer a.free(start_a);
    var first = try runCodexHook(io, &env, state_root, config_path, start_a);
    defer first.deinit();
    try std.testing.expectEqual(ExitCode.ok, first.code);
    var first_json = try std.json.parseFromSlice(std.json.Value, a, first.stdout.written(), .{});
    defer first_json.deinit();
    const first_output = first_json.value.object.get("hookSpecificOutput").?.object;
    try std.testing.expectEqualStrings("SessionStart", first_output.get("hookEventName").?.string);
    const context = first_output.get("additionalContext").?.string;
    try std.testing.expect(
        std.mem.startsWith(
            u8,
            context,
            "Follow all project etiquette below throughout this session.",
        ),
    );
    const build_index = std.mem.indexOf(u8, context, "## 10-build.md").?;
    const style_index = std.mem.indexOf(u8, context, "## 20-style.md").?;
    try std.testing.expect(build_index < style_index);
    try std.testing.expect(std.mem.indexOf(u8, context, "Build \"cleanly\".") != null);

    const state_path = try @import("../src/etiquette/etiquette_hooks.zig").statePathAlloc(
        a,
        state_root,
        "codex",
        "session-a",
    );
    defer a.free(state_path);
    const first_state = try std.Io.Dir.cwd().readFileAlloc(io, state_path, a, .limited(16 * 1024));
    defer a.free(first_state);

    var duplicate = try runCodexHook(io, &env, state_root, config_path, start_a);
    defer duplicate.deinit();
    try std.testing.expectEqual(ExitCode.ok, duplicate.code);
    try std.testing.expectEqual(@as(usize, 0), duplicate.stdout.written().len);

    const resume_a = try event(a, "session-a", project, "SessionStart", "resume");
    defer a.free(resume_a);
    var resumed = try runCodexHook(io, &env, state_root, config_path, resume_a);
    defer resumed.deinit();
    try std.testing.expectEqual(@as(usize, 0), resumed.stdout.written().len);
    const resumed_state = try std.Io.Dir.cwd().readFileAlloc(
        io,
        state_path,
        a,
        .limited(16 * 1024),
    );
    defer a.free(resumed_state);
    try std.testing.expectEqualStrings(first_state, resumed_state);

    const start_b = try event(a, "session-b", project, "SessionStart", "startup");
    defer a.free(start_b);
    var second = try runCodexHook(io, &env, state_root, config_path, start_b);
    defer second.deinit();
    try std.testing.expect(second.stdout.written().len > 0);

    const start_empty = try event(a, "session-empty", empty_project, "SessionStart", "startup");
    defer a.free(start_empty);
    var empty = try runCodexHook(io, &env, state_root, config_path, start_empty);
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.stdout.written().len);
    const empty_state_path = try @import("../src/etiquette/etiquette_hooks.zig").statePathAlloc(
        a,
        state_root,
        "codex",
        "session-empty",
    );
    defer a.free(empty_state_path);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(io, empty_state_path, .{}),
    );

    var managed_env = std.process.Environ.Map.init(a);
    defer managed_env.deinit();
    try managed_env.put("MATCHA_LOOP_ID", "loop-managed");
    const start_managed = try event(a, "session-managed", project, "SessionStart", "startup");
    defer a.free(start_managed);
    var managed = try runCodexHook(io, &managed_env, state_root, config_path, start_managed);
    defer managed.deinit();
    try std.testing.expectEqual(@as(usize, 0), managed.stdout.written().len);
    const managed_state_path = try @import("../src/etiquette/etiquette_hooks.zig").statePathAlloc(
        a,
        state_root,
        "codex",
        "session-managed",
    );
    defer a.free(managed_state_path);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(io, managed_state_path, .{}),
    );

    var malformed = try runCodexHook(io, &env, state_root, config_path, "{");
    defer malformed.deinit();
    try std.testing.expectEqual(ExitCode.ok, malformed.code);
    try std.testing.expectEqual(@as(usize, 0), malformed.stdout.written().len);
    try std.testing.expect(
        std.mem.indexOf(u8, malformed.stderr.written(), "invalid hook event") != null,
    );

    const stop_event = try event(a, "session-a", project, "Stop", "startup");
    defer a.free(stop_event);
    var irrelevant = try runCodexHook(io, &env, state_root, config_path, stop_event);
    defer irrelevant.deinit();
    try std.testing.expectEqual(@as(usize, 0), irrelevant.stdout.written().len);
    try std.testing.expectEqual(@as(usize, 0), irrelevant.stderr.written().len);
}

test "etiquette codex hook reminds on sixth prompt and dedupes turn IDs" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project/etiquette");
    try tmp.dir.writeFile(
        io,
        .{ .sub_path = "project/etiquette/10-rules.md", .data = "Keep it simple.\n" },
    );

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const project = try std.fs.path.join(a, &.{ repo, relative_root, "project" });
    defer a.free(project);
    const state_root = try std.fs.path.join(a, &.{ repo, relative_root, "state" });
    defer a.free(state_root);
    const config_path = try std.fs.path.join(a, &.{ repo, relative_root, "loop.json" });
    defer a.free(config_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "loop.json",
        .data = "{\"etiquette\":{\"reminder_every\":5}}",
    });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");

    const events = struct {
        const Start = struct {
            session_id: []const u8,
            cwd: []const u8,
            hook_event_name: []const u8 = "SessionStart",
            model: []const u8 = "gpt-5",
            source: []const u8 = "startup",
            permission_mode: []const u8 = "default",
        };
        const Prompt = struct {
            session_id: []const u8,
            cwd: []const u8,
            hook_event_name: []const u8 = "UserPromptSubmit",
            model: []const u8 = "gpt-5",
            permission_mode: []const u8 = "default",
            turn_id: []const u8,
            prompt: []const u8 = "same text every time",
        };

        fn start(allocator: std.mem.Allocator, session_id: []const u8, cwd: []const u8) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, Start{
                .session_id = session_id,
                .cwd = cwd,
            }, .{});
        }

        fn stop(allocator: std.mem.Allocator, session_id: []const u8, cwd: []const u8) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, Start{
                .session_id = session_id,
                .cwd = cwd,
                .hook_event_name = "Stop",
            }, .{});
        }

        fn resumeSession(
            allocator: std.mem.Allocator,
            session_id: []const u8,
            cwd: []const u8,
        ) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, Start{
                .session_id = session_id,
                .cwd = cwd,
                .source = "resume",
            }, .{});
        }

        fn prompt(
            allocator: std.mem.Allocator,
            session_id: []const u8,
            cwd: []const u8,
            turn_id: []const u8,
        ) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, Prompt{
                .session_id = session_id,
                .cwd = cwd,
                .turn_id = turn_id,
            }, .{});
        }
    };

    const start_a = try events.start(a, "session-a", project);
    defer a.free(start_a);
    var first = try runCodexHook(io, &env, state_root, config_path, start_a);
    defer first.deinit();
    try std.testing.expect(first.stdout.written().len > 0);

    var turn: u32 = 1;
    while (turn <= 5) : (turn += 1) {
        const turn_id = try std.fmt.allocPrint(a, "turn-{d}", .{turn});
        defer a.free(turn_id);
        const input = try events.prompt(a, "session-a", project, turn_id);
        defer a.free(input);
        var hook_run = try runCodexHook(io, &env, state_root, config_path, input);
        defer hook_run.deinit();
        try std.testing.expectEqual(ExitCode.ok, hook_run.code);
        try std.testing.expectEqual(@as(usize, 0), hook_run.stdout.written().len);
    }

    const stop_event = try events.stop(a, "session-a", project);
    defer a.free(stop_event);
    var stopped = try runCodexHook(io, &env, state_root, config_path, stop_event);
    defer stopped.deinit();
    try std.testing.expectEqual(@as(usize, 0), stopped.stdout.written().len);

    const resume_a = try events.resumeSession(a, "session-a", project);
    defer a.free(resume_a);
    var resumed = try runCodexHook(io, &env, state_root, config_path, resume_a);
    defer resumed.deinit();
    try std.testing.expectEqual(@as(usize, 0), resumed.stdout.written().len);

    const turn_six = try events.prompt(a, "session-a", project, "turn-6");
    defer a.free(turn_six);
    var sixth = try runCodexHook(io, &env, state_root, config_path, turn_six);
    defer sixth.deinit();
    var sixth_json = try std.json.parseFromSlice(std.json.Value, a, sixth.stdout.written(), .{});
    defer sixth_json.deinit();
    const sixth_output = sixth_json.value.object.get("hookSpecificOutput").?.object;
    try std.testing.expectEqualStrings(
        "UserPromptSubmit",
        sixth_output.get("hookEventName").?.string,
    );
    try std.testing.expectEqualStrings(
        etiquette.reminder_sentence,
        sixth_output.get("additionalContext").?.string,
    );

    var duplicate = try runCodexHook(io, &env, state_root, config_path, turn_six);
    defer duplicate.deinit();
    try std.testing.expectEqual(@as(usize, 0), duplicate.stdout.written().len);

    turn = 7;
    while (turn <= 10) : (turn += 1) {
        const turn_id = try std.fmt.allocPrint(a, "turn-{d}", .{turn});
        defer a.free(turn_id);
        const input = try events.prompt(a, "session-a", project, turn_id);
        defer a.free(input);
        var hook_run = try runCodexHook(io, &env, state_root, config_path, input);
        defer hook_run.deinit();
        try std.testing.expectEqual(@as(usize, 0), hook_run.stdout.written().len);
    }
    const turn_eleven = try events.prompt(a, "session-a", project, "turn-11");
    defer a.free(turn_eleven);
    var eleventh = try runCodexHook(io, &env, state_root, config_path, turn_eleven);
    defer eleventh.deinit();
    try std.testing.expect(eleventh.stdout.written().len > 0);

    const hooks = @import("../src/etiquette/etiquette_hooks.zig");
    const state_a_path = try hooks.statePathAlloc(a, state_root, "codex", "session-a");
    defer a.free(state_a_path);
    const state_a_bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        state_a_path,
        a,
        .limited(16 * 1024),
    );
    defer a.free(state_a_bytes);
    try std.testing.expect(std.mem.indexOf(u8, state_a_bytes, "same text every time") == null);
    try std.testing.expect(std.mem.indexOf(u8, state_a_bytes, "Keep it simple.") == null);
    var state_a = try std.json.parseFromSlice(
        hooks.SessionState,
        a,
        state_a_bytes,
        .{ .allocate = .alloc_always },
    );
    defer state_a.deinit();
    try std.testing.expectEqual(@as(u32, 11), state_a.value.submissions);
    try std.testing.expectEqualStrings("turn-11", state_a.value.last_turn_id.?);
    try std.testing.expectEqual(@as(u32, 5), state_a.value.interval);

    try tmp.dir.writeFile(io, .{
        .sub_path = "loop.json",
        .data = "{\"etiquette\":{\"reminder_every\":2}}",
    });
    const start_b = try events.start(a, "session-b", project);
    defer a.free(start_b);
    var second = try runCodexHook(io, &env, state_root, config_path, start_b);
    defer second.deinit();
    try std.testing.expect(second.stdout.written().len > 0);

    var b_turn: u32 = 1;
    while (b_turn <= 2) : (b_turn += 1) {
        const turn_id = try std.fmt.allocPrint(a, "b-turn-{d}", .{b_turn});
        defer a.free(turn_id);
        const input = try events.prompt(a, "session-b", project, turn_id);
        defer a.free(input);
        var hook_run = try runCodexHook(io, &env, state_root, config_path, input);
        defer hook_run.deinit();
        try std.testing.expectEqual(@as(usize, 0), hook_run.stdout.written().len);
    }
    const b_third = try events.prompt(a, "session-b", project, "b-turn-3");
    defer a.free(b_third);
    var b_third_run = try runCodexHook(io, &env, state_root, config_path, b_third);
    defer b_third_run.deinit();
    try std.testing.expect(b_third_run.stdout.written().len > 0);

    try tmp.dir.writeFile(io, .{
        .sub_path = "loop.json",
        .data = "{\"etiquette\":{\"reminder_every\":5}}",
    });
    const b_fourth = try events.prompt(a, "session-b", project, "b-turn-4");
    defer a.free(b_fourth);
    var b_fourth_run = try runCodexHook(io, &env, state_root, config_path, b_fourth);
    defer b_fourth_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), b_fourth_run.stdout.written().len);
    const b_fifth = try events.prompt(a, "session-b", project, "b-turn-5");
    defer a.free(b_fifth);
    var b_fifth_run = try runCodexHook(io, &env, state_root, config_path, b_fifth);
    defer b_fifth_run.deinit();
    try std.testing.expect(b_fifth_run.stdout.written().len > 0);

    const a_twelve = try events.prompt(a, "session-a", project, "turn-12");
    defer a.free(a_twelve);
    var a_twelve_run = try runCodexHook(io, &env, state_root, config_path, a_twelve);
    defer a_twelve_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), a_twelve_run.stdout.written().len);
    const b_sixth = try events.prompt(a, "session-b", project, "b-turn-6");
    defer a.free(b_sixth);
    var b_sixth_run = try runCodexHook(io, &env, state_root, config_path, b_sixth);
    defer b_sixth_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), b_sixth_run.stdout.written().len);
    const a_thirteen = try events.prompt(a, "session-a", project, "turn-13");
    defer a.free(a_thirteen);
    var a_thirteen_run = try runCodexHook(io, &env, state_root, config_path, a_thirteen);
    defer a_thirteen_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), a_thirteen_run.stdout.written().len);

    const state_b_path = try hooks.statePathAlloc(a, state_root, "codex", "session-b");
    defer a.free(state_b_path);
    const state_b_bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        state_b_path,
        a,
        .limited(16 * 1024),
    );
    defer a.free(state_b_bytes);
    var state_b = try std.json.parseFromSlice(
        hooks.SessionState,
        a,
        state_b_bytes,
        .{ .allocate = .alloc_always },
    );
    defer state_b.deinit();
    try std.testing.expectEqual(@as(u32, 6), state_b.value.submissions);
    try std.testing.expectEqualStrings("b-turn-6", state_b.value.last_turn_id.?);
    try std.testing.expectEqual(@as(u32, 2), state_b.value.interval);

    const state_a_final_bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        state_a_path,
        a,
        .limited(16 * 1024),
    );
    defer a.free(state_a_final_bytes);
    var state_a_final = try std.json.parseFromSlice(
        hooks.SessionState,
        a,
        state_a_final_bytes,
        .{ .allocate = .alloc_always },
    );
    defer state_a_final.deinit();
    try std.testing.expectEqual(@as(u32, 13), state_a_final.value.submissions);

    const unknown_prompt = try events.prompt(a, "session-unknown", project, "turn-1");
    defer a.free(unknown_prompt);
    var unknown = try runCodexHook(io, &env, state_root, config_path, unknown_prompt);
    defer unknown.deinit();
    try std.testing.expectEqual(@as(usize, 0), unknown.stdout.written().len);
    const unknown_state_path = try hooks.statePathAlloc(a, state_root, "codex", "session-unknown");
    defer a.free(unknown_state_path);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(io, unknown_state_path, .{}),
    );

    var managed_env = std.process.Environ.Map.init(a);
    defer managed_env.deinit();
    try managed_env.put("PATH", "/bin:/usr/bin");
    try managed_env.put("MATCHA_LOOP_ID", "loop-managed");
    const managed_prompt = try events.prompt(a, "session-managed", project, "managed-turn-1");
    defer a.free(managed_prompt);
    var managed = try runCodexHook(io, &managed_env, state_root, config_path, managed_prompt);
    defer managed.deinit();
    try std.testing.expectEqual(@as(usize, 0), managed.stdout.written().len);
    const managed_state_path = try hooks.statePathAlloc(a, state_root, "codex", "session-managed");
    defer a.free(managed_state_path);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(io, managed_state_path, .{}),
    );
}

test "etiquette droid hook preserves lifecycle identity" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project with spaces/etiquette");
    try tmp.dir.createDirPath(io, "empty project");
    try tmp.dir.writeFile(io, .{
        .sub_path = "project with spaces/etiquette/10-rules.md",
        .data = "Follow project rules.\n",
    });

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const project = try std.fs.path.join(a, &.{ repo, relative_root, "project with spaces" });
    defer a.free(project);
    const empty_project = try std.fs.path.join(a, &.{ repo, relative_root, "empty project" });
    defer a.free(empty_project);
    const state_root = try std.fs.path.join(a, &.{ repo, relative_root, "state" });
    defer a.free(state_root);
    const config_path = try std.fs.path.join(a, &.{ repo, relative_root, "loop.json" });
    defer a.free(config_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "loop.json",
        .data = "{\"etiquette\":{\"reminder_every\":5}}",
    });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");

    const events = struct {
        const DroidSession = struct {
            session_id: []const u8,
            transcript_path: []const u8 = "/tmp/droid-session.jsonl",
            cwd: []const u8,
            permission_mode: []const u8 = "auto-low",
            hook_event_name: []const u8 = "SessionStart",
            source: []const u8,
            previous_session_id: ?[]const u8 = null,
            calling_session_id: ?[]const u8 = null,
        };
        const DroidStop = struct {
            session_id: []const u8,
            transcript_path: []const u8 = "/tmp/droid-session.jsonl",
            cwd: []const u8,
            permission_mode: []const u8 = "auto-low",
            hook_event_name: []const u8 = "Stop",
            stop_hook_active: bool = false,
            tool_execution_count: u32 = 1,
            elapsed_time: u32 = 20,
        };
        const CodexStart = struct {
            session_id: []const u8,
            cwd: []const u8,
            hook_event_name: []const u8 = "SessionStart",
            model: []const u8 = "gpt-5",
            source: []const u8 = "startup",
            permission_mode: []const u8 = "default",
        };

        fn droidSession(
            allocator: std.mem.Allocator,
            session_id: []const u8,
            cwd: []const u8,
            source: []const u8,
            previous_session_id: ?[]const u8,
            calling_session_id: ?[]const u8,
        ) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, DroidSession{
                .session_id = session_id,
                .cwd = cwd,
                .source = source,
                .previous_session_id = previous_session_id,
                .calling_session_id = calling_session_id,
            }, .{});
        }

        fn droidStop(allocator: std.mem.Allocator, session_id: []const u8, cwd: []const u8) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, DroidStop{
                .session_id = session_id,
                .cwd = cwd,
            }, .{});
        }

        fn codexStart(allocator: std.mem.Allocator, session_id: []const u8, cwd: []const u8) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, CodexStart{
                .session_id = session_id,
                .cwd = cwd,
            }, .{});
        }
    };

    const hooks = @import("../src/etiquette/etiquette_hooks.zig");
    const startup = try events.droidSession(a, "session-parent", project, "startup", null, null);
    defer a.free(startup);
    var first = try runDroidHook(io, &env, state_root, config_path, startup);
    defer first.deinit();
    try std.testing.expectEqual(ExitCode.ok, first.code);
    var first_json = try std.json.parseFromSlice(std.json.Value, a, first.stdout.written(), .{});
    defer first_json.deinit();
    const first_output = first_json.value.object.get("hookSpecificOutput").?.object;
    try std.testing.expectEqualStrings("SessionStart", first_output.get("hookEventName").?.string);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            first_output.get("additionalContext").?.string,
            "Follow project rules.",
        ) != null,
    );

    var store = try hooks.StateStore.init(a, io, state_root);
    defer store.deinit();
    try std.testing.expectEqual(
        hooks.SubmitResult.none,
        try store.submit(hooks.harness_droid, "session-parent", "turn-1"),
    );
    try std.testing.expectEqual(
        hooks.SubmitResult.none,
        try store.submit(hooks.harness_droid, "session-parent", "turn-2"),
    );
    try std.testing.expectEqual(
        hooks.SubmitResult.none,
        try store.submit(hooks.harness_droid, "session-parent", "turn-3"),
    );

    const parent_path = try hooks.statePathAlloc(
        a,
        state_root,
        hooks.harness_droid,
        "session-parent",
    );
    defer a.free(parent_path);
    const parent_before = try std.Io.Dir.cwd().readFileAlloc(
        io,
        parent_path,
        a,
        .limited(16 * 1024),
    );
    defer a.free(parent_before);

    const resume_event = try events.droidSession(
        a,
        "session-parent",
        project,
        "resume",
        null,
        null,
    );
    defer a.free(resume_event);
    var resumed = try runDroidHook(io, &env, state_root, config_path, resume_event);
    defer resumed.deinit();
    try std.testing.expectEqual(@as(usize, 0), resumed.stdout.written().len);
    const parent_after_resume = try std.Io.Dir.cwd().readFileAlloc(
        io,
        parent_path,
        a,
        .limited(16 * 1024),
    );
    defer a.free(parent_after_resume);
    try std.testing.expectEqualStrings(parent_before, parent_after_resume);

    const compact_event = try events.droidSession(
        a,
        "session-parent",
        project,
        "compact",
        null,
        null,
    );
    defer a.free(compact_event);
    var compacted = try runDroidHook(io, &env, state_root, config_path, compact_event);
    defer compacted.deinit();
    try std.testing.expect(compacted.stdout.written().len > 0);
    const parent_after_compact = try std.Io.Dir.cwd().readFileAlloc(
        io,
        parent_path,
        a,
        .limited(16 * 1024),
    );
    defer a.free(parent_after_compact);
    try std.testing.expectEqualStrings(parent_before, parent_after_compact);

    const clear_event = try events.droidSession(
        a,
        "session-next",
        project,
        "clear",
        "session-parent",
        null,
    );
    defer a.free(clear_event);
    var cleared = try runDroidHook(io, &env, state_root, config_path, clear_event);
    defer cleared.deinit();
    try std.testing.expect(cleared.stdout.written().len > 0);
    const next_path = try hooks.statePathAlloc(a, state_root, hooks.harness_droid, "session-next");
    defer a.free(next_path);
    const next_bytes = try std.Io.Dir.cwd().readFileAlloc(io, next_path, a, .limited(16 * 1024));
    defer a.free(next_bytes);
    var next_state = try std.json.parseFromSlice(
        hooks.SessionState,
        a,
        next_bytes,
        .{ .allocate = .alloc_always },
    );
    defer next_state.deinit();
    try std.testing.expectEqual(@as(u32, 3), next_state.value.submissions);
    try std.testing.expectEqualStrings("turn-3", next_state.value.last_turn_id.?);
    try std.testing.expectEqual(@as(u32, 5), next_state.value.interval);

    const parent_after_clear = try std.Io.Dir.cwd().readFileAlloc(
        io,
        parent_path,
        a,
        .limited(16 * 1024),
    );
    defer a.free(parent_after_clear);
    try std.testing.expectEqualStrings(parent_before, parent_after_clear);

    const codex_same_id = try events.codexStart(a, "session-parent", project);
    defer a.free(codex_same_id);
    var codex = try runCodexHook(io, &env, state_root, config_path, codex_same_id);
    defer codex.deinit();
    try std.testing.expect(codex.stdout.written().len > 0);
    const codex_path = try hooks.statePathAlloc(
        a,
        state_root,
        hooks.harness_codex,
        "session-parent",
    );
    defer a.free(codex_path);
    _ = try std.Io.Dir.cwd().statFile(io, codex_path, .{});

    const child_event = try events.droidSession(
        a,
        "session-child",
        project,
        "startup",
        null,
        "session-parent",
    );
    defer a.free(child_event);
    var child = try runDroidHook(io, &env, state_root, config_path, child_event);
    defer child.deinit();
    try std.testing.expect(child.stdout.written().len > 0);
    const child_path = try hooks.statePathAlloc(
        a,
        state_root,
        hooks.harness_droid,
        "session-child",
    );
    defer a.free(child_path);
    const child_bytes = try std.Io.Dir.cwd().readFileAlloc(io, child_path, a, .limited(16 * 1024));
    defer a.free(child_bytes);
    var child_state = try std.json.parseFromSlice(
        hooks.SessionState,
        a,
        child_bytes,
        .{ .allocate = .alloc_always },
    );
    defer child_state.deinit();
    try std.testing.expectEqual(@as(u32, 0), child_state.value.submissions);
    const parent_after_child = try std.Io.Dir.cwd().readFileAlloc(
        io,
        parent_path,
        a,
        .limited(16 * 1024),
    );
    defer a.free(parent_after_child);
    try std.testing.expectEqualStrings(parent_before, parent_after_child);

    var managed_env = std.process.Environ.Map.init(a);
    defer managed_env.deinit();
    try managed_env.put("PATH", "/bin:/usr/bin");
    try managed_env.put("MATCHA_LOOP_ID", "loop-managed");
    const managed_event = try events.droidSession(
        a,
        "session-managed",
        project,
        "startup",
        null,
        null,
    );
    defer a.free(managed_event);
    var managed = try runDroidHook(io, &managed_env, state_root, config_path, managed_event);
    defer managed.deinit();
    try std.testing.expectEqual(@as(usize, 0), managed.stdout.written().len);
    const managed_path = try hooks.statePathAlloc(
        a,
        state_root,
        hooks.harness_droid,
        "session-managed",
    );
    defer a.free(managed_path);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(io, managed_path, .{}),
    );

    const unrelated = try events.droidSession(
        a,
        "session-empty",
        empty_project,
        "startup",
        null,
        null,
    );
    defer a.free(unrelated);
    var empty = try runDroidHook(io, &env, state_root, config_path, unrelated);
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.stdout.written().len);
    const empty_path = try hooks.statePathAlloc(
        a,
        state_root,
        hooks.harness_droid,
        "session-empty",
    );
    defer a.free(empty_path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, empty_path, .{}));

    const stop_event = try events.droidStop(a, "session-parent", project);
    defer a.free(stop_event);
    var stopped = try runDroidHook(io, &env, state_root, config_path, stop_event);
    defer stopped.deinit();
    try std.testing.expectEqual(@as(usize, 0), stopped.stdout.written().len);
    try std.testing.expectEqual(@as(usize, 0), stopped.stderr.written().len);

    var malformed = try runDroidHook(io, &env, state_root, config_path, "{");
    defer malformed.deinit();
    try std.testing.expectEqual(ExitCode.ok, malformed.code);
    try std.testing.expectEqual(@as(usize, 0), malformed.stdout.written().len);
    try std.testing.expect(
        std.mem.indexOf(u8, malformed.stderr.written(), "invalid hook event") != null,
    );
}

test "etiquette droid hook reminds on direct submits and preserves resume" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project with spaces/etiquette");
    try tmp.dir.writeFile(io, .{
        .sub_path = "project with spaces/etiquette/10-rules.md",
        .data = "Follow project rules.\n",
    });

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const project = try std.fs.path.join(a, &.{ repo, relative_root, "project with spaces" });
    defer a.free(project);
    const state_root = try std.fs.path.join(a, &.{ repo, relative_root, "state" });
    defer a.free(state_root);
    const config_path = try std.fs.path.join(a, &.{ repo, relative_root, "loop.json" });
    defer a.free(config_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "loop.json",
        .data = "{\"etiquette\":{\"reminder_every\":2}}",
    });
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");

    const events = struct {
        const Start = struct {
            session_id: []const u8,
            transcript_path: []const u8 = "/tmp/droid-session.jsonl",
            cwd: []const u8,
            permission_mode: []const u8 = "auto-low",
            hook_event_name: []const u8 = "SessionStart",
            source: []const u8,
            previous_session_id: ?[]const u8 = null,
        };
        const Prompt = struct {
            session_id: []const u8,
            transcript_path: []const u8 = "/tmp/droid-session.jsonl",
            cwd: []const u8,
            permission_mode: []const u8 = "auto-low",
            hook_event_name: []const u8 = "UserPromptSubmit",
            message_id: ?[]const u8 = null,
            prompt: []const u8 = "same text every time",
        };
        const Tool = struct {
            session_id: []const u8,
            transcript_path: []const u8 = "/tmp/droid-session.jsonl",
            cwd: []const u8,
            permission_mode: []const u8 = "auto-low",
            hook_event_name: []const u8,
            tool_execution_count: u32 = 2,
            stop_hook_active: bool = false,
            task_name: []const u8 = "task",
        };

        fn start(
            allocator: std.mem.Allocator,
            session_id: []const u8,
            cwd: []const u8,
            source: []const u8,
        ) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, Start{
                .session_id = session_id,
                .cwd = cwd,
                .source = source,
            }, .{});
        }

        fn prompt(
            allocator: std.mem.Allocator,
            session_id: []const u8,
            cwd: []const u8,
            message_id: ?[]const u8,
        ) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, Prompt{
                .session_id = session_id,
                .cwd = cwd,
                .message_id = message_id,
            }, .{});
        }

        fn tool(
            allocator: std.mem.Allocator,
            session_id: []const u8,
            cwd: []const u8,
            name: []const u8,
        ) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, Tool{
                .session_id = session_id,
                .cwd = cwd,
                .hook_event_name = name,
            }, .{});
        }
    };

    const hooks = @import("../src/etiquette/etiquette_hooks.zig");
    const startup = try events.start(a, "session-droid", project, "startup");
    defer a.free(startup);
    var first = try runDroidHook(io, &env, state_root, config_path, startup);
    defer first.deinit();
    try std.testing.expectEqual(ExitCode.ok, first.code);
    var first_json = try std.json.parseFromSlice(std.json.Value, a, first.stdout.written(), .{});
    defer first_json.deinit();
    const first_output = first_json.value.object.get("hookSpecificOutput").?.object;
    try std.testing.expectEqualStrings("SessionStart", first_output.get("hookEventName").?.string);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            first_output.get("additionalContext").?.string,
            "Follow project rules.",
        ) != null,
    );

    const first_prompt = try events.prompt(a, "session-droid", project, "message-1");
    defer a.free(first_prompt);
    var first_prompt_run = try runDroidHook(io, &env, state_root, config_path, first_prompt);
    defer first_prompt_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), first_prompt_run.stdout.written().len);

    const second_prompt = try events.prompt(a, "session-droid", project, "message-2");
    defer a.free(second_prompt);
    var second_prompt_run = try runDroidHook(io, &env, state_root, config_path, second_prompt);
    defer second_prompt_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), second_prompt_run.stdout.written().len);

    const state_path = try hooks.statePathAlloc(
        a,
        state_root,
        hooks.harness_droid,
        "session-droid",
    );
    defer a.free(state_path);
    const before_tool = try std.Io.Dir.cwd().readFileAlloc(io, state_path, a, .limited(16 * 1024));
    defer a.free(before_tool);
    for ([_][]const u8{ "Stop", "PreToolUse", "SubagentStop" }) |name| {
        const tool_event = try events.tool(a, "session-droid", project, name);
        defer a.free(tool_event);
        var tool_run = try runDroidHook(io, &env, state_root, config_path, tool_event);
        defer tool_run.deinit();
        try std.testing.expectEqual(@as(usize, 0), tool_run.stdout.written().len);
        try std.testing.expectEqual(@as(usize, 0), tool_run.stderr.written().len);
    }
    const after_tool = try std.Io.Dir.cwd().readFileAlloc(io, state_path, a, .limited(16 * 1024));
    defer a.free(after_tool);
    try std.testing.expectEqualStrings(before_tool, after_tool);

    const third_prompt = try events.prompt(a, "session-droid", project, "message-3");
    defer a.free(third_prompt);
    var third_prompt_run = try runDroidHook(io, &env, state_root, config_path, third_prompt);
    defer third_prompt_run.deinit();
    try expectHookContext(
        a,
        third_prompt_run.stdout.written(),
        "UserPromptSubmit",
        etiquette.reminder_sentence,
    );

    const replay = try events.prompt(a, "session-droid", project, "message-3");
    defer a.free(replay);
    var replay_run = try runDroidHook(io, &env, state_root, config_path, replay);
    defer replay_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), replay_run.stdout.written().len);

    const compact_event = try events.start(a, "session-droid", project, "compact");
    defer a.free(compact_event);
    var compacted = try runDroidHook(io, &env, state_root, config_path, compact_event);
    defer compacted.deinit();
    try std.testing.expect(compacted.stdout.written().len > 0);
    const before_resume = try std.Io.Dir.cwd().readFileAlloc(
        io,
        state_path,
        a,
        .limited(16 * 1024),
    );
    defer a.free(before_resume);
    const resume_event = try events.start(a, "session-droid", project, "resume");
    defer a.free(resume_event);
    var resumed = try runDroidHook(io, &env, state_root, config_path, resume_event);
    defer resumed.deinit();
    try std.testing.expectEqual(@as(usize, 0), resumed.stdout.written().len);
    const after_resume = try std.Io.Dir.cwd().readFileAlloc(io, state_path, a, .limited(16 * 1024));
    defer a.free(after_resume);
    try std.testing.expectEqualStrings(before_resume, after_resume);

    const fourth_prompt = try events.prompt(a, "session-droid", project, null);
    defer a.free(fourth_prompt);
    var fourth_prompt_run = try runDroidHook(io, &env, state_root, config_path, fourth_prompt);
    defer fourth_prompt_run.deinit();
    try std.testing.expectEqual(@as(usize, 0), fourth_prompt_run.stdout.written().len);

    const fifth_prompt = try events.prompt(a, "session-droid", project, null);
    defer a.free(fifth_prompt);
    var fifth_prompt_run = try runDroidHook(io, &env, state_root, config_path, fifth_prompt);
    defer fifth_prompt_run.deinit();
    try expectHookContext(
        a,
        fifth_prompt_run.stdout.written(),
        "UserPromptSubmit",
        etiquette.reminder_sentence,
    );

    const after_fifth = try std.Io.Dir.cwd().readFileAlloc(io, state_path, a, .limited(16 * 1024));
    defer a.free(after_fifth);
    const stop_after_fifth = try events.tool(a, "session-droid", project, "Stop");
    defer a.free(stop_after_fifth);
    var stopped = try runDroidHook(io, &env, state_root, config_path, stop_after_fifth);
    defer stopped.deinit();
    try std.testing.expectEqual(@as(usize, 0), stopped.stdout.written().len);
    const after_stop = try std.Io.Dir.cwd().readFileAlloc(io, state_path, a, .limited(16 * 1024));
    defer a.free(after_stop);
    try std.testing.expectEqualStrings(after_fifth, after_stop);

    var state = try std.json.parseFromSlice(
        hooks.SessionState,
        a,
        after_stop,
        .{ .allocate = .alloc_always },
    );
    defer state.deinit();
    try std.testing.expectEqual(@as(u32, 5), state.value.submissions);
    try std.testing.expectEqual(@as(u32, 2), state.value.interval);

    var managed_env = std.process.Environ.Map.init(a);
    defer managed_env.deinit();
    try managed_env.put("PATH", "/bin:/usr/bin");
    try managed_env.put("MATCHA_LOOP_ID", "loop-managed");
    const managed_prompt = try events.prompt(a, "session-droid", project, null);
    defer a.free(managed_prompt);
    var managed = try runDroidHook(io, &managed_env, state_root, config_path, managed_prompt);
    defer managed.deinit();
    try std.testing.expectEqual(@as(usize, 0), managed.stdout.written().len);

    const unknown_prompt = try events.prompt(a, "session-unknown", project, null);
    defer a.free(unknown_prompt);
    var unknown = try runDroidHook(io, &env, state_root, config_path, unknown_prompt);
    defer unknown.deinit();
    try std.testing.expectEqual(@as(usize, 0), unknown.stdout.written().len);
    const unknown_path = try hooks.statePathAlloc(
        a,
        state_root,
        hooks.harness_droid,
        "session-unknown",
    );
    defer a.free(unknown_path);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(io, unknown_path, .{}),
    );
}

test "etiquette agy hook delivers startup and user-turn reminders" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project/etiquette");
    try tmp.dir.writeFile(io, .{
        .sub_path = "project/etiquette/10-rules.md",
        .data = "Follow project rules.\n",
    });
    try tmp.dir.createDirPath(io, "empty project");
    try tmp.dir.createDirPath(io, "transcripts");
    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const project = try std.fs.path.join(a, &.{ repo, relative_root, "project" });
    defer a.free(project);
    const empty_project = try std.fs.path.join(a, &.{ repo, relative_root, "empty project" });
    defer a.free(empty_project);
    const transcripts = try std.fs.path.join(a, &.{ repo, relative_root, "transcripts" });
    defer a.free(transcripts);
    const state_root = try std.fs.path.join(a, &.{ repo, relative_root, "state" });
    defer a.free(state_root);
    const config_path = try std.fs.path.join(a, &.{ repo, relative_root, "loop.json" });
    defer a.free(config_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "loop.json",
        .data = "{\"etiquette\":{\"reminder_every\":2}}",
    });
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");

    const fixture = try std.Io.Dir.cwd().readFileAlloc(
        io,
        "test/etiquette/agy_delivery.jsonl",
        a,
        .limited(2 * 1024 * 1024),
    );
    defer a.free(fixture);

    const Expect = struct {
        injectSteps: u32,
        contains: ?[]const u8 = null,
        stateSubmissions: ?u32 = null,
        lastTurnId: ?[]const u8 = null,
    };
    const Step = struct {
        type: []const u8,
        case: ?[]const u8 = null,
        kind: ?[]const u8 = null,
        append: ?[]const u8 = null,
        hook: ?[]const u8 = null,
        expect: ?Expect = null,
    };
    const Case = struct {
        name: []u8,
        transcript: []u8,
        content: std.ArrayList(u8) = .empty,
    };

    var cases = std.StringHashMap(Case).init(a);
    defer {
        var key_iterator = cases.keyIterator();
        while (key_iterator.next()) |key| a.free(key.*);
        var iterator = cases.valueIterator();
        while (iterator.next()) |case| {
            a.free(case.name);
            a.free(case.transcript);
            case.content.deinit(a);
        }
        cases.deinit();
    }

    const hooks = @import("../src/etiquette/etiquette_hooks.zig");
    var saw_meta = false;
    var steps_seen: usize = 0;

    var line_iterator = std.mem.splitScalar(u8, fixture, '\n');
    while (line_iterator.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        var step_arena = std.heap.ArenaAllocator.init(a);
        defer step_arena.deinit();
        const step_allocator = step_arena.allocator();
        var parsed = std.json.parseFromSlice(Step, step_allocator, line, .{
            .ignore_unknown_fields = true,
        }) catch |err| {
            std.debug.panic(
                "invalid agy delivery fixture line ({s}): {s}",
                .{ @errorName(err), line },
            );
        };
        defer parsed.deinit();
        const step = parsed.value;
        if (std.mem.eql(u8, step.type, "meta")) {
            var meta = try std.json.parseFromSlice(std.json.Value, step_allocator, line, .{});
            defer meta.deinit();
            const object = meta.value.object;
            try std.testing.expectEqualStrings("agy-hook-delivery", object.get("fixture").?.string);
            try std.testing.expectEqualStrings("1.5.17", object.get("cliVersion").?.string);
            try std.testing.expectEqual(
                @as(i64, 2),
                object.get("config").?.object.get("reminderEvery").?.integer,
            );
            const envelope = object.get("envelope").?.object;
            try std.testing.expectEqualStrings("injectSteps", envelope.get("top").?.string);
            try std.testing.expectEqualStrings(
                "systemMessage.systemMessage",
                envelope.get("step").?.string,
            );
            try std.testing.expectEqualStrings("{}", envelope.get("neutral").?.string);
            saw_meta = true;
            continue;
        }
        try std.testing.expectEqualStrings("step", step.type);
        steps_seen += 1;
        const case_name = step.case.?;
        const expected = step.expect.?;

        if (!cases.contains(case_name)) {
            const name = try std.fmt.allocPrint(a, "{s}.jsonl", .{case_name});
            errdefer a.free(name);
            const transcript = try std.fs.path.join(a, &.{ transcripts, name });
            errdefer a.free(transcript);
            try cases.put(try a.dupe(u8, case_name), .{ .name = name, .transcript = transcript });
        }
        const case = cases.getPtr(case_name).?;
        if (step.append) |append| {
            try case.content.appendSlice(a, append);
            const relative_transcript = try std.fmt.allocPrint(a, "transcripts/{s}", .{case.name});
            defer a.free(relative_transcript);
            try tmp.dir.writeFile(
                io,
                .{ .sub_path = relative_transcript, .data = case.content.items },
            );
        }

        const wants_empty = std.mem.indexOf(u8, step.hook.?, "{{EMPTY}}") != null;
        const project_value: []const u8 = if (wants_empty) empty_project else project;
        const substituted = try std.mem.replaceOwned(
            u8,
            step_allocator,
            step.hook.?,
            "{{PROJECT}}",
            project_value,
        );
        const hook_bytes = try std.mem.replaceOwned(
            u8,
            step_allocator,
            substituted,
            "{{EMPTY}}",
            empty_project,
        );
        const with_transcript = try std.mem.replaceOwned(
            u8,
            step_allocator,
            hook_bytes,
            "{{TRANSCRIPT}}",
            case.transcript,
        );

        var hook_run = try runAgyHook(
            io,
            &env,
            state_root,
            config_path,
            step.kind.?,
            with_transcript,
        );
        defer hook_run.deinit();
        try std.testing.expectEqual(ExitCode.ok, hook_run.code);
        try std.testing.expectEqual(@as(usize, 0), hook_run.stderr.written().len);

        var output = try std.json.parseFromSlice(std.json.Value, a, hook_run.stdout.written(), .{});
        defer output.deinit();
        try std.testing.expect(output.value == .object);
        if (expected.injectSteps == 0) {
            try std.testing.expectEqualStrings("{}\n", hook_run.stdout.written());
            try std.testing.expect(output.value.object.get("injectSteps") == null);
        } else {
            const steps_value = output.value.object.get("injectSteps") orelse {
                std.debug.panic("step {d} ({s}/{s}) expected {d} injectSteps, got {s}", .{
                    steps_seen,
                    case_name,
                    step.kind.?,
                    expected.injectSteps,
                    hook_run.stdout.written(),
                });
            };
            const steps = steps_value.array;
            try std.testing.expectEqual(@as(usize, expected.injectSteps), steps.items.len);
            var instructions: std.ArrayList(u8) = .empty;
            defer instructions.deinit(a);
            for (steps.items) |inject_step| {
                const message = inject_step.object.get("systemMessage").?.object.get(
                    "systemMessage",
                ).?.string;
                try instructions.appendSlice(a, message);
            }
            if (expected.contains) |needle| {
                try std.testing.expect(std.mem.indexOf(u8, instructions.items, needle) != null);
            }
            if (std.mem.indexOf(u8, instructions.items, etiquette.reminder_sentence) != null) {
                try std.testing.expectEqual(
                    @as(usize, 1),
                    std.mem.count(u8, instructions.items, etiquette.reminder_sentence),
                );
            }
        }

        if (expected.stateSubmissions) |submissions| {
            const conversation = try std.fmt.allocPrint(a, "conversation-{s}", .{case_name});
            defer a.free(conversation);
            const state_path = try hooks.statePathAlloc(
                a,
                state_root,
                hooks.harness_agy,
                conversation,
            );
            defer a.free(state_path);
            const bytes = try std.Io.Dir.cwd().readFileAlloc(
                io,
                state_path,
                a,
                .limited(16 * 1024),
            );
            defer a.free(bytes);
            var state = try std.json.parseFromSlice(
                hooks.SessionState,
                a,
                bytes,
                .{ .allocate = .alloc_always },
            );
            defer state.deinit();
            try std.testing.expectEqual(submissions, state.value.submissions);
            if (expected.lastTurnId) |turn_id| {
                try std.testing.expectEqualStrings(turn_id, state.value.last_turn_id.?);
            }
        }
    }

    try std.testing.expect(saw_meta);
    try std.testing.expect(steps_seen > 0);

    const unrelated_path = try hooks.statePathAlloc(
        a,
        state_root,
        hooks.harness_agy,
        "conversation-unrelated",
    );
    defer a.free(unrelated_path);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(io, unrelated_path, .{}),
    );
}

test "etiquette agy hook stays neutral for a managed child" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project/etiquette");
    try tmp.dir.writeFile(io, .{
        .sub_path = "project/etiquette/10-rules.md",
        .data = "Follow project rules.\n",
    });

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const project = try std.fs.path.join(a, &.{ repo, relative_root, "project" });
    defer a.free(project);
    const state_root = try std.fs.path.join(a, &.{ repo, relative_root, "state" });
    defer a.free(state_root);

    const startup = try std.fmt.allocPrint(a,
        \\{{"conversationId":"conversation-managed","hookEventName":"SessionStart","cwd":"{s}",
        \\"workspacePaths":["{s}"]}}
    , .{ project, project });
    defer a.free(startup);

    var managed_env = std.process.Environ.Map.init(a);
    defer managed_env.deinit();
    try managed_env.put("PATH", "/bin:/usr/bin");
    try managed_env.put("MATCHA_LOOP_ID", "loop-managed");

    var managed = try runAgyHook(io, &managed_env, state_root, null, "session-start", startup);
    defer managed.deinit();
    try std.testing.expectEqual(ExitCode.ok, managed.code);
    try std.testing.expectEqualStrings("{}\n", managed.stdout.written());
    try std.testing.expectEqual(@as(usize, 0), managed.stderr.written().len);

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");
    var direct = try runAgyHook(io, &env, state_root, null, "session-start", startup);
    defer direct.deinit();
    try std.testing.expectEqual(ExitCode.ok, direct.code);
    try std.testing.expect(
        std.mem.indexOf(u8, direct.stdout.written(), "Follow project rules.") != null,
    );

    const hooks = @import("../src/etiquette/etiquette_hooks.zig");
    const managed_path = try hooks.statePathAlloc(
        a,
        state_root,
        hooks.harness_agy,
        "conversation-managed",
    );
    defer a.free(managed_path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, managed_path, a, .limited(16 * 1024));
    defer a.free(bytes);
    var state = try std.json.parseFromSlice(
        hooks.SessionState,
        a,
        bytes,
        .{ .allocate = .alloc_always },
    );
    defer state.deinit();
    try std.testing.expectEqual(@as(u32, 0), state.value.submissions);

    var unknown = try runAgyHook(io, &env, state_root, null, "stop", startup);
    defer unknown.deinit();
    try std.testing.expectEqual(ExitCode.usage, unknown.code);
    try std.testing.expect(
        std.mem.indexOf(u8, unknown.stderr.written(), "Unknown etiquette hook adapter.") != null,
    );

    var malformed = try runAgyHook(io, &env, state_root, null, "pre-invocation", "{");
    defer malformed.deinit();
    try std.testing.expectEqual(ExitCode.ok, malformed.code);
    try std.testing.expectEqualStrings("{}\n", malformed.stdout.written());
    try std.testing.expect(
        std.mem.indexOf(u8, malformed.stderr.written(), "invalid hook event JSON") != null,
    );
}

test "etiquette enable writes codex droid and agy hooks once" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const root = try std.fs.path.join(a, &.{ repo, relative_root });
    defer a.free(root);
    const home = try std.fs.path.join(a, &.{ root, "home" });
    defer a.free(home);
    const xdg = try std.fs.path.join(a, &.{ home, ".config" });
    defer a.free(xdg);
    const codex = try std.fs.path.join(a, &.{ root, "codex home" });
    defer a.free(codex);
    const gemini = try std.fs.path.join(a, &.{ home, ".gemini", "config" });
    defer a.free(gemini);
    const factory = try std.fs.path.join(a, &.{ home, ".factory" });
    defer a.free(factory);
    const codex_hooks = try std.fs.path.join(a, &.{ codex, "hooks.json" });
    defer a.free(codex_hooks);
    const droid_hooks = try std.fs.path.join(a, &.{ factory, "hooks.json" });
    defer a.free(droid_hooks);
    const agy_hooks = try std.fs.path.join(a, &.{ gemini, "hooks.json" });
    defer a.free(agy_hooks);
    const ignore_path = try std.fs.path.join(a, &.{ xdg, "git", "ignore" });
    defer a.free(ignore_path);
    const matcha_exe = try std.fs.path.join(a, &.{ root, "Matcha Tools", "matcha" });
    defer a.free(matcha_exe);
    const expected_codex_command = try etiquette_install.hookCommandAlloc(a, matcha_exe, .codex);
    defer a.free(expected_codex_command);
    const expected_droid_command = try etiquette_install.hookCommandAlloc(a, matcha_exe, .droid);
    defer a.free(expected_droid_command);
    const expected_session_start = try etiquette_install.agyHookCommandAlloc(
        a,
        matcha_exe,
        etiquette_install.agy_session_start_command,
    );
    defer a.free(expected_session_start);
    const expected_pre_invocation = try etiquette_install.agyHookCommandAlloc(
        a,
        matcha_exe,
        etiquette_install.agy_pre_invocation_command,
    );
    defer a.free(expected_pre_invocation);

    try std.Io.Dir.cwd().createDirPath(io, codex);
    try std.Io.Dir.cwd().createDirPath(io, gemini);
    try std.Io.Dir.cwd().createDirPath(io, factory);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(ignore_path).?);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = codex_hooks,
        .data =
        \\{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo codex-user"}]}]}}
        ,
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = droid_hooks,
        .data =
        \\{"Stop":[{"hooks":[{"type":"command","command":"echo droid-user"}]}]}
        ,
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = agy_hooks,
        .data =
        \\{"my-linter":{"PostToolUse":[{"matcher":"run_command","hooks":[{"type":"command",
        \\"command":"./scripts/lint.sh","timeout":10}]}]},"safety-gate":{"enabled":false,
        \\"PreToolUse":[{"hooks":[{"type":"command","command":"./scripts/gate.sh"}]}]}}
        ,
    });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ignore_path, .data = "# keep\n" });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("XDG_CONFIG_HOME", xdg);
    try env.put("CODEX_HOME", codex);
    try env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin");

    var first = try runEnableArgs(io, &env, root, matcha_exe, &.{ "codex", "droid", "agy" });
    defer first.deinit();
    try std.testing.expectEqual(ExitCode.ok, first.code);
    try std.testing.expectEqual(@as(usize, 0), first.stderr.written().len);
    try std.testing.expect(std.mem.indexOf(u8, first.stdout.written(), agy_hooks) != null);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            first.stdout.written(),
            "Review the active hooks with /hooks in agy.",
        ) != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, first.stdout.written(), droid_hooks) != null);

    const ignore_bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        ignore_path,
        a,
        .limited(64 * 1024),
    );
    defer a.free(ignore_bytes);
    try std.testing.expectEqualStrings("# keep\netiquette/\n", ignore_bytes);

    const codex_bytes = try std.Io.Dir.cwd().readFileAlloc(io, codex_hooks, a, .limited(64 * 1024));
    defer a.free(codex_bytes);
    var codex_document = try std.json.parseFromSlice(std.json.Value, a, codex_bytes, .{});
    defer codex_document.deinit();
    const codex_hook_object = codex_document.value.object.get("hooks").?.object;
    try std.testing.expectEqual(
        @as(usize, 1),
        countCommandHandlers(codex_hook_object.get("SessionStart").?, expected_codex_command),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        countCommandHandlers(codex_hook_object.get("UserPromptSubmit").?, expected_codex_command),
    );
    try std.testing.expect(std.mem.indexOf(u8, codex_bytes, "echo codex-user") != null);

    const droid_bytes = try std.Io.Dir.cwd().readFileAlloc(io, droid_hooks, a, .limited(64 * 1024));
    defer a.free(droid_bytes);
    var droid_document = try std.json.parseFromSlice(std.json.Value, a, droid_bytes, .{});
    defer droid_document.deinit();
    const droid_hook_object = droid_document.value.object;
    try std.testing.expectEqual(
        @as(usize, 1),
        countCommandHandlers(droid_hook_object.get("SessionStart").?, expected_droid_command),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        countCommandHandlers(droid_hook_object.get("UserPromptSubmit").?, expected_droid_command),
    );
    try std.testing.expect(std.mem.indexOf(u8, droid_bytes, "echo droid-user") != null);

    const agy_bytes = try std.Io.Dir.cwd().readFileAlloc(io, agy_hooks, a, .limited(64 * 1024));
    defer a.free(agy_bytes);
    var agy_document = try std.json.parseFromSlice(std.json.Value, a, agy_bytes, .{});
    defer agy_document.deinit();
    const groups = agy_document.value.object;
    try std.testing.expect(groups.get("my-linter") != null);
    try std.testing.expect(groups.get("safety-gate") != null);
    try std.testing.expectEqual(false, groups.get("safety-gate").?.object.get("enabled").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, agy_bytes, "./scripts/lint.sh") != null);
    try std.testing.expect(std.mem.indexOf(u8, agy_bytes, "\"timeout\":10") != null);
    const matcha_group = groups.get(etiquette_install.agy_group_name).?.object;
    try std.testing.expectEqual(
        @as(usize, 1),
        countCommandHandlers(matcha_group.get("SessionStart").?, expected_session_start),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        countCommandHandlers(matcha_group.get("PreInvocation").?, expected_pre_invocation),
    );
    for ([_][]const u8{ "SessionStart", "PreInvocation" }) |event_name| {
        const handlers = matcha_group.get(event_name).?.array.items;
        try std.testing.expectEqual(@as(usize, 1), handlers.len);
        try std.testing.expect(handlers[0].object.get("command") != null);
        try std.testing.expect(handlers[0].object.get("hooks") == null);
        try std.testing.expect(handlers[0].object.get("matcher") == null);
    }

    var second = try runEnableArgs(io, &env, root, matcha_exe, &.{ "codex", "droid", "agy" });
    defer second.deinit();
    try std.testing.expectEqual(ExitCode.ok, second.code);
    try std.testing.expectEqual(
        @as(usize, 4),
        std.mem.count(u8, second.stdout.written(), "Unchanged "),
    );
    try std.testing.expectEqual(@as(usize, 0), second.stderr.written().len);
    const droid_second = try std.Io.Dir.cwd().readFileAlloc(
        io,
        droid_hooks,
        a,
        .limited(64 * 1024),
    );
    defer a.free(droid_second);
    try std.testing.expectEqualStrings(droid_bytes, droid_second);
    const agy_second = try std.Io.Dir.cwd().readFileAlloc(io, agy_hooks, a, .limited(64 * 1024));
    defer a.free(agy_second);
    try std.testing.expectEqualStrings(agy_bytes, agy_second);
    const ignore_second = try std.Io.Dir.cwd().readFileAlloc(
        io,
        ignore_path,
        a,
        .limited(64 * 1024),
    );
    defer a.free(ignore_second);
    try std.testing.expectEqualStrings("# keep\netiquette/\n", ignore_second);

    var detected = try runEnableCommand(io, &env, root, matcha_exe, "");
    defer detected.deinit();
    try std.testing.expectEqual(ExitCode.ok, detected.code);
    try std.testing.expectEqual(
        @as(usize, 4),
        std.mem.count(u8, detected.stdout.written(), "Unchanged "),
    );
    try std.testing.expectEqual(@as(usize, 0), detected.stderr.written().len);
    const detected_agy = try std.Io.Dir.cwd().readFileAlloc(io, agy_hooks, a, .limited(64 * 1024));
    defer a.free(detected_agy);
    try std.testing.expectEqualStrings(agy_bytes, detected_agy);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = agy_hooks, .data = "{broken" });
    var malformed = try runEnableArgs(io, &env, root, matcha_exe, &.{"agy"});
    defer malformed.deinit();
    try std.testing.expectEqual(ExitCode.failure, malformed.code);
    try std.testing.expectEqual(@as(usize, 0), malformed.stdout.written().len);
    try std.testing.expect(std.mem.indexOf(u8, malformed.stderr.written(), agy_hooks) != null);
    try std.testing.expect(
        std.mem.indexOf(u8, malformed.stderr.written(), "Invalid agy hooks file") != null,
    );
    const after_malformed = try std.Io.Dir.cwd().readFileAlloc(
        io,
        agy_hooks,
        a,
        .limited(64 * 1024),
    );
    defer a.free(after_malformed);
    try std.testing.expectEqualStrings("{broken", after_malformed);
    const ignore_after = try std.Io.Dir.cwd().readFileAlloc(
        io,
        ignore_path,
        a,
        .limited(64 * 1024),
    );
    defer a.free(ignore_after);
    try std.testing.expectEqualStrings("# keep\netiquette/\n", ignore_after);
}

test "etiquette disable removes hooks and git exclusion" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const root = try std.fs.path.join(a, &.{ repo, relative_root });
    defer a.free(root);
    const home = try std.fs.path.join(a, &.{ root, "home" });
    defer a.free(home);
    const xdg = try std.fs.path.join(a, &.{ home, ".config" });
    defer a.free(xdg);
    const codex = try std.fs.path.join(a, &.{ root, "codex home" });
    defer a.free(codex);
    const factory = try std.fs.path.join(a, &.{ home, ".factory" });
    defer a.free(factory);
    const gemini = try std.fs.path.join(a, &.{ home, ".gemini", "config" });
    defer a.free(gemini);
    const codex_hooks = try std.fs.path.join(a, &.{ codex, "hooks.json" });
    defer a.free(codex_hooks);
    const droid_hooks = try std.fs.path.join(a, &.{ factory, "hooks.json" });
    defer a.free(droid_hooks);
    const agy_hooks = try std.fs.path.join(a, &.{ gemini, "hooks.json" });
    defer a.free(agy_hooks);
    const ignore_path = try std.fs.path.join(a, &.{ xdg, "git", "ignore" });
    defer a.free(ignore_path);
    const matcha_exe = try std.fs.path.join(a, &.{ root, "matcha" });
    defer a.free(matcha_exe);

    try std.Io.Dir.cwd().createDirPath(io, codex);
    try std.Io.Dir.cwd().createDirPath(io, factory);
    try std.Io.Dir.cwd().createDirPath(io, gemini);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(ignore_path).?);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = codex_hooks,
        .data =
        \\{"description":"keep","hooks":{"SessionStart":[{"matcher":"startup",
        \\"hooks":[{"type":"command","command":"echo codex-user"}]}],
        \\"Stop":[{"hooks":[{"type":"command","command":"echo stop"}]}]},"other":{"keep":true}}
        ,
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = droid_hooks,
        .data =
        \\{"SessionStart":[{"matcher":"startup","hooks":[{"type":"command",
        \\"command":"echo hooks-session"}]}],"Stop":[{"hooks":[{"type":"command",
        \\"command":"echo stop"}]}]}
        ,
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = agy_hooks,
        .data =
        \\{"my-linter":{"PostToolUse":[{"matcher":"run_command","hooks":[{"type":"command",
        \\"command":"./scripts/lint.sh","timeout":10}]}]},"safety-gate":{"enabled":false,
        \\"PreToolUse":[{"hooks":[{"type":"command","command":"./scripts/gate.sh"}]}]}}
        ,
    });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ignore_path, .data = "# keep\n" });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("XDG_CONFIG_HOME", xdg);
    try env.put("CODEX_HOME", codex);
    try env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin");

    var absent = try runDisableCommand(io, &env, root, "codex");
    defer absent.deinit();
    try std.testing.expectEqual(ExitCode.ok, absent.code);
    try std.testing.expectEqual(@as(usize, 0), absent.stderr.written().len);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            absent.stdout.written(),
            "Codex hook registration was not present.",
        ) != null,
    );
    const ignore_absent = try std.Io.Dir.cwd().readFileAlloc(
        io,
        ignore_path,
        a,
        .limited(64 * 1024),
    );
    defer a.free(ignore_absent);
    try std.testing.expectEqualStrings("# keep\n", ignore_absent);

    var enabled = try runEnableArgs(io, &env, root, matcha_exe, &.{ "codex", "droid", "agy" });
    defer enabled.deinit();
    try std.testing.expectEqual(ExitCode.ok, enabled.code);
    const ignore_enabled = try std.Io.Dir.cwd().readFileAlloc(
        io,
        ignore_path,
        a,
        .limited(64 * 1024),
    );
    defer a.free(ignore_enabled);
    try std.testing.expectEqualStrings("# keep\netiquette/\n", ignore_enabled);

    var disabled = try runDisableArgs(io, &env, root, &.{ "codex", "droid", "agy" });
    defer disabled.deinit();
    try std.testing.expectEqual(ExitCode.ok, disabled.code);
    try std.testing.expectEqual(@as(usize, 0), disabled.stderr.written().len);
    try std.testing.expectEqual(
        @as(usize, 4),
        std.mem.count(u8, disabled.stdout.written(), "Wrote "),
    );

    const ignore_disabled = try std.Io.Dir.cwd().readFileAlloc(
        io,
        ignore_path,
        a,
        .limited(64 * 1024),
    );
    defer a.free(ignore_disabled);
    try std.testing.expectEqualStrings("# keep\n", ignore_disabled);

    const codex_bytes = try std.Io.Dir.cwd().readFileAlloc(io, codex_hooks, a, .limited(64 * 1024));
    defer a.free(codex_bytes);
    try std.testing.expect(std.mem.indexOf(u8, codex_bytes, "etiquette hook codex") == null);
    try std.testing.expect(std.mem.indexOf(u8, codex_bytes, "echo codex-user") != null);
    try std.testing.expect(std.mem.indexOf(u8, codex_bytes, "echo stop") != null);
    try std.testing.expect(std.mem.indexOf(u8, codex_bytes, "\"description\":\"keep\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, codex_bytes, "\"other\":{\"keep\":true}") != null);

    const droid_bytes = try std.Io.Dir.cwd().readFileAlloc(io, droid_hooks, a, .limited(64 * 1024));
    defer a.free(droid_bytes);
    try std.testing.expect(std.mem.indexOf(u8, droid_bytes, "etiquette hook droid") == null);
    try std.testing.expect(std.mem.indexOf(u8, droid_bytes, "echo hooks-session") != null);
    try std.testing.expect(std.mem.indexOf(u8, droid_bytes, "echo stop") != null);

    const agy_bytes = try std.Io.Dir.cwd().readFileAlloc(io, agy_hooks, a, .limited(64 * 1024));
    defer a.free(agy_bytes);
    try std.testing.expect(std.mem.indexOf(u8, agy_bytes, "etiquette hook agy") == null);
    try std.testing.expect(std.mem.indexOf(u8, agy_bytes, "./scripts/lint.sh") != null);
    try std.testing.expect(std.mem.indexOf(u8, agy_bytes, "./scripts/gate.sh") != null);
    var agy_document = try std.json.parseFromSlice(std.json.Value, a, agy_bytes, .{});
    defer agy_document.deinit();
    try std.testing.expect(agy_document.value.object.get(etiquette_install.agy_group_name) == null);
    try std.testing.expect(agy_document.value.object.get("my-linter") != null);
    try std.testing.expect(agy_document.value.object.get("safety-gate") != null);

    var second = try runDisableArgs(io, &env, root, &.{ "codex", "droid", "agy" });
    defer second.deinit();
    try std.testing.expectEqual(ExitCode.ok, second.code);
    try std.testing.expectEqual(
        @as(usize, 4),
        std.mem.count(u8, second.stdout.written(), "Unchanged "),
    );
    try std.testing.expectEqual(@as(usize, 0), second.stderr.written().len);
}

test "etiquette enable writes codex hooks and git exclusion once" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const root = try std.fs.path.join(a, &.{ repo, relative_root });
    defer a.free(root);
    const home = try std.fs.path.join(a, &.{ root, "home" });
    defer a.free(home);
    const xdg = try std.fs.path.join(a, &.{ home, ".config" });
    defer a.free(xdg);
    const codex = try std.fs.path.join(a, &.{ root, "codex home" });
    defer a.free(codex);
    const hooks_path = try std.fs.path.join(a, &.{ codex, "hooks.json" });
    defer a.free(hooks_path);
    const ignore_path = try std.fs.path.join(a, &.{ xdg, "git", "ignore" });
    defer a.free(ignore_path);
    const matcha_exe = try std.fs.path.join(a, &.{ root, "Matcha Tools", "it's", "matcha" });
    defer a.free(matcha_exe);
    const custom_ignore = try std.fs.path.join(a, &.{ root, "custom ignore file" });
    defer a.free(custom_ignore);
    const expected_command = try etiquette_install.hookCommandAlloc(a, matcha_exe, .codex);
    defer a.free(expected_command);

    try std.Io.Dir.cwd().createDirPath(io, codex);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(ignore_path).?);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = hooks_path,
        .data =
        \\{"description":"keep","hooks":{"SessionStart":[{"matcher":"startup",
        \\"hooks":[{"type":"command","command":"echo user"}]}],"Stop":[{"hooks":[{"type":"command",
        \\"command":"echo stop"}]}]},"other":{"keep":true}}
        ,
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = ignore_path,
        .data = "# keep\n*.tmp",
    });
    try std.Io.Dir.cwd().setFilePermissions(io, ignore_path, @fromBackingInt(0o600), .{});

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("XDG_CONFIG_HOME", xdg);
    try env.put("CODEX_HOME", codex);
    try env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin");

    var first = try runEnableCommand(io, &env, root, matcha_exe, "codex");
    defer first.deinit();
    try std.testing.expectEqual(ExitCode.ok, first.code);
    try std.testing.expect(std.mem.indexOf(u8, first.stdout.written(), "Wrote ") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, first.stdout.written(), "native trust activation") != null,
    );
    try std.testing.expectEqual(@as(usize, 0), first.stderr.written().len);

    const ignore_bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        ignore_path,
        a,
        .limited(64 * 1024),
    );
    defer a.free(ignore_bytes);
    try std.testing.expectEqualStrings("# keep\n*.tmp\netiquette/\n", ignore_bytes);
    const ignore_stat = try std.Io.Dir.cwd().statFile(io, ignore_path, .{});
    try std.testing.expect((@backingInt(ignore_stat.permissions) & 0o777) == 0o600);

    const hooks_bytes = try std.Io.Dir.cwd().readFileAlloc(io, hooks_path, a, .limited(64 * 1024));
    defer a.free(hooks_bytes);
    var document = try std.json.parseFromSlice(std.json.Value, a, hooks_bytes, .{});
    defer document.deinit();
    try std.testing.expect(std.mem.indexOf(u8, hooks_bytes, "\"description\":\"keep\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, hooks_bytes, "echo user") != null);
    try std.testing.expect(std.mem.indexOf(u8, hooks_bytes, "echo stop") != null);
    try std.testing.expect(std.mem.indexOf(u8, hooks_bytes, "\"other\":{\"keep\":true}") != null);
    const hooks = document.value.object.get("hooks").?.object;
    try std.testing.expectEqual(
        @as(usize, 1),
        countCommandHandlers(hooks.get("SessionStart").?, expected_command),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        countCommandHandlers(hooks.get("UserPromptSubmit").?, expected_command),
    );

    var second = try runEnableCommand(io, &env, root, matcha_exe, "codex");
    defer second.deinit();
    try std.testing.expectEqual(ExitCode.ok, second.code);
    try std.testing.expectEqual(
        @as(usize, 2),
        std.mem.count(u8, second.stdout.written(), "Unchanged "),
    );
    try std.testing.expectEqual(@as(usize, 0), second.stderr.written().len);
    const second_hooks = try std.Io.Dir.cwd().readFileAlloc(io, hooks_path, a, .limited(64 * 1024));
    defer a.free(second_hooks);
    var second_document = try std.json.parseFromSlice(std.json.Value, a, second_hooks, .{});
    defer second_document.deinit();
    const second_hooks_object = second_document.value.object.get("hooks").?.object;
    try std.testing.expectEqual(
        @as(usize, 1),
        countCommandHandlers(second_hooks_object.get("SessionStart").?, expected_command),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        countCommandHandlers(second_hooks_object.get("UserPromptSubmit").?, expected_command),
    );

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = custom_ignore, .data = "# custom" });
    var config_result = try gitRun(
        a,
        io,
        &env,
        root,
        &.{ "git", "config", "--global", "core.excludesFile", custom_ignore },
    );
    defer a.free(config_result.stdout);
    defer a.free(config_result.stderr);
    try std.testing.expect(config_result.term.success());

    var custom = try runEnableCommand(io, &env, root, matcha_exe, "codex");
    defer custom.deinit();
    try std.testing.expectEqual(ExitCode.ok, custom.code);
    const custom_bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        custom_ignore,
        a,
        .limited(64 * 1024),
    );
    defer a.free(custom_bytes);
    try std.testing.expectEqualStrings("# custom\netiquette/\n", custom_bytes);
    const xdg_after_custom = try std.Io.Dir.cwd().readFileAlloc(
        io,
        ignore_path,
        a,
        .limited(64 * 1024),
    );
    defer a.free(xdg_after_custom);
    try std.testing.expectEqualStrings("# keep\n*.tmp\netiquette/\n", xdg_after_custom);

    const git_repo = try std.fs.path.join(a, &.{ root, "repo" });
    defer a.free(git_repo);
    const git_etiquette = try std.fs.path.join(a, &.{ git_repo, "etiquette" });
    defer a.free(git_etiquette);
    try std.Io.Dir.cwd().createDirPath(io, git_etiquette);
    const tracked_path = try std.fs.path.join(a, &.{ git_repo, "etiquette", "style.md" });
    defer a.free(tracked_path);
    const project_ignore = try std.fs.path.join(a, &.{ git_repo, ".gitignore" });
    defer a.free(project_ignore);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tracked_path, .data = "rules\n" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = project_ignore, .data = "project-only\n" });

    var init_result = try gitRun(a, io, &env, git_repo, &.{ "git", "init", "-q" });
    defer a.free(init_result.stdout);
    defer a.free(init_result.stderr);
    try std.testing.expect(init_result.term.success());

    var ignored = try gitRun(
        a,
        io,
        &env,
        git_repo,
        &.{ "git", "check-ignore", "-v", "etiquette/style.md" },
    );
    defer a.free(ignored.stdout);
    defer a.free(ignored.stderr);
    try std.testing.expect(ignored.term.success());
    try std.testing.expect(std.mem.indexOf(u8, ignored.stdout, custom_ignore) != null);

    var add_result = try gitRun(
        a,
        io,
        &env,
        git_repo,
        &.{ "git", "add", "-f", "etiquette/style.md" },
    );
    defer a.free(add_result.stdout);
    defer a.free(add_result.stderr);
    try std.testing.expect(add_result.term.success());
    var tracked_before = try gitRun(
        a,
        io,
        &env,
        git_repo,
        &.{ "git", "ls-files", "--stage", "etiquette/style.md" },
    );
    defer a.free(tracked_before.stdout);
    defer a.free(tracked_before.stderr);
    try std.testing.expect(tracked_before.term.success());
    try std.testing.expect(tracked_before.stdout.len > 0);

    var after_tracked = try runEnableCommand(io, &env, root, matcha_exe, "codex");
    defer after_tracked.deinit();
    try std.testing.expectEqual(ExitCode.ok, after_tracked.code);
    var tracked_after = try gitRun(
        a,
        io,
        &env,
        git_repo,
        &.{ "git", "ls-files", "--stage", "etiquette/style.md" },
    );
    defer a.free(tracked_after.stdout);
    defer a.free(tracked_after.stderr);
    try std.testing.expect(tracked_after.term.success());
    try std.testing.expectEqualStrings(tracked_before.stdout, tracked_after.stdout);

    var tracked_ignored = try gitRun(
        a,
        io,
        &env,
        git_repo,
        &.{ "git", "check-ignore", "-v", "etiquette/style.md" },
    );
    defer a.free(tracked_ignored.stdout);
    defer a.free(tracked_ignored.stderr);
    try std.testing.expect(!tracked_ignored.term.success());
    const project_ignore_after = try std.Io.Dir.cwd().readFileAlloc(
        io,
        project_ignore,
        a,
        .limited(64 * 1024),
    );
    defer a.free(project_ignore_after);
    try std.testing.expectEqualStrings("project-only\n", project_ignore_after);
}

test "etiquette enable writes droid hooks and preserves effective handlers" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const root = try std.fs.path.join(a, &.{ repo, relative_root });
    defer a.free(root);
    const home = try std.fs.path.join(a, &.{ root, "home" });
    defer a.free(home);
    const xdg = try std.fs.path.join(a, &.{ home, ".config" });
    defer a.free(xdg);
    const codex = try std.fs.path.join(a, &.{ root, "codex home" });
    defer a.free(codex);
    const factory = try std.fs.path.join(a, &.{ home, ".factory" });
    defer a.free(factory);
    const codex_hooks = try std.fs.path.join(a, &.{ codex, "hooks.json" });
    defer a.free(codex_hooks);
    const droid_hooks = try std.fs.path.join(a, &.{ factory, "hooks.json" });
    defer a.free(droid_hooks);
    const droid_settings = try std.fs.path.join(a, &.{ factory, "settings.json" });
    defer a.free(droid_settings);
    const droid_legacy = try std.fs.path.join(a, &.{ factory, "hooks", "hooks.json" });
    defer a.free(droid_legacy);
    const ignore_path = try std.fs.path.join(a, &.{ xdg, "git", "ignore" });
    defer a.free(ignore_path);
    const matcha_exe = try std.fs.path.join(a, &.{ root, "Matcha Tools", "matcha" });
    defer a.free(matcha_exe);
    const expected_codex_command = try etiquette_install.hookCommandAlloc(a, matcha_exe, .codex);
    defer a.free(expected_codex_command);
    const expected_droid_command = try etiquette_install.hookCommandAlloc(a, matcha_exe, .droid);
    defer a.free(expected_droid_command);

    try std.Io.Dir.cwd().createDirPath(io, codex);
    try std.Io.Dir.cwd().createDirPath(io, factory);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(ignore_path).?);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = codex_hooks,
        .data =
        \\{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo codex-user"}]}]}}
        ,
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = droid_hooks,
        .data =
        \\{"SessionStart":[{"matcher":"startup","hooks":[{"type":"command",
        \\"command":"echo hooks-session"}]}],"Stop":[{"hooks":[{"type":"command",
        \\"command":"echo stop"}]}]}
        ,
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = droid_settings,
        .data =
        \\{"theme":"keep","hooks":{"SessionStart":[{"hooks":[{"type":"command",
        \\"command":"echo shadowed-session"}]}],"UserPromptSubmit":[{"matcher":"ignored",
        \\"hooks":[{"type":"command","command":"echo settings-prompt","timeout":30}]}]}}
        ,
    });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ignore_path, .data = "# keep" });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("XDG_CONFIG_HOME", xdg);
    try env.put("CODEX_HOME", codex);
    try env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin");

    var codex_install = try runEnableCommand(io, &env, root, matcha_exe, "codex");
    defer codex_install.deinit();
    try std.testing.expectEqual(ExitCode.ok, codex_install.code);
    const codex_before = try std.Io.Dir.cwd().readFileAlloc(
        io,
        codex_hooks,
        a,
        .limited(64 * 1024),
    );
    defer a.free(codex_before);

    var first = try runEnableCommand(io, &env, root, matcha_exe, "droid");
    defer first.deinit();
    try std.testing.expectEqual(ExitCode.ok, first.code);
    try std.testing.expect(std.mem.indexOf(u8, first.stdout.written(), "Wrote ") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, first.stdout.written(), "Droid reloads user hooks") != null,
    );
    try std.testing.expectEqual(@as(usize, 0), first.stderr.written().len);

    const codex_after = try std.Io.Dir.cwd().readFileAlloc(io, codex_hooks, a, .limited(64 * 1024));
    defer a.free(codex_after);
    try std.testing.expectEqualStrings(codex_before, codex_after);

    const ignore_before = try std.Io.Dir.cwd().readFileAlloc(
        io,
        ignore_path,
        a,
        .limited(64 * 1024),
    );
    defer a.free(ignore_before);
    try std.testing.expectEqualStrings("# keep\netiquette/\n", ignore_before);

    const settings_before = try std.Io.Dir.cwd().readFileAlloc(
        io,
        droid_settings,
        a,
        .limited(64 * 1024),
    );
    defer a.free(settings_before);
    const hooks_bytes = try std.Io.Dir.cwd().readFileAlloc(io, droid_hooks, a, .limited(64 * 1024));
    defer a.free(hooks_bytes);
    var document = try std.json.parseFromSlice(std.json.Value, a, hooks_bytes, .{});
    defer document.deinit();
    try std.testing.expect(document.value.object.get("SessionStart") != null);
    try std.testing.expect(document.value.object.get("UserPromptSubmit") != null);
    try std.testing.expect(document.value.object.get("Stop") != null);
    try std.testing.expectEqual(
        @as(usize, 1),
        countCommandHandlers(document.value.object.get("SessionStart").?, expected_droid_command),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        countCommandHandlers(
            document.value.object.get("UserPromptSubmit").?,
            expected_droid_command,
        ),
    );
    try std.testing.expect(std.mem.indexOf(u8, hooks_bytes, "echo hooks-session") != null);
    try std.testing.expect(std.mem.indexOf(u8, hooks_bytes, "echo settings-prompt") != null);
    try std.testing.expect(std.mem.indexOf(u8, hooks_bytes, "\"timeout\":30") != null);
    try std.testing.expect(std.mem.indexOf(u8, hooks_bytes, "echo stop") != null);
    try std.testing.expect(std.mem.indexOf(u8, hooks_bytes, "echo shadowed-session") == null);
    const settings_after = try std.Io.Dir.cwd().readFileAlloc(
        io,
        droid_settings,
        a,
        .limited(64 * 1024),
    );
    defer a.free(settings_after);
    try std.testing.expectEqualStrings(settings_before, settings_after);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().statFile(io, droid_legacy, .{}),
    );

    var second = try runEnableCommand(io, &env, root, matcha_exe, "droid");
    defer second.deinit();
    try std.testing.expectEqual(ExitCode.ok, second.code);
    try std.testing.expectEqual(
        @as(usize, 2),
        std.mem.count(u8, second.stdout.written(), "Unchanged "),
    );
    try std.testing.expectEqual(@as(usize, 0), second.stderr.written().len);
    const hooks_second = try std.Io.Dir.cwd().readFileAlloc(
        io,
        droid_hooks,
        a,
        .limited(64 * 1024),
    );
    defer a.free(hooks_second);
    try std.testing.expectEqualStrings(hooks_bytes, hooks_second);
    try std.testing.expectEqual(
        @as(usize, 1),
        countCommandHandlers(document.value.object.get("SessionStart").?, expected_droid_command),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        countCommandHandlers(
            document.value.object.get("UserPromptSubmit").?,
            expected_droid_command,
        ),
    );

    var no_name = try runEnableCommand(io, &env, root, matcha_exe, "");
    defer no_name.deinit();
    try std.testing.expectEqual(ExitCode.ok, no_name.code);
    try std.testing.expectEqual(
        @as(usize, 3),
        std.mem.count(u8, no_name.stdout.written(), "Unchanged "),
    );
    try std.testing.expectEqual(@as(usize, 0), no_name.stderr.written().len);
}

test "etiquette enable rejects malformed droid hooks before writes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const root = try std.fs.path.join(a, &.{ repo, relative_root });
    defer a.free(root);
    const home = try std.fs.path.join(a, &.{ root, "home" });
    defer a.free(home);
    const xdg = try std.fs.path.join(a, &.{ home, ".config" });
    defer a.free(xdg);
    const factory = try std.fs.path.join(a, &.{ home, ".factory" });
    defer a.free(factory);
    const droid_hooks = try std.fs.path.join(a, &.{ factory, "hooks.json" });
    defer a.free(droid_hooks);
    const ignore_path = try std.fs.path.join(a, &.{ xdg, "git", "ignore" });
    defer a.free(ignore_path);

    try std.Io.Dir.cwd().createDirPath(io, factory);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(ignore_path).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = droid_hooks, .data = "{broken" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ignore_path, .data = "# keep\n" });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("XDG_CONFIG_HOME", xdg);
    try env.put("PATH", "/usr/bin:/bin");

    var malformed = try runEnableCommand(io, &env, root, "/tmp/matcha", "droid");
    defer malformed.deinit();
    try std.testing.expectEqual(ExitCode.failure, malformed.code);
    try std.testing.expectEqual(@as(usize, 0), malformed.stdout.written().len);
    try std.testing.expect(std.mem.indexOf(u8, malformed.stderr.written(), droid_hooks) != null);
    try std.testing.expect(
        std.mem.indexOf(u8, malformed.stderr.written(), "Invalid Droid hooks file") != null,
    );
    const after_malformed = try std.Io.Dir.cwd().readFileAlloc(
        io,
        droid_hooks,
        a,
        .limited(64 * 1024),
    );
    defer a.free(after_malformed);
    try std.testing.expectEqualStrings("{broken", after_malformed);
    const ignore_after = try std.Io.Dir.cwd().readFileAlloc(
        io,
        ignore_path,
        a,
        .limited(64 * 1024),
    );
    defer a.free(ignore_after);
    try std.testing.expectEqualStrings("# keep\n", ignore_after);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = droid_hooks, .data = "{}" });
    var repaired = try runEnableCommand(io, &env, root, "/tmp/matcha", "droid");
    defer repaired.deinit();
    try std.testing.expectEqual(ExitCode.ok, repaired.code);
    const repaired_ignore = try std.Io.Dir.cwd().readFileAlloc(
        io,
        ignore_path,
        a,
        .limited(64 * 1024),
    );
    defer a.free(repaired_ignore);
    try std.testing.expectEqualStrings("# keep\netiquette/\n", repaired_ignore);
    const repaired_hooks = try std.Io.Dir.cwd().readFileAlloc(
        io,
        droid_hooks,
        a,
        .limited(64 * 1024),
    );
    defer a.free(repaired_hooks);
    var document = try std.json.parseFromSlice(std.json.Value, a, repaired_hooks, .{});
    defer document.deinit();
    const command = try etiquette_install.hookCommandAlloc(a, "/tmp/matcha", .droid);
    defer a.free(command);
    try std.testing.expectEqual(
        @as(usize, 1),
        countCommandHandlers(document.value.object.get("SessionStart").?, command),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        countCommandHandlers(document.value.object.get("UserPromptSubmit").?, command),
    );
}

test "etiquette enable rejects malformed hooks and unknown harness before writes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const root = try std.fs.path.join(a, &.{ repo, relative_root });
    defer a.free(root);
    const home = try std.fs.path.join(a, &.{ root, "home" });
    defer a.free(home);
    const xdg = try std.fs.path.join(a, &.{ home, ".config" });
    defer a.free(xdg);
    const codex = try std.fs.path.join(a, &.{ root, "codex home" });
    defer a.free(codex);
    const hooks_path = try std.fs.path.join(a, &.{ codex, "hooks.json" });
    defer a.free(hooks_path);
    const ignore_path = try std.fs.path.join(a, &.{ xdg, "git", "ignore" });
    defer a.free(ignore_path);

    try std.Io.Dir.cwd().createDirPath(io, codex);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(ignore_path).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = hooks_path, .data = "{broken" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ignore_path, .data = "# keep\n" });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("XDG_CONFIG_HOME", xdg);
    try env.put("CODEX_HOME", codex);
    try env.put("PATH", "/usr/bin:/bin");

    var help = try runEnableCommand(io, &env, root, "/tmp/matcha", "--help");
    defer help.deinit();
    try std.testing.expectEqual(ExitCode.ok, help.code);
    try std.testing.expect(
        std.mem.indexOf(u8, help.stdout.written(), "enable [codex|droid|agy]") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, help.stdout.written(), "disable [codex|droid|agy]") != null,
    );

    var malformed = try runEnableCommand(io, &env, root, "/tmp/matcha", "codex");
    defer malformed.deinit();
    try std.testing.expectEqual(ExitCode.failure, malformed.code);
    try std.testing.expectEqual(@as(usize, 0), malformed.stdout.written().len);
    try std.testing.expect(std.mem.indexOf(u8, malformed.stderr.written(), hooks_path) != null);
    try std.testing.expect(
        std.mem.indexOf(u8, malformed.stderr.written(), "Invalid Codex hooks file") != null,
    );
    const after_malformed_hooks = try std.Io.Dir.cwd().readFileAlloc(
        io,
        hooks_path,
        a,
        .limited(64 * 1024),
    );
    defer a.free(after_malformed_hooks);
    try std.testing.expectEqualStrings("{broken", after_malformed_hooks);
    const after_malformed_ignore = try std.Io.Dir.cwd().readFileAlloc(
        io,
        ignore_path,
        a,
        .limited(64 * 1024),
    );
    defer a.free(after_malformed_ignore);
    try std.testing.expectEqualStrings("# keep\n", after_malformed_ignore);

    var unknown = try runEnableCommand(io, &env, root, "/tmp/matcha", "cursor");
    defer unknown.deinit();
    try std.testing.expectEqual(ExitCode.usage, unknown.code);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            unknown.stderr.written(),
            "Unknown etiquette enable harness: cursor",
        ) != null,
    );
    const after_unknown_ignore = try std.Io.Dir.cwd().readFileAlloc(
        io,
        ignore_path,
        a,
        .limited(64 * 1024),
    );
    defer a.free(after_unknown_ignore);
    try std.testing.expectEqualStrings("# keep\n", after_unknown_ignore);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = hooks_path, .data = "{}" });
    var repaired = try runEnableCommand(io, &env, root, "/tmp/matcha", "codex");
    defer repaired.deinit();
    try std.testing.expectEqual(ExitCode.ok, repaired.code);
    try std.testing.expect(
        std.mem.indexOf(u8, repaired.stdout.written(), "native trust activation") != null,
    );
    const repaired_ignore = try std.Io.Dir.cwd().readFileAlloc(
        io,
        ignore_path,
        a,
        .limited(64 * 1024),
    );
    defer a.free(repaired_ignore);
    try std.testing.expectEqualStrings("# keep\netiquette/\n", repaired_ignore);

    var no_name = try runEnableCommand(io, &env, root, "/tmp/matcha", "");
    defer no_name.deinit();
    try std.testing.expectEqual(ExitCode.ok, no_name.code);
    try std.testing.expectEqual(
        @as(usize, 2),
        std.mem.count(u8, no_name.stdout.written(), "Unchanged "),
    );
}

test "loop resume CLI reports a missing ID without an internal error" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store_root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer allocator.free(store_root);
    var stdout_buffer: [2048]u8 = undefined;
    var stderr_buffer: [2048]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);
    const code = try runArgsWithLoopStoreRoot(
        std.testing.allocator,
        &.{ "loop", "resume", "6722c1a0-ffff" },
        std.testing.io,
        &stdout,
        &stderr,
        store_root,
    );
    try std.testing.expectEqual(ExitCode.failure, code);
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Loop not found:") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, stderr_buffer[0..stderr.end], "Internal error:") == null,
    );
}

test "configured CLI captures winning prompt and saved settings" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const project = try std.fmt.allocPrint(a, "{s}/selected.json", .{root});
    defer a.free(project);
    try tmp.dir.writeFile(
        std.testing.io,
        .{
            .sub_path = "selected.json",
            .data = "{\"schema_version\":1,\"loop\":{\"backend\":\"droid\"," ++
                "\"backend_bin\":\"./custom worker\",\"model\":\"captured-model\"," ++
                "\"max_turns\":7,\"prompt_file\":\"task.md\",\"verify_enabled\":false," ++
                "\"yolo\":true,\"output_mode\":\"quiet\"}}",
        },
    );
    const file_prompt = "  first page\n\nsecond page\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "task.md", .data = file_prompt });
    var store = try loop_store.Store.init(a, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const cwd = try std.process.currentPathAlloc(std.testing.io, a);
    defer a.free(cwd);
    const cases = [_]struct { args: []const []const u8, stdin: []const u8, expected: []const u8 }{
        .{ .args = &.{}, .stdin = " \n", .expected = file_prompt },
        .{
            .args = &.{ "explicit", "--max-turns", "5" },
            .stdin = "ignored pipe",
            .expected = "explicit",
        },
        .{ .args = &.{}, .stdin = "  pipe\nmultiline\n", .expected = "  pipe\nmultiline\n" },
    };
    for (cases, 0..) |case, index| {
        if (index == 1) try tmp.dir.deleteFile(std.testing.io, "task.md");
        var fake = ResumeCliFake{ .allocator = a, .store = &store };
        defer fake.deinit();
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var err: std.Io.Writer.Allocating = .init(a);
        defer err.deinit();
        const code = try runLoopCommandWithInputs(
            std.testing.allocator,
            std.testing.io,
            case.args,
            &out.writer,
            &err.writer,
            root,
            &env,
            fake.runner(),
            .{ .project_path = project, .stdin_bytes = case.stdin },
        );
        try std.testing.expectEqual(ExitCode.ok, code);
        const id = (try store.resolveLatestLoopId(
            std.testing.allocator,
        )).?;
        defer a.free(id);
        const ids = try store.listLoopIds(
            std.testing.allocator,
        );
        defer {
            for (ids) |v| a.free(v);
            a.free(ids);
        }
        var found = false;
        for (ids) |candidate| {
            var state = try store.loadState(std.testing.allocator, candidate);
            defer state.deinit();
            if (!std.mem.eql(u8, state.value.objective, case.expected)) continue;
            found = true;
            try std.testing.expectEqualStrings(cwd, state.value.cwd);
            try std.testing.expectEqualStrings("captured-model", state.value.model.?);
            const expected_binary = try loop_config.resolveExecutablePath(
                a,
                std.testing.io,
                root,
                "./custom worker",
            );
            defer a.free(expected_binary);
            try std.testing.expectEqualStrings(expected_binary, state.value.backend_bin.?);
            try std.testing.expectEqual(loop_options.BackendKind.droid, state.value.backend);
            try std.testing.expectEqual(
                @as(u32, if (index == 1) 5 else 7),
                state.value.max_turns.?,
            );
            try std.testing.expectEqual(loop_store.LoopStatus.complete, state.value.status);
        }
        try std.testing.expect(found);
    }
}

test "CLI verifier overrides reach separate roles and survive callback writes" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const project = try std.fs.path.join(a, &.{ root, "absent.json" });
    defer a.free(project);
    var store = try loop_store.Store.init(a, std.testing.io, root);
    defer store.deinit(std.testing.allocator);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("FIXTURE_ENV", "shared");
    var fake = TwoRoleCliFake{ .store = &store };
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    var diagnostic: std.Io.Writer.Allocating = .init(a);
    defer diagnostic.deinit();
    const result = try runLoopCommandWithInputs(
        std.testing.allocator,
        std.testing.io,
        &.{
            "task",
            "--backend-bin=/worker executable",
            "--model=worker-model",
            "--verifier=agy",
            "--verifier-model=verifier-model",
            "--verifier-bin=/verifier executable",
            "--verifier-arg=--verifier-only",
            "--json",
            "--",
            "--worker-only",
        },
        &output.writer,
        &diagnostic.writer,
        root,
        &env,
        fake.runner(),
        .{ .project_path = project },
    );
    try std.testing.expectEqual(ExitCode.ok, result);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    const id = (try store.resolveLatestLoopId(
        std.testing.allocator,
    )).?;
    defer a.free(id);
    var state = try store.loadState(std.testing.allocator, id);
    defer state.deinit();
    try std.testing.expectEqualStrings("verifier-model", state.value.verifier_options.model.?);
    try std.testing.expect(state.value.verifier_options.model_explicit);
    try std.testing.expectEqualStrings(
        "/verifier executable",
        state.value.verifier_options.backend_bin.?,
    );
    try std.testing.expectEqualStrings("--verifier-only", state.value.verifier_options.args[0]);
    try std.testing.expectEqualStrings("--worker-only", state.value.extra_args[0]);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "verifier-model") != null);
}

test "unavailable verifier fails real preflight before any worker or durable loop" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const project = try std.fs.path.join(a, &.{ root, "absent.json" });
    defer a.free(project);
    const worker = try loop_config.resolveExecutablePath(a, io, root, "./worker");
    defer a.free(worker);
    const file = try tmp.dir.createFile(io, "worker", .{ .permissions = .executable_file });
    try file.writeStreamingAll(io, "#!/bin/sh\nexit 88\n");
    file.close(io);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    var diagnostic: std.Io.Writer.Allocating = .init(a);
    defer diagnostic.deinit();
    const result = try runLoopCommandWithInputs(
        std.testing.allocator,
        io,
        &.{ "task", "--backend-bin", worker, "--verifier-bin=/no/such/verifier" },
        &output.writer,
        &diagnostic.writer,
        root,
        &env,
        null,
        .{ .project_path = project },
    );
    try std.testing.expectEqual(ExitCode.failure, result);
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.written(), "/no/such/verifier") != null);
    var store = try loop_store.Store.init(a, io, root);
    defer store.deinit(std.testing.allocator);
    const ids = try store.listLoopIds(
        std.testing.allocator,
    );
    defer {
        for (ids) |id| a.free(id);
        a.free(ids);
    }
    try std.testing.expectEqual(@as(usize, 0), ids.len);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "turn.started") == null);
}

test "CLI resume sandbox replaces saved yolo without reloading config" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    var store = try loop_store.Store.init(a, io, root);
    defer store.deinit(std.testing.allocator);
    const cwd = try std.process.currentPathAlloc(io, a);
    defer a.free(cwd);
    const initial: loop_store.LoopState = .{
        .id = "sandbox-0001",
        .status = .paused,
        .backend = .codex,
        .yolo = true,
        .verify_enabled = false,
        .cwd = cwd,
        .objective = "saved objective",
        .started_at_ms = 1,
        .updated_at_ms = 1,
    };
    try store.createLoop(std.testing.allocator, initial);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var fake = ResumeCliFake{ .allocator = a, .store = &store };
    defer fake.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var diagnostic: std.Io.Writer.Allocating = .init(a);
    defer diagnostic.deinit();
    const code = try runArgsRuntime(
        std.testing.allocator,
        &.{ "loop", "resume", initial.id, "--sandbox=workspace-write" },
        io,
        &out.writer,
        &diagnostic.writer,
        root,
        &env,
        fake.runner(),
    );
    try std.testing.expectEqual(ExitCode.ok, code);
    var saved = try store.loadState(std.testing.allocator, initial.id);
    defer saved.deinit();
    try std.testing.expect(!saved.value.yolo);
    try std.testing.expectEqual(
        loop_options.SandboxPolicy.@"workspace-write",
        saved.value.sandbox.?,
    );
    try std.testing.expectEqualStrings(initial.objective, saved.value.objective);
}

test "CLI rejects unsupported enabled verifier policy before worker but permits disabled verifier" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |disabled| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        defer a.free(root);
        const project = try std.fs.path.join(a, &.{ root, "project.json" });
        defer a.free(project);
        try tmp.dir.writeFile(
            io,
            .{
                .sub_path = "project.json",
                .data = "{\"schema_version\":1,\"loop\":{\"verifier\":{\"backend\":\"agy\"}}}",
            },
        );
        var store = try loop_store.Store.init(a, io, root);
        defer store.deinit(std.testing.allocator);
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        var fake = ResumeCliFake{ .allocator = a, .store = &store };
        defer fake.deinit();
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        var diagnostic: std.Io.Writer.Allocating = .init(a);
        defer diagnostic.deinit();
        const args: []const []const u8 = if (disabled) &.{
            "task",
            "--sandbox=workspace-write",
            "--no-verify",
        } else &.{ "task", "--sandbox=workspace-write" };
        const code = try runLoopCommandWithInputs(
            std.testing.allocator,
            io,
            args,
            &out.writer,
            &diagnostic.writer,
            root,
            &env,
            fake.runner(),
            .{ .project_path = project },
        );
        try std.testing.expectEqual(if (disabled) ExitCode.ok else ExitCode.failure, code);
        try std.testing.expectEqual(disabled, fake.prompt != null);
        if (!disabled) {
            const ids = try store.listLoopIds(
                std.testing.allocator,
            );
            defer {
                for (ids) |id| a.free(id);
                a.free(ids);
            }
            try std.testing.expectEqual(@as(usize, 0), ids.len);
            try std.testing.expect(std.mem.indexOf(u8, diagnostic.written(), "agy") != null);
        }
    }
}

test "interactive loop config saves backend model turns and interval" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "loop.json",
        .data =
        \\{"backend":"codex","model":"keep-model","max_turns":5,"verifier":"droid",
        \\"token_budget":500,"etiquette":{"reminder_every":4}}
        ,
    });
    const config_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/loop.json", .{tmp.sub_path});
    defer a.free(config_path);

    const editor = struct {
        fn run(
            _: ?*anyopaque,
            form: *subject.loop_form.FormState,
            _: ?subject.TuiSave,
            _: ?*anyopaque,
        ) !subject.loop_form.FormAction {
            try std.testing.expectEqual(.defaults_only, form.mode);
            try std.testing.expectEqualStrings("keep-model", form.run.model.?);
            form.run.max_turns = 7;
            form.run.etiquette_reminder_every = 2;
            form.run.turn_timeout_seconds = 20;
            form.run.context_mode = .fresh;
            return .save_defaults;
        }
    };
    var stdout_buffer: [4096]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr_buffer: [4096]u8 = undefined;
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try runLoopConfigWith(
        std.testing.allocator,
        io,
        &stdout,
        &stderr,
        .{ .runFn = editor.run },
        config_path,
    );
    try std.testing.expectEqual(ExitCode.ok, code);
    try std.testing.expect(
        std.mem.indexOf(u8, stdout_buffer[0..stdout.end], "Saved matcha loop defaults to ") != null,
    );

    const bytes = try tmp.dir.readFileAlloc(io, "loop.json", a, .limited(64 * 1024));
    defer a.free(bytes);
    var document = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer document.deinit();
    const object = document.value.object;
    try std.testing.expectEqualStrings("codex", object.get("backend").?.string);
    try std.testing.expectEqualStrings("keep-model", object.get("model").?.string);
    try std.testing.expectEqual(@as(i64, 7), object.get("max_turns").?.integer);
    try std.testing.expectEqualStrings(
        "droid",
        object.get("verifier").?.object.get("backend").?.string,
    );
    try std.testing.expectEqual(@as(i64, 500), object.get("token_budget").?.integer);
    try std.testing.expectEqual(@as(i64, 20), object.get("turn_timeout_seconds").?.integer);
    try std.testing.expectEqualStrings("fresh", object.get("context_mode").?.string);
    try std.testing.expectEqual(
        @as(i64, 2),
        object.get("etiquette").?.object.get("reminder_every").?.integer,
    );
}

test "etiquette agy CLI replays the 1.5.17 observation fixture" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "transcripts");
    try tmp.dir.createDirPath(io, "project/etiquette");
    try tmp.dir.createDirPath(io, "other/etiquette");
    try tmp.dir.writeFile(io, .{
        .sub_path = "project/etiquette/10-rules.md",
        .data = "Follow project rules.\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "other/etiquette/10-rules.md",
        .data = "Follow other rules.\n",
    });

    const repo = try std.process.currentPathAlloc(io, a);
    defer a.free(repo[0 .. repo.len + 1]);
    const relative_root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(relative_root);
    const transcripts = try std.fs.path.join(a, &.{ repo, relative_root, "transcripts" });
    defer a.free(transcripts);
    const state_root = try std.fs.path.join(a, &.{ repo, relative_root, "state" });
    defer a.free(state_root);
    const project = try std.fs.path.join(a, &.{ repo, relative_root, "project" });
    defer a.free(project);
    const other_project = try std.fs.path.join(a, &.{ repo, relative_root, "other" });
    defer a.free(other_project);
    const config_path = try std.fs.path.join(a, &.{ repo, relative_root, "loop.json" });
    defer a.free(config_path);
    try tmp.dir.writeFile(io, .{
        .sub_path = "loop.json",
        .data = "{\"etiquette\":{\"reminder_every\":2}}",
    });
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");

    const fixture = try std.Io.Dir.cwd().readFileAlloc(
        io,
        "test/etiquette/agy.jsonl",
        a,
        .limited(2 * 1024 * 1024),
    );
    defer a.free(fixture);

    const Expect = struct {
        newSubmissions: ?u32 = null,
        totalSubmissions: ?u32 = null,
    };
    const Step = struct {
        type: []const u8,
        case: ?[]const u8 = null,
        hook: ?[]const u8 = null,
        append: ?[]const u8 = null,
        deleteTranscript: bool = false,
        expect: ?Expect = null,
    };
    const CaseContent = struct {
        name: []u8,
        path: []u8,
        bytes: std.ArrayList(u8) = .empty,
    };

    var cases = std.StringHashMap(CaseContent).init(a);
    defer {
        var key_iterator = cases.keyIterator();
        while (key_iterator.next()) |key| a.free(key.*);
        var iterator = cases.valueIterator();
        while (iterator.next()) |case| {
            a.free(case.name);
            a.free(case.path);
            case.bytes.deinit(a);
        }
        cases.deinit();
    }
    var started = std.StringHashMap(void).init(a);
    defer {
        var key_iterator = started.keyIterator();
        while (key_iterator.next()) |key| a.free(key.*);
        started.deinit();
    }

    const hooks = @import("../src/etiquette/etiquette_hooks.zig");
    var saw_meta = false;
    var processed_steps: usize = 0;

    var line_iterator = std.mem.splitScalar(u8, fixture, '\n');
    while (line_iterator.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        var step_arena = std.heap.ArenaAllocator.init(a);
        defer step_arena.deinit();
        const step_allocator = step_arena.allocator();
        var parsed = std.json.parseFromSlice(Step, step_allocator, line, .{
            .ignore_unknown_fields = true,
        }) catch |err| {
            std.debug.panic("invalid agy fixture line ({s}): {s}", .{ @errorName(err), line });
        };
        defer parsed.deinit();
        const step = parsed.value;
        if (std.mem.eql(u8, step.type, "meta")) {
            var meta = try std.json.parseFromSlice(std.json.Value, step_allocator, line, .{});
            defer meta.deinit();
            const object = meta.value.object;
            try std.testing.expectEqualStrings("agy-hooks", object.get("fixture").?.string);
            try std.testing.expectEqualStrings("1.5.17", object.get("cliVersion").?.string);
            saw_meta = true;
            continue;
        }
        try std.testing.expectEqualStrings("step", step.type);
        const case_name = step.case.?;

        if (!cases.contains(case_name)) {
            const name = try std.fmt.allocPrint(a, "{s}.jsonl", .{case_name});
            errdefer a.free(name);
            const transcript_path = try std.fs.path.join(a, &.{ transcripts, name });
            errdefer a.free(transcript_path);
            try cases.put(try a.dupe(u8, case_name), .{ .name = name, .path = transcript_path });
        }
        const case = cases.getPtr(case_name).?;
        if (step.append) |append| {
            try case.bytes.appendSlice(a, append);
            const relative = try std.fmt.allocPrint(a, "transcripts/{s}", .{case.name});
            defer a.free(relative);
            try tmp.dir.writeFile(io, .{ .sub_path = relative, .data = case.bytes.items });
        }
        if (step.deleteTranscript) {
            const relative = try std.fmt.allocPrint(a, "transcripts/{s}", .{case.name});
            defer a.free(relative);
            tmp.dir.deleteFile(io, relative) catch {};
        }

        var event = try std.json.parseFromSlice(std.json.Value, step_allocator, step.hook.?, .{});
        defer event.deinit();
        const event_object = event.value.object;
        const event_name = event_object.get("hookEventName").?.string;
        const conversation = event_object.get("conversationId").?.string;
        const workspaces = event_object.get("workspacePaths").?.array.items;
        const kind: ?[]const u8 = if (std.mem.eql(u8, event_name, "SessionStart"))
            "session-start"
        else if (std.mem.eql(u8, event_name, "PreInvocation"))
            "pre-invocation"
        else
            null;
        if (kind == null) continue;

        const with_transcript = try std.mem.replaceOwned(
            u8,
            step_allocator,
            step.hook.?,
            "{{TRANSCRIPT}}",
            case.path,
        );
        const with_project = try std.mem.replaceOwned(
            u8,
            step_allocator,
            with_transcript,
            "/work/project",
            project,
        );
        const payload = try std.mem.replaceOwned(
            u8,
            step_allocator,
            with_project,
            "/work/other",
            other_project,
        );
        var hook_run = try runAgyHook(io, &env, state_root, config_path, kind.?, payload);
        defer hook_run.deinit();
        try std.testing.expectEqual(ExitCode.ok, hook_run.code);
        if (std.mem.eql(u8, kind.?, "session-start") and workspaces.len != 1) {
            try std.testing.expect(
                std.mem.indexOf(
                    u8,
                    hook_run.stderr.written(),
                    "cannot verify a single workspace",
                ) != null,
            );
        } else {
            try std.testing.expectEqual(@as(usize, 0), hook_run.stderr.written().len);
        }
        processed_steps += 1;

        const activated = std.mem.eql(u8, kind.?, "session-start") and workspaces.len == 1;
        if (activated) {
            try started.put(try a.dupe(u8, case_name), {});
        }
        const expected = step.expect orelse Expect{};
        const expected_inject: usize = if (std.mem.eql(u8, kind.?, "session-start"))
            (if (activated) 1 else 0)
        else blk: {
            const new = expected.newSubmissions orelse 0;
            const total = expected.totalSubmissions orelse 0;
            const has_state = started.contains(case_name);
            break :blk if (has_state and new > 0 and total >= 3 and total % 2 == 1) 1 else 0;
        };

        var output = try std.json.parseFromSlice(std.json.Value, a, hook_run.stdout.written(), .{});
        defer output.deinit();
        if (expected_inject == 0) {
            try std.testing.expectEqualStrings("{}\n", hook_run.stdout.written());
        } else {
            const steps_value = output.value.object.get("injectSteps") orelse {
                std.debug.panic(
                    "expected inject for case {s} kind {s} new={?} total={?}, got {s}",
                    .{
                        case_name,
                        kind.?,
                        expected.newSubmissions,
                        expected.totalSubmissions,
                        hook_run.stdout.written(),
                    },
                );
            };
            const steps = steps_value.array.items;
            try std.testing.expectEqual(@as(usize, 1), steps.len);
            const message = steps[0].object.get("systemMessage").?.object.get(
                "systemMessage",
            ).?.string;
            if (std.mem.eql(u8, kind.?, "session-start")) {
                try std.testing.expect(
                    std.mem.indexOf(u8, message, "Follow all project etiquette below") != null,
                );
            } else {
                try std.testing.expectEqualStrings(etiquette.reminder_sentence, message);
            }
        }

        if (started.contains(case_name)) {
            const state_path = try hooks.statePathAlloc(
                a,
                state_root,
                hooks.harness_agy,
                conversation,
            );
            defer a.free(state_path);
            const bytes = try std.Io.Dir.cwd().readFileAlloc(
                io,
                state_path,
                a,
                .limited(16 * 1024),
            );
            defer a.free(bytes);
            var state = try std.json.parseFromSlice(
                hooks.SessionState,
                a,
                bytes,
                .{ .allocate = .alloc_always },
            );
            defer state.deinit();
            if (std.mem.eql(u8, kind.?, "pre-invocation")) {
                try std.testing.expectEqual(
                    expected.totalSubmissions orelse 0,
                    state.value.submissions,
                );
            }
        }
    }

    try std.testing.expect(saw_meta);
    try std.testing.expect(processed_steps >= 8);
}

const FakeDirectoryAcquirer = struct {
    interactive: bool,
    line: ?[]const u8 = null,
    end_of_file: bool = false,
    read_line_called: bool = false,

    fn isInteractiveImpl(context: *anyopaque) bool {
        const self: *FakeDirectoryAcquirer = @ptrCast(@alignCast(context));
        return self.interactive;
    }

    fn readLineImpl(context: *anyopaque, allocator: std.mem.Allocator) DirectoryAcquireResult {
        const self: *FakeDirectoryAcquirer = @ptrCast(@alignCast(context));
        self.read_line_called = true;
        const path_error: DirectoryAcquireResult = .{ .err = .{ .path_error = "" } };
        if (self.end_of_file) return .{ .err = .{ .missing_value = "directory" } };
        if (self.line) |line| return .{ .ok = allocator.dupe(u8, line) catch return path_error };
        return .{ .err = .{ .missing_value = "directory" } };
    }

    fn acquirer(self: *FakeDirectoryAcquirer) DirectoryAcquirer {
        return .{
            .context = @ptrCast(self),
            .isInteractiveFn = FakeDirectoryAcquirer.isInteractiveImpl,
            .readLineFn = FakeDirectoryAcquirer.readLineImpl,
        };
    }

    fn readLineCalled(self: *FakeDirectoryAcquirer) bool {
        return self.read_line_called;
    }

    fn deinit(self: *FakeDirectoryAcquirer, allocator: std.mem.Allocator) void {
        if (self.line) |line| allocator.free(line);
    }
};

pub fn nonInteractiveAcquirer() FakeDirectoryAcquirer {
    return .{ .interactive = false };
}

pub fn interactiveAcquirer(_: std.mem.Allocator) FakeDirectoryAcquirer {
    return .{ .interactive = true };
}

pub const FakeServerRunner = struct {
    last_options: ?serve_options.ServeOptions = null,
    last_stdout: ?*std.Io.Writer = null,
    last_stderr: ?*std.Io.Writer = null,
    exit_code: ExitCode = .ok,

    fn run(
        context: *anyopaque,
        io: std.Io,
        options: serve_options.ServeOptions,
        stdout: *std.Io.Writer,
        stderr: *std.Io.Writer,
    ) anyerror!ExitCode {
        _ = io;
        const self: *FakeServerRunner = @ptrCast(@alignCast(context));
        self.last_options = options;
        self.last_stdout = stdout;
        self.last_stderr = stderr;
        return self.exit_code;
    }

    fn runner(self: *FakeServerRunner) ServerRunner {
        return .{
            .context = @ptrCast(self),
            .runFn = FakeServerRunner.run,
        };
    }
};

pub fn expectRenderOptions(result: RenderOptionsResult) RenderOptions {
    return switch (result) {
        .ok => |options| options,
        .err => unreachable,
    };
}

pub fn expectMissingValue(expected_flag: []const u8, result: RenderOptionsResult) !void {
    switch (result) {
        .ok => return error.ExpectedError,
        .err => |cli_error| switch (cli_error) {
            .missing_value => |flag| {
                try std.testing.expectEqualStrings(expected_flag, flag);
                return;
            },
            .unknown_option => return error.WrongError,
            else => return error.WrongError,
        },
    }
}

pub fn expectUnknownOption(expected_option: []const u8, result: RenderOptionsResult) !void {
    switch (result) {
        .ok => return error.ExpectedError,
        .err => |cli_error| switch (cli_error) {
            .missing_value => return error.WrongError,
            .unknown_option => |option| {
                try std.testing.expectEqualStrings(expected_option, option);
                return;
            },
            else => return error.WrongError,
        },
    }
}

pub const ResumeCliFake = struct {
    allocator: std.mem.Allocator,
    store: *loop_store.Store,
    prompt: ?[]u8 = null,
    resumed: bool = false,

    fn runner(self: *ResumeCliFake) loop_backend.BackendRunner {
        return .{ .context = @ptrCast(self), .runTurnFn = ResumeCliFake.runTurn };
    }

    fn deinit(self: *ResumeCliFake) void {
        if (self.prompt) |value| self.allocator.free(value);
    }

    fn runTurn(
        context: *anyopaque,
        request: loop_backend.TurnRequest,
    ) anyerror!loop_backend.TurnExecutionResult {
        const self: *ResumeCliFake = @ptrCast(@alignCast(context));
        self.prompt = try self.allocator.dupe(u8, request.prompt);
        for (request.argv) |arg| if (std.mem.eql(u8, arg, "resume")) {
            self.resumed = true;
        };
        var loaded = try self.store.loadState(std.testing.allocator, request.loop_id);
        defer loaded.deinit();
        var state = loaded.value;
        state.status = .complete;
        state.completion_summary = "CLI fake completed.";
        try std.testing.expectEqualStrings(
            state.backend_bin orelse @tagName(state.backend),
            request.argv[0],
        );
        try self.store.saveState(std.testing.allocator, state);
        return .{
            .allocator = self.allocator,
            .exit_code = 0,
            .session_id = try self.allocator.dupe(u8, "saved-session"),
            .tokens_used = 1,
            .last_assistant_text = try self.allocator.dupe(u8, "complete"),
            .stderr_tail = try self.allocator.dupe(u8, ""),
            .was_interrupted = false,
        };
    }
};

const HookRun = struct {
    code: ExitCode,
    stdout: std.Io.Writer.Allocating,
    stderr: std.Io.Writer.Allocating,

    fn deinit(self: *HookRun) void {
        self.stdout.deinit();
        self.stderr.deinit();
    }
};

pub fn expectHookContext(
    allocator: std.mem.Allocator,
    stdout: []const u8,
    event_name: []const u8,
    expected_context: []const u8,
) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, stdout, .{});
    defer parsed.deinit();
    const output = parsed.value.object.get("hookSpecificOutput").?.object;
    try std.testing.expectEqualStrings(event_name, output.get("hookEventName").?.string);
    try std.testing.expectEqualStrings(expected_context, output.get("additionalContext").?.string);
}

pub fn runCodexHook(
    io: std.Io,
    environment: *const std.process.Environ.Map,
    state_root: []const u8,
    config_path: ?[]const u8,
    input: []const u8,
) !HookRun {
    const argv = [_][]const u8{ "etiquette", "hook", "codex" };
    return runHookArgs(&argv, io, environment, state_root, config_path, input);
}

pub fn runDroidHook(
    io: std.Io,
    environment: *const std.process.Environ.Map,
    state_root: []const u8,
    config_path: ?[]const u8,
    input: []const u8,
) !HookRun {
    const argv = [_][]const u8{ "etiquette", "hook", "droid" };
    return runHookArgs(&argv, io, environment, state_root, config_path, input);
}

pub fn runAgyHook(
    io: std.Io,
    environment: *const std.process.Environ.Map,
    state_root: []const u8,
    config_path: ?[]const u8,
    kind: []const u8,
    input: []const u8,
) !HookRun {
    const argv = [_][]const u8{ "etiquette", "hook", "agy", kind };
    return runHookArgs(&argv, io, environment, state_root, config_path, input);
}

fn runHookArgs(
    argv: []const []const u8,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    state_root: []const u8,
    config_path: ?[]const u8,
    input: []const u8,
) !HookRun {
    var stdout: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer stderr.deinit();
    const code = try runArgsRuntimeWithInputs(
        std.testing.allocator,
        argv,
        io,
        &stdout.writer,
        &stderr.writer,
        null,
        environment,
        null,
        .{
            .stdin_bytes = input,
            .etiquette_state_root = state_root,
            .etiquette_config_path = config_path,
        },
    );
    return .{ .code = code, .stdout = stdout, .stderr = stderr };
}

pub fn runEnableCommand(
    io: std.Io,
    environment: *const std.process.Environ.Map,
    root: []const u8,
    matcha_exe: []const u8,
    args: []const u8,
) !HookRun {
    const names: []const []const u8 = if (args.len == 0) &.{} else &.{args};
    return runEnableArgs(io, environment, root, matcha_exe, names);
}

pub fn runDisableCommand(
    io: std.Io,
    environment: *const std.process.Environ.Map,
    root: []const u8,
    args: []const u8,
) !HookRun {
    const names: []const []const u8 = if (args.len == 0) &.{} else &.{args};
    return runDisableArgs(io, environment, root, names);
}

pub fn runDisableArgs(
    io: std.Io,
    environment: *const std.process.Environ.Map,
    root: []const u8,
    names: []const []const u8,
) !HookRun {
    return runEtiquetteActionArgs(io, environment, root, "", "disable", names);
}

pub fn runEnableArgs(
    io: std.Io,
    environment: *const std.process.Environ.Map,
    root: []const u8,
    matcha_exe: []const u8,
    names: []const []const u8,
) !HookRun {
    return runEtiquetteActionArgs(io, environment, root, matcha_exe, "enable", names);
}

fn runEtiquetteActionArgs(
    io: std.Io,
    environment: *const std.process.Environ.Map,
    root: []const u8,
    matcha_exe: []const u8,
    action: []const u8,
    names: []const []const u8,
) !HookRun {
    var argv: [8][]const u8 = undefined;
    argv[0] = "etiquette";
    argv[1] = action;
    @memcpy(argv[2..][0..names.len], names);
    var stdout: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer stderr.deinit();
    const code = try runArgsRuntimeWithInputs(
        std.testing.allocator,
        argv[0 .. 2 + names.len],
        io,
        &stdout.writer,
        &stderr.writer,
        null,
        environment,
        null,
        .{
            .install_matcha_exe = matcha_exe,
            .install_cwd = root,
        },
    );
    return .{ .code = code, .stdout = stdout, .stderr = stderr };
}

pub fn gitRun(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    cwd: []const u8,
    argv: []const []const u8,
) !std.process.RunResult {
    return std.process.run(allocator, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = environment,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
}

pub fn countCommandHandlers(event: std.json.Value, command: []const u8) usize {
    if (event != .array) return 0;
    var count: usize = 0;
    for (event.array.items) |entry| {
        if (entry != .object) continue;
        if (entry.object.get("command")) |value| {
            if (value == .string and std.mem.eql(u8, value.string, command)) count += 1;
        }
        const handlers = entry.object.get("hooks") orelse continue;
        if (handlers != .array) continue;
        for (handlers.array.items) |handler| {
            if (handler != .object) continue;
            const handler_command = handler.object.get("command") orelse continue;
            if (handler_command == .string and std.mem.eql(u8, handler_command.string, command)) {
                count += 1;
            }
        }
    }
    return count;
}

pub const TwoRoleCliFake = struct {
    store: *loop_store.Store,
    calls: usize = 0,
    fn runner(self: *TwoRoleCliFake) loop_backend.BackendRunner {
        return .{ .context = self, .runTurnFn = runTurn };
    }
    fn runTurn(
        context: *anyopaque,
        request: loop_backend.TurnRequest,
    ) !loop_backend.TurnExecutionResult {
        const self: *TwoRoleCliFake = @ptrCast(@alignCast(context));
        var state = try self.store.loadState(request.allocator, request.loop_id);
        defer state.deinit();
        const verifying = self.calls == 1;
        try std.testing.expectEqualStrings(
            request.loop_id,
            request.environ_map.get("MATCHA_LOOP_ID").?,
        );
        try std.testing.expectEqualStrings("shared", request.environ_map.get("FIXTURE_ENV").?);
        try std.testing.expectEqualStrings(
            if (verifying) "/verifier executable" else "/worker executable",
            request.argv[0],
        );
        var found_worker = false;
        var found_verifier = false;
        var found_model = false;
        const model_name = if (verifying) "verifier-model" else "worker-model";
        for (request.argv) |arg| {
            if (std.mem.eql(u8, arg, "--worker-only")) found_worker = true;
            if (std.mem.eql(u8, arg, "--verifier-only")) found_verifier = true;
            if (std.mem.eql(u8, arg, model_name)) found_model = true;
        }
        try std.testing.expect(found_model);
        try std.testing.expectEqual(!verifying, found_worker);
        try std.testing.expectEqual(verifying, found_verifier);
        if (verifying) {
            try std.testing.expect(request.on_session_id == null);
            try std.testing.expectEqual(
                ExitCode.ok,
                try verifyLoop(
                    request.allocator,
                    self.store,
                    request.loop_id,
                    .{ .passed = true },
                    request.diagnostics.?,
                    request.diagnostics.?,
                ),
            );
        } else {
            try std.testing.expectEqual(
                ExitCode.ok,
                try updateLoop(
                    request.allocator,
                    self.store,
                    request.loop_id,
                    .{ .status = .complete, .summary = "ready" },
                    request.diagnostics.?,
                    request.diagnostics.?,
                ),
            );
        }
        self.calls += 1;
        return .{
            .allocator = request.allocator,
            .exit_code = 0,
            .session_id = try request.allocator.dupe(u8, "worker-session"),
            .tokens_used = 1,
            .last_assistant_text = null,
            .stderr_tail = try request.allocator.dupe(u8, ""),
            .was_interrupted = false,
        };
    }
};

test "loop CLI startup form saves defaults and launches with inline prompt" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    const user = try std.fs.path.join(a, &.{ root, "loop.json" });
    defer a.free(user);
    const project = try std.fs.path.join(a, &.{ root, ".matcha.json" });
    defer a.free(project);
    try tmp.dir.writeFile(io, .{
        .sub_path = ".matcha.json",
        .data = "{\"schema_version\":1,\"loop\":{\"model\":\"project-model\"," ++
            "\"env_files\":[\"fixture.env\"]}}",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "fixture.env", .data = "FILE_ONLY=from-file\n" });
    var store = try loop_store.Store.init(a, io, root);
    defer store.deinit(a);
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var fake: ResumeCliFake = .{ .allocator = a, .store = &store };
    defer fake.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var diagnostic: std.Io.Writer.Allocating = .init(a);
    defer diagnostic.deinit();

    const editor = struct {
        fn run(
            _: ?*anyopaque,
            form: *subject.loop_form.FormState,
            save: ?subject.TuiSave,
            save_context: ?*anyopaque,
        ) !subject.loop_form.FormAction {
            try std.testing.expectEqual(.launch, form.mode);
            try std.testing.expect(form.overrides.model);
            try std.testing.expectEqualStrings("cli-model", form.run.model.?);
            try std.testing.expectEqualStrings("", form.run.prompt);
            try std.testing.expectEqual(@as(usize, 1), form.run.env_files.len);
            try std.testing.expectEqual(@as(usize, 0), form.run.env.len);
            form.run.model = "saved-model";
            try save.?(save_context, form.run);
            form.run.model = "run-model";
            form.run.env_files = &.{};
            form.run.prompt = "inline objective";
            return .start;
        }
    };
    const result = try runLoopCommandWithInputs(
        a,
        io,
        &.{ "--model=cli-model", "--no-verify" },
        &out.writer,
        &diagnostic.writer,
        root,
        &env,
        fake.runner(),
        .{ .project_path = project, .user_path = user, .tui_runner = .{ .runFn = editor.run } },
    );
    try std.testing.expectEqual(ExitCode.ok, result);
    const id = (try store.resolveLatestLoopId(a)).?;
    defer a.free(id);
    var state = try store.loadState(a, id);
    defer state.deinit();
    try std.testing.expectEqualStrings("inline objective", state.value.objective);
    try std.testing.expectEqualStrings("run-model", state.value.model.?);
    try std.testing.expectEqual(@as(usize, 0), state.value.env.len);
    var defaults = try loop_config.loadAtPath(a, io, user);
    defer defaults.deinit();
    try std.testing.expectEqualStrings("saved-model", defaults.value.model.?);
    try std.testing.expectEqual(@as(usize, 1), defaults.value.env_files.len);
    try std.testing.expectEqual(@as(usize, 0), defaults.value.env.len);

    const base: loop_options.RunOptions = .{ .backend = .codex, .prompt = "" };
    try std.testing.expect(subject.shouldOpenStartupTui(base, base, true));
    try std.testing.expect(!subject.shouldOpenStartupTui(base, base, false));
    var skip = base;
    skip.skip_tui = true;
    try std.testing.expect(!subject.shouldOpenStartupTui(skip, base, true));
    for ([_]loop_options.OutputMode{ .quiet, .json }) |mode| {
        var effective = base;
        effective.output_mode = mode;
        try std.testing.expect(!subject.shouldOpenStartupTui(base, effective, true));
    }
}

test "loop resume CLI configure opens saved settings and persists edits" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(root);
    var store = try loop_store.Store.init(a, io, root);
    defer store.deinit(a);
    const cwd = try std.process.currentPathAlloc(io, a);
    defer a.free(cwd);
    const initial: loop_store.LoopState = .{
        .id = "configure-0001",
        .status = .paused,
        .backend = .codex,
        .model = "saved-model",
        .verify_enabled = true,
        .verifier_backend = .droid,
        .verifier_options = .{ .model = "old-verifier-model", .model_explicit = true },
        .cwd = cwd,
        .objective = "saved objective",
        .started_at_ms = 1,
        .updated_at_ms = 1,
    };
    try store.createLoop(a, initial);
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    var fake: ResumeCliFake = .{ .allocator = a, .store = &store };
    defer fake.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var diagnostic: std.Io.Writer.Allocating = .init(a);
    defer diagnostic.deinit();

    const editor = struct {
        fn run(
            _: ?*anyopaque,
            form: *subject.loop_form.FormState,
            save: ?subject.TuiSave,
            _: ?*anyopaque,
        ) !subject.loop_form.FormAction {
            try std.testing.expectEqual(.@"resume", form.mode);
            try std.testing.expectEqualStrings("cli-model", form.run.model.?);
            try std.testing.expect(save == null);
            form.run.model = "edited-model";
            form.run.context_mode = .fresh;
            form.run.verifier = null;
            form.run.verifier_options.model = null;
            form.run.verifier_options.model_explicit = false;
            form.run.turn_timeout_seconds = 17;
            return .start;
        }
    };
    const result = try runLoopCommandWithInputs(
        a,
        io,
        &.{ "resume", initial.id, "-i", "--model=cli-model" },
        &out.writer,
        &diagnostic.writer,
        root,
        &env,
        fake.runner(),
        .{ .project_path = "absent.json", .tui_runner = .{ .runFn = editor.run } },
    );
    try std.testing.expectEqual(ExitCode.ok, result);
    var state = try store.loadState(a, initial.id);
    defer state.deinit();
    try std.testing.expectEqualStrings("edited-model", state.value.model.?);
    try std.testing.expectEqual(.fresh, state.value.context_mode);
    try std.testing.expect(state.value.verifier_backend == null);
    try std.testing.expect(state.value.verifier_options.model == null);
    try std.testing.expect(!state.value.verifier_options.model_explicit);
    try std.testing.expectEqual(@as(?u64, 17), state.value.turn_timeout_seconds);
}
