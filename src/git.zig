// SPDX-License-Identifier: MIT

// Git awareness for the browser.
//
// Nothing in here runs during the initial scan. While browsing, the browser
// asks for the status of the directories that are on screen; those checks are
// queued and run on a small pool of background threads that shell out to git.
// Results are cached per path and picked up by the UI thread through poll().
//
// Ownership rules: `cache`, `inflight` and everything reachable through them
// belong to the UI thread. Workers only touch `queue`, `done` and
// `generation`, under `mutex`. A Status handed over via `done` is immutable
// from then on.

const std = @import("std");
const main = @import("main.zig");
const model = @import("model.zig");

pub const Status = struct {
    arena: std.heap.ArenaAllocator,
    // Absolute path of the checked directory, also the cache key.
    path: []const u8,
    // When the check finished (std.time.milliTimestamp()), 0 when invalidated.
    checked_at: i64 = 0,
    kind: Kind = .pending,

    // Fields below are only meaningful when kind == .repo
    branch: ?[]const u8 = null, // null for a detached HEAD
    upstream: ?[]const u8 = null,
    ahead: u32 = 0,
    behind: u32 = 0,
    staged: u32 = 0,
    unstaged: u32 = 0,
    untracked: u32 = 0,
    conflicts: u32 = 0,
    // Number of tracked paths with changes (staged, unstaged or conflicting).
    changed: u32 = 0,
    // Whether the repository has any remote-tracking refs at all.
    has_remote: bool = false,
    // Commits reachable from local branches (or a detached HEAD) that are not
    // on any remote-tracking ref. Capped at unpushed_cap.
    unpushed: u32 = 0,
    stashes: u32 = 0,
    // Paths relative to the repository root with uncommitted changes, sorted.
    changes: []const Change = &.{},
    // Error message when kind == .err
    err: ?[]const u8 = null,

    pub const Kind = enum {
        pending, // a work tree was found, git is still running
        not_repo,
        repo,
        err,
    };

    pub const Change = struct {
        path: []const u8,
        untracked: bool,
    };

    pub fn uncommitted(s: *const Status) bool {
        return s.kind == .repo and (s.changed > 0 or s.untracked > 0);
    }

    pub fn unpushedWork(s: *const Status) bool {
        return s.kind == .repo and (s.ahead > 0 or s.unpushed > 0);
    }

    // True if deleting this repository would lose something that only exists here.
    pub fn unsaved(s: *const Status) bool {
        return s.uncommitted() or s.unpushedWork() or (s.kind == .repo and s.stashes > 0);
    }

    // Look for uncommitted changes at or below `rel`, a path relative to the
    // repository root. Returns null if there are none.
    pub fn changeUnder(s: *const Status, rel: []const u8) ?enum { tracked, untracked } {
        if (s.kind != .repo or s.changes.len == 0) return null;
        // Binary search for the first change >= rel. All paths that start
        // with `rel` follow it consecutively in byte order.
        var lo: usize = 0;
        var hi: usize = s.changes.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.lessThan(u8, s.changes[mid].path, rel)) lo = mid + 1 else hi = mid;
        }
        var found = false;
        var i = lo;
        while (i < s.changes.len and std.mem.startsWith(u8, s.changes[i].path, rel)) : (i += 1) {
            const p = s.changes[i].path;
            if (rel.len == 0 or p.len == rel.len or p[rel.len] == '/') {
                if (!s.changes[i].untracked) return .tracked;
                found = true;
            }
        }
        return if (found) .untracked else null;
    }
};

pub const unpushed_cap = 9999;
const stale_ms = 60 * std.time.ms_per_s;
const max_workers = 4;

// UI thread state
var cache: std.StringHashMapUnmanaged(*Status) = .empty;
var inflight: std.StringHashMapUnmanaged(void) = .empty;

// Root of the repository that contains the browsed directory, and the browsed
// directory relative to that root.
var cur_root: ?[]u8 = null;
var cur_rel: []const u8 = "";

// Shared state, protected by `mutex`.
var mutex: std.Thread.Mutex = .{};
var cond: std.Thread.Condition = .{};
var queue: std.ArrayListUnmanaged(Job) = .empty;
var done: std.ArrayListUnmanaged(Done) = .empty;
var generation: u64 = 0;

var workers_started = false;
var env: std.process.EnvMap = undefined; // read-only once the workers run

const Job = struct {
    // Borrowed from the `inflight` key, which is kept alive until the final Done.
    path: []const u8,
    gen: u64,
    // Not cancelled when the browsed directory changes.
    keep: bool,
};

const Done = struct {
    path: []const u8,
    status: ?*Status, // null when the job was cancelled
    final: bool,
};

pub fn enabled() bool {
    return main.config.git and !main.config.imported;
}

// True while checks are queued or running; the UI polls for results then.
pub fn busy() bool {
    return inflight.count() > 0;
}

// Returns what is known about the directory at `path` (absolute), or null if
// nothing is known yet. Schedules a check when there is no result yet or the
// result has gone stale; a stale result is still returned in the meantime.
pub fn get(path: []const u8) ?*const Status {
    return getOpt(path, false);
}

fn getOpt(path: []const u8, keep: bool) ?*const Status {
    if (!enabled()) return null;
    const st = cache.get(path);
    const stale = if (st) |s|
        s.kind != .pending and std.time.milliTimestamp() -| s.checked_at > stale_ms
    else
        true;
    if (stale) schedule(path, keep);
    return st;
}

// Mark everything as stale, e.g. after returning from a shell or deleting
// files. Old results stay visible until the new ones come in.
pub fn invalidateAll() void {
    var it = cache.valueIterator();
    while (it.next()) |s| s.*.checked_at = 0;
}

// Called when the browsed directory changes: drops queued checks for whatever
// was on screen before and finds the repository the new directory is in.
pub fn setDir(path: []const u8) void {
    if (!enabled()) return;
    {
        mutex.lock();
        defer mutex.unlock();
        generation += 1;
    }

    if (cur_root) |r| main.allocator.free(r);
    if (cur_rel.len > 0) main.allocator.free(cur_rel);
    cur_root = null;
    cur_rel = "";

    // Walk up looking for a .git entry, the same way git discovers its work tree.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var dir: []const u8 = path;
    while (true) {
        if (isWorkTree(&buf, dir)) {
            cur_root = main.allocator.dupe(u8, dir) catch unreachable;
            if (path.len > dir.len) {
                const rel = path[dir.len + @intFromBool(dir[dir.len - 1] != '/') ..];
                if (rel.len > 0) cur_rel = main.allocator.dupe(u8, rel) catch unreachable;
            }
            break;
        }
        dir = std.fs.path.dirname(dir) orelse break;
    }
}

// Status of the repository containing the browsed directory, if any.
pub fn current() ?*const Status {
    const r = cur_root orelse return null;
    return get(r);
}

pub fn currentRoot() ?[]const u8 {
    return cur_root;
}

// Uncommitted changes at or below the given entry of the browsed directory,
// according to the status of the repository the browsed directory is in.
pub fn childChange(name: []const u8) ?enum { tracked, untracked } {
    const r = cur_root orelse return null;
    const st = cache.get(r) orelse return null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const rel = if (cur_rel.len == 0) name else std.fmt.bufPrint(&buf, "{s}/{s}", .{ cur_rel, name }) catch return null;
    const ch = st.changeUnder(rel) orelse return null;
    return switch (ch) {
        .tracked => .tracked,
        .untracked => .untracked,
    };
}

// Join a directory and a name into `buf`.
pub fn joinPath(buf: []u8, dir: []const u8, name: []const u8) ?[]const u8 {
    const sep: []const u8 = if (dir.len > 0 and dir[dir.len - 1] == '/') "" else "/";
    return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ dir, sep, name }) catch null;
}

fn isWorkTree(buf: []u8, dir: []const u8) bool {
    const p = joinPath(buf, dir, ".git") orelse return false;
    std.fs.cwd().access(p, .{}) catch return false;
    return true;
}

// Merge results from the workers into the cache. Returns true if anything changed.
pub fn poll() bool {
    if (!workers_started) return false;
    var items: std.ArrayListUnmanaged(Done) = .empty;
    {
        mutex.lock();
        defer mutex.unlock();
        if (done.items.len == 0) return false;
        items = done;
        done = .empty;
    }
    defer items.deinit(main.allocator);

    for (items.items) |d| {
        if (d.status) |st| {
            if (!d.final and cache.contains(d.path)) {
                // A re-check of something we already know about; keep
                // showing the old result until the new one is complete.
                freeStatus(st);
            } else {
                const gop = cache.getOrPut(main.allocator, st.path) catch unreachable;
                if (gop.found_existing) {
                    const old = gop.value_ptr.*;
                    gop.key_ptr.* = st.path;
                    freeStatus(old);
                }
                gop.value_ptr.* = st;
            }
        }
        if (d.final) {
            const kv = inflight.fetchRemove(d.path).?;
            main.allocator.free(kv.key);
        }
    }
    return true;
}

fn schedule(path: []const u8, keep: bool) void {
    if (inflight.contains(path)) return;
    const owned = main.allocator.dupe(u8, path) catch unreachable;
    inflight.put(main.allocator, owned, {}) catch unreachable;
    startWorkers();

    mutex.lock();
    defer mutex.unlock();
    queue.append(main.allocator, .{ .path = owned, .gen = generation, .keep = keep }) catch unreachable;
    cond.signal();
}

fn startWorkers() void {
    if (workers_started) return;
    workers_started = true;

    env = std.process.getEnvMap(main.allocator) catch unreachable;
    // These would point every git invocation at the same repository.
    for ([_][]const u8{
        "GIT_DIR",        "GIT_WORK_TREE",   "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY",
        "GIT_COMMON_DIR", "GIT_NAMESPACE",   "GIT_PREFIX",     "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_CEILING_DIRECTORIES",
    }) |v| env.remove(v);
    env.put("GIT_TERMINAL_PROMPT", "0") catch unreachable;

    const n = @min(max_workers, std.Thread.getCpuCount() catch 1);
    for (0..n) |_| {
        const t = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, worker, .{}) catch continue;
        t.detach();
    }
}

fn worker() void {
    while (true) {
        mutex.lock();
        while (queue.items.len == 0) cond.wait(&mutex);
        const job = queue.orderedRemove(0);
        const cancelled = !job.keep and job.gen != generation;
        mutex.unlock();

        post(job.path, if (cancelled) null else check(job.path), true);
    }
}

fn post(path: []const u8, st: ?*Status, final: bool) void {
    mutex.lock();
    defer mutex.unlock();
    done.append(main.allocator, .{ .path = path, .status = st, .final = final }) catch unreachable;
}

fn newStatus(path: []const u8) *Status {
    const st = main.allocator.create(Status) catch unreachable;
    st.* = .{ .arena = std.heap.ArenaAllocator.init(main.allocator), .path = undefined };
    st.path = st.arena.allocator().dupe(u8, path) catch unreachable;
    return st;
}

fn freeStatus(st: *Status) void {
    st.arena.deinit();
    main.allocator.destroy(st);
}

fn check(path: []const u8) *Status {
    const st = newStatus(path);
    defer st.checked_at = std.time.milliTimestamp();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (!isWorkTree(&buf, path)) {
        st.kind = .not_repo;
        return st;
    }
    // Let the UI show that this is a repository while git does its thing.
    post(path, newStatus(path), false);

    const alloc = st.arena.allocator();

    // Work tree state, current branch and how it relates to its upstream.
    const out = run(st, &.{ "status", "--porcelain=v2", "--branch", "-z" }) orelse return st;
    var initial = false;
    var changes: std.ArrayListUnmanaged(Status.Change) = .empty;
    var it = std.mem.splitScalar(u8, out, 0);
    while (it.next()) |rec| {
        if (rec.len < 2) continue;
        switch (rec[0]) {
            '#' => {
                if (std.mem.startsWith(u8, rec, "# branch.oid ")) {
                    initial = std.mem.eql(u8, rec[13..], "(initial)");
                } else if (std.mem.startsWith(u8, rec, "# branch.head ")) {
                    const h = rec[14..];
                    if (!std.mem.eql(u8, h, "(detached)")) st.branch = h;
                } else if (std.mem.startsWith(u8, rec, "# branch.upstream ")) {
                    st.upstream = rec[18..];
                } else if (std.mem.startsWith(u8, rec, "# branch.ab ")) {
                    var ab = std.mem.tokenizeScalar(u8, rec[12..], ' ');
                    st.ahead = parseCount(ab.next());
                    st.behind = parseCount(ab.next());
                }
            },
            '1', '2', 'u' => {
                // 1 XY sub mH mI mW hH hI path
                // 2 XY sub mH mI mW hH hI Xscore path<NUL>origPath
                // u XY sub m1 m2 m3 mW h1 h2 h3 path
                const fields: usize = switch (rec[0]) { '1' => 8, '2' => 9, else => 10 };
                const p = afterFields(rec, fields) orelse continue;
                st.changed += 1;
                if (rec[0] == 'u') {
                    st.conflicts += 1;
                } else if (rec.len > 3) {
                    if (rec[2] != '.') st.staged += 1;
                    if (rec[3] != '.') st.unstaged += 1;
                }
                changes.append(alloc, .{ .path = p, .untracked = false }) catch unreachable;
                if (rec[0] == '2') {
                    if (it.next()) |orig| changes.append(alloc, .{ .path = orig, .untracked = false }) catch unreachable;
                }
            },
            '?' => {
                st.untracked += 1;
                changes.append(alloc, .{ .path = std.mem.trimRight(u8, rec[2..], "/"), .untracked = true }) catch unreachable;
            },
            else => {},
        }
    }
    std.mem.sort(Status.Change, changes.items, {}, struct {
        fn lt(_: void, a: Status.Change, b: Status.Change) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lt);
    st.changes = changes.items;

    // Is there a stash, and has anything ever been fetched from or pushed to a remote?
    var has_stash = false;
    if (run(st, &.{ "for-each-ref", "--sort=-refname", "--count=2", "--format=%(refname)", "refs/stash", "refs/remotes/" })) |refs| {
        var lines = std.mem.tokenizeScalar(u8, refs, '\n');
        while (lines.next()) |l| {
            if (std.mem.eql(u8, l, "refs/stash")) has_stash = true;
            if (std.mem.startsWith(u8, l, "refs/remotes/")) st.has_remote = true;
        }
    }

    // Commits on local branches that no remote knows about. This catches
    // branches without an upstream too, not just the current one.
    var args: std.ArrayListUnmanaged([]const u8) = .empty;
    args.appendSlice(alloc, &.{ "rev-list", "--count", std.fmt.comptimePrint("--max-count={d}", .{unpushed_cap}), "--branches" }) catch unreachable;
    if (st.branch == null and !initial) args.append(alloc, "HEAD") catch unreachable;
    if (st.has_remote) args.appendSlice(alloc, &.{ "--not", "--remotes" }) catch unreachable;
    if (run(st, args.items)) |n| st.unpushed = parseCount(std.mem.trim(u8, n, " \n"));

    if (has_stash) {
        if (run(st, &.{ "rev-list", "--walk-reflogs", "--count", "refs/stash" })) |n|
            st.stashes = parseCount(std.mem.trim(u8, n, " \n"));
    }

    if (st.kind == .pending) st.kind = .repo;
    return st;
}

fn parseCount(s: ?[]const u8) u32 {
    var v = s orelse return 0;
    if (v.len > 0 and (v[0] == '+' or v[0] == '-')) v = v[1..];
    return std.fmt.parseInt(u32, v, 10) catch 0;
}

// Return what follows the n'th space in `rec`.
fn afterFields(rec: []const u8, n: usize) ?[]const u8 {
    var i: usize = 0;
    var seen: usize = 0;
    while (i < rec.len) : (i += 1) {
        if (rec[i] == ' ') {
            seen += 1;
            if (seen == n) return rec[i + 1 ..];
        }
    }
    return null;
}

// Run git in the repository and return its stdout, or null on failure. A
// failing `git status` marks the whole status as an error.
fn run(st: *Status, args: []const []const u8) ?[]const u8 {
    const alloc = st.arena.allocator();
    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    // --no-optional-locks: never write to the repository (no index refresh).
    // core.fsmonitor=false: don't start the fsmonitor hook of every repository
    // we merely scroll past.
    argv.appendSlice(alloc, &.{ "git", "--no-optional-locks", "-c", "core.fsmonitor=false" }) catch unreachable;
    argv.appendSlice(alloc, args) catch unreachable;

    const is_status = std.mem.eql(u8, args[0], "status");
    const res = std.process.Child.run(.{
        .allocator = alloc,
        .argv = argv.items,
        .cwd = st.path,
        .env_map = &env,
        .max_output_bytes = 64 * 1024 * 1024,
    }) catch |e| {
        if (is_status) {
            st.kind = .err;
            st.err = switch (e) {
                error.FileNotFound => "git not found in PATH",
                error.StdoutStreamTooLong => "git status output too large",
                else => @errorName(e),
            };
        }
        return null;
    };
    const ok = switch (res.term) {
        .Exited => |code| code == 0,
        else => false,
    };
    if (!ok) {
        if (is_status) {
            st.kind = .err;
            var lines = std.mem.tokenizeScalar(u8, res.stderr, '\n');
            const first = lines.next() orelse "git status failed";
            st.err = if (std.mem.startsWith(u8, first, "fatal: ")) first[7..] else first;
        }
        return null;
    }
    return res.stdout;
}


// Repositories inside a directory that is about to be deleted, found by
// walking the in-memory tree for .git entries. Their status is checked while
// the confirmation dialog is open.
pub const DeleteInfo = struct {
    repos: u32 = 0,
    pending: u32 = 0,
    errors: u32 = 0,
    uncommitted: u32 = 0,
    unpushed: u32 = 0,
    stashed: u32 = 0,
    // The entry itself is inside the browsed repository and has uncommitted changes.
    local_change: bool = false,
    first_unsaved: ?[]const u8 = null,

    pub fn any(self: *const DeleteInfo) bool {
        return self.repos > 0 or self.local_change;
    }
};

var del_repos: std.ArrayListUnmanaged([]u8) = .empty;
var del_local_change = false;

const max_delete_repos = 10_000;

// Collect the repositories in `e` (at `path`), an entry of the browsed
// directory. Returns true if a git warning may apply, in which case the
// deletion should be confirmed.
pub fn setupDelete(path: []const u8, e: *model.Entry) bool {
    beginDelete();
    if (!enabled()) return false;
    del_local_change = childChange(e.name()) != null;
    addDeleteTarget(path, e);
    return del_repos.items.len > 0 or del_local_change;
}

// For deleting several entries at once: beginDelete(), then
// addDeleteTarget() for each of them.
pub fn beginDelete() void {
    for (del_repos.items) |p| main.allocator.free(p);
    del_repos.clearRetainingCapacity();
    del_local_change = false;
}

pub fn addDeleteTarget(path: []const u8, e: *model.Entry) void {
    if (!enabled()) return;
    const d = e.dir() orelse return;
    const start = del_repos.items.len;
    var p: std.ArrayListUnmanaged(u8) = .empty;
    defer p.deinit(main.allocator);
    p.appendSlice(main.allocator, path) catch unreachable;
    collectRepos(&p, d);
    for (del_repos.items[start..]) |r| _ = getOpt(r, true);
}

fn collectRepos(path: *std.ArrayListUnmanaged(u8), d: *model.Dir) void {
    if (del_repos.items.len >= max_delete_repos) return;
    var sub = d.sub.ptr;
    while (sub) |s| : (sub = s.next.ptr) {
        if (std.mem.eql(u8, s.name(), ".git")) {
            del_repos.append(main.allocator, main.allocator.dupe(u8, path.items) catch unreachable) catch unreachable;
            break;
        }
    }
    sub = d.sub.ptr;
    while (sub) |s| : (sub = s.next.ptr) {
        const sd = s.dir() orelse continue;
        if (std.mem.eql(u8, s.name(), ".git")) continue;
        const len = path.items.len;
        if (len == 0 or path.items[len - 1] != '/') path.append(main.allocator, '/') catch unreachable;
        path.appendSlice(main.allocator, s.name()) catch unreachable;
        collectRepos(path, sd);
        path.shrinkRetainingCapacity(len);
    }
}

pub fn deleteInfo() DeleteInfo {
    var r = DeleteInfo{ .repos = @intCast(del_repos.items.len), .local_change = del_local_change };
    for (del_repos.items) |p| {
        const st = cache.get(p) orelse {
            r.pending += 1;
            continue;
        };
        switch (st.kind) {
            .pending => r.pending += 1,
            .err => r.errors += 1,
            .not_repo => {},
            .repo => {
                if (st.uncommitted()) r.uncommitted += 1;
                if (st.unpushedWork()) r.unpushed += 1;
                if (st.stashes > 0) r.stashed += 1;
                if (st.unsaved() and r.first_unsaved == null) r.first_unsaved = p;
            },
        }
    }
    return r;
}

test "afterFields" {
    try std.testing.expectEqualStrings("a b.txt", afterFields("1 .M N... 100644 100644 100644 abc def a b.txt", 8).?);
    try std.testing.expectEqualStrings("new name", afterFields("2 R. N... 100644 100644 100644 abc def R100 new name", 9).?);
    try std.testing.expect(afterFields("1 .M", 8) == null);
}

test "changeUnder" {
    const changes = [_]Status.Change{
        .{ .path = "README", .untracked = false },
        .{ .path = "src-old/x", .untracked = false },
        .{ .path = "src/a.zig", .untracked = true },
        .{ .path = "src/deep/b.zig", .untracked = false },
        .{ .path = "srcfile", .untracked = true },
        .{ .path = "tmp", .untracked = true },
    };
    var st = Status{ .arena = undefined, .path = "/r", .kind = .repo, .changes = &changes };
    try std.testing.expect(st.changeUnder("src").? == .tracked);
    try std.testing.expect(st.changeUnder("src/deep").? == .tracked);
    try std.testing.expect(st.changeUnder("src/a.zig").? == .untracked);
    try std.testing.expect(st.changeUnder("tmp").? == .untracked);
    try std.testing.expect(st.changeUnder("README").? == .tracked);
    try std.testing.expect(st.changeUnder("sr") == null);
    try std.testing.expect(st.changeUnder("src/deep/c.zig") == null);
    try std.testing.expect(st.changeUnder("zzz") == null);
    try std.testing.expect(st.changeUnder("").? == .tracked);
    st.kind = .err;
    try std.testing.expect(st.changeUnder("src") == null);
}
