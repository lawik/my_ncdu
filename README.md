<!--
SPDX-FileCopyrightText: Yorhel <projects@yorhel.nl>
SPDX-License-Identifier: MIT
-->

# ncdu-zig

> **Local changes on top of ncdu 2.9.2:**
>
> - **Ghostty:** works when `TERM=xterm-ghostty` has no terminfo entry (e.g.
>   under `sudo`) by finding Ghostty's bundled entry or falling back to
>   `xterm-256color`; switches off grapheme clustering (mode 2027) while
>   running so emoji file names don't corrupt the screen; asks for bright
>   colors directly instead of relying on bold-is-bright.
> - **Git awareness:** while browsing (never during the scan), repositories on
>   screen are checked in the background for uncommitted changes, commits that
>   are not on any remote and stashes. See `GIT STATUS` in `ncdu.1`, the `G`
>   key and `--no-git`. Deleting something that contains a repository shows
>   what would be lost.
> - **Dependency directories:** recognizes dependency, build and cache
>   directories of many ecosystems (Elixir/Erlang/Gleam, Node, Python, Rust,
>   JVM, .NET, Swift, ...) from the scanned tree. A column shows how much of
>   each directory is deps, and `D` lists them for review and deletion. See
>   `DEPENDENCY DIRECTORIES` in `ncdu.1` and `--no-deps`.
> - **Cloud storage (macOS):** iCloud Drive, `~/Library/CloudStorage` (File
>   Provider folders of Dropbox, Google Drive, OneDrive, ...) and cloud
>   placeholders are not scanned by default, as listing them can be very slow.
>   Use `--include-cloud` to scan them.
> - **Faster scanning on macOS:** directories are read with
>   `getattrlistbulk(2)`, which returns entries with their attributes in bulk
>   instead of a `stat()` per entry, and scanning uses one thread per
>   performance core by default (`-t` to override).
> - On macOS, links against Homebrew's ncurses when installed
>   (`-Dncurses-prefix=...` to override).

## Description

Ncdu is a disk usage analyzer with an ncurses interface. It is designed to find
space hogs on a remote server where you don't have an entire graphical setup
available, but it is a useful tool even on regular desktop systems. Ncdu aims
to be fast, simple and easy to use, and should be able to run in any minimal
POSIX-like environment with ncurses installed.

See the [ncdu 2 release announcement](https://dev.yorhel.nl/doc/ncdu2) for
information about the differences between this Zig implementation (2.x) and the
C version (1.x).

## Requirements

- Zig 0.14 or 0.15
- Some sort of POSIX-like OS
- ncurses
- libzstd

## Install

You can use the Zig build system if you're familiar with that.

There's also a handy Makefile that supports the typical targets, e.g.:

```
make
sudo make install PREFIX=/usr
```
