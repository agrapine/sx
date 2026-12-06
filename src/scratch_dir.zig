//! The directory a compiler process puts its scratch files in.

const std = @import("std");

/// `$TMPDIR` without a trailing `/`, else `/tmp`. The name of a scratch file
/// in it holds an id of the run that makes it, so concurrent runs on one host
/// do not share a path.
pub fn path() []const u8 {
    if (std.c.getenv("TMPDIR")) |raw| {
        const dir = std.mem.trimEnd(u8, std.mem.span(raw), "/");
        if (dir.len > 0) return dir;
    }
    return "/tmp";
}
