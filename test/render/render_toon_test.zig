const std = @import("std");
const subject = @import("../../src/render/render_toon.zig");
const MAX_DEPTH = subject.MAX_DEPTH;
const RenderError = subject.RenderError;
const isValidUnquotedKey = subject.isValidUnquotedKey;
const needsQuoting = subject.needsQuoting;
const renderJson = subject.renderJson;
const renderPlanToon = subject.renderPlanToon;

test "validates unquoted and quoted keys per TOON §7.3" {
    try std.testing.expect(isValidUnquotedKey("normal_key"));
    try std.testing.expect(isValidUnquotedKey("key.value"));
    try std.testing.expect(isValidUnquotedKey("_private"));
    try std.testing.expect(isValidUnquotedKey("KeyName"));
    try std.testing.expect(isValidUnquotedKey("key."));

    try std.testing.expect(!isValidUnquotedKey(""));
    try std.testing.expect(!isValidUnquotedKey("123"));
    try std.testing.expect(!isValidUnquotedKey("key-value"));
    try std.testing.expect(!isValidUnquotedKey("key value"));
    try std.testing.expect(!isValidUnquotedKey(".key"));
    try std.testing.expect(!isValidUnquotedKey("café"));

    const allocator = std.testing.allocator;
    const output = try renderJson(allocator, "{\"café\":1,\"key-value\":2,\"\":3,\"123\":4}");
    defer allocator.free(output);

    try std.testing.expectEqualStrings(
        "\"café\": 1\n\"key-value\": 2\n\"\": 3\n\"123\": 4",
        output,
    );
}

test "quotes and escapes strings per TOON §7.1 and §7.2" {
    try std.testing.expect(needsQuoting(""));
    try std.testing.expect(needsQuoting("true"));
    try std.testing.expect(needsQuoting("false"));
    try std.testing.expect(needsQuoting("null"));
    try std.testing.expect(needsQuoting("123"));
    try std.testing.expect(needsQuoting("+1"));
    try std.testing.expect(needsQuoting("05"));
    try std.testing.expect(needsQuoting("1e-3"));
    try std.testing.expect(needsQuoting("key:value"));
    try std.testing.expect(needsQuoting("hello[world]"));
    try std.testing.expect(needsQuoting("a,b"));
    try std.testing.expect(needsQuoting(" hello"));
    try std.testing.expect(needsQuoting("hello "));
    try std.testing.expect(needsQuoting("\thello"));
    try std.testing.expect(needsQuoting("#"));
    try std.testing.expect(needsQuoting("#hello"));
    try std.testing.expect(needsQuoting("-"));
    try std.testing.expect(needsQuoting("-dash"));
    try std.testing.expect(needsQuoting("a\u{0004}b"));
    try std.testing.expect(!needsQuoting("hello"));
    try std.testing.expect(!needsQuoting("hello world"));
    try std.testing.expect(!needsQuoting("café"));

    const allocator = std.testing.allocator;
    const output = try renderJson(
        allocator,
        "{\"empty\":\"\",\"keyword\":\"true\",\"numeric\":\"123\",\"plus\":\"+1\"," ++
            "\"leadingZero\":\"05\",\"exponent\":\"1e-3\",\"comma\":\"a,b\"," ++
            "\"colon\":\"key:value\",\"bracket\":\"hello[world]\",\"dash\":\"-dash\"," ++
            "\"hash\":\"#hello\",\"leadingSpace\":\" hello\",\"trailingSpace\":\"hello \"," ++
            "\"plain\":\"hello world\",\"cafe\":\"café\"," ++
            "\"escaped\":\"say \\\"hi\\\"\\nline\\tend\",\"control\":\"a\\u0004b\"}",
    );
    defer allocator.free(output);

    try std.testing.expectEqualStrings(
        "empty: \"\"\n" ++
            "keyword: \"true\"\n" ++
            "numeric: \"123\"\n" ++
            "plus: \"+1\"\n" ++
            "leadingZero: \"05\"\n" ++
            "exponent: \"1e-3\"\n" ++
            "comma: \"a,b\"\n" ++
            "colon: \"key:value\"\n" ++
            "bracket: \"hello[world]\"\n" ++
            "dash: \"-dash\"\n" ++
            "hash: \"#hello\"\n" ++
            "leadingSpace: \" hello\"\n" ++
            "trailingSpace: \"hello \"\n" ++
            "plain: hello world\n" ++
            "cafe: café\n" ++
            "escaped: \"say \\\"hi\\\"\\nline\\tend\"\n" ++
            "control: \"a\\u0004b\"",
        output,
    );
}

test "formats canonical numbers without exponents or trailing zeros" {
    const allocator = std.testing.allocator;

    var object: std.json.ObjectMap = .empty;
    defer object.deinit(allocator);
    try object.put(allocator, "integer", .{ .integer = 42 });
    try object.put(allocator, "negative", .{ .integer = -123 });
    try object.put(allocator, "negativeZero", .{ .float = -0.0 });
    try object.put(allocator, "rounded", .{ .float = 1.5 });
    try object.put(allocator, "million", .{ .float = 1e6 });
    try object.put(allocator, "micro", .{ .float = 1e-6 });
    try object.put(allocator, "nan", .{ .float = std.math.nan(f64) });
    try object.put(allocator, "infinity", .{ .float = std.math.inf(f64) });
    try object.put(allocator, "negativeInfinity", .{ .float = -std.math.inf(f64) });
    try object.put(allocator, "big", .{ .number_string = "9223372036854775808" });

    const output = try renderPlanToon(allocator, .{ .object = object });
    defer allocator.free(output);

    try std.testing.expectEqualStrings(
        "integer: 42\n" ++
            "negative: -123\n" ++
            "negativeZero: 0\n" ++
            "rounded: 1.5\n" ++
            "million: 1000000\n" ++
            "micro: 0.000001\n" ++
            "nan: null\n" ++
            "infinity: null\n" ++
            "negativeInfinity: null\n" ++
            "big: 9223372036854775808",
        output,
    );
}

test "encodes simple and nested objects and inline primitive arrays" {
    const allocator = std.testing.allocator;
    const output = try renderJson(
        allocator,
        "{\"name\":\"Alice\",\"age\":30,\"tags\":[\"a\",\"b\",\"c\"]," ++
            "\"user\":{\"name\":\"Bob\",\"roles\":[\"admin\"]},\"items\":[],\"empty\":{}}",
    );
    defer allocator.free(output);

    try std.testing.expectEqualStrings(
        "name: Alice\n" ++
            "age: 30\n" ++
            "tags[3]: a,b,c\n" ++
            "user:\n" ++
            "  name: Bob\n" ++
            "  roles[1]: admin\n" ++
            "items: []\n" ++
            "empty:",
        output,
    );

    try std.testing.expectError(
        RenderError.NotAnObject,
        renderPlanToon(allocator, .{ .integer = 1 }),
    );
}

test "encodes tabular arrays and nested field groups" {
    const allocator = std.testing.allocator;

    const users = try renderJson(
        allocator,
        "{\"users\":[{\"id\":1,\"name\":\"Alice\"},{\"id\":2,\"name\":\"Bob\"}]}",
    );
    defer allocator.free(users);
    try std.testing.expectEqualStrings(
        "users[2]{id,name}:\n  1,Alice\n  2,Bob",
        users,
    );

    const orders = try renderJson(
        allocator,
        "{\"orders\":[" ++
            "{\"id\":1,\"customer\":{\"name\":\"Ada\",\"country\":\"DK\"},\"total\":99}," ++
            "{\"id\":2,\"customer\":{\"name\":\"Bob\",\"country\":\"UK\"},\"total\":149}]}",
    );
    defer allocator.free(orders);
    try std.testing.expectEqualStrings(
        "orders[2]{id,customer{name,country},total}:\n  1,Ada,DK,99\n  2,Bob,UK,149",
        orders,
    );

    const reordered = try renderJson(
        allocator,
        "{\"users\":[{\"id\":1,\"name\":\"Alice\"},{\"name\":\"Bob\",\"id\":2}]}",
    );
    defer allocator.free(reordered);
    try std.testing.expectEqualStrings(
        "users[2]{id,name}:\n  1,Alice\n  2,Bob",
        reordered,
    );
}

test "encodes keyed tabular objects at field and root positions" {
    const allocator = std.testing.allocator;

    const servers = try renderJson(
        allocator,
        "{\"servers\":{" ++
            "\"alpha\":{\"host\":\"a.example.com\",\"port\":8080}," ++
            "\"beta\":{\"host\":\"b.example.com\",\"port\":9090}}}",
    );
    defer allocator.free(servers);
    try std.testing.expectEqualStrings(
        "servers[2:]{host,port}:\n  alpha: a.example.com,8080\n  beta: b.example.com,9090",
        servers,
    );

    const root = try renderJson(
        allocator,
        "{\"alice\":{\"age\":30,\"city\":\"Berlin\"},\"bob\":{\"age\":25,\"city\":\"Oslo\"}}",
    );
    defer allocator.free(root);
    try std.testing.expectEqualStrings(
        "[2:]{age,city}:\n  alice: 30,Berlin\n  bob: 25,Oslo",
        root,
    );
}

test "encodes list items and object list items with §10 first-field rules" {
    const allocator = std.testing.allocator;

    const mixed = try renderJson(allocator, "{\"items\":[1,[2,3],{\"a\":1}]}");
    defer allocator.free(mixed);
    try std.testing.expectEqualStrings(
        "items[3]:\n  - 1\n  - [2]: 2,3\n  - a: 1",
        mixed,
    );

    const empty_objects = try renderJson(allocator, "{\"items\":[{},{}]}");
    defer allocator.free(empty_objects);
    try std.testing.expectEqualStrings("items[2]:\n  -\n  -", empty_objects);

    const primitive_arrays = try renderJson(allocator, "{\"matrix\":[[1,2],[3,4]]}");
    defer allocator.free(primitive_arrays);
    try std.testing.expectEqualStrings(
        "matrix[2]:\n  - [2]: 1,2\n  - [2]: 3,4",
        primitive_arrays,
    );

    const empty_inner_arrays = try renderJson(allocator, "{\"items\":[[],[]]}");
    defer allocator.free(empty_inner_arrays);
    try std.testing.expectEqualStrings(
        "items[2]:\n  - [0]:\n  - [0]:",
        empty_inner_arrays,
    );

    const siblings = try renderJson(
        allocator,
        "{\"items\":[{\"name\":\"a\",\"tags\":[\"x\",\"y\"],\"meta\":{\"k\":1},\"rest\":true}," ++
            "{\"name\":\"b\"}]}",
    );
    defer allocator.free(siblings);
    try std.testing.expectEqualStrings(
        "items[2]:\n" ++
            "  - name: a\n" ++
            "    tags[2]: x,y\n" ++
            "    meta:\n" ++
            "      k: 1\n" ++
            "    rest: true\n" ++
            "  - name: b",
        siblings,
    );

    const nested_array = try renderJson(
        allocator,
        "{\"items\":[{\"rows\":[[1,2],[3,4]],\"x\":1}]}",
    );
    defer allocator.free(nested_array);
    try std.testing.expectEqualStrings(
        "items[1]:\n" ++
            "  - rows[2]:\n" ++
            "      - [2]: 1,2\n" ++
            "      - [2]: 3,4\n" ++
            "    x: 1",
        nested_array,
    );

    const tabular_first = try renderJson(
        allocator,
        "{\"items\":[{\"users\":[" ++
            "{\"id\":1,\"name\":\"A\"}," ++
            "{\"id\":2,\"name\":\"B\"}]," ++
            "\"note\":\"n\"}]}",
    );
    defer allocator.free(tabular_first);
    try std.testing.expectEqualStrings(
        "items[1]:\n" ++
            "  - users[2]{id,name}:\n" ++
            "      1,A\n" ++
            "      2,B\n" ++
            "    note: n",
        tabular_first,
    );

    const keyed_first = try renderJson(
        allocator,
        "{\"items\":[{\"servers\":{\"a\":{\"host\":\"h\",\"port\":1}," ++
            "\"b\":{\"host\":\"i\",\"port\":2}},\"note\":\"n\"}," ++
            "{\"other\":1}]}",
    );
    defer allocator.free(keyed_first);
    try std.testing.expectEqualStrings(
        "items[2]:\n" ++
            "  - servers[2:]{host,port}:\n" ++
            "      a: h,1\n" ++
            "      b: i,2\n" ++
            "    note: n\n" ++
            "  - other: 1",
        keyed_first,
    );
}

test "enforces max nesting depth" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var value: std.json.Value = .{ .integer = 1 };
    for (0..MAX_DEPTH + 2) |_| {
        var object: std.json.ObjectMap = .empty;
        try object.put(allocator, "n", value);
        value = .{ .object = object };
    }

    try std.testing.expectError(
        RenderError.MaxDepthExceeded,
        renderPlanToon(std.testing.allocator, value),
    );
}
