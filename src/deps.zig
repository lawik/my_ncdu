// SPDX-License-Identifier: MIT

// Detection of dependency, build and cache directories: things a project or
// tool can regenerate, which makes them good candidates for cleaning up.
//
// Detection only looks at the in-memory tree (names of directories and of the
// project files next to or inside them), it does not touch the filesystem.
// It runs over the whole tree when the browser first needs it and again after
// the tree has changed (delete, refresh). A directory that matches a rule is
// not looked into any further, so node_modules inside node_modules or deps
// inside a venv are counted once, as part of the outer one.

const std = @import("std");
const main = @import("main.zig");
const model = @import("model.zig");

pub const Rule = struct {
    // Directory name; empty to match any name that has a `child` marker.
    name: []const u8 = "",
    // Short label for the browser, at most 13 columns.
    tag: [:0]const u8,
    // Longer description for the info window.
    what: [:0]const u8,
    // How to get it back.
    regen: [:0]const u8,
    // At least one of these must exist next to the directory. A leading '*'
    // matches by suffix ("*.csproj").
    sibling: []const []const u8 = &.{},
    // At least one of these must exist inside the directory.
    child: []const []const u8 = &.{},
    // The directory containing it must have this name.
    parent: ?[]const u8 = null,
    // Selected by default when cleaning. Off for things that are commonly
    // committed or that are not straightforward to regenerate.
    bulk: bool = true,
};

// Order matters: the first matching rule wins.
pub const rules = [_]Rule{
    // Elixir, Erlang, Gleam
    .{ .name = "deps", .sibling = &.{"mix.exs"}, .tag = "mix deps", .what = "Mix dependencies", .regen = "mix deps.get" },
    .{ .name = "_build", .sibling = &.{"mix.exs"}, .tag = "mix build", .what = "Mix build output", .regen = "mix compile" },
    .{ .name = ".elixir_ls", .tag = "elixir-ls", .what = "ElixirLS build cache", .regen = "rebuilt by ElixirLS" },
    .{ .name = ".lexical", .tag = "lexical", .what = "Lexical build cache", .regen = "rebuilt by Lexical" },
    .{ .name = ".expert", .tag = "expert", .what = "Expert build cache", .regen = "rebuilt by Expert" },
    .{ .name = "_build", .sibling = &.{"rebar.config"}, .tag = "rebar3", .what = "rebar3 build output and deps", .regen = "rebar3 compile" },
    .{ .name = "deps", .sibling = &.{ "rebar.config", "erlang.mk" }, .tag = "erlang deps", .what = "Erlang dependencies", .regen = "rebar get-deps or make deps" },
    .{ .name = ".erlang.mk", .tag = "erlang.mk", .what = "erlang.mk build data", .regen = "make" },
    .{ .name = "build", .sibling = &.{"gleam.toml"}, .tag = "gleam build", .what = "Gleam build output and packages", .regen = "gleam build" },
    .{ .name = "packages", .parent = ".hex", .tag = "hex cache", .what = "Hex package cache", .regen = "downloaded again when needed" },
    .{ .name = "rebar3", .parent = ".cache", .tag = "rebar3 cache", .what = "rebar3 package cache", .regen = "downloaded again when needed" },
    .{ .name = "gleam", .parent = ".cache", .tag = "gleam cache", .what = "Gleam package cache", .regen = "downloaded again when needed" },
    .{ .name = "artifacts", .parent = ".nerves", .tag = "nerves", .what = "Nerves toolchain and system cache", .regen = "mix deps.get in a Nerves project" },
    .{ .name = "dl", .parent = ".nerves", .tag = "nerves dl", .what = "Nerves download cache", .regen = "downloaded again when needed" },

    // JavaScript
    .{ .name = "node_modules", .parent = "lib", .tag = "npm global", .what = "Globally installed npm packages", .regen = "npm install -g ...", .bulk = false },
    .{ .name = "node_modules", .tag = "node", .what = "Node.js packages", .regen = "npm install (or yarn, pnpm, bun)" },
    .{ .name = "bower_components", .tag = "bower", .what = "Bower packages", .regen = "bower install" },
    .{ .name = ".next", .sibling = &.{"package.json"}, .tag = "next.js", .what = "Next.js build output", .regen = "next build" },
    .{ .name = ".nuxt", .sibling = &.{"package.json"}, .tag = "nuxt", .what = "Nuxt build output", .regen = "nuxt build" },
    .{ .name = ".svelte-kit", .sibling = &.{"package.json"}, .tag = "sveltekit", .what = "SvelteKit build output", .regen = "vite build" },
    .{ .name = ".angular", .sibling = &.{"package.json"}, .tag = "angular", .what = "Angular build cache", .regen = "ng build" },
    .{ .name = ".parcel-cache", .tag = "parcel", .what = "Parcel cache", .regen = "rebuilt by Parcel" },
    .{ .name = ".turbo", .tag = "turbo", .what = "Turborepo cache", .regen = "rebuilt by Turborepo" },
    .{ .name = "_cacache", .parent = ".npm", .tag = "npm cache", .what = "npm package cache", .regen = "downloaded again when needed" },
    .{ .name = ".pnpm-store", .tag = "pnpm store", .what = "pnpm package store", .regen = "pnpm install" },

    // Python
    .{ .child = &.{"pyvenv.cfg"}, .parent = "venvs", .tag = "pipx venv", .what = "Virtualenv of an installed tool", .regen = "reinstall the tool", .bulk = false },
    .{ .child = &.{"pyvenv.cfg"}, .parent = "tools", .tag = "tool venv", .what = "Virtualenv of an installed tool", .regen = "reinstall the tool", .bulk = false },
    .{ .child = &.{"pyvenv.cfg"}, .tag = "venv", .what = "Python virtualenv", .regen = "python -m venv and pip install, or uv sync" },
    .{ .name = "__pycache__", .tag = "pycache", .what = "Python bytecode cache", .regen = "recreated when imported" },
    .{ .name = ".tox", .tag = "tox", .what = "tox environments", .regen = "tox" },
    .{ .name = ".nox", .tag = "nox", .what = "nox environments", .regen = "nox" },
    .{ .name = ".pixi", .sibling = &.{ "pixi.toml", "pyproject.toml" }, .tag = "pixi", .what = "pixi environments", .regen = "pixi install" },
    .{ .name = ".mypy_cache", .tag = "mypy cache", .what = "mypy cache", .regen = "rebuilt by mypy" },
    .{ .name = ".pytest_cache", .tag = "pytest cache", .what = "pytest cache", .regen = "rebuilt by pytest" },
    .{ .name = ".ruff_cache", .tag = "ruff cache", .what = "Ruff cache", .regen = "rebuilt by ruff" },
    .{ .name = ".hypothesis", .tag = "hypothesis", .what = "Hypothesis example database", .regen = "rebuilt by Hypothesis" },
    .{ .name = "pip", .parent = ".cache", .tag = "pip cache", .what = "pip download cache", .regen = "downloaded again when needed" },
    .{ .name = "uv", .parent = ".cache", .tag = "uv cache", .what = "uv package cache", .regen = "downloaded again when needed" },

    // Rust, Go
    .{ .name = "target", .sibling = &.{"Cargo.toml"}, .tag = "cargo", .what = "Cargo build output", .regen = "cargo build" },
    .{ .name = "registry", .parent = ".cargo", .tag = "cargo cache", .what = "Cargo registry cache", .regen = "downloaded again when needed" },
    .{ .name = "vendor", .sibling = &.{"go.mod"}, .tag = "go vendor", .what = "Vendored Go modules, often committed", .regen = "go mod vendor", .bulk = false },

    // JVM
    .{ .name = "target", .sibling = &.{"pom.xml"}, .tag = "maven", .what = "Maven build output", .regen = "mvn package" },
    .{ .name = "build", .sibling = &.{ "build.gradle", "build.gradle.kts" }, .tag = "gradle", .what = "Gradle build output", .regen = "gradle build" },
    .{ .name = ".gradle", .sibling = &.{ "build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts" }, .tag = "gradle cache", .what = "Gradle project cache", .regen = "gradle build" },
    .{ .name = "caches", .parent = ".gradle", .tag = "gradle cache", .what = "Gradle dependency cache", .regen = "downloaded again when needed" },
    .{ .name = "repository", .parent = ".m2", .tag = "maven repo", .what = "Maven local repository", .regen = "downloaded again when needed" },
    .{ .name = "target", .sibling = &.{ "build.sbt", "project.clj", "deps.edn" }, .tag = "jvm target", .what = "sbt, Leiningen or Clojure build output", .regen = "rebuild the project" },
    .{ .name = ".bloop", .tag = "bloop", .what = "Bloop build server data", .regen = "rebuilt by Bloop" },
    .{ .name = ".metals", .tag = "metals", .what = "Metals language server data", .regen = "rebuilt by Metals" },
    .{ .name = ".cpcache", .tag = "clj cache", .what = "Clojure classpath cache", .regen = "rebuilt by clojure" },

    // .NET
    .{ .name = "bin", .sibling = &.{ "*.csproj", "*.fsproj", "*.vbproj" }, .tag = ".net bin", .what = ".NET build output", .regen = "dotnet build" },
    .{ .name = "obj", .sibling = &.{ "*.csproj", "*.fsproj", "*.vbproj" }, .tag = ".net obj", .what = ".NET intermediate output", .regen = "dotnet build" },

    // Ruby, PHP
    .{ .name = "bundle", .parent = "vendor", .tag = "bundler", .what = "Bundler-installed gems", .regen = "bundle install" },
    .{ .name = "vendor", .sibling = &.{"composer.json"}, .tag = "composer", .what = "Composer packages", .regen = "composer install" },

    // Apple
    .{ .name = ".build", .sibling = &.{"Package.swift"}, .tag = "swiftpm", .what = "Swift package build output", .regen = "swift build" },
    .{ .name = "Pods", .sibling = &.{"Podfile"}, .tag = "cocoapods", .what = "CocoaPods dependencies", .regen = "pod install" },
    .{ .name = "DerivedData", .tag = "xcode", .what = "Xcode build output", .regen = "rebuilt by Xcode" },

    // Haskell, OCaml, Zig, Dart, Elm
    .{ .name = "dist-newstyle", .tag = "cabal", .what = "Cabal build output", .regen = "cabal build" },
    .{ .name = ".stack-work", .tag = "stack", .what = "Stack build output", .regen = "stack build" },
    .{ .name = "_build", .sibling = &.{"dune-project"}, .tag = "dune", .what = "Dune build output", .regen = "dune build" },
    .{ .name = "_opam", .tag = "opam", .what = "Local opam switch", .regen = "opam switch create ." },
    .{ .name = ".zig-cache", .tag = "zig cache", .what = "Zig build cache", .regen = "zig build" },
    .{ .name = "zig-cache", .tag = "zig cache", .what = "Zig build cache", .regen = "zig build" },
    .{ .name = "zig-out", .sibling = &.{"build.zig"}, .tag = "zig out", .what = "Zig build output", .regen = "zig build" },
    .{ .name = ".dart_tool", .sibling = &.{"pubspec.yaml"}, .tag = "dart", .what = "Dart tool data and packages", .regen = "dart pub get" },
    .{ .name = "build", .sibling = &.{"pubspec.yaml"}, .tag = "flutter", .what = "Flutter build output", .regen = "flutter build" },
    .{ .name = "elm-stuff", .tag = "elm", .what = "Elm build output and packages", .regen = "elm make" },

    // Other tools
    .{ .name = ".terraform", .tag = "terraform", .what = "Terraform providers and modules", .regen = "terraform init" },
    .{ .name = ".direnv", .tag = "direnv", .what = "direnv environment cache", .regen = "direnv allow" },
    .{ .child = &.{"CMakeCache.txt"}, .tag = "cmake", .what = "CMake build directory", .regen = "cmake with the original options", .bulk = false },
};

pub const Sizes = struct {
    blocks: u64 = 0,
    size: u64 = 0,
    count: u32 = 0,

    fn add(self: *Sizes, o: Sizes) void {
        self.blocks +|= o.blocks;
        self.size +|= o.size;
        self.count +|= o.count;
    }

    // The size that is currently displayed (disk usage or apparent size).
    pub fn shown(self: Sizes) u64 {
        return if (main.config.show_blocks) self.blocks else self.size;
    }
};

// Directories that matched a rule, and the rule index.
var matched: std.AutoHashMapUnmanaged(*model.Dir, u16) = .empty;
// Directories with dependency directories somewhere below them.
var inside: std.AutoHashMapUnmanaged(*model.Dir, Sizes) = .empty;
var dirty = true;

pub fn enabled() bool {
    return main.config.deps and !main.config.binreader;
}

// The tree changed; analyze again when next needed.
pub fn invalidate() void {
    dirty = true;
}

pub fn ensure() void {
    if (!dirty or !enabled()) return;
    dirty = false;
    index.init();
    matched.clearRetainingCapacity();
    inside.clearRetainingCapacity();
    const s = walk(model.root, markersOf(model.root));
    if (s.count > 0) inside.put(main.allocator, model.root, s) catch unreachable;
}

pub fn ruleOf(d: *model.Dir) ?*const Rule {
    if (!enabled()) return null;
    return if (matched.get(d)) |i| &rules[i] else null;
}

pub fn insideOf(d: *model.Dir) ?Sizes {
    if (!enabled()) return null;
    return inside.get(d);
}

// The rule of `d` or of the dependency directory it is in.
pub fn enclosing(d: *model.Dir) ?*const Rule {
    if (!enabled()) return null;
    var it: ?*model.Dir = d;
    while (it) |p| : (it = p.parent)
        if (matched.get(p)) |i| return &rules[i];
    return null;
}

// Matching. The marker file names used by the rules are numbered, so that the
// markers present in a directory can be collected as a bitset in one pass over
// its entries.
const index = struct {
    var ready = false;
    var markers: std.StringHashMapUnmanaged(u6) = .empty;
    var suffixes: std.ArrayListUnmanaged(struct { suffix: []const u8, bit: u6 }) = .empty;
    var by_name: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(u16)) = .empty;
    var generic: std.ArrayListUnmanaged(u16) = .empty;
    var sibling_mask: [rules.len]u64 = undefined;
    var child_mask: [rules.len]u64 = undefined;

    fn bit(m: []const u8) u6 {
        if (m[0] == '*') {
            for (suffixes.items) |s| if (std.mem.eql(u8, s.suffix, m[1..])) return s.bit;
        } else if (markers.get(m)) |b| return b;
        const b: u6 = @intCast(markers.count() + suffixes.items.len);
        if (m[0] == '*') suffixes.append(main.allocator, .{ .suffix = m[1..], .bit = b }) catch unreachable
        else markers.put(main.allocator, m, b) catch unreachable;
        return b;
    }

    fn mask(list: []const []const u8) u64 {
        var r: u64 = 0;
        for (list) |m| r |= @as(u64, 1) << bit(m);
        return r;
    }

    fn init() void {
        if (ready) return;
        ready = true;
        for (rules, 0..) |r, i| {
            sibling_mask[i] = mask(r.sibling);
            child_mask[i] = mask(r.child);
            if (r.name.len == 0) {
                generic.append(main.allocator, @intCast(i)) catch unreachable;
            } else {
                const gop = by_name.getOrPut(main.allocator, r.name) catch unreachable;
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                gop.value_ptr.append(main.allocator, @intCast(i)) catch unreachable;
            }
        }
    }
};

fn markersOf(d: *model.Dir) u64 {
    var present: u64 = 0;
    var it = d.sub.ptr;
    while (it) |e| : (it = e.next.ptr) {
        const n = e.name();
        if (index.markers.get(n)) |b| present |= @as(u64, 1) << b;
        for (index.suffixes.items) |s|
            if (std.mem.endsWith(u8, n, s.suffix)) { present |= @as(u64, 1) << s.bit; };
    }
    return present;
}

fn parentOk(r: *const Rule, parent_name: []const u8) bool {
    return if (r.parent) |p| std.mem.eql(u8, p, parent_name) else true;
}

// Rules that apply to entry `name` in a directory called `parent_name` whose
// entries contain the markers in `present`.
fn matchByName(parent_name: []const u8, name: []const u8, present: u64) ?u16 {
    const list = index.by_name.get(name) orelse return null;
    for (list.items) |i| {
        const r = &rules[i];
        if (!parentOk(r, parent_name)) continue;
        if (r.sibling.len > 0 and present & index.sibling_mask[i] == 0) continue;
        if (r.child.len > 0) continue; // not used in combination with a name
        return i;
    }
    return null;
}

fn matchGeneric(parent_name: []const u8, child_present: u64) ?u16 {
    for (index.generic.items) |i| {
        if (child_present & index.child_mask[i] != 0 and parentOk(&rules[i], parent_name)) return i;
    }
    return null;
}

fn walk(d: *model.Dir, present: u64) Sizes {
    var total = Sizes{};
    const dname = std.fs.path.basename(d.entry.name());
    var it = d.sub.ptr;
    while (it) |e| : (it = e.next.ptr) {
        const cd = e.dir() orelse continue;
        var cpresent: u64 = 0;
        const rule = matchByName(dname, e.name(), present) orelse blk: {
            cpresent = markersOf(cd);
            break :blk matchGeneric(dname, cpresent);
        };
        if (rule) |r| {
            matched.put(main.allocator, cd, r) catch unreachable;
            total.add(.{ .blocks = e.pack.blocks, .size = e.size, .count = 1 });
            continue;
        }
        const s = walk(cd, cpresent);
        if (s.count > 0) {
            inside.put(main.allocator, cd, s) catch unreachable;
            total.add(s);
        }
    }
    return total;
}


// A dependency directory found below the item that is to be cleaned.
pub const Candidate = struct {
    parent: *model.Dir,
    entry: *model.Entry,
    rule: u16,
    // Path relative to the item being cleaned, for display.
    path: [:0]const u8,
    selected: bool,

    pub fn sizes(self: *const Candidate) Sizes {
        return .{ .blocks = self.entry.pack.blocks, .size = self.entry.size, .count = 1 };
    }
};

// Collect the dependency directories in or at `e` (an entry of `parent`),
// largest first. Paths are allocated with `alloc`.
pub fn collect(alloc: std.mem.Allocator, parent: *model.Dir, e: *model.Entry, out: *std.ArrayListUnmanaged(Candidate)) void {
    ensure();
    const d = e.dir() orelse return;
    if (matched.get(d)) |r| {
        out.append(alloc, .{ .parent = parent, .entry = e, .rule = r, .path = alloc.dupeZ(u8, e.name()) catch unreachable, .selected = rules[r].bulk }) catch unreachable;
    } else if (inside.contains(d)) {
        var path: std.ArrayListUnmanaged(u8) = .empty;
        defer path.deinit(alloc);
        collectIn(alloc, d, &path, out);
    }
    std.mem.sort(Candidate, out.items, {}, struct {
        fn lt(_: void, a: Candidate, b: Candidate) bool {
            return a.sizes().shown() > b.sizes().shown();
        }
    }.lt);
}

fn collectIn(alloc: std.mem.Allocator, d: *model.Dir, path: *std.ArrayListUnmanaged(u8), out: *std.ArrayListUnmanaged(Candidate)) void {
    var it = d.sub.ptr;
    while (it) |e| : (it = e.next.ptr) {
        const cd = e.dir() orelse continue;
        const len = path.items.len;
        defer path.shrinkRetainingCapacity(len);
        if (len > 0) path.append(alloc, '/') catch unreachable;
        path.appendSlice(alloc, e.name()) catch unreachable;
        if (matched.get(cd)) |r| {
            out.append(alloc, .{ .parent = d, .entry = e, .rule = r, .path = alloc.dupeZ(u8, path.items) catch unreachable, .selected = rules[r].bulk }) catch unreachable;
        } else if (inside.contains(cd)) {
            collectIn(alloc, cd, path, out);
        }
    }
}


test "rules" {
    for (rules) |r| {
        try std.testing.expect(r.tag.len <= 13);
        try std.testing.expect(r.name.len > 0 or r.child.len > 0);
    }
}

test "detection" {
    const alloc = main.allocator;
    const T = struct {
        fn dir(a: std.mem.Allocator, p: ?*model.Dir, name: []const u8) *model.Dir {
            const e = model.Entry.create(a, .dir, false, name);
            const d = e.dir().?;
            d.parent = p;
            if (p) |pp| {
                e.next.ptr = pp.sub.ptr;
                pp.sub.ptr = e;
            }
            e.pack.blocks = 8;
            e.size = 4096;
            return d;
        }
        fn file(a: std.mem.Allocator, p: *model.Dir, name: []const u8) void {
            const e = model.Entry.create(a, .reg, false, name);
            e.next.ptr = p.sub.ptr;
            p.sub.ptr = e;
        }
    };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const root = T.dir(a, null, "/home/x/projects");
    const app = T.dir(a, root, "app");
    T.file(a, app, "mix.exs");
    const deps = T.dir(a, app, "deps");
    _ = T.dir(a, deps, "node_modules"); // inside deps: not counted separately
    const build = T.dir(a, app, "_build");
    const assets = T.dir(a, app, "assets");
    const nm = T.dir(a, assets, "node_modules");
    const plain = T.dir(a, root, "notes");
    const plain_deps = T.dir(a, plain, "deps"); // no mix.exs: not a dependency dir
    const venv = T.dir(a, root, ".venv");
    T.file(a, venv, "pyvenv.cfg");
    const gleam = T.dir(a, root, "gl");
    T.file(a, gleam, "gleam.toml");
    const gbuild = T.dir(a, gleam, "build");
    const lib = T.dir(a, root, "lib");
    const global_nm = T.dir(a, lib, "node_modules");
    const cs = T.dir(a, root, "cs");
    T.file(a, cs, "App.csproj");
    const csbin = T.dir(a, cs, "bin");

    const saved_root = model.root;
    defer {
        model.root = saved_root;
        invalidate();
    }
    model.root = root;
    const saved = main.config.deps;
    defer main.config.deps = saved;
    main.config.deps = true;
    invalidate();
    ensure();

    try std.testing.expectEqualStrings("mix deps", ruleOf(deps).?.tag);
    try std.testing.expectEqualStrings("mix build", ruleOf(build).?.tag);
    try std.testing.expectEqualStrings("node", ruleOf(nm).?.tag);
    try std.testing.expectEqualStrings("venv", ruleOf(venv).?.tag);
    try std.testing.expectEqualStrings("gleam build", ruleOf(gbuild).?.tag);
    try std.testing.expectEqualStrings("npm global", ruleOf(global_nm).?.tag);
    try std.testing.expectEqualStrings(".net bin", ruleOf(csbin).?.tag);
    try std.testing.expect(ruleOf(plain_deps) == null);
    try std.testing.expect(ruleOf(app) == null);
    try std.testing.expectEqual(@as(u32, 3), insideOf(app).?.count);
    try std.testing.expectEqual(@as(u32, 1), insideOf(assets).?.count);
    try std.testing.expect(insideOf(plain) == null);
    try std.testing.expectEqualStrings("mix deps", enclosing(deps.sub.ptr.?.dir().?).?.tag);

    var list: std.ArrayListUnmanaged(Candidate) = .empty;
    collect(a, root, &app.entry, &list);
    try std.testing.expectEqual(@as(usize, 3), list.items.len);
    var found_nm = false;
    for (list.items) |cnd| {
        if (std.mem.eql(u8, cnd.path, "assets/node_modules")) found_nm = true;
        try std.testing.expect(cnd.selected);
    }
    try std.testing.expect(found_nm);
}
