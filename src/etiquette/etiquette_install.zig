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
        const label = @tagName(self);
        std.debug.assert(label.len > 0);
        return label;
    }
};

pub fn targetFromName(name: []const u8) ?Target {
    std.debug.assert(name.len <= std.math.maxInt(u32));
    const target: ?Target = if (std.mem.eql(u8, name, Target.codex.name()))
        .codex
    else if (std.mem.eql(u8, name, Target.droid.name()))
        .droid
    else if (std.mem.eql(u8, name, Target.agy.name()))
        .agy
    else
        null;
    std.debug.assert(target == null or std.mem.eql(u8, name, target.?.name()));
    return target;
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

pub fn enable(
    allocator: std.mem.Allocator,
    io: std.Io,
    inputs: InstallInputs,
    targets: []const Target,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    std.debug.assert(targets.len <= std.math.maxInt(u32));
    if (targets.len == 0) return;

    const cwd = resolveCwdAlloc(allocator, io, inputs.cwd) catch |err| {
        try stderr.print("Cannot resolve install working directory: {s}\n", .{@errorName(err)});
        return err;
    };
    defer allocator.free(cwd);
    std.debug.assert(cwd.len > 0);

    const exe = resolveMatchaExeAlloc(allocator, io, inputs, cwd) catch |err| {
        try stderr.print("Cannot resolve Matcha executable: {s}\n", .{@errorName(err)});
        return err;
    };
    defer allocator.free(exe);
    std.debug.assert(exe.len > 0);

    const ignore_file = try resolveGitIgnoreFileAlloc(allocator, io, inputs, cwd, stderr);
    defer allocator.free(ignore_file);
    std.debug.assert(ignore_file.len > 0);

    var codex_prepared: ?PreparedFile = null;
    defer if (codex_prepared) |prepared| freePrepared(allocator, prepared);
    var droid_prepared: ?PreparedFile = null;
    defer if (droid_prepared) |prepared| freePrepared(allocator, prepared);
    var agy_prepared: ?PreparedFile = null;
    defer if (agy_prepared) |prepared| freePrepared(allocator, prepared);

    for (targets) |target| {
        switch (target) {
            .codex => {
                if (codex_prepared == null)
                    codex_prepared = try enableCodex(allocator, io, inputs, cwd, exe, stderr);
            },
            .droid => {
                if (droid_prepared == null)
                    droid_prepared = try enableDroid(allocator, io, inputs, cwd, exe, stderr);
            },
            .agy => {
                if (agy_prepared == null)
                    agy_prepared = try enableAgy(allocator, io, inputs, cwd, exe, stderr);
            },
        }
    }

    try updateIgnoreFile(allocator, io, true, ignore_file, stdout, stderr);
    try reportTarget(allocator, io, .codex, codex_prepared, true, stdout, stderr);
    try reportTarget(allocator, io, .droid, droid_prepared, true, stdout, stderr);
    try reportTarget(allocator, io, .agy, agy_prepared, true, stdout, stderr);
}

fn enableCodex(
    allocator: std.mem.Allocator,
    io: std.Io,
    inputs: InstallInputs,
    cwd: []const u8,
    matcha_exe: []const u8,
    stderr: *std.Io.Writer,
) !PreparedFile {
    std.debug.assert(cwd.len > 0);
    std.debug.assert(matcha_exe.len > 0);
    const hook_command = try hookCommandAlloc(allocator, matcha_exe, .codex);
    defer allocator.free(hook_command);
    std.debug.assert(hook_command.len > matcha_exe.len);
    const hooks_path = codexHooksPathAlloc(allocator, inputs.environment, cwd) catch |err| {
        try stderr.print("Cannot resolve Codex hooks path: {s}\n", .{@errorName(err)});
        return err;
    };
    errdefer allocator.free(hooks_path);
    std.debug.assert(hooks_path.len > 0);
    const hooks_existing = readOptionalFileAlloc(
        allocator,
        io,
        hooks_path,
        stderr,
    ) catch |err| switch (err) {
        error.FileNotFound => try allocator.dupe(u8, "{}"),
        else => return err,
    };
    errdefer allocator.free(hooks_existing);
    const hooks_desired = try mergeCodexHooksAlloc(
        allocator,
        hooks_existing,
        hook_command,
        hooks_path,
        stderr,
    );
    return .{ .path = hooks_path, .existing = hooks_existing, .desired = hooks_desired };
}

fn enableDroid(
    allocator: std.mem.Allocator,
    io: std.Io,
    inputs: InstallInputs,
    cwd: []const u8,
    matcha_exe: []const u8,
    stderr: *std.Io.Writer,
) !PreparedFile {
    std.debug.assert(cwd.len > 0);
    std.debug.assert(matcha_exe.len > 0);
    const hook_command = try hookCommandAlloc(allocator, matcha_exe, .droid);
    defer allocator.free(hook_command);
    std.debug.assert(hook_command.len > matcha_exe.len);
    const hooks_path = droidHooksPathAlloc(allocator, io, inputs.environment, cwd) catch |err| {
        try stderr.print("Cannot resolve Droid hooks path: {s}\n", .{@errorName(err)});
        return err;
    };
    errdefer allocator.free(hooks_path);
    std.debug.assert(hooks_path.len > 0);
    const settings_path = droidSettingsPathAlloc(allocator, inputs.environment, cwd) catch |err| {
        try stderr.print(
            "Cannot resolve Droid settings path: {s}\n",
            .{@errorName(err)},
        );
        return err;
    };
    defer allocator.free(settings_path);
    const hooks_existing = readOptionalFileAlloc(
        allocator,
        io,
        hooks_path,
        stderr,
    ) catch |err| switch (err) {
        error.FileNotFound => try allocator.dupe(u8, "{}"),
        else => return err,
    };
    errdefer allocator.free(hooks_existing);
    const settings_existing: ?[]u8 = readOptionalFileAlloc(
        allocator,
        io,
        settings_path,
        stderr,
    ) catch |err| switch (err) {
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
    return .{ .path = hooks_path, .existing = hooks_existing, .desired = hooks_desired };
}

fn enableAgy(
    allocator: std.mem.Allocator,
    io: std.Io,
    inputs: InstallInputs,
    cwd: []const u8,
    matcha_exe: []const u8,
    stderr: *std.Io.Writer,
) !PreparedFile {
    std.debug.assert(cwd.len > 0);
    std.debug.assert(matcha_exe.len > 0);
    const session_start_command = try agyHookCommandAlloc(
        allocator,
        matcha_exe,
        agy_session_start_command,
    );
    defer allocator.free(session_start_command);
    const pre_invocation_command = try agyHookCommandAlloc(
        allocator,
        matcha_exe,
        agy_pre_invocation_command,
    );
    defer allocator.free(pre_invocation_command);
    std.debug.assert(session_start_command.len > matcha_exe.len);
    std.debug.assert(pre_invocation_command.len > matcha_exe.len);
    const hooks_path = agyHooksPathAlloc(allocator, inputs.environment, cwd) catch |err| {
        try stderr.print("Cannot resolve agy hooks path: {s}\n", .{@errorName(err)});
        return err;
    };
    errdefer allocator.free(hooks_path);
    std.debug.assert(hooks_path.len > 0);
    const hooks_existing = readOptionalFileAlloc(
        allocator,
        io,
        hooks_path,
        stderr,
    ) catch |err| switch (err) {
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
    return .{ .path = hooks_path, .existing = hooks_existing, .desired = hooks_desired };
}

fn freePrepared(allocator: std.mem.Allocator, prepared: PreparedFile) void {
    std.debug.assert(prepared.path.len > 0);
    std.debug.assert(prepared.existing.len <= max_file_bytes);
    allocator.free(prepared.path);
    allocator.free(prepared.existing);
    allocator.free(prepared.desired);
}

fn updateIgnoreFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    append_pattern: bool,
    ignore_file: []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    std.debug.assert(ignore_file.len > 0);
    const existing = readOptionalFileAlloc(
        allocator,
        io,
        ignore_file,
        stderr,
    ) catch |err| switch (err) {
        error.FileNotFound => try allocator.dupe(u8, ""),
        else => return err,
    };
    defer allocator.free(existing);
    const desired = if (append_pattern)
        try appendIgnorePatternAlloc(allocator, existing)
    else
        try removeIgnorePatternAlloc(allocator, existing);
    defer allocator.free(desired);
    std.debug.assert(desired.len <= max_file_bytes + ignore_pattern.len + 4);
    const state = try writePreparedFile(allocator, io, .{
        .path = ignore_file,
        .existing = existing,
        .desired = desired,
    }, stderr);
    try stdout.print("{s} {s}\n", .{ stateLabel(state), ignore_file });
}

fn reportTarget(
    allocator: std.mem.Allocator,
    io: std.Io,
    target: Target,
    prepared: ?PreparedFile,
    enable_mode: bool,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    std.debug.assert(target == .codex or target == .droid or target == .agy);
    const value = prepared orelse return;
    std.debug.assert(value.path.len > 0);
    std.debug.assert(value.existing.len <= max_file_bytes);
    const state = try writePreparedFile(allocator, io, value, stderr);
    try stdout.print("{s} {s}\n", .{ stateLabel(state), value.path });
    try stdout.writeAll(targetMessage(target, enable_mode, state));
}

fn targetMessage(target: Target, enable_mode: bool, state: FileState) []const u8 {
    const written = state == .written;
    const message = switch (target) {
        .codex => if (written)
            if (enable_mode)
                "Codex native trust activation is still required. Open " ++
                    "/hooks in Codex to review and trust the Matcha hooks.\n"
            else
                "Codex hook registration removed. Trusted entries may remain " ++
                    "in /hooks.\n"
        else if (enable_mode)
            "Codex hook registration was already present. Native trust " ++
                "activation still uses /hooks in Codex.\n"
        else
            "Codex hook registration was not present.\n",
        .droid => if (written)
            if (enable_mode)
                "Droid reloads user hooks when the file changes. Review the " ++
                    "active hooks in /hooks.\n"
            else
                "Droid hook registration removed. Review the active hooks in " ++
                    "/hooks.\n"
        else if (enable_mode)
            "Droid hook registration was already present. Review the " ++
                "active hooks in /hooks.\n"
        else
            "Droid hook registration was not present.\n",
        .agy => if (written)
            if (enable_mode)
                "Antigravity CLI loads user hooks from this file. Review the " ++
                    "active hooks with /hooks in agy.\n"
            else
                "agy hook registration removed. Review the active hooks with " ++
                    "/hooks in agy.\n"
        else if (enable_mode)
            "agy hook registration was already present. Review the active " ++
                "hooks with /hooks in agy.\n"
        else
            "agy hook registration was not present.\n",
    };
    std.debug.assert(message.len > 0);
    return message;
}

pub fn disable(
    allocator: std.mem.Allocator,
    io: std.Io,
    inputs: InstallInputs,
    targets: []const Target,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    std.debug.assert(targets.len <= std.math.maxInt(u32));
    if (targets.len == 0) return;

    const cwd = resolveCwdAlloc(allocator, io, inputs.cwd) catch |err| {
        try stderr.print("Cannot resolve disable working directory: {s}\n", .{@errorName(err)});
        return err;
    };
    defer allocator.free(cwd);
    std.debug.assert(cwd.len > 0);

    const ignore_file = try resolveGitIgnoreFileAlloc(allocator, io, inputs, cwd, stderr);
    defer allocator.free(ignore_file);
    std.debug.assert(ignore_file.len > 0);

    var codex_prepared: ?PreparedFile = null;
    defer if (codex_prepared) |prepared| freePrepared(allocator, prepared);
    var droid_prepared: ?PreparedFile = null;
    defer if (droid_prepared) |prepared| freePrepared(allocator, prepared);
    var agy_prepared: ?PreparedFile = null;
    defer if (agy_prepared) |prepared| freePrepared(allocator, prepared);

    for (targets) |target| {
        switch (target) {
            .codex => {
                if (codex_prepared == null)
                    codex_prepared = try disableCodex(allocator, io, inputs, cwd, stderr);
            },
            .droid => {
                if (droid_prepared == null)
                    droid_prepared = try disableDroid(allocator, io, inputs, cwd, stderr);
            },
            .agy => {
                if (agy_prepared == null)
                    agy_prepared = try disableAgy(allocator, io, inputs, cwd, stderr);
            },
        }
    }

    try updateIgnoreFile(allocator, io, false, ignore_file, stdout, stderr);
    try reportTarget(allocator, io, .codex, codex_prepared, false, stdout, stderr);
    try reportTarget(allocator, io, .droid, droid_prepared, false, stdout, stderr);
    try reportTarget(allocator, io, .agy, agy_prepared, false, stdout, stderr);
}

fn disableCodex(
    allocator: std.mem.Allocator,
    io: std.Io,
    inputs: InstallInputs,
    cwd: []const u8,
    stderr: *std.Io.Writer,
) !PreparedFile {
    std.debug.assert(cwd.len > 0);
    const hooks_path = codexHooksPathAlloc(allocator, inputs.environment, cwd) catch |err| {
        try stderr.print("Cannot resolve Codex hooks path: {s}\n", .{@errorName(err)});
        return err;
    };
    errdefer allocator.free(hooks_path);
    std.debug.assert(hooks_path.len > 0);
    const hooks_existing = readOptionalFileAlloc(
        allocator,
        io,
        hooks_path,
        stderr,
    ) catch |err| switch (err) {
        error.FileNotFound => try allocator.dupe(u8, "{}"),
        else => return err,
    };
    errdefer allocator.free(hooks_existing);
    std.debug.assert(hooks_existing.len <= max_file_bytes);
    const hooks_desired = try removeCodexHooksAlloc(
        allocator,
        hooks_existing,
        hooks_path,
        stderr,
    );
    return .{ .path = hooks_path, .existing = hooks_existing, .desired = hooks_desired };
}

fn disableDroid(
    allocator: std.mem.Allocator,
    io: std.Io,
    inputs: InstallInputs,
    cwd: []const u8,
    stderr: *std.Io.Writer,
) !PreparedFile {
    std.debug.assert(cwd.len > 0);
    const hooks_path = droidHooksPathAlloc(allocator, io, inputs.environment, cwd) catch |err| {
        try stderr.print("Cannot resolve Droid hooks path: {s}\n", .{@errorName(err)});
        return err;
    };
    errdefer allocator.free(hooks_path);
    std.debug.assert(hooks_path.len > 0);
    const hooks_existing = readOptionalFileAlloc(
        allocator,
        io,
        hooks_path,
        stderr,
    ) catch |err| switch (err) {
        error.FileNotFound => try allocator.dupe(u8, "{}"),
        else => return err,
    };
    errdefer allocator.free(hooks_existing);
    std.debug.assert(hooks_existing.len <= max_file_bytes);
    const hooks_desired = try removeDroidHooksAlloc(
        allocator,
        hooks_existing,
        hooks_path,
        stderr,
    );
    return .{ .path = hooks_path, .existing = hooks_existing, .desired = hooks_desired };
}

fn disableAgy(
    allocator: std.mem.Allocator,
    io: std.Io,
    inputs: InstallInputs,
    cwd: []const u8,
    stderr: *std.Io.Writer,
) !PreparedFile {
    std.debug.assert(cwd.len > 0);
    const hooks_path = agyHooksPathAlloc(allocator, inputs.environment, cwd) catch |err| {
        try stderr.print("Cannot resolve agy hooks path: {s}\n", .{@errorName(err)});
        return err;
    };
    errdefer allocator.free(hooks_path);
    std.debug.assert(hooks_path.len > 0);
    const hooks_existing = readOptionalFileAlloc(
        allocator,
        io,
        hooks_path,
        stderr,
    ) catch |err| switch (err) {
        error.FileNotFound => try allocator.dupe(u8, "{}"),
        else => return err,
    };
    errdefer allocator.free(hooks_existing);
    std.debug.assert(hooks_existing.len <= max_file_bytes);
    const hooks_desired = try removeAgyHooksAlloc(
        allocator,
        hooks_existing,
        hooks_path,
        stderr,
    );
    return .{ .path = hooks_path, .existing = hooks_existing, .desired = hooks_desired };
}

fn stateLabel(state: FileState) []const u8 {
    const label = switch (state) {
        .written => "Wrote",
        .unchanged => "Unchanged",
    };
    std.debug.assert(label.len > 0);
    return label;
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
        std.debug.assert(targets.items.len == 1);
    }
    if (try droidInstalled(allocator, io, environment)) {
        try targets.append(allocator, .droid);
    }
    if (try agyInstalled(allocator, io, environment)) {
        try targets.append(allocator, .agy);
    }
    std.debug.assert(targets.items.len <= 3);
    const owned = try targets.toOwnedSlice(allocator);
    std.debug.assert(owned.len <= 3);
    return owned;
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
        std.debug.assert(codex_home.len > home.len);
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
        std.debug.assert(factory_home.len > home.len);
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
        std.debug.assert(gemini_home.len > home.len);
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
    std.debug.assert(name.len > 0);
    const search_path = environment.get("PATH") orelse return false;
    var dirs = std.mem.splitScalar(u8, search_path, std.fs.path.delimiter);
    while (dirs.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = try std.fs.path.join(allocator, &.{ dir, name });
        defer allocator.free(candidate);
        std.debug.assert(candidate.len > name.len);
        const stat = std.Io.Dir.cwd().statFile(io, candidate, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        if (stat.kind == .file) {
            if (builtin.os.tag == .windows or
                (@backingInt(stat.permissions) & 0o111) != 0) return true;
        }
    }
    return false;
}

pub fn hookCommandAlloc(
    allocator: std.mem.Allocator,
    matcha_exe: []const u8,
    target: Target,
) ![]u8 {
    std.debug.assert(matcha_exe.len > 0);
    const quoted = try shellQuoteAlloc(allocator, matcha_exe);
    defer allocator.free(quoted);
    const command = try std.fmt.allocPrint(allocator, "{s} etiquette hook {s}", .{
        quoted,
        target.name(),
    });
    std.debug.assert(command.len > quoted.len);
    return command;
}

pub fn agyHookCommandAlloc(
    allocator: std.mem.Allocator,
    matcha_exe: []const u8,
    command: []const u8,
) ![]u8 {
    std.debug.assert(matcha_exe.len > 0);
    std.debug.assert(command.len > 0);
    const quoted = try shellQuoteAlloc(allocator, matcha_exe);
    defer allocator.free(quoted);
    const result = try std.fmt.allocPrint(allocator, "{s} etiquette hook agy {s}", .{
        quoted,
        command,
    });
    std.debug.assert(result.len > quoted.len);
    return result;
}

fn shellQuoteAlloc(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    std.debug.assert(value.len <= std.math.maxInt(u32));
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
    const quoted = try out.toOwnedSlice(allocator);
    std.debug.assert(quoted.len >= value.len + 2);
    std.debug.assert(quoted[0] == '\'');
    std.debug.assert(quoted[quoted.len - 1] == '\'');
    return quoted;
}

pub fn appendIgnorePatternAlloc(allocator: std.mem.Allocator, existing: []const u8) ![]u8 {
    std.debug.assert(existing.len <= std.math.maxInt(u32));
    if (hasIgnorePattern(existing)) {
        const duplicate = try allocator.dupe(u8, existing);
        std.debug.assert(duplicate.len == existing.len);
        return duplicate;
    }

    const newline = newlineStyle(existing);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, existing);
    if (existing.len > 0 and existing[existing.len - 1] != '\n') {
        try out.appendSlice(allocator, newline);
    }
    try out.appendSlice(allocator, ignore_pattern);
    try out.appendSlice(allocator, newline);
    const result = try out.toOwnedSlice(allocator);
    std.debug.assert(result.len > existing.len);
    std.debug.assert(hasIgnorePattern(result));
    return result;
}

pub fn removeIgnorePatternAlloc(allocator: std.mem.Allocator, existing: []const u8) ![]u8 {
    std.debug.assert(existing.len <= std.math.maxInt(u32));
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
    const result = try out.toOwnedSlice(allocator);
    std.debug.assert(result.len <= existing.len);
    std.debug.assert(!hasIgnorePattern(result));
    return result;
}

fn hasIgnorePattern(existing: []const u8) bool {
    std.debug.assert(existing.len <= std.math.maxInt(u32));
    var lines = std.mem.splitScalar(u8, existing, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, std.mem.trim(u8, line, " \t\r"), ignore_pattern)) return true;
    }
    return false;
}

fn newlineStyle(existing: []const u8) []const u8 {
    std.debug.assert(existing.len <= std.math.maxInt(u32));
    const newline = if (std.mem.indexOf(u8, existing, "\r\n") != null) "\r\n" else "\n";
    std.debug.assert(newline.len == 1 or newline.len == 2);
    return newline;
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
    std.debug.assert(hook_command.len > 0);
    std.debug.assert(hooks_path.len > 0);
    std.debug.assert(settings_path.len > 0);
    std.debug.assert(settings_existing == null or settings_existing.?.len <= max_file_bytes);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var document = try parseHookObject(a, existing, "Droid hooks file", hooks_path, stderr);
    defer document.deinit();
    const hooks = &document.value.object;
    std.debug.assert(document.value == .object);

    var settings_document: ?std.json.Parsed(std.json.Value) = null;
    defer if (settings_document) |*settings| settings.deinit();
    if (settings_existing) |settings_bytes| {
        std.debug.assert(settings_bytes.len <= max_file_bytes);
        settings_document = try parseHookObject(
            a,
            settings_bytes,
            "Droid settings file",
            settings_path,
            stderr,
        );
    }
    if (settings_document) |*settings| {
        try importSettingsHooks(a, hooks, settings, settings_path, stderr);
    }

    try mergeCommandEvent(
        a,
        hooks,
        codex_session_start,
        hook_command,
        .droid,
        hooks_path,
        codex_session_start,
        stderr,
    );
    try mergeCommandEvent(
        a,
        hooks,
        codex_user_prompt_submit,
        hook_command,
        .droid,
        hooks_path,
        codex_user_prompt_submit,
        stderr,
    );

    return std.json.Stringify.valueAlloc(allocator, document.value, .{});
}

fn importSettingsHooks(
    arena: std.mem.Allocator,
    hooks: *std.json.ObjectMap,
    settings_document: *std.json.Parsed(std.json.Value),
    settings_path: []const u8,
    stderr: *std.Io.Writer,
) !void {
    std.debug.assert(settings_path.len > 0);
    std.debug.assert(settings_document.value == .object);
    const settings_hooks = settings_document.value.object.getPtr("hooks") orelse return;
    if (settings_hooks.* != .object) {
        try stderr.print(
            "Invalid Droid settings file {s}: hooks must be an object\n",
            .{settings_path},
        );
        return error.InvalidHooksShape;
    }
    for ([_][]const u8{ codex_session_start, codex_user_prompt_submit }) |event_name| {
        if (hooks.getPtr(event_name) != null) continue;
        const settings_event = settings_hooks.object.getPtr(event_name) orelse continue;
        if (settings_event.* != .array) {
            try stderr.print(
                "Invalid Droid settings file {s}: hooks.{s} must be an array\n",
                .{ settings_path, event_name },
            );
            return error.InvalidHooksShape;
        }
        try hooks.put(arena, event_name, .{ .array = settings_event.array });
    }
}

pub fn removeDroidHooksAlloc(
    allocator: std.mem.Allocator,
    existing: []const u8,
    hooks_path: []const u8,
    stderr: *std.Io.Writer,
) ![]u8 {
    std.debug.assert(hooks_path.len > 0);
    var document = try parseHookObject(allocator, existing, "Droid hooks file", hooks_path, stderr);
    defer document.deinit();
    std.debug.assert(document.value == .object);

    var removed = false;
    for ([_][]const u8{ codex_session_start, codex_user_prompt_submit }) |event_name| {
        if (try removeCommandEvent(
            &document.value.object,
            event_name,
            .droid,
            hooks_path,
            event_name,
            stderr,
        )) removed = true;
    }
    if (!removed) {
        const unchanged = try allocator.dupe(u8, existing);
        std.debug.assert(unchanged.len == existing.len);
        return unchanged;
    }

    return std.json.Stringify.valueAlloc(allocator, document.value, .{});
}

pub fn removeCodexHooksAlloc(
    allocator: std.mem.Allocator,
    existing: []const u8,
    hooks_path: []const u8,
    stderr: *std.Io.Writer,
) ![]u8 {
    std.debug.assert(hooks_path.len > 0);
    var document = try parseHookObject(allocator, existing, "Codex hooks file", hooks_path, stderr);
    defer document.deinit();
    std.debug.assert(document.value == .object);

    const arena = document.arena.allocator();
    var removed = false;
    if (document.value.object.getPtr("hooks")) |hooks_value| {
        if (hooks_value.* != .object) {
            try stderr.print(
                "Invalid Codex hooks file {s}: hooks must be an object\n",
                .{hooks_path},
            );
            return error.InvalidHooksShape;
        }
        const hooks = &hooks_value.object;
        for ([_][]const u8{ codex_session_start, codex_user_prompt_submit }) |event_name| {
            const event_path = try std.fmt.allocPrint(arena, "hooks.{s}", .{event_name});
            if (try removeCommandEvent(
                hooks,
                event_name,
                .codex,
                hooks_path,
                event_path,
                stderr,
            )) removed = true;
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
    std.debug.assert(hook_command.len > 0);
    std.debug.assert(hooks_path.len > 0);
    var document = try parseHookObject(allocator, existing, "Codex hooks file", hooks_path, stderr);
    defer document.deinit();
    std.debug.assert(document.value == .object);

    const arena = document.arena.allocator();
    var hooks: std.json.ObjectMap = .empty;
    if (document.value.object.getPtr("hooks")) |existing_hooks| {
        if (existing_hooks.* != .object) {
            try stderr.print(
                "Invalid Codex hooks file {s}: hooks must be an object\n",
                .{hooks_path},
            );
            return error.InvalidHooksShape;
        }
        hooks = existing_hooks.object;
    }

    try mergeCommandEvent(
        arena,
        &hooks,
        codex_session_start,
        hook_command,
        .codex,
        hooks_path,
        "hooks.SessionStart",
        stderr,
    );
    try mergeCommandEvent(
        arena,
        &hooks,
        codex_user_prompt_submit,
        hook_command,
        .codex,
        hooks_path,
        "hooks.UserPromptSubmit",
        stderr,
    );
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
    std.debug.assert(commands.session_start.len > 0);
    std.debug.assert(commands.pre_invocation.len > 0);
    std.debug.assert(hooks_path.len > 0);
    var document = try parseHookObject(allocator, existing, "agy hooks file", hooks_path, stderr);
    defer document.deinit();
    std.debug.assert(document.value == .object);
    const arena = document.arena.allocator();
    const groups = &document.value.object;

    var iterator = groups.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.* != .object) {
            try stderr.print(
                "Invalid agy hooks file {s}: group {s} must be an object\n",
                .{ hooks_path, entry.key_ptr.* },
            );
            return error.InvalidHooksShape;
        }
        _ = try removeMatchaAgyHandlers(
            &entry.value_ptr.object,
            entry.key_ptr.*,
            hooks_path,
            stderr,
        );
    }

    if (groups.getPtr(agy_group_name) == null) {
        try groups.put(arena, agy_group_name, .{ .object = .empty });
    }
    const group = &groups.getPtr(agy_group_name).?.object;
    try appendAgyHandler(
        arena,
        group,
        agy_session_start,
        commands.session_start,
        hooks_path,
        stderr,
    );
    try appendAgyHandler(
        arena,
        group,
        agy_pre_invocation,
        commands.pre_invocation,
        hooks_path,
        stderr,
    );

    return std.json.Stringify.valueAlloc(allocator, document.value, .{});
}

pub fn removeAgyHooksAlloc(
    allocator: std.mem.Allocator,
    existing: []const u8,
    hooks_path: []const u8,
    stderr: *std.Io.Writer,
) ![]u8 {
    std.debug.assert(hooks_path.len > 0);
    var document = try parseHookObject(allocator, existing, "agy hooks file", hooks_path, stderr);
    defer document.deinit();
    std.debug.assert(document.value == .object);
    const groups = &document.value.object;

    var removed = false;
    var iterator = groups.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.* != .object) {
            try stderr.print(
                "Invalid agy hooks file {s}: group {s} must be an object\n",
                .{ hooks_path, entry.key_ptr.* },
            );
            return error.InvalidHooksShape;
        }
        if (try removeMatchaAgyHandlers(
            &entry.value_ptr.object,
            entry.key_ptr.*,
            hooks_path,
            stderr,
        )) removed = true;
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
    std.debug.assert(event_index >= group.count());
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
    std.debug.assert(group_name.len > 0);
    std.debug.assert(hooks_path.len > 0);
    var removed = false;
    for (agy_event_names) |event_name| {
        const event = group.getPtr(event_name) orelse continue;
        if (event.* != .array) {
            try stderr.print(
                "Invalid agy hooks file {s}: {s}.{s} must be an array\n",
                .{ hooks_path, group_name, event_name },
            );
            return error.InvalidHooksShape;
        }
        var group_index: usize = 0;
        while (group_index < event.array.items.len) {
            const entry = &event.array.items[group_index];
            if (entry.* != .object) {
                try stderr.print(
                    "Invalid agy hooks file {s}: {s}.{s} entries must be objects\n",
                    .{ hooks_path, group_name, event_name },
                );
                return error.InvalidHooksShape;
            }

            if (entry.object.getPtr("hooks")) |handlers| {
                if (handlers.* != .array) {
                    try stderr.print(
                        "Invalid agy hooks file {s}: {s}.{s}[].hooks must be an array\n",
                        .{ hooks_path, group_name, event_name },
                    );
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
    std.debug.assert(event_name.len > 0);
    std.debug.assert(hook_command.len > 0);
    std.debug.assert(hooks_path.len > 0);
    if (group.getPtr(event_name) == null) {
        try group.put(allocator, event_name, .{ .array = .init(allocator) });
    }
    const event = group.getPtr(event_name).?;
    if (event.* != .array) {
        try stderr.print(
            "Invalid agy hooks file {s}: {s}.{s} must be an array\n",
            .{ hooks_path, agy_group_name, event_name },
        );
        return error.InvalidHooksShape;
    }

    var handler: std.json.ObjectMap = .empty;
    try handler.put(allocator, "type", .{ .string = "command" });
    try handler.put(allocator, "command", .{ .string = hook_command });
    try event.array.append(.{ .object = handler });
    std.debug.assert(event.array.items.len > 0);
}

fn isMatchaAgyHook(command: ?std.json.Value) bool {
    const value = command orelse return false;
    if (value != .string) return false;
    const trimmed = std.mem.trim(u8, value.string, " \t\r\n");
    std.debug.assert(trimmed.len <= value.string.len);
    const base = "etiquette hook agy";

    const start = if (std.mem.startsWith(u8, trimmed, base))
        0
    else if (std.mem.lastIndexOf(u8, trimmed, " etiquette hook agy")) |index|
        index + 1
    else
        return false;

    std.debug.assert(start + base.len <= trimmed.len);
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
    std.debug.assert(label.len > 0);
    std.debug.assert(file_path.len > 0);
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
    std.debug.assert(document.value == .object);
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
    std.debug.assert(event_name.len > 0);
    std.debug.assert(hook_command.len > 0);
    std.debug.assert(event_path.len > 0);
    if (hooks.getPtr(event_name) == null) {
        try hooks.put(allocator, event_name, .{ .array = .init(allocator) });
    }
    const event = hooks.getPtr(event_name).?;
    if (event.* != .array) {
        try reportInvalidShape(stderr, target, hooks_path, event_path, " must be an array");
        return error.InvalidHooksShape;
    }

    var first_matcha = false;
    var group_index: usize = 0;
    while (group_index < event.array.items.len) : (group_index += 1) {
        var group = &event.array.items[group_index];
        if (group.* != .object) {
            try reportInvalidShape(
                stderr,
                target,
                hooks_path,
                event_path,
                " entries must be objects",
            );
            return error.InvalidHooksShape;
        }
        if (group.object.getPtr("hooks") == null) {
            try group.object.put(allocator, "hooks", .{ .array = .init(allocator) });
        }
        const handlers = group.object.getPtr("hooks").?;
        if (handlers.* != .array) {
            try reportInvalidShape(
                stderr,
                target,
                hooks_path,
                event_path,
                "[].hooks must be an array",
            );
            return error.InvalidHooksShape;
        }
        try mergeHandlers(allocator, handlers, hook_command, target, &first_matcha);
    }

    if (first_matcha) return;
    try appendMatchaGroup(allocator, event, hook_command);
}

fn reportInvalidShape(
    stderr: *std.Io.Writer,
    target: Target,
    hooks_path: []const u8,
    event_path: []const u8,
    suffix: []const u8,
) !void {
    std.debug.assert(hooks_path.len > 0);
    std.debug.assert(event_path.len > 0);
    std.debug.assert(suffix.len > 0);
    try stderr.print(
        "Invalid {s} hooks file {s}: {s}{s}\n",
        .{ targetLabel(target), hooks_path, event_path, suffix },
    );
}

fn mergeHandlers(
    allocator: std.mem.Allocator,
    handlers: *std.json.Value,
    hook_command: []const u8,
    target: Target,
    first_matcha: *bool,
) !void {
    std.debug.assert(handlers.* == .array);
    std.debug.assert(hook_command.len > 0);
    var handler_index: usize = 0;
    while (handler_index < handlers.array.items.len) {
        const handler = &handlers.array.items[handler_index];
        if (handler.* == .object and isMatchaHook(handler.object.get("command"), target)) {
            if (!first_matcha.*) {
                first_matcha.* = true;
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

fn appendMatchaGroup(
    allocator: std.mem.Allocator,
    event: *std.json.Value,
    hook_command: []const u8,
) !void {
    std.debug.assert(event.* == .array);
    std.debug.assert(hook_command.len > 0);
    var handler: std.json.ObjectMap = .empty;
    try handler.put(allocator, "type", .{ .string = "command" });
    try handler.put(allocator, "command", .{ .string = hook_command });
    var group: std.json.ObjectMap = .empty;
    try group.put(allocator, "hooks", .{ .array = .init(allocator) });
    const handlers = group.getPtr("hooks").?;
    std.debug.assert(handlers.* == .array);
    try handlers.array.append(.{ .object = handler });
    try event.array.append(.{ .object = group });
    std.debug.assert(event.array.items.len > 0);
}

fn removeCommandEvent(
    hooks: *std.json.ObjectMap,
    event_name: []const u8,
    target: Target,
    hooks_path: []const u8,
    event_path: []const u8,
    stderr: *std.Io.Writer,
) !bool {
    std.debug.assert(event_name.len > 0);
    std.debug.assert(event_path.len > 0);
    const event = hooks.getPtr(event_name) orelse return false;
    if (event.* != .array) {
        try stderr.print(
            "Invalid {s} hooks file {s}: {s} must be an array\n",
            .{ targetLabel(target), hooks_path, event_path },
        );
        return error.InvalidHooksShape;
    }

    var removed = false;
    var group_index: usize = 0;
    while (group_index < event.array.items.len) {
        var group = &event.array.items[group_index];
        if (group.* != .object) {
            try stderr.print(
                "Invalid {s} hooks file {s}: {s} entries must be objects\n",
                .{ targetLabel(target), hooks_path, event_path },
            );
            return error.InvalidHooksShape;
        }
        const handlers = group.object.getPtr("hooks") orelse {
            group_index += 1;
            continue;
        };
        if (handlers.* != .array) {
            try stderr.print(
                "Invalid {s} hooks file {s}: {s}[].hooks must be an array\n",
                .{ targetLabel(target), hooks_path, event_path },
            );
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
    const label = switch (target) {
        .codex => "Codex",
        .droid => "Droid",
        .agy => "agy",
    };
    std.debug.assert(label.len > 0);
    return label;
}

fn isMatchaHook(command: ?std.json.Value, target: Target) bool {
    const value = command orelse return false;
    if (value != .string) return false;
    const trimmed = std.mem.trim(u8, value.string, " \t\r\n");
    std.debug.assert(trimmed.len <= value.string.len);
    const suffix = switch (target) {
        .codex => "etiquette hook codex",
        .droid => "etiquette hook droid",
        .agy => "etiquette hook agy",
    };
    std.debug.assert(suffix.len > 0);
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
    std.debug.assert(file_path.len > 0);
    const stat = std.Io.Dir.cwd().statFile(
        io,
        file_path,
        .{ .follow_symlinks = false },
    ) catch |err| switch (err) {
        error.FileNotFound => return allocator.dupe(u8, file_path),
        else => return err,
    };
    if (stat.kind != .sym_link) return allocator.dupe(u8, file_path);

    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const target = buffer[0..try std.Io.Dir.cwd().readLink(io, file_path, &buffer)];
    std.debug.assert(target.len <= buffer.len);
    if (std.fs.path.isAbsolute(target)) return allocator.dupe(u8, target);
    const parent = path.parentDirectory(file_path) orelse ".";
    const resolved = try std.fs.path.join(allocator, &.{ parent, target });
    std.debug.assert(resolved.len > parent.len);
    return resolved;
}

fn writeFileAtomic(
    allocator: std.mem.Allocator,
    io: std.Io,
    file_path: []const u8,
    bytes: []const u8,
    permissions: ?std.Io.File.Permissions,
) !void {
    std.debug.assert(file_path.len > 0);
    const parent = path.parentDirectory(file_path) orelse ".";
    std.debug.assert(parent.len > 0);
    try std.Io.Dir.cwd().createDirPath(io, parent);

    const temp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{file_path});
    defer allocator.free(temp_path);
    std.debug.assert(temp_path.len > file_path.len);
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
    std.debug.assert(file_path.len > 0);
    const bytes = std.Io.Dir.cwd().readFileAlloc(
        io,
        file_path,
        allocator,
        .limited(max_file_bytes),
    ) catch |err| {
        if (err != error.FileNotFound) {
            try stderr.print("Cannot read {s}: {s}\n", .{ file_path, @errorName(err) });
        }
        return err;
    };
    std.debug.assert(bytes.len <= max_file_bytes);
    return bytes;
}

fn resolveGitIgnoreFileAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    inputs: InstallInputs,
    cwd: []const u8,
    stderr: *std.Io.Writer,
) ![]u8 {
    std.debug.assert(inputs.git_program.len > 0);
    std.debug.assert(cwd.len > 0);
    const configured = (try queryGitExcludeAlloc(allocator, io, inputs, cwd, stderr)) orelse
        return defaultExcludePathAlloc(allocator, inputs, cwd, stderr);
    std.debug.assert(configured.len > 0);
    std.debug.assert(configured.len <= std.math.maxInt(u32));
    return configured;
}

fn queryGitExcludeAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    inputs: InstallInputs,
    cwd: []const u8,
    stderr: *std.Io.Writer,
) !?[]u8 {
    std.debug.assert(inputs.git_program.len > 0);
    std.debug.assert(cwd.len > 0);
    const result = std.process.run(allocator, io, .{
        .argv = &.{
            inputs.git_program,
            "config",
            "--global",
            "--path",
            "--get",
            "core.excludesFile",
        },
        .cwd = .{ .path = cwd },
        .environ_map = inputs.environment,
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch |err| {
        try stderr.print(
            "Cannot resolve Git exclude file: cannot run {s}: {s}\n",
            .{ inputs.git_program, @errorName(err) },
        );
        return error.InvalidGitConfig;
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    if (result.term == .exited and result.term.exited == 0) {
        const configured = std.mem.trim(u8, result.stdout, " \t\r\n");
        if (configured.len == 0) return null;
        std.debug.assert(configured.len <= result.stdout.len);
        const expanded = try expandPathFromEnvironmentAlloc(
            allocator,
            inputs.environment,
            configured,
        );
        defer allocator.free(expanded);
        return try makeAbsoluteAlloc(allocator, cwd, expanded);
    }
    if (result.term == .exited and result.term.exited == 1) return null;

    const diagnostic = std.mem.trim(u8, result.stderr, " \t\r\n");
    if (diagnostic.len > 0) {
        try stderr.print("Cannot resolve Git exclude file: {s}\n", .{diagnostic});
    } else {
        try stderr.print(
            "Cannot resolve Git exclude file: git exited with {}\n",
            .{result.term},
        );
    }
    return error.InvalidGitConfig;
}

fn defaultExcludePathAlloc(
    allocator: std.mem.Allocator,
    inputs: InstallInputs,
    cwd: []const u8,
    stderr: *std.Io.Writer,
) ![]u8 {
    std.debug.assert(cwd.len > 0);
    if (nonEmpty(inputs.environment.get("XDG_CONFIG_HOME"))) {
        const configured = try expandPathFromEnvironmentAlloc(
            allocator,
            inputs.environment,
            inputs.environment.get("XDG_CONFIG_HOME").?,
        );
        defer allocator.free(configured);
        const default_path = try std.fs.path.join(allocator, &.{ configured, "git", "ignore" });
        defer allocator.free(default_path);
        return try makeAbsoluteAlloc(allocator, cwd, default_path);
    }
    const home = try homeFromEnvironment(allocator, inputs.environment) orelse {
        try stderr.writeAll("Cannot resolve Git exclude file: HOME is not set\n");
        return error.MissingHome;
    };
    defer allocator.free(home);
    std.debug.assert(home.len > 0);
    const default_path = try std.fs.path.join(allocator, &.{ home, ".config", "git", "ignore" });
    defer allocator.free(default_path);
    return try makeAbsoluteAlloc(allocator, cwd, default_path);
}

fn resolveCwdAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    override: ?[]const u8,
) ![]u8 {
    std.debug.assert(override == null or override.?.len <= std.math.maxInt(u32));
    const process_cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(process_cwd[0 .. process_cwd.len + 1]);
    std.debug.assert(process_cwd.len > 0);
    const value = override orelse process_cwd;
    if (std.fs.path.isAbsolute(value)) {
        const absolute = try allocator.dupe(u8, value);
        std.debug.assert(absolute.len > 0);
        return absolute;
    }
    const resolved = try std.fs.path.resolveAlloc(allocator, &.{ process_cwd, value });
    std.debug.assert(resolved.len > 0);
    return resolved;
}

fn resolveMatchaExeAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    inputs: InstallInputs,
    cwd: []const u8,
) ![]u8 {
    std.debug.assert(cwd.len > 0);
    if (inputs.matcha_exe_path) |value| {
        std.debug.assert(value.len > 0);
        const expanded = try expandPathFromEnvironmentAlloc(allocator, inputs.environment, value);
        defer allocator.free(expanded);
        return makeAbsoluteAlloc(allocator, cwd, expanded);
    }

    const executable = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(executable[0 .. executable.len + 1]);
    std.debug.assert(executable.len > 0);
    const result = try allocator.dupe(u8, executable);
    std.debug.assert(result.len > 0);
    return result;
}

fn makeAbsoluteAlloc(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    value: []const u8,
) ![]u8 {
    std.debug.assert(cwd.len > 0);
    if (std.fs.path.isAbsolute(value)) return allocator.dupe(u8, value);
    const resolved = try std.fs.path.resolveAlloc(allocator, &.{ cwd, value });
    std.debug.assert(resolved.len > 0);
    return resolved;
}

fn expandPathFromEnvironmentAlloc(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
    value: []const u8,
) ![]u8 {
    if (!path.isHomeRelative(value)) return allocator.dupe(u8, value);
    std.debug.assert(value.len >= 1);
    const home = try homeFromEnvironment(allocator, environment) orelse return error.MissingHome;
    defer allocator.free(home);
    std.debug.assert(home.len > 0);
    if (value.len == 1) return allocator.dupe(u8, home);
    std.debug.assert(value.len >= 2);
    const expanded = try std.fs.path.join(allocator, &.{ home, value[2..] });
    std.debug.assert(expanded.len >= home.len);
    return expanded;
}

fn homeFromEnvironment(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
) !?[]u8 {
    if (nonEmpty(environment.get("HOME"))) {
        const home = try allocator.dupe(u8, environment.get("HOME").?);
        std.debug.assert(home.len > 0);
        return home;
    }
    if (nonEmpty(environment.get("USERPROFILE"))) {
        const home = try allocator.dupe(u8, environment.get("USERPROFILE").?);
        std.debug.assert(home.len > 0);
        return home;
    }
    return null;
}

pub fn droidHooksPathAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: *const std.process.Environ.Map,
    cwd: []const u8,
) ![]u8 {
    std.debug.assert(cwd.len > 0);
    const home = try homeFromEnvironment(allocator, environment) orelse return error.MissingHome;
    defer allocator.free(home);
    const absolute_home = try makeAbsoluteAlloc(allocator, cwd, home);
    defer allocator.free(absolute_home);
    const factory_home = try std.fs.path.join(allocator, &.{ absolute_home, ".factory" });
    defer allocator.free(factory_home);
    std.debug.assert(factory_home.len > absolute_home.len);

    const hooks_path = try std.fs.path.join(allocator, &.{ factory_home, "hooks.json" });
    std.debug.assert(hooks_path.len > factory_home.len);
    if (try fileExists(io, hooks_path)) return hooks_path;
    allocator.free(hooks_path);

    const legacy_path = try std.fs.path.join(allocator, &.{ factory_home, "hooks", "hooks.json" });
    std.debug.assert(legacy_path.len > factory_home.len);
    if (try fileExists(io, legacy_path)) return legacy_path;
    allocator.free(legacy_path);

    return std.fs.path.join(allocator, &.{ factory_home, "hooks.json" });
}

fn droidSettingsPathAlloc(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
    cwd: []const u8,
) ![]u8 {
    std.debug.assert(cwd.len > 0);
    const home = try homeFromEnvironment(allocator, environment) orelse return error.MissingHome;
    defer allocator.free(home);
    const absolute_home = try makeAbsoluteAlloc(allocator, cwd, home);
    defer allocator.free(absolute_home);
    const settings_path = try std.fs.path.join(
        allocator,
        &.{ absolute_home, ".factory", "settings.json" },
    );
    std.debug.assert(settings_path.len > absolute_home.len);
    return settings_path;
}

fn fileExists(io: std.Io, file_path: []const u8) !bool {
    std.debug.assert(file_path.len > 0);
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
    std.debug.assert(cwd.len > 0);
    if (nonEmpty(environment.get("CODEX_HOME"))) {
        const configured = try expandPathFromEnvironmentAlloc(
            allocator,
            environment,
            environment.get("CODEX_HOME").?,
        );
        defer allocator.free(configured);
        const root = try makeAbsoluteAlloc(allocator, cwd, configured);
        defer allocator.free(root);
        const hooks_path = try std.fs.path.join(allocator, &.{ root, "hooks.json" });
        std.debug.assert(hooks_path.len > root.len);
        return hooks_path;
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
    std.debug.assert(cwd.len > 0);
    const home = try homeFromEnvironment(allocator, environment) orelse return error.MissingHome;
    defer allocator.free(home);
    const absolute_home = try makeAbsoluteAlloc(allocator, cwd, home);
    defer allocator.free(absolute_home);
    const hooks_path = try std.fs.path.join(
        allocator,
        &.{ absolute_home, ".gemini", "config", "hooks.json" },
    );
    std.debug.assert(hooks_path.len > absolute_home.len);
    return hooks_path;
}

fn nonEmpty(value: ?[]const u8) bool {
    std.debug.assert(value == null or value.?.len <= std.math.maxInt(u32));
    return if (value) |text| text.len > 0 else false;
}

pub fn countHandlers(event: std.json.Value, command: []const u8) usize {
    std.debug.assert(command.len > 0);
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
