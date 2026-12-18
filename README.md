# xml.zig

Static XML encoding for Zig, driven by your types. Designed for producing
documents with a fixed schema, such as API responses and feeds.

Everything is comptime-specialized into the type being written: element tags
and constant attributes are string literals, and there is no runtime schema
and no document tree. Output goes to a `std.Io.Writer`, so it works against
sockets and files, not only complete buffers.

This is a serializer only. There is no parser.

## Installation

1) Add xml.zig as a dependency in your `build.zig.zon`:

```bash
zig fetch --save "git+https://github.com/lalinsky/xml.zig"
```

2) In your `build.zig`, add the `xml` module as a dependency of your program:

```zig
const xml = b.dependency("xml", .{
    .target = target,
    .optimize = optimize,
});

exe.root_module.addImport("xml", xml.module("xml"));
```

## Usage

```zig
const std = @import("std");
const xml = @import("xml");

const Message = struct {
    name: []const u8,
    age: u8,
};

var buffer: std.Io.Writer.Allocating = .init(allocator);
defer buffer.deinit();

try xml.encode(Message{ .name = "John", .age = 20 }, &buffer.writer);
// <Message><name>John</name><age>20</age></Message>
```

The root element is named after the type. To choose the name at the call, or
to write something that has no name of its own, use `encodeElement`:

```zig
try xml.encodeElement("msg", message, writer, .{});
// <msg><name>John</name><age>20</age></msg>
```

`xml.encodeWithOptions` takes the same `xml.EncodeOptions` as the last argument
of `encodeElement`. `.{ .declaration = true }` starts the document with
`<?xml version="1.0" encoding="UTF-8"?>`. There is also
`xml.encodeAlloc(gpa, value)` when you just want a slice.

No whitespace is written between elements.

## How types map to XML

The rule to keep in mind is that **the parent names the element**. A struct
field decides what its element is called, and the value only supplies what goes
inside. That is why a scalar cannot be the root on its own, and why the same
struct can appear under different names in different fields.

| Zig | XML |
| --- | --- |
| `bool` | `true` / `false` |
| integers | decimal text |
| floats | shortest decimal that round-trips; `NaN`, `INF`, `-INF` |
| `[]const u8`, `[N]u8` | text, escaped |
| enums | the tag name as text |
| structs | an element; each field is a child element |
| `?T` | as a struct field, left out when null; elsewhere an empty element |
| slices, arrays | one element per item |
| tagged unions | an element named after the active tag |
| `void` | an empty element |

`xml.encode` takes a struct or a tagged union, since only those name their own
root. Anything else goes through `encodeElement`. A slice given to
`encodeElement` is written as one element per item, which is a fragment rather
than a document.

Bytes are always text: a `[]const u8` is never written as a list of numbers,
and there is no base64. Tuples have no names for their members and are
rejected at compile time.

## Fields: attributes, text and names

By default every field is a child element named after the field. A struct
changes that per field by declaring `xmlField`:

```zig
const Link = struct {
    href: []const u8,
    rel: ?[]const u8,
    id: u32,
    label: []const u8,

    pub fn xmlFormat() xml.StructOptions {
        return .{ .name = "a" };
    }

    pub fn xmlField(comptime field: std.meta.FieldEnum(@This())) xml.Field {
        return switch (field) {
            .href, .rel => .{ .kind = .attribute },
            .id => .{ .kind = .attribute, .name = "data-id" },
            .label => .{ .kind = .text },
        };
    }
};

// <a href="/docs" data-id="7">Documentation</a>
```

A field is one of four kinds:

- `.element` is a child element holding the value. This is the default.
- `.attribute` is an attribute of the struct's own element. The value has to
  be a scalar or a string. Attributes are written first, in field order,
  wherever the fields are declared. A null optional leaves the attribute out.
- `.text` is character data directly inside the struct's element.
- `.self_named` writes no element for the field; the value brings its own
  name. See below.

`.name` renames an element or an attribute. Names are checked at compile time,
and one that is not a valid XML name is a compile error. Namespace prefixes are
just part of the name: `.{ .name = "atom:title" }`.

A struct with only attribute fields is written self-closing, as `<Point
x="1" y="2"/>`.

## Struct options

`xmlFormat` sets what applies to the struct as a whole:

```zig
pub fn xmlFormat() xml.StructOptions {
    return .{
        .name = "ListBucketResult",
        .attributes = &.{
            .{ .name = "xmlns", .value = "http://s3.amazonaws.com/doc/2006-03-01/" },
        },
        .omit_null_fields = true,
    };
}
```

- `name` is the element name used when nothing else names the struct: at the
  root, and in `.self_named` fields. It defaults to the name of the type.
- `attributes` are written on every element of this type, with fixed values.
  This is where namespace declarations go. They cost nothing at runtime, since
  they are part of the start tag literal.
- `omit_null_fields` leaves out the element of a null optional field, and is
  on by default. Turned off, a null field is written as an empty element.

## Lists

A slice or an array is written as one element per item, each named after the
field, with nothing around them:

```zig
const Listing = struct {
    tag: []const []const u8,
};
// <Listing><tag>a</tag><tag>b</tag></Listing>
```

Setting `.item` wraps them instead. The field names the wrapper, and `.item`
names each element inside it:

```zig
const Listing = struct {
    tags: []const []const u8,

    pub fn xmlField(comptime field: std.meta.FieldEnum(@This())) xml.Field {
        return switch (field) {
            .tags => .{ .name = "Tags", .item = "Tag" },
        };
    }
};
// <Listing><Tags><Tag>a</Tag><Tag>b</Tag></Tags></Listing>
```

Without `.name`, the wrapper would be called `tags`, after the field.

An empty wrapped list is written as `<Tags/>`, and a null one is left out. A
list of lists is a compile error, since nothing would separate the inner lists.
Wrap the inner one in a struct.

## Unions

A tagged union is an element named after its active tag, holding the payload:

```zig
const Shape = union(enum) {
    circle: struct { radius: f64 },
    square: u32,
    point,
};

try xml.encode(Shape{ .circle = .{ .radius = 2.5 } }, writer);
// <circle><radius>2.5</radius></circle>
```

As an ordinary field, that element goes inside the field's own:
`<shape><circle>...</circle></shape>`. Make the field `.self_named` to drop the
outer one, which is how a sequence of different elements is written:

```zig
const Drawing = struct {
    shapes: []const Shape,

    pub fn xmlField(comptime field: std.meta.FieldEnum(@This())) xml.Field {
        return switch (field) {
            .shapes => .{ .kind = .self_named },
        };
    }
};
// <Drawing><circle><radius>2.5</radius></circle><point/><square>4</square></Drawing>
```

A `.self_named` field also takes a struct, written under its own name rather
than the field's, or a slice of structs.

A union can declare `xmlField` for its variants too, to rename them or to make
one plain text. A union with a text variant is how mixed content is written:

```zig
const Node = union(enum) {
    text: []const u8,
    bold: []const u8,
    line_break,

    pub fn xmlField(comptime field: std.meta.FieldEnum(@This())) xml.Field {
        return switch (field) {
            .text => .{ .kind = .text },
            .bold => .{ .name = "b" },
            .line_break => .{ .name = "br" },
        };
    }
};
// A `.self_named` []const Node inside <p>:
// <p>Hello, <b>world</b>!<br/></p>
```

## Custom formats

A type can take over how it is written by declaring `xmlWrite`. The simplest
case is a value with its own text form, which then works as an element, as an
attribute and as text:

```zig
const Timestamp = struct {
    seconds: i64,

    pub fn xmlWrite(self: Timestamp, encoder: *xml.Encoder) !void {
        var buf: [32]u8 = undefined;
        try encoder.text(formatIso8601(&buf, self.seconds));
    }
};
```

When the type is written as an element, the encoder starts inside that
element with its start tag still open, so attributes can be added before any
content. Element names do not have to be known at compile time here, which is
how a map is written:

```zig
const Scores = struct {
    map: std.StringArrayHashMapUnmanaged(u32),

    pub fn xmlWrite(self: Scores, encoder: *xml.Encoder) !void {
        try encoder.attribute("count", self.map.count());
        var it = self.map.iterator();
        while (it.next()) |entry| {
            try encoder.element(entry.key_ptr.*, entry.value_ptr.*);
        }
    }
};
// <Scores count="2"><alice>3</alice><bob>5</bob></Scores>
```

The encoder's methods:

- `attribute(name, value)` adds an attribute. Only before any content.
- `text(bytes)` writes escaped character data.
- `write(value)` writes a value as content: a scalar as text, a struct or a
  union as an element under its own name.
- `element(name, value)` writes a child element holding any encodable value.
- `open(name)` starts a child element and returns an encoder for it, for
  building it piece by piece. Finish it with `close()`.

Names given at runtime are checked, and one that is not a valid XML name is
`error.InvalidName`. Calling `attribute` after content has been written, or
writing an element while the type is being used as an attribute, is a
programming error and panics, in every build mode.

`xmlWrite` has to return `xml.EncodeError!void`, or an inferred error set that
fits in it. An error of its own, such as `error.NoSpaceLeft` from
`std.fmt.bufPrint`, has to be handled inside the function.

When the type is a struct, the `name` and `attributes` of its `xmlFormat` still
apply, and the constant attributes come ahead of the ones `xmlWrite` adds.

A whole document can be written the same way, with no types involved:

```zig
var doc: xml.Encoder = .init(writer, .{});
try doc.declaration(); // optional
var root = try doc.open("root");
try root.attribute("version", 2);
try root.element("title", "Hello");
try root.close();
// <?xml version="1.0" encoding="UTF-8"?>
// <root version="2"><title>Hello</title></root>
```

Writing by hand, the nesting is yours to keep right. An element from `open`
has to be closed before its parent is written to again, and nothing stops a
document from getting two roots or text outside of one. The `declaration`
option only applies to `xml.encode` and its variants; here it is the
`declaration()` call.

## Escaping and invalid characters

In element content, `&`, `<` and `>` are escaped, and a carriage return is
written as `&#13;`, since a parser would otherwise turn it into a newline. In
attribute values, `"`, tab and newline are escaped as well.

XML 1.0 cannot represent most control characters, meaning anything below
U+0020 other than tab, newline and carriage return, not even as a character
reference. Text containing one fails with `error.InvalidCharacter`. Pass `.{
.invalid_chars = .replace }` to write U+FFFD in its place instead. When an
encode fails this way, the output written up to that point has already gone to
the writer.

Text is not checked for being valid UTF-8, and bytes above ASCII are passed
through untouched. That includes the few code points beyond ASCII that XML
forbids, U+FFFE and U+FFFF. Names are checked the same way: ASCII against the
XML grammar, and anything above it accepted.

## Limitations

- No parser.
- No pretty-printing. The output has no whitespace between elements.
- No CDATA sections, comments or processing instructions. Text is always
  escaped.
- Namespaces are not modelled. Prefixes are written as part of names and
  declarations as constant attributes, and nothing checks that they agree.
- Attribute names within one element are not checked for duplicates.
- A union whose active variant is `.text` writes bare text, so it makes a
  valid root only when the active variant is an element.

## License

MIT
