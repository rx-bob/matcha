const std = @import("std");
const nav = @import("../../src/nav/nav_index.zig");
const nav_store = @import("../../src/nav/nav_store.zig");
const scip_proto = @import("../../src/nav/scip_proto.zig");
const scip_runner = @import("../../src/nav/scip_runner.zig");

const ProtoBuilder = struct {
    buf: std.ArrayList(u8) = .empty,

    fn deinit(self: *ProtoBuilder, allocator: std.mem.Allocator) void {
        self.buf.deinit(allocator);
    }

    fn appendVarint(self: *ProtoBuilder, allocator: std.mem.Allocator, value: u64) !void {
        var v = value;
        while (v >= 0x80) {
            try self.buf.append(allocator, @as(u8, @truncate(v)) | 0x80);
            v >>= 7;
        }
        try self.buf.append(allocator, @truncate(v));
    }

    fn appendInt32(self: *ProtoBuilder, allocator: std.mem.Allocator, value: i32) !void {
        const extended: i64 = value;
        try self.appendVarint(allocator, @bitCast(extended));
    }

    fn appendTag(self: *ProtoBuilder, allocator: std.mem.Allocator, field_number: u32, wire_type: scip_proto.WireType) !void {
        const tag = (@as(u64, field_number) << 3) | @backingInt(wire_type);
        try self.appendVarint(allocator, tag);
    }

    fn appendBytesField(self: *ProtoBuilder, allocator: std.mem.Allocator, field_number: u32, bytes: []const u8) !void {
        try self.appendTag(allocator, field_number, .length_delimited);
        try self.appendVarint(allocator, bytes.len);
        try self.buf.appendSlice(allocator, bytes);
    }

    fn appendInt32Field(self: *ProtoBuilder, allocator: std.mem.Allocator, field_number: u32, value: i32) !void {
        try self.appendTag(allocator, field_number, .varint);
        try self.appendInt32(allocator, value);
    }

    fn appendPackedInt32Field(self: *ProtoBuilder, allocator: std.mem.Allocator, field_number: u32, values: []const i32) !void {
        var inner: ProtoBuilder = .{};
        defer inner.deinit(allocator);
        for (values) |v| try inner.appendInt32(allocator, v);
        try self.appendBytesField(allocator, field_number, inner.buf.items);
    }
};

fn buildTestScipIndex(allocator: std.mem.Allocator, file_path: []const u8, sym_name: []const u8, doc_text: []const u8) ![]u8 {
    const scip_sym = try std.fmt.allocPrint(allocator, "scip-java maven com.example app 1.0.0 com/example/{s}.", .{sym_name});
    defer allocator.free(scip_sym);

    var occ_def_pb: ProtoBuilder = .{};
    defer occ_def_pb.deinit(allocator);
    try occ_def_pb.appendPackedInt32Field(allocator, 1, &.{ 1, 4, 12 });
    try occ_def_pb.appendBytesField(allocator, 2, scip_sym);
    try occ_def_pb.appendInt32Field(allocator, 3, scip_proto.SymbolRole.definition);

    var occ_ref_pb: ProtoBuilder = .{};
    defer occ_ref_pb.deinit(allocator);
    try occ_ref_pb.appendPackedInt32Field(allocator, 1, &.{ 5, 8, 16 });
    try occ_ref_pb.appendBytesField(allocator, 2, scip_sym);
    try occ_ref_pb.appendInt32Field(allocator, 3, scip_proto.SymbolRole.read_access);

    var sym_info_pb: ProtoBuilder = .{};
    defer sym_info_pb.deinit(allocator);
    try sym_info_pb.appendBytesField(allocator, 1, scip_sym);
    try sym_info_pb.appendBytesField(allocator, 3, doc_text);
    try sym_info_pb.appendBytesField(allocator, 7, sym_name);

    var doc_pb: ProtoBuilder = .{};
    defer doc_pb.deinit(allocator);
    try doc_pb.appendBytesField(allocator, 1, file_path);
    try doc_pb.appendBytesField(allocator, 2, occ_def_pb.buf.items);
    try doc_pb.appendBytesField(allocator, 2, occ_ref_pb.buf.items);
    try doc_pb.appendBytesField(allocator, 3, sym_info_pb.buf.items);
    try doc_pb.appendBytesField(allocator, 4, "java");

    var index_pb: ProtoBuilder = .{};
    errdefer index_pb.deinit(allocator);
    try index_pb.appendBytesField(allocator, 2, doc_pb.buf.items);
    return index_pb.buf.toOwnedSlice(allocator);
}

fn buildTestSnapshot(allocator: std.mem.Allocator, file_path: []const u8, sym_name: []const u8, hover_md: []const u8) !nav.Snapshot {
    const symbols = [_]nav.Symbol{
        .{
            .name = sym_name,
            .hover_md = hover_md,
            .external = false,
            .def_file = 0,
            .def_range = .{ .start_line = 1, .start_col = 4, .end_line = 1, .end_col = 12 },
        },
    };
    const occs = [_]nav.Occurrence{
        .{
            .range = .{ .start_line = 1, .start_col = 4, .end_line = 1, .end_col = 12 },
            .symbol_id = 0,
            .is_definition = true,
        },
        .{
            .range = .{ .start_line = 5, .start_col = 8, .end_line = 5, .end_col = 16 },
            .symbol_id = 0,
            .is_definition = false,
        },
    };
    const files = [_]nav.FileInput{
        .{ .path = file_path, .occurrences = &occs },
    };
    return nav.Snapshot.buildAlloc(allocator, &files, &symbols);
}

const StubMode = enum {
    write_valid_scip,
    write_corrupt_scip,
    write_nothing,
    missing_binary,
    fail_with_stderr,
    timed_out,
};

const StubRunner = struct {
    mode: StubMode,
    calls: usize = 0,
    last_cwd: ?[]u8 = null,
    last_output_path: ?[]u8 = null,
    last_argv: std.ArrayList([]u8) = .empty,
    scip_payload: []const u8 = &.{},
    exit_code: i32 = 1,
    stderr_text: []const u8 = "",

    fn deinit(self: *StubRunner, allocator: std.mem.Allocator) void {
        if (self.last_cwd) |cwd| allocator.free(cwd);
        if (self.last_output_path) |p| allocator.free(p);
        for (self.last_argv.items) |arg| allocator.free(arg);
        self.last_argv.deinit(allocator);
    }

    fn runner(self: *StubRunner) scip_runner.ProcessRunner {
        return .{
            .context = @ptrCast(self),
            .runFn = StubRunner.run,
        };
    }

    fn run(context: *anyopaque, request: scip_runner.ProcessRequest) anyerror!scip_runner.ProcessResult {
        const self: *StubRunner = @ptrCast(@alignCast(context));
        self.calls += 1;

        if (self.last_cwd) |prev| request.allocator.free(prev);
        self.last_cwd = try request.allocator.dupe(u8, request.cwd);

        if (self.last_output_path) |prev| request.allocator.free(prev);
        self.last_output_path = try request.allocator.dupe(u8, request.output_path);

        for (self.last_argv.items) |arg| request.allocator.free(arg);
        self.last_argv.clearRetainingCapacity();
        for (request.argv) |arg| {
            try self.last_argv.append(request.allocator, try request.allocator.dupe(u8, arg));
        }

        switch (self.mode) {
            .write_valid_scip => {
                const file = try std.Io.Dir.cwd().createFile(request.io, request.output_path, .{ .truncate = true });
                defer file.close(request.io);
                try file.writeStreamingAll(request.io, self.scip_payload);
                return .{ .status = .ok };
            },
            .write_corrupt_scip => {
                const file = try std.Io.Dir.cwd().createFile(request.io, request.output_path, .{ .truncate = true });
                defer file.close(request.io);
                try file.writeStreamingAll(request.io, "\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff");
                return .{ .status = .ok };
            },
            .write_nothing => return .{ .status = .ok },
            .missing_binary => return .{ .status = .missing_binary },
            .fail_with_stderr => return .{
                .status = .failed,
                .exit_code = self.exit_code,
                .stderr_tail = try request.allocator.dupe(u8, self.stderr_text),
            },
            .timed_out => {
                const file = std.Io.Dir.cwd().createFile(request.io, request.output_path, .{ .truncate = true }) catch null;
                if (file) |f| {
                    defer f.close(request.io);
                    f.writeStreamingAll(request.io, "partial") catch {};
                }
                return .{ .status = .timed_out };
            },
        }
    }
};

fn realPathAlloc(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try dir.realPath(io, &buf);
    return allocator.dupe(u8, buf[0..len]);
}

test "marker detection identifies java, ruby, typescript, and unknown repos deterministically" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const java_markers = [_][]const u8{ "pom.xml", "build.gradle", "build.gradle.kts" };
    for (java_markers) |marker| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = marker, .data = "" });
        const root = try realPathAlloc(allocator, io, tmp.dir);
        defer allocator.free(root);

        const detected = scip_runner.forRoot(io, root).?;
        try std.testing.expectEqual(scip_runner.Language.java, detected.language);
        try std.testing.expectEqualStrings("scip-java", detected.program);
    }

    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "Gemfile", .data = "source 'https://rubygems.org'\n" });
        const root = try realPathAlloc(allocator, io, tmp.dir);
        defer allocator.free(root);

        const detected = scip_runner.forRoot(io, root).?;
        try std.testing.expectEqual(scip_runner.Language.ruby, detected.language);
        try std.testing.expectEqualStrings("scip-ruby", detected.program);
    }

    const ts_markers = [_][]const u8{ "tsconfig.json", "package.json" };
    for (ts_markers) |marker| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = marker, .data = "{}\n" });
        const root = try realPathAlloc(allocator, io, tmp.dir);
        defer allocator.free(root);

        const detected = scip_runner.forRoot(io, root).?;
        try std.testing.expectEqual(scip_runner.Language.typescript, detected.language);
        try std.testing.expectEqualStrings("scip-typescript", detected.program);
    }

    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "README.md", .data = "# Unknown\n" });
        try tmp.dir.createDirPath(io, "Gemfile");
        const root = try realPathAlloc(allocator, io, tmp.dir);
        defer allocator.free(root);

        try std.testing.expect(scip_runner.forRoot(io, root) == null);
    }

    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "pom.xml", .data = "" });
        try tmp.dir.writeFile(io, .{ .sub_path = "package.json", .data = "{}" });
        const root = try realPathAlloc(allocator, io, tmp.dir);
        defer allocator.free(root);

        try std.testing.expectEqual(scip_runner.Language.java, scip_runner.forRoot(io, root).?.language);
    }

    try std.testing.expect(scip_runner.forRoot(io, "") == null);
    try std.testing.expect(scip_runner.forRoot(io, "/nonexistent/matcha/repo/path") == null);

    const java_argv = scip_runner.buildCommandArgv(.java, "/tmp/out/index.scip");
    try std.testing.expectEqualSlices([]const u8, &.{ "scip-java", "index", "--output", "/tmp/out/index.scip" }, java_argv.slice());

    const ruby_argv = scip_runner.buildCommandArgv(.ruby, "/tmp/out/index.scip");
    try std.testing.expectEqualSlices([]const u8, &.{ "scip-ruby", "--index-file", "/tmp/out/index.scip" }, ruby_argv.slice());

    const ts_argv = scip_runner.buildCommandArgv(.typescript, "/tmp/out/index.scip");
    try std.testing.expectEqualSlices([]const u8, &.{ "scip-typescript", "index", "--output", "/tmp/out/index.scip" }, ts_argv.slice());
}

test "ensureIndex runs fresh index, writes atomic cache, and serves subsequent cache hits without spawning" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try realPathAlloc(allocator, io, tmp.dir);
    defer allocator.free(tmp_root);

    const cache_root = try std.fs.path.join(allocator, &.{ tmp_root, "cache" });
    defer allocator.free(cache_root);

    const cases = [_]struct {
        marker: []const u8,
        lang: scip_runner.Language,
        program: []const u8,
        file_path: []const u8,
        sym: []const u8,
        sha: []const u8,
    }{
        .{ .marker = "pom.xml", .lang = .java, .program = "scip-java", .file_path = "src/App.java", .sym = "AppService", .sha = "1111111111111111111111111111111111111111" },
        .{ .marker = "Gemfile", .lang = .ruby, .program = "scip-ruby", .file_path = "lib/app.rb", .sym = "OrderWorker", .sha = "2222222222222222222222222222222222222222" },
        .{ .marker = "tsconfig.json", .lang = .typescript, .program = "scip-typescript", .file_path = "src/index.ts", .sym = "createRouter", .sha = "3333333333333333333333333333333333333333" },
    };

    for (cases, 0..) |case, idx| {
        const repo_dir_name = try std.fmt.allocPrint(allocator, "repo-{d}", .{idx});
        defer allocator.free(repo_dir_name);
        const checkout_dir_name = try std.fmt.allocPrint(allocator, "checkout-{d}", .{idx});
        defer allocator.free(checkout_dir_name);

        try tmp.dir.createDirPath(io, repo_dir_name);
        try tmp.dir.createDirPath(io, checkout_dir_name);

        const repo_root = try std.fs.path.join(allocator, &.{ tmp_root, repo_dir_name });
        defer allocator.free(repo_root);
        const checkout_root = try std.fs.path.join(allocator, &.{ tmp_root, checkout_dir_name });
        defer allocator.free(checkout_root);

        const marker_rel = try std.fs.path.join(allocator, &.{ checkout_dir_name, case.marker });
        defer allocator.free(marker_rel);
        try tmp.dir.writeFile(io, .{ .sub_path = marker_rel, .data = "" });

        const scip_bytes = try buildTestScipIndex(allocator, case.file_path, case.sym, "Generated documentation");
        defer allocator.free(scip_bytes);

        var stub = StubRunner{
            .mode = .write_valid_scip,
            .scip_payload = scip_bytes,
        };
        defer stub.deinit(allocator);

        var first = try scip_runner.ensureIndex(allocator, io, .{
            .repo_root = repo_root,
            .checkout_root = checkout_root,
            .sha = case.sha,
            .cache_root = cache_root,
            .runner = stub.runner(),
        });
        defer first.deinit(allocator);

        try std.testing.expectEqual(scip_runner.EnsureStatus.indexed, first.status);
        try std.testing.expect(first.ok());
        try std.testing.expectEqual(case.lang, first.language.?);
        try std.testing.expectEqualStrings(case.program, first.program.?);
        try std.testing.expectEqual(@as(usize, 1), stub.calls);
        try std.testing.expectEqualStrings(checkout_root, stub.last_cwd.?);
        try std.testing.expectEqualStrings(case.program, stub.last_argv.items[0]);
        if (case.lang == .ruby) {
            try std.testing.expectEqual(@as(usize, 3), stub.last_argv.items.len);
            try std.testing.expectEqualStrings("--index-file", stub.last_argv.items[1]);
        } else {
            try std.testing.expectEqual(@as(usize, 4), stub.last_argv.items.len);
            try std.testing.expectEqualStrings("index", stub.last_argv.items[1]);
            try std.testing.expectEqualStrings("--output", stub.last_argv.items[2]);
        }

        const expected_dir = try nav_store.cacheDirAlloc(allocator, cache_root, repo_root, case.sha);
        defer allocator.free(expected_dir);
        try std.testing.expectEqualStrings(expected_dir, first.cache_dir.?);

        const nav_stat = try std.Io.Dir.cwd().statFile(io, first.nav_path.?, .{});
        try std.testing.expectEqual(std.Io.File.Kind.file, nav_stat.kind);
        const scip_stat = try std.Io.Dir.cwd().statFile(io, first.scip_path.?, .{});
        try std.testing.expectEqual(std.Io.File.Kind.file, scip_stat.kind);

        const staging_path = try std.fs.path.join(allocator, &.{ expected_dir, ".tmp" });
        defer allocator.free(staging_path);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.openDirAbsolute(io, staging_path, .{}));

        var store = try nav_store.Store.init(allocator, io, cache_root);
        defer store.deinit();
        const defs = (try store.definition(allocator, repo_root, case.sha, case.file_path, 6, 9)).?;
        defer defs.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), defs.locations.len);
        try std.testing.expectEqualStrings(case.file_path, defs.locations[0].path);

        var second = try scip_runner.ensureIndex(allocator, io, .{
            .repo_root = repo_root,
            .checkout_root = checkout_root,
            .sha = case.sha,
            .cache_root = cache_root,
            .runner = stub.runner(),
        });
        defer second.deinit(allocator);

        try std.testing.expectEqual(scip_runner.EnsureStatus.cached, second.status);
        try std.testing.expect(second.ok());
        try std.testing.expectEqual(@as(usize, 1), stub.calls);
        try std.testing.expectEqualStrings(first.nav_path.?, second.nav_path.?);
    }
}

test "ensureIndex compiles pre-existing index.scip on cache hit without invoking runner" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try realPathAlloc(allocator, io, tmp.dir);
    defer allocator.free(tmp_root);

    const cache_root = try std.fs.path.join(allocator, &.{ tmp_root, "cache" });
    defer allocator.free(cache_root);
    const repo_root = try std.fs.path.join(allocator, &.{ tmp_root, "repo" });
    defer allocator.free(repo_root);
    try tmp.dir.createDirPath(io, "repo");

    const sha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const cache_dir = try nav_store.cacheDirAlloc(allocator, cache_root, repo_root, sha);
    defer allocator.free(cache_dir);

    {
        var dir = try std.Io.Dir.cwd().createDirPathOpen(io, cache_dir, .{ .permissions = .fromMode(0o700) });
        defer dir.close(io);
        const scip_bytes = try buildTestScipIndex(allocator, "src/Prebuilt.java", "PrebuiltSymbol", "From prebuilt index.scip");
        defer allocator.free(scip_bytes);
        try dir.writeFile(io, .{ .sub_path = nav_store.scip_file_name, .data = scip_bytes });
    }

    var stub = StubRunner{ .mode = .missing_binary };
    defer stub.deinit(allocator);

    var res = try scip_runner.ensureIndex(allocator, io, .{
        .repo_root = repo_root,
        .sha = sha,
        .cache_root = cache_root,
        .runner = stub.runner(),
    });
    defer res.deinit(allocator);

    try std.testing.expectEqual(scip_runner.EnsureStatus.cached, res.status);
    try std.testing.expect(res.ok());
    try std.testing.expectEqual(@as(usize, 0), stub.calls);
    try std.testing.expect(res.nav_path != null);
    try std.testing.expect(res.scip_path != null);

    var store = try nav_store.Store.init(allocator, io, cache_root);
    defer store.deinit();
    const status = try store.status(repo_root, sha, null);
    try std.testing.expect(status.head.has_nav_json);
    try std.testing.expect(status.head.has_scip);

    const hover = (try store.hover(allocator, repo_root, sha, "src/Prebuilt.java", 6, 9)).?;
    defer hover.deinit(allocator);
    try std.testing.expectEqualStrings("PrebuiltSymbol", hover.symbol_name);
}

test "ensureIndex soft-degrades cleanly on unsupported language, missing binary, failure, corrupt scip, and timeout" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try realPathAlloc(allocator, io, tmp.dir);
    defer allocator.free(tmp_root);

    const cache_root = try std.fs.path.join(allocator, &.{ tmp_root, "cache" });
    defer allocator.free(cache_root);

    const unknown_repo = try std.fs.path.join(allocator, &.{ tmp_root, "unknown-repo" });
    defer allocator.free(unknown_repo);
    try tmp.dir.createDirPath(io, "unknown-repo");

    const java_repo = try std.fs.path.join(allocator, &.{ tmp_root, "java-repo" });
    defer allocator.free(java_repo);
    try tmp.dir.createDirPath(io, "java-repo");
    try tmp.dir.writeFile(io, .{ .sub_path = "java-repo/build.gradle", .data = "" });

    const sha = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

    {
        var stub = StubRunner{ .mode = .write_nothing };
        defer stub.deinit(allocator);

        var res = try scip_runner.ensureIndex(allocator, io, .{
            .repo_root = unknown_repo,
            .sha = sha,
            .cache_root = cache_root,
            .runner = stub.runner(),
        });
        defer res.deinit(allocator);

        try std.testing.expectEqual(scip_runner.EnsureStatus.unsupported_language, res.status);
        try std.testing.expect(!res.ok());
        try std.testing.expectEqual(@as(usize, 0), stub.calls);
        try std.testing.expect(res.cache_dir == null);
        try std.testing.expect(res.nav_path == null);
        try std.testing.expect(res.scip_path == null);
        try std.testing.expect(res.message.len > 0);
    }

    {
        var stub = StubRunner{ .mode = .missing_binary };
        defer stub.deinit(allocator);

        var res = try scip_runner.ensureIndex(allocator, io, .{
            .repo_root = java_repo,
            .sha = sha,
            .cache_root = cache_root,
            .runner = stub.runner(),
        });
        defer res.deinit(allocator);

        try std.testing.expectEqual(scip_runner.EnsureStatus.missing_indexer, res.status);
        try std.testing.expect(!res.ok());
        try std.testing.expectEqual(scip_runner.Language.java, res.language.?);
        try std.testing.expectEqualStrings("scip-java", res.program.?);
        try std.testing.expect(std.mem.indexOf(u8, res.message, "scip-java") != null);
        try std.testing.expect(res.nav_path == null);
        try std.testing.expect(res.scip_path == null);
    }

    {
        var stub = StubRunner{
            .mode = .fail_with_stderr,
            .exit_code = 42,
            .stderr_text = "gradle compilation failed\n",
        };
        defer stub.deinit(allocator);

        var res = try scip_runner.ensureIndex(allocator, io, .{
            .repo_root = java_repo,
            .sha = sha,
            .cache_root = cache_root,
            .runner = stub.runner(),
        });
        defer res.deinit(allocator);

        try std.testing.expectEqual(scip_runner.EnsureStatus.failed, res.status);
        try std.testing.expect(!res.ok());
        try std.testing.expect(std.mem.indexOf(u8, res.message, "42") != null);
        try std.testing.expect(std.mem.indexOf(u8, res.message, "gradle compilation failed") != null);
        try std.testing.expect(res.nav_path == null);
        try std.testing.expect(res.scip_path == null);
    }

    {
        var stub = StubRunner{ .mode = .write_corrupt_scip };
        defer stub.deinit(allocator);

        var res = try scip_runner.ensureIndex(allocator, io, .{
            .repo_root = java_repo,
            .sha = sha,
            .cache_root = cache_root,
            .runner = stub.runner(),
        });
        defer res.deinit(allocator);

        try std.testing.expectEqual(scip_runner.EnsureStatus.failed, res.status);
        try std.testing.expect(!res.ok());
        try std.testing.expect(res.nav_path == null);
        try std.testing.expect(res.scip_path == null);

        const expected_dir = try nav_store.cacheDirAlloc(allocator, cache_root, java_repo, sha);
        defer allocator.free(expected_dir);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.openDirAbsolute(io, expected_dir, .{}));
    }

    {
        var stub = StubRunner{ .mode = .write_nothing };
        defer stub.deinit(allocator);

        var res = try scip_runner.ensureIndex(allocator, io, .{
            .repo_root = java_repo,
            .sha = sha,
            .cache_root = cache_root,
            .runner = stub.runner(),
        });
        defer res.deinit(allocator);

        try std.testing.expectEqual(scip_runner.EnsureStatus.failed, res.status);
        try std.testing.expect(!res.ok());
    }

    {
        var stub = StubRunner{ .mode = .timed_out };
        defer stub.deinit(allocator);

        var res = try scip_runner.ensureIndex(allocator, io, .{
            .repo_root = java_repo,
            .sha = sha,
            .cache_root = cache_root,
            .timeout_ms = 250,
            .runner = stub.runner(),
        });
        defer res.deinit(allocator);

        try std.testing.expectEqual(scip_runner.EnsureStatus.timed_out, res.status);
        try std.testing.expect(!res.ok());
        try std.testing.expect(std.mem.indexOf(u8, res.message, "250ms") != null);

        const expected_dir = try nav_store.cacheDirAlloc(allocator, cache_root, java_repo, sha);
        defer allocator.free(expected_dir);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.openDirAbsolute(io, expected_dir, .{}));
    }
}

test "RealProcessRunner handles missing binary, non-zero stderr tail, and bounded timeout" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try realPathAlloc(allocator, io, tmp.dir);
    defer allocator.free(cwd);

    var real = scip_runner.RealProcessRunner{};
    const runner = real.runner();

    {
        const res = try runner.run(.{
            .allocator = allocator,
            .io = io,
            .argv = &.{"matcha-definitely-missing-scip-binary-xyz"},
            .cwd = cwd,
            .output_path = "/tmp/unused.scip",
            .timeout_ms = 1000,
        });
        defer res.deinit(allocator);
        try std.testing.expectEqual(scip_runner.ProcessStatus.missing_binary, res.status);
    }

    {
        const res = try runner.run(.{
            .allocator = allocator,
            .io = io,
            .argv = &.{ "/bin/sh", "-c", "echo err-line >&2; exit 7" },
            .cwd = cwd,
            .output_path = "/tmp/unused.scip",
            .timeout_ms = 2000,
        });
        defer res.deinit(allocator);
        try std.testing.expectEqual(scip_runner.ProcessStatus.failed, res.status);
        try std.testing.expectEqual(@as(?i32, 7), res.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res.stderr_tail, "err-line") != null);
    }

    {
        const res = try runner.run(.{
            .allocator = allocator,
            .io = io,
            .argv = &.{ "/bin/sh", "-c", "sleep 5" },
            .cwd = cwd,
            .output_path = "/tmp/unused.scip",
            .timeout_ms = 50,
        });
        defer res.deinit(allocator);
        try std.testing.expectEqual(scip_runner.ProcessStatus.timed_out, res.status);
    }
}

test "cleanCache removes targeted repo cache or all repo caches under cache_root" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try realPathAlloc(allocator, io, tmp.dir);
    defer allocator.free(tmp_root);

    const cache_root = try std.fs.path.join(allocator, &.{ tmp_root, "cache" });
    defer allocator.free(cache_root);

    const repo_a = "/workspace/repo-alpha";
    const repo_b = "/workspace/repo-beta";
    const sha_1 = "1111111111111111111111111111111111111111";
    const sha_2 = "2222222222222222222222222222222222222222";

    try std.testing.expectEqual(@as(usize, 0), try scip_runner.cleanCache(allocator, io, cache_root, null));
    try std.testing.expectEqual(@as(usize, 0), try scip_runner.cleanCache(allocator, io, cache_root, repo_a));

    var snap = try buildTestSnapshot(allocator, "src/Main.java", "Main", "doc");
    defer snap.deinit(allocator);
    try nav_store.writeSnapshotCache(allocator, io, cache_root, repo_a, sha_1, &snap);
    try nav_store.writeSnapshotCache(allocator, io, cache_root, repo_a, sha_2, &snap);
    try nav_store.writeSnapshotCache(allocator, io, cache_root, repo_b, sha_1, &snap);

    const dir_a = try nav_store.repoCacheDirAlloc(allocator, cache_root, repo_a);
    defer allocator.free(dir_a);
    const dir_b = try nav_store.repoCacheDirAlloc(allocator, cache_root, repo_b);
    defer allocator.free(dir_b);

    try tmp.dir.writeFile(io, .{ .sub_path = "cache/keep-note.txt", .data = "keep\n" });

    try std.testing.expectEqual(@as(usize, 1), try scip_runner.cleanCache(allocator, io, cache_root, repo_a));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openDirAbsolute(io, dir_a, .{}));
    const opened_b = try std.Io.Dir.openDirAbsolute(io, dir_b, .{});
    opened_b.close(io);
    try std.testing.expectEqual(@as(usize, 0), try scip_runner.cleanCache(allocator, io, cache_root, repo_a));

    try nav_store.writeSnapshotCache(allocator, io, cache_root, repo_a, sha_1, &snap);
    try std.testing.expectEqual(@as(usize, 2), try scip_runner.cleanCache(allocator, io, cache_root, null));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openDirAbsolute(io, dir_a, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openDirAbsolute(io, dir_b, .{}));

    const keep_path = try std.fs.path.join(allocator, &.{ cache_root, "keep-note.txt" });
    defer allocator.free(keep_path);
    const keep_stat = try std.Io.Dir.cwd().statFile(io, keep_path, .{});
    try std.testing.expectEqual(std.Io.File.Kind.file, keep_stat.kind);

    try std.testing.expectError(error.InvalidCacheRoot, scip_runner.cleanCache(allocator, io, "relative/cache", null));
    try std.testing.expectError(error.InvalidRepoRoot, scip_runner.cleanCache(allocator, io, cache_root, "relative/repo"));
}

test "ensureIndex validates inputs before cache lookup or process execution" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const valid_sha = "1111111111111111111111111111111111111111";

    try std.testing.expectError(error.InvalidTimeout, scip_runner.ensureIndex(allocator, io, .{
        .repo_root = "/tmp/repo",
        .sha = valid_sha,
        .cache_root = "/tmp/cache",
        .timeout_ms = 0,
    }));

    try std.testing.expectError(error.InvalidTimeout, scip_runner.ensureIndex(allocator, io, .{
        .repo_root = "/tmp/repo",
        .sha = valid_sha,
        .cache_root = "/tmp/cache",
        .timeout_ms = scip_runner.max_timeout_ms + 1,
    }));

    try std.testing.expectError(error.InvalidRepoRoot, scip_runner.ensureIndex(allocator, io, .{
        .repo_root = "relative/repo",
        .sha = valid_sha,
        .cache_root = "/tmp/cache",
    }));

    try std.testing.expectError(error.InvalidRepoRoot, scip_runner.ensureIndex(allocator, io, .{
        .repo_root = "/tmp/repo",
        .checkout_root = "relative/checkout",
        .sha = valid_sha,
        .cache_root = "/tmp/cache",
    }));

    try std.testing.expectError(error.InvalidSha, scip_runner.ensureIndex(allocator, io, .{
        .repo_root = "/tmp/repo",
        .sha = "not-a-sha",
        .cache_root = "/tmp/cache",
    }));

    try std.testing.expectError(error.InvalidCacheRoot, scip_runner.ensureIndex(allocator, io, .{
        .repo_root = "/tmp/repo",
        .sha = valid_sha,
        .cache_root = "relative/cache",
    }));
}
