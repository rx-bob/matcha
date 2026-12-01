const std = @import("std");
pub const etiquette = @import("../etiquette/etiquette.zig");
pub const options = @import("loop_options.zig");
pub const path = @import("../path.zig");

pub const Config = struct {
    schema_version: u32 = 1,
    backend: options.BackendKind = .codex,
    backend_bin: ?[]const u8 = null,
    model: ?[]const u8 = null,
    reasoning_effort: ?[]const u8 = null,
    env: []const options.EnvEntry = &.{},
    env_files: []const []const u8 = &.{},
    path_prepend: []const []const u8 = &.{},
    max_turns: ?u32 = null,
    prompt_file: ?[]const u8 = null,
    verifier: ?options.BackendKind = null,
    verifier_options: options.VerifierOptions = .{},
    verify_enabled: bool = true,
    yolo: bool = false,
    sandbox: ?options.SandboxPolicy = null,
    token_budget: ?u64 = null,
    timeout_seconds: ?u64 = null,
    output_mode: options.OutputMode = .live,
    log_dir: ?[]const u8 = null,
    extra_backend_args: []const []const u8 = &.{},
    etiquette_reminder_every: u32 = etiquette.default_reminder_every,
    context_mode: options.ContextMode = .@"continue",
    compact_threshold_pct: ?u8 = null,
    context_window: ?u64 = null,
    turn_timeout_seconds: ?u64 = null,

    pub fn fromRunOptions(run: options.RunOptions) Config {
        var result: Config = .{};
        inline for (@typeInfo(Config).@"struct".field_names) |field| {
            if (@hasField(options.RunOptions, field)) {
                @field(result, field) = @field(run, field);
            }
        }
        return result;
    }

    pub fn toRunOptions(self: Config) options.RunOptions {
        var run: options.RunOptions = .{ .backend = self.backend, .prompt = "" };
        inline for (@typeInfo(Config).@"struct".field_names) |field| {
            if (@hasField(options.RunOptions, field)) {
                @field(run, field) = @field(self, field);
            }
        }
        run.verifier_explicit = self.verifier != null;
        return run;
    }
};

pub const ProjectOverrides = struct {
    backend: bool = false,
    backend_bin: bool = false,
    model: bool = false,
    reasoning_effort: bool = false,
    max_turns: bool = false,
    prompt_file: bool = false,
    verify_enabled: bool = false,
    yolo: bool = false,
    sandbox: bool = false,
    token_budget: bool = false,
    timeout_seconds: bool = false,
    output_mode: bool = false,
    log_dir: bool = false,
    extra_backend_args: bool = false,
    etiquette_reminder_every: bool = false,
    env: bool = false,
    env_files: bool = false,
    path_prepend: bool = false,
    verifier: bool = false,
    verifier_model: bool = false,
    verifier_backend_bin: bool = false,
    verifier_reasoning_effort: bool = false,
    verifier_args: bool = false,
    context_mode: bool = false,
    compact_threshold_pct: bool = false,
    context_window: bool = false,
    turn_timeout_seconds: bool = false,
};

pub const Resolved = struct {
    arena: *std.heap.ArenaAllocator,
    run: options.RunOptions,
    project_overrides: ProjectOverrides = .{},
    explicit_env: []const options.EnvEntry = &.{},
    pub fn deinit(self: *Resolved) void {
        const parent = self.arena.child_allocator;
        self.arena.deinit();
        parent.destroy(self.arena);
    }
};

pub fn resolve(
    allocator: std.mem.Allocator,
    io: std.Io,
    cli: options.RunOptions,
    user_path: ?[]const u8,
    project_path: []const u8,
    diagnostic: *std.Io.Writer,
) !Resolved {
    std.debug.assert(project_path.len > 0);
    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    var result: Resolved = .{ .arena = arena, .run = cli };
    errdefer result.deinit();
    const a = arena.allocator();
    var settings: Config = .{};
    var verifier_present = false;
    if (user_path) |source| {
        try applyLayer(
            a,
            io,
            &settings,
            source,
            false,
            false,
            diagnostic,
            &verifier_present,
            null,
            &result.explicit_env,
        );
    }
    try applyLayer(
        a,
        io,
        &settings,
        project_path,
        true,
        cli.config_path != null,
        diagnostic,
        &verifier_present,
        &result.project_overrides,
        &result.explicit_env,
    );
    result.run.backend = if (cli.backend_explicit) cli.backend else settings.backend;
    result.run.backend_bin = if (cli.backend_bin) |v|
        try resolveExecutablePath(a, io, ".", v)
    else
        settings.backend_bin;
    result.run.model = cli.model orelse settings.model;
    result.run.reasoning_effort = cli.reasoning_effort orelse settings.reasoning_effort;
    result.run.max_turns = if (cli.turn_limit_explicit) cli.max_turns else settings.max_turns;
    result.run.verifier_explicit = cli.verifier_explicit or verifier_present;
    result.run.verifier = cli.verifier orelse settings.verifier;
    result.run.verifier_options = settings.verifier_options;
    try applyVerifierOverrides(a, io, cli, &result, settings.verify_enabled);
    if (cli.sandbox != null and cli.yolo) return error.ConflictingPolicy;
    result.run.sandbox = if (cli.yolo) null else cli.sandbox orelse settings.sandbox;
    result.run.yolo = if (cli.sandbox != null) false else cli.yolo or settings.yolo;
    result.run.token_budget = cli.token_budget orelse settings.token_budget;
    result.run.timeout_seconds = cli.timeout_seconds orelse settings.timeout_seconds;
    result.run.context_mode = if (cli.context_mode_explicit)
        cli.context_mode
    else
        settings.context_mode;
    result.run.compact_threshold_pct = if (cli.compact_threshold_explicit)
        cli.compact_threshold_pct
    else
        settings.compact_threshold_pct;
    result.run.context_window = if (cli.context_window_explicit)
        cli.context_window
    else
        settings.context_window;
    result.run.turn_timeout_seconds = if (cli.turn_timeout_explicit)
        cli.turn_timeout_seconds
    else
        settings.turn_timeout_seconds;
    std.debug.assert(result.run.context_mode == .@"continue" or
        result.run.context_mode == .fresh);
    std.debug.assert(result.run.compact_threshold_pct == null or
        options.validCompactThreshold(result.run.compact_threshold_pct.?));
    std.debug.assert(result.run.context_window == null or result.run.context_window.? > 0);
    std.debug.assert(result.run.turn_timeout_seconds == null or
        result.run.turn_timeout_seconds.? > 0);
    result.run.output_mode = if (cli.output_mode != .live)
        cli.output_mode
    else
        settings.output_mode;
    result.run.log_dir = cli.log_dir orelse settings.log_dir;
    result.run.env = settings.env;
    const cli_files = try a.alloc([]const u8, cli.env_files.len);
    const cwd = if (cli_files.len > 0) try std.process.currentPathAlloc(io, a) else "";
    for (cli.env_files, cli_files) |file, *resolved| {
        resolved.* = try std.fs.path.resolve(a, &.{ cwd, file });
        try applyEnvFile(a, io, &result.run.env, resolved.*, diagnostic);
    }
    result.run.env_files = try std.mem.concat(a, []const u8, &.{ settings.env_files, cli_files });
    for (cli.env) |entry| {
        try mergeEnv(a, &result.run.env, entry);
        try mergeEnv(a, &result.explicit_env, entry);
    }
    result.run.path_prepend = if (cli.path_prepend_explicit)
        try resolvePaths(a, io, ".", cli.path_prepend)
    else
        settings.path_prepend;
    result.run.extra_backend_args = if (cli.extra_args_explicit)
        cli.extra_backend_args
    else
        settings.extra_backend_args;
    result.run.etiquette_reminder_every = settings.etiquette_reminder_every;
    result.run.prompt_file = cli.prompt_file orelse settings.prompt_file;
    try ownResolvedStrings(a, &result);
    std.debug.assert(result.run.prompt.len == cli.prompt.len);
    std.debug.assert(result.run.etiquette_reminder_every > 0);
    return result;
}

fn applyVerifierOverrides(
    a: std.mem.Allocator,
    io: std.Io,
    cli: options.RunOptions,
    result: *Resolved,
    settings_verify_enabled: bool,
) !void {
    if (cli.verifier_options.model_explicit) {
        result.run.verifier_options.model = cli.verifier_options.model;
        result.run.verifier_options.model_explicit = true;
    }
    if (cli.verifier_options.reasoning_explicit) {
        result.run.verifier_options.reasoning_effort = cli.verifier_options.reasoning_effort;
        result.run.verifier_options.reasoning_explicit = true;
    }
    if (cli.verifier_options.backend_bin_explicit) {
        result.run.verifier_options.backend_bin = if (cli.verifier_options.backend_bin) |v|
            try resolveExecutablePath(a, io, ".", v)
        else
            null;
        result.run.verifier_options.backend_bin_explicit = true;
    }
    if (cli.verifier_options.args_explicit) {
        result.run.verifier_options.args = cli.verifier_options.args;
        result.run.verifier_options.args_explicit = true;
    }
    if (result.run.verifier_options.model) |v| {
        result.run.verifier_options.model = try a.dupe(u8, v);
    }
    const verifier_args = try a.alloc([]const u8, result.run.verifier_options.args.len);
    std.debug.assert(verifier_args.len == result.run.verifier_options.args.len);
    for (result.run.verifier_options.args, 0..) |v, i| verifier_args[i] = try a.dupe(u8, v);
    std.debug.assert(verifier_args.len == result.run.verifier_options.args.len);
    result.run.verifier_options.args = verifier_args;
    std.debug.assert(result.run.verifier_options.args.ptr == verifier_args.ptr);
    const verifier_overridden = cli.verifier != null or
        cli.verifier_options.model_explicit or
        cli.verifier_options.backend_bin_explicit or
        cli.verifier_options.args_explicit;
    result.run.verify_enabled = if (!cli.verify_enabled)
        false
    else if (verifier_overridden)
        true
    else
        settings_verify_enabled;
    std.debug.assert(cli.verify_enabled or !result.run.verify_enabled);
}

fn ownResolvedStrings(a: std.mem.Allocator, result: *Resolved) !void {
    result.run.prompt = try a.dupe(u8, result.run.prompt);
    if (result.run.model) |v| result.run.model = try a.dupe(u8, v);
    if (result.run.reasoning_effort) |v| result.run.reasoning_effort = try a.dupe(u8, v);
    if (result.run.verifier_options.reasoning_effort) |v| {
        result.run.verifier_options.reasoning_effort = try a.dupe(u8, v);
    }
    if (result.run.prompt_file) |v| result.run.prompt_file = try a.dupe(u8, v);
    if (result.run.log_dir) |v| result.run.log_dir = try std.fs.path.resolve(a, &.{ ".", v });
    if (result.run.config_path) |v| result.run.config_path = try a.dupe(u8, v);
    const arg_count = result.run.extra_backend_args.len;
    const args = try a.alloc([]const u8, arg_count);
    for (result.run.extra_backend_args, 0..) |v, i| args[i] = try a.dupe(u8, v);
    result.run.extra_backend_args = args;
    std.debug.assert(result.run.extra_backend_args.len == arg_count);
    if (result.run.log_dir) |directory| {
        std.debug.assert(directory.len > 0);
    }
}

fn applyLayer(
    a: std.mem.Allocator,
    io: std.Io,
    settings: *Config,
    source: []const u8,
    project: bool,
    required: bool,
    diagnostic: *std.Io.Writer,
    verifier_present: *bool,
    project_overrides: ?*ProjectOverrides,
    explicit_env: ?*[]const options.EnvEntry,
) !void {
    std.debug.assert(source.len > 0);
    std.debug.assert(!project or project_overrides != null);
    std.debug.assert(project or project_overrides == null);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, source, a, .limited(64 * 1024)) catch |err| {
        if (err == error.FileNotFound and !required) return;
        try diagnostic.print("Cannot read config {s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    const root = std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        bytes,
        .{ .allocate = .alloc_always },
    ) catch |err| {
        try diagnostic.print("Invalid config {s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    applyObject(
        a,
        settings,
        root,
        source,
        project,
        diagnostic,
        verifier_present,
        io,
        true,
        project_overrides,
        explicit_env,
    ) catch |err| {
        try diagnostic.print("Invalid config {s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

fn applyObject(
    a: std.mem.Allocator,
    settings: *Config,
    root: std.json.Value,
    source: []const u8,
    project: bool,
    diagnostic: *std.Io.Writer,
    verifier_present: *bool,
    io: std.Io,
    resolve_paths: bool,
    project_overrides: ?*ProjectOverrides,
    explicit_env: ?*[]const options.EnvEntry,
) !void {
    std.debug.assert(source.len > 0);
    std.debug.assert(!project or project_overrides != null);
    if (root != .object) return error.InvalidConfigObject;
    if (root.object.get("schema_version")) |version| {
        if (version != .integer or version.integer != 1) return error.UnsupportedSchemaVersion;
    } else if (project) {
        if (root.object.contains("loop") or !root.object.contains("review")) {
            return error.MissingSchemaVersion;
        }
    }
    if (project) try validateProjectKeys(root);
    const value = if (project) blk: {
        if (root.object.get("loop")) |loop_value| break :blk loop_value;
        if (root.object.contains("review")) return;
        return error.MissingLoopSettings;
    } else root;
    if (value != .object) return error.InvalidLoopSettings;
    std.debug.assert(value == .object);
    try applyConfigEnvironment(
        a,
        settings,
        value,
        source,
        io,
        diagnostic,
        resolve_paths,
        project_overrides,
        explicit_env,
    );
    if (value.object.contains("sandbox") and value.object.contains("yolo")) {
        try diagnostic.print(
            "Config {s}: sandbox and yolo cannot both be selected in one layer\n",
            .{source},
        );
        return error.ConflictingPolicy;
    }
    var iter = value.object.iterator();
    while (iter.next()) |entry| {
        const key = entry.key_ptr.*;
        const raw = entry.value_ptr.*;
        if (!project and std.mem.eql(u8, key, "review")) continue;
        if (try applySpecialConfigKey(
            a,
            settings,
            key,
            raw,
            source,
            project,
            diagnostic,
            verifier_present,
            io,
            resolve_paths,
            project_overrides,
        )) continue;
        try applyGenericConfigKey(
            a,
            settings,
            key,
            raw,
            source,
            project,
            diagnostic,
            io,
            resolve_paths,
            project_overrides,
        );
    }
    std.debug.assert(settings.schema_version == 1);
}

fn applyConfigEnvironment(
    a: std.mem.Allocator,
    settings: *Config,
    value: std.json.Value,
    source: []const u8,
    io: std.Io,
    diagnostic: *std.Io.Writer,
    resolve_paths: bool,
    project_overrides: ?*ProjectOverrides,
    explicit_env: ?*[]const options.EnvEntry,
) !void {
    std.debug.assert(source.len > 0);
    std.debug.assert(value == .object);
    if (value.object.get("env_files")) |files| {
        if (files != .array) return error.InvalidFieldType;
        if (project_overrides) |overrides| overrides.env_files = true;
        const paths = try a.alloc([]const u8, files.array.items.len);
        const cwd = if (resolve_paths and paths.len > 0)
            try std.process.currentPathAlloc(io, a)
        else
            null;
        defer if (cwd) |directory| a.free(directory);
        for (files.array.items, paths) |item, *entry| {
            if (item != .string or item.string.len == 0) return error.InvalidFieldType;
            entry.* = item.string;
            if (cwd) |directory| {
                const base = std.fs.path.dirname(source) orelse ".";
                entry.* = try std.fs.path.resolve(a, &.{ directory, base, item.string });
                try applyEnvFile(a, io, &settings.env, entry.*, diagnostic);
            }
        }
        settings.env_files = try std.mem.concat(a, []const u8, &.{ settings.env_files, paths });
    }
    if (value.object.get("env")) |env_value| {
        if (env_value != .object) return error.InvalidFieldType;
        if (project_overrides) |overrides| overrides.env = true;
        var env_it = env_value.object.iterator();
        while (env_it.next()) |entry| {
            if (entry.value_ptr.* != .string) return error.InvalidFieldType;
            const env_entry = options.EnvEntry{
                .key = entry.key_ptr.*,
                .value = entry.value_ptr.string,
            };
            try mergeEnv(a, &settings.env, env_entry);
            if (explicit_env) |entries| try mergeEnv(a, entries, env_entry);
        }
    }
    if (value.object.get("path_prepend")) |paths| {
        if (paths != .array) return error.InvalidFieldType;
        if (project_overrides) |overrides| overrides.path_prepend = true;
        const raw_paths = try a.alloc([]const u8, paths.array.items.len);
        for (paths.array.items, 0..) |item, index| {
            if (item != .string or item.string.len == 0) return error.InvalidFieldType;
            raw_paths[index] = item.string;
        }
        const base = std.fs.path.dirname(source) orelse ".";
        settings.path_prepend = if (resolve_paths)
            try resolvePaths(a, io, base, raw_paths)
        else
            raw_paths;
    }
}

fn validateProjectKeys(root: std.json.Value) !void {
    std.debug.assert(root == .object);
    var keys = root.object.iterator();
    while (keys.next()) |entry| {
        const is_loop = std.mem.eql(u8, entry.key_ptr.*, "loop");
        const is_version = std.mem.eql(u8, entry.key_ptr.*, "schema_version");
        const is_review = std.mem.eql(u8, entry.key_ptr.*, "review");
        if (!is_loop and !is_version and !is_review) return error.UnknownField;
    }
}

fn applySandboxKey(
    settings: *Config,
    raw: std.json.Value,
    source: []const u8,
    diagnostic: *std.Io.Writer,
) !void {
    std.debug.assert(source.len > 0);
    if (raw != .string and raw != .null) {
        try diagnostic.print(
            "Config {s}, field sandbox: expected policy name or null\n",
            .{source},
        );
        return error.InvalidFieldType;
    }
    settings.sandbox = if (raw == .null)
        .@"backend-default"
    else
        std.meta.stringToEnum(options.SandboxPolicy, raw.string) orelse {
            try diagnostic.print(
                "Config {s}, field sandbox: expected read-only, " ++
                    "workspace-write, danger-full-access, or backend-default\n",
                .{source},
            );
            return error.InvalidEnumTag;
        };
    settings.yolo = false;
    std.debug.assert(settings.sandbox != null);
}

fn applySpecialConfigKey(
    a: std.mem.Allocator,
    settings: *Config,
    key: []const u8,
    raw: std.json.Value,
    source: []const u8,
    project: bool,
    diagnostic: *std.Io.Writer,
    verifier_present: *bool,
    io: std.Io,
    resolve_paths: bool,
    project_overrides: ?*ProjectOverrides,
) !bool {
    std.debug.assert(source.len > 0);
    const environment_key = std.mem.eql(u8, key, "env") or
        std.mem.eql(u8, key, "env_files") or
        std.mem.eql(u8, key, "path_prepend");
    std.debug.assert(!environment_key or std.mem.eql(u8, key, "env") or
        std.mem.eql(u8, key, "env_files") or
        std.mem.eql(u8, key, "path_prepend"));
    if (environment_key) return true;
    if (std.mem.eql(u8, key, "sandbox")) {
        try applySandboxKey(settings, raw, source, diagnostic);
        if (project_overrides) |overrides| overrides.sandbox = true;
        return true;
    }
    if (std.mem.eql(u8, key, "yolo")) {
        if (raw != .bool) return error.InvalidFieldType;
        settings.yolo = raw.bool;
        if (raw.bool) settings.sandbox = null;
        if (project_overrides) |overrides| overrides.yolo = true;
        return true;
    }
    if (std.mem.eql(u8, key, "verifier")) {
        applyVerifier(
            a,
            settings,
            raw,
            source,
            verifier_present,
            io,
            resolve_paths,
            diagnostic,
            project_overrides,
        ) catch |err| {
            try diagnostic.print("Config {s}, field verifier: {s}\n", .{ source, @errorName(err) });
            return err;
        };
        if (project_overrides) |overrides| overrides.verifier = true;
        return true;
    }
    if (std.mem.eql(u8, key, "verifier_options")) return error.UnknownField;
    if (std.mem.eql(u8, key, "etiquette")) {
        if (project) {
            try diagnostic.print("Config {s}: unknown loop field etiquette\n", .{source});
            return error.UnknownField;
        }
        try applyEtiquette(settings, raw, source, diagnostic);
        return true;
    }
    try validateConfigValue(key, raw, source, diagnostic);
    return false;
}

fn isLimitConfigKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "max_turns") or
        std.mem.eql(u8, key, "token_budget") or
        std.mem.eql(u8, key, "timeout_seconds") or
        std.mem.eql(u8, key, "compact_threshold_pct") or
        std.mem.eql(u8, key, "context_window") or
        std.mem.eql(u8, key, "turn_timeout_seconds");
}

fn validateConfigValue(
    key: []const u8,
    raw: std.json.Value,
    source: []const u8,
    diagnostic: *std.Io.Writer,
) !void {
    std.debug.assert(source.len > 0);
    if (isLimitConfigKey(key)) {
        if (raw != .integer and raw != .number_string and raw != .null) {
            try diagnostic.print(
                "Config {s}, field {s}: expected integer or null\n",
                .{ source, key },
            );
            return error.InvalidFieldType;
        }
        if (raw == .integer and raw.integer < 0) {
            try diagnostic.print(
                "Config {s}, field {s}: expected positive integer or null\n",
                .{ source, key },
            );
            return error.InvalidLimit;
        }
    }
    const enum_key = std.mem.eql(u8, key, "backend") or
        std.mem.eql(u8, key, "output_mode") or
        std.mem.eql(u8, key, "verifier") or
        std.mem.eql(u8, key, "context_mode");
    if (enum_key) {
        if (raw != .string and !(raw == .null and std.mem.eql(u8, key, "verifier"))) {
            if (std.mem.eql(u8, key, "context_mode")) {
                try diagnostic.print(
                    "Config {s}, field context_mode: expected continue or fresh\n",
                    .{source},
                );
                return error.InvalidEnumTag;
            }
            try diagnostic.print(
                "Config {s}, field {s}: expected backend/output name\n",
                .{ source, key },
            );
            return error.InvalidFieldType;
        }
    }
    const string_key = std.mem.eql(u8, key, "model") or
        std.mem.eql(u8, key, "reasoning_effort") or
        std.mem.eql(u8, key, "prompt_file") or
        std.mem.eql(u8, key, "backend_bin") or
        std.mem.eql(u8, key, "log_dir");
    if (string_key) {
        if (raw != .string and raw != .null) return error.InvalidFieldType;
    }
    if (std.mem.eql(u8, key, "extra_backend_args")) {
        if (raw != .array) return error.InvalidFieldType;
        for (raw.array.items) |item| if (item != .string) return error.InvalidFieldType;
    }
    if (raw == .string) {
        if (std.mem.eql(u8, key, "backend") or std.mem.eql(u8, key, "verifier")) {
            if (std.meta.stringToEnum(options.BackendKind, raw.string) == null) {
                return error.InvalidEnumTag;
            }
        }
        if (std.mem.eql(u8, key, "output_mode")) {
            if (std.meta.stringToEnum(options.OutputMode, raw.string) == null) {
                return error.InvalidEnumTag;
            }
        }
    }
}

fn applyGenericConfigKey(
    a: std.mem.Allocator,
    settings: *Config,
    key: []const u8,
    raw: std.json.Value,
    source: []const u8,
    project: bool,
    diagnostic: *std.Io.Writer,
    io: std.Io,
    resolve_paths: bool,
    project_overrides: ?*ProjectOverrides,
) !void {
    std.debug.assert(source.len > 0);
    var found = false;
    const fields = @typeInfo(Config).@"struct";
    inline for (fields.field_names, fields.field_types) |name, field_type| {
        if (comptime std.mem.eql(u8, name, "etiquette_reminder_every")) continue;
        if (std.mem.eql(u8, key, name)) {
            if (project and std.mem.eql(u8, key, "schema_version")) return error.UnknownField;
            @field(settings, name) = std.json.parseFromValueLeaky(
                field_type,
                a,
                raw,
                .{},
            ) catch |err| {
                try diagnostic.print(
                    "Config {s}, field {s}: {s}\n",
                    .{ source, key, @errorName(err) },
                );
                return err;
            };
            found = true;
        }
    }
    if (!found) {
        try diagnostic.print("Config {s}: unknown loop field {s}\n", .{ source, key });
        return error.UnknownField;
    }
    if (project_overrides) |overrides| markProjectOverride(overrides, key);
    std.debug.assert(settings.schema_version == 1);
    std.debug.assert(std.mem.eql(u8, key, "schema_version") or settings.schema_version == 1);
    if (resolve_paths) {
        try resolveConfigPaths(a, io, settings, key, source, diagnostic);
    }
    if (std.mem.eql(u8, key, "max_turns") and settings.max_turns == 0) {
        return error.InvalidLimit;
    }
    if (std.mem.eql(u8, key, "token_budget") and settings.token_budget == 0) {
        return error.InvalidLimit;
    }
    if (std.mem.eql(u8, key, "timeout_seconds") and settings.timeout_seconds == 0) {
        return error.InvalidLimit;
    }
    if (std.mem.eql(u8, key, "compact_threshold_pct")) {
        if (settings.compact_threshold_pct) |percent| {
            if (!options.validCompactThreshold(percent)) {
                try diagnostic.print(
                    "Config {s}, field compact_threshold_pct: expected 1..100 or null\n",
                    .{source},
                );
                return error.InvalidLimit;
            }
        }
    }
    if (std.mem.eql(u8, key, "context_window")) {
        if (settings.context_window) |tokens| {
            if (tokens == 0) {
                try diagnostic.print(
                    "Config {s}, field context_window: expected positive token count or null\n",
                    .{source},
                );
                return error.InvalidLimit;
            }
        }
    }
    if (std.mem.eql(u8, key, "turn_timeout_seconds")) {
        if (settings.turn_timeout_seconds) |seconds| {
            if (seconds == 0) {
                try diagnostic.print(
                    "Config {s}, field turn_timeout_seconds: expected positive " ++
                        "second count or null\n",
                    .{source},
                );
                return error.InvalidLimit;
            }
        }
    }
}

fn markProjectOverride(overrides: *ProjectOverrides, key: []const u8) void {
    std.debug.assert(key.len > 0);
    const fields = @typeInfo(ProjectOverrides).@"struct";
    inline for (fields.field_names) |name| {
        if (std.mem.eql(u8, key, name)) {
            @field(overrides, name) = true;
            return;
        }
    }
}

fn resolveConfigPaths(
    a: std.mem.Allocator,
    io: std.Io,
    settings: *Config,
    key: []const u8,
    source: []const u8,
    diagnostic: *std.Io.Writer,
) !void {
    std.debug.assert(source.len > 0);
    if (std.mem.eql(u8, key, "backend_bin")) {
        if (settings.backend_bin) |binary_value| {
            const base = std.fs.path.dirname(source) orelse ".";
            settings.backend_bin = resolveExecutablePath(a, io, base, binary_value) catch |err| {
                try diagnostic.print(
                    "Config {s}, field backend_bin: {s}\n",
                    .{ source, @errorName(err) },
                );
                return err;
            };
        }
    }
    if (std.mem.eql(u8, key, "prompt_file")) {
        if (settings.prompt_file) |file| {
            const base = std.fs.path.dirname(source) orelse ".";
            settings.prompt_file = try std.fs.path.resolve(a, &.{ base, file });
            std.debug.assert(settings.prompt_file.?.len > 0);
        }
    }
    if (std.mem.eql(u8, key, "log_dir")) {
        if (settings.log_dir) |directory| {
            const base = std.fs.path.dirname(source) orelse ".";
            settings.log_dir = try std.fs.path.resolve(a, &.{ base, directory });
            std.debug.assert(settings.log_dir.?.len > 0);
        }
    }
}

fn applyEtiquette(
    settings: *Config,
    value: std.json.Value,
    source: []const u8,
    diagnostic: *std.Io.Writer,
) !void {
    std.debug.assert(source.len > 0);
    if (value != .object) {
        try diagnostic.print("Config {s}, field etiquette: expected object\n", .{source});
        return error.InvalidFieldType;
    }
    var fields = value.object.iterator();
    while (fields.next()) |entry| {
        const key = entry.key_ptr.*;
        if (!std.mem.eql(u8, key, "reminder_every")) {
            try diagnostic.print(
                "Config {s}, field etiquette.{s}: unknown field\n",
                .{ source, key },
            );
            return error.UnknownField;
        }
        const raw = entry.value_ptr.*;
        if (raw != .integer or raw.integer <= 0 or raw.integer > std.math.maxInt(u32)) {
            try diagnostic.print(
                "Config {s}, field etiquette.reminder_every: expected positive integer\n",
                .{source},
            );
            return error.InvalidFieldType;
        }
        settings.etiquette_reminder_every = @intCast(raw.integer);
    }
    std.debug.assert(settings.etiquette_reminder_every > 0);
}

fn applyVerifier(
    a: std.mem.Allocator,
    settings: *Config,
    value: std.json.Value,
    source: []const u8,
    backend_present: *bool,
    io: std.Io,
    resolve_paths: bool,
    diagnostic: *std.Io.Writer,
    project_overrides: ?*ProjectOverrides,
) !void {
    std.debug.assert(source.len > 0);
    if (value == .null) {
        settings.verifier = null;
        settings.verifier_options = .{};
        backend_present.* = true;
        if (project_overrides) |overrides| overrides.verifier = true;
        return;
    }
    if (value == .string) {
        settings.verifier = std.meta.stringToEnum(options.BackendKind, value.string) orelse
            return error.InvalidEnumTag;
        backend_present.* = true;
        if (project_overrides) |overrides| overrides.verifier = true;
        return;
    }
    if (value != .object) return error.InvalidFieldType;
    std.debug.assert(value == .object);
    var fields = value.object.iterator();
    while (fields.next()) |entry| {
        const key = entry.key_ptr.*;
        const raw = entry.value_ptr.*;
        errdefer diagnostic.print(
            "Config {s}, verifier.{s} is invalid\n",
            .{ source, key },
        ) catch {};
        if (std.mem.eql(u8, key, "backend")) {
            if (raw != .string and raw != .null) return error.InvalidFieldType;
            settings.verifier = if (raw == .null)
                null
            else
                std.meta.stringToEnum(options.BackendKind, raw.string) orelse
                    return error.InvalidEnumTag;
            backend_present.* = true;
            if (project_overrides) |overrides| overrides.verifier = true;
        } else if (std.mem.eql(u8, key, "model")) {
            if (raw != .string and raw != .null) return error.InvalidFieldType;
            settings.verifier_options.model = if (raw == .null) null else raw.string;
            settings.verifier_options.model_explicit = true;
            if (project_overrides) |overrides| overrides.verifier_model = true;
        } else if (std.mem.eql(u8, key, "backend_bin")) {
            try applyVerifierBackendBin(a, io, settings, raw, source, resolve_paths);
            if (project_overrides) |overrides| overrides.verifier_backend_bin = true;
        } else if (std.mem.eql(u8, key, "args")) {
            if (raw != .array) return error.InvalidFieldType;
            const args = try a.alloc([]const u8, raw.array.items.len);
            for (raw.array.items, 0..) |item, i| {
                if (item != .string) return error.InvalidFieldType;
                args[i] = item.string;
            }
            settings.verifier_options.args = args;
            settings.verifier_options.args_explicit = true;
            if (project_overrides) |overrides| overrides.verifier_args = true;
        } else if (std.mem.eql(u8, key, "reasoning_effort")) {
            if (raw != .string and raw != .null) return error.InvalidFieldType;
            settings.verifier_options.reasoning_effort = if (raw == .null) null else raw.string;
            settings.verifier_options.reasoning_explicit = true;
            if (project_overrides) |overrides| overrides.verifier_reasoning_effort = true;
        } else {
            try diagnostic.print("Config {s}: unknown verifier field {s}\n", .{ source, key });
            return error.UnknownField;
        }
    }
}

fn applyVerifierBackendBin(
    a: std.mem.Allocator,
    io: std.Io,
    settings: *Config,
    raw: std.json.Value,
    source: []const u8,
    resolve_paths: bool,
) !void {
    std.debug.assert(source.len > 0);
    if (raw != .string and raw != .null) return error.InvalidFieldType;
    if (raw == .string and
        (raw.string.len == 0 or std.mem.indexOfScalar(u8, raw.string, 0) != null))
    {
        return error.InvalidExecutable;
    }
    settings.verifier_options.backend_bin = if (raw == .null)
        null
    else if (resolve_paths)
        try resolveExecutablePath(a, io, std.fs.path.dirname(source) orelse ".", raw.string)
    else
        raw.string;
    settings.verifier_options.backend_bin_explicit = true;
    std.debug.assert(settings.verifier_options.backend_bin == null or
        settings.verifier_options.backend_bin.?.len > 0);
}

pub fn resolveExecutablePath(
    a: std.mem.Allocator,
    io: std.Io,
    base: []const u8,
    value: []const u8,
) ![]const u8 {
    std.debug.assert(base.len > 0);
    if (value.len == 0 or std.mem.indexOfScalar(u8, value, 0) != null) {
        return error.InvalidExecutable;
    }
    const path_bearing = std.mem.indexOfScalar(u8, value, '/') != null or
        (@import("builtin").os.tag == .windows and std.mem.indexOfScalar(u8, value, '\\') != null);
    if (path_bearing) {
        const cwd = try std.process.currentPathAlloc(io, a);
        defer a.free(cwd);
        const resolved = try std.fs.path.resolve(a, &.{ cwd, base, value });
        std.debug.assert(resolved.len > 0);
        return resolved;
    }
    const copied = try a.dupe(u8, value);
    std.debug.assert(copied.len > 0);
    return copied;
}

pub fn resolvePaths(
    a: std.mem.Allocator,
    io: std.Io,
    base: []const u8,
    values: []const []const u8,
) ![]const []const u8 {
    std.debug.assert(base.len > 0);
    const cwd = try std.process.currentPathAlloc(io, a);
    defer a.free(cwd);
    const result = try a.alloc([]const u8, values.len);
    for (values, 0..) |value, index| {
        if (value.len == 0 or std.mem.indexOfScalar(u8, value, 0) != null) {
            return error.InvalidPathPrepend;
        }
        result[index] = try std.fs.path.resolve(a, &.{ cwd, base, value });
        std.debug.assert(result[index].len > 0);
    }
    std.debug.assert(result.len == values.len);
    return result;
}

pub fn mergeEnv(
    a: std.mem.Allocator,
    entries: *[]const options.EnvEntry,
    entry: options.EnvEntry,
) !void {
    std.debug.assert(entry.key.len > 0);
    if (!options.validEnvKey(entry.key)) return error.InvalidEnvironmentEntry;
    if (std.mem.indexOfScalar(u8, entry.value, 0) != null) {
        return error.InvalidEnvironmentEntry;
    }
    for (entries.*, 0..) |existing, index| {
        if (std.mem.eql(u8, existing.key, entry.key)) {
            const replacement = try a.alloc(options.EnvEntry, entries.len);
            @memcpy(replacement, entries.*);
            replacement[index] = .{
                .key = try a.dupe(u8, entry.key),
                .value = try a.dupe(u8, entry.value),
            };
            entries.* = replacement;
            std.debug.assert(std.mem.eql(u8, entries.*[index].key, entry.key));
            return;
        }
    }
    const extended = try a.alloc(options.EnvEntry, entries.len + 1);
    @memcpy(extended[0..entries.len], entries.*);
    extended[entries.len] = .{
        .key = try a.dupe(u8, entry.key),
        .value = try a.dupe(u8, entry.value),
    };
    entries.* = extended;
    std.debug.assert(std.mem.eql(u8, entries.*[entries.*.len - 1].key, entry.key));
    std.debug.assert(entries.*.len >= 1);
}

pub fn applyEnvFile(
    a: std.mem.Allocator,
    io: std.Io,
    entries: *[]const options.EnvEntry,
    file_path: []const u8,
    diagnostic: *std.Io.Writer,
) !void {
    std.debug.assert(file_path.len > 0);
    const bytes = std.Io.Dir.cwd().readFileAlloc(
        io,
        file_path,
        a,
        .limited(1024 * 1024),
    ) catch |err| {
        try diagnostic.print("Cannot read env file {s}: {s}\n", .{ file_path, @errorName(err) });
        return err;
    };
    defer a.free(bytes);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var line_number: usize = 0;
    while (lines.next()) |raw_line| {
        line_number += 1;
        std.debug.assert(line_number >= 1);
        var line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "export ")) {
            line = std.mem.trimStart(u8, line[7..], " \t");
        }
        const parsed = options.parseEnvAssignment(line) orelse {
            try diagnostic.print(
                "Invalid env file {s}:{d}: expected KEY=VALUE\n",
                .{ file_path, line_number },
            );
            return error.InvalidEnvFile;
        };
        var value = parsed.value;
        if (value.len > 0 and (value[0] == '"' or value[0] == '\'')) {
            if (value.len < 2 or value[value.len - 1] != value[0]) {
                try diagnostic.print(
                    "Invalid env file {s}:{d}: unmatched quote\n",
                    .{ file_path, line_number },
                );
                return error.InvalidEnvFile;
            }
            value = value[1 .. value.len - 1];
        } else if (value.len > 0 and
            (value[value.len - 1] == '"' or value[value.len - 1] == '\''))
        {
            try diagnostic.print(
                "Invalid env file {s}:{d}: unmatched quote\n",
                .{ file_path, line_number },
            );
            return error.InvalidEnvFile;
        }
        try mergeEnv(a, entries, .{ .key = parsed.key, .value = value });
        std.debug.assert(parsed.key.len > 0);
        std.debug.assert(value.len <= raw_line.len);
    }
}

pub fn configPathAlloc(allocator: std.mem.Allocator) ![]const u8 {
    if (std.c.getenv("XDG_CONFIG_HOME")) |value| {
        const root = std.mem.span(value);
        if (root.len > 0) {
            const configured = try std.fmt.allocPrint(allocator, "{s}/matcha/loop.json", .{root});
            std.debug.assert(configured.len > 0);
            std.debug.assert(configured.len > root.len);
            return configured;
        }
    }
    const fallback = try path.expandHomePath(allocator, "~/.config/matcha/loop.json");
    std.debug.assert(fallback.len > 0);
    return fallback;
}

pub fn load(allocator: std.mem.Allocator, io: std.Io) !std.json.Parsed(Config) {
    const config_path = try configPathAlloc(allocator);
    defer allocator.free(config_path);
    std.debug.assert(config_path.len > 0);
    return loadAtPath(allocator, io, config_path);
}

pub fn loadWithDiagnostic(
    allocator: std.mem.Allocator,
    io: std.Io,
    diagnostic: *std.Io.Writer,
) !std.json.Parsed(Config) {
    const config_path = try configPathAlloc(allocator);
    defer allocator.free(config_path);
    std.debug.assert(config_path.len > 0);
    return loadAtPathWithDiagnostic(allocator, io, config_path, diagnostic);
}

pub fn loadEtiquetteReminderEvery(
    allocator: std.mem.Allocator,
    io: std.Io,
    diagnostic: *std.Io.Writer,
) !u32 {
    const config_path = try configPathAlloc(allocator);
    defer allocator.free(config_path);
    std.debug.assert(config_path.len > 0);
    return loadEtiquetteReminderEveryAtPath(allocator, io, config_path, diagnostic);
}

pub fn loadEtiquetteReminderEveryAtPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    config_path: []const u8,
    diagnostic: *std.Io.Writer,
) !u32 {
    std.debug.assert(config_path.len > 0);
    var parsed = loadAtPathWithDiagnostic(
        allocator,
        io,
        config_path,
        diagnostic,
    ) catch |err| switch (err) {
        error.FileNotFound => return etiquette.default_reminder_every,
        else => return err,
    };
    defer parsed.deinit();
    std.debug.assert(parsed.value.etiquette_reminder_every > 0);
    return parsed.value.etiquette_reminder_every;
}

pub fn loadAtPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    config_path: []const u8,
) !std.json.Parsed(Config) {
    std.debug.assert(config_path.len > 0);
    var diagnostic: std.Io.Writer.Allocating = .init(allocator);
    defer diagnostic.deinit();
    return loadAtPathWithDiagnostic(allocator, io, config_path, &diagnostic.writer);
}

pub fn loadAtPathWithDiagnostic(
    allocator: std.mem.Allocator,
    io: std.Io,
    config_path: []const u8,
    diagnostic: *std.Io.Writer,
) !std.json.Parsed(Config) {
    std.debug.assert(config_path.len > 0);
    const bytes = std.Io.Dir.cwd().readFileAlloc(
        io,
        config_path,
        allocator,
        .limited(64 * 1024),
    ) catch |err| {
        if (err != error.FileNotFound) {
            try diagnostic.print(
                "Cannot read config {s}: {s}\n",
                .{ config_path, @errorName(err) },
            );
        }
        return err;
    };
    defer allocator.free(bytes);
    var parsed = std.json.parseFromSlice(
        std.json.Value,
        allocator,
        bytes,
        .{ .allocate = .alloc_always },
    ) catch |err| {
        try diagnostic.print("Invalid config {s}: {s}\n", .{ config_path, @errorName(err) });
        return err;
    };
    errdefer parsed.deinit();
    var settings: Config = .{};
    var verifier_present = false;
    try applyObject(
        parsed.arena.allocator(),
        &settings,
        parsed.value,
        config_path,
        false,
        diagnostic,
        &verifier_present,
        io,
        false,
        null,
        null,
    );
    std.debug.assert(settings.etiquette_reminder_every > 0);
    return .{ .arena = parsed.arena, .value = settings };
}

pub fn save(allocator: std.mem.Allocator, io: std.Io, config: Config) ![]const u8 {
    const config_path = try configPathAlloc(allocator);
    std.debug.assert(config_path.len > 0);
    return saveAtPath(allocator, io, config_path, config);
}

fn encodeUnsigned(a: std.mem.Allocator, value: u64) !std.json.Value {
    if (value <= std.math.maxInt(i64)) return .{ .integer = @intCast(value) };
    const digits = try std.fmt.allocPrint(a, "{d}", .{value});
    std.debug.assert(digits.len > 0);
    return .{ .number_string = digits };
}

pub fn saveAtPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    config_path: []const u8,
    config: Config,
) ![]const u8 {
    return saveConfigAtPath(allocator, io, config_path, config, false);
}

pub fn saveFullAtPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    config_path: []const u8,
    config: Config,
) ![]const u8 {
    return saveConfigAtPath(allocator, io, config_path, config, true);
}

fn saveConfigAtPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    config_path: []const u8,
    config: Config,
    full: bool,
) ![]const u8 {
    errdefer allocator.free(config_path);
    std.debug.assert(config_path.len > 0);
    std.debug.assert(config.etiquette_reminder_every > 0);
    const parent = path.parentDirectory(config_path) orelse return error.InvalidConfigPath;
    std.debug.assert(parent.len > 0);
    try std.Io.Dir.cwd().createDirPath(io, parent);

    const temp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{config_path});
    defer allocator.free(temp_path);
    std.debug.assert(temp_path.len == config_path.len + 4);
    const original = std.Io.Dir.cwd().readFileAlloc(
        io,
        config_path,
        allocator,
        .limited(64 * 1024),
    ) catch |err| switch (err) {
        error.FileNotFound => try allocator.dupe(u8, "{}"),
        else => return err,
    };
    defer allocator.free(original);
    var document = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        original,
        .{ .allocate = .alloc_always },
    );
    defer document.deinit();
    if (document.value != .object) return error.InvalidConfigObject;
    const a = document.arena.allocator();
    try document.value.object.put(a, "backend", .{ .string = @tagName(config.backend) });
    try document.value.object.put(a, "model", if (config.model) |v| .{ .string = v } else .null);
    try document.value.object.put(
        a,
        "max_turns",
        if (config.max_turns) |v| .{ .integer = v } else .null,
    );
    try document.value.object.put(
        a,
        "context_mode",
        .{ .string = @tagName(config.context_mode) },
    );
    try document.value.object.put(
        a,
        "compact_threshold_pct",
        if (config.compact_threshold_pct) |v| .{ .integer = v } else .null,
    );
    try document.value.object.put(
        a,
        "context_window",
        if (config.context_window) |v| try encodeUnsigned(a, v) else .null,
    );
    try document.value.object.put(
        a,
        "turn_timeout_seconds",
        if (config.turn_timeout_seconds) |v| try encodeUnsigned(a, v) else .null,
    );
    if (full) try encodeFullConfig(a, &document.value.object, config);
    var etiquette_object: std.json.ObjectMap = .empty;
    if (document.value.object.getPtr("etiquette")) |existing| {
        if (existing.* != .object) return error.InvalidFieldType;
        etiquette_object = existing.object;
    }
    try etiquette_object.put(a, "reminder_every", .{ .integer = config.etiquette_reminder_every });
    try document.value.object.put(a, "etiquette", .{ .object = etiquette_object });
    const encoded = try std.json.Stringify.valueAlloc(allocator, document.value, .{});
    defer allocator.free(encoded);
    {
        const file = try std.Io.Dir.cwd().createFile(io, temp_path, .{
            .truncate = true,
            .permissions = .fromMode(0o600),
        });
        defer file.close(io);
        try file.writeStreamingAll(io, encoded);
        try file.sync(io);
    }
    try std.Io.Dir.rename(std.Io.Dir.cwd(), temp_path, std.Io.Dir.cwd(), config_path, io);
    return config_path;
}

fn encodeFullConfig(a: std.mem.Allocator, object: *std.json.ObjectMap, config: Config) !void {
    inline for (.{ "backend_bin", "reasoning_effort", "prompt_file", "log_dir" }) |key| {
        const value = @field(config, key);
        try object.put(a, key, if (value) |v| .{ .string = v } else .null);
    }
    inline for (.{ "token_budget", "timeout_seconds" }) |key| {
        const value = @field(config, key);
        try object.put(a, key, if (value) |v| try encodeUnsigned(a, v) else .null);
    }
    inline for (.{ "env_files", "path_prepend", "extra_backend_args" }) |key| {
        try object.put(a, key, try encodeStrings(a, @field(config, key)));
    }
    try object.put(a, "output_mode", .{ .string = @tagName(config.output_mode) });
    try object.put(a, "verify_enabled", .{ .bool = config.verify_enabled });
    _ = object.orderedRemove("sandbox");
    _ = object.orderedRemove("yolo");
    if (config.sandbox) |policy| {
        try object.put(a, "sandbox", .{ .string = @tagName(policy) });
    } else if (config.yolo) {
        try object.put(a, "yolo", .{ .bool = true });
    }
    var env: std.json.ObjectMap = .empty;
    for (config.env) |entry| try env.put(a, entry.key, .{ .string = entry.value });
    try object.put(a, "env", .{ .object = env });
    const settings = config.verifier_options;
    var verifier: std.json.ObjectMap = .empty;
    if (config.verifier) |value| try verifier.put(a, "backend", .{ .string = @tagName(value) });
    inline for (.{
        .{ "model", "model_explicit" },
        .{ "backend_bin", "backend_bin_explicit" },
        .{ "reasoning_effort", "reasoning_explicit" },
    }) |field| {
        const value = @field(settings, field[0]);
        if (@field(settings, field[1]) or value != null) {
            try verifier.put(a, field[0], if (value) |v| .{ .string = v } else .null);
        }
    }
    if (settings.args_explicit or settings.args.len > 0) {
        try verifier.put(a, "args", try encodeStrings(a, settings.args));
    }
    try object.put(a, "verifier", .{ .object = verifier });
}

fn encodeStrings(a: std.mem.Allocator, values: []const []const u8) !std.json.Value {
    var array: std.json.Array = .init(a);
    try array.ensureTotalCapacity(values.len);
    for (values) |value| array.appendAssumeCapacity(.{ .string = value });
    return .{ .array = array };
}
