const std = @import("std");

const cli = @import("../../src/cli.zig");
const nav = @import("../../src/nav/nav_index.zig");
const nav_store = @import("../../src/nav/nav_store.zig");
const serve = @import("../../src/serve/serve.zig");
const serve_catalog = @import("../../src/serve/serve_catalog.zig");
const serve_routes = @import("../../src/serve/serve_routes.zig");

const net = std.Io.net;

test "serve integration workflow: catalog, artifacts, and refresh without fixed-sleep" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const plan_alpha =
        \\<!DOCTYPE html><html><head><title>Plan Alpha</title></head><body>
        \\<script type="application/json" id="plan-data">
        \\{"title":"Alpha","project":"Project One",
        \\"status":"ready","generatedAt":"2026-07-24T22:14:13Z"}</script>
        \\</body></html>
    ;
    const map_beta =
        \\<!DOCTYPE html><html><head><title>Nested Map</title></head><body>
        \\<script type="application/json" id="map-data">
        \\{"project":"","diagramKind":"flow"}</script>
        \\</body></html>
    ;
    const plan_gamma =
        \\<!DOCTYPE html><html><head><title>Gamma</title></head><body>
        \\<script type="application/json" id="plan-data">{"project":""}</script>
        \\</body></html>
    ;

    try tmp.dir.createDirPath(io, "nested");
    try tmp.dir.createDirPath(io, "project-one");
    try writeFile(&tmp, "project-one/plan.html", plan_alpha);
    try writeFile(&tmp, "nested/beta-map.html", map_beta);
    try writeFile(&tmp, "gamma.html", plan_gamma);

    const root = try tmpRoot(allocator, &tmp);
    defer allocator.free(root);
    var scanner = serve_catalog.Scanner.init(io, root, 5, serve_catalog.scan);
    scanner.initialScan(std.testing.allocator);

    var state = IntegrationServeState{
        .io = io,
        .scanner = &scanner,
        .expected_requests = 6,
    };

    const server_thread = try std.Thread.spawn(
        .{ .stack_size = 64 * 1024 },
        IntegrationServeState.run,
        .{&state},
    );
    defer server_thread.join();

    var port: u16 = 0;
    var wait: usize = 0;
    while (wait < 500) : (wait += 1) {
        port = state.bound_port.load(.acquire);
        if (port != 0) break;
        io.sleep(.{ .nanoseconds = 10 * std.time.ns_per_ms }, .awake) catch {};
    }
    try std.testing.expect(port != 0);

    var response_buffer: [16384]u8 = undefined;

    const root_response = try sendRequest(io, port, "/", &response_buffer);
    const root_body = bodyFromResponse(root_response);
    try std.testing.expect(std.mem.indexOf(u8, root_response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, root_body, "<div id=\"serve-root\"></div>") != null);

    const catalog_initial = try sendRequest(io, port, "/api/catalog", &response_buffer);
    const catalog_initial_body = bodyFromResponse(catalog_initial);
    try std.testing.expect(std.mem.indexOf(u8, catalog_initial, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, catalog_initial_body, "\"projects\"") != null);
    try expectContains(catalog_initial_body, "\"relPath\":\"project-one/plan.html\"");
    try expectContains(catalog_initial_body, "\"relPath\":\"nested/beta-map.html\"");
    try expectContains(catalog_initial_body, "\"relPath\":\"gamma.html\"");
    try expectContains(catalog_initial_body, "\"name\":\"Project One\"");
    try expectContains(catalog_initial_body, "\"name\":\"nested\"");
    try expectContains(catalog_initial_body, "\"name\":\"Ungrouped\"");
    try std.testing.expect(std.mem.indexOf(u8, catalog_initial_body, "gamma") != null);
    try std.testing.expect(std.mem.indexOf(u8, catalog_initial_body, root) == null);

    const initial_alpha_url = try serve_routes.artifactUrl(allocator, "project-one/plan.html");
    defer allocator.free(initial_alpha_url);
    const alpha_response = try sendRequest(io, port, initial_alpha_url, &response_buffer);
    const alpha_body = bodyFromResponse(alpha_response);
    try std.testing.expect(std.mem.indexOf(u8, alpha_response, "HTTP/1.1 200 OK") != null);
    try expectContains(alpha_response, "Content-Type: text/html; charset=utf-8");
    try std.testing.expectEqualStrings(plan_alpha, alpha_body);

    const map_delta =
        \\<!DOCTYPE html><html><head><title>Added Map</title></head><body>
        \\<script type="application/json" id="map-data">
        \\{"title":"Delta","project":"Project One","diagramKind":"class"}</script>
        \\</body></html>
    ;
    try writeFile(&tmp, "nested/delta-map.html", map_delta);
    scanner.runScan(std.testing.allocator);

    const catalog_after_add = try sendRequest(io, port, "/api/catalog", &response_buffer);
    const catalog_after_add_body = bodyFromResponse(catalog_after_add);
    try expectContains(catalog_after_add_body, "\"relPath\":\"nested/delta-map.html\"");

    const added_url = try serve_routes.artifactUrl(allocator, "nested/delta-map.html");
    defer allocator.free(added_url);
    const added_response = try sendRequest(io, port, added_url, &response_buffer);
    const added_body = bodyFromResponse(added_response);
    try std.testing.expectEqualStrings(map_delta, added_body);

    try tmp.dir.deleteFile(io, "nested/beta-map.html");
    scanner.runScan(std.testing.allocator);

    const catalog_after_delete = try sendRequest(io, port, "/api/catalog", &response_buffer);
    const catalog_after_delete_body = bodyFromResponse(catalog_after_delete);
    try expectMissing(catalog_after_delete_body, "\"relPath\":\"nested/beta-map.html\"");
    try expectContains(catalog_after_delete_body, "\"relPath\":\"nested/delta-map.html\"");

    try std.testing.expectEqual(@as(usize, 6), state.handled_requests.load(.acquire));
}

test "serve command dispatch remains non-interactive-safe for missing directory" {
    var stdout_buffer: [128]u8 = undefined;
    var stderr_buffer: [256]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&stdout_buffer);
    var stderr: std.Io.Writer = .fixed(&stderr_buffer);

    const code = try cli.runArgs(
        std.testing.allocator,
        &.{"serve"},
        std.testing.io,
        &stdout,
        &stderr,
    );
    try std.testing.expectEqual(cli.ExitCode.usage, code);
    try expectContains(stderr_buffer[0..stderr.end], "Missing value for directory");
}

test "serve integration workflow: SCIP nav and git-blob review endpoints across head and base" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.createDirPath(io, "cache");
    const repo_root = try std.fs.path.join(allocator, &.{ tmp_root, "repo" });
    defer allocator.free(repo_root);
    const cache_root = try std.fs.path.join(allocator, &.{ tmp_root, "cache" });
    defer allocator.free(cache_root);

    try initIntegrationGitRepo(allocator, io, repo_root);
    try writeFile(&tmp, "repo/src/Worker.java", "class Worker {\n  int run() { return 1; }\n}\n");
    const base_sha = try commitIntegrationRepo(allocator, io, repo_root, "base");
    defer allocator.free(base_sha);

    try writeFile(&tmp, "repo/src/Worker.java", "class Worker {\n  int run() { return 2; }\n}\n");
    try writeFile(&tmp, "repo/src/App.java", "class App {\n  int exec(Worker w) {\n    return w.run();\n  }\n}\n");
    const head_sha = try commitIntegrationRepo(allocator, io, repo_root, "head");
    defer allocator.free(head_sha);

    try writeFile(&tmp, "repo/src/Worker.java", "uncommitted dirty working tree\n");

    const head_symbols = [_]nav.Symbol{
        .{
            .name = "run",
            .hover_md = "Head Worker.run()",
            .external = false,
            .def_file = 0,
            .def_range = .{ .start_line = 1, .start_col = 6, .end_line = 1, .end_col = 9 },
        },
        .{
            .name = "System.currentTimeMillis",
            .hover_md = "External clock method",
            .external = true,
        },
    };
    const head_worker_occs = [_]nav.Occurrence{
        .{
            .range = .{ .start_line = 1, .start_col = 6, .end_line = 1, .end_col = 9 },
            .symbol_id = 0,
            .is_definition = true,
        },
    };
    const head_app_occs = [_]nav.Occurrence{
        .{
            .range = .{ .start_line = 2, .start_col = 13, .end_line = 2, .end_col = 16 },
            .symbol_id = 0,
            .is_definition = false,
        },
        .{
            .range = .{ .start_line = 3, .start_col = 4, .end_line = 3, .end_col = 20 },
            .symbol_id = 1,
            .is_definition = false,
        },
    };
    const head_files = [_]nav.FileInput{
        .{ .path = "src/Worker.java", .occurrences = &head_worker_occs },
        .{ .path = "src/App.java", .occurrences = &head_app_occs },
    };
    var head_snap = try nav.Snapshot.buildAlloc(allocator, &head_files, &head_symbols);
    defer head_snap.deinit(allocator);
    try nav_store.writeSnapshotCache(allocator, io, cache_root, repo_root, head_sha, &head_snap);

    const review_json = try std.fmt.allocPrint(
        allocator,
        "{{\"title\":\"Integration Review\",\"project\":\"demo\",\"source\":{{\"checkoutRoot\":\"{s}\",\"headSha\":\"{s}\",\"baseSha\":\"{s}\"}},\"diff\":{{\"files\":[{{\"newPath\":\"src/App.java\"}}]}}}}",
        .{ repo_root, head_sha, base_sha },
    );
    defer allocator.free(review_json);
    const review_html = try std.fmt.allocPrint(
        allocator,
        "<!DOCTYPE html><html><body><script type=\"application/json\" id=\"review-data\">{s}</script></body></html>",
        .{review_json},
    );
    defer allocator.free(review_html);
    try writeFile(&tmp, "review.html", review_html);

    var scanner = serve_catalog.Scanner.init(io, tmp_root, 5, serve_catalog.scan);
    scanner.initialScan(allocator);

    var store = try nav_store.Store.init(allocator, io, cache_root);
    defer store.deinit();

    var state = IntegrationServeState{
        .io = io,
        .scanner = &scanner,
        .store = &store,
        .expected_requests = 7,
    };

    const server_thread = try std.Thread.spawn(
        .{ .stack_size = 64 * 1024 },
        IntegrationServeState.run,
        .{&state},
    );
    defer server_thread.join();

    var port: u16 = 0;
    var wait: usize = 0;
    while (wait < 500) : (wait += 1) {
        port = state.bound_port.load(.acquire);
        if (port != 0) break;
        io.sleep(.{ .nanoseconds = 10 * std.time.ns_per_ms }, .awake) catch {};
    }
    try std.testing.expect(port != 0);

    var response_buffer: [16384]u8 = undefined;

    const status_resp = try sendRequest(io, port, "/api/review/status?artifact=review.html", &response_buffer);
    const status_body = bodyFromResponse(status_resp);
    try expectContains(status_resp, "HTTP/1.1 200 OK");
    try expectContains(status_body, "\"available\":true");
    try expectContains(status_body, "\"headReady\":true");
    try expectContains(status_body, "\"baseReady\":false");

    const file_head_resp = try sendRequest(io, port, "/api/review/file?artifact=review.html&path=src%2FWorker.java&side=head", &response_buffer);
    const file_head_body = bodyFromResponse(file_head_resp);
    try expectContains(file_head_resp, "HTTP/1.1 200 OK");
    try expectContains(file_head_body, "return 2;");
    try expectMissing(file_head_body, "uncommitted dirty");

    const file_base_resp = try sendRequest(io, port, "/api/review/file?artifact=review.html&path=src%2FWorker.java&side=base", &response_buffer);
    const file_base_body = bodyFromResponse(file_base_resp);
    try expectContains(file_base_resp, "HTTP/1.1 200 OK");
    try expectContains(file_base_body, "return 1;");

    const def_head_resp = try sendRequest(io, port, "/api/review/definition?artifact=review.html&path=src%2FApp.java&line=3&col=14&side=head", &response_buffer);
    const def_head_body = bodyFromResponse(def_head_resp);
    try expectContains(def_head_resp, "HTTP/1.1 200 OK");
    try expectContains(def_head_body, "\"state\":\"ready\"");
    try expectContains(def_head_body, "\"path\":\"src/Worker.java\"");

    const refs_head_resp = try sendRequest(io, port, "/api/review/references?artifact=review.html&path=src%2FWorker.java&line=2&col=7", &response_buffer);
    const refs_head_body = bodyFromResponse(refs_head_resp);
    try expectContains(refs_head_resp, "HTTP/1.1 200 OK");
    try expectContains(refs_head_body, "\"path\":\"src/Worker.java\"");
    try expectContains(refs_head_body, "\"path\":\"src/App.java\"");

    const hover_ext_resp = try sendRequest(io, port, "/api/review/hover?artifact=review.html&path=src%2FApp.java&line=4&col=5", &response_buffer);
    const hover_ext_body = bodyFromResponse(hover_ext_resp);
    try expectContains(hover_ext_resp, "HTTP/1.1 200 OK");
    try expectContains(hover_ext_body, "\"external\":true");
    try expectContains(hover_ext_body, "External clock method");

    const def_base_resp = try sendRequest(io, port, "/api/review/definition?artifact=review.html&path=src%2FWorker.java&line=2&col=7&side=base", &response_buffer);
    const def_base_body = bodyFromResponse(def_base_resp);
    try expectContains(def_base_resp, "HTTP/1.1 200 OK");
    try expectContains(def_base_body, "\"state\":\"unavailable\"");

    try std.testing.expectEqual(@as(usize, 7), state.handled_requests.load(.acquire));
}

const IntegrationServeState = struct {
    io: std.Io,
    scanner: *serve_catalog.Scanner,
    store: ?*nav_store.Store = null,
    expected_requests: usize,
    handled_requests: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    bound_port: std.atomic.Value(u16) = std.atomic.Value(u16).init(0),

    fn run(self: *IntegrationServeState) void {
        const address: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(0) };
        var server = net.IpAddress.listen(
            &address,
            self.io,
            .{ .reuse_address = true },
        ) catch return;
        defer server.deinit(self.io);

        self.bound_port.store(server.socket.address.getPort(), .release);

        var handled: usize = 0;
        while (handled < self.expected_requests) {
            var stream = server.accept(self.io) catch break;
            serve.handleConnectionWithNav(std.testing.allocator, self.io, stream, self.scanner, self.store) catch {};
            stream.close(self.io);
            handled += 1;
        }

        self.handled_requests.store(handled, .release);
        self.scanner.stop(std.testing.allocator);
    }
};

fn runIntegrationGit(allocator: std.mem.Allocator, io: std.Io, cwd: []const u8, argv: []const []const u8) ![]u8 {
    const res = try std.process.run(allocator, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    defer allocator.free(res.stderr);
    errdefer allocator.free(res.stdout);
    try std.testing.expect(res.term.success());
    return res.stdout;
}

fn initIntegrationGitRepo(allocator: std.mem.Allocator, io: std.Io, repo_root: []const u8) !void {
    const commands = [_][]const []const u8{
        &.{ "git", "init", "-q" },
        &.{ "git", "config", "user.email", "test@example.com" },
        &.{ "git", "config", "user.name", "Test User" },
    };
    for (commands) |argv| {
        const out = try runIntegrationGit(allocator, io, repo_root, argv);
        allocator.free(out);
    }
}

fn commitIntegrationRepo(allocator: std.mem.Allocator, io: std.Io, repo_root: []const u8, message: []const u8) ![]u8 {
    {
        const out = try runIntegrationGit(allocator, io, repo_root, &.{ "git", "add", "-A" });
        allocator.free(out);
    }
    {
        const out = try runIntegrationGit(allocator, io, repo_root, &.{ "git", "commit", "-q", "-m", message });
        allocator.free(out);
    }
    const raw = try runIntegrationGit(allocator, io, repo_root, &.{ "git", "rev-parse", "HEAD" });
    defer allocator.free(raw);
    return allocator.dupe(u8, std.mem.trimEnd(u8, raw, "\r\n"));
}

fn sendRequest(
    io: std.Io,
    port: u16,
    target: []const u8,
    buffer: []u8,
) ![]const u8 {
    const address: net.IpAddress = .{ .ip4 = net.Ip4Address.loopback(port) };
    var stream = try net.IpAddress.connect(&address, io, .{ .mode = .stream });
    defer stream.close(io);

    var write_buffer: [256]u8 = undefined;
    var stream_writer = stream.writer(io, &write_buffer);
    try stream_writer.interface.print(
        "GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
        .{target},
    );
    try stream_writer.interface.flush();

    var read_buffer: [4096]u8 = undefined;
    var stream_reader = stream.reader(io, &read_buffer);
    const reader = &stream_reader.interface;

    var out_index: usize = 0;
    while (out_index < buffer.len) {
        const got = reader.readSliceShort(buffer[out_index..]) catch break;
        if (got == 0) break;
        out_index += got;
    }

    return buffer[0..out_index];
}

fn bodyFromResponse(response: []const u8) []const u8 {
    const body_start = std.mem.indexOf(u8, response, "\r\n\r\n") orelse return "";
    return response[body_start + 4 ..];
}

fn tmpRoot(allocator: std.mem.Allocator, tmp: *const std.testing.TmpDir) ![]u8 {
    const cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(cwd);
    return std.fmt.allocPrint(allocator, "{s}/.zig-cache/tmp/{s}", .{ cwd, tmp.sub_path });
}

fn writeFile(tmp: *const std.testing.TmpDir, path: []const u8, data: []const u8) !void {
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) != null);
}

fn expectMissing(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) == null);
}
