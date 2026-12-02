const std = @import("std");
const pipeline = @import("../../../src/review/signals/pipeline.zig");
const review_git = @import("../../../src/review/review_git.zig");
const schema = @import("../../../src/review/signals/schema.zig");
const scorer = @import("../../../src/review/signals/scorer.zig");
const signals_config = @import("../../../src/review/signals/config.zig");
const ts_metrics = @import("../../../src/review/signals/ts_metrics.zig");
const ts_runtime = @import("../../../src/review/signals/ts_runtime.zig");

const typescript_source =
    \\export class Service {
    \\  public static create(name: string, count: number): Service {
    \\    if (count > 1 && name.length > 0) {
    \\      return new Service(name);
    \\    }
    \\    return new Service(name);
    \\  }
    \\
    \\  private helper(value: number): number {
    \\    try {
    \\      return value ?? 0;
    \\    } catch (error) {
    \\    }
    \\  }
    \\}
    \\
    \\export function plain(a: number, b: number): number {
    \\  for (const item of [1, 2]) {
    \\    while (a > 0) {
    \\      a -= item;
    \\    }
    \\  }
    \\  return a > 0 ? a : b;
    \\}
;

const tsx_source =
    \\export function Card({ title, body }: { title: string; body: string }) {
    \\  if (title && body) {
    \\    return <div>{title}</div>;
    \\  }
    \\  return <span>{body ?? ""}</span>;
    \\}
    \\
    \\const Hidden = ({ label }: { label: string }) => <b>{label}</b>;
;

const javascript_source =
    \\export const service = {
    \\  load: (id, opts) => {
    \\    if (id && opts) {
    \\      return id;
    \\    }
    \\    return null;
    \\  },
    \\};
    \\
    \\class Store {
    \\  save = (value) => value || null;
    \\  load(id) {
    \\    try {
    \\      return this.fetch(id);
    \\    } catch (error) {
    \\    }
    \\  }
    \\}
    \\
    \\export function render(props) {
    \\  return props.title;
    \\}
    \\
    \\const plain = function (a) { while (a) { a--; } };
;

const java_source =
    \\package demo;
    \\
    \\public class Sample {
    \\    public static void main(String[] args) {
    \\        for (int i = 0; i < args.length; i++) {
    \\            if (i > 1 && args[i] != null) {
    \\                try {
    \\                    System.out.println(args[i]);
    \\                } catch (Exception e) {
    \\                    throw new RuntimeException(e);
    \\                }
    \\            }
    \\        }
    \\    }
    \\
    \\    private Sample(int count) {
    \\        while (count > 0) { count--; }
    \\    }
    \\
    \\    int plain(int a) { return a > 0 ? a : -a; }
    \\}
;

const ruby_source =
    \\module Demo
    \\  class Service
    \\    def self.build(name, count)
    \\      return nil if name.nil?
    \\      count.times do |index|
    \\        if index > 1 && name.length > 0
    \\          puts index
    \\        elsif index == 0
    \\          next
    \\        end
    \\      end
    \\      begin
    \\        raise "bad"
    \\      rescue StandardError => error
    \\      end
    \\      while count > 0
    \\        count -= 1
    \\      end
    \\      case count
    \\      when 1 then :one
    \\      else :other
    \\      end
    \\    end
    \\
    \\    def plain(a, b = 2, *rest)
    \\      a > 0 ? a : b
    \\    end
    \\
    \\    private
    \\
    \\    def hidden(value)
    \\      value
    \\    end
    \\  end
    \\end
;

const zig_source =
    \\const std = @import("std");
    \\
    \\pub const Service = struct {
    \\    name: []const u8,
    \\
    \\    pub fn build(allocator: std.mem.Allocator, name: []const u8, count: u32) !Service {
    \\        var total: u32 = 0;
    \\        for (0..count) |index| {
    \\            if (index > 1 and name.len > 0) {
    \\                total += index;
    \\            } else if (index == 0) {
    \\                continue;
    \\            }
    \\            while (total < 10) {
    \\                total += 1;
    \\            }
    \\        }
    \\        const value = allocator.alloc(u8, count) catch |err| switch (err) {
    \\            error.OutOfMemory => return err,
    \\        };
    \\        _ = std.fmt.allocPrint(allocator, "{d}", .{count}) catch {};
    \\        return .{ .name = name };
    \\    }
    \\
    \\    fn plain(a: u32) u32 {
    \\        return if (a > 0) a else a *% 2;
    \\    }
    \\};
    \\
    \\pub fn top(count: u32) u32 {
    \\    return switch (count) {
    \\        0 => 0,
    \\        else => count,
    \\    };
    \\}
;

const goose_source =
    \\struct Employee { name: u8[..12], salary: i32 }
    \\
    \\export fn build(employee: Employee, count: i64) -> i64 {
    \\    var total = 0;
    \\    for index in 0..count {
    \\        if index > 1 && employee.salary > 0 {
    \\            total += index;
    \\        } else if index == 0 {
    \\            continue;
    \\        }
    \\    }
    \\    while total < 10 {
    \\        total += 1;
    \\    }
    \\    match total {
    \\        0 => { total = 1; },
    \\        _ => { total = 2; },
    \\    }
    \\    return total;
    \\}
    \\
    \\fn plain(a: i64) -> i64 { if a > 0 { a } else { 0 } }
;

const Expectation = struct {
    name: []const u8,
    startLine: u32,
    endLine: u32,
    cyclomatic: u32,
    maxNesting: u32,
    lineCount: u32,
    paramCount: u32,
    isPublic: bool,
    emptyCatchCount: u32,
};

test "ts metrics extracts typescript per-function structure" {
    try expectFunctions(.typescript, typescript_source, &.{
        .{
            .name = "Service.create",
            .startLine = 2,
            .endLine = 7,
            .cyclomatic = 3,
            .maxNesting = 1,
            .lineCount = 6,
            .paramCount = 2,
            .isPublic = true,
            .emptyCatchCount = 0,
        },
        .{
            .name = "Service.helper",
            .startLine = 9,
            .endLine = 14,
            .cyclomatic = 3,
            .maxNesting = 1,
            .lineCount = 6,
            .paramCount = 1,
            .isPublic = false,
            .emptyCatchCount = 1,
        },
        .{
            .name = "plain",
            .startLine = 17,
            .endLine = 24,
            .cyclomatic = 4,
            .maxNesting = 2,
            .lineCount = 8,
            .paramCount = 2,
            .isPublic = true,
            .emptyCatchCount = 0,
        },
    });
}

test "ts metrics extracts tsx per-function structure" {
    try expectFunctions(.tsx, tsx_source, &.{
        .{
            .name = "Card",
            .startLine = 1,
            .endLine = 6,
            .cyclomatic = 4,
            .maxNesting = 1,
            .lineCount = 6,
            .paramCount = 1,
            .isPublic = true,
            .emptyCatchCount = 0,
        },
        .{
            .name = "Hidden",
            .startLine = 8,
            .endLine = 8,
            .cyclomatic = 1,
            .maxNesting = 0,
            .lineCount = 1,
            .paramCount = 1,
            .isPublic = false,
            .emptyCatchCount = 0,
        },
    });
}

test "ts metrics extracts javascript per-function structure" {
    try expectFunctions(.javascript, javascript_source, &.{
        .{
            .name = "load",
            .startLine = 2,
            .endLine = 7,
            .cyclomatic = 3,
            .maxNesting = 1,
            .lineCount = 6,
            .paramCount = 2,
            .isPublic = false,
            .emptyCatchCount = 0,
        },
        .{
            .name = "Store.save",
            .startLine = 11,
            .endLine = 11,
            .cyclomatic = 2,
            .maxNesting = 0,
            .lineCount = 1,
            .paramCount = 1,
            .isPublic = true,
            .emptyCatchCount = 0,
        },
        .{
            .name = "Store.load",
            .startLine = 12,
            .endLine = 17,
            .cyclomatic = 2,
            .maxNesting = 1,
            .lineCount = 6,
            .paramCount = 1,
            .isPublic = true,
            .emptyCatchCount = 1,
        },
        .{
            .name = "render",
            .startLine = 20,
            .endLine = 22,
            .cyclomatic = 1,
            .maxNesting = 0,
            .lineCount = 3,
            .paramCount = 1,
            .isPublic = true,
            .emptyCatchCount = 0,
        },
        .{
            .name = "plain",
            .startLine = 24,
            .endLine = 24,
            .cyclomatic = 2,
            .maxNesting = 1,
            .lineCount = 1,
            .paramCount = 1,
            .isPublic = false,
            .emptyCatchCount = 0,
        },
    });
}

test "ts metrics extracts java per-function structure" {
    try expectFunctions(.java, java_source, &.{
        .{
            .name = "Sample.main",
            .startLine = 4,
            .endLine = 14,
            .cyclomatic = 5,
            .maxNesting = 3,
            .lineCount = 11,
            .paramCount = 1,
            .isPublic = true,
            .emptyCatchCount = 0,
        },
        .{
            .name = "Sample.Sample",
            .startLine = 16,
            .endLine = 18,
            .cyclomatic = 2,
            .maxNesting = 1,
            .lineCount = 3,
            .paramCount = 1,
            .isPublic = false,
            .emptyCatchCount = 0,
        },
        .{
            .name = "Sample.plain",
            .startLine = 20,
            .endLine = 20,
            .cyclomatic = 2,
            .maxNesting = 0,
            .lineCount = 1,
            .paramCount = 1,
            .isPublic = false,
            .emptyCatchCount = 0,
        },
    });
}

test "ts metrics extracts ruby per-function structure" {
    try expectFunctions(.ruby, ruby_source, &.{
        .{
            .name = "Demo.Service.build",
            .startLine = 3,
            .endLine = 23,
            .cyclomatic = 8,
            .maxNesting = 1,
            .lineCount = 21,
            .paramCount = 2,
            .isPublic = true,
            .emptyCatchCount = 1,
        },
        .{
            .name = "Demo.Service.plain",
            .startLine = 25,
            .endLine = 27,
            .cyclomatic = 2,
            .maxNesting = 0,
            .lineCount = 3,
            .paramCount = 3,
            .isPublic = true,
            .emptyCatchCount = 0,
        },
        .{
            .name = "Demo.Service.hidden",
            .startLine = 31,
            .endLine = 33,
            .cyclomatic = 1,
            .maxNesting = 0,
            .lineCount = 3,
            .paramCount = 1,
            .isPublic = false,
            .emptyCatchCount = 0,
        },
    });
}

test "ts metrics extracts zig per-function structure" {
    try expectFunctions(.zig, zig_source, &.{
        .{
            .name = "Service.build",
            .startLine = 6,
            .endLine = 23,
            .cyclomatic = 9,
            .maxNesting = 2,
            .lineCount = 18,
            .paramCount = 3,
            .isPublic = true,
            .emptyCatchCount = 1,
        },
        .{
            .name = "Service.plain",
            .startLine = 25,
            .endLine = 27,
            .cyclomatic = 2,
            .maxNesting = 1,
            .lineCount = 3,
            .paramCount = 1,
            .isPublic = false,
            .emptyCatchCount = 0,
        },
        .{
            .name = "top",
            .startLine = 30,
            .endLine = 35,
            .cyclomatic = 3,
            .maxNesting = 1,
            .lineCount = 6,
            .paramCount = 1,
            .isPublic = true,
            .emptyCatchCount = 0,
        },
    });
}

test "ts metrics extracts goose per-function structure" {
    try expectFunctions(.goose, goose_source, &.{
        .{
            .name = "build",
            .startLine = 3,
            .endLine = 20,
            .cyclomatic = 8,
            .maxNesting = 2,
            .lineCount = 18,
            .paramCount = 2,
            .isPublic = true,
            .emptyCatchCount = 0,
        },
        .{
            .name = "plain",
            .startLine = 22,
            .endLine = 22,
            .cyclomatic = 2,
            .maxNesting = 1,
            .lineCount = 1,
            .paramCount = 1,
            .isPublic = false,
            .emptyCatchCount = 0,
        },
    });
}

test "ts metrics ignores comments and non-empty catch bodies" {
    try expectFunctions(.typescript, catch_source, &.{
        .{
            .name = "ignore",
            .startLine = 1,
            .endLine = 13,
            .cyclomatic = 5,
            .maxNesting = 1,
            .lineCount = 13,
            .paramCount = 0,
            .isPublic = false,
            .emptyCatchCount = 3,
        },
    });
}

const catch_source =
    \\function ignore() {
    \\  try { work(); } catch (error) {
    \\  }
    \\  try { work(); } catch (error) {
    \\    // swallow
    \\  }
    \\  try { work(); } catch (error) {
    \\    report(error);
    \\  }
    \\  try { work(); } catch (error) {
    \\    /* swallow */
    \\  }
    \\}
;

test "ts metrics normalizes signature whitespace and detects parameter changes" {
    const allocator = std.testing.allocator;
    const compact = try ts_metrics.extractFunctionsAlloc(
        allocator,
        .javascript,
        "function run(a, b) { return a; }",
    );
    defer ts_metrics.freeFunctions(allocator, compact);
    const spread = try ts_metrics.extractFunctionsAlloc(
        allocator,
        .javascript,
        "function run(a,\n  b) {\n  return a;\n}",
    );
    defer ts_metrics.freeFunctions(allocator, spread);
    const widened = try ts_metrics.extractFunctionsAlloc(
        allocator,
        .javascript,
        "function run(a, b, c) { return a; }",
    );
    defer ts_metrics.freeFunctions(allocator, widened);
    try std.testing.expectEqual(@as(usize, 1), compact.len);
    try std.testing.expectEqual(compact[0].signatureHash, spread[0].signatureHash);
    try std.testing.expect(compact[0].signatureHash != widened[0].signatureHash);
    try std.testing.expectEqual(@as(u32, 2), compact[0].paramCount);
    try std.testing.expectEqual(@as(u32, 3), widened[0].paramCount);
}

test "ts metrics parses malformed and empty sources" {
    const allocator = std.testing.allocator;
    const empty = try ts_metrics.extractFunctionsAlloc(allocator, .typescript, "");
    defer ts_metrics.freeFunctions(allocator, empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    const broken = try ts_metrics.extractFunctionsAlloc(allocator, .zig, "fn (((");
    defer ts_metrics.freeFunctions(allocator, broken);
    try std.testing.expectEqual(@as(usize, 0), broken.len);
}

test "ts metrics diff keeps modified added and signature changed functions" {
    const allocator = std.testing.allocator;
    const before = try ts_metrics.extractFunctionsAlloc(
        allocator,
        .javascript,
        "function kept(a) { return a; }\n" ++
            "function grown(a) { return a; }\n" ++
            "function gone(a) { return a; }\n" ++
            "function widened(a) { return a; }\n" ++
            "function oldName(a) { return a; }\n",
    );
    defer ts_metrics.freeFunctions(allocator, before);
    const after = try ts_metrics.extractFunctionsAlloc(
        allocator,
        .javascript,
        "function kept(a) { return a; }\n" ++
            "function grown(a) { if (a) { return 1; } return 0; }\n" ++
            "function widened(a, b) { return a; }\n" ++
            "function freshName(a) { return a; }\n" ++
            "function added(a) { return a; }\n",
    );
    defer ts_metrics.freeFunctions(allocator, after);
    const deltas = try ts_metrics.diffFunctionsAlloc(allocator, before, after, &.{});
    defer ts_metrics.freeDeltas(allocator, deltas);
    try std.testing.expectEqual(@as(usize, 4), deltas.len);
    try std.testing.expectEqualStrings("grown", deltas[0].name);
    try std.testing.expectEqual(@as(u32, 1), deltas[0].cyclomaticBefore);
    try std.testing.expectEqual(@as(u32, 2), deltas[0].cyclomaticAfter);
    try std.testing.expectEqualStrings("widened", deltas[1].name);
    try std.testing.expect(deltas[1].signatureChanged);
    try std.testing.expectEqual(@as(u32, 1), deltas[1].paramCountBefore);
    try std.testing.expectEqual(@as(u32, 2), deltas[1].paramCountAfter);
    try std.testing.expectEqualStrings("freshName", deltas[2].name);
    try std.testing.expectEqual(@as(u32, 0), deltas[2].cyclomaticBefore);
    try std.testing.expectEqual(@as(u32, 1), deltas[2].cyclomaticAfter);
    try std.testing.expectEqualStrings("added", deltas[3].name);
    try std.testing.expectEqual(@as(u32, 0), deltas[3].cyclomaticBefore);
    try std.testing.expectEqual(@as(u32, 1), deltas[3].cyclomaticAfter);
}

test "ts metrics diff keeps untouched functions inside a modified hunk" {
    const allocator = std.testing.allocator;
    const before = try ts_metrics.extractFunctionsAlloc(
        allocator,
        .typescript,
        "function shifted(a: number) {\n  return a;\n}\n\n" ++
            "function other(a: number) {\n  return a;\n}\n",
    );
    defer ts_metrics.freeFunctions(allocator, before);
    const after = try ts_metrics.extractFunctionsAlloc(
        allocator,
        .typescript,
        "\nexport function shifted(a: number) {\n  return a;\n}\n\n" ++
            "function other(a: number) {\n  return a;\n}\n",
    );
    defer ts_metrics.freeFunctions(allocator, after);
    const without_hunk = try ts_metrics.diffFunctionsAlloc(allocator, before, after, &.{});
    defer ts_metrics.freeDeltas(allocator, without_hunk);
    try std.testing.expectEqual(@as(usize, 1), without_hunk.len);
    try std.testing.expectEqualStrings("shifted", without_hunk[0].name);
    try std.testing.expect(without_hunk[0].isPublic);
    const with_hunk = try ts_metrics.diffFunctionsAlloc(allocator, before, after, &.{7});
    defer ts_metrics.freeDeltas(allocator, with_hunk);
    try std.testing.expectEqual(@as(usize, 2), with_hunk.len);
    try std.testing.expectEqualStrings("shifted", with_hunk[0].name);
    try std.testing.expectEqualStrings("other", with_hunk[1].name);
    try std.testing.expectEqual(@as(u32, 1), with_hunk[1].cyclomaticBefore);
}

test "ts metrics diff drops deleted functions and matches overloads by identity" {
    const allocator = std.testing.allocator;
    const before = try ts_metrics.extractFunctionsAlloc(
        allocator,
        .java,
        "class Sample {\n" ++
            "  int run(int a) { return a; }\n" ++
            "  int run(String a) { return 0; }\n" ++
            "  int removed(int a) { return a; }\n" ++
            "}\n",
    );
    defer ts_metrics.freeFunctions(allocator, before);
    const after = try ts_metrics.extractFunctionsAlloc(
        allocator,
        .java,
        "class Sample {\n" ++
            "  int run(int a) { return a; }\n" ++
            "  int run(String a) { if (a != null) { return 1; } return 0; }\n" ++
            "}\n",
    );
    defer ts_metrics.freeFunctions(allocator, after);
    const deltas = try ts_metrics.diffFunctionsAlloc(allocator, before, after, &.{});
    defer ts_metrics.freeDeltas(allocator, deltas);
    try std.testing.expectEqual(@as(usize, 1), deltas.len);
    try std.testing.expectEqualStrings("Sample.run", deltas[0].name);
    try std.testing.expectEqual(@as(u32, 1), deltas[0].cyclomaticBefore);
    try std.testing.expectEqual(@as(u32, 2), deltas[0].cyclomaticAfter);
    try std.testing.expectEqual(@as(u32, 1), deltas[0].paramCountBefore);
}

test "ts metrics diff counts added functions from an empty baseline" {
    const allocator = std.testing.allocator;
    const after = try ts_metrics.extractFunctionsAlloc(
        allocator,
        .ruby,
        "def fresh(a, b)\n  a\nend\n",
    );
    defer ts_metrics.freeFunctions(allocator, after);
    const deltas = try ts_metrics.diffFunctionsAlloc(allocator, &.{}, after, &.{});
    defer ts_metrics.freeDeltas(allocator, deltas);
    try std.testing.expectEqual(@as(usize, 1), deltas.len);
    try std.testing.expectEqualStrings("fresh", deltas[0].name);
    try std.testing.expectEqual(@as(u32, 0), deltas[0].cyclomaticBefore);
    try std.testing.expectEqual(@as(u32, 1), deltas[0].cyclomaticAfter);
    try std.testing.expectEqual(@as(u32, 2), deltas[0].paramCountAfter);
    try std.testing.expectEqual(@as(u32, 0), deltas[0].emptyCatchAdded);
}

test "ts metrics parses changed new lines from a patch" {
    const allocator = std.testing.allocator;
    const changed = try ts_metrics.parseChangedLinesAlloc(allocator, patch_fixture);
    defer ts_metrics.freeChangedLines(allocator, changed);
    try std.testing.expectEqual(@as(usize, 3), changed.len);
    try std.testing.expectEqualStrings("src/a.ts", changed[0].path);
    try std.testing.expectEqual(@as(usize, 2), changed[0].lines.len);
    try std.testing.expectEqual(@as(u32, 2), changed[0].lines[0]);
    try std.testing.expectEqual(@as(u32, 3), changed[0].lines[1]);
    try std.testing.expectEqualStrings("src/b.ts", changed[1].path);
    try std.testing.expectEqual(@as(u32, 5), changed[1].lines[0]);
    try std.testing.expectEqualStrings("src/c.ts", changed[2].path);
    try std.testing.expectEqual(@as(u32, 5), changed[2].lines[0]);
}

test "ts metrics decodes unicode patch paths so unchanged functions keep deltas" {
    const allocator = std.testing.allocator;
    const path = "src/ünïcode-文件.ts";
    const patch =
        "diff --git \"a/src/\\303\\274n\\303\\257code-\\346\\226\\207\\344\\273\\266.ts\"" ++
        " \"b/src/\\303\\274n\\303\\257code-\\346\\226\\207\\344\\273\\266.ts\"\n" ++
        "--- \"a/src/\\303\\274n\\303\\257code-\\346\\226\\207\\344\\273\\266.ts\"\n" ++
        "+++ \"b/src/\\303\\274n\\303\\257code-\\346\\226\\207\\344\\273\\266.ts\"\n" ++
        "@@ -2,2 +2,2 @@\n" ++
        " const keep = 1;\n" ++
        "-const value = 2;\n" ++
        "+const value = 3;\n";
    const changed = try ts_metrics.parseChangedLinesAlloc(allocator, patch);
    defer ts_metrics.freeChangedLines(allocator, changed);
    try std.testing.expectEqual(@as(usize, 1), changed.len);
    try std.testing.expectEqualStrings(path, changed[0].path);
    try std.testing.expectEqualSlices(u32, &.{3}, changed[0].lines);

    const before_source = "export function keep(a: number) {\n  const value = 2;\n  return value;\n}\n";
    const after_source = "export function keep(a: number) {\n  const value = 3;\n  return value;\n}\n";
    const before = try ts_metrics.extractFunctionsAlloc(allocator, .typescript, before_source);
    defer ts_metrics.freeFunctions(allocator, before);
    const after = try ts_metrics.extractFunctionsAlloc(allocator, .typescript, after_source);
    defer ts_metrics.freeFunctions(allocator, after);

    const with_lines = try ts_metrics.diffFunctionsAlloc(allocator, before, after, changed[0].lines);
    defer ts_metrics.freeDeltas(allocator, with_lines);
    try std.testing.expectEqual(@as(usize, 1), with_lines.len);
    try std.testing.expectEqualStrings("keep", with_lines[0].name);
    try std.testing.expectEqual(@as(u32, 1), with_lines[0].cyclomaticBefore);
    try std.testing.expectEqual(@as(u32, 1), with_lines[0].cyclomaticAfter);

    const without_lines = try ts_metrics.diffFunctionsAlloc(allocator, before, after, &.{});
    defer ts_metrics.freeDeltas(allocator, without_lines);
    try std.testing.expectEqual(@as(usize, 0), without_lines.len);
}

const patch_fixture =
    \\diff --git a/src/a.ts b/src/a.ts
    \\index 1111111..2222222 100644
    \\--- a/src/a.ts
    \\+++ b/src/a.ts
    \\@@ -1,3 +1,4 @@
    \\ const a = 1;
    \\+const b = 2;
    \\+const c = 3;
    \\ const d = 4;
    \\diff --git a/src/b.ts b/src/b.ts
    \\index 3333333..4444444 100644
    \\--- a/src/b.ts
    \\+++ b/src/b.ts
    \\@@ -4,3 +4,3 @@
    \\ context
    \\-old
    \\+new
    \\ context
    \\diff --git a/src/deleted.ts b/src/deleted.ts
    \\deleted file mode 100644
    \\--- a/src/deleted.ts
    \\+++ /dev/null
    \\@@ -1,1 +0,0 @@
    \\-gone
    \\diff --git a/src/c.ts b/src/c.ts
    \\new file mode 100644
    \\--- /dev/null
    \\+++ b/src/c.ts
    \\@@ -0,0 +5,0 @@
    \\-removed
;

test "ts metrics rejects unsupported base paths without a batch call" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(allocator, tmp);
    defer allocator.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.md", .data = "# notes\n" });
    var counter = BatchCounter{};
    const files = try ts_metrics.analyzeFilesAlloc(allocator, io, .{
        .repo_root = root,
        .checkout_root = root,
        .base_sha = base_sha,
        .files = &.{.{ .path = "notes.md", .status = .modified }},
        .batch_runner = counter.runner(),
    });
    defer ts_metrics.freeFileFunctions(allocator, files);
    try std.testing.expectEqual(@as(usize, 0), files.len);
    try std.testing.expectEqual(@as(u32, 0), counter.calls);
}

test "ts metrics fetches base blobs in a single cat-file batch for twenty files" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(allocator, tmp);
    defer allocator.free(root);
    var sources: [20][]const u8 = undefined;
    var names: [20][]const u8 = undefined;
    var inputs: [20]ts_metrics.FileInput = undefined;
    var response: std.ArrayList(u8) = .empty;
    defer response.deinit(allocator);
    defer for (sources) |source| allocator.free(source);
    defer for (names) |name| allocator.free(name);
    try tmp.dir.createDirPath(io, "src");
    for (&sources, 0..) |*source, index| {
        source.* = try std.fmt.allocPrint(
            allocator,
            "function run{d}(a: number) {{\n  return a;\n}}\n",
            .{index},
        );
        names[index] = try std.fmt.allocPrint(allocator, "src/f{d}.ts", .{index});
        try tmp.dir.writeFile(io, .{ .sub_path = names[index], .data = source.* });
        inputs[index] = .{ .path = names[index], .status = .modified };
        try response.print(allocator, "{s} blob {d}\n", .{ base_sha, source.*.len });
        try response.appendSlice(allocator, source.*);
        try response.append(allocator, '\n');
    }
    var counter = BatchCounter{ .response = response.items };
    const files = try ts_metrics.analyzeFilesAlloc(allocator, io, .{
        .repo_root = root,
        .checkout_root = root,
        .base_sha = base_sha,
        .files = &inputs,
        .batch_runner = counter.runner(),
    });
    defer ts_metrics.freeFileFunctions(allocator, files);
    try std.testing.expectEqual(@as(u32, 1), counter.calls);
    try std.testing.expectEqual(@as(usize, 20), files.len);
    try std.testing.expectEqual(@as(usize, 20), counter.refs);
    for (files) |file| {
        try std.testing.expectEqual(@as(usize, 0), file.functions.len);
    }
}

test "ts metrics skips oversized and missing base blobs without parsing them" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(allocator, tmp);
    defer allocator.free(root);
    const source = "function keep(a: number) {\n  return a;\n}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "huge.ts", .data = source });
    try tmp.dir.writeFile(io, .{ .sub_path = "missing.ts", .data = source });
    const response = try std.fmt.allocPrint(
        allocator,
        "{s} blob {d}\n{s} missing\n",
        .{ base_sha, ts_metrics.max_file_bytes + 1, base_sha },
    );
    defer allocator.free(response);
    var counter = BatchCounter{ .response = response };
    const files = try ts_metrics.analyzeFilesAlloc(allocator, io, .{
        .repo_root = root,
        .checkout_root = root,
        .base_sha = base_sha,
        .files = &.{
            .{ .path = "huge.ts", .status = .modified },
            .{ .path = "missing.ts", .status = .modified },
        },
        .batch_runner = counter.runner(),
    });
    defer ts_metrics.freeFileFunctions(allocator, files);
    try std.testing.expectEqual(@as(u32, 1), counter.calls);
    try std.testing.expectEqual(@as(usize, 1), files.len);
    try std.testing.expectEqualStrings("missing.ts", files[0].path);
    try std.testing.expectEqual(@as(usize, 1), files[0].functions.len);
    try std.testing.expectEqual(@as(u32, 0), files[0].functions[0].cyclomaticBefore);
    try std.testing.expectEqual(@as(u32, 1), files[0].functions[0].cyclomaticAfter);
}

test "ts metrics handles added and deleted files" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(allocator, tmp);
    defer allocator.free(root);
    const source = "function added(a) {\n  if (a) {\n    return 1;\n  }\n  return 0;\n}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "added.js", .data = source });
    var counter = BatchCounter{};
    const files = try ts_metrics.analyzeFilesAlloc(allocator, io, .{
        .repo_root = root,
        .checkout_root = root,
        .base_sha = base_sha,
        .files = &.{
            .{ .path = "added.js", .status = .added },
            .{ .path = "deleted.js", .status = .deleted },
        },
        .batch_runner = counter.runner(),
    });
    defer ts_metrics.freeFileFunctions(allocator, files);
    try std.testing.expectEqual(@as(u32, 0), counter.calls);
    try std.testing.expectEqual(@as(usize, 1), files.len);
    try std.testing.expectEqualStrings("added.js", files[0].path);
    try std.testing.expectEqual(@as(usize, 1), files[0].functions.len);
    try std.testing.expectEqual(@as(u32, 0), files[0].functions[0].cyclomaticBefore);
    try std.testing.expectEqual(@as(u32, 2), files[0].functions[0].cyclomaticAfter);
}

test "ts metrics releases every allocation at each failure index" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        extractProbe,
        .{},
    );
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        diffProbe,
        .{},
    );
}

fn extractProbe(allocator: std.mem.Allocator) !void {
    const records = try ts_metrics.extractFunctionsAlloc(allocator, .typescript, typescript_source);
    defer ts_metrics.freeFunctions(allocator, records);
    try std.testing.expectEqual(@as(usize, 3), records.len);
}

fn diffProbe(allocator: std.mem.Allocator) !void {
    const before = try ts_metrics.extractFunctionsAlloc(allocator, .javascript, diff_before_source);
    defer ts_metrics.freeFunctions(allocator, before);
    const after = try ts_metrics.extractFunctionsAlloc(allocator, .javascript, diff_after_source);
    defer ts_metrics.freeFunctions(allocator, after);
    const deltas = try ts_metrics.diffFunctionsAlloc(allocator, before, after, &.{ 2, 3 });
    defer ts_metrics.freeDeltas(allocator, deltas);
    try std.testing.expect(deltas.len > 0);
}

const diff_before_source =
    \\function kept(a) { return a; }
    \\function grown(a) { return a; }
    \\function widened(a) { return a; }
;

const diff_after_source =
    \\function kept(a) { return a; }
    \\function grown(a) { if (a) { return 1; } return 0; }
    \\function widened(a, b) { return a; }
;

const base_sha = "0123456789012345678901234567890123456789";

const BatchCounter = struct {
    calls: u32 = 0,
    refs: usize = 0,
    response: []const u8 = "",

    fn runner(self: *BatchCounter) ts_metrics.BatchRunner {
        return .{ .context = @ptrCast(self), .runFn = BatchCounter.run };
    }

    fn run(
        context: ?*anyopaque,
        allocator: std.mem.Allocator,
        _: std.Io,
        argv: []const []const u8,
        cwd: []const u8,
        stdin: []const u8,
        _: usize,
    ) anyerror![]u8 {
        const self: *BatchCounter = @ptrCast(@alignCast(context.?));
        try std.testing.expectEqualStrings("git", argv[0]);
        try std.testing.expectEqualStrings("cat-file", argv[1]);
        try std.testing.expectEqualStrings("--batch", argv[2]);
        try std.testing.expect(cwd.len > 0);
        self.calls +|= 1;
        self.refs = std.mem.count(u8, stdin, "\n");
        return allocator.dupe(u8, self.response);
    }
};

fn tmpRoot(allocator: std.mem.Allocator, tmp: std.testing.TmpDir) ![]u8 {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const relative = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(cwd);
    return std.fs.path.resolve(allocator, &.{ cwd, path_buffer[0..relative] });
}

fn expectFunctions(
    language: ts_runtime.Language,
    source: []const u8,
    expectations: []const Expectation,
) !void {
    const allocator = std.testing.allocator;
    const records = try ts_metrics.extractFunctionsAlloc(allocator, language, source);
    defer ts_metrics.freeFunctions(allocator, records);
    try std.testing.expectEqual(expectations.len, records.len);
    for (expectations, records) |expected, actual| {
        try std.testing.expectEqualStrings(expected.name, actual.name);
        try std.testing.expectEqual(expected.startLine, actual.startLine);
        try std.testing.expectEqual(expected.endLine, actual.endLine);
        try std.testing.expectEqual(expected.cyclomatic, actual.cyclomatic);
        try std.testing.expectEqual(expected.maxNesting, actual.maxNesting);
        try std.testing.expectEqual(expected.lineCount, actual.lineCount);
        try std.testing.expectEqual(expected.paramCount, actual.paramCount);
        try std.testing.expectEqual(expected.isPublic, actual.isPublic);
        try std.testing.expectEqual(expected.emptyCatchCount, actual.emptyCatchCount);
    }
}

test "ts metrics pipeline populates function deltas from checkout and base blobs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(allocator, tmp);
    defer allocator.free(root);
    const head_source =
        "export function run(a: number) {\n" ++
        "  if (a > 0) {\n" ++
        "    return 1;\n" ++
        "  }\n" ++
        "  return 0;\n" ++
        "}\n";
    const base_source = "export function run(a: number) {\n  return a;\n}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "service.ts", .data = head_source });
    const response = try std.fmt.allocPrint(
        allocator,
        "{s} blob {d}\n{s}\n",
        .{ base_sha, base_source.len, base_source },
    );
    defer allocator.free(response);
    var counter = BatchCounter{ .response = response };
    var files = [_]review_git.DiffFileSummary{.{
        .oldPath = "service.ts",
        .newPath = "service.ts",
        .status = .modified,
        .additions = 4,
        .deletions = 0,
    }};
    const patch =
        "diff --git a/service.ts b/service.ts\n" ++
        "--- a/service.ts\n" ++
        "+++ b/service.ts\n" ++
        "@@ -2,1 +2,4 @@\n" ++
        "+  if (a > 0) {\n";
    var signals = try pipeline.analyze(allocator, io, .{
        .repo_root = root,
        .checkout_root = root,
        .base_sha = base_sha,
        .head_sha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .diff = .{ .rawPatch = patch, .files = &files },
        .config = .{ .thresholds = .{ .cyclomatic_delta = 1 } },
        .ast = .{ .batch_runner = counter.runner() },
    });
    defer signals.deinit(allocator);
    try schema.validateSignals(&signals);
    try std.testing.expectEqual(@as(u32, 1), counter.calls);
    try std.testing.expectEqual(@as(usize, 1), signals.files.len);
    const deltas = signals.files[0].functions;
    try std.testing.expectEqual(@as(usize, 1), deltas.len);
    try std.testing.expectEqualStrings("run", deltas[0].name);
    try std.testing.expectEqual(@as(u32, 1), deltas[0].startLine);
    try std.testing.expectEqual(@as(u32, 6), deltas[0].endLine);
    try std.testing.expectEqual(@as(u32, 1), deltas[0].cyclomaticBefore);
    try std.testing.expectEqual(@as(u32, 2), deltas[0].cyclomaticAfter);
    try std.testing.expectEqual(@as(i32, 1), deltas[0].cyclomaticDelta);
    try std.testing.expectEqual(@as(u32, 3), deltas[0].lineCountBefore);
    try std.testing.expectEqual(@as(u32, 6), deltas[0].lineCountAfter);
    try std.testing.expectEqual(@as(i32, 3), deltas[0].lineCountDelta);
    try std.testing.expectEqual(@as(u32, 1), deltas[0].paramCountBefore);
    try std.testing.expectEqual(@as(u32, 1), deltas[0].paramCountAfter);
    try std.testing.expect(!deltas[0].signatureChanged);
    try std.testing.expect(deltas[0].isPublic);
    try std.testing.expectEqual(@as(u32, 0), deltas[0].emptyCatchAdded);
    try std.testing.expectEqual(@as(u32, 1), signals.summary.complexitySpikes);
    var complexity_items: usize = 0;
    for (signals.items) |item| {
        if (item.category != .complexity) continue;
        complexity_items += 1;
        try std.testing.expect(std.mem.indexOf(u8, item.title, "run") != null);
    }
    try std.testing.expectEqual(@as(usize, 1), complexity_items);
}

test "ts metrics pipeline skips noise files and supersedes regex empty catch" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(allocator, tmp);
    defer allocator.free(root);
    const head_source =
        "export function swallow(a: number) {\n" ++
        "  try {\n" ++
        "    return work(a);\n" ++
        "  } catch (error) {\n" ++
        "  }\n" ++
        "}\n";
    const base_source =
        "export function swallow(a: number) {\n" ++
        "  return work(a);\n" ++
        "}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "worker.ts", .data = head_source });
    try tmp.dir.writeFile(io, .{ .sub_path = "generated.ts", .data = head_source });
    const response = try std.fmt.allocPrint(
        allocator,
        "{s} blob {d}\n{s}\n",
        .{ base_sha, base_source.len, base_source },
    );
    defer allocator.free(response);
    var counter = BatchCounter{ .response = response };
    var files = [_]review_git.DiffFileSummary{
        .{
            .oldPath = "worker.ts",
            .newPath = "worker.ts",
            .status = .modified,
            .additions = 5,
            .deletions = 1,
        },
        .{
            .oldPath = "generated.ts",
            .newPath = "generated.ts",
            .status = .modified,
            .additions = 5,
            .deletions = 1,
        },
    };
    const heuristics = [_]pipeline.FileHeuristic{
        .{
            .path = "worker.ts",
            .escapeHatches = &.{.{ .line = 4, .kind = "empty_catch" }},
        },
        .{ .path = "generated.ts", .noiseKind = .generated },
    };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const signals = try pipeline.analyze(a, io, .{
        .repo_root = root,
        .checkout_root = root,
        .base_sha = base_sha,
        .head_sha = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        .diff = .{ .rawPatch = patch_fixture, .files = &files },
        .config = .{},
        .heuristics = &heuristics,
        .ast = .{ .batch_runner = counter.runner() },
    });

    try schema.validateSignals(&signals);
    try std.testing.expectEqual(@as(u32, 1), counter.calls);
    try std.testing.expectEqual(@as(usize, 1), counter.refs);
    try std.testing.expectEqual(@as(usize, 2), signals.files.len);
    const worker = signals.files[0];
    try std.testing.expectEqual(@as(usize, 1), worker.functions.len);
    try std.testing.expectEqual(@as(u32, 1), worker.functions[0].emptyCatchAdded);
    try std.testing.expectEqual(@as(i32, 1), worker.functions[0].cyclomaticDelta);
    try std.testing.expectEqual(@as(u32, 1), worker.escapeHatchCount);
    const generated = signals.files[1];
    try std.testing.expectEqual(schema.RiskTier.noise, generated.riskTier);
    try std.testing.expectEqual(@as(usize, 0), generated.functions.len);
    var escape_items: usize = 0;
    for (signals.items) |item| {
        if (item.category != .escape_hatch) continue;
        escape_items += 1;
        try std.testing.expectEqual(@as(u32, 4), item.anchor.?.startLine);
    }
    try std.testing.expectEqual(@as(usize, 1), escape_items);
    try std.testing.expectEqual(@as(u32, 1), signals.summary.escapeHatches);
}

test "ts metrics pipeline treats added functions as zero baseline and honours skip paths" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(allocator, tmp);
    defer allocator.free(root);
    const zig_source_text =
        "pub fn risky(a: u32) u32 {\n" ++
        "    var total: u32 = 0;\n" ++
        "    for (0..a) |index| {\n" ++
        "        if (index > 1) {\n" ++
        "            while (total < 10) {\n" ++
        "                total += 1;\n" ++
        "            }\n" ++
        "        }\n" ++
        "    }\n" ++
        "    return total;\n" ++
        "}\n";
    const script_source = "export function ignored(a: number) {\n  return a;\n}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "risky.zig", .data = zig_source_text });
    try tmp.dir.writeFile(io, .{ .sub_path = "ignored.ts", .data = script_source });
    var counter = BatchCounter{};
    var files = [_]review_git.DiffFileSummary{
        .{
            .oldPath = "",
            .newPath = "risky.zig",
            .status = .added,
            .additions = 11,
            .deletions = 0,
        },
        .{
            .oldPath = "",
            .newPath = "ignored.ts",
            .status = .added,
            .additions = 3,
            .deletions = 0,
        },
    };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const signals = try pipeline.analyze(a, io, .{
        .repo_root = root,
        .checkout_root = root,
        .base_sha = base_sha,
        .head_sha = "cccccccccccccccccccccccccccccccccccccccc",
        .diff = .{ .rawPatch = "", .files = &files },
        .config = .{ .thresholds = .{
            .cyclomatic_delta = 100,
            .cyclomatic_max = 4,
            .nesting_min = 2,
            .function_lines_max = 10,
        } },
        .ast = .{
            .skip_paths = &.{"ignored.ts"},
            .batch_runner = counter.runner(),
        },
    });
    try schema.validateSignals(&signals);
    try std.testing.expectEqual(@as(u32, 0), counter.calls);
    try std.testing.expectEqual(@as(usize, 2), signals.files.len);
    const risky = signals.files[0];
    try std.testing.expectEqual(@as(usize, 1), risky.functions.len);
    try std.testing.expectEqualStrings("risky", risky.functions[0].name);
    try std.testing.expectEqual(@as(u32, 0), risky.functions[0].cyclomaticBefore);
    try std.testing.expectEqual(@as(u32, 4), risky.functions[0].cyclomaticAfter);
    try std.testing.expectEqual(@as(u32, 0), risky.functions[0].maxNestingBefore);
    try std.testing.expectEqual(@as(u32, 3), risky.functions[0].maxNestingAfter);
    try std.testing.expectEqual(@as(u32, 0), risky.functions[0].lineCountBefore);
    try std.testing.expectEqual(@as(u32, 11), risky.functions[0].lineCountAfter);
    try std.testing.expect(risky.functions[0].isPublic);
    try std.testing.expectEqual(@as(usize, 0), signals.files[1].functions.len);
    var complexity: usize = 0;
    var nesting: usize = 0;
    var length: usize = 0;
    for (signals.items) |item| {
        switch (item.category) {
            .complexity => complexity += 1,
            .nesting => nesting += 1,
            .function_length => length += 1,
            else => continue,
        }
        try std.testing.expectEqualStrings("risky.zig", std.fs.path.basename(item.relatedPaths[0]));
    }
    try std.testing.expectEqual(@as(usize, 1), complexity);
    try std.testing.expectEqual(@as(usize, 1), nesting);
    try std.testing.expectEqual(@as(usize, 1), length);
}

test "ts metrics pipeline prefers explicit function metrics over ast metrics for one path" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(allocator, tmp);
    defer allocator.free(root);
    const head_source = "export function run(a: number) {\n  return a;\n}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "service.ts", .data = head_source });
    const response = try std.fmt.allocPrint(
        allocator,
        "{s} blob {d}\n{s}\n",
        .{ base_sha, head_source.len, head_source },
    );
    defer allocator.free(response);
    var counter = BatchCounter{ .response = response };
    var files = [_]review_git.DiffFileSummary{.{
        .oldPath = "service.ts",
        .newPath = "service.ts",
        .status = .modified,
        .additions = 1,
        .deletions = 1,
    }};
    const explicit = [_]pipeline.FunctionMetrics{.{
        .path = "service.ts",
        .functions = &.{.{
            .name = "explicit",
            .startLine = 1,
            .endLine = 3,
            .cyclomaticBefore = 1,
            .cyclomaticAfter = 7,
            .maxNestingBefore = 0,
            .maxNestingAfter = 0,
            .lineCountBefore = 3,
            .lineCountAfter = 3,
            .paramCountBefore = 1,
            .paramCountAfter = 1,
            .signatureChanged = false,
            .isPublic = false,
            .emptyCatchAdded = 0,
        }},
    }};
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const signals = try pipeline.analyze(a, io, .{
        .repo_root = root,
        .checkout_root = root,
        .base_sha = base_sha,
        .head_sha = "dddddddddddddddddddddddddddddddddddddddd",
        .diff = .{ .rawPatch = "", .files = &files },
        .config = .{},
        .function_metrics = &explicit,
        .ast = .{ .batch_runner = counter.runner() },
    });
    try schema.validateSignals(&signals);
    try std.testing.expectEqual(@as(u32, 1), counter.calls);
    try std.testing.expectEqual(@as(usize, 1), signals.files.len);
    try std.testing.expectEqual(@as(usize, 1), signals.files[0].functions.len);
    try std.testing.expectEqualStrings("explicit", signals.files[0].functions[0].name);
    try std.testing.expectEqual(@as(u32, 7), signals.files[0].functions[0].cyclomaticAfter);
}

fn signatureHashOf(language: ts_runtime.Language, source: []const u8) !u64 {
    const allocator = std.testing.allocator;
    const records = try ts_metrics.extractFunctionsAlloc(allocator, language, source);
    defer ts_metrics.freeFunctions(allocator, records);
    try std.testing.expectEqual(@as(usize, 1), records.len);

    return records[0].signatureHash;
}

fn countItems(signals: *const schema.ReviewSignals, category: schema.SignalCategory) usize {
    std.debug.assert(signals.files.len > 0);
    var total: usize = 0;
    for (signals.items) |item| {
        if (item.category == category) total += 1;
    }
    return total;
}

test "ts metrics includes wrapper export in the signature" {
    const allocator = std.testing.allocator;
    const exported = "export function api(a: number) {\n  return a;\n}\n";
    const plain = "function api(a: number) {\n  return a;\n}\n";
    const spaced = "export  function api( a : number ) {\n  return a;\n}\n";
    const arrow = "export const api = (a) => a;\n";
    const arrow_plain = "const api = (a) => a;\n";
    const exported_hash = try signatureHashOf(.typescript, exported);
    try std.testing.expect(exported_hash != try signatureHashOf(.typescript, plain));
    try std.testing.expectEqual(exported_hash, try signatureHashOf(.typescript, spaced));
    try std.testing.expect(try signatureHashOf(.javascript, arrow) !=
        try signatureHashOf(.javascript, arrow_plain));
    const before = try ts_metrics.extractFunctionsAlloc(allocator, .typescript, exported);
    defer ts_metrics.freeFunctions(allocator, before);
    const after = try ts_metrics.extractFunctionsAlloc(allocator, .typescript, plain);
    defer ts_metrics.freeFunctions(allocator, after);
    const deltas = try ts_metrics.diffFunctionsAlloc(allocator, before, after, &.{});
    defer ts_metrics.freeDeltas(allocator, deltas);
    try std.testing.expectEqual(@as(usize, 1), deltas.len);
    try std.testing.expect(deltas[0].signatureChanged);
    try std.testing.expect(deltas[0].isPublicBefore);
    try std.testing.expect(!deltas[0].isPublic);
    var signals = try scorer.scoreAndPromote(allocator, .{ .files = &.{.{
        .path = "api.ts",
        .additions = 1,
        .deletions = 1,
        .functions = deltas,
    }} }, .{});
    defer signals.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), countItems(&signals, .api_change));
}

test "ts metrics separates adjacent header tokens" {
    const allocator = std.testing.allocator;
    const source = "export function api(a: number) {\n  return a;\n}\n";
    const spaced = "export  function api ( a : number ) {\n  return a;\n}\n";
    const expected = "function\x1fapi(a:number)\x01pub";
    const records = try ts_metrics.extractFunctionsAlloc(allocator, .typescript, source);
    defer ts_metrics.freeFunctions(allocator, records);
    try std.testing.expectEqualStrings(expected, records[0].signature);
    const spaced_records = try ts_metrics.extractFunctionsAlloc(allocator, .typescript, spaced);
    defer ts_metrics.freeFunctions(allocator, spaced_records);
    try std.testing.expectEqualStrings(expected, spaced_records[0].signature);
}

test "ts metrics includes ruby visibility markers in the signature" {
    const allocator = std.testing.allocator;
    const public_source =
        "class R\n" ++
        "  def run(a)\n" ++
        "    a\n" ++
        "  end\n" ++
        "end\n";
    const private_source =
        "class R\n" ++
        "  private\n" ++
        "  def run(a)\n" ++
        "    a\n" ++
        "  end\n" ++
        "end\n";
    const spaced_private =
        "class R\n" ++
        "  private\n" ++
        "\n" ++
        "  def run(a)\n" ++
        "    a\n" ++
        "  end\n" ++
        "end\n";
    const protected_source =
        "class R\n" ++
        "  protected\n" ++
        "  def run(a)\n" ++
        "    a\n" ++
        "  end\n" ++
        "end\n";
    const restored =
        "class R\n" ++
        "  private\n" ++
        "  public\n" ++
        "  def run(a)\n" ++
        "    a\n" ++
        "  end\n" ++
        "end\n";
    const inline_private =
        "class R\n" ++
        "  private def run(a)\n" ++
        "    a\n" ++
        "  end\n" ++
        "end\n";
    const public_hash = try signatureHashOf(.ruby, public_source);
    const private_hash = try signatureHashOf(.ruby, private_source);
    try std.testing.expect(public_hash != private_hash);
    try std.testing.expectEqual(private_hash, try signatureHashOf(.ruby, spaced_private));
    try std.testing.expectEqual(private_hash, try signatureHashOf(.ruby, protected_source));
    try std.testing.expectEqual(public_hash, try signatureHashOf(.ruby, restored));
    try std.testing.expect(public_hash != try signatureHashOf(.ruby, inline_private));
    const before = try ts_metrics.extractFunctionsAlloc(allocator, .ruby, public_source);
    defer ts_metrics.freeFunctions(allocator, before);
    const after = try ts_metrics.extractFunctionsAlloc(allocator, .ruby, private_source);
    defer ts_metrics.freeFunctions(allocator, after);
    try std.testing.expect(before[0].isPublic);
    try std.testing.expect(!after[0].isPublic);
    const deltas = try ts_metrics.diffFunctionsAlloc(allocator, before, after, &.{});
    defer ts_metrics.freeDeltas(allocator, deltas);
    try std.testing.expectEqual(@as(usize, 1), deltas.len);
    try std.testing.expect(deltas[0].signatureChanged);
    try std.testing.expect(deltas[0].isPublicBefore);
    try std.testing.expect(!deltas[0].isPublic);
    var signals = try scorer.scoreAndPromote(allocator, .{ .files = &.{.{
        .path = "r.rb",
        .additions = 1,
        .deletions = 0,
        .functions = deltas,
    }} }, .{});
    defer signals.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), countItems(&signals, .api_change));
}

test "ts metrics signature ignores re-wrapped parameters and newlines" {
    const base =
        "export function wrap(a: number, b: number) {\n" ++
        "  return a + b;\n" ++
        "}\n";
    const rewrapped =
        "export function wrap(\n" ++
        "  a: number,\n" ++
        "  b: number,\n" ++
        ") {\n" ++
        "  return a + b;\n" ++
        "}\n";
    const newline_after_paren =
        "export function wrap(\n" ++
        "  a: number, b: number) {\n" ++
        "  return a + b;\n" ++
        "}\n";
    const base_hash = try signatureHashOf(.typescript, base);
    try std.testing.expectEqual(base_hash, try signatureHashOf(.typescript, rewrapped));
    try std.testing.expectEqual(base_hash, try signatureHashOf(.typescript, newline_after_paren));
}

test "ts metrics signature ignores header comments" {
    const base = "export function noted(a: number) {\n  return a;\n}\n";
    const commented = "export function noted(a: number) /* note */ {\n  return a;\n}\n";
    const multiline = "export function noted(\n  // keep\n  a: number,\n) {\n  return a;\n}\n";
    const base_hash = try signatureHashOf(.typescript, base);
    try std.testing.expectEqual(base_hash, try signatureHashOf(.typescript, commented));
    try std.testing.expectEqual(base_hash, try signatureHashOf(.typescript, multiline));
}

test "ts metrics signature changes only for real header edits" {
    const base = "export function wrap(a: number, b: number) {\n  return a + b;\n}\n";
    const renamed = "export function wrap(a: number, count: number) {\n  return a + count;\n}\n";
    const base_hash = try signatureHashOf(.typescript, base);
    try std.testing.expect(base_hash != try signatureHashOf(.typescript, renamed));
    try std.testing.expect(base_hash !=
        try signatureHashOf(.typescript, "export function wrap(a: number) {\n  return a;\n}\n"));
    try std.testing.expect(base_hash !=
        try signatureHashOf(
            .typescript,
            "export function wrap(a: string, b: number) {\n  return a;\n}\n",
        ));
}

test "ts metrics reformatting does not flag signatureChanged" {
    const allocator = std.testing.allocator;
    const base =
        "export function wrap(a: number, b: number) {\n" ++
        "  return a + b;\n" ++
        "}\n";
    const rewrapped =
        "export function wrap(\n" ++
        "  a: number,\n" ++
        "  /* note */\n" ++
        "  b: number,\n" ++
        ") {\n" ++
        "  return a + b;\n" ++
        "}\n";
    const before = try ts_metrics.extractFunctionsAlloc(allocator, .typescript, base);
    defer ts_metrics.freeFunctions(allocator, before);
    const after = try ts_metrics.extractFunctionsAlloc(allocator, .typescript, rewrapped);
    defer ts_metrics.freeFunctions(allocator, after);
    const deltas = try ts_metrics.diffFunctionsAlloc(allocator, before, after, &.{});
    defer ts_metrics.freeDeltas(allocator, deltas);
    try std.testing.expectEqual(@as(usize, 1), deltas.len);
    try std.testing.expect(!deltas[0].signatureChanged);
    try std.testing.expectEqual(@as(u32, 2), deltas[0].paramCountBefore);
    try std.testing.expectEqual(@as(u32, 2), deltas[0].paramCountAfter);
}

test "ts metrics treats decorators as part of the method" {
    const allocator = std.testing.allocator;
    const decorated =
        "class Svc {\n" ++
        "  @dec()\n" ++
        "  @other(1)\n" ++
        "  run(a: number) {\n" ++
        "    return a;\n" ++
        "  }\n" ++
        "}\n";
    const spaced =
        "class Svc {\n" ++
        "  @dec( )\n" ++
        "  @other( 1 ) run(a: number) {\n" ++
        "    return a;\n" ++
        "  }\n" ++
        "}\n";
    const bare =
        "class Svc {\n" ++
        "  run(a: number) {\n" ++
        "    return a;\n" ++
        "  }\n" ++
        "}\n";
    const base = try ts_metrics.extractFunctionsAlloc(allocator, .typescript, decorated);
    defer ts_metrics.freeFunctions(allocator, base);
    try std.testing.expectEqual(@as(usize, 1), base.len);
    try std.testing.expectEqual(@as(u32, 2), base[0].startLine);
    try std.testing.expectEqual(@as(u32, 6), base[0].endLine);
    try std.testing.expectEqual(@as(u32, 5), base[0].lineCount);
    const spaced_records = try ts_metrics.extractFunctionsAlloc(allocator, .typescript, spaced);
    defer ts_metrics.freeFunctions(allocator, spaced_records);
    try std.testing.expectEqual(base[0].signatureHash, spaced_records[0].signatureHash);
    const bare_records = try ts_metrics.extractFunctionsAlloc(allocator, .typescript, bare);
    defer ts_metrics.freeFunctions(allocator, bare_records);
    try std.testing.expect(base[0].signatureHash != bare_records[0].signatureHash);
    try std.testing.expect(bare_records[0].lineCount < base[0].lineCount);
    const deltas = try ts_metrics.diffFunctionsAlloc(allocator, bare_records, base, &.{});
    defer ts_metrics.freeDeltas(allocator, deltas);
    try std.testing.expectEqual(@as(usize, 1), deltas.len);
    try std.testing.expect(deltas[0].signatureChanged);
}

test "ts metrics matches inserted overloads by signature identity" {
    const allocator = std.testing.allocator;
    const base =
        \\class Sample {
        \\    public int over(int a) {
        \\        return a;
        \\    }
        \\    public int over(String b) {
        \\        if (b == null) {
        \\            return 0;
        \\        }
        \\        return 1;
        \\    }
        \\}
        \\
    ;
    const inserted =
        \\class Sample {
        \\    public int over(long a) {
        \\        return a;
        \\    }
        \\    public int over(int a) {
        \\        return a;
        \\    }
        \\    public int over(String b) {
        \\        if (b == null) {
        \\            return 0;
        \\        }
        \\        if (b.isEmpty()) {
        \\            return 2;
        \\        }
        \\        return 1;
        \\    }
        \\}
        \\
    ;
    const before = try ts_metrics.extractFunctionsAlloc(allocator, .java, base);
    defer ts_metrics.freeFunctions(allocator, before);
    const after = try ts_metrics.extractFunctionsAlloc(allocator, .java, inserted);
    defer ts_metrics.freeFunctions(allocator, after);
    try std.testing.expectEqual(@as(usize, 2), before.len);
    try std.testing.expectEqual(@as(usize, 3), after.len);
    const deltas = try ts_metrics.diffFunctionsAlloc(allocator, before, after, &.{});
    defer ts_metrics.freeDeltas(allocator, deltas);
    try std.testing.expectEqual(@as(usize, 2), deltas.len);
    try std.testing.expectEqual(@as(u32, 0), deltas[0].cyclomaticBefore);
    try std.testing.expectEqual(@as(u32, 1), deltas[0].cyclomaticAfter);
    try std.testing.expectEqual(@as(u32, 0), deltas[0].paramCountBefore);
    try std.testing.expectEqual(@as(u32, 1), deltas[0].paramCountAfter);
    try std.testing.expect(!deltas[0].signatureChanged);
    try std.testing.expectEqual(@as(u32, 2), deltas[1].cyclomaticBefore);
    try std.testing.expectEqual(@as(u32, 3), deltas[1].cyclomaticAfter);
    try std.testing.expectEqual(@as(u32, 6), deltas[1].lineCountBefore);
    try std.testing.expectEqual(@as(u32, 9), deltas[1].lineCountAfter);
    try std.testing.expect(!deltas[1].signatureChanged);
}

test "ts metrics matches reordered and removed overloads by signature identity" {
    const allocator = std.testing.allocator;
    const base =
        \\class Sample {
        \\    public int over(int a) {
        \\        return a;
        \\    }
        \\    public int over(String b) {
        \\        return 1;
        \\    }
        \\}
        \\
    ;
    const reordered =
        \\class Sample {
        \\    public int over(String b) {
        \\        return 1;
        \\    }
        \\    public int over(int a) {
        \\        return a;
        \\    }
        \\}
        \\
    ;
    const removed =
        \\class Sample {
        \\    public int over(int a) {
        \\        return a;
        \\    }
        \\}
        \\
    ;
    const before = try ts_metrics.extractFunctionsAlloc(allocator, .java, base);
    defer ts_metrics.freeFunctions(allocator, before);
    const reordered_records = try ts_metrics.extractFunctionsAlloc(allocator, .java, reordered);
    defer ts_metrics.freeFunctions(allocator, reordered_records);
    const reordered_deltas = try ts_metrics.diffFunctionsAlloc(
        allocator,
        before,
        reordered_records,
        &.{},
    );
    defer ts_metrics.freeDeltas(allocator, reordered_deltas);
    try std.testing.expectEqual(@as(usize, 0), reordered_deltas.len);
    const removed_records = try ts_metrics.extractFunctionsAlloc(allocator, .java, removed);
    defer ts_metrics.freeFunctions(allocator, removed_records);
    const removed_deltas = try ts_metrics.diffFunctionsAlloc(
        allocator,
        before,
        removed_records,
        &.{},
    );
    defer ts_metrics.freeDeltas(allocator, removed_deltas);
    try std.testing.expectEqual(@as(usize, 0), removed_deltas.len);
}

test "ts metrics keeps baselines when an overload is inserted and another retyped" {
    const allocator = std.testing.allocator;
    const base =
        \\class S {
        \\    public int over(int a, int b) {
        \\        return 1;
        \\    }
        \\    public int over(String s) {
        \\        return 2;
        \\    }
        \\}
        \\
    ;
    const head =
        \\class S {
        \\    public int over(long a, int b) {
        \\        return 1;
        \\    }
        \\    public int over(int a, int b, int c) {
        \\        return 3;
        \\    }
        \\    public int over(String s) {
        \\        return 2;
        \\    }
        \\}
        \\
    ;
    const before = try ts_metrics.extractFunctionsAlloc(allocator, .java, base);
    defer ts_metrics.freeFunctions(allocator, before);
    const after = try ts_metrics.extractFunctionsAlloc(allocator, .java, head);
    defer ts_metrics.freeFunctions(allocator, after);
    const deltas = try ts_metrics.diffFunctionsAlloc(allocator, before, after, &.{});
    defer ts_metrics.freeDeltas(allocator, deltas);
    try std.testing.expectEqual(@as(usize, 2), deltas.len);
    try std.testing.expectEqual(@as(u32, 2), deltas[0].startLine);
    try std.testing.expectEqual(@as(u32, 1), deltas[0].cyclomaticBefore);
    try std.testing.expectEqual(@as(u32, 3), deltas[0].lineCountBefore);
    try std.testing.expectEqual(@as(u32, 2), deltas[0].paramCountBefore);
    try std.testing.expectEqual(@as(u32, 2), deltas[0].paramCountAfter);
    try std.testing.expect(deltas[0].signatureChanged);
    try std.testing.expect(deltas[0].isPublicBefore);
    try std.testing.expectEqual(@as(u32, 5), deltas[1].startLine);
    try std.testing.expectEqual(@as(u32, 0), deltas[1].cyclomaticBefore);
    try std.testing.expectEqual(@as(u32, 0), deltas[1].paramCountBefore);
    try std.testing.expectEqual(@as(u32, 3), deltas[1].paramCountAfter);
    try std.testing.expect(!deltas[1].signatureChanged);
    var signals = try scorer.scoreAndPromote(allocator, .{ .files = &.{.{
        .path = "S.java",
        .additions = 4,
        .deletions = 1,
        .functions = deltas,
    }} }, .{});
    defer signals.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), countItems(&signals, .api_change));
    for (signals.items) |item| {
        if (item.category != .api_change) continue;
        try std.testing.expectEqual(@as(u32, 2), item.anchor.?.startLine);
    }
}

test "ts metrics keeps the baseline of a generic retype beside an arity insert" {
    const allocator = std.testing.allocator;
    const base =
        \\class Over {
        \\    public int over(int a, int b) {
        \\        return 1;
        \\    }
        \\    public int over(String s) {
        \\        return 2;
        \\    }
        \\}
        \\
    ;
    const head =
        \\class Over {
        \\    public int over(java.util.List<String> a, int b) {
        \\        return 1;
        \\    }
        \\    public int over(int a, int b, int c) {
        \\        return 3;
        \\    }
        \\    public int over(String s) {
        \\        return 2;
        \\    }
        \\}
        \\
    ;
    const before = try ts_metrics.extractFunctionsAlloc(allocator, .java, base);
    defer ts_metrics.freeFunctions(allocator, before);
    const after = try ts_metrics.extractFunctionsAlloc(allocator, .java, head);
    defer ts_metrics.freeFunctions(allocator, after);
    try std.testing.expectEqual(@as(usize, 2), before.len);
    try std.testing.expectEqual(@as(usize, 3), after.len);
    const deltas = try ts_metrics.diffFunctionsAlloc(allocator, before, after, &.{});
    defer ts_metrics.freeDeltas(allocator, deltas);
    try std.testing.expectEqual(@as(usize, 2), deltas.len);
    try std.testing.expectEqualStrings("Over.over", deltas[0].name);
    try std.testing.expectEqual(@as(u32, 2), deltas[0].startLine);
    try std.testing.expectEqual(@as(u32, 4), deltas[0].endLine);
    try std.testing.expectEqual(@as(u32, 1), deltas[0].cyclomaticBefore);
    try std.testing.expectEqual(@as(u32, 1), deltas[0].cyclomaticAfter);
    try std.testing.expectEqual(@as(u32, 3), deltas[0].lineCountBefore);
    try std.testing.expectEqual(@as(u32, 3), deltas[0].lineCountAfter);
    try std.testing.expectEqual(@as(u32, 2), deltas[0].paramCountBefore);
    try std.testing.expectEqual(@as(u32, 2), deltas[0].paramCountAfter);
    try std.testing.expect(deltas[0].signatureChanged);
    try std.testing.expect(deltas[0].isPublicBefore);
    try std.testing.expect(deltas[0].isPublic);
    try std.testing.expectEqual(@as(u32, 5), deltas[1].startLine);
    try std.testing.expectEqual(@as(u32, 7), deltas[1].endLine);
    try std.testing.expectEqual(@as(u32, 0), deltas[1].cyclomaticBefore);
    try std.testing.expectEqual(@as(u32, 1), deltas[1].cyclomaticAfter);
    try std.testing.expectEqual(@as(u32, 0), deltas[1].lineCountBefore);
    try std.testing.expectEqual(@as(u32, 3), deltas[1].lineCountAfter);
    try std.testing.expectEqual(@as(u32, 0), deltas[1].paramCountBefore);
    try std.testing.expectEqual(@as(u32, 3), deltas[1].paramCountAfter);
    try std.testing.expect(!deltas[1].signatureChanged);
    try std.testing.expect(!deltas[1].isPublicBefore);
    var signals = try scorer.scoreAndPromote(allocator, .{ .files = &.{.{
        .path = "Over.java",
        .additions = 4,
        .deletions = 1,
        .functions = deltas,
    }} }, .{});
    defer signals.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), countItems(&signals, .api_change));
    for (signals.items) |item| {
        if (item.category != .api_change) continue;
        try std.testing.expectEqualStrings("Over.java", item.anchor.?.file);
        try std.testing.expectEqual(@as(u32, 2), item.anchor.?.startLine);
    }
}

test "ts metrics matches sixty overloads with an insert and a retype" {
    const allocator = std.testing.allocator;
    const overload_count: usize = 60;
    const retyped: usize = 30;
    var base: std.ArrayList(u8) = .empty;
    defer base.deinit(allocator);
    var head: std.ArrayList(u8) = .empty;
    defer head.deinit(allocator);
    try base.appendSlice(allocator, "class S {\n");
    try head.appendSlice(allocator, "class S {\n");
    const inserted = "    public int over(long z) {\n        return 0;\n    }\n";
    try head.appendSlice(allocator, inserted);
    var buffer: [160]u8 = undefined;
    for (0..overload_count) |index| {
        const base_text = try std.fmt.bufPrint(
            &buffer,
            "    public int over(int a{d}) {{\n        return {d};\n    }}\n",
            .{ index, index },
        );
        try base.appendSlice(allocator, base_text);
        const after_type = if (index == retyped) "long" else "int";
        const head_text = try std.fmt.bufPrint(
            &buffer,
            "    public int over({s} a{d}) {{\n        return {d};\n    }}\n",
            .{ after_type, index, index },
        );
        try head.appendSlice(allocator, head_text);
    }
    try base.appendSlice(allocator, "}\n");
    try head.appendSlice(allocator, "}\n");
    const before = try ts_metrics.extractFunctionsAlloc(allocator, .java, base.items);
    defer ts_metrics.freeFunctions(allocator, before);
    const after = try ts_metrics.extractFunctionsAlloc(allocator, .java, head.items);
    defer ts_metrics.freeFunctions(allocator, after);
    try std.testing.expectEqual(overload_count, before.len);
    try std.testing.expectEqual(overload_count + 1, after.len);
    const deltas = try ts_metrics.diffFunctionsAlloc(allocator, before, after, &.{});
    defer ts_metrics.freeDeltas(allocator, deltas);
    try std.testing.expectEqual(@as(usize, 2), deltas.len);
    try std.testing.expectEqualStrings("S.over", deltas[0].name);
    try std.testing.expectEqual(@as(u32, 2), deltas[0].startLine);
    try std.testing.expectEqual(@as(u32, 0), deltas[0].cyclomaticBefore);
    try std.testing.expectEqual(@as(u32, 0), deltas[0].paramCountBefore);
    try std.testing.expect(!deltas[0].signatureChanged);
    try std.testing.expectEqual(@as(u32, 5 + retyped * 3), deltas[1].startLine);
    try std.testing.expectEqual(@as(u32, 1), deltas[1].cyclomaticBefore);
    try std.testing.expectEqual(@as(u32, 1), deltas[1].paramCountBefore);
    try std.testing.expectEqual(@as(u32, 1), deltas[1].paramCountAfter);
    try std.testing.expect(deltas[1].signatureChanged);
    var signals = try scorer.scoreAndPromote(allocator, .{ .files = &.{.{
        .path = "S.java",
        .additions = 4,
        .deletions = 1,
        .functions = deltas,
    }} }, .{});
    defer signals.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), countItems(&signals, .api_change));
}

test "ts metrics matches sixty overloads with an arity insert and a generic retype" {
    const allocator = std.testing.allocator;
    const overload_count: usize = 60;
    const retyped: usize = 30;
    var base: std.ArrayList(u8) = .empty;
    defer base.deinit(allocator);
    var head: std.ArrayList(u8) = .empty;
    defer head.deinit(allocator);
    try base.appendSlice(allocator, "class S {\n");
    try head.appendSlice(allocator, "class S {\n");
    const inserted = "    public int over(int z, int w) {\n        return 0;\n    }\n";
    try head.appendSlice(allocator, inserted);
    var buffer: [192]u8 = undefined;
    for (0..overload_count) |index| {
        const base_text = try std.fmt.bufPrint(
            &buffer,
            "    public int over(int a{d}) {{\n        return {d};\n    }}\n",
            .{ index, index },
        );
        try base.appendSlice(allocator, base_text);
        const after_type = if (index == retyped) "java.util.List<String>" else "int";
        const head_text = try std.fmt.bufPrint(
            &buffer,
            "    public int over({s} a{d}) {{\n        return {d};\n    }}\n",
            .{ after_type, index, index },
        );
        try head.appendSlice(allocator, head_text);
    }
    try base.appendSlice(allocator, "}\n");
    try head.appendSlice(allocator, "}\n");
    const before = try ts_metrics.extractFunctionsAlloc(allocator, .java, base.items);
    defer ts_metrics.freeFunctions(allocator, before);
    const after = try ts_metrics.extractFunctionsAlloc(allocator, .java, head.items);
    defer ts_metrics.freeFunctions(allocator, after);
    try std.testing.expectEqual(overload_count, before.len);
    try std.testing.expectEqual(overload_count + 1, after.len);
    const deltas = try ts_metrics.diffFunctionsAlloc(allocator, before, after, &.{});
    defer ts_metrics.freeDeltas(allocator, deltas);
    try std.testing.expectEqual(@as(usize, 2), deltas.len);
    try std.testing.expectEqualStrings("S.over", deltas[0].name);
    try std.testing.expectEqual(@as(u32, 2), deltas[0].startLine);
    try std.testing.expectEqual(@as(u32, 0), deltas[0].cyclomaticBefore);
    try std.testing.expectEqual(@as(u32, 1), deltas[0].cyclomaticAfter);
    try std.testing.expectEqual(@as(u32, 0), deltas[0].lineCountBefore);
    try std.testing.expectEqual(@as(u32, 3), deltas[0].lineCountAfter);
    try std.testing.expectEqual(@as(u32, 0), deltas[0].paramCountBefore);
    try std.testing.expectEqual(@as(u32, 2), deltas[0].paramCountAfter);
    try std.testing.expect(!deltas[0].signatureChanged);
    const retyped_line: u32 = 5 + retyped * 3;
    try std.testing.expectEqual(retyped_line, deltas[1].startLine);
    try std.testing.expectEqual(@as(u32, 1), deltas[1].cyclomaticBefore);
    try std.testing.expectEqual(@as(u32, 1), deltas[1].cyclomaticAfter);
    try std.testing.expectEqual(@as(u32, 3), deltas[1].lineCountBefore);
    try std.testing.expectEqual(@as(u32, 3), deltas[1].lineCountAfter);
    try std.testing.expectEqual(@as(u32, 1), deltas[1].paramCountBefore);
    try std.testing.expectEqual(@as(u32, 1), deltas[1].paramCountAfter);
    try std.testing.expect(deltas[1].signatureChanged);
    try std.testing.expect(deltas[1].isPublicBefore);
    var signals = try scorer.scoreAndPromote(allocator, .{ .files = &.{.{
        .path = "S.java",
        .additions = 7,
        .deletions = 1,
        .functions = deltas,
    }} }, .{});
    defer signals.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), countItems(&signals, .api_change));
    for (signals.items) |item| {
        if (item.category != .api_change) continue;
        try std.testing.expectEqual(retyped_line, item.anchor.?.startLine);
    }
}

test "ts metrics extracts typescript overload signatures" {
    const source =
        \\export function over(a: string): void;
        \\export function over(a: number): void;
        \\export function over(a: any) {
        \\  return a;
        \\}
        \\
    ;
    try expectFunctions(.typescript, source, &.{
        .{
            .name = "over",
            .startLine = 1,
            .endLine = 1,
            .cyclomatic = 1,
            .maxNesting = 0,
            .lineCount = 1,
            .paramCount = 1,
            .isPublic = true,
            .emptyCatchCount = 0,
        },
        .{
            .name = "over",
            .startLine = 2,
            .endLine = 2,
            .cyclomatic = 1,
            .maxNesting = 0,
            .lineCount = 1,
            .paramCount = 1,
            .isPublic = true,
            .emptyCatchCount = 0,
        },
        .{
            .name = "over",
            .startLine = 3,
            .endLine = 5,
            .cyclomatic = 1,
            .maxNesting = 0,
            .lineCount = 3,
            .paramCount = 1,
            .isPublic = true,
            .emptyCatchCount = 0,
        },
    });
}

test "ts metrics flattens java else if chains and keeps outer scope names" {
    const chained =
        \\class Nested {
        \\    int chain(int a) {
        \\        if (a > 0) {
        \\            return 1;
        \\        } else if (a < 0) {
        \\            return 2;
        \\        } else if (a == 0) {
        \\            return 3;
        \\        }
        \\        return 0;
        \\    }
        \\    class Inner {
        \\        void go(int a) {
        \\            if (a > 0) {
        \\                if (a > 1) {
        \\                    return;
        \\                }
        \\            }
        \\        }
        \\    }
        \\}
        \\
    ;
    const allocator = std.testing.allocator;
    const records = try ts_metrics.extractFunctionsAlloc(allocator, .java, chained);
    defer ts_metrics.freeFunctions(allocator, records);
    try std.testing.expectEqual(@as(usize, 2), records.len);
    try std.testing.expectEqualStrings("Nested.chain", records[0].name);
    try std.testing.expectEqual(@as(u32, 4), records[0].cyclomatic);
    try std.testing.expectEqual(@as(u32, 1), records[0].maxNesting);
    try std.testing.expectEqualStrings("Nested.Inner.go", records[1].name);
    try std.testing.expectEqual(@as(u32, 3), records[1].cyclomatic);
    try std.testing.expectEqual(@as(u32, 2), records[1].maxNesting);
}

test "ts metrics clears changed lines across deleted file boundaries" {
    const allocator = std.testing.allocator;
    const patch =
        "diff --git a/src/deleted.ts b/src/deleted.ts\n" ++
        "deleted file mode 100644\n" ++
        "--- a/src/deleted.ts\n" ++
        "+++ /dev/null\n" ++
        "@@ -10,2 +9,0 @@\n" ++
        "-old\n" ++
        "-gone\n" ++
        "diff --git a/src/keep.ts b/src/keep.ts\n" ++
        "--- a/src/keep.ts\n" ++
        "+++ b/src/keep.ts\n" ++
        "@@ -2,1 +2,2 @@\n" ++
        "+add\n";
    const files = try ts_metrics.parseChangedLinesAlloc(allocator, patch);
    defer ts_metrics.freeChangedLines(allocator, files);
    try std.testing.expectEqual(@as(usize, 1), files.len);
    try std.testing.expectEqualStrings("src/keep.ts", files[0].path);
    try std.testing.expectEqualSlices(u32, &.{2}, files[0].lines);
}

test "ts metrics pins layer a empty catch kinds" {
    try std.testing.expect(scorer.isAstEmptyCatchKind("empty_catch"));
    try std.testing.expect(scorer.isAstEmptyCatchKind("empty-catch"));
    try std.testing.expect(!scorer.isAstEmptyCatchKind("todo"));
}

test "ts metrics anchors empty catch deltas at the catch line" {
    const allocator = std.testing.allocator;
    const base =
        "export function swallow(a: number) {\n" ++
        "  return work(a);\n" ++
        "}\n";
    const after =
        "export function swallow(a: number) {\n" ++
        "  try {\n" ++
        "    return work(a);\n" ++
        "  } catch (error) {\n" ++
        "  }\n" ++
        "}\n";
    const before = try ts_metrics.extractFunctionsAlloc(allocator, .typescript, base);
    defer ts_metrics.freeFunctions(allocator, before);
    const after_records = try ts_metrics.extractFunctionsAlloc(allocator, .typescript, after);
    defer ts_metrics.freeFunctions(allocator, after_records);
    try std.testing.expectEqual(@as(u32, 4), after_records[0].firstEmptyCatchLine);
    const deltas = try ts_metrics.diffFunctionsAlloc(allocator, before, after_records, &.{});
    defer ts_metrics.freeDeltas(allocator, deltas);
    try std.testing.expectEqual(@as(usize, 1), deltas.len);
    try std.testing.expectEqual(@as(u32, 1), deltas[0].emptyCatchAdded);
    try std.testing.expectEqual(@as(u32, 4), deltas[0].emptyCatchLine);
}

fn patchProbe(allocator: std.mem.Allocator) !void {
    const files = try ts_metrics.parseChangedLinesAlloc(allocator, patch_fixture);
    defer ts_metrics.freeChangedLines(allocator, files);
    try std.testing.expect(files.len > 0);
}

fn overloadDiffProbe(
    allocator: std.mem.Allocator,
    before: []const ts_metrics.FunctionRecord,
    after: []const ts_metrics.FunctionRecord,
) !void {
    const deltas = try ts_metrics.diffFunctionsAlloc(allocator, before, after, &.{});
    defer ts_metrics.freeDeltas(allocator, deltas);
    try std.testing.expectEqual(@as(usize, 2), deltas.len);
}

test "ts metrics diff releases every allocation at each failure index" {
    const allocator = std.testing.allocator;
    const base =
        "class S {\n" ++
        "    public int over(int a) {\n" ++
        "        return 1;\n" ++
        "    }\n" ++
        "}\n";
    const head =
        "class S {\n" ++
        "    public int over(long a) {\n" ++
        "        return 1;\n" ++
        "    }\n" ++
        "    public int over(int a, int b) {\n" ++
        "        return 2;\n" ++
        "    }\n" ++
        "}\n";
    const before = try ts_metrics.extractFunctionsAlloc(allocator, .java, base);
    defer ts_metrics.freeFunctions(allocator, before);
    const after = try ts_metrics.extractFunctionsAlloc(allocator, .java, head);
    defer ts_metrics.freeFunctions(allocator, after);
    try std.testing.checkAllAllocationFailures(allocator, overloadDiffProbe, .{ before, after });
}

fn analyzeProbe(allocator: std.mem.Allocator, root: []const u8) !void {
    const files = try ts_metrics.analyzeFilesAlloc(allocator, std.testing.io, .{
        .repo_root = root,
        .checkout_root = root,
        .base_sha = base_sha,
        .files = &.{.{ .path = "added.js", .status = .added }},
    });
    defer ts_metrics.freeFileFunctions(allocator, files);
    try std.testing.expectEqual(@as(usize, 1), files.len);
    try std.testing.expectEqual(@as(usize, 1), files[0].functions.len);
}

test "ts metrics patch parser releases every allocation at each failure index" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, patchProbe, .{});
}

test "ts metrics analyze releases every allocation at each failure index" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(std.testing.allocator, tmp);
    defer std.testing.allocator.free(root);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "added.js",
        .data = "function added(a) {\n  return a;\n}\n",
    });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, analyzeProbe, .{root});
}

test "ts metrics analyze releases base blob deltas at each failure index" {
    const backing = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRoot(backing, tmp);
    defer backing.free(root);
    const head_source = "export function run(a: number) {\n" ++
        "  if (a > 0) {\n    return 1;\n  }\n  return 0;\n}\n";
    const base_source = "export function run(a: number) {\n  return a;\n}\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "service.ts", .data = head_source });
    const response = try std.fmt.allocPrint(
        backing,
        "{s} blob {d}\n{s}\n",
        .{ base_sha, base_source.len, base_source },
    );
    defer backing.free(response);
    var fail_index: usize = 0;
    while (fail_index < 512) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(backing, .{ .fail_index = fail_index });
        const allocator = failing.allocator();
        var counter = BatchCounter{ .response = response };
        const files = ts_metrics.analyzeFilesAlloc(allocator, std.testing.io, .{
            .repo_root = root,
            .checkout_root = root,
            .base_sha = base_sha,
            .files = &.{.{ .path = "service.ts", .status = .modified }},
            .batch_runner = counter.runner(),
        }) catch |err| {
            if (err == error.OutOfMemory) {
                try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
                continue;
            }
            return err;
        };
        try std.testing.expectEqual(@as(usize, 1), files.len);
        ts_metrics.freeFileFunctions(allocator, files);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (!failing.has_induced_failure) break;
    }
}
