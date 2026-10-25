const std = @import("std");

/// Errors raised for a malformed escape in a string or char literal.
pub const EscapeError = error{
    BadEscape,
    BadHexEscape,
    BadUnicodeEscape,
    CodePointOutOfRange,
    SurrogateCodePoint,
};

/// One escape: the byte or Unicode scalar it denotes and the raw bytes it spans.
const Escape = struct {
    value: union(enum) { byte: u8, scalar: u21 },
    consumed: usize,
};

/// Decode the escape `raw` opens with (`raw[0]` is the backslash); `quote` is
/// the literal's own quote. `\xNN` takes one or two hex digits and
/// denotes that byte; `\u{X}` denotes a Unicode scalar.
fn decodeEscape(raw: []const u8, quote: u8) EscapeError!Escape {
    if (raw.len < 2) return error.BadEscape;
    const c = raw[1];
    const byte: u8 = switch (c) {
        'n' => '\n',
        't' => '\t',
        'r' => '\r',
        '\\' => '\\',
        '0' => 0,
        'x' => {
            var n: usize = 0;
            while (n < 2 and 2 + n < raw.len and std.ascii.isHex(raw[2 + n])) n += 1;
            if (n == 0) return error.BadHexEscape;
            const v = std.fmt.parseInt(u8, raw[2 .. 2 + n], 16) catch return error.BadHexEscape;
            return .{ .value = .{ .byte = v }, .consumed = 2 + n };
        },
        'u' => {
            if (raw.len < 4 or raw[2] != '{') return error.BadUnicodeEscape;
            const end = std.mem.indexOfScalarPos(u8, raw, 3, '}') orelse return error.BadUnicodeEscape;
            const digits = raw[3..end];
            if (digits.len == 0 or digits.len > 6) return error.BadUnicodeEscape;
            const v = std.fmt.parseInt(u21, digits, 16) catch return error.BadUnicodeEscape;
            if (v > 0x10FFFF) return error.CodePointOutOfRange;
            if (v >= 0xD800 and v <= 0xDFFF) return error.SurrogateCodePoint;
            return .{ .value = .{ .scalar = v }, .consumed = end + 1 };
        },
        else => if (c == quote) c else return error.BadEscape,
    };
    return .{ .value = .{ .byte = byte }, .consumed = 2 };
}

/// Process escape sequences in a raw string literal.
pub fn unescapeString(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var result = try allocator.alloc(u8, raw.len);
    var i: usize = 0;
    var j: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '\\') {
            const e = try decodeEscape(raw[i..], '"');
            switch (e.value) {
                .byte => |b| {
                    result[j] = b;
                    j += 1;
                },
                .scalar => |v| j += std.unicode.utf8Encode(v, result[j..]) catch unreachable,
            }
            i += e.consumed;
        } else {
            result[j] = raw[i];
            j += 1;
            i += 1;
        }
    }
    return result[0..j];
}

/// Check every escape of a raw string literal.
pub fn checkString(raw: []const u8) EscapeError!void {
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '\\') {
            i += (try decodeEscape(raw[i..], '"')).consumed;
        } else {
            i += 1;
        }
    }
}

pub const Literal = enum { string, char };

/// A short human-readable reason for an `EscapeError` in a `literal`.
pub fn escapeReason(err: EscapeError, literal: Literal) []const u8 {
    return switch (err) {
        error.BadEscape => switch (literal) {
            .string => "unknown escape sequence in string literal",
            .char => "unknown escape sequence in char literal",
        },
        error.BadHexEscape => "malformed \\xNN escape (expect 1-2 hex digits)",
        error.BadUnicodeEscape => "malformed \\u{...} escape (expect 1-6 hex digits in braces)",
        error.CodePointOutOfRange => "unicode code point out of range (max U+10FFFF)",
        error.SurrogateCodePoint => "unicode surrogate code points (U+D800..U+DFFF) are not allowed",
    };
}

/// Errors raised by `decodeCharLiteral` for a malformed `'...'` literal.
pub const CharLiteralError = EscapeError || error{
    Empty,
    TooManyCharacters,
    UnterminatedEscape,
};

/// Decode the INNER body of a `'...'` char literal (the text between the
/// quotes, already stripped) into its integer code point.
///
/// Exactly one logical character is accepted: a single raw byte, one `\xNN`,
/// or one `\u{XXXX}`. Anything else (`''`, `'ab'`, a stray `\` at EOF, an
/// unknown escape, an overlong `\u{}` value, or a surrogate) is an error.
///
/// A raw non-ASCII byte (e.g. the UTF-8 bytes of `'é'`) is accepted as
/// "one raw byte" only when the body is a single byte; a multi-byte raw
/// sequence is `TooManyCharacters`. `\u{...}` is the way to spell an
/// arbitrary Unicode scalar regardless of its UTF-8 length.
pub fn decodeCharLiteral(raw: []const u8) CharLiteralError!i64 {
    if (raw.len == 0) return error.Empty;

    if (raw[0] == '\\') {
        if (raw.len < 2) return error.UnterminatedEscape;
        const e = try decodeEscape(raw, '\'');
        if (e.consumed != raw.len) return error.TooManyCharacters;
        return switch (e.value) {
            .byte => |b| b,
            .scalar => |v| v,
        };
    }

    // Raw byte(s) case: the body is a literal source character (no escape).
    // A single Unicode scalar may encode as 1–4 UTF-8 bytes, so decode the
    // whole body as UTF-8 and accept it iff it yields exactly one code point.
    // `''` (empty) and `'ab'`/`'éx'` (more than one scalar) reject; invalid
    // UTF-8 rejects as a bad escape.
    if (raw.len == 1) return @intCast(raw[0]); // fast path: ASCII / single byte
    const view = std.unicode.Utf8View.init(raw) catch return error.BadEscape;
    var it = view.iterator();
    const cp = it.nextCodepoint() orelse return error.Empty;
    if (it.nextCodepoint() != null) return error.TooManyCharacters;
    if (cp > 0x10FFFF) return error.CodePointOutOfRange;
    if (cp >= 0xD800 and cp <= 0xDFFF) return error.SurrogateCodePoint;
    return @intCast(cp);
}

/// A short human-readable reason for a `CharLiteralError`, used by the
/// parser when surfacing `invalid char literal: <reason>`.
pub fn charLiteralReason(err: CharLiteralError) []const u8 {
    return switch (err) {
        error.Empty => "empty char literal",
        error.TooManyCharacters => "too many characters in char literal",
        error.UnterminatedEscape => "unterminated escape in char literal",
        else => |e| escapeReason(@errorCast(e), .char),
    };
}
