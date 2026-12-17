// SPDX-FileCopyrightText: Yorhel <projects@yorhel.nl>
// SPDX-License-Identifier: MIT

const std = @import("std");
const main = @import("main.zig");
const model = @import("model.zig");
const ui = @import("ui.zig");
const browser = @import("browser.zig");
const scan = @import("scan.zig");
const sink = @import("sink.zig");
const mem_sink = @import("mem_sink.zig");
const util = @import("util.zig");
const git = @import("git.zig");
const c = @import("c.zig").c;

var parent: *model.Dir = undefined;
var entry: *model.Entry = undefined;
var next_sel: ?*model.Entry = undefined; // Which item to select if deletion succeeds
var state: enum { confirm, busy, err } = .confirm;
var confirm: enum { yes, no, ignore } = .no;
var error_option: enum { abort, ignore, all } = .abort;
var error_code: anyerror = undefined;

// Deleting several entries in one go, used for cleaning dependency directories.
pub const Target = struct { parent: *model.Dir, entry: *model.Entry };
var multi: std.ArrayListUnmanaged(Target) = .empty;
var multi_idx: usize = 0;
var multi_total: u64 = 0; // displayed size of all targets
var multi_sel: ?*model.Entry = null; // browser item the targets are in

// "don't ask me again" applies to the kind of deletion it was chosen for.
// For the dependency cleaner that's all of its confirmations, including the
// warnings about changed git checkouts in dependencies. For other deletions it
// turns off main.config.confirm_delete, and when the dialog showed a git
// warning, also stops git warnings from forcing a confirmation.
var confirm_git = true;
var confirm_clean = true;
var git_warning_shown = false; // the confirmation on screen has git lines

pub fn setup(p: *model.Dir, e: *model.Entry, n: ?*model.Entry) void {
    multi.clearRetainingCapacity();
    parent = p;
    entry = e;
    next_sel = n;
    // Git repositories involved: always confirm, so their status can be shown,
    // even when confirmation has otherwise been turned off.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const git_warn = if (git.joinPath(&buf, browser.dir_path, e.name())) |path| git.setupDelete(path, e) else false;
    state = if (main.config.confirm_delete or (git_warn and confirm_git)) .confirm else .busy;
    confirm = .no;
}

// Delete `targets`, which are all in or at `sel`, an item of the browsed
// directory. `total` is their combined (displayed) size.
pub fn setupMulti(targets: []const Target, sel: *model.Entry, n: ?*model.Entry, total: u64) void {
    multi.clearRetainingCapacity();
    multi.appendSlice(main.allocator, targets) catch unreachable;
    multi_idx = 0;
    multi_total = total;
    multi_sel = sel;
    next_sel = n;
    parent = targets[0].parent;
    entry = targets[0].entry;

    git.beginDelete();
    var path: std.ArrayListUnmanaged(u8) = .empty;
    defer path.deinit(main.allocator);
    for (targets) |t| {
        path.clearRetainingCapacity();
        git.addDeleteTarget(fullPath(t.parent, t.entry, &path), t.entry);
    }
    const git_warn = git.deleteInfo().repos > 0;
    state = if (confirm_clean and (main.config.confirm_delete or git_warn)) .confirm else .busy;
    confirm = .no;
}

fn fullPath(p: *model.Dir, e: *model.Entry, out: *std.ArrayListUnmanaged(u8)) [:0]const u8 {
    p.fmtPath(main.allocator, true, out);
    if (out.items.len == 0 or out.items[out.items.len-1] != '/')
        out.append(main.allocator, '/') catch unreachable;
    out.appendSlice(main.allocator, e.name()) catch unreachable;
    return util.arrayListBufZ(out, main.allocator);
}

// Up to two lines describing what deleting the entry would lose, git-wise.
// When cleaning dependencies, repositories in them are typically checkouts of
// a fetched commit, so only uncommitted changes and stashes count.
fn gitWarning(lines: *[2][128:0]u8, styles: *[2]ui.Style) usize {
    var info = git.deleteInfo();
    const deps_mode = multi.items.len > 0;
    if (deps_mode) info.unpushed = 0;
    const all_good: []const u8 = if (deps_mode) "none with uncommitted changes." else "all clean and pushed.";
    var n: usize = 0;
    if (info.local_change) {
        _ = std.fmt.bufPrintZ(&lines[n], "Has uncommitted changes in this git repository.", .{}) catch unreachable;
        styles[n] = .git_dirty;
        n += 1;
    }
    if (info.repos > 0 and deps_mode and info.first_unsaved != null) {
        // Name the checkout, it's likely a dependency that was patched locally.
        const p = info.first_unsaved.?;
        const rel = if (std.mem.startsWith(u8, p, browser.dir_path) and p.len > browser.dir_path.len + 1) p[browser.dir_path.len + 1 ..] else p;
        _ = std.fmt.bufPrintZ(&lines[n], "{s} uncommitted changes in:", .{
            if (info.uncommitted + info.stashed > 1) "Git checkouts with" else "Git checkout with" }) catch unreachable;
        styles[n] = .git_dirty;
        n += 1;
        var relbuf: [std.fs.max_path_bytes]u8 = undefined;
        const relz = std.fmt.bufPrintZ(&relbuf, "{s}", .{rel}) catch "?";
        _ = std.fmt.bufPrintZ(&lines[n], "  {s}", .{ ui.shorten(ui.toUtf8(relz), 54) }) catch {
            _ = std.fmt.bufPrintZ(&lines[n], "  (path too long to show)", .{}) catch unreachable;
        };
        styles[n] = .git_dirty;
        n += 1;
        return n;
    }
    if (info.repos > 0) {
        const unsaved = info.uncommitted + info.unpushed + info.stashed > 0;
        if (info.repos == 1 and (unsaved or info.pending > 0 or info.errors > 0)) {
            _ = std.fmt.bufPrintZ(&lines[n], "{s}{s}{s}{s}", .{
                if (info.pending > 0) "Git repository, checking status..."
                else if (info.errors > 0) "Git repository, status unknown (git failed)!"
                else "Git repo: ",
                if (info.uncommitted > 0) "uncommitted changes" else "",
                if (info.uncommitted > 0 and (info.unpushed > 0 or info.stashed > 0)) ", " else "",
                if (info.unpushed > 0 and info.stashed > 0) "unpushed commits, stash!"
                else if (info.unpushed > 0) "unpushed commits!"
                else if (info.stashed > 0) "stashed changes!"
                else if (info.pending == 0 and info.errors == 0) "!" else "",
            }) catch unreachable;
            styles[n] = if (unsaved or info.errors > 0) .git_dirty else .default;
            n += 1;
        } else if (info.repos == 1) {
            _ = std.fmt.bufPrintZ(&lines[n], "{s}", .{ if (deps_mode) "Contains a git repository without uncommitted changes."
                                                       else "Git repository, clean and fully pushed." }) catch unreachable;
            styles[n] = .git_clean;
            n += 1;
        } else {
            _ = std.fmt.bufPrintZ(&lines[n], "Contains {d} git repositories{s}", .{
                info.repos,
                if (unsaved or info.errors > 0) (if (info.pending > 0) ", still checking some:" else ":")
                else if (info.pending > 0) ", checking..." else ", ",
            }) catch unreachable;
            if (!(unsaved or info.errors > 0) and info.pending == 0) {
                const l = std.mem.indexOfScalar(u8, &lines[n], 0).?;
                _ = std.fmt.bufPrintZ(lines[n][l..], "{s}", .{all_good}) catch unreachable;
            }
            styles[n] = if (unsaved or info.errors > 0) .git_dirty else if (info.pending > 0) .default else .git_clean;
            n += 1;
            if ((unsaved or info.errors > 0) and n < 2) {
                // Only the counts that apply, e.g. "1 with uncommitted changes, 2 with unpushed commits"
                const parts = [_]struct { n: u32, label: []const u8 }{
                    .{ .n = info.uncommitted, .label = "with uncommitted changes" },
                    .{ .n = info.unpushed, .label = "with unpushed commits" },
                    .{ .n = info.stashed, .label = "with stashes" },
                    .{ .n = info.errors, .label = "failed" },
                };
                var len: usize = 0;
                for (parts) |part| {
                    if (part.n == 0) continue;
                    const sep: []const u8 = if (len > 0) ", " else "";
                    const w = std.fmt.bufPrint(lines[n][len..lines[n].len], "{s}{d} {s}", .{ sep, part.n, part.label }) catch break;
                    len += w.len;
                }
                lines[n][len] = 0;
                styles[n] = .git_dirty;
                n += 1;
            }
        }
    }
    return n;
}


// Returns true to abort scanning.
fn err(e: anyerror) bool {
    if (main.config.ignore_delete_errors)
        return false;
    error_code = e;
    state = .err;

    while (main.state == .delete and state == .err)
        main.handleEvent(true, false);

    return main.state != .delete;
}

fn deleteItem(dir: std.fs.Dir, path: [:0]const u8, ptr: *align(1) ?*model.Entry) bool {
    entry = ptr.*.?;
    main.handleEvent(false, false);
    if (main.state != .delete)
        return true;

    if (entry.dir()) |d| {
        var fd = dir.openDirZ(path, .{ .no_follow = true, .iterate = false }) catch |e| return err(e);
        var it = &d.sub.ptr;
        parent = d;
        defer parent = parent.parent.?;
        while (it.*) |n| {
            if (deleteItem(fd, n.name(), it)) {
                fd.close();
                return true;
            }
            if (it.* == n) // item deletion failed, make sure to still advance to next
                it = &n.next.ptr;
        }
        fd.close();
        dir.deleteDirZ(path) catch |e|
            return if (e != error.DirNotEmpty or d.sub.ptr == null) err(e) else false;
    } else
        dir.deleteFileZ(path) catch |e| return err(e);
    ptr.*.?.zeroStats(parent);
    ptr.* = ptr.*.?.next.ptr;
    return false;
}

fn runDeleteCmd(path: [:0]const u8) void {
    var env = std.process.getEnvMap(main.allocator) catch unreachable;
    defer env.deinit();
    env.put("NCDU_DELETE_PATH", path) catch unreachable;

    // Since we're passing the path as an environment variable and go through
    // the shell anyway, we can refer to the variable and avoid error-prone
    // shell escaping.
    const cmd = std.fmt.allocPrint(main.allocator, "{s} \"$NCDU_DELETE_PATH\"", .{main.config.delete_command}) catch unreachable;
    defer main.allocator.free(cmd);
    ui.runCmd(&.{"/bin/sh", "-c", cmd}, null, &env, true);
}

// Returns true if the item has been deleted successfully.
fn deleteCmd(path: [:0]const u8, ptr: *align(1) ?*model.Entry) bool {
    runDeleteCmd(path);

    const stat = scan.statAt(std.fs.cwd(), path, false, null) catch {
        // Stat failed. Would be nice to display an error if it's not
        // 'FileNotFound', but w/e, let's just assume the item has been
        // deleted as expected.
        ptr.*.?.zeroStats(parent);
        ptr.* = ptr.*.?.next.ptr;
        return true;
    };

    // If either old or new entry is not a dir, remove & re-add entry in the in-memory tree.
    if (ptr.*.?.pack.etype != .dir or stat.etype != .dir) {
        ptr.*.?.zeroStats(parent);
        const e = model.Entry.create(main.allocator, stat.etype, main.config.extended and !stat.ext.isEmpty(), ptr.*.?.name());
        e.next.ptr = ptr.*.?.next.ptr;
        mem_sink.statToEntry(&stat, e, parent);
        ptr.* = e;

        var it : ?*model.Dir = parent;
        while (it) |p| : (it = p.parent) {
            if (stat.etype != .link) {
                p.entry.pack.blocks +|= e.pack.blocks;
                p.entry.size +|= e.size;
            }
            p.items +|= 1;
        }
    }

    // If new entry is a dir, recursively scan.
    if (ptr.*.?.dir()) |d| {
        main.state = .refresh;
        sink.global.sink = .mem;
        mem_sink.global.root = d;
    }
    return false;
}

// Returns the item that should be selected in the browser.
pub fn delete() ?*model.Entry {
    while (main.state == .delete and state == .confirm)
        main.handleEvent(true, false);
    if (main.state != .delete)
        return if (multi.items.len > 0) multi_sel else entry;
    if (multi.items.len > 0)
        return deleteMulti();

    // Find the pointer to this entry
    const e = entry;
    var it = &parent.sub.ptr;
    while (it.*) |n| : (it = &n.next.ptr)
        if (it.* == entry)
            break;

    var path: std.ArrayListUnmanaged(u8) = .empty;
    defer path.deinit(main.allocator);
    parent.fmtPath(main.allocator, true, &path);
    if (path.items.len == 0 or path.items[path.items.len-1] != '/')
        path.append(main.allocator, '/') catch unreachable;
    path.appendSlice(main.allocator, entry.name()) catch unreachable;

    if (main.config.delete_command.len == 0) {
        _ = deleteItem(std.fs.cwd(), util.arrayListBufZ(&path, main.allocator), it);
        model.inodes.addAllStats();
        return if (it.* == e) e else next_sel;
    } else {
        const isdel = deleteCmd(util.arrayListBufZ(&path, main.allocator), it);
        model.inodes.addAllStats();
        return if (isdel) next_sel else it.*;
    }
}

fn deleteMulti() ?*model.Entry {
    defer multi.clearRetainingCapacity();
    var leftover = false;
    var path: std.ArrayListUnmanaged(u8) = .empty;
    defer path.deinit(main.allocator);

    for (multi.items, 0..) |t, i| {
        multi_idx = i;
        parent = t.parent;
        var it = &parent.sub.ptr;
        while (it.*) |n| : (it = &n.next.ptr)
            if (n == t.entry) break;
        if (it.* == null) continue;

        path.clearRetainingCapacity();
        const p = fullPath(t.parent, t.entry, &path);
        if (main.config.delete_command.len == 0) {
            if (deleteItem(std.fs.cwd(), p, it)) break; // aborted
        } else {
            runDeleteCmd(p);
            if (scan.statAt(std.fs.cwd(), p, false, null)) |_| {
                leftover = true;
            } else |_| {
                it.*.?.zeroStats(parent);
                it.* = it.*.?.next.ptr;
            }
        }
    }
    model.inodes.addAllStats();

    // The delete command didn't remove everything: rescan to show what's left.
    if (leftover) {
        main.state = .refresh;
        sink.global.sink = .mem;
        mem_sink.global.root = browser.dir_parent;
    }

    // Keep the cleaned item selected, unless it was removed itself.
    var it = browser.dir_parent.sub.ptr;
    while (it) |e| : (it = e.next.ptr)
        if (e == multi_sel) return e;
    return next_sel;
}

fn drawConfirm() void {
    browser.draw();
    var warn: [2][128:0]u8 = undefined;
    var warn_style: [2]ui.Style = undefined;
    const nwarn = gitWarning(&warn, &warn_style);
    git_warning_shown = nwarn > 0;
    const extra: u32 = if (nwarn > 0) @as(u32, @intCast(nwarn)) + 1 else 0;
    const box = ui.Box.create(6 + extra, 60, "Confirm delete");
    box.move(1, 2);
    if (multi.items.len > 0) {
        const sz = ui.FmtSize.fmt(multi_total);
        const plural: []const u8 = if (multi.items.len == 1) "y" else "ies";
        if (main.config.delete_command.len == 0)
            ui.addprint("Delete {d} dependency director{s} ({s}{s})?", .{ multi.items.len, plural, std.mem.trimLeft(u8, sz.num(), " "), sz.unit })
        else
            ui.addprint("Run the delete command on {d} director{s} ({s}{s})?", .{ multi.items.len, plural, std.mem.trimLeft(u8, sz.num(), " "), sz.unit });
        box.move(2, 2);
        ui.addstr("They can be regenerated by their tools.");
    } else if (main.config.delete_command.len == 0) {
        ui.addstr("Are you sure you want to delete \"");
        ui.addstr(ui.shorten(ui.toUtf8(entry.name()), 21));
        ui.addch('"');
        if (entry.pack.etype != .dir)
            ui.addch('?')
        else {
            box.move(2, 18);
            ui.addstr("and all of its contents?");
        }
    } else {
        ui.addstr("Are you sure you want to run \"");
        ui.addstr(ui.shorten(ui.toUtf8(main.config.delete_command), 25));
        ui.addch('"');
        box.move(2, 4);
        ui.addstr("on \"");
        ui.addstr(ui.shorten(ui.toUtf8(entry.name()), 50));
        ui.addch('"');
    }

    for (0..nwarn) |i| {
        box.move(4 + @as(u32, @intCast(i)), 2);
        ui.style(warn_style[i]);
        ui.addstr(std.mem.sliceTo(&warn[i], 0));
    }
    ui.style(.default);
    const brow = 4 + extra;

    box.move(brow, 15);
    ui.style(if (confirm == .yes) .sel else .default);
    ui.addstr("yes");

    box.move(brow, 25);
    ui.style(if (confirm == .no) .sel else .default);
    ui.addstr("no");

    box.move(brow, 31);
    ui.style(if (confirm == .ignore) .sel else .default);
    ui.addstr(if (multi.items.len > 0) "don't ask again for deps" else "don't ask me again");
    box.move(brow, switch (confirm) {
        .yes    => 15,
        .no     => 25,
        .ignore => 31
    });
}

fn drawProgress() void {
    var path: std.ArrayListUnmanaged(u8) = .empty;
    defer path.deinit(main.allocator);
    parent.fmtPath(main.allocator, false, &path);
    path.append(main.allocator, '/') catch unreachable;
    path.appendSlice(main.allocator, entry.name()) catch unreachable;

    // TODO: Item counts and progress bar would be nice.

    var title_buf: [64]u8 = undefined;
    const title: [:0]const u8 = if (multi.items.len > 1)
        std.fmt.bufPrintZ(&title_buf, "Deleting {d} of {d}...", .{ multi_idx + 1, multi.items.len }) catch "Deleting..."
    else "Deleting...";
    const box = ui.Box.create(6, 60, title);
    box.move(2, 2);
    ui.addstr(ui.shorten(ui.toUtf8(util.arrayListBufZ(&path, main.allocator)), 56));
    box.move(4, 41);
    ui.addstr("Press ");
    ui.style(.key);
    ui.addch('q');
    ui.style(.default);
    ui.addstr(" to abort");
}

fn drawErr() void {
    var path: std.ArrayListUnmanaged(u8) = .empty;
    defer path.deinit(main.allocator);
    parent.fmtPath(main.allocator, false, &path);
    path.append(main.allocator, '/') catch unreachable;
    path.appendSlice(main.allocator, entry.name()) catch unreachable;

    const box = ui.Box.create(6, 60, "Error");
    box.move(1, 2);
    ui.addstr("Error deleting ");
    ui.addstr(ui.shorten(ui.toUtf8(util.arrayListBufZ(&path, main.allocator)), 41));
    box.move(2, 4);
    ui.addstr(ui.errorString(error_code));

    box.move(4, 14);
    ui.style(if (error_option == .abort) .sel else .default);
    ui.addstr("abort");

    box.move(4, 23);
    ui.style(if (error_option == .ignore) .sel else .default);
    ui.addstr("ignore");

    box.move(4, 33);
    ui.style(if (error_option == .all) .sel else .default);
    ui.addstr("ignore all");
}

pub fn draw() void {
    switch (state) {
        .confirm => drawConfirm(),
        .busy => drawProgress(),
        .err => drawErr(),
    }
}

pub fn keyInput(ch: i32) void {
    switch (state) {
        .confirm => switch (ch) {
            'h', c.KEY_LEFT => confirm = switch (confirm) {
                .ignore => .no,
                else => .yes,
            },
            'l', c.KEY_RIGHT => confirm = switch (confirm) {
                .yes => .no,
                else => .ignore,
            },
            'q' => main.state = .browse,
            '\n' => switch (confirm) {
                .yes => state = .busy,
                .no => main.state = .browse,
                .ignore => {
                    if (multi.items.len > 0) {
                        confirm_clean = false;
                    } else {
                        main.config.confirm_delete = false;
                        if (git_warning_shown) confirm_git = false;
                    }
                    state = .busy;
                },
            },
            else => {}
        },
        .busy => {
            if (ch == 'q')
                main.state = .browse;
        },
        .err => switch (ch) {
            'h', c.KEY_LEFT => error_option = switch (error_option) {
                .all => .ignore,
                else => .abort,
            },
            'l', c.KEY_RIGHT => error_option = switch (error_option) {
                .abort => .ignore,
                else => .all,
            },
            'q' => main.state = .browse,
            '\n' => switch (error_option) {
                .abort => main.state = .browse,
                .ignore => state = .busy,
                .all => {
                    main.config.ignore_delete_errors = true;
                    state = .busy;
                },
            },
            else => {}
        },
    }
}
