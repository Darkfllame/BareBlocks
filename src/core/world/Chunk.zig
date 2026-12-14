const Chunk = @This();
const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

pub const side_length = 16;
pub const blocks_per_section = side_length * side_length * side_length;

pub const Section = struct {};

pub fn Palette(comptime T: type, comptime max_elements: usize) type {
    return struct {
        const Self = @This();

        fn newIdNoDupe(self: *Self, gpa: Allocator, state: T) Allocator.Error!Index {
            var it = self.mask.iterator(.{ .kind = .unset });
            if (it.next()) |idx| blk: {
                if (idx >= self.states_len) break :blk;

                self.mask.set(idx);
                self.states[idx] = state;
                return @intCast(idx);
            }

            if (self.states_cap <= self.states_len) {
                const new_cap = self.states_cap + max_unused_states;

                if (gpa.resize(self.states[0..self.states_cap], new_cap)) {
                    self.states_cap = new_cap;
                } else {
                    const new_sl = try gpa.alloc(T, new_cap);
                    @memmove(new_sl[0..self.states_len], self.states[0..self.states_len]);
                    gpa.free(self.states[0..self.states_cap]);
                    self.states = new_sl.ptr;
                    self.states_cap = new_cap;
                }
            }

            const idx: Index = @intCast(self.states_len);
            self.mask.set(idx);
            self.states[idx] = state;
            self.states_len += 1;
            return idx;
        }

        mask: std.bit_set.Array(usize, max_elements),
        states: [*]T,
        states_cap: Size,
        states_len: Size,

        pub const max_unused_states = 16;
        pub const Index = @Int(.unsigned, std.math.log2(max_elements));
        pub const Size = @Int(.unsigned, std.math.log2_int_ceil(u16, max_elements + 1));

        pub const empty = Self{
            .mask = .empty,
            .states = &[0]T{},
            .states_cap = 0,
            .states_len = 0,
        };

        pub fn countUsedStates(self: Self) usize {
            return self.mask.count();
        }

        pub fn copyInto(self: Self, gpa: Allocator, out: *Self) Allocator.Error!void {
            const states_slice = try gpa.alloc(T, self.countUsedStates());
            var states_array = std.ArrayList(T).initBuffer(states_slice);

            var masks = std.bit_set.Array(usize, max_elements).empty;
            masks.setRangeValue(.{
                .start = 0,
                .end = states_slice.len,
            }, true);

            var it = self.mask.iterator(.{});
            while (it.next()) |idx| {
                states_array.appendAssumeCapacity(self.states[idx]);
            }

            out.* = .{
                .mask = masks,
                .states = states_slice.ptr,
                .states_cap = @intCast(states_slice.len),
                .states_len = @intCast(states_slice.len),
            };
        }

        pub fn getAt(self: Self, i: Index) T {
            assert(self.mask.isSet(i));
            return self.states[0..self.states_len][i];
        }

        pub fn setAt(self: Self, i: Index, state: T) void {
            const slice = self.states[0..self.states_len];
            if (builtin.optimize.runtimeSafety() and self.mask.isSet(i)) @panic("Cannot overwrite state");
            slice[i] = state;
        }

        pub fn findOrNewId(self: *Self, gpa: Allocator, state: T) Allocator.Error!struct { Index, bool } {
            var it = self.mask.iterator(.{});
            while (it.next()) |idx| {
                if (self.states[idx] == state) return .{ @as(Index, @intCast(idx)), false };
            }

            return .{ try self.newIdNoDupe(gpa, state), true };
        }

        pub fn newId(self: *Self, gpa: Allocator, state: T) Allocator.Error!Index {
            var it = self.mask.iterator(.{});
            while (it.next()) |idx| {
                if (self.states[idx] == state) @panic("Invalid call to newId");
            }

            return self.newIdNoDupe(gpa, state);
        }

        pub fn removeId(self: *Self, id: Index) void {
            if (builtin.optimize.runtimeSafety() and !self.mask.isSet(id)) std.debug.panic("Index #{d} in palette wasn't valid for removal", .{id});
            self.mask.unset(id);
        }
    };
}
