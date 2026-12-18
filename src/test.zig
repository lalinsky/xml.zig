const std = @import("std");
const xml = @import("xml.zig");
const compat = @import("compat.zig");
const testing = std.testing;

fn expectEncodes(value: anytype, expected: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try xml.encode(value, &w);
    try testing.expectEqualStrings(expected, w.buffered());
}

fn expectElement(comptime name: []const u8, value: anytype, expected: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try xml.encodeElement(name, value, &w, .{});
    try testing.expectEqualStrings(expected, w.buffered());
}

// ------------------------------------------------------------------ scalars

test "scalars as elements" {
    try expectElement("n", @as(u8, 7), "<n>7</n>");
    try expectElement("n", @as(i64, -9223372036854775808), "<n>-9223372036854775808</n>");
    try expectElement("n", @as(u64, 18446744073709551615), "<n>18446744073709551615</n>");
    try expectElement("n", @as(u128, 340282366920938463463374607431768211455), "<n>340282366920938463463374607431768211455</n>");
    try expectElement("n", 42, "<n>42</n>");
    try expectElement("b", true, "<b>true</b>");
    try expectElement("b", false, "<b>false</b>");
    try expectElement("f", @as(f64, 1.5), "<f>1.5</f>");
    try expectElement("f", @as(f32, 0.1), "<f>0.1</f>");
    try expectElement("f", 2.5, "<f>2.5</f>");
    try expectElement("s", "hi", "<s>hi</s>");
    try expectElement("s", @as([]const u8, ""), "<s></s>");
    try expectElement("s", @as([:0]const u8, "hi"), "<s>hi</s>");
    try expectElement("s", [3]u8{ 'a', 'b', 'c' }, "<s>abc</s>");
    try expectElement("v", {}, "<v/>");
}

test "non-finite floats use the XML Schema spellings" {
    try expectElement("f", std.math.nan(f64), "<f>NaN</f>");
    try expectElement("f", std.math.inf(f64), "<f>INF</f>");
    try expectElement("f", -std.math.inf(f32), "<f>-INF</f>");
}

test "optionals at the root" {
    try expectElement("n", @as(?u8, 7), "<n>7</n>");
    try expectElement("n", @as(?u8, null), "<n/>");
}

test "enums" {
    const Color = enum { red, green };
    const Open = enum(u8) { one = 1, _ };
    const Empty = enum(u32) { _ };
    try expectElement("c", Color.green, "<c>green</c>");
    try expectElement("c", .red, "<c>red</c>");
    try expectElement("c", @as(Open, .one), "<c>one</c>");
    try expectElement("c", compat.enumFromInt(Open, 9), "<c>9</c>");
    try expectElement("c", compat.enumFromInt(Empty, 3), "<c>3</c>");
}

test "pointers are followed" {
    const S = struct { a: u8 };
    const s: S = .{ .a = 1 };
    const n: u32 = 5;
    try expectElement("n", &n, "<n>5</n>");
    try expectElement("s", &s, "<s><a>1</a></s>");
    try expectEncodes(&s, "<S><a>1</a></S>");
}

// ----------------------------------------------------------------- escaping

test "text escaping" {
    try expectElement("s", "a & b < c > d", "<s>a &amp; b &lt; c &gt; d</s>");
    try expectElement("s", "\"quotes\" and 'apostrophes'", "<s>\"quotes\" and 'apostrophes'</s>");
    try expectElement("s", "tab\tnewline\ncr\r", "<s>tab\tnewline\ncr&#13;</s>");
    try expectElement("s", "]]>", "<s>]]&gt;</s>");
    try expectElement("s", "žluťoučký kůň 🐴", "<s>žluťoučký kůň 🐴</s>");
}

test "attribute escaping" {
    const S = struct {
        a: []const u8,

        pub fn xmlField(comptime field: std.meta.FieldEnum(@This())) xml.Field {
            return switch (field) {
                .a => .{ .kind = .attribute },
            };
        }
    };
    try expectEncodes(S{ .a = "a & b < c > \"d\" 'e'" }, "<S a=\"a &amp; b &lt; c &gt; &quot;d&quot; 'e'\"/>");
    try expectEncodes(S{ .a = "tab\tnewline\ncr\r" }, "<S a=\"tab&#9;newline&#10;cr&#13;\"/>");
}

test "long strings take the vector path" {
    // Every special character at every offset relative to the 16-byte chunks,
    // checked against a byte-at-a-time reference.
    const specials = "&<>\"\t\n\r";
    var input: [70]u8 = undefined;
    for (specials) |special| {
        for (0..input.len) |pos| {
            @memset(&input, 'x');
            input[pos] = special;
            input[(pos + 17) % input.len] = special;

            inline for (.{ false, true }) |attr| {
                var expected: std.ArrayList(u8) = .empty;
                defer expected.deinit(testing.allocator);
                for (input) |c| {
                    const escaped: ?[]const u8 = switch (c) {
                        '&' => "&amp;",
                        '<' => "&lt;",
                        '>' => "&gt;",
                        '\r' => "&#13;",
                        '"' => if (attr) "&quot;" else null,
                        '\t' => if (attr) "&#9;" else null,
                        '\n' => if (attr) "&#10;" else null,
                        else => null,
                    };
                    if (escaped) |e| {
                        try expected.appendSlice(testing.allocator, e);
                    } else {
                        try expected.append(testing.allocator, c);
                    }
                }

                var buf: [512]u8 = undefined;
                var w: std.Io.Writer = .fixed(&buf);
                var encoder: xml.Encoder = .{
                    .writer = &w,
                    .state = if (attr) .attribute_value else .content,
                };
                try encoder.text(&input);
                try testing.expectEqualStrings(expected.items, w.buffered());
            }
        }
    }
}

test "control characters fail or are replaced" {
    var buf: [256]u8 = undefined;
    const inputs = [_][]const u8{
        "a\x00b",
        "a\x1fb",
        "a\x0bb",
        "long enough for the vector loop \x01 and then some more",
    };
    for (inputs) |input| {
        var w: std.Io.Writer = .fixed(&buf);
        try testing.expectError(error.InvalidCharacter, xml.encodeElement("s", input, &w, .{}));
    }

    var w: std.Io.Writer = .fixed(&buf);
    try xml.encodeElement("s", "a\x00b", &w, .{ .invalid_chars = .replace });
    try testing.expectEqualStrings("<s>a\u{FFFD}b</s>", w.buffered());
}

// ------------------------------------------------------------------ structs

test "struct fields are child elements" {
    const Message = struct {
        name: []const u8,
        age: u8,
        admin: bool,
    };
    try expectEncodes(
        Message{ .name = "John", .age = 20, .admin = false },
        "<Message><name>John</name><age>20</age><admin>false</admin></Message>",
    );
    try expectElement("msg", Message{ .name = "A&B", .age = 1, .admin = true }, "<msg><name>A&amp;B</name><age>1</age><admin>true</admin></msg>");
}

test "struct with no fields" {
    const Empty = struct {};
    try expectEncodes(Empty{}, "<Empty/>");
    try expectElement("e", Empty{}, "<e/>");
}

test "nested structs take the field's name" {
    const Inner = struct { x: u8 };
    const Outer = struct { first: Inner, second: Inner };
    try expectEncodes(
        Outer{ .first = .{ .x = 1 }, .second = .{ .x = 2 } },
        "<Outer><first><x>1</x></first><second><x>2</x></second></Outer>",
    );
}

test "null fields are left out, or written empty" {
    const Omit = struct { a: ?u8, b: ?[]const u8, c: u8 };
    try expectEncodes(Omit{ .a = null, .b = null, .c = 1 }, "<Omit><c>1</c></Omit>");
    try expectEncodes(Omit{ .a = 5, .b = "x", .c = 1 }, "<Omit><a>5</a><b>x</b><c>1</c></Omit>");

    const Keep = struct {
        a: ?u8,
        b: u8,

        pub fn xmlFormat() xml.StructOptions {
            return .{ .omit_null_fields = false };
        }
    };
    try expectEncodes(Keep{ .a = null, .b = 1 }, "<Keep><a/><b>1</b></Keep>");

    // Every content field left out at runtime leaves an empty element.
    const AllOptional = struct { a: ?u8 };
    try expectEncodes(AllOptional{ .a = null }, "<AllOptional></AllOptional>");
}

test "attributes, text and renamed fields" {
    const Link = struct {
        label: []const u8,
        href: []const u8,
        rel: ?[]const u8,
        id: u32,
        external: bool,

        pub fn xmlFormat() xml.StructOptions {
            return .{ .name = "a" };
        }

        pub fn xmlField(comptime field: std.meta.FieldEnum(@This())) xml.Field {
            return switch (field) {
                .label => .{ .kind = .text },
                .id => .{ .kind = .attribute, .name = "data-id" },
                else => .{ .kind = .attribute },
            };
        }
    };
    // Attributes come first, in field order, though `label` is declared first.
    try expectEncodes(
        Link{ .label = "Zig <3", .href = "https://ziglang.org/?a=1&b=2", .rel = null, .id = 7, .external = true },
        "<a href=\"https://ziglang.org/?a=1&amp;b=2\" data-id=\"7\" external=\"true\">Zig &lt;3</a>",
    );
    try expectEncodes(
        Link{ .label = "", .href = "/", .rel = "nofollow", .id = 0, .external = false },
        "<a href=\"/\" rel=\"nofollow\" data-id=\"0\" external=\"false\"></a>",
    );
}

test "struct with only attributes is self-closing" {
    const Point = struct {
        x: i32,
        y: i32,
        kind: enum { hot, cold },

        pub fn xmlField(comptime field: std.meta.FieldEnum(@This())) xml.Field {
            _ = field;
            return .{ .kind = .attribute };
        }
    };
    try expectEncodes(Point{ .x = -1, .y = 2, .kind = .cold }, "<Point x=\"-1\" y=\"2\" kind=\"cold\"/>");
}

test "constant attributes and namespaces" {
    const Entry = struct {
        id: u32,
        title: []const u8,

        pub fn xmlFormat() xml.StructOptions {
            return .{
                .name = "atom:entry",
                .attributes = &.{
                    .{ .name = "xmlns:atom", .value = "http://www.w3.org/2005/Atom" },
                    .{ .name = "note", .value = "a \"b\" & <c>" },
                },
            };
        }

        pub fn xmlField(comptime field: std.meta.FieldEnum(@This())) xml.Field {
            return switch (field) {
                .id => .{ .kind = .attribute },
                .title => .{ .name = "atom:title" },
            };
        }
    };
    try expectEncodes(
        Entry{ .id = 3, .title = "Hello" },
        "<atom:entry xmlns:atom=\"http://www.w3.org/2005/Atom\" note=\"a &quot;b&quot; &amp; &lt;c&gt;\" id=\"3\">" ++
            "<atom:title>Hello</atom:title></atom:entry>",
    );
    // A field naming the element keeps the constant attributes.
    try expectElement("e", Entry{ .id = 3, .title = "x" }, "<e xmlns:atom=\"http://www.w3.org/2005/Atom\" note=\"a &quot;b&quot; &amp; &lt;c&gt;\" id=\"3\">" ++
        "<atom:title>x</atom:title></e>");
}

test "field names that need quoting in Zig" {
    const S = struct {
        @"xml:lang": []const u8,
        @"last-modified": u32,

        pub fn xmlField(comptime field: std.meta.FieldEnum(@This())) xml.Field {
            return switch (field) {
                .@"xml:lang" => .{ .kind = .attribute },
                else => .{},
            };
        }
    };
    try expectEncodes(S{ .@"xml:lang" = "cs", .@"last-modified" = 5 }, "<S xml:lang=\"cs\"><last-modified>5</last-modified></S>");
}

test "struct with many fields" {
    const Wide = struct {
        field_number_01: u8 = 1,
        field_number_02: u8 = 2,
        field_number_03: u8 = 3,
        field_number_04: u8 = 4,
        field_number_05: u8 = 5,
        field_number_06: u8 = 6,
        field_number_07: u8 = 7,
        field_number_08: u8 = 8,
        field_number_09: u8 = 9,
        field_number_10: u8 = 10,
        field_number_11: u8 = 11,
        field_number_12: u8 = 12,
        field_number_13: u8 = 13,
        field_number_14: u8 = 14,
        field_number_15: u8 = 15,
        field_number_16: u8 = 16,
        field_number_17: u8 = 17,
        field_number_18: u8 = 18,
        field_number_19: u8 = 19,
        field_number_20: u8 = 20,
        field_number_21: u8 = 21,
        field_number_22: u8 = 22,
        field_number_23: u8 = 23,
        field_number_24: u8 = 24,
        field_number_25: u8 = 25,
        field_number_26: u8 = 26,
        field_number_27: u8 = 27,
        field_number_28: u8 = 28,
        field_number_29: u8 = 29,
        field_number_30: u8 = 30,
        field_number_31: u8 = 31,
        field_number_32: u8 = 32,
        field_number_33: u8 = 33,
        field_number_34: u8 = 34,
        field_number_35: u8 = 35,
        field_number_36: u8 = 36,
        field_number_37: u8 = 37,
        field_number_38: u8 = 38,
        field_number_39: u8 = 39,
        field_number_40: u8 = 40,

        pub fn xmlField(comptime field: std.meta.FieldEnum(@This())) xml.Field {
            return switch (field) {
                .field_number_01, .field_number_02 => .{ .kind = .attribute },
                else => .{},
            };
        }
    };
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try xml.encode(Wide{}, &w);
    const out = w.buffered();
    try testing.expect(std.mem.startsWith(u8, out, "<Wide field_number_01=\"1\" field_number_02=\"2\"><field_number_03>3</field_number_03>"));
    try testing.expect(std.mem.endsWith(u8, out, "<field_number_40>40</field_number_40></Wide>"));
}

// -------------------------------------------------------------------- lists

test "a list is one element per item" {
    const Bucket = struct { name: []const u8 };
    const Listing = struct {
        owner: []const u8,
        bucket: []const Bucket,
        size: [3]u16,
        tag: []const []const u8,
    };
    try expectEncodes(
        Listing{
            .owner = "me",
            .bucket = &.{ .{ .name = "a" }, .{ .name = "b" } },
            .size = .{ 1, 2, 3 },
            .tag = &.{ "x", "y" },
        },
        "<Listing><owner>me</owner>" ++
            "<bucket><name>a</name></bucket><bucket><name>b</name></bucket>" ++
            "<size>1</size><size>2</size><size>3</size>" ++
            "<tag>x</tag><tag>y</tag></Listing>",
    );
    try expectEncodes(
        Listing{ .owner = "me", .bucket = &.{}, .size = .{ 0, 0, 0 }, .tag = &.{} },
        "<Listing><owner>me</owner><size>0</size><size>0</size><size>0</size></Listing>",
    );
}

test "a list with an item name is wrapped" {
    const Bucket = struct { name: []const u8 };
    const Listing = struct {
        buckets: []const Bucket,
        sizes: ?[]const u16,
        pair: *const [2]u8,
        ids: *const [2]u32,

        pub fn xmlField(comptime field: std.meta.FieldEnum(@This())) xml.Field {
            return switch (field) {
                .buckets => .{ .name = "Buckets", .item = "Bucket" },
                .sizes => .{ .item = "size" },
                .ids => .{ .item = "id" },
                else => .{},
            };
        }
    };
    try expectEncodes(
        Listing{ .buckets = &.{ .{ .name = "a" }, .{ .name = "b" } }, .sizes = &.{ 1, 2 }, .pair = "ab", .ids = &.{ 8, 9 } },
        "<Listing><Buckets><Bucket><name>a</name></Bucket><Bucket><name>b</name></Bucket></Buckets>" ++
            "<sizes><size>1</size><size>2</size></sizes><pair>ab</pair><ids><id>8</id><id>9</id></ids></Listing>",
    );
    // An empty list keeps its wrapper, a null one is left out.
    try expectEncodes(
        Listing{ .buckets = &.{}, .sizes = null, .pair = "ab", .ids = &.{ 8, 9 } },
        "<Listing><Buckets/><pair>ab</pair><ids><id>8</id><id>9</id></ids></Listing>",
    );
}

test "a list of optionals writes nulls as empty elements" {
    const S = struct { v: []const ?u8 };
    try expectEncodes(S{ .v = &.{ 1, null, 3 } }, "<S><v>1</v><v/><v>3</v></S>");
}

test "a list at the root is a run of elements" {
    try expectElement("n", @as([]const u8, "text"), "<n>text</n>");
    try expectElement("n", @as([]const u16, &.{ 1, 2 }), "<n>1</n><n>2</n>");
}

// ------------------------------------------------------------------- unions

const Shape = union(enum) {
    circle: struct { radius: f64 },
    square: u32,
    label: []const u8,
    point,
    maybe: ?u8,
};

test "a union is an element named after its tag" {
    try expectEncodes(Shape{ .circle = .{ .radius = 2.5 } }, "<circle><radius>2.5</radius></circle>");
    try expectEncodes(Shape{ .square = 4 }, "<square>4</square>");
    try expectEncodes(Shape{ .label = "a<b" }, "<label>a&lt;b</label>");
    try expectEncodes(@as(Shape, .point), "<point/>");
    try expectEncodes(Shape{ .maybe = null }, "<maybe/>");
    try expectEncodes(Shape{ .maybe = 3 }, "<maybe>3</maybe>");
}

test "a union in a field is wrapped in the field's element" {
    const Drawing = struct { shape: Shape, other: ?Shape };
    try expectEncodes(
        Drawing{ .shape = .{ .square = 4 }, .other = null },
        "<Drawing><shape><square>4</square></shape></Drawing>",
    );
    try expectElement("s", @as(Shape, .point), "<s><point/></s>");
}

test "self-named fields" {
    const Circle = struct {
        r: u8,

        pub fn xmlFormat() xml.StructOptions {
            return .{ .name = "circle" };
        }
    };
    const Drawing = struct {
        title: []const u8,
        main: Shape,
        shapes: []const Shape,
        circle: Circle,
        circles: []const Circle,
        extra: ?Shape,

        pub fn xmlField(comptime field: std.meta.FieldEnum(@This())) xml.Field {
            return switch (field) {
                .title => .{},
                else => .{ .kind = .self_named },
            };
        }
    };
    try expectEncodes(
        Drawing{
            .title = "t",
            .main = .point,
            .shapes = &.{ .{ .square = 1 }, .point, .{ .square = 2 } },
            .circle = .{ .r = 1 },
            .circles = &.{ .{ .r = 2 }, .{ .r = 3 } },
            .extra = null,
        },
        "<Drawing><title>t</title><point/><square>1</square><point/><square>2</square>" ++
            "<circle><r>1</r></circle><circle><r>2</r></circle><circle><r>3</r></circle></Drawing>",
    );
}

test "union variants can be renamed, text, or wrapped lists" {
    const Bold = struct {
        text: []const u8,

        pub fn xmlField(comptime field: std.meta.FieldEnum(@This())) xml.Field {
            _ = field;
            return .{ .kind = .text };
        }
    };
    const Node = union(enum) {
        text: []const u8,
        bold: Bold,
        line_break,
        numbers: []const u8,
        list: []const u16,

        pub fn xmlField(comptime field: std.meta.FieldEnum(@This())) xml.Field {
            return switch (field) {
                .text => .{ .kind = .text },
                .bold => .{ .name = "b" },
                .line_break => .{ .name = "br" },
                .numbers => .{},
                .list => .{ .name = "ol", .item = "li" },
            };
        }
    };
    const Paragraph = struct {
        nodes: []const Node,

        pub fn xmlFormat() xml.StructOptions {
            return .{ .name = "p" };
        }

        pub fn xmlField(comptime field: std.meta.FieldEnum(@This())) xml.Field {
            _ = field;
            return .{ .kind = .self_named };
        }
    };
    // Mixed content: text and elements interleaved.
    try expectEncodes(
        Paragraph{ .nodes = &.{
            .{ .text = "Hello, " },
            .{ .bold = .{ .text = "world" } },
            .{ .text = " & all" },
            .line_break,
            .{ .list = &.{ 1, 2 } },
        } },
        "<p>Hello, <b>world</b> &amp; all<br/><ol><li>1</li><li>2</li></ol></p>",
    );
}

// ----------------------------------------------------------- custom encoding

const Timestamp = struct {
    seconds: u32,

    pub fn xmlWrite(self: Timestamp, encoder: *xml.Encoder) !void {
        var buf: [32]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "T+{d}s", .{self.seconds}) catch unreachable;
        try encoder.text(text);
    }
};

test "custom type as element, attribute and text" {
    const Event = struct {
        at: Timestamp,
        created: Timestamp,
        until: ?Timestamp,
        body: Timestamp,

        pub fn xmlField(comptime field: std.meta.FieldEnum(@This())) xml.Field {
            return switch (field) {
                .at => .{ .kind = .attribute },
                .until => .{ .kind = .attribute },
                .body => .{ .kind = .text },
                .created => .{},
            };
        }
    };
    try expectEncodes(
        Event{ .at = .{ .seconds = 1 }, .created = .{ .seconds = 2 }, .until = null, .body = .{ .seconds = 3 } },
        "<Event at=\"T+1s\"><created>T+2s</created>T+3s</Event>",
    );
    try expectEncodes(Timestamp{ .seconds = 9 }, "<Timestamp>T+9s</Timestamp>");
    try expectElement("ts", @as([]const Timestamp, &.{ .{ .seconds = 1 }, .{ .seconds = 2 } }), "<ts>T+1s</ts><ts>T+2s</ts>");
}

const Scores = struct {
    title: []const u8,
    entries: []const Entry,

    const Entry = struct { key: []const u8, value: u32 };

    pub fn xmlFormat() xml.StructOptions {
        return .{ .name = "scores" };
    }

    pub fn xmlWrite(self: Scores, encoder: *xml.Encoder) !void {
        try encoder.attribute("title", self.title);
        try encoder.attribute("count", self.entries.len);
        try encoder.attribute("missing", @as(?u8, null));
        for (self.entries) |entry| {
            // Element names taken from data.
            try encoder.element(entry.key, entry.value);
        }
    }
};

test "custom type writing attributes and runtime-named elements" {
    try expectEncodes(
        Scores{ .title = "a\"b", .entries = &.{ .{ .key = "alice", .value = 3 }, .{ .key = "bob", .value = 5 } } },
        "<scores title=\"a&quot;b\" count=\"2\"><alice>3</alice><bob>5</bob></scores>",
    );
    // Nothing but attributes written: the element closes itself.
    try expectEncodes(Scores{ .title = "t", .entries = &.{} }, "<scores title=\"t\" count=\"0\"/>");

    const Holder = struct { s: Scores };
    try expectEncodes(Holder{ .s = .{ .title = "t", .entries = &.{} } }, "<Holder><s title=\"t\" count=\"0\"/></Holder>");

    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try testing.expectError(
        error.InvalidName,
        xml.encode(Scores{ .title = "t", .entries = &.{.{ .key = "not a name", .value = 1 }} }, &w),
    );
}

test "encoder used directly" {
    const Item = struct {
        id: u8,

        pub fn xmlField(comptime field: std.meta.FieldEnum(@This())) xml.Field {
            _ = field;
            return .{ .kind = .attribute };
        }
    };

    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var doc: xml.Encoder = .init(&w, .{});

    var root = try doc.open("root");
    try root.attribute("version", 2);
    try root.attribute("name", "a<b");
    {
        var child = try root.open("child");
        try child.text("some ");
        try child.write(@as(u32, 42));
        try child.write(Item{ .id = 1 });
        try child.close();
    }
    {
        var empty = try root.open("empty");
        try empty.attribute("a", true);
        try empty.close();
    }
    try root.element("n", @as(?u8, null));
    try root.element("item", Item{ .id = 2 });
    try root.element("v", @as([]const f32, &.{ 0.5, 1.5 }));
    try root.element("shape", Shape{ .square = 3 });
    try root.element("s", "x&y");
    try root.write(@as([]const Item, &.{ .{ .id = 3 }, .{ .id = 4 } }));
    try root.close();

    try testing.expectEqualStrings(
        "<root version=\"2\" name=\"a&lt;b\">" ++
            "<child>some 42<Item id=\"1\"/></child>" ++
            "<empty a=\"true\"/>" ++
            "<n/><item id=\"2\"/><v>0.5</v><v>1.5</v><shape><square>3</square></shape><s>x&amp;y</s>" ++
            "<Item id=\"3\"/><Item id=\"4\"/>" ++
            "</root>",
        w.buffered(),
    );
}

test "runtime names are checked" {
    var buf: [256]u8 = undefined;
    const bad = [_][]const u8{ "", "1a", "a b", "a>", "-a", ".a", "a\"", "a=b", "a/" };
    for (bad) |name| {
        var w: std.Io.Writer = .fixed(&buf);
        var doc: xml.Encoder = .init(&w, .{});
        try testing.expectError(error.InvalidName, doc.element(name, 1));
        try testing.expectError(error.InvalidName, doc.open(name));
        var root = try doc.open("root");
        try testing.expectError(error.InvalidName, root.attribute(name, 1));
    }
    const good = [_][]const u8{ "a", "_a", "a1", "a-b.c", "ns:a", "žluť", ":a" };
    for (good) |name| {
        var w: std.Io.Writer = .fixed(&buf);
        var doc: xml.Encoder = .init(&w, .{});
        try doc.element(name, 1);
    }
}

// ----------------------------------------------------------------- top level

test "declaration" {
    const S = struct { a: u8 };
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try xml.encodeWithOptions(S{ .a = 1 }, &w, .{ .declaration = true });
    try testing.expectEqualStrings("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<S><a>1</a></S>", w.buffered());

    w = .fixed(&buf);
    try xml.encodeElement("root", S{ .a = 1 }, &w, .{ .declaration = true });
    try testing.expectEqualStrings("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<root><a>1</a></root>", w.buffered());
}

test "encodeAlloc" {
    const S = struct { a: u8 };
    const out = try xml.encodeAlloc(testing.allocator, S{ .a = 1 });
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("<S><a>1</a></S>", out);
}

test "output is the same whatever the writer's buffer size" {
    const Item = struct {
        id: u32,
        name: []const u8,
        score: f64,

        pub fn xmlField(comptime field: std.meta.FieldEnum(@This())) xml.Field {
            return switch (field) {
                .id => .{ .kind = .attribute },
                else => .{},
            };
        }
    };
    const Doc = struct {
        title: []const u8,
        items: []const Item,

        pub fn xmlField(comptime field: std.meta.FieldEnum(@This())) xml.Field {
            return switch (field) {
                .items => .{ .item = "item" },
                else => .{},
            };
        }
    };
    const doc: Doc = .{
        .title = "A fairly long title with <markup> & \"quotes\" that crosses buffers",
        .items = &.{
            .{ .id = 1, .name = "first", .score = 1.25 },
            .{ .id = 4000000000, .name = "second & last, with a long enough name > 16 bytes", .score = -0.001 },
        },
    };

    const expected = try xml.encodeAlloc(testing.allocator, doc);
    defer testing.allocator.free(expected);

    // A buffer of every small size, so that every write that does not fit
    // goes down the slow path at some point.
    for (0..40) |size| {
        var small_buf: [64]u8 = undefined;
        var collector: Collector = .{
            .writer = .{ .vtable = &.{ .drain = Collector.drain }, .buffer = small_buf[0..size] },
        };
        defer collector.out.deinit(testing.allocator);
        try xml.encode(doc, &collector.writer);
        try collector.writer.flush();
        try testing.expectEqualStrings(expected, collector.out.items);
    }
}

/// A writer that appends to a list, through a buffer of the caller's choosing.
const Collector = struct {
    out: std.ArrayList(u8) = .empty,
    writer: std.Io.Writer,

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Collector = @fieldParentPtr("writer", w);
        const gpa = testing.allocator;
        self.out.appendSlice(gpa, w.buffer[0..w.end]) catch return error.WriteFailed;
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            self.out.appendSlice(gpa, bytes) catch return error.WriteFailed;
            n += bytes.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            self.out.appendSlice(gpa, last) catch return error.WriteFailed;
            n += last.len;
        }
        return n;
    }
};

test "anonymous structs work under a given name" {
    try expectElement("point", .{ .x = 1, .y = 2 }, "<point><x>1</x><y>2</y></point>");
    const S = struct { inner: struct { a: u8 } };
    try expectEncodes(S{ .inner = .{ .a = 1 } }, "<S><inner><a>1</a></inner></S>");
}

test "constant attributes apply to a custom struct" {
    const Custom = struct {
        v: u8,

        pub fn xmlFormat() xml.StructOptions {
            return .{ .name = "custom", .attributes = &.{.{ .name = "xmlns", .value = "urn:x" }} };
        }

        pub fn xmlWrite(self: @This(), encoder: *xml.Encoder) !void {
            try encoder.attribute("v", self.v);
        }
    };
    try expectEncodes(Custom{ .v = 1 }, "<custom xmlns=\"urn:x\" v=\"1\"/>");
    try expectElement("c", Custom{ .v = 1 }, "<c xmlns=\"urn:x\" v=\"1\"/>");
}

test "fields that write no name may be called anything" {
    const S = struct {
        @"the text": []const u8,

        pub fn xmlField(comptime field: std.meta.FieldEnum(@This())) xml.Field {
            _ = field;
            return .{ .kind = .text };
        }
    };
    try expectEncodes(S{ .@"the text" = "x" }, "<S>x</S>");
}

test "declaration of a document written by hand" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var doc: xml.Encoder = .init(&w, .{});
    try doc.declaration();
    var root = try doc.open("root");
    try root.close();
    try testing.expectEqualStrings("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<root/>", w.buffered());
}

test "wide struct and union with xmlField" {
    const Wide = @import("test_wide.zig");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try xml.encode(Wide.Struct{}, &out.writer);
    try testing.expect(std.mem.startsWith(u8, out.written(), "<Struct f0=\"0\"><f1>0</f1>"));
    out.clearRetainingCapacity();
    try xml.encode(Wide.Union{ .v299 = 7 }, &out.writer);
    try testing.expectEqualStrings("<v299>7</v299>", out.written());
}
