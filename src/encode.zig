//! XML encoding, specialized at comptime into the type being written.
//!
//! An element's start tag, its constant attributes and its end tag collapse
//! into comptime string literals, so writing a field is one `writeAll` of a
//! known constant, the value, and another constant.
//!
//! The parent names the element: a struct field, a union tag or the caller
//! decides what an element is called, and the value only supplies what goes
//! inside it. The functions here follow that split. `encodeNamed` writes a
//! value under a given name, `encodeSelfNamed` writes a value that carries its
//! own name (a struct or a union), and `encodeText` writes a scalar as
//! character data.

const std = @import("std");
const Writer = std.Io.Writer;
const xml = @import("xml.zig");
const compat = @import("compat.zig");

pub const EncodeError = Writer.Error || error{ InvalidCharacter, InvalidName };

pub const EncodeOptions = struct {
    /// Start the document with `<?xml version="1.0" encoding="UTF-8"?>` and a
    /// newline.
    declaration: bool = false,
    /// XML 1.0 has no way to write most control characters (anything below
    /// U+0020 other than tab, newline and carriage return), not even as a
    /// character reference. By default, text containing one fails with
    /// `error.InvalidCharacter`; `.replace` writes U+FFFD in its place.
    invalid_chars: enum { fail, replace } = .fail,
};

pub const xml_declaration = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n";

/// Writes XML piece by piece. A type's custom `xmlWrite` function is handed
/// one positioned inside its element, and `Encoder.init` makes one for writing
/// a document by hand.
///
/// Inside `xmlWrite`, the element's start tag is still open, so `attribute`
/// can be called until the first piece of content is written. When the type is
/// used as an attribute or as text, there is no element to add to, and only
/// `text` and `write` of scalar values make sense.
pub const Encoder = struct {
    writer: *Writer,
    options: EncodeOptions = .{},
    state: State = .content,
    /// The element `close` ends, for encoders returned by `open`.
    name: []const u8 = "",

    pub const State = enum {
        /// `<name` has been written, and attributes can still be added.
        start_tag,
        /// Inside an element, or at the top level.
        content,
        /// Between the quotes of an attribute.
        attribute_value,
    };

    pub fn init(writer: *Writer, options: EncodeOptions) Encoder {
        return .{ .writer = writer, .options = options };
    }

    /// Writes `<?xml version="1.0" encoding="UTF-8"?>` and a newline. Only
    /// `xml.encode` and its variants act on `EncodeOptions.declaration`; a
    /// document written by hand starts with this call instead.
    pub fn declaration(self: *Encoder) Writer.Error!void {
        return writeAll(self.writer, xml_declaration);
    }

    /// Adds an attribute to the element whose start tag is open. A null
    /// optional adds nothing. Must come before any content.
    pub fn attribute(self: *Encoder, name: []const u8, value: anytype) EncodeError!void {
        if (self.state != .start_tag) @panic("xml: attribute written after the element's content, or outside a start tag");
        const T = @TypeOf(value);
        switch (@typeInfo(T)) {
            .optional => {
                if (value) |payload| try self.attribute(name, payload);
                return;
            },
            .null => return,
            else => {},
        }
        try checkName(name);
        const w = self.writer;
        try writeByte(w, ' ');
        try writeAll(w, name);
        try writeAll(w, "=\"");
        try encodeText(T, value, true, w, self.options);
        try writeByte(w, '"');
    }

    /// Writes character data, escaped for where the encoder is.
    pub fn text(self: *Encoder, bytes: []const u8) EncodeError!void {
        if (self.state == .attribute_value) return writeEscaped(true, bytes, self.writer, self.options);
        try self.beginContent();
        return writeEscaped(false, bytes, self.writer, self.options);
    }

    /// Writes a value as content. A scalar or a string is written as text. A
    /// struct or a union is written as an element under its own name, and a
    /// slice of them as one element each.
    pub fn write(self: *Encoder, value: anytype) EncodeError!void {
        const T = @TypeOf(value);
        const custom = comptime std.meta.hasFn(T, "xmlWrite");
        if (comptime isText(T) or custom) {
            if (self.state == .attribute_value) return encodeText(T, value, true, self.writer, self.options);
        }
        try self.beginContent();
        if (comptime isText(T)) return encodeText(T, value, false, self.writer, self.options);
        return encodeSelfNamed(T, value, self.writer, self.options);
    }

    /// Writes a child element holding `value`. The name does not have to be
    /// comptime-known, and is checked: one that is not an XML name is
    /// `error.InvalidName`. A slice is written as one element per item, and a
    /// null optional as an empty element.
    pub fn element(self: *Encoder, name: []const u8, value: anytype) EncodeError!void {
        try self.beginContent();
        return encodeNamed(@TypeOf(value), value, null, name, self.writer, self.options);
    }

    /// Starts a child element and returns the encoder for it, with the start
    /// tag open. Finish it with `close`. `name` has to stay valid until then.
    pub fn open(self: *Encoder, name: []const u8) EncodeError!Encoder {
        try self.beginContent();
        try checkName(name);
        try writeByte(self.writer, '<');
        try writeAll(self.writer, name);
        return .{ .writer = self.writer, .options = self.options, .state = .start_tag, .name = name };
    }

    /// Ends an element started with `open`. Nothing tracks which element is
    /// innermost: close a child before writing to its parent again.
    pub fn close(self: *Encoder) Writer.Error!void {
        if (self.name.len == 0) @panic("xml: close called on an encoder that `open` did not return, or called twice");
        const w = self.writer;
        switch (self.state) {
            .start_tag => try writeAll(w, "/>"),
            .content => {
                try writeAll(w, "</");
                try writeAll(w, self.name);
                try writeByte(w, '>');
            },
            .attribute_value => unreachable,
        }
        self.name = "";
    }

    fn beginContent(self: *Encoder) Writer.Error!void {
        switch (self.state) {
            .start_tag => {
                try writeByte(self.writer, '>');
                self.state = .content;
            },
            .content => {},
            .attribute_value => @panic("xml: element written inside an attribute value"),
        }
    }
};

// ------------------------------------------------------------------ elements

/// Writes `value` as an element. The name is `name` when that is known at
/// comptime, which lets the tags be literals, and `dyn_name` otherwise.
///
/// A list has no element of its own: each item becomes an element of that
/// name. A null optional is an empty element; leaving the element out instead
/// is the decision of whoever holds the optional, such as a struct.
pub fn encodeNamed(
    comptime T: type,
    value: T,
    comptime name: ?[]const u8,
    dyn_name: []const u8,
    w: *Writer,
    opts: EncodeOptions,
) EncodeError!void {
    if (comptime !std.meta.hasFn(T, "xmlWrite")) switch (@typeInfo(T)) {
        .optional => |opt| {
            if (value) |payload| return encodeNamed(opt.child, payload, name, dyn_name, w, opts);
            return encodeNamed(void, {}, name, dyn_name, w, opts);
        },
        .array => |arr| if (arr.child != u8) return encodeRepeated(arr.child, &value, name, dyn_name, w, opts),
        .pointer => |ptr| switch (ptr.size) {
            .slice => if (ptr.child != u8) return encodeRepeated(ptr.child, value, name, dyn_name, w, opts),
            .one => switch (@typeInfo(ptr.child)) {
                .array => |arr| if (arr.child != u8) return encodeRepeated(arr.child, value, name, dyn_name, w, opts),
                else => return encodeNamed(ptr.child, value.*, name, dyn_name, w, opts),
            },
            else => @compileError("xml: cannot encode " ++ @typeName(T)),
        },
        else => {},
    };

    if (name) |n| {
        _ = try encodeOne(T, value, "<" ++ n, "</" ++ n ++ ">", w, opts);
    } else {
        try checkName(dyn_name);
        try writeByte(w, '<');
        try writeAll(w, dyn_name);
        if (try encodeOne(T, value, "", "", w, opts)) {
            try writeAll(w, "</");
            try writeAll(w, dyn_name);
            try writeByte(w, '>');
        }
    }
}

fn encodeRepeated(
    comptime Child: type,
    items: []const Child,
    comptime name: ?[]const u8,
    dyn_name: []const u8,
    w: *Writer,
    opts: EncodeOptions,
) EncodeError!void {
    // The items of an inner list would be written under the same name as the
    // outer one's, and the nesting would be gone from the output.
    comptime rejectNestedList(Child);
    for (items) |item| try encodeNamed(Child, item, name, dyn_name, w, opts);
}

/// Writes one element. `start` is its start tag without the closing `>`, and
/// `end` its end tag. Both are empty when the name is not comptime-known: the
/// caller has then written `<name` itself, and writes the end tag when this
/// returns true. False means the element was closed as `<name/>`.
fn encodeOne(
    comptime T: type,
    value: T,
    comptime start: []const u8,
    comptime end: []const u8,
    w: *Writer,
    opts: EncodeOptions,
) EncodeError!bool {
    if (comptime std.meta.hasFn(T, "xmlWrite")) {
        // The struct's `xmlFormat` still applies: its constant attributes go
        // ahead of whatever `xmlWrite` adds.
        const open = comptime if (@typeInfo(T) == .@"struct")
            start ++ constAttributes(T, xml.structOptions(T).attributes)
        else
            start;
        try writeAll(w, open);
        var encoder: Encoder = .{ .writer = w, .options = opts, .state = .start_tag };
        try value.xmlWrite(&encoder);
        if (encoder.state == .start_tag) {
            try writeAll(w, "/>");
            return false;
        }
        try writeAll(w, end);
        return true;
    }

    switch (@typeInfo(T)) {
        .void, .null => {
            try writeAll(w, start ++ "/>");
            return false;
        },
        .@"struct" => return encodeStruct(T, value, start, end, w, opts),
        .@"union" => {
            try writeAll(w, start ++ ">");
            try encodeVariant(T, value, w, opts);
            try writeAll(w, end);
            return true;
        },
        else => {
            try writeAll(w, start ++ ">");
            try encodeText(T, value, false, w, opts);
            try writeAll(w, end);
            return true;
        },
    }
}

fn encodeStruct(
    comptime T: type,
    value: T,
    comptime start: []const u8,
    comptime end: []const u8,
    w: *Writer,
    opts: EncodeOptions,
) EncodeError!bool {
    if (comptime @typeInfo(T).@"struct".is_tuple) {
        @compileError("xml: cannot encode tuple " ++ @typeName(T) ++ ", its members have no names");
    }
    @setEvalBranchQuota(comptime fieldsBranchQuota(T));
    const fields = comptime compat.structFields(T);
    const options = comptime xml.structOptions(T);

    const attr_count = comptime blk: {
        var n: usize = 0;
        for (fields) |f| n += @intFromBool(fieldConfig(T, f.name).kind == .attribute);
        break :blk n;
    };
    const has_content = comptime fields.len != attr_count;
    const open = comptime start ++ constAttributes(T, options.attributes);
    const close = comptime if (has_content) ">" else "/>";

    // Attributes go first whatever order the fields are declared in, since
    // they belong to the start tag.
    if (attr_count == 0) {
        try writeAll(w, open ++ close);
    } else {
        try writeAll(w, open);
        inline for (fields) |f| {
            const config = comptime fieldConfig(T, f.name);
            if (config.kind == .attribute) {
                try encodeAttribute(f.type, @field(value, f.name), config.name, w, opts);
            }
        }
        try writeAll(w, close);
    }
    if (!has_content) return false;

    inline for (fields) |f| {
        const config = comptime fieldConfig(T, f.name);
        if (config.kind != .attribute) {
            try encodeMember(f.type, @field(value, f.name), config, options.omit_null_fields, w, opts);
        }
    }
    try writeAll(w, end);
    return true;
}

fn encodeAttribute(
    comptime T: type,
    value: T,
    comptime name: []const u8,
    w: *Writer,
    opts: EncodeOptions,
) EncodeError!void {
    if (@typeInfo(T) == .optional) {
        if (value) |payload| try encodeAttribute(@TypeOf(payload), payload, name, w, opts);
        return;
    }
    try writeAll(w, " " ++ name ++ "=\"");
    try encodeText(T, value, true, w, opts);
    try writeByte(w, '"');
}

/// Writes a struct field or the active variant of a union, the way its
/// `xml.Field` says to.
fn encodeMember(
    comptime T: type,
    value: T,
    comptime config: FieldConfig,
    comptime omit_null: bool,
    w: *Writer,
    opts: EncodeOptions,
) EncodeError!void {
    switch (config.kind) {
        .attribute => comptime unreachable,
        .text => try encodeText(T, value, false, w, opts),
        .self_named => try encodeSelfNamed(T, value, w, opts),
        .element => {
            if (@typeInfo(T) == .optional) {
                if (value) |payload| return encodeMember(@TypeOf(payload), payload, config, omit_null, w, opts);
                if (!omit_null) try writeAll(w, "<" ++ config.name ++ "/>");
                return;
            }
            const item_name = config.item orelse return encodeNamed(T, value, config.name, "", w, opts);

            const Child = comptime ListChild(T) orelse
                @compileError("xml: " ++ config.where ++ " sets `item`, but " ++ @typeName(T) ++ " is not a list");
            comptime rejectNestedList(Child);
            const items: []const Child = if (@typeInfo(T) == .array) &value else value;
            if (items.len == 0) return writeAll(w, "<" ++ config.name ++ "/>");
            try writeAll(w, "<" ++ config.name ++ ">");
            for (items) |item| try encodeNamed(Child, item, item_name, "", w, opts);
            try writeAll(w, "</" ++ config.name ++ ">");
        },
    }
}

/// Writes the active variant of a union: by default an element named after
/// the tag, holding the payload.
fn encodeVariant(comptime T: type, value: T, w: *Writer, opts: EncodeOptions) EncodeError!void {
    if (@typeInfo(T).@"union".tag_type == null) {
        @compileError("xml: cannot encode untagged union " ++ @typeName(T));
    }
    @setEvalBranchQuota(comptime fieldsBranchQuota(T));
    switch (value) {
        inline else => |payload, tag| {
            const config = comptime fieldConfig(T, @tagName(tag));
            if (comptime config.kind == .attribute) {
                @compileError("xml: " ++ config.where ++ " is a union variant, which cannot be an attribute");
            }
            // The variant is what the union holds, so a null payload still
            // gets its element.
            try encodeMember(@TypeOf(payload), payload, config, false, w, opts);
        },
    }
}

/// Writes a value that names its own elements: a struct under its type's
/// name, a union under its active tag, a list of either as one after another.
pub fn encodeSelfNamed(comptime T: type, value: T, w: *Writer, opts: EncodeOptions) EncodeError!void {
    if (comptime std.meta.hasFn(T, "xmlWrite")) {
        if (@typeInfo(T) == .@"struct") return encodeNamed(T, value, comptime structName(T), "", w, opts);
        var encoder: Encoder = .{ .writer = w, .options = opts };
        return value.xmlWrite(&encoder);
    }

    switch (@typeInfo(T)) {
        .void, .null => {},
        .optional => {
            if (value) |payload| try encodeSelfNamed(@TypeOf(payload), payload, w, opts);
        },
        .@"struct" => try encodeNamed(T, value, comptime structName(T), "", w, opts),
        .@"union" => try encodeVariant(T, value, w, opts),
        .array => |arr| {
            if (arr.child == u8) @compileError(noNameError(T));
            for (&value) |item| try encodeSelfNamed(arr.child, item, w, opts);
        },
        .pointer => |ptr| switch (ptr.size) {
            .slice => {
                if (ptr.child == u8) @compileError(noNameError(T));
                for (value) |item| try encodeSelfNamed(ptr.child, item, w, opts);
            },
            .one => switch (@typeInfo(ptr.child)) {
                .array => |arr| {
                    if (arr.child == u8) @compileError(noNameError(T));
                    for (value) |item| try encodeSelfNamed(arr.child, item, w, opts);
                },
                else => try encodeSelfNamed(ptr.child, value.*, w, opts),
            },
            else => @compileError("xml: cannot encode " ++ @typeName(T)),
        },
        else => @compileError(noNameError(T)),
    }
}

fn noNameError(comptime T: type) []const u8 {
    return "xml: " ++ @typeName(T) ++ " has no element name of its own; " ++
        "only structs and tagged unions do. Use `encodeElement` to name the root, " ++
        "or make the field an element or text";
}

// ---------------------------------------------------------------------- text

/// Whether `T` is written as character data rather than as elements.
fn isText(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .bool, .int, .comptime_int, .float, .comptime_float, .@"enum", .enum_literal => !std.meta.hasFn(T, "xmlWrite"),
        .optional => |opt| isText(opt.child),
        .array => |arr| arr.child == u8,
        .pointer => |ptr| switch (ptr.size) {
            .slice => ptr.child == u8,
            .one => isText(ptr.child),
            else => false,
        },
        else => false,
    };
}

/// Writes a scalar as character data, escaped for an attribute value when
/// `attr` is set and for element content otherwise. A null optional writes
/// nothing.
pub fn encodeText(
    comptime T: type,
    value: T,
    comptime attr: bool,
    w: *Writer,
    opts: EncodeOptions,
) EncodeError!void {
    if (comptime std.meta.hasFn(T, "xmlWrite")) {
        var encoder: Encoder = .{
            .writer = w,
            .options = opts,
            .state = if (attr) .attribute_value else .content,
        };
        return value.xmlWrite(&encoder);
    }

    switch (@typeInfo(T)) {
        .void, .null => {},
        .bool => try writeAll(w, if (value) "true" else "false"),
        .int, .comptime_int => try writeInt(T, value, w),
        .float, .comptime_float => try writeFloat(T, value, w),
        .optional => {
            if (value) |payload| try encodeText(@TypeOf(payload), payload, attr, w, opts);
        },
        .@"enum" => |info| {
            // A non-exhaustive enum can hold values with no tag, which have no
            // name to write, so those are written as their integer instead.
            // `@tagName` cannot be used at all here, even for named values:
            // Zig 0.16 rejects it at compile time for an enum with no tags.
            if (comptime !compat.isExhaustiveEnum(T)) {
                const name = std.enums.tagName(T, value) orelse
                    return writeInt(info.tag_type, compat.enumToInt(T, value), w);
                return writeEscaped(attr, name, w, opts);
            }
            try writeEscaped(attr, @tagName(value), w, opts);
        },
        .enum_literal => try writeEscaped(attr, @tagName(value), w, opts),
        .array => |arr| {
            if (arr.child != u8) @compileError(notTextError(T));
            try writeEscaped(attr, &value, w, opts);
        },
        .pointer => |ptr| switch (ptr.size) {
            .slice => {
                if (ptr.child != u8) @compileError(notTextError(T));
                try writeEscaped(attr, value, w, opts);
            },
            .one => switch (@typeInfo(ptr.child)) {
                .array => |arr| {
                    if (arr.child != u8) @compileError(notTextError(T));
                    try writeEscaped(attr, value, w, opts);
                },
                else => try encodeText(ptr.child, value.*, attr, w, opts),
            },
            else => @compileError(notTextError(T)),
        },
        else => @compileError(notTextError(T)),
    }
}

fn notTextError(comptime T: type) []const u8 {
    return "xml: cannot write " ++ @typeName(T) ++ " as an attribute or as text; " ++
        "only scalars, strings and types with `xmlWrite` can be";
}

// --------------------------------------------------------------------- names

const FieldConfig = struct {
    kind: xml.Field.Kind,
    /// The element or attribute name. Unused by the other kinds.
    name: []const u8,
    item: ?[]const u8,
    /// `Type.field`, for error messages.
    where: []const u8,
};

/// What a type's `xmlField` says about a struct field or a union variant,
/// checked and with the defaults filled in.
fn fieldConfig(comptime T: type, comptime field_name: []const u8) FieldConfig {
    comptime {
        const field: xml.Field = if (std.meta.hasFn(T, "xmlField"))
            T.xmlField(@field(FieldEnumOf(T).E, field_name))
        else
            .{};
        const where = @typeName(T) ++ "." ++ field_name;

        switch (field.kind) {
            .element, .attribute => {},
            .text, .self_named => if (field.name != null) {
                @compileError("xml: " ++ where ++ " sets `name`, but a " ++ @tagName(field.kind) ++
                    " field writes no name");
            },
        }
        if (field.item != null and field.kind != .element) {
            @compileError("xml: " ++ where ++ " sets `item`, which only applies to an element");
        }

        return .{
            .kind = field.kind,
            // Only these two kinds write the name, and a field that writes
            // none may be called anything.
            .name = switch (field.kind) {
                .element, .attribute => validName(field.name orelse field_name, where),
                .text, .self_named => field_name,
            },
            .item = if (field.item) |item| validName(item, where) else null,
            .where = where,
        };
    }
}

/// `std.meta.FieldEnum` builds the enum from scratch on every call, which
/// costs comptime branches in proportion to the number of fields. Asking for
/// it once per field made a wide struct quadratic, and it ran out of quota at
/// a couple of hundred fields. A declaration of a generic type is evaluated
/// once per `T`, so this makes it once.
fn FieldEnumOf(comptime T: type) type {
    return struct {
        pub const E = blk: {
            @setEvalBranchQuota(fieldsBranchQuota(T));
            break :blk std.meta.FieldEnum(T);
        };
    };
}

/// The name a struct is written under when nothing else names it: the one its
/// `xmlFormat` gives, or else the name of the type.
pub fn structName(comptime T: type) []const u8 {
    comptime {
        if (xml.structOptions(T).name) |name| return validName(name, @typeName(T));
        const full = @typeName(T);
        // The scans below spend a branch or more per byte of the name.
        @setEvalBranchQuota(1000 + 20 * full.len);
        const short = if (std.mem.lastIndexOfScalar(u8, full, '.')) |dot| full[dot + 1 ..] else full;
        // An anonymous struct has a generated name, such as `S__struct_123`,
        // which is a valid XML name but never the one that was meant.
        if (!isName(short) or std.mem.indexOf(u8, short, "__struct_") != null) {
            @compileError("xml: " ++ full ++ " has no usable element name; declare `xmlFormat` " ++
                "with a `name`, or use `encodeElement`");
        }
        return short;
    }
}

/// Checks a comptime-known name. Names are written as literals rather than
/// escaped, so one that is not an XML name has to be refused, or it produces
/// a broken document. Zig allows any bytes in an identifier via `@"..."`, so
/// this applies to plain field names too, not only configured ones.
pub fn validName(comptime name: []const u8, comptime where: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(1000 + 20 * name.len);
        if (!isName(name)) {
            @compileError("xml: \"" ++ name ++ "\" (" ++ where ++ ") is not a valid XML name");
        }
        return name;
    }
}

fn checkName(name: []const u8) error{InvalidName}!void {
    if (!isName(name)) return error.InvalidName;
}

/// Whether `name` can be an element or attribute name. ASCII is checked
/// against the XML grammar. Bytes of multi-byte UTF-8 sequences are all let
/// through, since nearly every character beyond ASCII is a name character.
fn isName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!name_start[name[0]]) return false;
    for (name[1..]) |c| {
        if (!name_char[c]) return false;
    }
    return true;
}

const name_start = blk: {
    var table: [256]bool = @splat(false);
    for ('a'..'z' + 1) |c| table[c] = true;
    for ('A'..'Z' + 1) |c| table[c] = true;
    for (0x80..0x100) |c| table[c] = true;
    table['_'] = true;
    table[':'] = true;
    break :blk table;
};

const name_char = blk: {
    var table = name_start;
    for ('0'..'9' + 1) |c| table[c] = true;
    table['-'] = true;
    table['.'] = true;
    break :blk table;
};

/// The attributes a struct's `xmlFormat` adds to every element, as they go
/// into the start tag.
fn constAttributes(comptime T: type, comptime attributes: []const xml.Attribute) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (attributes) |attribute| {
            out = out ++ " " ++ validName(attribute.name, @typeName(T)) ++ "=\"" ++
                escapedLiteral(attribute.value) ++ "\"";
        }
        return out;
    }
}

/// Escapes a comptime-known string for an attribute value.
pub fn escapedLiteral(comptime s: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(1000 + 20 * s.len);
        var out: []const u8 = "";
        for (s) |c| {
            out = out ++ switch (c) {
                '&' => "&amp;",
                '<' => "&lt;",
                '>' => "&gt;",
                '"' => "&quot;",
                '\t' => "&#9;",
                '\n' => "&#10;",
                '\r' => "&#13;",
                0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => @compileError("xml: control character in an attribute value"),
                else => &[_]u8{c},
            };
        }
        return out;
    }
}

/// Inline loops over a container's fields spend comptime branches on every
/// field (checking its name, among other things), and all of it counts against
/// the enclosing function's quota. A struct with a few dozen fields runs past
/// the default of 1000, so functions looping over fields raise it to this.
fn fieldsBranchQuota(comptime T: type) u32 {
    comptime {
        var n: u32 = 2000;
        switch (@typeInfo(T)) {
            .@"struct" => {
                @setEvalBranchQuota(1000 + 20 * std.meta.fieldNames(T).len);
                const fields = compat.structFields(T);
                for (fields) |f| n += 400 + 40 * @as(u32, @intCast(f.name.len));
            },
            .@"union" => {
                @setEvalBranchQuota(1000 + 20 * std.meta.fieldNames(T).len);
                const fields = compat.unionFields(T);
                for (fields) |f| n += 400 + 40 * @as(u32, @intCast(f.name.len));
            },
            else => unreachable,
        }
        if (std.meta.hasFn(T, "xmlFormat")) {
            for (xml.structOptions(T).attributes) |attribute| {
                n += 100 + 40 * @as(u32, @intCast(attribute.name.len + attribute.value.len));
            }
        }
        return n;
    }
}

/// Refuses a list whose items are lists themselves, also when the inner list
/// is behind an optional or a pointer, since those are written the same way.
fn rejectNestedList(comptime Item: type) void {
    comptime {
        var T = Item;
        while (!std.meta.hasFn(T, "xmlWrite")) {
            if (ListChild(T) != null) {
                @compileError("xml: a list of lists has no element to separate the inner lists; wrap " ++
                    @typeName(Item) ++ " in a struct");
            }
            T = switch (@typeInfo(T)) {
                .optional => |opt| opt.child,
                .pointer => |ptr| if (ptr.size == .one) ptr.child else break,
                else => break,
            };
        }
    }
}

/// The item type when `T` is written as a list, and null otherwise. Bytes are
/// text, so a slice or an array of `u8` is not a list.
fn ListChild(comptime T: type) ?type {
    return switch (@typeInfo(T)) {
        .array => |arr| if (arr.child == u8) null else arr.child,
        .pointer => |ptr| switch (ptr.size) {
            .slice => if (ptr.child == u8) null else ptr.child,
            .one => switch (@typeInfo(ptr.child)) {
                .array => |arr| if (arr.child == u8) null else arr.child,
                else => null,
            },
            else => null,
        },
        else => null,
    };
}

// ------------------------------------------------------------------- scalars

/// Formats at the value's own precision, as the shortest decimal that
/// round-trips. Values that are not finite are written the way XML Schema
/// spells them: `NaN`, `INF` and `-INF`.
fn writeFloat(comptime T: type, value: T, noalias w: *Writer) Writer.Error!void {
    const Float = if (T == comptime_float) f64 else T;
    const v: Float = value;
    if (!std.math.isFinite(v)) {
        if (std.math.isNan(v)) return writeAll(w, "NaN");
        return writeAll(w, if (v > 0) "INF" else "-INF");
    }
    // This calls the renderer directly rather than going through
    // `w.print("{}")`, which sizes its scratch buffer for f64 no matter what
    // type it was handed, so a wide f80/f128 value renders as the literal
    // text "(float)". For f32 and f64 the bytes are identical either way.
    var buf: [std.fmt.float.bufferSize(.decimal, Float)]u8 = undefined;
    const rendered = std.fmt.float.render(&buf, v, .{ .mode = .decimal }) catch |err| switch (err) {
        // `bufferSize` is defined as the capacity this mode and type need.
        error.BufferTooSmall => unreachable,
    };
    try writeAll(w, rendered);
}

/// Like `Writer.writeByte`, but with the drain moved out of line, which keeps
/// the function small enough to inline into every caller.
fn writeByte(noalias w: *Writer, byte: u8) Writer.Error!void {
    if (w.end < w.buffer.len) {
        @branchHint(.likely);
        w.buffer[w.end] = byte;
        w.end += 1;
        return;
    }
    return writeAllSlow(w, &.{byte});
}

/// Copies `bytes` into the writer's buffer when they fit, and falls back to
/// `Writer.writeAll` otherwise. `Writer.writeAll` loops over `write`, so the
/// copy goes through an out-of-line `memcpy` even for a few bytes; checking for
/// room first lets the copy inline.
///
/// The writer is `noalias`, here and in `writeByte`. Without it, the compiler
/// has to assume that a byte stored into the buffer may have changed the
/// writer's own fields, and reloads `end` and the buffer after every write.
/// Nothing may change the writer through another pointer during the call.
fn writeAll(noalias w: *Writer, bytes: []const u8) Writer.Error!void {
    if (w.end + bytes.len <= w.buffer.len) {
        @branchHint(.likely);
        @memcpy(w.buffer[w.end..][0..bytes.len], bytes);
        w.end += bytes.len;
        return;
    }
    return writeAllSlow(w, bytes);
}

/// The fallback of the helpers above, for when the bytes do not fit the
/// buffer. Kept out of line so the fast paths stay small enough to inline.
noinline fn writeAllSlow(w: *Writer, bytes: []const u8) Writer.Error!void {
    @branchHint(.cold);
    return w.writeAll(bytes);
}

const digits2: [200]u8 = blk: {
    var t: [200]u8 = undefined;
    for (0..100) |n| {
        t[n * 2] = '0' + n / 10;
        t[n * 2 + 1] = '0' + n % 10;
    }
    break :blk t;
};

/// Writes an integer in decimal, two digits per iteration. When the buffer has
/// room for the longest value of the type, the digits are written straight
/// into it; formatting into a temporary buffer and copying that out is a
/// `memcpy` call per number.
fn writeInt(comptime T: type, value: T, noalias w: *Writer) Writer.Error!void {
    const Int = if (T == comptime_int) i64 else T;
    const info = @typeInfo(Int).int;
    if (info.bits > 64) return w.print("{}", .{value});

    const v: Int = value;
    const neg = v < 0;
    const max_len = comptime countDigits(@abs(std.math.maxInt(Int))) + @intFromBool(info.signedness == .signed);
    if (w.buffer.len - w.end < max_len) {
        @branchHint(.unlikely);
        return w.printInt(v, 10, .lower, .{});
    }

    var x: u64 = @abs(v);
    const len = countDigits(x) + @intFromBool(neg);
    const dest = w.buffer[w.end..][0..len];
    if (neg) dest[0] = '-';
    var i = len;
    while (x >= 100) : (x /= 100) {
        i -= 2;
        dest[i..][0..2].* = digits2[@as(usize, @intCast(x % 100)) * 2 ..][0..2].*;
    }
    if (x < 10) {
        dest[i - 1] = '0' + @as(u8, @intCast(x));
    } else {
        dest[i - 2 ..][0..2].* = digits2[@as(usize, @intCast(x)) * 2 ..][0..2].*;
    }
    w.end += len;
}

fn countDigits(value: u64) usize {
    var count: usize = 1;
    var limit: u64 = 10;
    while (value >= limit) {
        count += 1;
        limit = std.math.mul(u64, limit, 10) catch break;
    }
    return count;
}

// ------------------------------------------------------------------ escaping

/// Bytes that cannot be copied through as they are. In content those are `&`,
/// `<` and `>`, the carriage return, which a parser would otherwise turn into
/// a newline, and the control characters XML cannot hold at all.
const text_special = blk: {
    var table: [256]bool = @splat(false);
    for (0..0x20) |c| table[c] = true;
    table['\t'] = false;
    table['\n'] = false;
    table['&'] = true;
    table['<'] = true;
    table['>'] = true;
    break :blk table;
};

/// In an attribute value the quote ends the value, and a parser replaces a
/// literal tab or newline with a space, so those are written as character
/// references too.
const attr_special = blk: {
    var table = text_special;
    table['\t'] = true;
    table['\n'] = true;
    table['"'] = true;
    break :blk table;
};

/// Writes character data, escaped for an attribute value or for content.
/// Everything that needs no escaping, bytes of multi-byte UTF-8 sequences
/// included, passes through untouched.
///
/// Strings shorter than a vector never reach the vector loop, and most strings
/// in a document are short, so those are escaped inline.
pub inline fn writeEscaped(comptime attr: bool, str: []const u8, noalias w: *Writer, opts: EncodeOptions) EncodeError!void {
    if (str.len >= 16) return writeEscapedLong(attr, str, w, opts);

    const special: *const [256]bool = if (attr) &attr_special else &text_special;
    var cursor: usize = 0;
    for (str, 0..) |c, i| {
        if (!special[c]) continue;
        try writeAll(w, str[cursor..i]);
        try writeEscape(c, w, opts);
        cursor = i + 1;
    }
    try writeAll(w, str[cursor..]);
}

/// Chunks with nothing to escape are emitted as a single run rather than byte
/// by byte.
noinline fn writeEscapedLong(comptime attr: bool, str: []const u8, noalias w: *Writer, opts: EncodeOptions) EncodeError!void {
    const V = @Vector(16, u8);
    const special: *const [256]bool = if (attr) &attr_special else &text_special;

    var cursor: usize = 0;
    var i: usize = 0;
    while (i + 16 <= str.len) {
        const chunk: V = str[i..][0..16].*;
        const markup = (chunk == @as(V, @splat('&'))) | (chunk == @as(V, @splat('<'))) | (chunk == @as(V, @splat('>')));
        const control = chunk < @as(V, @splat(0x20));
        const hits = compat.vectorMask(16, if (attr)
            markup | control | (chunk == @as(V, @splat('"')))
        else
            markup | (control & (chunk != @as(V, @splat('\t'))) & (chunk != @as(V, @splat('\n')))));
        if (hits == 0) {
            i += 16;
            continue;
        }
        const at = i + @ctz(hits);
        try writeAll(w, str[cursor..at]);
        try writeEscape(str[at], w, opts);
        cursor = at + 1;
        i = at + 1;
    }
    while (i < str.len) : (i += 1) {
        const c = str[i];
        if (special[c]) {
            try writeAll(w, str[cursor..i]);
            try writeEscape(c, w, opts);
            cursor = i + 1;
        }
    }
    try writeAll(w, str[cursor..]);
}

fn writeEscape(c: u8, noalias w: *Writer, opts: EncodeOptions) EncodeError!void {
    switch (c) {
        '&' => try writeAll(w, "&amp;"),
        '<' => try writeAll(w, "&lt;"),
        '>' => try writeAll(w, "&gt;"),
        '"' => try writeAll(w, "&quot;"),
        '\t' => try writeAll(w, "&#9;"),
        '\n' => try writeAll(w, "&#10;"),
        '\r' => try writeAll(w, "&#13;"),
        else => switch (opts.invalid_chars) {
            .fail => return error.InvalidCharacter,
            .replace => try writeAll(w, "\u{FFFD}"),
        },
    }
}
