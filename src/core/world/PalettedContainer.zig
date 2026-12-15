const PalettedContainer = @This();
const std = @import("std");
const builtin = @import("builtin");
const core = @import("../core.zig");

const IdMap = core.IdMap;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

// Mojang be doing THE MOST bro omg
const CrudeIncrementalIntIdentityHashBiMap = struct {
    const idmap_vtable = IdMap.VTable{
        .getId = getIdImpl,
        .byId = byIdImpl,
        .size = sizeImpl,
    };

    fn getIdImpl(ud: *anyopaque, data: IdMap.Data) IdMap.ID {
        const self: *CrudeIncrementalIntIdentityHashBiMap = @ptrCast(@alignCast(ud));
        if (self.map.get(data)) |idx| {
            assert(idx < @backingInt(IdMap.ID.invalid));
            return @fromBackingInt(idx);
        }
        return null;
    }

    fn byIdImpl(ud: *anyopaque, id: IdMap.ID) ?IdMap.Data {
        const self: *CrudeIncrementalIntIdentityHashBiMap = @ptrCast(@alignCast(ud));
        const idx: usize = @backingInt(id);
        if (idx >= self.by_id.len) return null;
        return self.by_id[idx];
    }

    fn sizeImpl(ud: *anyopaque) usize {
        const self: *CrudeIncrementalIntIdentityHashBiMap = @ptrCast(@alignCast(ud));
        return self.map.count();
    }

    fn nextId(self: *CrudeIncrementalIntIdentityHashBiMap) u32 {
        const old = self.next_id;
        self.next_id += 1;
        return old;
    }

    map: std.AutoHashMapUnmanaged(IdMap.Data, u32),
    by_id: []const IdMap.Data,
    next_id: u32,

    fn init(allocator: Allocator, capacity: usize) Allocator.Error!CrudeIncrementalIntIdentityHashBiMap {
        var self = CrudeIncrementalIntIdentityHashBiMap{
            .map = .empty,
            .by_id = &.{},
            .next_id = 0,
            .size = 0,
        };

        try self.map.ensureTotalCapacity(allocator, capacity);
        errdefer self.map.deinit(allocator);
        self.by_id = try allocator.alloc(IdMap.Data, self.map.capacity()); // should account for max_load_percentage
        errdefer allocator.free(self.by_id);

        return self;
    }

    fn deinit(self: *CrudeIncrementalIntIdentityHashBiMap, allocator: Allocator) void {
        self.map.deinit(allocator);
        allocator.free(self.by_id);
    }

    fn add(self: *CrudeIncrementalIntIdentityHashBiMap, allocator: Allocator, data: IdMap.Data) Allocator.Error!u32 {
        try self.map.ensureUnusedCapacity(allocator, 1);
        if (self.next_id >= self.by_id.len) {
            self.by_id = try allocator.realloc(self.by_id, self.map.capacity());
        }

        const gop = try self.map.getOrPut(allocator, data);
        errdefer comptime unreachable;
        if (gop.found_existing) return gop.value_ptr.*;

        const id = self.nextId();
        gop.value_ptr.* = id;
        self.by_id[id] = data;

        return id;
    }

    fn rehash(self: *CrudeIncrementalIntIdentityHashBiMap) void {
        self.map.rehash(std.hash_map.AutoContext(IdMap.Data){});
    }

    fn idMap(self: *CrudeIncrementalIntIdentityHashBiMap) IdMap {
        return .{
            .userdata = self,
            .vtable = &idmap_vtable,
        };
    }
};

fn createOrReuseData(self: *PalettedContainer, gpa: Allocator, old: ?Data, target_bits: u8) Allocator.Error!Data {
    const config = self.strategy.getConfigurationForBitCount(target_bits);
    if (old) |old_data| if (config.eql(old_data.configuration)) return old_data;

    const palette = try config.createPalette(gpa, &self.strategy, &.{});
    errdefer palette.deinit(config, gpa);

    const storage = if (config.bits_in_memory == 0)
        BitStorage.initZeroBits(self.strategy.entry_count)
    else
        try BitStorage.init(gpa, config.bits_in_memory, self.strategy.entry_count);
    return .{
        .configuration = config,
        .storage = storage,
        .palette = palette,
    };
}

/// `net.minecraft.world.level.chunk.PalettedContainer::onResize` but a bit modified.
fn idFor(self: *PalettedContainer, gpa: Allocator, data: IdMap.Data) u32 {
    const bits = switch (self.data.palette.idFor(self.data.configuration, data)) {
        .id => |id| return id,
        .resize => |bits| bits,
    };

    {
        const old_data = self.data;
        const new_data = try self.createOrReuseData(old_data, bits);
        errdefer new_data.deinit(gpa); // prob unecessary but just in case yk
        new_data.copyFrom(old_data);

        self.data = new_data;
        old_data.deinit(gpa);
    }

    return self.data.palette.idFor(self.data.configuration, data).id;
}

strategy: Strategy,
data: Data,

// About 4 bytes (19 bits) with a 1 byte alignment. Cheap copy.
pub const Configuration = struct {
    fn simple(cmode: CreateMode, bits: u8) Configuration {
        return .{
            .always_repack = false,
            .bits_in_memory = bits,
            .bits_in_storage = bits,
            .create_mode = cmode,
        };
    }

    fn global(bits_in_memory: u8, bits_in_storage: u8) Configuration {
        return .{
            .always_repack = true,
            .bits_in_memory = bits_in_memory,
            .bits_in_storage = bits_in_storage,
            .create_mode = .global,
        };
    }

    always_repack: bool,
    bits_in_memory: u8,
    bits_in_storage: u8,
    create_mode: CreateMode,

    pub const CreateMode = enum { single_value, linear, hashmap, global };

    pub fn createPalette(self: Configuration, allocator: Allocator, strategy: *const Strategy, entries: []const IdMap.Data) Allocator.Error!Palette {
        switch (self.create_mode) {
            .single_value => {
                assert(self.always_repack == false);
                assert(self.bits_in_memory == 0);
                assert(self.bits_in_storage == 0);
                assert(entries.len <= 1);
                return .{ .single_value = if (entries.len == 0) null else entries[0] };
            },
            .linear => {
                assert(self.always_repack == false);
                assert(self.bits_in_memory == self.bits_in_storage);

                const bits = self.bits_in_memory;
                const values_len = @as(usize, 1) << @intCast(bits);
                assert(entries.len <= values_len);

                const values = try allocator.alloc(IdMap.Data, values_len);
                @memcpy(values[0..entries.len], entries);
                @memset(values[entries.len..], IdMap.Data.zero);

                return .{ .linear = .{
                    .values = values,
                    .bits = bits,
                    .size = entries.len,
                } };
            },
            .hashmap => {
                assert(self.always_repack == false);
                assert(self.bits_in_memory == self.bits_in_storage);

                var pal = Palette{ .hashmap = .{
                    .map = .empty,
                    .by_id = &.{},
                    .next_id = 0,
                    .size = 0,
                    .bits = self.bits_in_memory,
                } };

                const hm = &pal.hashmap;

                hm.* = .{
                    .values = try .init(allocator, 1 << self.bits_in_memory),
                    .bits = self.bits_in_memory,
                };
                errdefer hm.values.deinit(allocator);

                for (entries) |value| {
                    hm.values.add(allocator, value) catch unreachable;
                }

                hm.values.rehash();
            },
            .global => return .{ .global = strategy.global_map },
        }
    }

    pub fn eql(self: Configuration, other: Configuration) bool {
        return self.always_repack == other.always_repack and
            self.bits_in_memory == other.bits_in_memory and
            self.bits_in_storage == other.bits_in_storage and
            self.create_mode == other.create_mode;
    }
};

pub const Strategy = struct {
    fn minimumBitsRequiredForDistinctValues(count: usize) u8 {
        return std.math.log2_int_ceil(usize, count);
    }

    global_map: IdMap,
    max_bits_in_memory: u8,
    entry_count: usize,
    mode: Mode,

    pub const Mode = enum(u8) { block_states = 4, biomes = 2 }; // Also represents the `bitsPerAxis` variable.

    pub fn init(global_map: IdMap, mode: Mode) Strategy {
        return .{
            .global_map = global_map,
            .max_bits_in_memory = minimumBitsRequiredForDistinctValues(global_map.size()),
            .bits_per_axis = @backingInt(mode),
            .entry_count = 1 << (@backingInt(mode) * 3),
            .mode = mode,
        };
    }

    pub fn getConfigurationForBitCount(self: *const Strategy, entry_bits: u8) Configuration {
        return switch (self.mode) {
            .block_states => switch (entry_bits) {
                0 => .simple(.single_value, 0),
                1...4 => .simple(.linear, 4),
                5...8 => .simple(.hashmap, entry_bits),
                else => .global(self.max_bits_in_memory, entry_bits),
            },
            .biomes => switch (entry_bits) {
                0 => .simple(.single_value, 0),
                1...3 => .simple(.linear, entry_bits),
                else => .global(self.max_bits_in_memory, entry_bits),
            },
        };
    }

    pub fn getConfigurationForPaletteSize(self: *const Strategy, palette_size: usize) Configuration {
        const bits = minimumBitsRequiredForDistinctValues(palette_size);
        return self.getConfigurationForBitCount(bits);
    }

    pub fn getIndex(self: *const Strategy, x: u32, y: u32, z: u32) usize {
        const shift = @backingInt(self.mode);
        const mask = (@as(u32, 1) << shift) - 1;

        assert((x & mask) == x);
        assert((y & mask) == y);
        assert((z & mask) == z);

        return (((y << shift) | z) << shift) | z;
    }
};

pub const Data = struct {
    configuration: Configuration,
    storage: BitStorage,
    palette: Palette,

    pub fn deinit(self: *Data, allocator: Allocator) void {
        self.storage.deinit(allocator);
        self.palette.deinit(self.configuration, allocator);
    }

    /// Assumes the data in `from` fits in `self`.
    pub fn copyFrom(self: *Data, from: *const Data) void {
        if (from.palette.getSize(from.configuration) == 1) {
            const value = from.palette.valueFor(from.configuration, 0);
            self.storage.fill(self.palette.idFor(self.configuration, value));
            return;
        }

        var last_old_id: ?u32 = null;
        var new_id: ?u32 = null;

        for (0..from.storage.size) |i| {
            const old_id = from.storage.get(i);
            if (old_id != last_old_id) {
                const value = from.palette.valueFor(from.configuration, old_id);
                new_id = self.palette.idFor(self.configuration, value).id;
                last_old_id = old_id;
            }

            self.storage.set(i, new_id.?);
        }
    }
};

pub const BitStorage = struct {
    const short_data = !builtin.optimize.runtimeSafety();
    const BitsData = if (short_data) [*]u64 else []u64;

    const magic = [_][3]u32{
        .{ 0xFFFFFFFF, 0xFFFFFFFF, 0 },
        .{ 0x80000000, 0x00000000, 0 },
        .{ 0x55555555, 0x55555555, 0 },
        .{ 0x80000000, 0x00000000, 1 },
        .{ 0x33333333, 0x33333333, 0 },
        .{ 0x2AAAAAAA, 0x2AAAAAAA, 0 },
        .{ 0x24924924, 0x24924924, 0 },
        .{ 0x80000000, 0x00000000, 2 },
        .{ 0x1C71C71C, 0x1C71C71C, 0 },
        .{ 0x19999999, 0x19999999, 0 },
        .{ 0x1745D174, 0x1745D174, 0 },
        .{ 0x15555555, 0x15555555, 0 },
        .{ 0x13B13B13, 0x13B13B13, 0 },
        .{ 0x12492492, 0x12492492, 0 },
        .{ 0x11111111, 0x11111111, 0 },
        .{ 0x80000000, 0x00000000, 3 },
        .{ 0x0F0F0F0F, 0x0F0F0F0F, 0 },
        .{ 0x0E38E38E, 0x0E38E38E, 0 },
        .{ 0x0D79435E, 0x0D79435E, 0 },
        .{ 0x0CCCCCCC, 0x0CCCCCCC, 0 },
        .{ 0x0C30C30C, 0x0C30C30C, 0 },
        .{ 0x0BA2E8BA, 0x0BA2E8BA, 0 },
        .{ 0x0B21642C, 0x0B21642C, 0 },
        .{ 0x0AAAAAAA, 0x0AAAAAAA, 0 },
        .{ 0x0A3D70A3, 0x0A3D70A3, 0 },
        .{ 0x09D89D89, 0x09D89D89, 0 },
        .{ 0x097B425E, 0x097B425E, 0 },
        .{ 0x09249249, 0x09249249, 0 },
        .{ 0x08D3DCB0, 0x08D3DCB0, 0 },
        .{ 0x08888888, 0x08888888, 0 },
        .{ 0x08421084, 0x08421084, 0 },
        .{ 0x80000000, 0x00000000, 4 },
        .{ 0x07C1F07C, 0x07C1F07C, 0 },
        .{ 0x07878787, 0x07878787, 0 },
        .{ 0x07507507, 0x07507507, 0 },
        .{ 0x071C71C7, 0x071C71C7, 0 },
        .{ 0x06EB3E45, 0x06EB3E45, 0 },
        .{ 0x06BCA1AF, 0x06BCA1AF, 0 },
        .{ 0x06906906, 0x06906906, 0 },
        .{ 0x06666666, 0x06666666, 0 },
        .{ 0x063E7063, 0x063E7063, 0 },
        .{ 0x06186186, 0x06186186, 0 },
        .{ 0x05F417D0, 0x05F417D0, 0 },
        .{ 0x05D1745D, 0x05D1745D, 0 },
        .{ 0x05B05B05, 0x05B05B05, 0 },
        .{ 0x0590B216, 0x0590B216, 0 },
        .{ 0x0572620A, 0x0572620A, 0 },
        .{ 0x05555555, 0x05555555, 0 },
        .{ 0x05397829, 0x05397829, 0 },
        .{ 0x051EB851, 0x051EB851, 0 },
        .{ 0x05050505, 0x05050505, 0 },
        .{ 0x04EC4EC4, 0x04EC4EC4, 0 },
        .{ 0x04D4873E, 0x04D4873E, 0 },
        .{ 0x04BDA12F, 0x04BDA12F, 0 },
        .{ 0x04A7904A, 0x04A7904A, 0 },
        .{ 0x04924924, 0x04924924, 0 },
        .{ 0x047DC11F, 0x047DC11F, 0 },
        .{ 0x0469EE58, 0x0469EE58, 0 },
        .{ 0x0456C797, 0x0456C797, 0 },
        .{ 0x04444444, 0x04444444, 0 },
        .{ 0x04325C53, 0x04325C53, 0 },
        .{ 0x04210842, 0x04210842, 0 },
        .{ 0x04104104, 0x04104104, 0 },
        .{ 0x80000000, 0x00000000, 5 },
    };

    const empty_data = [1]u64{0};

    fn getData(self: *const BitStorage) []u64 {
        const ptr = self.data;
        const estimated_size = @divCeil(self.size, self.values_per_u64);

        if (short_data) return ptr[0..estimated_size];

        assert(ptr.len == estimated_size);
        return ptr;
    }

    fn cellIndex(self: *const BitStorage, bit_index: usize) usize {
        assert(self.bits > 0);
        return (((bit_index *% self.divide_mul) +% self.divide_mul) >> 32) >> @intCast(self.divide_shift);
    }

    data: BitsData,
    size: usize,
    mask: u32,
    divide_mul: u32,
    divide_add: u32,
    divide_shift: u8,
    bits: u8,
    values_per_u64: u8,

    pub fn initZeroBits(size: usize) BitStorage {
        return .{
            .data = if (short_data) empty_data.ptr else empty_data,
            .size = size,
            .mask = 0,
            .divide_mul = 0,
            .divide_add = 0,
            .divide_shift = 0,
            .bits = 0,
            .values_per_u64 = 1,
        };
    }

    pub fn init(allocator: Allocator, bits: u8, size: usize) Allocator.Error!BitStorage {
        assert(bits >= 1 and bits <= 32);

        const data = try allocator.alloc(u64, @divCeil(size * bits, 64));
        @memset(data, 0);

        return initWithData(bits, size, data);
    }

    pub fn initWithData(bits: u8, size: usize, data: []u64) BitStorage {
        assert(bits >= 1 and bits <= 32);
        assert(data.len == @divCeil(size * bits, 64));

        const values_per_u64s = 64 / bits;
        const row = magic[values_per_u64s - 1];

        return .{
            .data = if (short_data) data.ptr else data,
            .size = size,
            .mask = (@as(u32, 1) << @intCast(bits)) - 1,
            .divide_mul = row[0],
            .divide_add = row[1],
            .divide_shift = @intCast(row[2]),
            .bits = bits,
            .values_per_u64 = values_per_u64s,
        };
    }

    pub fn deinit(self: *BitStorage, allocator: Allocator) void {
        if (self.bits == 0) return;

        allocator.free(self.getData());
        self.* = undefined;
    }

    pub fn getAndSet(self: *const BitStorage, index: usize, value: u32) u32 {
        assert(index < self.size);
        assert((value & self.mask) == value);
        if (self.bits == 0) return 0;

        const data = self.getData();

        const cell_idx = self.cellIndex(index);
        const cell_value = data[cell_idx];
        const bit_index = (index - cell_idx * self.values_per_u64) * self.bits;
        const old_value = (cell_value >> bit_index) & self.mask;
        data[cell_idx] = cell_value & ~(self.mask << bit_index) | ((value & self.mask) << bit_index);
        return @truncate(old_value);
    }

    pub inline fn set(self: *const BitStorage, index: usize, value: u32) void {
        _ = self.getAndSet(index, value);
    }

    pub fn fill(self: *const BitStorage, value: u32) void {
        assert((value & self.mask) == value);
        if (self.bits == 0) return;

        const data = self.getData();

        var cell_value = value & self.mask;
        var offset = self.bits;

        while (true) {
            cell_value |= cell_value << @bitCast(offset);
            offset <<= 1;

            if (offset < 64) break;
        }

        @memset(data, cell_value);
    }

    pub fn get(self: *const BitStorage, index: usize) u32 {
        assert(index < self.size);
        if (self.bits == 0) return 0;

        const data = self.getData();

        const cell_idx = self.cellIndex(index);
        const cell_value = data[cell_idx];
        const bit_index = (index - cell_idx * self.values_per_u64) * self.bits;
        return @truncate((cell_value >> bit_index) & self.mask);
    }

    pub const getRaw: fn (*const BitStorage) []const u64 = getData;
};

pub const Palette = union {
    single_value: ?IdMap.Data,
    linear: struct {
        values: []const IdMap.Data,
        bits: u8,
        size: usize,
    },
    hashmap: struct {
        values: CrudeIncrementalIntIdentityHashBiMap,
        bits: u8,
    },
    global: IdMap,

    pub const IdResult = union(enum) {
        id: u32,
        /// bits
        resize: u8,
    };

    pub fn deinit(self: *Palette, config: Configuration, allocator: Allocator) void {
        switch (config.create_mode) {
            .single_value, .global => {},
            .linear => allocator.free(self.linear.values),
            .hash_map => {
                self.hashmap.map.deinit(allocator);
                allocator.free(self.hashmap.by_id);
            },
        }
    }

    pub fn idFor(self: *Palette, config: Configuration, value: IdMap.Data) IdResult {
        switch (config.create_mode) {
            .single_value => {
                if (self.single_value) |sv| if (sv != value) {
                    return .{ .resize = 1 };
                };

                self.single_value = value;
                return .{ .id = 0 };
            },
            .linear => {
                for (self.linear.values, 0..) |data, i| {
                    if (data == value) return .{ .id = @intCast(i) };
                }

                const index = self.linear.size;
                if (index < self.linear.values.len) {
                    self.linear.values[index] = value;
                    self.linear.size += 1;
                    return .{ .id = @intCast(index) };
                } else {
                    return .{ .resize = self.linear.bits + 1 };
                }
            },
            .hashmap => {
                switch (self.hashmap.values.idMap().getId(value)) {
                    _ => |id| return .{ .id = @backingInt(id) },
                    .invalid => {},
                }
                return self.hashmap.values.add(.failing, value) catch .{
                    .resize = self.hashmap.bits + 1,
                };
            },
            .global => .{ .id = switch (self.global.getId(value)) {
                _ => |id| @backingInt(id),
                .invalid => std.debug.panic("Missing Palette entry id for data: {x:0>16}.", .{value.long}),
            } },
        }
    }

    pub fn valueFor(self: *Palette, config: Configuration, id: u32) IdMap.Data {
        switch (config.create_mode) {
            .single_value => if (self.single_value) |sv| {
                if (id == 0) return sv;
            },
            .linear => if (id < self.linear.size) {
                return self.linear.values[id];
            },
            .hashmap => if (self.hashmap.values.idMap().byId(@fromBackingInt(id))) |data| {
                return data;
            },
            .global => if (self.global.byId(@fromBackingInt(id))) |data| return data,
        }
        std.debug.panic("Missing Palette entry for id {d}.", .{id});
    }

    pub fn getSize(self: *Palette, config: Configuration) usize {
        switch (config.create_mode) {
            .single_value => {
                _ = self.single_value.?;
                return 1;
            },
            .linear => return self.linear.size,
            .hasmap => return self.hashmap.values.map.count(),
            .global => return self.global.size(),
        }
    }
};

pub fn init(allocator: Allocator, initial_value: IdMap.Data, strategy: Strategy) PalettedContainer {
    var self = PalettedContainer{
        .strategy = strategy,
        .data = undefined,
    };
    self.data = try self.createOrReuseData(allocator, null, 0);
    _ = self.data.palette.idFor(self.data.configuration, initial_value).id;
}

pub fn deinit(self: *PalettedContainer, allocator: Allocator) void {
    self.data.deinit(allocator);
}

pub fn getAndSet(self: *PalettedContainer, gpa: Allocator, x: u32, y: u32, z: u32, value: IdMap.Data) Allocator.Error!IdMap.Data {
    return self.getAndSetIndex(gpa, self.strategy.getIndex(x, y, z), value);
}

pub fn getAndSetIndex(self: *PalettedContainer, gpa: Allocator, index: usize, value: IdMap.Data) Allocator.Error!IdMap.Data {
    const id = try self.idFor(gpa, value);
    const old_id = self.data.storage.getAndSet(index, id);
    return self.data.palette.valueFor(self.data.configuration, old_id);
}

pub fn set(self: *PalettedContainer, gpa: Allocator, x: u32, y: u32, z: u32, value: IdMap.Data) Allocator.Error!void {
    _ = try self.getAndSet(gpa, x, y, z, value);
}

pub fn setIndex(self: *PalettedContainer, gpa: Allocator, index: usize, value: IdMap.Data) Allocator.Error!void {
    _ = try self.getAndSetIndex(gpa, index, value);
}

pub fn get(self: *const PalettedContainer, x: u32, y: u32, z: u32) IdMap.Data {
    return self.getIndex(self.strategy.getIndex(x, y, z));
}

pub fn getIndex(self: *const PalettedContainer, index: usize) IdMap.Data {
    const id = self.data.storage.get(index);
    return self.data.palette.valueFor(self.data.configuration, id);
}
