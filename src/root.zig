pub const Printer = @import("Printer.zig");

const section = switch (builtin.object_format) {
    .elf => struct {
        const name = config.section_name;
        const start = @extern(*const anyopaque, .{ .name = "__start_" ++ config.section_name });
        const end = @extern(*const anyopaque, .{ .name = "__end_" ++ config.section_name });
    },
    .macho => struct {
        const name = "__TEXT," ++ config.section_name;
        const start = @extern(*const anyopaque, .{ .name = "\x01section$start$__TEXT$" ++ config.section_name });
        const end = @extern(*const anyopaque, .{ .name = "\x01section$end$__TEXT$" ++ config.section_name });
    },
    .coff => struct {
        var start_sym: u8 = 0;
        var end_sym: u8 = 0;

        const name = config.section_name ++ "$M";

        // Can't add an offset to this symbol because it's considered runtime,
        // as it's determined by the linker
        const start: *const anyopaque = @ptrCast(&start_sym);
        const end: *const anyopaque = @ptrCast(&end_sym);

        comptime {
            @export(&start_sym, .{
                .name = "__start___" ++ config.section_name,
                .section = config.section_name ++ "$A",
            });

            @export(&end_sym, .{
                .name = "__stop___" ++ config.section_name,
                .section = config.section_name ++ "$Z",
            });
        }
    },
    else => unreachable,
};

const sctn = struct {
    const ofmt = builtin.object_format;
    const name = switch (ofmt) {
        .macho => "__TEXT," ++ config.section_name,
        .elf => config.section_name,
        .coff => config.section_name ++ "$M",
        else => unreachable,
    };

    const marker_name_start = switch (ofmt) {
        .macho => "\x01section$start$__TEXT$" ++ config.section_name,
        .elf => config.section_marker_start,
        .coff => "__start___" ++ config.section_name ++ "$A",
        else => unreachable,
    };

    const marker_name_end = switch (ofmt) {
        .macho => "\x01section$end$__TEXT$" ++ config.section_name,
        .elf => config.section_marker_end,
        // TODO: might have to change things up, it looks like the suffixes go
        // on the section name that the start/symbol go into
        .coff => "__stop___" ++ config.section_name ++ "$Z",
        else => unreachable,
    };

    const start = @extern(*anyopaque, .{ .name = marker_name_start });
    const end = @extern(*anyopaque, .{ .name = marker_name_end });
};

fn tokenize(comptime fmt: []const u8) []const Tokenizer.Token {
    var tokenizer: Tokenizer = .{
        .fmt = fmt,
        .pos = 0,
    };

    var tokens: []const Tokenizer.Token = &.{};
    while (tokenizer.next() catch unreachable) |token|
        tokens = tokens ++ [_]Tokenizer.Token{token};

    return tokens;
}

/// Struct detailing the exact schema for a
pub const WireInfo = union(enum) {
    bool,
    pointer: struct {
        size: std.lang.Type.Pointer.Size,
        pointee_typename: []const u8,
    },
    int: std.lang.Type.Int,
    float: std.lang.Type.Float,
    repeated: *const WireInfo,
    @"struct": struct {
        field_names: []const []const u8,
        field_wire_info: []const WireInfo,
    },
    @"union": struct {
        field_names: []const []const u8,
        field_wire_info: []const WireInfo,
    },
    optional: *const WireInfo,
    @"enum": struct {
        field_names: []const []const u8,
        backing_int: ?std.lang.Type.Int,
    },

    /// A chunk-based stream. This is an escape hatch for sending custom
    /// `format()` code. Please see `std_format_mode` in the package options.
    /// The mode is set to `disabled`, which will cause a compilation error if
    /// `{f}` is ever used, this prevents pulling in formatting code to the
    /// firmware/executable code. Precisely what `defmt` is trying to prevent.
    stream,

    pub const string: WireInfo = .{
        .repeated = &.{
            .int = .{
                .signedness = .unsigned,
                .bits = 8,
            },
        },
    };

    pub fn from(comptime T: type) WireInfo {
        const ret: WireInfo = switch (@typeInfo(T)) {
            // We should never see comptime int as it will get folded into the
            // static content of the format string.
            .comptime_int => unreachable,
            .comptime_float => unreachable,
            .int => |int| .{ .int = int },
            .float => |float| .{ .float = float },
            .bool => .bool,
            .error_set => string,
            .pointer => |pointer| switch (pointer.size) {
                .one => .{ .pointer = .{ .size = .one, .pointee_typename = @typeName(T) } },
                .many => .{ .pointer = .{ .size = .many, .pointee_typename = @typeName(T) } },
                .c => .{ .pointer = .{ .size = .c, .pointee_typename = @typeName(T) } },
                .slice => .{
                    .repeated = &.from(pointer.child),
                },
            },
            .@"struct" => |st| switch (st.layout) {
                .@"packed" => &.from(st.backing_integer.?),
                else => blk: {
                    var nested: [st.field_names.len]WireInfo = undefined;
                    for (st.field_types, &nested) |t, *info|
                        info.* = .from(t);

                    const copy = nested;
                    break :blk .{
                        .@"struct" = .{
                            .field_names = st.field_names,
                            .field_wire_info = &copy,
                        },
                    };
                },
            },
            // TODO: should probably do more than just this?
            .@"enum" => |en| .{
                .@"enum" = .{
                    .field_names = en.field_names,
                    .backing_int = @typeInfo(en.tag_type).int,
                },
            },
            // TODO:
            .@"union" => .bool,
            else => @compileError(std.fmt.comptimePrint("Type unhandled or unsupported: {s}, info: {}", .{ @typeName(T), @typeInfo(T) })),
        };

        //@compileLog(std.fmt.comptimePrint("{s} -> {}", .{ @typeName(T), ret }));

        return ret;
    }
};

fn lookup_from_elf(
    comptime Elf: type,
    aa: Allocator,
    map: std.Io.File.MemoryMap,
    defmt_section_name: []const u8,
) ![]const PrintInfo {
    const ehdr: *const Elf.Ehdr = @ptrCast(map.memory.ptr);
    const shdrs: []const Elf.Shdr = blk: {
        const ptr: [*]const Elf.Shdr = @ptrCast(@alignCast(&map.memory[ehdr.shoff]));
        break :blk ptr[0..ehdr.shnum];
    };

    const shstrtab = blk: {
        const shdr = shdrs[ehdr.shstrndx];
        const start = shdr.offset;
        const end = shdr.offset + shdr.size;
        break :blk map.memory[start..end];
    };

    const defmt_shndx = for (shdrs, 0..) |shdr, idx| {
        const name: [*:0]const u8 = @ptrCast(&shstrtab[shdr.name]);
        if (std.mem.eql(u8, std.mem.span(name), defmt_section_name))
            break idx;
    } else return error.NoDefmtSection;

    const symtab_shdr = for (shdrs) |shdr| {
        if (shdr.type == .SYMTAB)
            break shdr;
    } else return error.NoSymbolTable;

    const symtab: []const Elf.Sym = blk: {
        const start = symtab_shdr.offset;
        const end = symtab_shdr.offset + symtab_shdr.size;
        break :blk @ptrCast(@alignCast(map.memory[start..end]));
    };

    const strtab = blk: {
        const shdr = shdrs[symtab_shdr.link];
        const start = shdr.offset;
        const end = shdr.offset + shdr.size;
        break :blk map.memory[start..end];
    };

    // Don't know which one we'll hit first. For large symbol tables, we can
    // avoid rescanning things we haven't seen yet.
    var start_sym_idx: ?usize = null;
    var first_defmt_sym_idx: ?usize = null;
    for (symtab, 0..) |sym, idx| {
        if (sym.shndx != defmt_shndx or sym.info.bind != .GLOBAL)
            continue;

        if (sym.info.type == .NOTYPE) {
            start_sym_idx = idx;
            break;
        }

        if (first_defmt_sym_idx == null) {
            first_defmt_sym_idx = idx;
        }
    } else return error.NoStartSym;

    var collector: PrintInfoCollector = .empty;
    defer collector.deinit(aa);

    const start_sym = symtab[start_sym_idx.?];
    const start_idx = first_defmt_sym_idx orelse start_sym_idx.? + 1;
    for (symtab[start_idx..]) |sym| {
        if (sym.shndx != defmt_shndx or sym.info.bind != .GLOBAL)
            continue;

        const id: usize = sym.value - start_sym.value;
        const name: [*:0]const u8 = @ptrCast(&strtab[sym.name]);
        std.log.info("{}: print_info: {s}", .{ id, name });
        const print_info = try std.json.parseFromSliceLeaky(PrintInfo, aa, std.mem.span(name), .{
            .allocate = .alloc_always,
        });

        try collector.add(aa, id, print_info);
    }

    return collector.to_owned_slice(aa);
}

/// Works for any of the supported linking formats, will determine which it is
/// at runtime.
pub fn lookup_from_file(
    aa: Allocator,
    io: std.Io,
    file: std.Io.File,
    defmt_section_name: []const u8,
) ![]const PrintInfo {
    const stat = try file.stat(io);
    var map: std.Io.File.MemoryMap = try .create(io, file, .{
        .len = stat.size,
        .protection = .{
            .write = false,
            .read = true,
        },
    });
    defer map.destroy(io);

    const ident: *const std.elf.Ident = @ptrCast(map.memory.ptr);
    if (std.mem.eql(u8, &ident.magic, std.elf.MAGIC))
        return switch (ident.class) {
            .NONE, _ => error.InvalidClass,
            .@"64" => try lookup_from_elf(std.elf.Elf64, aa, map, defmt_section_name),
            .@"32" => try lookup_from_elf(std.elf.Elf32, aa, map, defmt_section_name),
        };

    const mach_header: *const std.macho.mach_header = @ptrCast(map.memory.ptr);
    if (mach_header.magic == std.macho.MH_MAGIC_64)
        return lookup_from_macho(aa, map, defmt_section_name);

    const super_block: *const std.pdb.SuperBlock = @ptrCast(map.memory.ptr);
    if (std.mem.eql(u8, &super_block.file_magic, std.pdb.SuperBlock.expect_magic))
        return lookup_from_pdb(aa, map, defmt_section_name);

    return error.InvalidLinkFormat;
}

fn lookup_from_pdb(
    aa: Allocator,
    map: std.Io.File.MemoryMap,
    defmt_section_name: []const u8,
) ![]const PrintInfo {
    const sb: *const std.pdb.SuperBlock = @ptrCast(map.memory.ptr);

    const stream_dir: MSF_Stream = .stream_directory(map, sb);
    const dbi: MSF_Stream = .lookup(map, &stream_dir, .dbi);
    const dbi_header: *const std.pdb.DbiStreamHeader = @ptrCast(@alignCast(&map.memory[dbi.offset()]));

    const public: MSF_Stream = .lookup(map, &stream_dir, @fromBackingInt(dbi_header.public_stream_index));
    const psi: *const PublicSymbolIndexStreamHeader = @ptrCast(@alignCast(&map.memory[public.offset()]));
    const public_addr_table_offset = public.offset() + @sizeOf(PublicSymbolIndexStreamHeader) + psi.hash_table_information_bytes_size;
    const public_addr_table_ptr: [*]const u32 = @ptrCast(@alignCast(&map.memory[public_addr_table_offset]));
    const public_addr_table: []const u32 = public_addr_table_ptr[0 .. psi.address_map_byte_size / @sizeOf(u32)];

    const symbols: MSF_Stream = .lookup(map, &stream_dir, @fromBackingInt(dbi_header.sym_record_stream));
    const chunk = try symbols.contiguous(aa, map);

    var collector: PrintInfoCollector = .empty;
    defer collector.deinit(aa);

    const start_marker = try aa.print("__start_{s}", .{defmt_section_name});
    var section_id: ?u16 = null;
    for (public_addr_table) |offset| {
        const sym: *align(1) const CodeviewPublicSymbol = @ptrCast(@alignCast(&chunk[offset]));
        const name = std.mem.span(sym.name());
        if (section_id) |sid| {
            if (sym.section_id == sid and name.len > 0 and name[0] == '{') {
                const print_info = try std.json.parseFromSliceLeaky(PrintInfo, aa, name, .{
                    .allocate = .alloc_always,
                });

                // We need to subtract a byte on COFF because its start marker takes up
                // a byte
                try collector.add(aa, sym.offset_in_section - 1, print_info);
            }
        } else if (std.mem.eql(u8, name, start_marker)) {
            section_id = sym.section_id;
        }
    }

    return collector.to_owned_slice(aa);
}

const PDB_StreamIndex = enum(u32) {
    dbi = 3,
    _,
};

const PublicSymbolIndexStreamHeader = extern struct {
    hash_table_information_bytes_size: u32,
    address_map_byte_size: u32,
    number_of_thunks: u32,
    thunk_bytes_size: u32,
    thunk_table_section_id: u16,
    _padding: u16,
    thunk_table_offset_in_section: u32,
    number_of_sections_in_thunk_section_map: u32,
};

const CodeviewPublicSymbol = packed struct(@Int(.unsigned, 14 * 8)) {
    header: Header,
    flags: packed struct(u32) {
        code: u1,
        function: u1,
        managed_code: u1,
        managed_il_code: u1,
        _reserved: u28,
    },
    offset_in_section: u32,
    section_id: u16,

    const Header = packed struct(u32) {
        length: u16,
        kind: u16,
    };

    /// Assumes you're reading directly from the mapped memory
    fn name(s: *align(1) const CodeviewPublicSymbol) [*:0]const u8 {
        // TODO: fix magic number for size of this struct
        return @ptrFromInt(@intFromPtr(s) + 14);
    }
};

const MSF_Stream = struct {
    blocks: []const u32,
    byte_size: u32,
    block_size: u32,

    fn stream_directory(map: std.Io.File.MemoryMap, sb: *const std.pdb.SuperBlock) MSF_Stream {
        const listing_start = sb.block_map_addr * sb.block_size;
        const listing_count = @divCeil(sb.num_directory_bytes, sb.block_size);
        const stream_dir_listing_ptr: [*]const u32 = @ptrCast(@alignCast(&map.memory[listing_start]));
        const stream_dir_listing = stream_dir_listing_ptr[0..listing_count];
        return .{
            .blocks = stream_dir_listing,
            .block_size = sb.block_size,
            .byte_size = sb.num_directory_bytes,
        };
    }

    fn lookup(
        map: std.Io.File.MemoryMap,
        stream_dir: *const MSF_Stream,
        stream_idx: PDB_StreamIndex,
    ) MSF_Stream {
        const stream_dir_offset = stream_dir.offset();
        const num_streams: *const u32 = @ptrCast(@alignCast(&map.memory[stream_dir_offset]));
        const stream_sizes_offset: usize = @sizeOf(u32) + stream_dir_offset;
        const stream_sizes_ptr: [*]const u32 = @ptrCast(@alignCast(&map.memory[stream_sizes_offset]));
        const stream_sizes = stream_sizes_ptr[0..num_streams.*];

        var stream_blocks_offset: usize = stream_sizes_offset + (num_streams.* * @sizeOf(u32));
        for (0..@backingInt(stream_idx)) |idx| {
            stream_blocks_offset += @divCeil(stream_sizes[idx], stream_dir.block_size) * @sizeOf(u32);
        }

        const blocks_ptr: [*]const u32 = @ptrCast(@alignCast(&map.memory[stream_blocks_offset]));
        return .{
            .blocks = blocks_ptr[0..@divCeil(stream_sizes[@backingInt(stream_idx)], stream_dir.block_size)],
            .block_size = stream_dir.block_size,
            .byte_size = stream_sizes[@backingInt(stream_idx)],
        };
    }

    fn offset(s: *const MSF_Stream) usize {
        return s.blocks[0] * s.block_size;
    }

    fn contiguous(s: *const MSF_Stream, gpa: Allocator, map: std.Io.File.MemoryMap) ![]u8 {
        var tmp: std.ArrayList(u8) = .empty;
        for (s.blocks) |block| {
            const block_offset = block * s.block_size;
            try tmp.appendSlice(gpa, map.memory[block_offset .. block_offset + s.block_size]);
        }

        return tmp.toOwnedSlice(gpa);
    }
};

fn lookup_from_macho(
    aa: Allocator,
    map: std.Io.File.MemoryMap,
    defmt_section_name: []const u8,
) ![]const PrintInfo {
    // counting starts from 1 in macho
    var sect_count: usize = 1;
    var section_start: ?u64 = null;
    var section_idx: ?usize = null;
    var string_table: ?[]const u8 = null;
    var symbol_table: ?[]const std.macho.nlist_64 = null;

    const header: *const std.macho.mach_header_64 = @ptrCast(map.memory.ptr);
    const start = @sizeOf(std.macho.mach_header_64);
    const end = start + header.sizeofcmds;
    const lc_buffer = map.memory[start..end];
    var it: std.macho.LoadCommandIterator = try .init(header, lc_buffer);
    while (try it.next()) |command| {
        switch (command.hdr.cmd) {
            .SEGMENT_64 => blk: {
                const segment = command.cast(std.macho.segment_command_64).?;
                if (!std.mem.eql(u8, "__TEXT", segment.segName())) {
                    sect_count += command.getSections().len;
                    break :blk;
                }

                const sections = command.getSections();
                for (sections) |sect| {
                    defer sect_count += 1;
                    if (!std.mem.eql(u8, defmt_section_name, sect.sectName()))
                        continue;

                    section_idx = sect_count;
                    section_start = sect.addr;
                    break;
                }
            },
            .SYMTAB => {
                const segment = command.cast(std.macho.symtab_command).?;
                string_table = map.memory[segment.stroff .. segment.stroff + segment.strsize];
                symbol_table = @ptrCast(@alignCast(map.memory[segment.symoff .. segment.symoff + (segment.nsyms * @sizeOf(std.macho.nlist_64))]));
            },
            else => {},
        }
    }

    var collector: PrintInfoCollector = .empty;
    defer collector.deinit(aa);

    for (symbol_table.?) |sym| {
        if (sym.n_type.bits.type != .sect)
            continue;

        if (sym.n_sect != section_idx)
            continue;

        if (!sym.n_type.bits.ext)
            continue;

        const id = sym.n_value - section_start.?;
        const name: [*:0]const u8 = @ptrCast(string_table.?[sym.n_strx..].ptr);

        const print_info = try std.json.parseFromSliceLeaky(PrintInfo, aa, std.mem.span(name), .{
            .allocate = .alloc_always,
        });

        try collector.add(aa, id, print_info);
    }

    return collector.to_owned_slice(aa);
}

// This is to collect print infos in an unordered fashion, ensuring that ID
// entries are contiguous by the end of the process. This way the printer has a
// simple slice to index to by ID.
const PrintInfoCollector = struct {
    list: std.ArrayList(PrintInfo) = .empty,
    mask: std.bit_set.Dynamic = .{},

    const empty: PrintInfoCollector = .{};

    fn deinit(c: *PrintInfoCollector, gpa: Allocator) void {
        c.list.deinit(gpa);
        c.mask.deinit(gpa);
    }

    fn add(c: *PrintInfoCollector, gpa: Allocator, id: usize, print_info: PrintInfo) !void {
        if (id < c.mask.bit_length) {
            if (c.mask.isSet(id))
                return error.AlreadySet;
        } else {
            const new_len = id + 1;
            try c.mask.resize(gpa, new_len, false);
            try c.list.resize(gpa, new_len);
        }

        c.mask.set(id);
        c.list.items[id] = print_info;
    }

    fn to_owned_slice(c: *PrintInfoCollector, gpa: Allocator) ![]const PrintInfo {
        if (c.mask.count() != c.mask.bit_length)
            return error.Discontiguous;

        return c.list.toOwnedSlice(gpa);
    }
};

pub const PrintInfo = struct {
    instructions: []const Instruction,
    level: ?std.log.Level = null,
    scope: ?[]const u8 = null,

    pub const Instruction = union(enum) {
        text: []const u8,
        value: struct {
            placeholder: std.fmt.Placeholder,
            wire_info: WireInfo,
        },
    };

    fn validate(pi: *const PrintInfo, comptime Args: type) !void {
        const args_count = @typeInfo(Args).@"struct".field_names.len;

        // If one of the arguments is not used we throw an error
        var mask: std.bit_set.Static(args_count) = .full;

        var idx: usize = 0;
        for (pi.instructions) |insn| switch (insn) {
            .value => |value| switch (value.placeholder.arg) {
                .none => {
                    mask.set(idx);
                    idx += 1;
                },
                .number => |n| mask.set(n),
                .named => |name| for (@typeInfo(Args).@"struct".field_names, 0..) |field_name, field_idx| {
                    if (std.mem.eql(u8, name, field_name)) {
                        mask.set(field_idx);
                        break;
                    }
                },
            },
            .text => {},
        };

        if (mask.count() != args_count) {
            return error.UnusedArguments;
        }
    }

    pub fn write(comptime print_info: PrintInfo, w: *std.Io.Writer, args: anytype) !void {
        comptime print_info.validate(@TypeOf(args)) catch unreachable;

        comptime var idx: usize = 0;
        inline for (print_info.instructions) |insn| switch (insn) {
            .text => {}, // The receiver will know to print.
            .value => |value| {
                switch (value.placeholder.arg) {
                    .none => {
                        switch (value.wire_info) {
                            .pointer => {
                                try w.writeLeb128(@as(usize, @intFromPtr(args[idx])));
                            },
                            .int => {
                                const Int = @TypeOf(args[idx]);
                                const ti = @typeInfo(Int).int;
                                const wire_bits = @divCeil(ti.bits, 8) * 8;
                                const WireInt = @Int(ti.signedness, wire_bits);
                                const wire_int: WireInt = @intCast(args[idx]);
                                try w.writeInt(WireInt, wire_int, .little);
                            },
                            .float => {
                                const Float = @TypeOf(args[idx]);
                                const ti = @typeInfo(Float);
                                const Int = @Int(.unsigned, ti.float.bits);
                                try w.writeInt(Int, @bitCast(args[idx]), .little);
                            },
                            else => unreachable,
                        }

                        idx += 1;
                    },
                    .number => unreachable,
                    .named => unreachable,
                }
            },
        };

        try w.flush();
    }

    fn parse_placeholders(
        comptime tokens: []const Tokenizer.Token,
        comptime Args: type,
        comptime cis: []const comptime_int,
        comptime cfs: []const comptime_float,
    ) []const Instruction {
        var insns: [tokens.len]Instruction = undefined;

        var ci_idx: usize = 0;
        var cf_idx: usize = 0;
        var idx: usize = 0;
        for (tokens, &insns) |token, *insn| {
            insn.* = switch (token) {
                .text => |text| blk: {
                    break :blk .{ .text = text };
                },
                .placeholder => |str| blk: {
                    defer idx += 1;
                    const FieldType = @typeInfo(Args).@"struct".field_types[idx];
                    break :blk switch (@typeInfo(FieldType)) {
                        .comptime_int => inner: {
                            const text = std.fmt.comptimePrint("{" ++ str ++ "}", .{cis[ci_idx]});
                            ci_idx += 1;
                            break :inner .{
                                .text = text,
                            };
                        },
                        .comptime_float => inner: {
                            const text = std.fmt.comptimePrint("{" ++ str ++ "}", .{cfs[ci_idx]});
                            cf_idx += 1;
                            break :inner .{
                                .text = text,
                            };
                        },
                        else => wire_info: {
                            const wire_info: WireInfo = .from(FieldType);
                            break :wire_info .{
                                .value = .{
                                    .placeholder = .parse(str),
                                    .wire_info = wire_info,
                                },
                            };
                        },
                    };
                },
            };
        }

        assert(idx == @typeInfo(Args).@"struct".field_types.len);

        const insns_copy = insns;
        return &insns_copy;
    }

    pub const GenerateOptions = struct {
        level: ?std.log.Level = null,
        scope: ?[]const u8 = null,
    };

    fn generate(
        comptime fmt: [:0]const u8,
        comptime Args: type,
        cis: []const comptime_int,
        cfs: []const comptime_float,
        comptime opts: GenerateOptions,
    ) PrintInfo {
        const tokens = tokenize(fmt);
        const ret: PrintInfo = .{
            .instructions = parse_placeholders(tokens, Args, cis, cfs),
            .level = opts.level,
            .scope = opts.scope,
        };
        ret.validate(Args) catch unreachable;
        return ret;
    }
};

const Tokenizer = struct {
    fmt: []const u8,
    pos: usize,

    const Token = union(enum) {
        text: []const u8,
        placeholder: []const u8,
    };

    fn next(t: *Tokenizer) !?Token {
        const State = enum {
            text,
            placeholder,
        };

        var cur = t.pos;

        state: switch (State.text) {
            .text => {
                if (cur >= t.fmt.len) {
                    defer t.pos = t.fmt.len;

                    if (cur - t.pos > 0)
                        return .{ .text = t.fmt[t.pos..] };

                    return null;
                }

                switch (t.fmt[cur]) {
                    '{' => {
                        if (cur + 1 >= t.fmt.len) {
                            return error.MismatchedOpen;
                        } else if (t.fmt[cur + 1] == '{') {
                            cur += 1;
                            defer t.pos = cur + 1;
                            return .{ .text = t.fmt[t.pos..cur] };
                        }

                        if (cur > t.pos) {
                            defer t.pos = cur;
                            return .{ .text = t.fmt[t.pos..cur] };
                        }

                        cur += 1;
                        t.pos = cur;
                        assert(t.fmt[t.pos] != '{');
                        continue :state .placeholder;
                    },
                    '}' => {
                        if (cur + 1 >= t.fmt.len) {
                            return error.MismatchedClose;
                        } else if (t.fmt[cur + 1] == '}') {
                            cur += 1;
                            defer t.pos = cur + 1;
                            return .{ .text = t.fmt[t.pos..cur] };
                        }

                        return error.MismatchedClose;
                    },
                    else => {
                        cur += 1;
                        continue :state .text;
                    },
                }
            },
            .placeholder => {
                if (cur >= t.fmt.len) {
                    return error.MismatchedOpen;
                }

                switch (t.fmt[cur]) {
                    '{' => {
                        assert(cur - t.pos > 1);
                        return error.MismatchedOpen;
                    },
                    '}' => {
                        defer t.pos = cur + 1;
                        return .{ .placeholder = t.fmt[t.pos..cur] };
                    },
                    else => {
                        cur += 1;
                        continue :state .placeholder;
                    },
                }
            },
        }
    }
};

pub fn log(
    w: *std.Io.Writer,
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime fmt: []const u8,
    args: anytype,
) std.Io.Writer.Error!void {
    // A little hack to ensure fmt has a sentinel in the type
    try print(w, "" ++ fmt, args, .{
        .level = level,
        .scope = std.fmt.comptimePrint("{t}", .{scope}),
    });
}

/// Write binary protocol to writer. It's up to you to figure out how to receive
/// it and format it.
pub fn print(
    w: *std.Io.Writer,
    comptime fmt: [:0]const u8,
    args: anytype,
    comptime opts: PrintInfo.GenerateOptions,
) std.Io.Writer.Error!void {
    const comptime_ints: []const comptime_int = comptime blk: {
        const ti = @typeInfo(@TypeOf(args)).@"struct";
        var count: usize = 0;
        for (ti.field_types) |field_type| {
            if (field_type == comptime_int)
                count += 1;
        }

        var comptime_ints: [count]comptime_int = undefined;
        count = 0;
        for (ti.field_types, 0..) |field_type, i| {
            if (field_type == comptime_int) {
                comptime_ints[count] = args[i];
                count += 1;
            }
        }

        const copy = comptime_ints;
        break :blk &copy;
    };

    const comptime_floats: []const comptime_float = comptime blk: {
        const ti = @typeInfo(@TypeOf(args)).@"struct";
        var count: usize = 0;
        for (ti.field_types) |field_type| {
            if (field_type == comptime_float)
                count += 1;
        }

        var comptime_floats: [count]comptime_float = undefined;
        count = 0;
        for (ti.field_types, 0..) |field_type, i| {
            if (field_type == comptime_float) {
                comptime_floats[count] = args[i];
                count += 1;
            }
        }

        const copy = comptime_floats;
        break :blk &copy;
    };

    const print_info: PrintInfo = comptime .generate(fmt, @TypeOf(args), comptime_ints, comptime_floats, opts);
    const id = register(print_info);
    try write_record(w, id, print_info, args);
}

fn write_record(w: *std.Io.Writer, id: usize, comptime print_info: PrintInfo, args: anytype) !void {
    try w.writeLeb128(id);
    try print_info.write(w, args);
}

fn register(comptime print_info: PrintInfo) u32 {
    const Entry = struct {
        var byte: u8 = undefined;
        const name = blk: {
            @setEvalBranchQuota(config.eval_branch_quota);
            var buf: [config.print_info_size_max]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&buf);
            if (builtin.object_format == .macho)
                writer.writeByte('\x01') catch unreachable;

            std.json.Stringify.value(print_info, .{}, &writer) catch unreachable;
            // Not sure if this will copy it right at comptime.
            const copy = writer.buffered().*;
            break :blk copy;
        };
    };

    @export(&Entry.byte, .{
        .name = &Entry.name,
        .section = section.name,
    });

    _ = std.mem.doNotOptimizeAway(&Entry.byte);

    // This has to be done at runtime because we can't make comptime
    // calculations based off where the linker places things.
    return @as(u32, @intCast(@intFromPtr(&Entry.byte) -
        @intFromPtr(section.start))) -
        // We need to subtract a byte on COFF because its start marker takes up
        // a byte
        switch (builtin.object_format) {
            .coff => 1,
            else => 0,
        };
}

const testing = std.testing;

test "tokenize: empty string" {
    const tokens = comptime tokenize("");
    try testing.expectEqual(0, tokens.len);
}

test "tokenize: just text" {
    const tokens = comptime tokenize("asdf");
    try testing.expectEqual(1, tokens.len);

    try testing.expectEqualStrings("asdf", tokens[0].text);
}

test "tokenize: lone empty placeholder" {
    const tokens = comptime tokenize("{}");
    try testing.expectEqual(1, tokens.len);

    try testing.expectEqualStrings("", tokens[0].placeholder);
}

test "tokenize: placeholder with text" {
    const tokens = comptime tokenize("{abc:123}");
    try testing.expectEqual(1, tokens.len);

    try testing.expectEqualStrings("abc:123", tokens[0].placeholder);
}

test "tokenize: text then placeholder" {
    const tokens = comptime tokenize("asdf{abc:123}");
    try testing.expectEqual(2, tokens.len);

    try testing.expectEqualStrings("asdf", tokens[0].text);
    try testing.expectEqualStrings("abc:123", tokens[1].placeholder);
}

test "tokenize: placeholder then text" {
    const tokens = comptime tokenize("{abc:123}asdf");
    try testing.expectEqual(2, tokens.len);

    try testing.expectEqualStrings("abc:123", tokens[0].placeholder);
    try testing.expectEqualStrings("asdf", tokens[1].text);
}

test "tokenize: text, placeholder, text" {
    const tokens = comptime tokenize("arst{abc:123}asdf");
    try testing.expectEqual(3, tokens.len);

    try testing.expectEqualStrings("arst", tokens[0].text);
    try testing.expectEqualStrings("abc:123", tokens[1].placeholder);
    try testing.expectEqualStrings("asdf", tokens[2].text);
}

test "tokenize: text, empty placeholder, text" {
    const tokens = comptime tokenize("arst{}asdf");
    try testing.expectEqual(3, tokens.len);

    try testing.expectEqualStrings("arst", tokens[0].text);
    try testing.expectEqualStrings("", tokens[1].placeholder);
    try testing.expectEqualStrings("asdf", tokens[2].text);
}

test "tokenize: escaped open bracket" {
    const tokens = comptime tokenize("{{");
    try testing.expectEqual(1, tokens.len);

    try testing.expectEqualStrings("{", tokens[0].text);
}

test "tokenize: escaped close bracket" {
    const tokens = comptime tokenize("}}");
    try testing.expectEqual(1, tokens.len);

    try testing.expectEqualStrings("}", tokens[0].text);
}

test "tokenize: escaped open and close bracket next to eachother" {
    // The way this works, the tokenizer always uses the first bracket. There is
    // a potential optimization here to have fewer tokens, but given that text
    // is ignored on the MCU side, I don't think it's worth the extra
    // complexity.
    const tokens = comptime tokenize("{{}}");
    try testing.expectEqual(2, tokens.len);

    try testing.expectEqualStrings("{", tokens[0].text);
    try testing.expectEqualStrings("}", tokens[1].text);
}

test "tokenize: escaped open bracket surrounded by text" {
    const tokens = comptime tokenize("arst{{asdf");
    try testing.expectEqual(2, tokens.len);

    try testing.expectEqualStrings("arst{", tokens[0].text);
    try testing.expectEqualStrings("asdf", tokens[1].text);
}

test "tokenize: escaped close bracket surrounded by text" {
    const tokens = comptime tokenize("arst}}asdf");
    try testing.expectEqual(2, tokens.len);

    try testing.expectEqualStrings("arst}", tokens[0].text);
    try testing.expectEqualStrings("asdf", tokens[1].text);
}

test "tokenize: escaped open bracket before placeholder" {
    const tokens = comptime tokenize("{{{asdf}");
    try testing.expectEqual(2, tokens.len);

    try testing.expectEqualStrings("{", tokens[0].text);
    try testing.expectEqualStrings("asdf", tokens[1].placeholder);
}

test "tokenize: escaped close bracket after placeholder" {
    const tokens = comptime tokenize("}}{asdf}");
    try testing.expectEqual(2, tokens.len);

    try testing.expectEqualStrings("}", tokens[0].text);
    try testing.expectEqualStrings("asdf", tokens[1].placeholder);
}

fn check_tokens(fmt: []const u8) !void {
    var t: Tokenizer = .{
        .fmt = fmt,
        .pos = 0,
    };

    while (try t.next()) |_| {}
}

test "tokenize: invalid placeholders" {
    try testing.expectError(error.MismatchedOpen, check_tokens("asdf{abc"));
    try testing.expectError(error.MismatchedOpen, check_tokens("asdfabc{"));
    try testing.expectError(error.MismatchedClose, check_tokens("asdfabc}"));
    try testing.expectError(error.MismatchedClose, check_tokens("asdfabc}arst"));
}

test "print_info: empty string" {
    const print_info: PrintInfo = comptime .generate("", @TypeOf(.{}), &.{}, &.{}, .{});
    try testing.expectEqual(0, print_info.instructions.len);
}

test "print_info: zero args" {
    const print_info: PrintInfo = comptime .generate("arst", @TypeOf(.{}), &.{}, &.{}, .{});
    try testing.expectEqual(1, print_info.instructions.len);
}

test "print_info: empty curly" {
    const print_info: PrintInfo = comptime .generate("{}", @TypeOf(.{2}), &.{2}, &.{}, .{});
    try testing.expectEqual(1, print_info.instructions.len);
    try testing.expectEqualStrings("2", print_info.instructions[0].text);
}

fn expect_placeholder(expected: std.fmt.Placeholder, actual: std.fmt.Placeholder) !void {
    try testing.expectEqualStrings(expected.specifier_arg, actual.specifier_arg);
    try testing.expectEqual(expected.fill, actual.fill);
    try testing.expectEqual(expected.alignment, actual.alignment);
    try testing.expectEqual(expected.arg, actual.arg);
    try testing.expectEqual(expected.width, actual.width);
    try testing.expectEqual(expected.precision, actual.precision);
}

fn expect_wire_info(expected: WireInfo, actual: WireInfo) !void {
    const Tag = std.meta.Tag(WireInfo);

    const expected_tag: Tag = expected;
    const actual_tag: Tag = actual;
    try testing.expectEqual(expected_tag, actual_tag);

    switch (expected) {
        .bool => try testing.expectEqual(expected.bool, actual.bool),
        .pointer => {
            try testing.expectEqual(expected.pointer.size, actual.pointer.size);
            try testing.expectEqualStrings(expected.pointer.pointee_typename, actual.pointer.pointee_typename);
        },
        .int => {
            try testing.expectEqual(expected.int.signedness, actual.int.signedness);
            try testing.expectEqual(expected.int.bits, actual.int.bits);
        },
        .float => @panic("TODO"),
        .repeated => try expect_wire_info(expected.repeated.*, actual.repeated.*),
        .@"struct" => @panic("TODO"),
        .@"union" => @panic("TODO"),
        .optional => @panic("TODO"),
        .@"enum" => @panic("TODO"),
        .stream => @panic("TODO"),
    }
}

fn expect_insn(expected: PrintInfo.Instruction, actual: PrintInfo.Instruction) !void {
    const Tag = std.meta.Tag(PrintInfo.Instruction);

    const expected_tag: Tag = expected;
    const actual_tag: Tag = actual;
    try testing.expectEqual(expected_tag, actual_tag);

    switch (expected) {
        .text => try testing.expectEqualStrings(expected.text, actual.text),
        .value => {
            try expect_placeholder(expected.value.placeholder, actual.value.placeholder);
            try expect_wire_info(expected.value.wire_info, actual.value.wire_info);
        },
    }
}

test "print_info: pointer" {
    var i: u32 = 5;
    const print_info: PrintInfo = comptime .generate("{*}", @TypeOf(.{&i}), &.{}, &.{}, .{});
    try testing.expectEqual(1, print_info.instructions.len);
    try expect_insn(.{
        .value = .{
            .placeholder = .{
                .specifier_arg = "*",
                .fill = ' ',
                .alignment = .right,
                .arg = .none,
                .width = .none,
                .precision = .none,
            },
            .wire_info = .{
                .pointer = .{
                    .size = .one,
                    .pointee_typename = "*u32",
                },
            },
        },
    }, print_info.instructions[0]);
}

test "print_info: debug build repro" {
    const memory: []align(std.heap.page_size_min) u8 = undefined;
    const e: error{OutOfMemory} = error.OutOfMemory;
    const print_info: PrintInfo = comptime .generate("failed to unmap {d} bytes at {*}: {t}", @TypeOf(.{ memory.len, memory.ptr, e }), &.{}, &.{}, .{});
    try testing.expectEqual(6, print_info.instructions.len);
    try expect_insn(.{ .text = "failed to unmap " }, print_info.instructions[0]);
    try expect_insn(.{ .value = .{
        .placeholder = .{
            .specifier_arg = "d",
            .fill = ' ',
            .alignment = .right,
            .arg = .none,
            .width = .none,
            .precision = .none,
        },
        .wire_info = .{
            .int = .{
                .signedness = .unsigned,
                .bits = @bitSizeOf(usize),
            },
        },
    } }, print_info.instructions[1]);
    try expect_insn(.{ .text = " bytes at " }, print_info.instructions[2]);
    try expect_insn(.{ .value = .{
        .placeholder = .{
            .specifier_arg = "*",
            .fill = ' ',
            .alignment = .right,
            .arg = .none,
            .width = .none,
            .precision = .none,
        },
        .wire_info = .{
            .pointer = .{
                .size = .many,
                .pointee_typename = std.fmt.comptimePrint("[*]align({}) u8", .{std.heap.page_size_min}),
            },
        },
    } }, print_info.instructions[3]);
    try expect_insn(.{ .text = ": " }, print_info.instructions[4]);
    try expect_insn(.{ .value = .{
        .placeholder = .{
            .specifier_arg = "t",
            .fill = ' ',
            .alignment = .right,
            .arg = .none,
            .width = .none,
            .precision = .none,
        },
        .wire_info = .string,
    } }, print_info.instructions[5]);
}

test "Printer: static text ellision" {
    // The point of this test is to demonstrate that fixed text within a print
    // statement will not be communicated over the wire, yet is still printed by
    // the printer.

    const id: u32 = 5;
    const print_info: PrintInfo = comptime .generate("asdf{}b", @TypeOf(.{@as(u16, 10)}), &.{}, &.{}, .{});

    var wire_buf: [80]u8 = undefined;
    var wire: std.Io.Writer = .fixed(&wire_buf);

    // We need to ensure that the argument is considered a u16 so that it
    // matches the args type above. A comptime_int is spec'd to get embedded in
    // the static text so that it doesn't need to get sent over the wire.
    try write_record(&wire, id, print_info, .{@as(u16, 4)});

    // When this serialized, I expect it to send two byts, the single Leb128 ID
    // followed by the two bytes that make up the u16.
    try testing.expectEqual(3, wire.buffered().len);
    try testing.expectEqual(5, wire.buffered()[0]);
    // little endian u16 4
    try testing.expectEqual(4, wire.buffered()[1]);
    try testing.expectEqual(0, wire.buffered()[2]);

    var output_buf: [80]u8 = undefined;
    var output: std.Io.Writer = .fixed(&output_buf);
    var reader: std.Io.Reader = .fixed(wire.buffered());

    var printer: Printer = .{
        .reader = &reader,
        .lookup = &.{
            // Some padding so we can have a non zero ID
            comptime .generate("", @TypeOf(.{}), &.{}, &.{}, .{}),
            comptime .generate("", @TypeOf(.{}), &.{}, &.{}, .{}),
            comptime .generate("", @TypeOf(.{}), &.{}, &.{}, .{}),
            comptime .generate("", @TypeOf(.{}), &.{}, &.{}, .{}),
            comptime .generate("", @TypeOf(.{}), &.{}, &.{}, .{}),
            print_info,
        },
    };

    try printer.process_record(&output);
    try testing.expectEqualStrings("asdf4b", output.buffered());
}

test "Printer: comptime_int ellision" {
    const id: u32 = 5;
    const print_info: PrintInfo = comptime .generate("asdf{}b", @TypeOf(.{4}), &.{4}, &.{}, .{});

    var wire_buf: [80]u8 = undefined;
    var wire: std.Io.Writer = .fixed(&wire_buf);

    // We need to ensure that the argument is considered a u16 so that it
    // matches the args type above. A comptime_int is spec'd to get embedded in
    // the static text so that it doesn't need to get sent over the wire.
    try write_record(&wire, id, print_info, .{4});

    // When this serialized, I expect it to send two byts, the single Leb128 ID
    // followed by the two bytes that make up the u16.
    try testing.expectEqual(1, wire.buffered().len);
    try testing.expectEqual(5, wire.buffered()[0]);

    var output_buf: [80]u8 = undefined;
    var output: std.Io.Writer = .fixed(&output_buf);
    var reader: std.Io.Reader = .fixed(wire.buffered());

    var printer: Printer = .{
        .reader = &reader,
        .lookup = &.{
            // Some padding so we can have a non zero ID
            comptime .generate("", @TypeOf(.{}), &.{}, &.{}, .{}),
            comptime .generate("", @TypeOf(.{}), &.{}, &.{}, .{}),
            comptime .generate("", @TypeOf(.{}), &.{}, &.{}, .{}),
            comptime .generate("", @TypeOf(.{}), &.{}, &.{}, .{}),
            comptime .generate("", @TypeOf(.{}), &.{}, &.{}, .{}),
            print_info,
        },
    };

    try printer.process_record(&output);
    try testing.expectEqualStrings("asdf4b", output.buffered());
}

/// This test compares the formatted output of a value and specifier between
/// defmt and the standard library.
fn test_std_format(comptime specifier: []const u8, value: anytype) !void {
    const fmt = "{" ++ specifier ++ "}";
    const args = .{value};
    const print_info: PrintInfo = comptime .generate(fmt, @TypeOf(args), &.{}, &.{}, .{});

    var expected: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer expected.deinit();

    try expected.writer.print(fmt, args);

    var actual: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer actual.deinit();

    var wire: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer wire.deinit();

    try print_info.write(&wire.writer, args);
    var reader: std.Io.Reader = .fixed(wire.writer.buffered());
    try Printer.format_stream(&print_info, &reader, &actual.writer);

    try std.testing.expectEqualStrings(expected.writer.buffered(), actual.writer.buffered());
}

test "fuzz: std print int comparison" {
    try std.testing.fuzz({}, fuzz_print_int, .{});
}

test "fuzz: std print float comparison" {
    try std.testing.fuzz({}, fuzz_print_float, .{});
}

fn fuzz_print_float(_: void, smith: *std.testing.Smith) !void {
    std.testing.log_level = .info;
    defer std.testing.log_level = .err;
    const fmts: []const []const u8 = &.{
        "",
        "d",
        "e",
        "E",
        // TODO: hex printing
        //"x",
        //"X",
    };

    const types: []const type = &.{
        f16,
        f32,
        f64,
        f80,
        f128,
    };

    const fmt_idx = smith.index(fmts.len);
    const type_idx = smith.index(types.len);

    inline for (types, 0..) |float_type, i| {
        inline for (fmts, 0..) |fmt, j| {
            if (type_idx == i and fmt_idx == j) {
                const value = smith.value(float_type);
                try test_std_format(fmt, value);
            }
        }
    }
}

fn fuzz_print_int(_: void, smith: *std.testing.Smith) !void {
    const Type = enum {
        int,
    };

    const TableEntry = struct { Type, []const u8 };
    const table: []const TableEntry = &.{
        .{ .int, "" },
        .{ .int, "d" },
        .{ .int, "b" },
        .{ .int, "o" },
        .{ .int, "x" },
        .{ .int, "X" },
    };

    // just up to 64 for now
    const bits = @as(u7, smith.value(u6)) + 1;
    const signedness = smith.value(std.lang.Signedness);
    const case = smith.index(table.len);

    switch (bits) {
        0 => unreachable,
        65...127 => {},
        inline else => |bit_count| switch (signedness) {
            inline else => |sign| {
                const Int = @Int(sign, bit_count);
                inline for (table, 0..) |entry, i| {
                    if (i == case) {
                        const value = smith.value(Int);
                        const fmt = comptime entry[1];

                        try test_std_format(fmt, value);
                    }
                }
            },
        },
    }
}

test "snapshot" {}

test {
    _ = Printer;
}

const config = @import("config");
const builtin = @import("builtin");

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
