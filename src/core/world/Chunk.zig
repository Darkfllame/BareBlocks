const Chunk = @This();
const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

pub const side_length = 16;
pub const blocks_per_section = side_length * side_length * side_length;

pub const Section = struct {};
