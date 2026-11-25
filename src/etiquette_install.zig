const std = @import("std");
const builtin = @import("builtin");

const path = @import("path.zig");

/// Bound native configuration and global ignore files so a malformed file
/// cannot make installation allocate without limit.
pub const max_file_bytes: usize = 256 * 1024;
pub const ignore_pattern = "etiquette/";
pub const codex_session_start = "SessionStart";
pub const codex_user_prompt_submit = "UserPromptSubmit";

pub const Target = enum {
    codex,

    pub fn name(self: Target) []const u8 {
        return @tagName(self);
    }
};

pub fn targetFromName(name: []const u8) ?Target {
    if (std.mem.eql(u8, name, Target.codex.name())) return .codex;
    return null;
}

pub const InstallInputs = struct {
    environment: *const std.process.Environ.Map,
    /// Tests and launchers can pin the Matcha executable that native hooks call.
    matcha_exe_path: ?[]const u8 = null,
    /// Relative paths are resolved against this directory. Git also resolves a
    /// relative core.excludesFile against it.
    cwd: ?[]const u8 = null,
    /// Tests can replace the Git program without changing the process PATH.
    git_program: []const u8 = "git",
};

const FileState = enum {
    written,
    unchanged,
};

const PreparedFile = struct {
    path: []const u8,
    existing: []const u8,
    desired: []const u8,
};

const PreparedCodex = struct {
    path: []const u8,
    existing: []const u8,
    desired: []const u8,
};

/// Install the supported direct-session target(s). All names are validated by
/// the caller before this function is entered, and every target file is read
/// and validated before the first write.
pub fn install(
    allocator: std.mem.Allocator,
    io: std.Io,
    inputs: InstallInputs,
    targets: []const Target,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    if (targets.len == 0) return;

    const cwd = resolveCwdAlloc(allocator, io, inputs.cwd) catch |err| {
        try stderr.print("Cannot resolve install working directory: {s}\n", .{@errorName(err)});
        return err;
    };
    defer allocator.free(cwd);

    const matcha_exe = resolveMatchaExeAlloc(allocator, io, inputs, cwd) catch |err| {
        try stderr.print("Cannot resolve Matcha executable: {s}\n", .{@errorName(err)});
        return err;
    };
    defer allocator.free(matcha_exe);

    const ignore_file = try resolveGitIgnoreFileAlloc(allocator, io, inputs, cwd, stderr);
    defer allocator.free(ignore_file);

    var codex_prepared: ?PreparedCodex = null;
    defer if (codex_prepared) |prepared| {
        allocator.free(prepared.path);
        allocator.free(prepared.existing);
        allocator.free(prepared.desired);
    };

    for (targets) |target| {
        switch (target) {
            .codex => {
                if (codex_prepared != null) continue;
                const hook_command = try hookCommandAlloc(allocator, matcha_exe, target);
                defer allocator.free(hook_command);
                const hooks_path = codexHooksPathAlloc(allocator, inputs.environment, cwd) catch |err| {
                    try stderr.print("Cannot resolve Codex hooks path: {s}\n", .{@errorName(err)});
                    return err;
                };
                errdefer allocator.free(hooks_path);
                const hooks_existing = readOptionalFileAlloc(allocator, io, hooks_path, stderr) catch |err| switch (err) {
                    error.FileNotFound => try allocator.dupe(u8, "{}"),
                    else => return err,
                };
                errdefer allocator.free(hooks_existing);
                const hooks_desired = try mergeCodexHooksAlloc(allocator, hooks_existing, hook_command, hooks_path, stderr);
                codex_prepared = .{
                    .path = hooks_path,
                    .existing = hooks_existing,
                    .desired = hooks_desired,
                };
            },
        }
    }

    const ignore_existing = readOptionalFileAlloc(allocator, io, ignore_file, stderr) catch |err| switch (err) {
        error.FileNotFound => try allocator.dupe(u8, ""),
        else => return err,
    };
    defer allocator.free(ignore_existing);
    const ignore_desired = try appendIgnorePatternAlloc(allocator, ignore_existing);
    defer allocator.free(ignore_desired);

    const ignore_state = try writePreparedFile(
        allocator,
        io,
        .{
            .path = ignore_file,
            .existing = ignore_existing,
            .desired = ignore_desired,
        },
        stderr,
    );
    try stdout.print("{s} {s}\n", .{ stateLabel(ignore_state), ignore_file });

    if (codex_prepared) |prepared| {
        const hooks_state = try writePreparedFile(
            allocator,
            io,
            .{
                .path = prepared.path,
                .existing = prepared.existing,
                .desired = prepared.desired,
            },
            stderr,
        );
        try stdout.print("{s} {s}\n", .{ stateLabel(hooks_state), prepared.path });
        if (hooks_state == .written) {
            try stdout.writeAll(
                "Codex native trust activation is still required. Open /hooks in Codex to review and trust the Matcha hooks.\n",
            );
        } else {
            try stdout.writeAll(
                "Codex hook registration was already present. Native trust activation still uses /hooks in Codex.\n",
            );
        }
    }
}

fn stateLabel(state: FileState) []const u8 {
    return switch (state) {
        .written => "Wrote",
        .unchanged => "Unchanged",
    };
}

/// Resolve installed, supported harnesses. Codex is considered installed when
/// CODEX_HOME is explicit, ~/.codex exists, or a codex executable is on PATH.
pub fn installedTargetsAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
) ![]Target {
    var targets: std.ArrayList(Target) = .empty;
    errdefer targets.deinit(allocator);
    if (try codexInstalled(allocator, io, environment)) {
        try targets.append(allocator, .codex);
    }
    return targets.toOwnedSlice(allocator);
}

fn codexInstalled(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
) !bool {
    if (nonEmpty(environment.get("CODEX_HOME"))) return true;

    if (try homeFromEnvironment(allocator, environment)) |home| {
        defer allocator.free(home);
        const codex_home = try std.fs.path.join(allocator, &.{ home, ".codex" });
        defer allocator.free(codex_home);
        const stat = std.Io.Dir.cwd().statFile(io, codex_home, .{}) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (stat) |value| {
            if (value.kind == .file or value.kind == .directory) return true;
        }
    }

    const search_path = environment.get("PATH") orelse return false;
    var dirs = std.mem.splitScalar(u8, search_path, std.fs.path.delimiter);
    while (dirs.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = try std.fs.path.join(allocator, &.{ dir, "codex" });
        defer allocator.free(candidate);
        const stat = std.Io.Dir.cwd().statFile(io, candidate, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        if (stat.kind == .file) {
            if (builtin.os.tag == .windows or (@backingInt(stat.permissions) & 0o111) != 0) return true;
        }
    }
    return false;
}

pub fn hookCommandAlloc(
    allocator: std.mem.Allocator,
    matcha_exe: []const u8,
    target: Target,
) ![]u8 {
    const quoted = try shellQuoteAlloc(allocator, matcha_exe);
    defer allocator.free(quoted);
    return std.fmt.allocPrint(allocator, "{s} etiquette hook {s}", .{ quoted, target.name() });
}

fn shellQuoteAlloc(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '\'');
    for (value) |byte| {
        if (byte == '\'') {
            try out.appendSlice(allocator, "'\\''");
        } else {
            try out.append(allocator, byte);
        }
    }
    try out.append(allocator, '\'');
    return out.toOwnedSlice(allocator);
}

/// Append the directory-only ignore rule once. Existing bytes, comments,
/// custom paths and the final newline style are preserved.
pub fn appendIgnorePatternAlloc(allocator: std.mem.Allocator, existing: []const u8) ![]u8 {
    if (hasIgnorePattern(existing)) return allocator.dupe(u8, existing);

    const newline = newlineStyle(existing);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, existing);
    if (existing.len > 0 and existing[existing.len - 1] != '\n') {
        try out.appendSlice(allocator, newline);
    }
    try out.appendSlice(allocator, ignore_pattern);
    try out.appendSlice(allocator, newline);
    return out.toOwnedSlice(allocator);
}

fn hasIgnorePattern(existing: []const u8) bool {
    var lines = std.mem.splitScalar(u8, existing, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, std.mem.trim(u8, line, " \t\r"), ignore_pattern)) return true;
    }
    return false;
}

fn newlineStyle(existing: []const u8) []const u8 {
    return if (std.mem.indexOf(u8, existing, "\r\n") != null) "\r\n" else "\n";
}

pub fn mergeCodexHooksAlloc(
    allocator: std.mem.Allocator,
    existing: []const u8,
    hook_command: []const u8,
    hooks_path: []const u8,
    stderr: *std.Io.Writer,
) ![]u8 {
    var document = std.json.parseFromSlice(std.json.Value, allocator, existing, .{
        .allocate = .alloc_always,
    }) catch |err| {
        try stderr.print("Invalid Codex hooks file {s}: {s}\n", .{ hooks_path, @errorName(err) });
        return error.InvalidHooksJson;
    };
    defer document.deinit();
    if (document.value != .object) {
        try stderr.print("Invalid Codex hooks file {s}: root must be an object\n", .{hooks_path});
        return error.InvalidHooksShape;
    }

    const arena = document.arena.allocator();
    var hooks: std.json.ObjectMap = .empty;
    if (document.value.object.getPtr("hooks")) |existing_hooks| {
        if (existing_hooks.* != .object) {
            try stderr.print("Invalid Codex hooks file {s}: hooks must be an object\n", .{hooks_path});
            return error.InvalidHooksShape;
        }
        hooks = existing_hooks.object;
    }

    try mergeCodexEvent(arena, &hooks, codex_session_start, hook_command, hooks_path, stderr);
    try mergeCodexEvent(arena, &hooks, codex_user_prompt_submit, hook_command, hooks_path, stderr);
    try document.value.object.put(arena, "hooks", .{ .object = hooks });

    return std.json.Stringify.valueAlloc(allocator, document.value, .{});
}

fn mergeCodexEvent(
    allocator: std.mem.Allocator,
    hooks: *std.json.ObjectMap,
    event_name: []const u8,
    hook_command: []const u8,
    hooks_path: []const u8,
    stderr: *std.Io.Writer,
) !void {
    if (hooks.getPtr(event_name) == null) {
        try hooks.put(allocator, event_name, .{ .array = .init(allocator) });
    }
    const event = hooks.getPtr(event_name).?;
    if (event.* != .array) {
        try stderr.print("Invalid Codex hooks file {s}: hooks.{s} must be an array\n", .{ hooks_path, event_name });
        return error.InvalidHooksShape;
    }

    var first_matcha: ?usize = null;
    var group_index: usize = 0;
    while (group_index < event.array.items.len) : (group_index += 1) {
        var group = &event.array.items[group_index];
        if (group.* != .object) {
            try stderr.print("Invalid Codex hooks file {s}: hooks.{s} entries must be objects\n", .{ hooks_path, event_name });
            return error.InvalidHooksShape;
        }
        if (group.object.getPtr("hooks") == null) {
            try group.object.put(allocator, "hooks", .{ .array = .init(allocator) });
        }
        const handlers = group.object.getPtr("hooks").?;
        if (handlers.* != .array) {
            try stderr.print("Invalid Codex hooks file {s}: hooks.{s}[].hooks must be an array\n", .{ hooks_path, event_name });
            return error.InvalidHooksShape;
        }

        var handler_index: usize = 0;
        while (handler_index < handlers.array.items.len) {
            const handler = &handlers.array.items[handler_index];
            if (handler.* == .object and isMatchaHook(handler.object.get("command"))) {
                if (first_matcha == null) {
                    first_matcha = handler_index;
                    try handler.object.put(allocator, "type", .{ .string = "command" });
                    try handler.object.put(allocator, "command", .{ .string = hook_command });
                    handler_index += 1;
                } else {
                    _ = handlers.array.orderedRemove(handler_index);
                }
                continue;
            }
            handler_index += 1;
        }
    }

    if (first_matcha == null) {
        var handler: std.json.ObjectMap = .empty;
        try handler.put(allocator, "type", .{ .string = "command" });
        try handler.put(allocator, "command", .{ .string = hook_command });
        var group: std.json.ObjectMap = .empty;
        try group.put(allocator, "hooks", .{ .array = .init(allocator) });
        try group.getPtr("hooks").?.array.append(.{ .object = handler });
        try event.array.append(.{ .object = group });
    }
}

fn isMatchaHook(command: ?std.json.Value) bool {
    const value = command orelse return false;
    if (value != .string) return false;
    const trimmed = std.mem.trim(u8, value.string, " \t\r\n");
    if (std.mem.endsWith(u8, trimmed, "etiquette hook codex")) {
        return trimmed.len > "etiquette hook codex".len;
    }
    return false;
}

fn writePreparedFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    prepared: PreparedFile,
    stderr: *std.Io.Writer,
) !FileState {
    if (std.mem.eql(u8, prepared.desired, prepared.existing)) return .unchanged;

    const write_path = resolveWritePathAlloc(allocator, io, prepared.path) catch |err| {
        try stderr.print("Cannot inspect {s}: {s}\n", .{ prepared.path, @errorName(err) });
        return error.InvalidGitExcludesFile;
    };
    defer allocator.free(write_path);

    var permissions: ?std.Io.File.Permissions = null;
    const stat = std.Io.Dir.cwd().statFile(io, write_path, .{}) catch |err| switch (err) {
        error.FileNotFound => null,
        else => {
            try stderr.print("Cannot inspect {s}: {s}\n", .{ prepared.path, @errorName(err) });
            return error.InvalidGitExcludesFile;
        },
    };
    if (stat) |value| permissions = value.permissions;

    writeFileAtomic(allocator, io, write_path, prepared.desired, permissions) catch |err| {
        try stderr.print("Cannot write {s}: {s}\n", .{ prepared.path, @errorName(err) });
        return error.InvalidGitExcludesFile;
    };
    return .written;
}

fn resolveWritePathAlloc(allocator: std.mem.Allocator, io: std.Io, file_path: []const u8) ![]u8 {
    const stat = std.Io.Dir.cwd().statFile(io, file_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return allocator.dupe(u8, file_path),
        else => return err,
    };
    if (stat.kind != .sym_link) return allocator.dupe(u8, file_path);

    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const target = buffer[0..try std.Io.Dir.cwd().readLink(io, file_path, &buffer)];
    if (std.fs.path.isAbsolute(target)) return allocator.dupe(u8, target);
    const parent = path.parentDirectory(file_path) orelse ".";
    return std.fs.path.join(allocator, &.{ parent, target });
}

fn writeFileAtomic(
    allocator: std.mem.Allocator,
    io: std.Io,
    file_path: []const u8,
    bytes: []const u8,
    permissions: ?std.Io.File.Permissions,
) !void {
    const parent = path.parentDirectory(file_path) orelse ".";
    try std.Io.Dir.cwd().createDirPath(io, parent);

    const temp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{file_path});
    defer allocator.free(temp_path);
    errdefer std.Io.Dir.cwd().deleteFile(io, temp_path) catch {};

    const file = try std.Io.Dir.cwd().createFile(io, temp_path, .{
        .truncate = true,
        .permissions = permissions orelse .default_file,
    });
    var open = true;
    defer if (open) file.close(io);
    if (permissions) |mode| try file.setPermissions(io, mode);
    try file.writeStreamingAll(io, bytes);
    try file.sync(io);
    file.close(io);
    open = false;

    try std.Io.Dir.rename(std.Io.Dir.cwd(), temp_path, std.Io.Dir.cwd(), file_path, io);
}

fn readOptionalFileAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    file_path: []const u8,
    stderr: *std.Io.Writer,
) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, file_path, allocator, .limited(max_file_bytes)) catch |err| {
        if (err != error.FileNotFound) {
            try stderr.print("Cannot read {s}: {s}\n", .{ file_path, @errorName(err) });
        }
        return err;
    };
}

fn resolveGitIgnoreFileAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    inputs: InstallInputs,
    cwd: []const u8,
    stderr: *std.Io.Writer,
) ![]u8 {
    const result = std.process.run(allocator, io, .{
        .argv = &.{ inputs.git_program, "config", "--global", "--path", "--get", "core.excludesFile" },
        .cwd = .{ .path = cwd },
        .environ_map = inputs.environment,
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch |err| {
        try stderr.print("Cannot resolve Git exclude file: cannot run {s}: {s}\n", .{ inputs.git_program, @errorName(err) });
        return error.InvalidGitConfig;
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    if (result.term == .exited and result.term.exited == 0) {
        const configured = std.mem.trim(u8, result.stdout, " \t\r\n");
        if (configured.len > 0) {
            const expanded = try expandPathFromEnvironmentAlloc(allocator, inputs.environment, configured);
            defer allocator.free(expanded);
            return makeAbsoluteAlloc(allocator, cwd, expanded);
        }
    } else if (!(result.term == .exited and result.term.exited == 1)) {
        const diagnostic = std.mem.trim(u8, result.stderr, " \t\r\n");
        if (diagnostic.len > 0) {
            try stderr.print("Cannot resolve Git exclude file: {s}\n", .{diagnostic});
        } else {
            try stderr.print("Cannot resolve Git exclude file: git exited with {}\n", .{result.term});
        }
        return error.InvalidGitConfig;
    }

    if (nonEmpty(inputs.environment.get("XDG_CONFIG_HOME"))) {
        const configured = try expandPathFromEnvironmentAlloc(allocator, inputs.environment, inputs.environment.get("XDG_CONFIG_HOME").?);
        defer allocator.free(configured);
        const default_path = try std.fs.path.join(allocator, &.{ configured, "git", "ignore" });
        defer allocator.free(default_path);
        return makeAbsoluteAlloc(allocator, cwd, default_path);
    }
    const home = try homeFromEnvironment(allocator, inputs.environment) orelse {
        try stderr.writeAll("Cannot resolve Git exclude file: HOME is not set\n");
        return error.MissingHome;
    };
    defer allocator.free(home);
    const default_path = try std.fs.path.join(allocator, &.{ home, ".config", "git", "ignore" });
    defer allocator.free(default_path);
    return makeAbsoluteAlloc(allocator, cwd, default_path);
}

fn resolveCwdAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    override: ?[]const u8,
) ![]u8 {
    const process_cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(process_cwd[0 .. process_cwd.len + 1]);
    const value = override orelse process_cwd;
    if (std.fs.path.isAbsolute(value)) return allocator.dupe(u8, value);
    return std.fs.path.resolveAlloc(allocator, &.{ process_cwd, value });
}

fn resolveMatchaExeAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    inputs: InstallInputs,
    cwd: []const u8,
) ![]u8 {
    if (inputs.matcha_exe_path) |value| {
        const expanded = try expandPathFromEnvironmentAlloc(allocator, inputs.environment, value);
        defer allocator.free(expanded);
        return makeAbsoluteAlloc(allocator, cwd, expanded);
    }

    const executable = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(executable[0 .. executable.len + 1]);
    return allocator.dupe(u8, executable);
}

fn makeAbsoluteAlloc(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    value: []const u8,
) ![]u8 {
    if (std.fs.path.isAbsolute(value)) return allocator.dupe(u8, value);
    return std.fs.path.resolveAlloc(allocator, &.{ cwd, value });
}

fn expandPathFromEnvironmentAlloc(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
    value: []const u8,
) ![]u8 {
    if (!path.isHomeRelative(value)) return allocator.dupe(u8, value);
    const home = try homeFromEnvironment(allocator, environment) orelse return error.MissingHome;
    defer allocator.free(home);
    if (value.len == 1) return allocator.dupe(u8, home);
    return std.fs.path.join(allocator, &.{ home, value[2..] });
}

fn homeFromEnvironment(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
) !?[]u8 {
    if (nonEmpty(environment.get("HOME"))) {
        return try allocator.dupe(u8, environment.get("HOME").?);
    }
    if (nonEmpty(environment.get("USERPROFILE"))) {
        return try allocator.dupe(u8, environment.get("USERPROFILE").?);
    }
    return null;
}

fn codexHooksPathAlloc(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
    cwd: []const u8,
) ![]u8 {
    if (nonEmpty(environment.get("CODEX_HOME"))) {
        const configured = try expandPathFromEnvironmentAlloc(allocator, environment, environment.get("CODEX_HOME").?);
        defer allocator.free(configured);
        const root = try makeAbsoluteAlloc(allocator, cwd, configured);
        defer allocator.free(root);
        return std.fs.path.join(allocator, &.{ root, "hooks.json" });
    }
    const home = try homeFromEnvironment(allocator, environment) orelse return error.MissingHome;
    defer allocator.free(home);
    const default_path = try std.fs.path.join(allocator, &.{ home, ".codex", "hooks.json" });
    defer allocator.free(default_path);
    return makeAbsoluteAlloc(allocator, cwd, default_path);
}

fn nonEmpty(value: ?[]const u8) bool {
    return if (value) |text| text.len > 0 else false;
}

test "codex hook command quotes paths with spaces and apostrophes" {
    const command = try hookCommandAlloc(std.testing.allocator, "/tmp/Matcha Tools/it's/matcha", .codex);
    defer std.testing.allocator.free(command);
    try std.testing.expectEqualStrings(
        "'/tmp/Matcha Tools/it'\\''s/matcha' etiquette hook codex",
        command,
    );
}

test "ignore append preserves contents and adds the directory rule once" {
    const a = std.testing.allocator;
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "", .expected = "etiquette/\n" },
        .{ .input = "# keep\n*.tmp\n", .expected = "# keep\n*.tmp\netiquette/\n" },
        .{ .input = "# keep", .expected = "# keep\netiquette/\n" },
        .{ .input = "# keep\r\n", .expected = "# keep\r\netiquette/\r\n" },
        .{ .input = "!/secret/\n  etiquette/  \n", .expected = "!/secret/\n  etiquette/  \n" },
    };
    for (cases) |case| {
        const actual = try appendIgnorePatternAlloc(a, case.input);
        defer a.free(actual);
        try std.testing.expectEqualStrings(case.expected, actual);
    }
}

test "codex hooks merge preserves unrelated entries and converges" {
    const a = std.testing.allocator;
    const existing =
        \\{
        \\  "description": "keep",
        \\  "hooks": {
        \\    "SessionStart": [
        \\      {"matcher": "startup", "hooks": [{"type": "command", "command": "echo user"}]}
        \\    ],
        \\    "Stop": [{"hooks": [{"type": "command", "command": "echo stop"}]}]
        \\  },
        \\  "other": {"keep": true}
        \\}
    ;
    const command = "'/tmp/matcha bin' etiquette hook codex";
    var stderr: std.Io.Writer.Allocating = .init(a);
    defer stderr.deinit();
    const first = try mergeCodexHooksAlloc(a, existing, command, "/tmp/hooks.json", &stderr.writer);
    defer a.free(first);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"description\":\"keep\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"other\":{\"keep\":true}") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "echo user") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "echo stop") != null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, first, command));

    const second = try mergeCodexHooksAlloc(a, first, command, "/tmp/hooks.json", &stderr.writer);
    defer a.free(second);
    try std.testing.expectEqualStrings(first, second);
}

test "codex hooks merge replaces a stale matcha command and rejects malformed JSON" {
    const a = std.testing.allocator;
    const existing =
        \\{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"'/old/matcha' etiquette hook codex"},{"type":"command","command":"echo user"}]}]}}
    ;
    const command = "'/new/matcha' etiquette hook codex";
    var stderr: std.Io.Writer.Allocating = .init(a);
    defer stderr.deinit();
    const merged = try mergeCodexHooksAlloc(a, existing, command, "/tmp/hooks.json", &stderr.writer);
    defer a.free(merged);
    try std.testing.expect(std.mem.indexOf(u8, merged, "/old/matcha") == null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, merged, "etiquette hook codex"));
    try std.testing.expect(std.mem.indexOf(u8, merged, "echo user") != null);

    var malformed_stderr: std.Io.Writer.Allocating = .init(a);
    defer malformed_stderr.deinit();
    try std.testing.expectError(
        error.InvalidHooksJson,
        mergeCodexHooksAlloc(a, "{", command, "/tmp/hooks.json", &malformed_stderr.writer),
    );
    try std.testing.expect(std.mem.indexOf(u8, malformed_stderr.written(), "/tmp/hooks.json") != null);
}
