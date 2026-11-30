const std = @import("std");
const paths = @import("../path.zig");

pub const Language = enum { java, ruby, zig };

pub const Spec = struct {
    language: Language,
    extension: []const u8,
    program: []const u8,
    markers: []const []const u8,
};

pub const specs = [_]Spec{
    .{ .language = .java, .extension = ".java", .program = "jdtls", .markers = &.{ "pom.xml", "build.gradle", "build.gradle.kts", ".project" } },
    .{ .language = .ruby, .extension = ".rb", .program = "ruby-lsp", .markers = &.{"Gemfile"} },
    .{ .language = .zig, .extension = ".zig", .program = "zls", .markers = &.{"build.zig"} },
};

pub fn forPath(path: []const u8) ?Spec {
    const extension = std.fs.path.extension(path);
    for (specs) |spec| if (std.ascii.eqlIgnoreCase(extension, spec.extension)) return spec;
    return null;
}

pub fn forLanguage(language: Language) Spec {
    return specs[@backingInt(language)];
}

pub fn forRoot(io: std.Io, root: []const u8) ?Spec {
    const dir = std.Io.Dir.openDirAbsolute(io, root, .{ .follow_symlinks = false }) catch return null;
    defer dir.close(io);
    for (specs) |spec| {
        for (spec.markers) |marker| {
            dir.access(io, marker, .{}) catch continue;
            return spec;
        }
    }
    return null;
}

pub fn workspaceAlloc(allocator: std.mem.Allocator, cache: []const u8, root: []const u8) ![]u8 {
    std.debug.assert(root.len > 0);
    return std.fmt.allocPrint(allocator, "{s}/lsp/jdtls/{x:0>16}", .{ cache, std.hash.Wyhash.hash(0, root) });
}

pub fn defaultWorkspaceAlloc(allocator: std.mem.Allocator, root: []const u8) ![]u8 {
    if (std.c.getenv("XDG_CACHE_HOME")) |value| {
        const directory = std.mem.span(value);
        if (std.fs.path.isAbsolute(directory)) {
            const cache = try std.fs.path.join(allocator, &.{ directory, "matcha" });
            defer allocator.free(cache);
            return workspaceAlloc(allocator, cache, root);
        }
    }
    const cache = try paths.expandHomePath(allocator, "~/.cache/matcha");
    defer allocator.free(cache);
    return workspaceAlloc(allocator, cache, root);
}

pub fn prepareGradleProjectAlloc(allocator: std.mem.Allocator, io: std.Io, root: []const u8, workspace: []const u8) !?[]u8 {
    const root_dir = try std.Io.Dir.openDirAbsolute(io, root, .{ .follow_symlinks = false });
    defer root_dir.close(io);
    if (present(io, root_dir, "pom.xml") or
        (present(io, root_dir, ".project") and present(io, root_dir, ".classpath"))) return null;
    if (!present(io, root_dir, "build.gradle") and !present(io, root_dir, "build.gradle.kts") and
        !present(io, root_dir, "settings.gradle") and !present(io, root_dir, "settings.gradle.kts")) return null;

    const main = present(io, root_dir, "src/main/java");
    const tests = present(io, root_dir, "src/test/java");
    if (!main and !tests) return null;
    const staged = try std.fs.path.join(allocator, &.{ workspace, "matcha-gradle" });
    errdefer allocator.free(staged);
    try std.Io.Dir.cwd().createDirPath(io, staged);
    const stage_dir = try std.Io.Dir.openDirAbsolute(io, staged, .{ .follow_symlinks = false });
    defer stage_dir.close(io);

    var project: std.Io.Writer.Allocating = .init(allocator);
    defer project.deinit();
    try project.writer.writeAll(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" ++
            "<projectDescription><name>matcha-gradle</name><projects/><buildSpec/>" ++
            "<natures><nature>org.eclipse.jdt.core.javanature</nature></natures>" ++
            "<linkedResources><link><name>src</name><type>2</type><location>",
    );
    for (root) |byte| switch (byte) {
        '&' => try project.writer.writeAll("&amp;"),
        '<' => try project.writer.writeAll("&lt;"),
        '>' => try project.writer.writeAll("&gt;"),
        else => try project.writer.writeByte(byte),
    };
    try project.writer.writeAll("/src</location></link></linkedResources></projectDescription>\n");
    try writeWorkspaceMetadata(io, stage_dir, ".project", project.written());

    var classpath: std.Io.Writer.Allocating = .init(allocator);
    defer classpath.deinit();
    try classpath.writer.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<classpath>");
    if (main) try classpath.writer.writeAll("<classpathentry kind=\"src\" path=\"src/main/java\"/>");
    if (tests) try classpath.writer.writeAll("<classpathentry kind=\"src\" path=\"src/test/java\"/>");
    try classpath.writer.writeAll(
        "<classpathentry kind=\"con\" path=\"org.eclipse.jdt.launching.JRE_CONTAINER\"/>" ++
            "<classpathentry kind=\"output\" path=\"bin\"/></classpath>\n",
    );
    try writeWorkspaceMetadata(io, stage_dir, ".classpath", classpath.written());
    return staged;
}

fn present(io: std.Io, dir: std.Io.Dir, name: []const u8) bool {
    dir.access(io, name, .{}) catch return false;
    return true;
}

fn writeWorkspaceMetadata(io: std.Io, dir: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    var output = try dir.createFileAtomic(io, name, .{ .replace = true });
    defer output.deinit(io);
    try output.file.writeStreamingAll(io, bytes);
    try output.replace(io);
}
