//! Static XML encoding for Zig, driven by your types.
//!
//! Like json.zig and msgpack.zig, everything is comptime-specialized into the
//! type being written: tags and constant attributes are string literals, and
//! there is no runtime schema or document tree. Output goes to a
//! `std.Io.Writer`. There is no parser.

const std = @import("std");

const encode_mod = @import("encode.zig");

pub const EncodeOptions = encode_mod.EncodeOptions;
pub const EncodeError = encode_mod.EncodeError;
pub const Encoder = encode_mod.Encoder;

/// How one struct field, or one variant of a union, is written. A type says
/// so for its fields by declaring
/// `pub fn xmlField(comptime field: std.meta.FieldEnum(@This())) xml.Field`.
/// Fields it does not mention are child elements named after the field.
pub const Field = struct {
    kind: Kind = .element,
    /// The element or attribute name, when it is not the field's own.
    name: ?[]const u8 = null,
    /// For a list written as an element: wrap the items in one element named
    /// after the field, each item inside it being an element of this name.
    /// Without it, a list is written as one element per item, all named after
    /// the field, with nothing around them.
    item: ?[]const u8 = null,

    pub const Kind = enum {
        /// A child element holding the value.
        element,
        /// An attribute of the struct's own element. The value has to be a
        /// scalar or a string. A null optional leaves the attribute out.
        attribute,
        /// Character data directly inside the struct's element, with no
        /// element around it.
        text,
        /// No element is written for the field. The value names its own: a
        /// struct is written under its type's name, a union under its active
        /// tag, and a list of either as one element after another.
        self_named,
    };
};

/// An attribute with a fixed value, such as a namespace declaration.
pub const Attribute = struct {
    name: []const u8,
    value: []const u8,
};

/// A struct changes how it is written by declaring
/// `pub fn xmlFormat() xml.StructOptions`.
pub const StructOptions = struct {
    /// The element name the struct is written under when nothing else names
    /// it: at the root, and in `self_named` fields. Defaults to the name of
    /// the type. A field holding the struct as an ordinary element names the
    /// element instead.
    name: ?[]const u8 = null,
    /// Attributes written on every element of this type, before the ones that
    /// come from fields.
    attributes: []const Attribute = &.{},
    /// Leave out the element of an optional field that is null. When false,
    /// it is written as an empty element. Attributes that are null are always
    /// left out.
    omit_null_fields: bool = true,
};

pub const default_struct_options: StructOptions = .{};

pub fn structOptions(comptime T: type) StructOptions {
    return if (std.meta.hasFn(T, "xmlFormat")) T.xmlFormat() else default_struct_options;
}

/// Writes `value` as an XML document. No whitespace is emitted.
///
/// The value has to name its own root element: a struct is written under the
/// name of its type, or the one its `xmlFormat` gives, and a tagged union
/// under its active tag. Use `encodeElement` for anything else, or to choose
/// the name at the call.
pub fn encode(value: anytype, writer: *std.Io.Writer) EncodeError!void {
    return encodeWithOptions(value, writer, .{});
}

pub fn encodeWithOptions(
    value: anytype,
    writer: *std.Io.Writer,
    options: EncodeOptions,
) EncodeError!void {
    // Anything else that can name its own elements, such as a slice of
    // structs, writes several roots or none, which is not a document.
    comptime {
        var T = @TypeOf(value);
        while (@typeInfo(T) == .pointer and @typeInfo(T).pointer.size == .one) T = @typeInfo(T).pointer.child;
        if (@typeInfo(T) != .@"struct" and @typeInfo(T) != .@"union") {
            @compileError("xml: " ++ @typeName(@TypeOf(value)) ++ " cannot be the root of a document, " ++
                "only a struct or a tagged union can. Use `encodeElement` to give it a name");
        }
    }
    if (options.declaration) try writer.writeAll(encode_mod.xml_declaration);
    return encode_mod.encodeSelfNamed(@TypeOf(value), value, writer, options);
}

/// Writes `value` as an element called `name`.
pub fn encodeElement(
    comptime name: []const u8,
    value: anytype,
    writer: *std.Io.Writer,
    options: EncodeOptions,
) EncodeError!void {
    if (options.declaration) try writer.writeAll(encode_mod.xml_declaration);
    const checked = comptime encode_mod.validName(name, "encodeElement");
    return encode_mod.encodeNamed(@TypeOf(value), value, checked, "", writer, options);
}

/// Encodes into an allocated slice owned by the caller.
pub fn encodeAlloc(gpa: std.mem.Allocator, value: anytype) ![]u8 {
    var buffer: std.Io.Writer.Allocating = .init(gpa);
    errdefer buffer.deinit();
    try encode(value, &buffer.writer);
    return buffer.toOwnedSlice();
}

test {
    _ = encode_mod;
    _ = @import("test.zig");
}
