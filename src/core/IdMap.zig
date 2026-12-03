const IdMap = @This();
const std = @import("std");

userdata: *anyopaque,
vtable: *const VTable,

pub const ID = enum(u32) { invalid = std.math.maxInt(u32), _ };

/// 64 bits of data asociated with an `ID`.
pub const Data = packed union {
    ptr: ?*anyopaque,
    byte: u8,
    bytes: [8]u8,
    short: u16,
    shorts: [4]u16,
    int: u32,
    ints: [2]u32,
    long: u64,

    pub const zero = Data{.long=0};
};

pub const VTable = struct {
    getId: *const fn (userdata: *anyopaque, Data) ID,
    byId: *const fn (userdata: *anyopaque, ID) ?Data,
    size: *const fn (userdata: *anyopaque) usize,
};

pub fn getId(self: IdMap, thing: Data) ID {
    return self.vtable.getId(self.userdata, thing);
}

pub fn byId(self: IdMap, id: ID) ?Data {
    return self.vtable.byId(self.userdata, id);
}

pub fn size(self: IdMap) usize {
    return self.vtable.size(self.userdata);
}