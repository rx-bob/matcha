const std = @import("std");
const protocol = @import("lsp_protocol.zig");
const registry = @import("lsp_registry.zig");
const client_module = @import("lsp_client.zig");
const routes = @import("../serve/serve_routes.zig");
const home_path = @import("../path.zig");
const archive_source = @import("lsp_archive.zig");

pub const max_sessions = 4;
const max_tokens = 24;
const result_lifetime_ms = 10_000;
const max_cached_results = 8;
const max_external_targets_per_request = 8;
const token_lifetime_ms = 300_000;
const max_rpc_ms = 3000;

pub const State = enum { idle, warming_up, ready, unavailable };

pub const Status = struct {
    state: State,
    language: ?registry.Language = null,
    message: ?[]const u8 = null,
};

pub const Operation = enum { definition, references, hover };

pub const Request = struct {
    operation: Operation,
    path: []const u8,
    content: []const u8,
    position: protocol.Position,
    uri: ?[]const u8 = null,
};

pub const Target = struct {
    path: []const u8,
    external: bool = false,
    token: ?[]const u8 = null,
    startLine: u32,
    startCol: u32,
    endLine: u32,
    endCol: u32,
};

pub const External = struct {
    uri: []const u8,
    path: []const u8,
    base: ?[]const u8 = null,
    content: ?[]const u8 = null,
};

const Token = struct {
    id: [32]u8,
    expires: i96,
    external: External,

    fn deinit(self: Token, allocator: std.mem.Allocator) void {
        allocator.free(self.external.uri);
        allocator.free(self.external.path);
        if (self.external.base) |base| allocator.free(base);
        if (self.external.content) |content| allocator.free(content);
    }
};

const Cached = struct {
    key: [32]u8,
    response: []const u8,
    expires: i96,
};

const Session = struct {
    root: []const u8,
    revision: []const u8,
    staged_java_root: ?[]const u8 = null,
    language: registry.Language,
    client: ?client_module.Client = null,
    thread: ?std.Thread = null,
    busy: bool = true,
    state: State = .warming_up,
    message: ?[]const u8 = null,
    cached: [max_cached_results]?Cached = @splat(null),
    next_cached: usize = 0,
    tokens: [max_tokens]?Token = @splat(null),
    next_token: usize = 0,
    last_used: u64 = 0,

    fn deinit(self: *Session, allocator: std.mem.Allocator, io: std.Io) void {
        if (self.thread) |thread| thread.join();
        if (self.client) |*client| client.deinit(allocator, io);
        for (self.cached) |item| if (item) |cached| allocator.free(cached.response);
        for (self.tokens) |entry| if (entry) |token| token.deinit(allocator);
        allocator.free(self.root);
        allocator.free(self.revision);
        if (self.staged_java_root) |staged| allocator.free(staged);
        allocator.destroy(self);
    }
};

pub const Manager = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    sessions: [max_sessions]?*Session = @splat(null),
    sequence: u64 = 0,
    stopping: std.atomic.Value(bool) = .init(false),
    program_override: ?[]const u8 = null,
    source_token_lifetime_ms: u32 = token_lifetime_ms,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Manager {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn deinit(self: *Manager) void {
        self.stopping.store(true, .release);
        for (self.sessions) |entry| if (entry) |session| session.deinit(self.allocator, self.io);
    }

    pub fn status(self: *Manager, root: []const u8, revision: []const u8, language: registry.Language, warm: bool) !Status {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const session = try self.getSession(root, revision, language, warm) orelse return .{
            .state = if (warm) .warming_up else .idle,
            .language = language,
        };
        return .{ .state = session.state, .language = language, .message = session.message };
    }

    fn getSession(self: *Manager, root: []const u8, revision: []const u8, language: registry.Language, warm: bool) !?*Session {
        var slot: ?usize = null;
        var least_recent: ?usize = null;
        var previous_revision: ?usize = null;
        for (self.sessions, 0..) |entry, index| {
            const session = entry orelse {
                slot = index;
                continue;
            };
            if (session.language == language and std.mem.eql(u8, session.root, root)) {
                if (std.mem.eql(u8, session.revision, revision)) {
                    self.sequence += 1;
                    session.last_used = self.sequence;
                    return session;
                }
                if (session.busy) return null;
                previous_revision = index;
            }
            if (!session.busy and (least_recent == null or session.last_used < self.sessions[least_recent.?].?.last_used)) least_recent = index;
        }
        if (!warm) return null;
        const index = previous_revision orelse slot orelse least_recent orelse return null;
        const old = self.sessions[index];
        const session = try self.allocator.create(Session);
        errdefer self.allocator.destroy(session);
        const owned = try self.allocator.dupe(u8, root);
        errdefer self.allocator.free(owned);
        const owned_revision = try self.allocator.dupe(u8, revision);
        errdefer self.allocator.free(owned_revision);
        self.sequence += 1;
        session.* = .{ .root = owned, .revision = owned_revision, .language = language, .last_used = self.sequence };
        session.thread = try std.Thread.spawn(.{}, initialize, .{ self, session, old });
        self.sessions[index] = session;
        return session;
    }

    fn initialize(self: *Manager, session: *Session, old: ?*Session) void {
        if (old) |retired| retired.deinit(self.allocator, self.io);
        const spec = registry.forLanguage(session.language);
        const client = self.startClient(session, self.program_override orelse spec.program);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (client) |started| {
            session.client = started;
            session.state = .ready;
        } else |err| {
            session.state = .unavailable;
            session.message = switch (err) {
                error.FileNotFound => switch (session.language) {
                    .java => "jdtls not found in PATH",
                    .ruby => "ruby-lsp not found in PATH",
                    .zig => "zls not found in PATH",
                },
                error.LanguageServerTimeout => "Language server startup timed out",
                else => "Language server failed to start",
            };
        }
        session.busy = false;
    }

    fn startClient(self: *Manager, session: *Session, binary: []const u8) !client_module.Client {
        const allocator = self.allocator;
        if (session.language == .java and self.program_override == null) {
            const workspace = try registry.defaultWorkspaceAlloc(allocator, session.root);
            defer allocator.free(workspace);
            try std.Io.Dir.cwd().createDirPath(self.io, workspace);
            session.staged_java_root = try registry.prepareGradleProjectAlloc(allocator, self.io, session.root, workspace);
            const java_root = session.staged_java_root orelse session.root;
            const root_uri = try uriAlloc(allocator, java_root);
            defer allocator.free(root_uri);
            return client_module.Client.startCancellable(allocator, self.io, &.{ binary, "-data", workspace, "--jvm-arg=-Djava.import.generatesMetadataFilesAtProjectRoot=false" }, java_root, root_uri, &self.stopping, true);
        }
        const root_uri = try uriAlloc(allocator, session.root);
        defer allocator.free(root_uri);
        return client_module.Client.startCancellable(allocator, self.io, &.{binary}, session.root, root_uri, &self.stopping, false);
    }

    pub fn navigate(self: *Manager, allocator: std.mem.Allocator, root: []const u8, revision: []const u8, language: registry.Language, request: Request) ![]u8 {
        const key = requestKey(request);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const session = try self.getSession(root, revision, language, true) orelse return navigationStatus(allocator, request.operation, .warming_up, null);
        const now = std.Io.Clock.awake.now(self.io).toNanoseconds();
        for (session.cached) |item| {
            const cached = item orelse continue;
            if (std.mem.eql(u8, &cached.key, &key) and cached.expires > now) return allocator.dupe(u8, cached.response);
        }
        if (session.state != .ready) return navigationStatus(allocator, request.operation, session.state, session.message);
        if (session.busy) return navigationStatus(allocator, request.operation, .warming_up, null);
        const owned_path = try self.allocator.dupe(u8, request.path);
        errdefer self.allocator.free(owned_path);
        const owned_content = try self.allocator.dupe(u8, request.content);
        errdefer self.allocator.free(owned_content);
        const owned_uri = if (request.uri) |uri| try self.allocator.dupe(u8, uri) else null;
        errdefer if (owned_uri) |uri| self.allocator.free(uri);
        const pending = try navigationStatus(allocator, request.operation, .warming_up, null);
        errdefer allocator.free(pending);
        if (session.thread) |thread| thread.join();
        session.thread = null;
        session.thread = try std.Thread.spawn(.{}, runRequest, .{ self, session, key, Request{
            .operation = request.operation,
            .path = owned_path,
            .content = owned_content,
            .position = request.position,
            .uri = owned_uri,
        } });
        session.busy = true;
        return pending;
    }

    fn runRequest(self: *Manager, session: *Session, key: [32]u8, request: Request) void {
        defer self.allocator.free(request.path);
        defer self.allocator.free(request.content);
        defer if (request.uri) |uri| self.allocator.free(uri);
        const body = self.runRpc(session, request) catch |err| navigationStatus(self.allocator, request.operation, .unavailable, switch (err) {
            error.LanguageServerTimeout => "Language server request timed out",
            else => "Language server could not complete this request",
        }) catch null;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        session.busy = false;
        if (body) |value| {
            const index = session.next_cached;
            if (session.cached[index]) |cached| self.allocator.free(cached.response);
            session.cached[index] = .{ .key = key, .response = value, .expires = client_module.deadlineAfter(self.io, result_lifetime_ms) };
            session.next_cached = (index + 1) % max_cached_results;
        }
        if (!session.client.?.healthy) {
            session.state = .unavailable;
            session.message = "Language server connection closed";
        }
    }

    fn runRpc(self: *Manager, session: *Session, request: Request) ![]u8 {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        const uri = if (request.uri) |uri| uri else blk: {
            const full_path = try std.fs.path.join(scratch, &.{ session.root, request.path });
            break :blk try uriAlloc(scratch, full_path);
        };
        const deadline = client_module.deadlineAfter(self.io, max_rpc_ms);
        const client = &session.client.?;
        if (request.uri == null) try client.didOpen(self.allocator, self.io, deadline, uri, @tagName(session.language), request.content);
        const method = switch (request.operation) {
            .definition => "textDocument/definition",
            .references => "textDocument/references",
            .hover => "textDocument/hover",
        };
        const reply = try client.request(scratch, self.io, deadline, method, .{
            .textDocument = .{ .uri = uri },
            .position = request.position,
            .context = if (request.operation == .references) .{ .includeDeclaration = true } else null,
        });
        defer reply.deinit();
        const result = protocol.field(reply.value, "result").?;
        if (request.operation == .hover) {
            var markdown: [protocol.max_hover_bytes]u8 = undefined;
            const hover = protocol.readHover(result, &markdown);
            return std.json.Stringify.valueAlloc(self.allocator, .{ .state = State.ready, .markdown = hover.markdown }, .{});
        }
        var locations: [protocol.max_locations]protocol.Location = undefined;
        var targets: [protocol.max_locations]Target = undefined;
        var count: usize = 0;
        var external_count: usize = 0;
        var unavailable_dependency = false;
        for (try protocol.readLocations(result, &locations)) |location| {
            var target: Target = .{
                .path = undefined,
                .startLine = location.range.start.line + 1,
                .startCol = location.range.start.character + 1,
                .endLine = location.range.end.line + 1,
                .endCol = location.range.end.character + 1,
            };
            const relative = try relativePath(scratch, session.root, location.uri) orelse
                if (session.staged_java_root) |staged| try relativePath(scratch, staged, location.uri) else null;
            if (relative) |path| {
                target.path = path;
            } else {
                if (external_count >= max_external_targets_per_request) continue;
                const outside = try self.externalTarget(scratch, session, location.uri, deadline) orelse {
                    unavailable_dependency = true;
                    continue;
                };
                target.path = outside.path;
                target.external = true;
                const id = try self.storeToken(session, outside);
                target.token = try scratch.dupe(u8, &id);
                external_count += 1;
            }
            targets[count] = target;
            count += 1;
        }
        return std.json.Stringify.valueAlloc(self.allocator, .{
            .state = State.ready,
            .locations = targets[0..count],
            .message = if (unavailable_dependency) "Some dependency source targets are unavailable. Inspect hover for their signatures." else null,
        }, .{ .emit_null_optional_fields = false });
    }

    fn externalTarget(self: *Manager, allocator: std.mem.Allocator, session: *Session, uri: []const u8, deadline: i96) !?External {
        if (session.language != .java) return null;
        if (std.mem.startsWith(u8, uri, "jar:file:///")) {
            const separator = std.mem.indexOf(u8, uri, "!/") orelse return null;
            const archive = try filePath(allocator, uri["jar:".len..separator]) orelse return null;
            defer allocator.free(archive);
            const extension = std.fs.path.extension(archive);
            if (!std.ascii.eqlIgnoreCase(extension, ".jar") and !std.ascii.eqlIgnoreCase(extension, ".zip")) return null;
            const member = routes.percentDecode(allocator, uri[separator + 2 ..]) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return null,
            };
            defer allocator.free(member);
            const base = if (below(session.root, archive) != null)
                session.root
            else
                (try dependencyRootAlloc(allocator, archive)) orelse return null;
            defer if (base.ptr != session.root.ptr) allocator.free(base);
            const content = archive_source.readJavaSourceAlloc(allocator, self.io, base, below(base, archive).?, member, deadline) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return null,
            };
            errdefer allocator.free(content);
            return .{ .uri = uri, .path = try allocator.dupe(u8, member), .content = content };
        }
        if (std.mem.startsWith(u8, uri, "jdt://contents/")) {
            if (deadline - std.Io.Clock.awake.now(self.io).toNanoseconds() < 200 * std.time.ns_per_ms) return null;
            const response = session.client.?.request(allocator, self.io, deadline, "java/classFileContents", .{ .uri = uri }) catch return null;
            defer response.deinit();
            const result = protocol.field(response.value, "result") orelse return null;
            if (result != .string or result.string.len == 0 or result.string.len > 2 * 1024 * 1024) return null;
            const url_path = uri[0 .. std.mem.indexOfScalar(u8, uri, '?') orelse uri.len];
            const basename = try routes.percentDecode(allocator, std.fs.path.basename(url_path));
            const name = std.fs.path.stem(basename);
            const path = try std.fmt.allocPrint(allocator, "{s}.java", .{name});
            return .{ .uri = uri, .path = path, .content = try allocator.dupe(u8, result.string) };
        }
        const full = try filePath(allocator, uri) orelse return null;
        defer allocator.free(full);
        const spec = registry.forPath(full) orelse return null;
        if (spec.language != .java) return null;
        const base = try dependencyRootAlloc(allocator, full) orelse return null;
        errdefer allocator.free(base);
        const relative = try allocator.dupe(u8, below(base, full).?);
        return .{ .uri = uri, .path = relative, .base = base };
    }

    fn storeToken(self: *Manager, session: *Session, outside: External) ![32]u8 {
        var random: [16]u8 = undefined;
        try self.io.randomSecure(&random);
        const id = std.fmt.bytesToHex(random, .lower);
        const owned = try ownExternal(self.allocator, outside);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const index = session.next_token;
        if (session.tokens[index]) |token| token.deinit(self.allocator);
        session.tokens[index] = .{ .id = id, .expires = client_module.deadlineAfter(self.io, self.source_token_lifetime_ms), .external = owned };
        session.next_token = (index + 1) % max_tokens;
        return id;
    }

    pub fn external(self: *Manager, allocator: std.mem.Allocator, root: []const u8, revision: []const u8, id: []const u8) !?External {
        if (id.len != 32) return null;
        const now = std.Io.Clock.awake.now(self.io).toNanoseconds();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.sessions) |entry| {
            const session = entry orelse continue;
            if (!std.mem.eql(u8, session.root, root) or !std.mem.eql(u8, session.revision, revision)) continue;
            for (session.tokens) |item| {
                const token = item orelse continue;
                if (token.expires > now and std.mem.eql(u8, &token.id, id)) return try ownExternal(allocator, token.external);
            }
        }
        return null;
    }
};

fn ownExternal(allocator: std.mem.Allocator, target: External) !External {
    const uri = try allocator.dupe(u8, target.uri);
    errdefer allocator.free(uri);
    const path = try allocator.dupe(u8, target.path);
    errdefer allocator.free(path);
    const base = if (target.base) |value| try allocator.dupe(u8, value) else null;
    errdefer if (base) |value| allocator.free(value);
    return .{ .uri = uri, .path = path, .base = base, .content = if (target.content) |value| try allocator.dupe(u8, value) else null };
}

fn navigationStatus(allocator: std.mem.Allocator, operation: Operation, state: State, message: ?[]const u8) ![]u8 {
    return if (operation == .hover)
        std.json.Stringify.valueAlloc(allocator, .{ .state = state, .message = message }, .{})
    else
        std.json.Stringify.valueAlloc(allocator, .{ .state = state, .locations = &[_]Target{}, .message = message }, .{});
}

fn requestKey(request: Request) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(&.{@backingInt(request.operation)});
    hash.update(std.mem.asBytes(&request.position.line));
    hash.update(std.mem.asBytes(&request.position.character));
    hash.update(request.uri orelse request.path);
    hash.update(&.{0});
    hash.update(request.content);
    var key: [32]u8 = undefined;
    hash.final(&key);
    return key;
}

pub fn uriAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const encoded = try routes.encodeArtifactPath(allocator, path);
    defer allocator.free(encoded);
    return std.fmt.allocPrint(allocator, "file://{s}", .{encoded});
}

fn filePath(allocator: std.mem.Allocator, uri: []const u8) !?[]const u8 {
    if (!std.mem.startsWith(u8, uri, "file:///")) return null;
    const path = routes.percentDecode(allocator, uri["file://".len..]) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    routes.validateRelativePath(path[1..]) catch {
        allocator.free(path);
        return null;
    };
    return path;
}

fn dependencyRootAlloc(allocator: std.mem.Allocator, path: []const u8) !?[]const u8 {
    const home = home_path.getHome(allocator) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    defer allocator.free(home);
    for ([_][]const u8{ ".m2/repository", ".gradle/caches", "Library/Java/JavaVirtualMachines" }) |directory| {
        const base = try std.fs.path.join(allocator, &.{ home, directory });
        if (below(base, path) != null) return base;
        allocator.free(base);
    }
    return null;
}

fn below(root: []const u8, path: []const u8) ?[]const u8 {
    const prefix = std.mem.trimEnd(u8, root, "/");
    if (path.len <= prefix.len + 1 or path[prefix.len] != '/' or !std.mem.startsWith(u8, path, prefix)) return null;
    const relative = path[prefix.len + 1 ..];
    routes.validateRelativePath(relative) catch return null;
    return relative;
}

fn relativePath(allocator: std.mem.Allocator, root: []const u8, uri: []const u8) !?[]const u8 {
    const path = try filePath(allocator, uri) orelse return null;
    defer allocator.free(path);
    const relative = below(root, path) orelse return null;
    return try allocator.dupe(u8, relative);
}
