const std = @import("std");
const nav_index = @import("nav_index.zig");
const nav_store = @import("nav_store.zig");
const scip_compile = @import("scip_compile.zig");
const scip_proto = @import("scip_proto.zig");

pub const default_timeout_ms: u64 = 5 * 60 * 1000;
pub const max_timeout_ms: u64 = 60 * 60 * 1000;
pub const max_stderr_tail_bytes: usize = 1024;
const watchdog_grace_ns: u64 = 50 * std.time.ns_per_ms;
const staging_dir_name = ".tmp";

pub const Language = enum {
    java,
    ruby,
    typescript,
};

pub const Spec = struct {
    language: Language,
    program: []const u8,
    markers: []const []const u8,
};

pub const specs = [_]Spec{
    .{
        .language = .java,
        .program = "scip-java",
        .markers = &.{ "pom.xml", "build.gradle", "build.gradle.kts" },
    },
    .{
        .language = .ruby,
        .program = "scip-ruby",
        .markers = &.{"Gemfile"},
    },
    .{
        .language = .typescript,
        .program = "scip-typescript",
        .markers = &.{ "tsconfig.json", "package.json" },
    },
};

pub const CommandArgv = struct {
    items: [4][]const u8,
    len: usize,

    pub fn slice(self: *const CommandArgv) []const []const u8 {
        std.debug.assert(self.len == 3 or self.len == 4);
        return self.items[0..self.len];
    }
};

pub const ProcessStatus = enum {
    ok,
    missing_binary,
    timed_out,
    failed,
};

pub const ProcessRequest = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    cwd: []const u8,
    output_path: []const u8,
    timeout_ms: u64,
    environment: ?*const std.process.Environ.Map = null,
};

pub const ProcessResult = struct {
    status: ProcessStatus,
    exit_code: ?i32 = null,
    stderr_tail: []u8 = &.{},

    pub fn deinit(self: ProcessResult, allocator: std.mem.Allocator) void {
        if (self.stderr_tail.len > 0) allocator.free(self.stderr_tail);
    }
};

pub const ProcessRunner = struct {
    context: *anyopaque,
    runFn: *const fn (context: *anyopaque, request: ProcessRequest) anyerror!ProcessResult,

    pub fn run(self: ProcessRunner, request: ProcessRequest) anyerror!ProcessResult {
        std.debug.assert(request.argv.len > 0);
        std.debug.assert(request.cwd.len > 0);
        std.debug.assert(request.output_path.len > 0);
        std.debug.assert(request.timeout_ms > 0);
        return self.runFn(self.context, request);
    }
};

pub const RealProcessRunner = struct {
    pub fn runner(self: *RealProcessRunner) ProcessRunner {
        return .{
            .context = @ptrCast(self),
            .runFn = RealProcessRunner.run,
        };
    }

    fn run(_: *anyopaque, request: ProcessRequest) anyerror!ProcessResult {
        std.debug.assert(request.argv.len > 0);
        std.debug.assert(request.cwd.len > 0);
        std.debug.assert(request.timeout_ms > 0);

        var child = std.process.spawn(request.io, .{
            .argv = request.argv,
            .cwd = .{ .path = request.cwd },
            .environ_map = request.environment,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = 0,
        }) catch |err| switch (err) {
            error.FileNotFound => return .{ .status = .missing_binary },
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{
                .status = .failed,
                .stderr_tail = try request.allocator.dupe(u8, @errorName(err)),
            },
        };
        var child_reaped = false;
        defer if (!child_reaped) child.kill(request.io);

        const child_id = child.id orelse return error.MissingChildId;
        std.debug.assert(child_id > 0);

        var watchdog = Watchdog.init(request.io, child_id, request.timeout_ms);
        defer _ = watchdog.finish();
        try watchdog.start();

        var reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
        var readers: std.Io.File.MultiReader = undefined;
        readers.init(request.allocator, request.io, reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer readers.deinit();

        const stdout_reader = readers.reader(0);
        const stderr_reader = readers.reader(1);
        while (readers.fill(4096, .none)) |_| {
            if (stdout_reader.buffered().len > 0) stdout_reader.tossBuffered();
            if (stderr_reader.buffered().len > max_stderr_tail_bytes) {
                stderr_reader.toss(stderr_reader.buffered().len - max_stderr_tail_bytes);
            }
        } else |err| switch (err) {
            error.EndOfStream => {},
            else => {
                _ = watchdog.finish();
                return .{
                    .status = .failed,
                    .stderr_tail = try request.allocator.dupe(u8, @errorName(err)),
                };
            },
        }

        const timed_out = watchdog.finish();
        const term = child.wait(request.io) catch |err| {
            child_reaped = true;
            if (timed_out) return .{ .status = .timed_out };
            return .{
                .status = .failed,
                .stderr_tail = try request.allocator.dupe(u8, @errorName(err)),
            };
        };
        child_reaped = true;

        if (timed_out) return .{ .status = .timed_out };

        readers.checkAnyError() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{
                .status = .failed,
                .stderr_tail = try request.allocator.dupe(u8, @errorName(err)),
            },
        };

        switch (term) {
            .exited => |code| {
                if (code == 0) return .{ .status = .ok };
                const stderr_tail = try readers.toOwnedSlice(1);
                return .{
                    .status = .failed,
                    .exit_code = @intCast(code),
                    .stderr_tail = stderr_tail,
                };
            },
            .signal => |sig| {
                const stderr_tail = try readers.toOwnedSlice(1);
                return .{
                    .status = .failed,
                    .exit_code = -@as(i32, @intCast(@backingInt(sig))),
                    .stderr_tail = stderr_tail,
                };
            },
            else => {
                const stderr_tail = try readers.toOwnedSlice(1);
                return .{
                    .status = .failed,
                    .stderr_tail = stderr_tail,
                };
            },
        }
    }
};

const Watchdog = struct {
    io: std.Io,
    child_id: std.process.Child.Id,
    timeout_ns: u64,
    wake: std.Io.Event = .unset,
    reaped: std.atomic.Value(bool) = .init(false),
    timed_out: bool = false,
    thread: ?std.Thread = null,

    fn init(io: std.Io, child_id: std.process.Child.Id, timeout_ms: u64) Watchdog {
        std.debug.assert(child_id > 0);
        std.debug.assert(timeout_ms > 0);
        return .{
            .io = io,
            .child_id = child_id,
            .timeout_ns = timeout_ms *| std.time.ns_per_ms,
        };
    }

    fn start(self: *Watchdog) !void {
        std.debug.assert(self.thread == null);
        std.debug.assert(self.timeout_ns > 0);
        self.thread = try std.Thread.spawn(.{}, Watchdog.run, .{self});
    }

    fn finish(self: *Watchdog) bool {
        self.reaped.store(true, .release);
        self.wake.set(self.io);
        if (self.thread) |thread| thread.join();
        self.thread = null;
        return self.timed_out;
    }

    fn run(self: *Watchdog) void {
        std.debug.assert(self.timeout_ns > 0);
        if (self.awaitWake(self.timeout_ns)) return;
        if (self.canceled()) return;
        self.timed_out = true;
        _ = std.c.kill(-self.child_id, .TERM);
        if (self.awaitWake(watchdog_grace_ns)) return;
        if (self.canceled()) return;
        _ = std.c.kill(-self.child_id, .KILL);
    }

    fn canceled(self: *Watchdog) bool {
        return self.wake.isSet() or self.reaped.load(.acquire);
    }

    fn awaitWake(self: *Watchdog, timeout_ns: u64) bool {
        std.debug.assert(timeout_ns > 0);
        self.wake.waitTimeout(self.io, .{ .duration = .{
            .raw = .{ .nanoseconds = @intCast(@min(timeout_ns, std.math.maxInt(i96))) },
            .clock = .awake,
        } }) catch return false;
        return true;
    }
};

pub const EnsureOptions = struct {
    repo_root: []const u8,
    sha: []const u8,
    checkout_root: ?[]const u8 = null,
    cache_root: ?[]const u8 = null,
    timeout_ms: u64 = default_timeout_ms,
    environment: ?*const std.process.Environ.Map = null,
    runner: ?ProcessRunner = null,
};

pub const EnsureStatus = enum {
    cached,
    indexed,
    missing_indexer,
    unsupported_language,
    failed,
    timed_out,
};

pub const EnsureResult = struct {
    status: EnsureStatus,
    language: ?Language = null,
    program: ?[]const u8 = null,
    cache_dir: ?[]u8 = null,
    scip_path: ?[]u8 = null,
    nav_path: ?[]u8 = null,
    message: []u8,

    pub fn deinit(self: *EnsureResult, allocator: std.mem.Allocator) void {
        if (self.cache_dir) |path| allocator.free(path);
        if (self.scip_path) |path| allocator.free(path);
        if (self.nav_path) |path| allocator.free(path);
        allocator.free(self.message);
        self.* = undefined;
    }

    pub fn ok(self: EnsureResult) bool {
        return self.status == .cached or self.status == .indexed;
    }
};

pub fn forLanguage(language: Language) Spec {
    return switch (language) {
        .java => specs[0],
        .ruby => specs[1],
        .typescript => specs[2],
    };
}

pub fn forRoot(io: std.Io, root: []const u8) ?Spec {
    if (root.len == 0 or std.mem.indexOfScalar(u8, root, 0) != null) return null;
    const dir = std.Io.Dir.cwd().openDir(io, root, .{ .follow_symlinks = false }) catch return null;
    defer dir.close(io);
    for (specs) |spec| {
        for (spec.markers) |marker| {
            const stat = dir.statFile(io, marker, .{}) catch continue;
            if (stat.kind == .file) return spec;
        }
    }
    return null;
}

pub fn buildCommandArgv(language: Language, output_path: []const u8) CommandArgv {
    std.debug.assert(output_path.len > 0);
    return switch (language) {
        .java => .{
            .items = .{ "scip-java", "index", "--output", output_path },
            .len = 4,
        },
        .ruby => .{
            .items = .{ "scip-ruby", "--index-file", output_path, "" },
            .len = 3,
        },
        .typescript => .{
            .items = .{ "scip-typescript", "index", "--output", output_path },
            .len = 4,
        },
    };
}

pub fn ensureIndex(
    allocator: std.mem.Allocator,
    io: std.Io,
    opts: EnsureOptions,
) !EnsureResult {
    if (opts.timeout_ms == 0 or opts.timeout_ms > max_timeout_ms) return error.InvalidTimeout;

    const checkout_root = opts.checkout_root orelse opts.repo_root;
    if (checkout_root.len == 0 or !std.fs.path.isAbsolute(checkout_root) or std.mem.indexOfScalar(u8, checkout_root, 0) != null) {
        return error.InvalidRepoRoot;
    }

    const effective_cache_root = try resolveCacheRootAlloc(allocator, opts.cache_root);
    defer allocator.free(effective_cache_root);

    const cache_dir = try nav_store.cacheDirAlloc(allocator, effective_cache_root, opts.repo_root, opts.sha);
    errdefer allocator.free(cache_dir);

    const detected = forRoot(io, checkout_root);

    if (try tryLoadCachedResult(allocator, io, effective_cache_root, opts.repo_root, opts.sha, cache_dir, detected)) |cached_res| {
        return cached_res;
    }

    const spec = detected orelse {
        allocator.free(cache_dir);
        return .{
            .status = .unsupported_language,
            .message = try allocator.dupe(u8, "No supported SCIP project markers found (java, ruby, typescript)"),
        };
    };

    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, cache_dir, .{ .permissions = .fromMode(0o700) });
    var dir_closed = false;
    errdefer if (!dir_closed) dir.close(io);

    dir.deleteTree(io, staging_dir_name) catch {};
    try dir.createDirPath(io, staging_dir_name);
    var staging_cleaned = false;
    defer if (!staging_cleaned) {
        dir.deleteTree(io, staging_dir_name) catch {};
    };

    const staging_scip_path = try std.fmt.allocPrint(allocator, "{s}/{s}/{s}", .{ cache_dir, staging_dir_name, nav_store.scip_file_name });
    defer allocator.free(staging_scip_path);

    const argv = buildCommandArgv(spec.language, staging_scip_path);
    var real_runner = RealProcessRunner{};
    const runner = opts.runner orelse real_runner.runner();

    const run_result = runner.run(.{
        .allocator = allocator,
        .io = io,
        .argv = argv.slice(),
        .cwd = checkout_root,
        .output_path = staging_scip_path,
        .timeout_ms = opts.timeout_ms,
        .environment = opts.environment,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            dir.deleteTree(io, staging_dir_name) catch {};
            staging_cleaned = true;
            dir.close(io);
            dir_closed = true;
            std.Io.Dir.cwd().deleteDir(io, cache_dir) catch {};
            allocator.free(cache_dir);
            return .{
                .status = .failed,
                .language = spec.language,
                .program = spec.program,
                .message = try std.fmt.allocPrint(allocator, "{s} failed to run: {s}", .{ spec.program, @errorName(err) }),
            };
        },
    };
    defer run_result.deinit(allocator);

    switch (run_result.status) {
        .missing_binary => {
            cleanupEmptyCacheDir(io, &dir, &dir_closed, &staging_cleaned, cache_dir);
            allocator.free(cache_dir);
            return .{
                .status = .missing_indexer,
                .language = spec.language,
                .program = spec.program,
                .message = try std.fmt.allocPrint(allocator, "{s} binary not found in PATH", .{spec.program}),
            };
        },
        .timed_out => {
            cleanupEmptyCacheDir(io, &dir, &dir_closed, &staging_cleaned, cache_dir);
            allocator.free(cache_dir);
            return .{
                .status = .timed_out,
                .language = spec.language,
                .program = spec.program,
                .message = try std.fmt.allocPrint(allocator, "{s} timed out after {d}ms", .{ spec.program, opts.timeout_ms }),
            };
        },
        .failed => {
            cleanupEmptyCacheDir(io, &dir, &dir_closed, &staging_cleaned, cache_dir);
            allocator.free(cache_dir);
            return .{
                .status = .failed,
                .language = spec.language,
                .program = spec.program,
                .message = try formatFailureMessageAlloc(allocator, spec.program, run_result.exit_code, run_result.stderr_tail),
            };
        },
        .ok => {},
    }

    const staging_rel = staging_dir_name ++ "/" ++ nav_store.scip_file_name;
    const scip_bytes = dir.readFileAlloc(io, staging_rel, allocator, .limited(scip_proto.max_input_bytes + 1)) catch |err| {
        cleanupEmptyCacheDir(io, &dir, &dir_closed, &staging_cleaned, cache_dir);
        allocator.free(cache_dir);
        return .{
            .status = .failed,
            .language = spec.language,
            .program = spec.program,
            .message = try std.fmt.allocPrint(allocator, "{s} did not produce readable {s}: {s}", .{ spec.program, nav_store.scip_file_name, @errorName(err) }),
        };
    };
    defer allocator.free(scip_bytes);

    if (scip_bytes.len == 0) {
        cleanupEmptyCacheDir(io, &dir, &dir_closed, &staging_cleaned, cache_dir);
        allocator.free(cache_dir);
        return .{
            .status = .failed,
            .language = spec.language,
            .program = spec.program,
            .message = try std.fmt.allocPrint(allocator, "{s} produced an empty {s}", .{ spec.program, nav_store.scip_file_name }),
        };
    }
    if (scip_bytes.len > scip_proto.max_input_bytes) {
        cleanupEmptyCacheDir(io, &dir, &dir_closed, &staging_cleaned, cache_dir);
        allocator.free(cache_dir);
        return .{
            .status = .failed,
            .language = spec.language,
            .program = spec.program,
            .message = try std.fmt.allocPrint(allocator, "{s} output exceeded {d} byte limit", .{ spec.program, scip_proto.max_input_bytes }),
        };
    }

    var snapshot = scip_compile.compileScipAlloc(allocator, scip_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            cleanupEmptyCacheDir(io, &dir, &dir_closed, &staging_cleaned, cache_dir);
            allocator.free(cache_dir);
            return .{
                .status = .failed,
                .language = spec.language,
                .program = spec.program,
                .message = try std.fmt.allocPrint(allocator, "{s} produced invalid SCIP index: {s}", .{ spec.program, @errorName(err) }),
            };
        },
    };
    defer snapshot.deinit(allocator);

    try nav_store.writeSnapshotCache(allocator, io, effective_cache_root, opts.repo_root, opts.sha, &snapshot);
    errdefer dir.deleteFile(io, nav_store.nav_file_name) catch {};

    try dir.rename(staging_rel, dir, nav_store.scip_file_name, io);
    dir.deleteTree(io, staging_dir_name) catch {};
    staging_cleaned = true;
    dir.close(io);
    dir_closed = true;

    const scip_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ cache_dir, nav_store.scip_file_name });
    errdefer allocator.free(scip_path);
    const nav_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ cache_dir, nav_store.nav_file_name });
    errdefer allocator.free(nav_path);
    const message = try std.fmt.allocPrint(allocator, "Indexed {s} project with {s}", .{ @tagName(spec.language), spec.program });

    return .{
        .status = .indexed,
        .language = spec.language,
        .program = spec.program,
        .cache_dir = cache_dir,
        .scip_path = scip_path,
        .nav_path = nav_path,
        .message = message,
    };
}

pub fn cleanCache(
    allocator: std.mem.Allocator,
    io: std.Io,
    cache_root: ?[]const u8,
    repo_root: ?[]const u8,
) !usize {
    const owned_root = try resolveCacheRootAlloc(allocator, cache_root);
    defer allocator.free(owned_root);

    if (repo_root) |repo| {
        const repo_dir = try nav_store.repoCacheDirAlloc(allocator, owned_root, repo);
        defer allocator.free(repo_dir);
        const opened = std.Io.Dir.openDirAbsolute(io, repo_dir, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return 0,
            else => return err,
        };
        opened.close(io);
        try std.Io.Dir.cwd().deleteTree(io, repo_dir);
        return 1;
    }

    const dir = std.Io.Dir.openDirAbsolute(io, owned_root, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return 0,
        else => return err,
    };
    defer dir.close(io);

    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (!isRepoHashDirName(entry.name)) continue;
        try names.append(allocator, try allocator.dupe(u8, entry.name));
    }

    for (names.items) |name| {
        try dir.deleteTree(io, name);
    }
    return names.items.len;
}

fn tryLoadCachedResult(
    allocator: std.mem.Allocator,
    io: std.Io,
    effective_cache_root: []const u8,
    repo_root: []const u8,
    sha: []const u8,
    cache_dir: []u8,
    detected: ?Spec,
) !?EnsureResult {
    const dir = std.Io.Dir.openDirAbsolute(io, cache_dir, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    defer dir.close(io);

    const has_nav = fileExists(dir, io, nav_store.nav_file_name);
    const has_scip = fileExists(dir, io, nav_store.scip_file_name);
    if (!has_nav and !has_scip) return null;

    if (!has_nav and has_scip) {
        const scip_bytes = dir.readFileAlloc(io, nav_store.scip_file_name, allocator, .limited(scip_proto.max_input_bytes + 1)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                allocator.free(cache_dir);
                return .{
                    .status = .failed,
                    .language = if (detected) |spec| spec.language else null,
                    .program = if (detected) |spec| spec.program else null,
                    .message = try std.fmt.allocPrint(allocator, "Cached {s} could not be read: {s}", .{ nav_store.scip_file_name, @errorName(err) }),
                };
            },
        };
        defer allocator.free(scip_bytes);

        if (scip_bytes.len > scip_proto.max_input_bytes) {
            allocator.free(cache_dir);
            return .{
                .status = .failed,
                .language = if (detected) |spec| spec.language else null,
                .program = if (detected) |spec| spec.program else null,
                .message = try std.fmt.allocPrint(allocator, "Cached {s} exceeded {d} byte limit", .{ nav_store.scip_file_name, scip_proto.max_input_bytes }),
            };
        }

        var snapshot = scip_compile.compileScipAlloc(allocator, scip_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                allocator.free(cache_dir);
                return .{
                    .status = .failed,
                    .language = if (detected) |spec| spec.language else null,
                    .program = if (detected) |spec| spec.program else null,
                    .message = try std.fmt.allocPrint(allocator, "Cached {s} failed to compile: {s}", .{ nav_store.scip_file_name, @errorName(err) }),
                };
            },
        };
        defer snapshot.deinit(allocator);

        try nav_store.writeSnapshotCache(allocator, io, effective_cache_root, repo_root, sha, &snapshot);
    }

    const scip_path = if (has_scip)
        try std.fmt.allocPrint(allocator, "{s}/{s}", .{ cache_dir, nav_store.scip_file_name })
    else
        null;
    errdefer if (scip_path) |path| allocator.free(path);

    const nav_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ cache_dir, nav_store.nav_file_name });
    errdefer allocator.free(nav_path);

    const message = try allocator.dupe(u8, if (has_nav) "Using cached NavIndex" else "Compiled cached index.scip to nav.json");

    return .{
        .status = .cached,
        .language = if (detected) |spec| spec.language else null,
        .program = if (detected) |spec| spec.program else null,
        .cache_dir = cache_dir,
        .scip_path = scip_path,
        .nav_path = nav_path,
        .message = message,
    };
}

fn cleanupEmptyCacheDir(
    io: std.Io,
    dir: *std.Io.Dir,
    dir_closed: *bool,
    staging_cleaned: *bool,
    cache_dir: []const u8,
) void {
    dir.deleteTree(io, staging_dir_name) catch {};
    staging_cleaned.* = true;
    dir.close(io);
    dir_closed.* = true;
    std.Io.Dir.cwd().deleteDir(io, cache_dir) catch {};
}

fn formatFailureMessageAlloc(
    allocator: std.mem.Allocator,
    program: []const u8,
    exit_code: ?i32,
    stderr_tail: []const u8,
) ![]u8 {
    const trimmed = std.mem.trim(u8, stderr_tail, " \t\r\n");
    if (exit_code) |code| {
        if (trimmed.len > 0) {
            return std.fmt.allocPrint(allocator, "{s} exited with {d}: {s}", .{ program, code, trimmed });
        }
        return std.fmt.allocPrint(allocator, "{s} exited with {d}", .{ program, code });
    }
    if (trimmed.len > 0) {
        return std.fmt.allocPrint(allocator, "{s} failed: {s}", .{ program, trimmed });
    }
    return std.fmt.allocPrint(allocator, "{s} failed", .{program});
}

fn resolveCacheRootAlloc(allocator: std.mem.Allocator, cache_root: ?[]const u8) ![]u8 {
    if (cache_root) |custom| {
        if (custom.len == 0 or !std.fs.path.isAbsolute(custom) or std.mem.indexOfScalar(u8, custom, 0) != null) {
            return error.InvalidCacheRoot;
        }
        var trimmed = custom;
        while (trimmed.len > 1 and trimmed[trimmed.len - 1] == '/') {
            trimmed = trimmed[0 .. trimmed.len - 1];
        }
        return allocator.dupe(u8, trimmed);
    }
    return nav_store.cacheRootAlloc(allocator);
}

fn fileExists(dir: std.Io.Dir, io: std.Io, name: []const u8) bool {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return false;
    return stat.kind == .file;
}

fn isRepoHashDirName(name: []const u8) bool {
    if (name.len != 16) return false;
    for (name) |byte| {
        if (!std.ascii.isHex(byte)) return false;
    }
    return true;
}
