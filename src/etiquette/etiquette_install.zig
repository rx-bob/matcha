const std = @import("std");
const builtin = @import("builtin");

pub const path = @import("../path.zig");

pub const max_file_bytes: usize = 256 * 1024;
pub const ignore_pattern = "etiquette/";
pub const codex_session_start = "SessionStart";
pub const codex_user_prompt_submit = "UserPromptSubmit";
pub const agy_session_start = "SessionStart";
pub const agy_pre_invocation = "PreInvocation";
pub const agy_group_name = "matcha-etiquette";
pub const agy_session_start_command = "session-start";
pub const agy_pre_invocation_command = "pre-invocation";

pub const Target = enum {
    codex,
    droid,
    agy,

    pub fn name(self: Target) []const u8 {
        return @tagName(self);
    }
};

pub fn targetFromName(name: []const u8) ?Target {
    if (std.mem.eql(u8, name, Target.codex.name())) return .codex;
    if (std.mem.eql(u8, name, Target.droid.name())) return .droid;
    if (std.mem.eql(u8, name, Target.agy.name())) return .agy;
    return null;
}

pub const AgyCommands = struct {
    session_start: []const u8,
    pre_invocation: []const u8,
};

pub const InstallInputs = struct {
    environment: *const std.process.Environ.Map,
    matcha_exe_path: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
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

const PreparedDroid = struct {
    path: []const u8,
    existing: []const u8,
    desired: []const u8,
};

const PreparedAgy = struct {
    path: []const u8,
    existing: []const u8,
    desired: []const u8,
};

pub fn enable(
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
    var droid_prepared: ?PreparedDroid = null;
    defer if (droid_prepared) |prepared| {
        allocator.free(prepared.path);
        allocator.free(prepared.existing);
        allocator.free(prepared.desired);
    };
    var agy_prepared: ?PreparedAgy = null;
    defer if (agy_prepared) |prepared| {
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
            .droid => {
                if (droid_prepared != null) continue;
                const hook_command = try hookCommandAlloc(allocator, matcha_exe, target);
                defer allocator.free(hook_command);
                const hooks_path = droidHooksPathAlloc(allocator, io, inputs.environment, cwd) catch |err| {
                    try stderr.print("Cannot resolve Droid hooks path: {s}\n", .{@errorName(err)});
                    return err;
                };
                errdefer allocator.free(hooks_path);
                const settings_path = droidSettingsPathAlloc(allocator, inputs.environment, cwd) catch |err| {
                    try stderr.print("Cannot resolve Droid settings path: {s}\n", .{@errorName(err)});
                    return err;
                };
                defer allocator.free(settings_path);
                const hooks_existing = readOptionalFileAlloc(allocator, io, hooks_path, stderr) catch |err| switch (err) {
                    error.FileNotFound => try allocator.dupe(u8, "{}"),
                    else => return err,
                };
                errdefer allocator.free(hooks_existing);
                const settings_existing: ?[]u8 = readOptionalFileAlloc(allocator, io, settings_path, stderr) catch |err| switch (err) {
                    error.FileNotFound => null,
                    else => return err,
                };
                defer if (settings_existing) |bytes| allocator.free(bytes);
                const hooks_desired = try mergeDroidHooksAlloc(
                    allocator,
                    hooks_existing,
                    settings_existing,
                    hook_command,
                    hooks_path,
                    settings_path,
                    stderr,
                );
                droid_prepared = .{
                    .path = hooks_path,
                    .existing = hooks_existing,
                    .desired = hooks_desired,
                };
            },
            .agy => {
                if (agy_prepared != null) continue;
                const session_start_command = try agyHookCommandAlloc(allocator, matcha_exe, agy_session_start_command);
                defer allocator.free(session_start_command);
                const pre_invocation_command = try agyHookCommandAlloc(allocator, matcha_exe, agy_pre_invocation_command);
                defer allocator.free(pre_invocation_command);
                const hooks_path = agyHooksPathAlloc(allocator, inputs.environment, cwd) catch |err| {
                    try stderr.print("Cannot resolve agy hooks path: {s}\n", .{@errorName(err)});
                    return err;
                };
                errdefer allocator.free(hooks_path);
                const hooks_existing = readOptionalFileAlloc(allocator, io, hooks_path, stderr) catch |err| switch (err) {
                    error.FileNotFound => try allocator.dupe(u8, "{}"),
                    else => return err,
                };
                errdefer allocator.free(hooks_existing);
                const hooks_desired = try mergeAgyHooksAlloc(
                    allocator,
                    hooks_existing,
                    .{
                        .session_start = session_start_command,
                        .pre_invocation = pre_invocation_command,
                    },
                    hooks_path,
                    stderr,
                );
                agy_prepared = .{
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

    if (droid_prepared) |prepared| {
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
            try stdout.writeAll("Droid reloads user hooks when the file changes. Review the active hooks in /hooks.\n");
        } else {
            try stdout.writeAll("Droid hook registration was already present. Review the active hooks in /hooks.\n");
        }
    }

    if (agy_prepared) |prepared| {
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
            try stdout.writeAll("Antigravity CLI loads user hooks from this file. Review the active hooks with /hooks in agy.\n");
        } else {
            try stdout.writeAll("agy hook registration was already present. Review the active hooks with /hooks in agy.\n");
        }
    }
}

pub fn disable(
    allocator: std.mem.Allocator,
    io: std.Io,
    inputs: InstallInputs,
    targets: []const Target,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    if (targets.len == 0) return;

    const cwd = resolveCwdAlloc(allocator, io, inputs.cwd) catch |err| {
        try stderr.print("Cannot resolve disable working directory: {s}\n", .{@errorName(err)});
        return err;
    };
    defer allocator.free(cwd);

    const ignore_file = try resolveGitIgnoreFileAlloc(allocator, io, inputs, cwd, stderr);
    defer allocator.free(ignore_file);

    var codex_prepared: ?PreparedCodex = null;
    defer if (codex_prepared) |prepared| {
        allocator.free(prepared.path);
        allocator.free(prepared.existing);
        allocator.free(prepared.desired);
    };
    var droid_prepared: ?PreparedDroid = null;
    defer if (droid_prepared) |prepared| {
        allocator.free(prepared.path);
        allocator.free(prepared.existing);
        allocator.free(prepared.desired);
    };
    var agy_prepared: ?PreparedAgy = null;
    defer if (agy_prepared) |prepared| {
        allocator.free(prepared.path);
        allocator.free(prepared.existing);
        allocator.free(prepared.desired);
    };

    for (targets) |target| {
        switch (target) {
            .codex => {
                if (codex_prepared != null) continue;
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
                const hooks_desired = try removeCodexHooksAlloc(allocator, hooks_existing, hooks_path, stderr);
                codex_prepared = .{
                    .path = hooks_path,
                    .existing = hooks_existing,
                    .desired = hooks_desired,
                };
            },
            .droid => {
                if (droid_prepared != null) continue;
                const hooks_path = droidHooksPathAlloc(allocator, io, inputs.environment, cwd) catch |err| {
                    try stderr.print("Cannot resolve Droid hooks path: {s}\n", .{@errorName(err)});
                    return err;
                };
                errdefer allocator.free(hooks_path);
                const hooks_existing = readOptionalFileAlloc(allocator, io, hooks_path, stderr) catch |err| switch (err) {
                    error.FileNotFound => try allocator.dupe(u8, "{}"),
                    else => return err,
                };
                errdefer allocator.free(hooks_existing);
                const hooks_desired = try removeDroidHooksAlloc(allocator, hooks_existing, hooks_path, stderr);
                droid_prepared = .{
                    .path = hooks_path,
                    .existing = hooks_existing,
                    .desired = hooks_desired,
                };
            },
            .agy => {
                if (agy_prepared != null) continue;
                const hooks_path = agyHooksPathAlloc(allocator, inputs.environment, cwd) catch |err| {
                    try stderr.print("Cannot resolve agy hooks path: {s}\n", .{@errorName(err)});
                    return err;
                };
                errdefer allocator.free(hooks_path);
                const hooks_existing = readOptionalFileAlloc(allocator, io, hooks_path, stderr) catch |err| switch (err) {
                    error.FileNotFound => try allocator.dupe(u8, "{}"),
                    else => return err,
                };
                errdefer allocator.free(hooks_existing);
                const hooks_desired = try removeAgyHooksAlloc(allocator, hooks_existing, hooks_path, stderr);
                agy_prepared = .{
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
    const ignore_desired = try removeIgnorePatternAlloc(allocator, ignore_existing);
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
            try stdout.writeAll("Codex hook registration removed. Trusted entries may remain in /hooks.\n");
        } else {
            try stdout.writeAll("Codex hook registration was not present.\n");
        }
    }

    if (droid_prepared) |prepared| {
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
            try stdout.writeAll("Droid hook registration removed. Review the active hooks in /hooks.\n");
        } else {
            try stdout.writeAll("Droid hook registration was not present.\n");
        }
    }

    if (agy_prepared) |prepared| {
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
            try stdout.writeAll("agy hook registration removed. Review the active hooks with /hooks in agy.\n");
        } else {
            try stdout.writeAll("agy hook registration was not present.\n");
        }
    }
}

fn stateLabel(state: FileState) []const u8 {
    return switch (state) {
        .written => "Wrote",
        .unchanged => "Unchanged",
    };
}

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
    if (try droidInstalled(allocator, io, environment)) {
        try targets.append(allocator, .droid);
    }
    if (try agyInstalled(allocator, io, environment)) {
        try targets.append(allocator, .agy);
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

    return executableOnPath(allocator, io, environment, "codex");
}

fn droidInstalled(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
) !bool {
    if (try homeFromEnvironment(allocator, environment)) |home| {
        defer allocator.free(home);
        const factory_home = try std.fs.path.join(allocator, &.{ home, ".factory" });
        defer allocator.free(factory_home);
        const stat = std.Io.Dir.cwd().statFile(io, factory_home, .{}) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (stat) |value| {
            if (value.kind == .file or value.kind == .directory) return true;
        }
    }

    return executableOnPath(allocator, io, environment, "droid");
}

fn agyInstalled(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
) !bool {
    if (try homeFromEnvironment(allocator, environment)) |home| {
        defer allocator.free(home);
        const gemini_home = try std.fs.path.join(allocator, &.{ home, ".gemini" });
        defer allocator.free(gemini_home);
        const stat = std.Io.Dir.cwd().statFile(io, gemini_home, .{}) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (stat) |value| {
            if (value.kind == .file or value.kind == .directory) return true;
        }
    }

    return executableOnPath(allocator, io, environment, "agy");
}

fn executableOnPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    name: []const u8,
) !bool {
    const search_path = environment.get("PATH") orelse return false;
    var dirs = std.mem.splitScalar(u8, search_path, std.fs.path.delimiter);
    while (dirs.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = try std.fs.path.join(allocator, &.{ dir, name });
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

pub fn agyHookCommandAlloc(
    allocator: std.mem.Allocator,
    matcha_exe: []const u8,
    command: []const u8,
) ![]u8 {
    const quoted = try shellQuoteAlloc(allocator, matcha_exe);
    defer allocator.free(quoted);
    return std.fmt.allocPrint(allocator, "{s} etiquette hook agy {s}", .{ quoted, command });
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

pub fn removeIgnorePatternAlloc(allocator: std.mem.Allocator, existing: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var lines = std.mem.splitScalar(u8, existing, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (std.mem.eql(u8, std.mem.trim(u8, line, " \t\r"), ignore_pattern)) continue;
        if (!first) try out.append(allocator, '\n');
        try out.appendSlice(allocator, line);
        first = false;
    }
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

pub fn mergeDroidHooksAlloc(
    allocator: std.mem.Allocator,
    existing: []const u8,
    settings_existing: ?[]const u8,
    hook_command: []const u8,
    hooks_path: []const u8,
    settings_path: []const u8,
    stderr: *std.Io.Writer,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var document = try parseHookObject(a, existing, "Droid hooks file", hooks_path, stderr);
    defer document.deinit();
    const hooks = &document.value.object;

    var settings_document: ?std.json.Parsed(std.json.Value) = null;
    defer if (settings_document) |*settings| settings.deinit();

    if (settings_existing) |settings_bytes| {
        settings_document = try parseHookObject(a, settings_bytes, "Droid settings file", settings_path, stderr);
        const settings = if (settings_document) |*doc| doc else unreachable;
        if (settings.value.object.getPtr("hooks")) |settings_hooks| {
            if (settings_hooks.* != .object) {
                try stderr.print("Invalid Droid settings file {s}: hooks must be an object\n", .{settings_path});
                return error.InvalidHooksShape;
            }
            for ([_][]const u8{ codex_session_start, codex_user_prompt_submit }) |event_name| {
                if (hooks.getPtr(event_name) != null) continue;
                const settings_event = settings_hooks.object.getPtr(event_name) orelse continue;
                if (settings_event.* != .array) {
                    try stderr.print("Invalid Droid settings file {s}: hooks.{s} must be an array\n", .{ settings_path, event_name });
                    return error.InvalidHooksShape;
                }
                try hooks.put(a, event_name, .{ .array = settings_event.array });
            }
        }
    }

    try mergeCommandEvent(a, hooks, codex_session_start, hook_command, .droid, hooks_path, codex_session_start, stderr);
    try mergeCommandEvent(a, hooks, codex_user_prompt_submit, hook_command, .droid, hooks_path, codex_user_prompt_submit, stderr);

    return std.json.Stringify.valueAlloc(allocator, document.value, .{});
}

pub fn removeDroidHooksAlloc(
    allocator: std.mem.Allocator,
    existing: []const u8,
    hooks_path: []const u8,
    stderr: *std.Io.Writer,
) ![]u8 {
    var document = try parseHookObject(allocator, existing, "Droid hooks file", hooks_path, stderr);
    defer document.deinit();

    var removed = false;
    for ([_][]const u8{ codex_session_start, codex_user_prompt_submit }) |event_name| {
        if (try removeCommandEvent(&document.value.object, event_name, .droid, hooks_path, event_name, stderr)) removed = true;
    }
    if (!removed) return allocator.dupe(u8, existing);

    return std.json.Stringify.valueAlloc(allocator, document.value, .{});
}

pub fn removeCodexHooksAlloc(
    allocator: std.mem.Allocator,
    existing: []const u8,
    hooks_path: []const u8,
    stderr: *std.Io.Writer,
) ![]u8 {
    var document = try parseHookObject(allocator, existing, "Codex hooks file", hooks_path, stderr);
    defer document.deinit();

    const arena = document.arena.allocator();
    var removed = false;
    if (document.value.object.getPtr("hooks")) |hooks_value| {
        if (hooks_value.* != .object) {
            try stderr.print("Invalid Codex hooks file {s}: hooks must be an object\n", .{hooks_path});
            return error.InvalidHooksShape;
        }
        const hooks = &hooks_value.object;
        for ([_][]const u8{ codex_session_start, codex_user_prompt_submit }) |event_name| {
            const event_path = try std.fmt.allocPrint(arena, "hooks.{s}", .{event_name});
            if (try removeCommandEvent(hooks, event_name, .codex, hooks_path, event_path, stderr)) removed = true;
        }
        if (removed and hooks.count() == 0) _ = document.value.object.orderedRemove("hooks");
    }
    if (!removed) return allocator.dupe(u8, existing);

    return std.json.Stringify.valueAlloc(allocator, document.value, .{});
}

pub fn mergeCodexHooksAlloc(
    allocator: std.mem.Allocator,
    existing: []const u8,
    hook_command: []const u8,
    hooks_path: []const u8,
    stderr: *std.Io.Writer,
) ![]u8 {
    var document = try parseHookObject(allocator, existing, "Codex hooks file", hooks_path, stderr);
    defer document.deinit();

    const arena = document.arena.allocator();
    var hooks: std.json.ObjectMap = .empty;
    if (document.value.object.getPtr("hooks")) |existing_hooks| {
        if (existing_hooks.* != .object) {
            try stderr.print("Invalid Codex hooks file {s}: hooks must be an object\n", .{hooks_path});
            return error.InvalidHooksShape;
        }
        hooks = existing_hooks.object;
    }

    try mergeCommandEvent(arena, &hooks, codex_session_start, hook_command, .codex, hooks_path, "hooks.SessionStart", stderr);
    try mergeCommandEvent(arena, &hooks, codex_user_prompt_submit, hook_command, .codex, hooks_path, "hooks.UserPromptSubmit", stderr);
    try document.value.object.put(arena, "hooks", .{ .object = hooks });

    return std.json.Stringify.valueAlloc(allocator, document.value, .{});
}

pub fn mergeAgyHooksAlloc(
    allocator: std.mem.Allocator,
    existing: []const u8,
    commands: AgyCommands,
    hooks_path: []const u8,
    stderr: *std.Io.Writer,
) ![]u8 {
    var document = try parseHookObject(allocator, existing, "agy hooks file", hooks_path, stderr);
    defer document.deinit();
    const arena = document.arena.allocator();
    const groups = &document.value.object;

    var iterator = groups.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.* != .object) {
            try stderr.print("Invalid agy hooks file {s}: group {s} must be an object\n", .{ hooks_path, entry.key_ptr.* });
            return error.InvalidHooksShape;
        }
        _ = try removeMatchaAgyHandlers(&entry.value_ptr.object, entry.key_ptr.*, hooks_path, stderr);
    }

    if (groups.getPtr(agy_group_name) == null) {
        try groups.put(arena, agy_group_name, .{ .object = .empty });
    }
    const group = &groups.getPtr(agy_group_name).?.object;
    try appendAgyHandler(arena, group, agy_session_start, commands.session_start, hooks_path, stderr);
    try appendAgyHandler(arena, group, agy_pre_invocation, commands.pre_invocation, hooks_path, stderr);

    return std.json.Stringify.valueAlloc(allocator, document.value, .{});
}

pub fn removeAgyHooksAlloc(
    allocator: std.mem.Allocator,
    existing: []const u8,
    hooks_path: []const u8,
    stderr: *std.Io.Writer,
) ![]u8 {
    var document = try parseHookObject(allocator, existing, "agy hooks file", hooks_path, stderr);
    defer document.deinit();
    const groups = &document.value.object;

    var removed = false;
    var iterator = groups.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.* != .object) {
            try stderr.print("Invalid agy hooks file {s}: group {s} must be an object\n", .{ hooks_path, entry.key_ptr.* });
            return error.InvalidHooksShape;
        }
        if (try removeMatchaAgyHandlers(&entry.value_ptr.object, entry.key_ptr.*, hooks_path, stderr)) removed = true;
    }
    if (!removed) return allocator.dupe(u8, existing);

    var group_index: usize = 0;
    while (group_index < groups.count()) {
        const group_key = groups.keys()[group_index];
        const group = &groups.values()[group_index].object;
        removeEmptyAgyEvents(group);
        if (group.count() == 0) {
            _ = groups.orderedRemove(group_key);
            continue;
        }
        group_index += 1;
    }

    return std.json.Stringify.valueAlloc(allocator, document.value, .{});
}

fn removeEmptyAgyEvents(group: *std.json.ObjectMap) void {
    var event_index: usize = 0;
    while (event_index < group.count()) {
        const event_key = group.keys()[event_index];
        const event = group.values()[event_index];
        if (event == .array and event.array.items.len == 0) {
            _ = group.orderedRemove(event_key);
            continue;
        }
        event_index += 1;
    }
}

const agy_event_names = [_][]const u8{
    "SessionStart",
    "PreToolUse",
    "PostToolUse",
    "PreInvocation",
    "PostInvocation",
    "Stop",
};

fn removeMatchaAgyHandlers(
    group: *std.json.ObjectMap,
    group_name: []const u8,
    hooks_path: []const u8,
    stderr: *std.Io.Writer,
) !bool {
    var removed = false;
    for (agy_event_names) |event_name| {
        const event = group.getPtr(event_name) orelse continue;
        if (event.* != .array) {
            try stderr.print("Invalid agy hooks file {s}: {s}.{s} must be an array\n", .{ hooks_path, group_name, event_name });
            return error.InvalidHooksShape;
        }
        var group_index: usize = 0;
        while (group_index < event.array.items.len) {
            const entry = &event.array.items[group_index];
            if (entry.* != .object) {
                try stderr.print("Invalid agy hooks file {s}: {s}.{s} entries must be objects\n", .{ hooks_path, group_name, event_name });
                return error.InvalidHooksShape;
            }

            if (entry.object.getPtr("hooks")) |handlers| {
                if (handlers.* != .array) {
                    try stderr.print("Invalid agy hooks file {s}: {s}.{s}[].hooks must be an array\n", .{ hooks_path, group_name, event_name });
                    return error.InvalidHooksShape;
                }
                var handler_index: usize = 0;
                while (handler_index < handlers.array.items.len) {
                    const handler = handlers.array.items[handler_index];
                    if (handler == .object and isMatchaAgyHook(handler.object.get("command"))) {
                        _ = handlers.array.orderedRemove(handler_index);
                        removed = true;
                        continue;
                    }
                    handler_index += 1;
                }
                if (handlers.array.items.len == 0) {
                    _ = event.array.orderedRemove(group_index);
                    continue;
                }
                group_index += 1;
                continue;
            }

            if (isMatchaAgyHook(entry.object.get("command"))) {
                _ = event.array.orderedRemove(group_index);
                removed = true;
                continue;
            }
            group_index += 1;
        }
    }
    return removed;
}

fn appendAgyHandler(
    allocator: std.mem.Allocator,
    group: *std.json.ObjectMap,
    event_name: []const u8,
    hook_command: []const u8,
    hooks_path: []const u8,
    stderr: *std.Io.Writer,
) !void {
    if (group.getPtr(event_name) == null) {
        try group.put(allocator, event_name, .{ .array = .init(allocator) });
    }
    const event = group.getPtr(event_name).?;
    if (event.* != .array) {
        try stderr.print("Invalid agy hooks file {s}: {s}.{s} must be an array\n", .{ hooks_path, agy_group_name, event_name });
        return error.InvalidHooksShape;
    }

    var handler: std.json.ObjectMap = .empty;
    try handler.put(allocator, "type", .{ .string = "command" });
    try handler.put(allocator, "command", .{ .string = hook_command });
    try event.array.append(.{ .object = handler });
}

fn isMatchaAgyHook(command: ?std.json.Value) bool {
    const value = command orelse return false;
    if (value != .string) return false;
    const trimmed = std.mem.trim(u8, value.string, " \t\r\n");
    const base = "etiquette hook agy";

    const start = if (std.mem.startsWith(u8, trimmed, base))
        0
    else if (std.mem.lastIndexOf(u8, trimmed, " etiquette hook agy")) |index|
        index + 1
    else
        return false;

    const rest = trimmed[start + base.len ..];
    if (rest.len == 0) return true;
    if (rest[0] != ' ') return false;
    const subcommand = std.mem.trim(u8, rest[1..], " \t");
    return std.mem.eql(u8, subcommand, agy_session_start_command) or
        std.mem.eql(u8, subcommand, agy_pre_invocation_command);
}

fn parseHookObject(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    label: []const u8,
    file_path: []const u8,
    stderr: *std.Io.Writer,
) !std.json.Parsed(std.json.Value) {
    var document = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{
        .allocate = .alloc_always,
    }) catch |err| {
        try stderr.print("Invalid {s} {s}: {s}\n", .{ label, file_path, @errorName(err) });
        return error.InvalidHooksJson;
    };
    errdefer document.deinit();
    if (document.value != .object) {
        try stderr.print("Invalid {s} {s}: root must be an object\n", .{ label, file_path });
        return error.InvalidHooksShape;
    }
    return document;
}

fn mergeCommandEvent(
    allocator: std.mem.Allocator,
    hooks: *std.json.ObjectMap,
    event_name: []const u8,
    hook_command: []const u8,
    target: Target,
    hooks_path: []const u8,
    event_path: []const u8,
    stderr: *std.Io.Writer,
) !void {
    if (hooks.getPtr(event_name) == null) {
        try hooks.put(allocator, event_name, .{ .array = .init(allocator) });
    }
    const event = hooks.getPtr(event_name).?;
    if (event.* != .array) {
        try stderr.print("Invalid {s} hooks file {s}: {s} must be an array\n", .{ targetLabel(target), hooks_path, event_path });
        return error.InvalidHooksShape;
    }

    var first_matcha: ?usize = null;
    var group_index: usize = 0;
    while (group_index < event.array.items.len) : (group_index += 1) {
        var group = &event.array.items[group_index];
        if (group.* != .object) {
            try stderr.print("Invalid {s} hooks file {s}: {s} entries must be objects\n", .{ targetLabel(target), hooks_path, event_path });
            return error.InvalidHooksShape;
        }
        if (group.object.getPtr("hooks") == null) {
            try group.object.put(allocator, "hooks", .{ .array = .init(allocator) });
        }
        const handlers = group.object.getPtr("hooks").?;
        if (handlers.* != .array) {
            try stderr.print("Invalid {s} hooks file {s}: {s}[].hooks must be an array\n", .{ targetLabel(target), hooks_path, event_path });
            return error.InvalidHooksShape;
        }

        var handler_index: usize = 0;
        while (handler_index < handlers.array.items.len) {
            const handler = &handlers.array.items[handler_index];
            if (handler.* == .object and isMatchaHook(handler.object.get("command"), target)) {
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

fn removeCommandEvent(
    hooks: *std.json.ObjectMap,
    event_name: []const u8,
    target: Target,
    hooks_path: []const u8,
    event_path: []const u8,
    stderr: *std.Io.Writer,
) !bool {
    const event = hooks.getPtr(event_name) orelse return false;
    if (event.* != .array) {
        try stderr.print("Invalid {s} hooks file {s}: {s} must be an array\n", .{ targetLabel(target), hooks_path, event_path });
        return error.InvalidHooksShape;
    }

    var removed = false;
    var group_index: usize = 0;
    while (group_index < event.array.items.len) {
        var group = &event.array.items[group_index];
        if (group.* != .object) {
            try stderr.print("Invalid {s} hooks file {s}: {s} entries must be objects\n", .{ targetLabel(target), hooks_path, event_path });
            return error.InvalidHooksShape;
        }
        const handlers = group.object.getPtr("hooks") orelse {
            group_index += 1;
            continue;
        };
        if (handlers.* != .array) {
            try stderr.print("Invalid {s} hooks file {s}: {s}[].hooks must be an array\n", .{ targetLabel(target), hooks_path, event_path });
            return error.InvalidHooksShape;
        }

        var handler_index: usize = 0;
        while (handler_index < handlers.array.items.len) {
            const handler = handlers.array.items[handler_index];
            if (handler == .object and isMatchaHook(handler.object.get("command"), target)) {
                _ = handlers.array.orderedRemove(handler_index);
                removed = true;
                continue;
            }
            handler_index += 1;
        }

        if (handlers.array.items.len == 0) {
            _ = event.array.orderedRemove(group_index);
            continue;
        }
        group_index += 1;
    }

    if (removed and event.array.items.len == 0) _ = hooks.orderedRemove(event_name);
    return removed;
}

fn targetLabel(target: Target) []const u8 {
    return switch (target) {
        .codex => "Codex",
        .droid => "Droid",
        .agy => "agy",
    };
}

fn isMatchaHook(command: ?std.json.Value, target: Target) bool {
    const value = command orelse return false;
    if (value != .string) return false;
    const trimmed = std.mem.trim(u8, value.string, " \t\r\n");
    const suffix = switch (target) {
        .codex => "etiquette hook codex",
        .droid => "etiquette hook droid",
        .agy => "etiquette hook agy",
    };
    if (std.mem.endsWith(u8, trimmed, suffix)) {
        return trimmed.len > suffix.len;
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

pub fn droidHooksPathAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    cwd: []const u8,
) ![]u8 {
    const home = try homeFromEnvironment(allocator, environment) orelse return error.MissingHome;
    defer allocator.free(home);
    const absolute_home = try makeAbsoluteAlloc(allocator, cwd, home);
    defer allocator.free(absolute_home);
    const factory_home = try std.fs.path.join(allocator, &.{ absolute_home, ".factory" });
    defer allocator.free(factory_home);

    const hooks_path = try std.fs.path.join(allocator, &.{ factory_home, "hooks.json" });
    if (try fileExists(io, hooks_path)) return hooks_path;
    allocator.free(hooks_path);

    const legacy_path = try std.fs.path.join(allocator, &.{ factory_home, "hooks", "hooks.json" });
    if (try fileExists(io, legacy_path)) return legacy_path;
    allocator.free(legacy_path);

    return std.fs.path.join(allocator, &.{ factory_home, "hooks.json" });
}

fn droidSettingsPathAlloc(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
    cwd: []const u8,
) ![]u8 {
    const home = try homeFromEnvironment(allocator, environment) orelse return error.MissingHome;
    defer allocator.free(home);
    const absolute_home = try makeAbsoluteAlloc(allocator, cwd, home);
    defer allocator.free(absolute_home);
    return std.fs.path.join(allocator, &.{ absolute_home, ".factory", "settings.json" });
}

fn fileExists(io: std.Io, file_path: []const u8) !bool {
    _ = std.Io.Dir.cwd().statFile(io, file_path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    return true;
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

pub fn agyHooksPathAlloc(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
    cwd: []const u8,
) ![]u8 {
    const home = try homeFromEnvironment(allocator, environment) orelse return error.MissingHome;
    defer allocator.free(home);
    const absolute_home = try makeAbsoluteAlloc(allocator, cwd, home);
    defer allocator.free(absolute_home);
    return std.fs.path.join(allocator, &.{ absolute_home, ".gemini", "config", "hooks.json" });
}

fn nonEmpty(value: ?[]const u8) bool {
    return if (value) |text| text.len > 0 else false;
}

pub fn countHandlers(event: std.json.Value, command: []const u8) usize {
    if (event != .array) return 0;
    var total: usize = 0;
    for (event.array.items) |entry| {
        if (entry != .object) continue;
        if (entry.object.get("command")) |value| {
            if (value == .string and std.mem.eql(u8, value.string, command)) total += 1;
        }
        const handlers = entry.object.get("hooks") orelse continue;
        if (handlers != .array) continue;
        for (handlers.array.items) |handler| {
            if (handler != .object) continue;
            const value = handler.object.get("command") orelse continue;
            if (value == .string and std.mem.eql(u8, value.string, command)) total += 1;
        }
    }
    return total;
}
