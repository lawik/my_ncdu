// SPDX-License-Identifier: MIT

// Directory listing for macOS using getattrlistbulk(2), which returns the
// entries of a directory together with their attributes in one system call,
// instead of a readdir() followed by a stat() for every single entry.
//
// The attributes requested are exactly what scan.statAt() gets from stat();
// they have been checked field by field against stat() on APFS.

const std = @import("std");
const sink = @import("sink.zig");
const model = @import("model.zig");
const util = @import("util.zig");
const c = @import("c.zig").c;

pub const Entry = struct {
    name: [:0]const u8,
    // Used by scan.zig for the readdir() path on other systems.
    generic_name: []const u8 = "",
    // Null if the attributes could not be read in bulk, or should come from
    // stat() anyway (mount points); the caller then falls back to stat().
    stat: ?sink.Stat,
    symlink: bool,
};

// Large enough for a few hundred entries per call. One buffer is allocated
// per directory being read, so this is multiplied by the directory depth
// times the number of threads.
const buf_size = 32 * 1024;

const attrs = c.struct_attrlist{
    .bitmapcount = c.ATTR_BIT_MAP_COUNT,
    .reserved = 0,
    .commonattr = c.ATTR_CMN_RETURNED_ATTRS | c.ATTR_CMN_NAME | c.ATTR_CMN_ERROR | c.ATTR_CMN_DEVID
        | c.ATTR_CMN_OBJTYPE | c.ATTR_CMN_MODTIME | c.ATTR_CMN_OWNERID | c.ATTR_CMN_GRPID
        | c.ATTR_CMN_ACCESSMASK | c.ATTR_CMN_FLAGS | c.ATTR_CMN_FILEID,
    .volattr = 0,
    // Only the group matching the type of an entry is returned.
    .dirattr = c.ATTR_DIR_MOUNTSTATUS | c.ATTR_DIR_ALLOCSIZE | c.ATTR_DIR_DATALENGTH,
    .fileattr = c.ATTR_FILE_LINKCOUNT | c.ATTR_FILE_TOTALSIZE | c.ATTR_FILE_ALLOCSIZE,
    .forkattr = 0,
};
// Pack all requested attributes of the entry's group, so that each entry has
// a fixed layout; FSOPT_NOFOLLOW to describe symlinks rather than targets.
const options: u64 = c.FSOPT_PACK_INVAL_ATTRS | c.FSOPT_NOFOLLOW;

const SF_DATALESS = 0x40000000; // <sys/stat.h>

// enum vtype from <sys/vnode.h>, which Zig's bundled macOS headers lack.
const VREG = 1;
const VDIR = 2;
const VBLK = 3;
const VCHR = 4;
const VLNK = 5;
const VSOCK = 6;
const VFIFO = 7;

pub const Lister = struct {
    buf: ?[]u8 = null,
    pos: usize = 0,
    left: usize = 0,
    done: bool = false,

    pub fn deinit(self: *Lister, alloc: std.mem.Allocator) void {
        if (self.buf) |b| alloc.free(b);
        self.buf = null;
    }

    pub fn next(self: *Lister, alloc: std.mem.Allocator, fd: std.posix.fd_t) !?Entry {
        while (self.left == 0) {
            if (self.done) return null;
            // (malloc()'s alignment is plenty, fields are read bytewise)
            const buf = self.buf orelse blk: {
                const b = alloc.alloc(u8, buf_size) catch unreachable;
                self.buf = b;
                break :blk b;
            };
            var al = attrs;
            const n = c.getattrlistbulk(fd, &al, buf.ptr, buf.len, options);
            if (n < 0) return error.ReadError;
            if (n == 0) {
                self.done = true;
                return null;
            }
            self.left = @intCast(n);
            self.pos = 0;
        }
        self.left -= 1;
        const b = self.buf.?;
        const e = b[self.pos..];
        const len = rd(u32, e, 0);
        self.pos += len;
        return parse(e[0..len]);
    }
};

fn rd(comptime T: type, b: []const u8, off: usize) T {
    return std.mem.readInt(T, b[off..][0..@sizeOf(T)], @import("builtin").cpu.arch.endian());
}

// Entry layout, given the attributes requested above:
//    0  u32              length of this entry
//    4  attribute_set_t  returned attributes (5x u32)
//   24  u32              error
//   28  attrreference_t  name (i32 offset relative to this field, u32 length incl. NUL)
//   36  dev_t            device
//   40  fsobj_type_t     object type
//   44  timespec         modification time (i64 sec, i64 nsec)
//   60  uid_t, gid_t, u32 access mask, u32 flags
//   76  u64              file id (inode number)
//   84  directories: u32 mount status, off_t allocated size, off_t data length
//       others:      u32 link count, off_t total size, off_t allocated size
fn parse(e: []const u8) Entry {
    const name_off: usize = @intCast(@as(i64, 28) + rd(i32, e, 28));
    const name_len = rd(u32, e, 32);
    const name: [:0]const u8 = if (name_len > 0 and name_off + name_len <= e.len) e[name_off .. name_off + name_len - 1 :0] else "";

    const returned = rd(u32, e, 4);
    const objtype = rd(u32, e, 40);
    const symlink = objtype == VLNK;
    if (rd(u32, e, 24) != 0 or returned & c.ATTR_CMN_OBJTYPE == 0 or returned & c.ATTR_CMN_FILEID == 0 or e.len < 104)
        return .{ .name = name, .stat = null, .symlink = symlink };

    const is_dir = objtype == VDIR;
    // A mount point is listed with the attributes of the directory it covers;
    // stat() gives those of the mounted file system, which is what we want.
    if (is_dir and rd(u32, e, 84) & c.DIR_MNTSTATUS_MNTPOINT != 0)
        return .{ .name = name, .stat = null, .symlink = false };

    const nlink: u32 = if (is_dir) 1 else rd(u32, e, 84);
    const alloc_size: u64 = @bitCast(rd(i64, e, if (is_dir) 88 else 96));
    const size: u64 = @bitCast(rd(i64, e, if (is_dir) 96 else 88));
    const mode: u32 = typeBits(objtype) | (rd(u32, e, 68) & 0o7777);

    return .{ .name = name, .symlink = symlink, .stat = .{
        .etype = if (is_dir) .dir
            else if (nlink > 1) .link
            else if (objtype != VREG) .nonreg
            else .reg,
        .blocks = util.castClamp(model.Blocks, (alloc_size +| 511) / 512),
        .size = size,
        .dev = @as(u32, @bitCast(rd(i32, e, 36))),
        .ino = rd(u64, e, 76),
        .nlink = util.castClamp(u31, nlink),
        .ext = .{
            .pack = .{ .hasmtime = true, .hasuid = true, .hasgid = true, .hasmode = true },
            .mtime = util.castClamp(u64, rd(i64, e, 44)),
            .uid = rd(u32, e, 60),
            .gid = rd(u32, e, 64),
            .mode = util.castTruncate(u16, mode),
        },
        .dataless = rd(u32, e, 72) & SF_DATALESS != 0,
    } };
}

fn typeBits(objtype: u32) u32 {
    const S = std.posix.S;
    return switch (objtype) {
        VREG => S.IFREG,
        VDIR => S.IFDIR,
        VLNK => S.IFLNK,
        VBLK => S.IFBLK,
        VCHR => S.IFCHR,
        VSOCK => S.IFSOCK,
        VFIFO => S.IFIFO,
        else => 0,
    };
}
