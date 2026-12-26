#+test
#+build darwin
package main

// Host tests of the document commands: the converter's destination walk, stage
// ownership and publication, with synchronous fault injection. Synthetic data.

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import catalog "../../catalog"
import pdfcli "../../pdfcli"
import wc "../../workflowconvert"

// Counts and fails the calls of a real Convert_Io.
@(private = "file")
Probe :: struct {
	real:                               Convert_Io,
	// The call with this 1-based number among open_dir and identify fails.
	fail_walk, walk_calls:              int,
	opened, closed, made, creates:      int,
	unlinks, dir_syncs:                 int,
	effect:                             bool,
	dir_fd:                             i32,
	zero_nonce, short_writes:           bool,
	fail_write, fail_sync, fail_close:  bool,
	fail_dir_sync, fail_out:            bool,
	fail_rename_at, renames, writes:    int,
	out:                                strings.Builder,
	// Another writer's marker replaces the stage name after this write call.
	substitute_at:                      int,
	// lifetime: the name lives in the publisher's frame; only substitute reads
	// it, during the calls of that publication.
	stage:                              cstring,
	dir_of_stage:                       i32,
	substitute_on_rename:               bool,
	// The entry or custody answer is refused.
	unreadable_entry, no_custody:       bool,
	// Somebody makes a group writable directory just before ours.
	shared_first:                       bool,
	// Somebody makes a private one just before ours.
	raced_first, fail_parent_sync:      bool,
	parent_fd:                          i32,
	parent_syncs:                       int,
	// The effects in order, in the temporary allocator.
	events:                             [dynamic]string,
	// lifetime: the sweep of the test frame that owns the probe.
	sweep:                              ^Sweep,
	walk_at:                            int, // the sweep count at the first open_dir
	// The close with this 1-based number fails after closing for real.
	fail_close_at:                      int,
	// The release of discovery's handles with this 1-based number does the same.
	releases, fail_release:             int,
	// Those releases whose real close succeeded, whatever was then reported.
	freed:                              int,
	// The last close of the directory or of its parent fails after closing.
	fail_dir_release:                   bool,
	fail_parent_release:                bool,
	// The last two descriptors closed during publication, oldest first.
	last_closed:                        [2]i32,
}

@(private = "file")
probe_open_dir :: proc(ctx: rawptr, dir: i32, name: cstring) -> (i32, posix.Errno) {
	p := (^Probe)(ctx)
	if p.sweep != nil && p.walk_at == 0 {
		p.walk_at = p.sweep.count
	}
	p.walk_calls += 1
	if p.walk_calls == p.fail_walk {
		return -1, .EIO
	}
	fd, err := p.real.open_dir(nil, dir, name)
	if fd >= 0 {
		p.opened += 1
		// The directory that was just made.
		if p.made > 0 && dir == p.parent_fd {
			p.dir_fd = fd
		}
	}
	return fd, err
}

@(private = "file")
probe_identify :: proc(ctx: rawptr, fd: i32) -> (Identity, bool) {
	p := (^Probe)(ctx)
	p.walk_calls += 1
	if p.walk_calls == p.fail_walk {
		return {}, false
	}
	return p.real.identify(nil, fd)
}

@(private = "file")
probe_make_dir :: proc(ctx: rawptr, dir: i32, name: cstring) -> Convert_Made {
	p := (^Probe)(ctx)
	p.made += 1
	p.effect = true
	p.parent_fd = dir
	append(&p.events, "mkdir")
	if p.raced_first {
		_ = posix.mkdirat(posix.FD(dir), name, {.IRUSR, .IWUSR, .IXUSR})
	}
	if p.shared_first {
		_ = posix.mkdirat(posix.FD(dir), name, {.IRUSR, .IWUSR, .IXUSR})
		_ = posix.fchmodat(posix.FD(dir), name, {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IWGRP, .IXGRP}, {})
	}
	return p.real.make_dir(nil, dir, name)
}

@(private = "file")
probe_close :: proc(ctx: rawptr, fd: i32) -> bool {
	p := (^Probe)(ctx)
	p.closed += 1
	ok := p.real.close(nil, fd)
	return ok && p.closed != p.fail_close_at
}

@(private = "file")
probe_release :: proc(ctx: rawptr, fd: i32) -> bool {
	p := (^Probe)(ctx)
	p.releases += 1
	ok := p.real.release(nil, fd)
	if ok {
		p.freed += 1
	}
	return ok && p.releases != p.fail_release
}

@(private = "file")
probe_nonce :: proc(ctx: rawptr, dst: []u8) {
	p := (^Probe)(ctx)
	if p.zero_nonce {
		mem.zero_slice(dst)
		return
	}
	p.real.nonce(nil, dst)
}

@(private = "file")
probe_create :: proc(ctx: rawptr, dir: i32, name: cstring) -> (i32, posix.Errno) {
	p := (^Probe)(ctx)
	p.creates += 1
	p.effect = true
	append(&p.events, "create")
	fd, err := p.real.create(nil, dir, name)
	if fd >= 0 {
		p.opened += 1
		p.dir_of_stage, p.stage = dir, name
	}
	return fd, err
}

@(private = "file")
probe_entry :: proc(ctx: rawptr, dir: i32, name: cstring) -> (Identity, bool) {
	p := (^Probe)(ctx)
	if p.unreadable_entry {
		return {}, false
	}
	return p.real.entry(nil, dir, name)
}

@(private = "file")
probe_custody :: proc(ctx: rawptr, fd: i32) -> bool {
	p := (^Probe)(ctx)
	return !p.no_custody && p.real.custody(nil, fd)
}

// What another writer of the directory could do while the stage is written.
@(private = "file")
substitute :: proc(p: ^Probe) {
	_ = posix.unlinkat(posix.FD(p.dir_of_stage), p.stage, {})
	fd := posix.openat(posix.FD(p.dir_of_stage), p.stage, {.CREAT, .EXCL, .WRONLY, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd >= 0 {
		marker := "foreign"
		_ = posix.write(fd, raw_data(marker), len(marker))
		_ = posix.close(fd)
	}
}

@(private = "file")
probe_write :: proc(ctx: rawptr, fd: i32, data: []u8) -> (int, posix.Errno) {
	p := (^Probe)(ctx)
	p.writes += 1
	if p.writes == p.substitute_at {
		substitute(p)
	}
	if p.fail_write && p.writes > 1 {
		return -1, .ENOSPC
	}
	if p.short_writes || p.fail_write {
		if p.writes % 2 == 0 && p.short_writes {
			return -1, .EINTR
		}
		return p.real.write(nil, fd, data[:1])
	}
	return p.real.write(nil, fd, data)
}

@(private = "file")
probe_sync :: proc(ctx: rawptr, fd: i32) -> posix.Errno {
	p := (^Probe)(ctx)
	// The parent and the directory stay open, so no stage shares their number.
	if fd == p.parent_fd {
		p.parent_syncs += 1
		append(&p.events, "sync-parent")
		return .EIO if p.fail_parent_sync else p.real.sync(nil, fd)
	}
	if fd == p.dir_fd {
		p.dir_syncs += 1
		append(&p.events, "sync-dir")
		return .EIO if p.fail_dir_sync else p.real.sync(nil, fd)
	}
	append(&p.events, "sync-stage")
	return .EIO if p.fail_sync else p.real.sync(nil, fd)
}

// The descriptor is closed for real either way, so nothing leaks.
@(private = "file")
probe_file_close :: proc(ctx: rawptr, fd: i32) -> bool {
	p := (^Probe)(ctx)
	ok := p.real.close(nil, fd)
	p.closed += 1
	p.last_closed = {p.last_closed[1], fd}
	if (fd == p.dir_fd && p.fail_dir_release) || (fd == p.parent_fd && p.fail_parent_release) {
		return false
	}
	// A stage file: neither the directory nor its parent.
	return ok && !(p.fail_close && p.creates > 0 && fd != p.dir_fd && fd != p.parent_fd)
}

@(private = "file")
probe_rename :: proc(ctx: rawptr, dir: i32, from, to: cstring) -> posix.Errno {
	p := (^Probe)(ctx)
	p.renames += 1
	append(&p.events, "rename")
	if p.renames == p.fail_rename_at {
		if p.substitute_on_rename {
			substitute(p)
		}
		return .EIO
	}
	return p.real.rename(nil, dir, from, to)
}

@(private = "file")
probe_unlink :: proc(ctx: rawptr, dir: i32, name: cstring) {
	p := (^Probe)(ctx)
	p.unlinks += 1
	p.real.unlink(nil, dir, name)
}

@(private = "file")
probe_out :: proc(ctx: rawptr, data: string) -> bool {
	p := (^Probe)(ctx)
	strings.write_string(&p.out, data)
	return !p.fail_out
}

@(private = "file")
probe_io :: proc(p: ^Probe) -> Convert_Io {
	p.real = convert_host_io()
	p.out = strings.builder_make(context.temp_allocator)
	p.events = make([dynamic]string, context.temp_allocator)
	p.dir_fd, p.parent_fd = -2, -2
	return Convert_Io{
		ctx = p, open_dir = probe_open_dir, identify = probe_identify, entry = probe_entry, custody = probe_custody, make_dir = probe_make_dir,
		close = probe_close, release = probe_release, nonce = probe_nonce, create = probe_create, write = probe_write,
		sync = probe_sync, rename = probe_rename, unlink = probe_unlink, out = probe_out,
	}
}

// The system calls that build a fixture, replaceable by a recorder.
@(private = "file")
Fixture_Io :: struct {
	// lifetime: ctx is borrowed for one build_fixture call.
	ctx:       rawptr,
	// Fills in the X's of template and creates the directory, mode 0700.
	make_temp: proc(ctx: rawptr, template: cstring) -> bool,
	resolve:   proc(ctx: rawptr, path: cstring, out: []u8) -> bool,
	make_dir:  proc(ctx: rawptr, path: cstring) -> bool,
}

// A resolved private directory below tmp with src/ and a/b/c/ inside. Every
// name is complete before the call that uses it, and the first failure ends the
// setup: an empty base would turn "/src" into a path below the real root.
@(private = "file")
build_fixture :: proc(tmp: string, a: mem.Allocator, io: Fixture_Io) -> (base: string, ok: bool) {
	template, template_error := strings.concatenate({tmp, "/documents.XXXXXX"}, a)
	if template_error != nil {return "", false}
	held, held_error := strings.clone_to_cstring(template, a)
	if held_error != nil {return "", false}
	if !io.make_temp(io.ctx, held) {return "", false}
	// realpath writes at most PATH_MAX (1024) bytes on this system.
	resolved: [1024]u8
	if !io.resolve(io.ctx, held, resolved[:]) {return "", false}
	root, root_error := strings.clone(string(cstring(raw_data(resolved[:]))), a)
	if root_error != nil || root == "" {return "", false}
	for name in ([]string{"/src", "/a", "/a/b", "/a/b/c"}) {
		path, path_error := strings.concatenate({root, name}, a)
		if path_error != nil {return "", false}
		c_path, c_error := strings.clone_to_cstring(path, a)
		if c_error != nil {return "", false}
		if !io.make_dir(io.ctx, c_path) {return "", false}
	}
	return root, true
}

@(private = "file")
host_make_temp :: proc(ctx: rawptr, template: cstring) -> bool {
	return posix.mkdtemp(([^]u8)(template)) != nil
}

@(private = "file")
host_resolve :: proc(ctx: rawptr, path: cstring, out: []u8) -> bool {
	return posix.realpath(path, raw_data(out)) != nil
}

@(private = "file")
host_fixture_dir :: proc(ctx: rawptr, path: cstring) -> bool {
	return posix.mkdir(path, {.IRUSR, .IWUSR, .IXUSR}) == .OK
}

// The operator removes TMPDIR.
@(private = "file")
documents_fixture :: proc(t: ^testing.T) -> string {
	tmp := os.get_env_alloc("TMPDIR", context.temp_allocator)
	if tmp == "" {testing.fail_now(t, "no private TMPDIR")}
	base, ok := build_fixture(tmp, context.temp_allocator, {make_temp = host_make_temp, resolve = host_resolve, make_dir = host_fixture_dir})
	if !ok {testing.fail_now(t, "cannot create the fixture")}
	return base
}

// Every call a build would have made, with the allocations requested before it.
// It touches no file.
@(private = "file")
Fixture_Calls :: struct {
	sweep: ^Sweep,
	paths: [8]string, // borrowed from the arena of the build
	at:    [8]int,
	count: int,
}

@(private = "file")
record_call :: proc(ctx: rawptr, path: cstring) -> bool {
	c := (^Fixture_Calls)(ctx)
	if c.count >= len(c.paths) {return false}
	c.paths[c.count], c.at[c.count] = string(path), c.sweep.count
	c.count += 1
	return true
}

@(private = "file")
record_resolve :: proc(ctx: rawptr, path: cstring, out: []u8) -> bool {
	if !record_call(ctx, path) {return false}
	n := copy(out, "/private/fixture")
	out[n] = 0
	return true
}

// Each allocation of the setup is refused in turn: no call is made afterwards,
// and none ever names a path outside the fixture.
@(private = "file")
fixture_setup_refuses_partial_paths :: proc(t: ^testing.T) {
	unused: Probe
	expected := [6]string{
		"/private/tmp/documents.XXXXXX", "/private/tmp/documents.XXXXXX",
		"/private/fixture/src", "/private/fixture/a", "/private/fixture/a/b", "/private/fixture/a/b/c",
	}
	// The template twice, the base once and two for each of four directories.
	REQUESTS :: 11
	for fail in 0 ..= REQUESTS {
		sweep := Sweep{backing = context.temp_allocator, probe = &unused, fail = fail}
		calls := Fixture_Calls{sweep = &sweep}
		base, ok := build_fixture("/private/tmp", {sweep_proc, &sweep},
			{ctx = &calls, make_temp = record_call, resolve = record_resolve, make_dir = record_call})
		for i in 0 ..< min(calls.count, len(expected)) {
			testing.expect_value(t, calls.paths[i], expected[i])
			testing.expectf(t, fail == 0 || calls.at[i] < fail, "allocation %d was followed by a call", fail)
		}
		if fail == 0 {
			testing.expect(t, ok)
			testing.expect_value(t, base, "/private/fixture")
			testing.expect_value(t, sweep.count, REQUESTS)
			testing.expect_value(t, calls.count, len(expected))
		} else {
			testing.expectf(t, !ok && base == "" && sweep.count == fail, "allocation %d went on: %q, %d", fail, base, sweep.count)
			testing.expect(t, calls.count < len(expected))
		}
	}
}

@(private = "file")
in_dir :: proc(base, name: string) -> string {
	return strings.concatenate({base, name}, context.temp_allocator)
}

@(private = "file")
exists :: proc(path: string) -> bool {
	st: posix.stat_t
	return posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK
}

@(private = "file")
identity_of :: proc(t: ^testing.T, path: string) -> Identity {
	st: posix.stat_t
	testing.expect(t, posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK)
	return {u64(st.st_dev), u64(st.st_ino)}
}

@(private = "file")
read_text :: proc(path: string) -> string {
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	return string(data) if err == nil else "<unreadable>"
}

@(test)
documents_destination_failures_never_create :: proc(t: ^testing.T) {
	fixture_setup_refuses_partial_paths(t)
	base := documents_fixture(t)
	out := in_dir(base, "/a/b/c/out")
	trees := []Identity{identity_of(t, in_dir(base, "/src"))}
	clean: Probe
	io := probe_io(&clean)
	d, status := destination_open(io, out, trees, context.temp_allocator)
	testing.expect_value(t, status, Destination_Status.Ok)
	testing.expect_value(t, d.dir, i32(-1))
	destination_close(io, &d)
	testing.expect_value(t, clean.closed, clean.opened)
	// Every existing prefix is opened and identified, then the missing leaf.
	testing.expect(t, clean.walk_calls >= 2 * strings.count(base, "/") + 9)
	for k in 1 ..= clean.walk_calls {
		p := Probe{fail_walk = k}
		failing := probe_io(&p)
		got, result := destination_open(failing, out, trees, context.temp_allocator)
		testing.expect_value(t, result, Destination_Status.Failed)
		destination_close(failing, &got)
		testing.expect_value(t, p.closed, p.opened)
		testing.expect_value(t, p.made, 0)
	}
	// A failed close of each prefix ends the walk, with and without a successor:
	// "/" and its identity are calls 1 and 2, so the successor of close k is
	// opened by call 2k+1 and nothing is identified after it.
	prefixes := strings.count(out[:strings.last_index_byte(out, '/')], "/")
	for k in 1 ..= prefixes {
		for successor_fails in ([2]bool{false, true}) {
			p := Probe{fail_close_at = k, fail_walk = 2 * k + 1 if successor_fails else 0}
			failing := probe_io(&p)
			got, result := destination_open(failing, out, trees, context.temp_allocator)
			testing.expect_value(t, result, Destination_Status.Failed)
			testing.expect_value(t, got.parent, i32(-1))
			testing.expect_value(t, got.dir, i32(-1))
			testing.expect_value(t, p.walk_calls, 2 * k + 1)
			testing.expect_value(t, p.closed, p.opened)
			testing.expect_value(t, p.opened, k if successor_fails else k + 1)
			testing.expect_value(t, p.made, 0)
		}
	}
	testing.expect(t, !exists(out))
}

@(test)
documents_destination_inside_a_source :: proc(t: ^testing.T) {
	base := documents_fixture(t)
	trees := []Identity{identity_of(t, in_dir(base, "/a/b"))}
	paths := make([dynamic]string, context.temp_allocator)
	append(&paths, in_dir(base, "/a/b"), in_dir(base, "/a/b/new"), in_dir(base, "/a/b/c/out"))
	// Another spelling, where the volume ignores case.
	if exists(in_dir(base, "/A/B")) {
		append(&paths, in_dir(base, "/A/B/c/out"))
	}
	for path in paths {
		p: Probe
		io := probe_io(&p)
		d, status := destination_open(io, path, trees, context.temp_allocator)
		testing.expectf(t, status == .Inside, "%s: %v", path, status)
		destination_close(io, &d)
		testing.expect_value(t, p.closed, p.opened)
	}
	p: Probe
	io := probe_io(&p)
	d, status := destination_open(io, in_dir(base, "/a/sibling"), trees, context.temp_allocator)
	testing.expect_value(t, status, Destination_Status.Ok)
	destination_close(io, &d)
	testing.expect_value(t, p.closed, p.opened)
}

@(private = "file")
Run :: struct {
	results:    []wc.Result,
	status:     int,
	diagnostic: string,
}

@(private = "file")
SOURCES := [2]wc.Source{{name = "/s/a.json"}, {name = "/s/b.json"}}

// Rows with one note each: the table in `table`, the lists in `a`. ok is false
// when any of it could not be had, and then nothing of it may be used.
@(private = "file")
documents_results :: proc(a: mem.Allocator, count: int, table := context.temp_allocator) -> (results: []wc.Result, ok: bool) {
	rows, rows_error := make([]wc.Result, count, table)
	if rows_error != nil {return nil, false}
	for &result, i in rows {
		notes, notes_error := make([dynamic]wc.Finding, a)
		refusals, refusals_error := make([dynamic]wc.Finding, a)
		if notes_error != nil || refusals_error != nil {return nil, false}
		result = {source = i, id = "a" if i == 0 else "b", notes = notes, refusals = refusals}
		result.bytes = transmute([]u8)string("document-bytes" if i == 0 else "second-bytes")
		if _, err := append(&result.notes, wc.Finding{.Result_Limit, "workflow", "", ""}); err != nil {
			return nil, false
		}
	}
	return rows, true
}

// Publishes `count` results into base/a/out through the probe.
@(private = "file")
documents_publish :: proc(t: ^testing.T, p: ^Probe, base: string, count: int, json := false) -> Run {
	io := probe_io(p)
	out := in_dir(base, "/a/out")
	trees := []Identity{identity_of(t, in_dir(base, "/src"))}
	// The fixture is complete before any effect can happen.
	results, built := documents_results(context.temp_allocator, count)
	if !testing.expect(t, built, "the result fixture") {return {status = -1}}
	dest, opened := destination_open(io, out, trees, context.temp_allocator)
	defer destination_close(io, &dest)
	testing.expect_value(t, opened, Destination_Status.Ok)
	// A missing directory's descriptor is learned when it is opened.
	p.parent_fd = dest.parent
	if dest.dir >= 0 {p.dir_fd = dest.dir}
	io.close = probe_file_close
	run := Run{results = results}
	run.status, run.diagnostic = convert_finish(io, SOURCES[:], run.results, &dest, out, trees, json, context.temp_allocator)
	return run
}

@(private = "file")
make_out :: proc(t: ^testing.T, base: string) -> string {
	out := in_dir(base, "/a/out")
	testing.expect(t, posix.mkdir(strings.clone_to_cstring(out, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	return out
}

@(private = "file")
STAGE :: "/.noko-convert-0000000000000000"

// A file path as a report must show it, spelled here and not by the writer:
// JSON escapes it, and a text line replaces its control bytes. In the temporary
// allocator.
@(private = "file")
report_path :: proc(path: string, json: bool) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< len(path) {
		c := path[i]
		switch {
		case !json:
			strings.write_byte(&b, '?' if c < 0x20 || c == 0x7f else c)
		case c == '"' || c == '\\':
			strings.write_byte(&b, '\\')
			strings.write_byte(&b, c)
		case c == '\n': strings.write_string(&b, `\n`)
		case c == '\r': strings.write_string(&b, `\r`)
		case c == '\t': strings.write_string(&b, `\t`)
		case c == '\b': strings.write_string(&b, `\b`)
		case c == '\f': strings.write_string(&b, `\f`)
		case c < 0x20: fmt.sbprintf(&b, "\\u00%02x", c)
		case:
			strings.write_byte(&b, c)
		}
	}
	return strings.to_string(b)
}

// A quote, a backslash, a tab and DEL, against hand written bytes and against
// the report of the production writer.
@(private = "file")
report_paths_are_encoded :: proc(t: ^testing.T) {
	path := "/q\"b\\t\td\x7f"
	text_path := `/q"b\t?d?`
	json_path := strings.concatenate({`/q\"b\\t\td`, "\x7f"}, context.temp_allocator)
	testing.expect_value(t, report_path(path, false), text_path)
	testing.expect_value(t, report_path(path, true), json_path)
	// Neither the raw path nor a second escaping is what a report holds.
	testing.expect(t, report_path(path, false) != path && report_path(path, true) != path)
	testing.expect(t, report_path(report_path(path, true), true) != json_path)

	results := []wc.Result{{source = 0, id = "a", file = path}}
	text, text_ok := wc.format_text(SOURCES[:], results, true, context.temp_allocator)
	testing.expect(t, text_ok)
	testing.expect_value(t, text, strings.concatenate({"converted a -> ", text_path, "\n"}, context.temp_allocator))
	json, json_ok := wc.format_json(SOURCES[:], results, context.temp_allocator)
	testing.expect(t, json_ok)
	testing.expect_value(t, json, strings.concatenate({
		`{"converted":[{"file":"`, json_path, `","id":"a","notes":[],"source":"/s/a.json"}],"refused":[]}`, "\n",
	}, context.temp_allocator))
}

@(test)
documents_publication_writes_exact_private_files :: proc(t: ^testing.T) {
	base := documents_fixture(t)
	p := Probe{short_writes = true}
	run := documents_publish(t, &p, base, 2)
	testing.expect_value(t, run.status, 0)
	testing.expect_value(t, run.diagnostic, "")
	testing.expect_value(t, p.made, 1)
	for name, body in ([2]string{"document-bytes", "second-bytes"}) {
		path := in_dir(base, "/a/out/a.json" if body == 0 else "/a/out/b.json")
		testing.expect_value(t, read_text(path), name)
		st: posix.stat_t
		testing.expect(t, posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK)
		testing.expect_value(t, transmute(u16)st.st_mode & 0o777, u16(0o600))
	}

	// A new directory is confirmed through its parent before the first stage,
	// and synced itself once after the last rename. An existing one, or one
	// somebody else made first, needs no parent sync.
	NEW :: "mkdir,sync-parent,create,sync-stage,rename,create,sync-stage,rename,sync-dir"
	RACED :: "mkdir,create,sync-stage,rename,create,sync-stage,rename,sync-dir"
	EXISTING :: "create,sync-stage,rename,create,sync-stage,rename,sync-dir"
	for order in ([3]string{NEW, RACED, EXISTING}) {
		base = documents_fixture(t)
		if order == EXISTING {
			_ = make_out(t, base)
		}
		ordered := Probe{raced_first = order == RACED}
		run = documents_publish(t, &ordered, base, 2)
		testing.expect_value(t, run.status, 0)
		testing.expect_value(t, strings.join(ordered.events[:], ",", context.temp_allocator), order)
		testing.expect_value(t, ordered.opened, ordered.closed)
	}
	base = documents_fixture(t)
	unconfirmed := Probe{fail_parent_sync = true}
	run = documents_publish(t, &unconfirmed, base, 2)
	testing.expect_value(t, run.status, 1)
	testing.expect_value(t, run.diagnostic,
		strings.concatenate({"cannot confirm the new directory ", base, "/a/out"}, context.temp_allocator))
	testing.expect_value(t, strings.join(unconfirmed.events[:], ",", context.temp_allocator), "mkdir,sync-parent")
	testing.expect_value(t, unconfirmed.creates, 0)
	testing.expect_value(t, unconfirmed.opened, unconfirmed.closed)
	testing.expect(t, exists(in_dir(base, "/a/out")))
	testing.expect(t, !exists(strings.concatenate({base, "/a/out", STAGE}, context.temp_allocator)))
	testing.expect_value(t, strings.to_string(unconfirmed.out), "")

	// One committed and one failed publication in a new directory.
	base = documents_fixture(t)
	mixed := Probe{fail_rename_at = 2}
	run = documents_publish(t, &mixed, base, 2)
	testing.expect_value(t, run.status, 1)
	testing.expect_value(t, mixed.parent_syncs, 1)
	testing.expect_value(t, mixed.dir_syncs, 1)
	testing.expect_value(t, mixed.opened, mixed.closed)

	// The name is taken over after the create: nothing of it is published.
	for unreadable in ([2]bool{false, true}) {
		base = documents_fixture(t)
		out := make_out(t, base)
		taken := Probe{zero_nonce = true, substitute_at = 0 if unreadable else 1, unreadable_entry = unreadable}
		run = documents_publish(t, &taken, base, 1)
		testing.expect_value(t, run.status, 1)
		testing.expect_value(t, taken.renames, 0)
		testing.expect_value(t, taken.unlinks, 0)
		testing.expect_value(t, taken.opened, taken.closed)
		testing.expect(t, !exists(in_dir(out, "/a.json")))
		testing.expect_value(t, read_text(strings.concatenate({out, STAGE}, context.temp_allocator)),
			"document-bytes" if unreadable else "foreign")
		testing.expect(t, strings.contains(strings.to_string(taken.out), "refused write-failed: document: a.json\n"))
	}

	// Ordinary directories take files; one that others can write to does not.
	Mode_Case :: struct {
		mode:  posix.mode_t,
		takes: bool,
	}
	ordinary := Mode_Case{{.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP, .IROTH, .IXOTH}, true}
	group := Mode_Case{{.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IWGRP, .IXGRP}, false}
	others := Mode_Case{{.IRUSR, .IWUSR, .IXUSR, .IROTH, .IWOTH, .IXOTH}, false}
	for c in ([]Mode_Case{ordinary, group, others}) {
		base = documents_fixture(t)
		out := make_out(t, base)
		testing.expect(t, posix.chmod(strings.clone_to_cstring(out, context.temp_allocator), c.mode) == .OK)
		moded: Probe
		run = documents_publish(t, &moded, base, 1)
		testing.expect_value(t, run.status, 0 if c.takes else 1)
		testing.expect_value(t, run.diagnostic, "" if c.takes else CONVERT_SHARED)
		testing.expect_value(t, moded.creates, 1 if c.takes else 0)
		testing.expect_value(t, exists(in_dir(out, "/a.json")), c.takes)
	}
	// Refused custody (another owner, an ACL), and a shared directory that
	// appears between the walk and the mkdir.
	for shared_first in ([2]bool{false, true}) {
		base = documents_fixture(t)
		refused := Probe{no_custody = !shared_first, shared_first = shared_first}
		run = documents_publish(t, &refused, base, 1)
		testing.expect_value(t, run.status, 1)
		testing.expect_value(t, run.diagnostic, CONVERT_SHARED)
		testing.expect_value(t, refused.made, 1)
		testing.expect_value(t, refused.creates, 0)
		testing.expect(t, !exists(in_dir(base, "/a/out/a.json")))
	}
}

@(test)
documents_stage_collision_keeps_the_foreign_entry :: proc(t: ^testing.T) {
	for link in ([2]bool{false, true}) {
		base := documents_fixture(t)
		out := make_out(t, base)
		stage := strings.concatenate({out, STAGE}, context.temp_allocator)
		marker := in_dir(base, "/marker")
		testing.expect(t, os.write_entire_file(marker if link else stage, transmute([]u8)string("foreign")) == nil)
		if link {
			testing.expect(t, posix.symlink(strings.clone_to_cstring(marker, context.temp_allocator), strings.clone_to_cstring(stage, context.temp_allocator)) == .OK)
		}
		p := Probe{zero_nonce = true}
		run := documents_publish(t, &p, base, 1)
		testing.expect_value(t, run.status, 1)
		testing.expect_value(t, p.creates, CONVERT_STAGE_TRIES)
		testing.expect_value(t, p.unlinks, 0)
		testing.expect_value(t, read_text(stage), "foreign")
		testing.expect(t, !exists(in_dir(out, "/a.json")))
		testing.expect(t, strings.contains(strings.to_string(p.out), "refused write-failed: document: a.json\n"))
	}
}

@(test)
documents_owned_stage_is_removed_on_failure :: proc(t: ^testing.T) {
	faults := []Probe{{fail_write = true, zero_nonce = true}, {fail_sync = true, zero_nonce = true}, {fail_close = true, zero_nonce = true}}
	for fault in faults {
		base := documents_fixture(t)
		out := make_out(t, base)
		p := fault
		run := documents_publish(t, &p, base, 1)
		testing.expect_value(t, run.status, 1)
		testing.expect_value(t, p.unlinks, 1)
		testing.expect_value(t, p.renames, 0)
		testing.expect(t, !exists(strings.concatenate({out, STAGE}, context.temp_allocator)))
		testing.expect(t, !exists(in_dir(out, "/a.json")))
	}

	// The same failures after the name was taken over remove nothing.
	replaced := []Probe{
		{fail_sync = true, substitute_at = 1}, {fail_close = true, substitute_at = 1},
		{fail_rename_at = 1, substitute_on_rename = true},
	}
	for fault in replaced {
		base := documents_fixture(t)
		out := make_out(t, base)
		p := fault
		p.zero_nonce = true
		run := documents_publish(t, &p, base, 1)
		testing.expect_value(t, run.status, 1)
		testing.expect_value(t, p.unlinks, 0)
		testing.expect_value(t, p.opened, p.closed)
		testing.expect_value(t, read_text(strings.concatenate({out, STAGE}, context.temp_allocator)), "foreign")
		testing.expect(t, !exists(in_dir(out, "/a.json")))
	}
}

@(test)
documents_existing_file_is_not_replaced :: proc(t: ^testing.T) {
	base := documents_fixture(t)
	out := make_out(t, base)
	testing.expect(t, os.write_entire_file(in_dir(out, "/a.json"), transmute([]u8)string("old")) == nil)
	p := Probe{zero_nonce = true}
	run := documents_publish(t, &p, base, 1)
	testing.expect_value(t, run.status, 1)
	testing.expect_value(t, read_text(in_dir(out, "/a.json")), "old")
	testing.expect(t, !exists(strings.concatenate({out, STAGE}, context.temp_allocator)))
	testing.expect(t, strings.contains(strings.to_string(p.out), "refused output-exists: document: a.json\n"))
}

@(test)
documents_mixed_outcome_is_synced_once_and_reported_exactly :: proc(t: ^testing.T) {
	report_paths_are_encoded(t)
	for fail_sync in ([2]bool{false, true}) {
		base := documents_fixture(t)
		out := make_out(t, base)
		p := Probe{fail_rename_at = 2, fail_dir_sync = fail_sync}
		run := documents_publish(t, &p, base, 2)
		testing.expect_value(t, run.status, 1)
		testing.expect_value(t, p.dir_syncs, 1)
		testing.expect_value(t, run.diagnostic, strings.concatenate({"cannot confirm the files in ", out}, context.temp_allocator) if fail_sync else "")
		expected := strings.concatenate({
			"converted a -> ", report_path(in_dir(out, "/a.json"), false), "\n  note result-limit: workflow\n",
			"refused b (/s/b.json)\n  refused write-failed: document: b.json\n",
		}, context.temp_allocator)
		testing.expect_value(t, strings.to_string(p.out), expected)
		testing.expect_value(t, read_text(in_dir(out, "/a.json")), "document-bytes")
		testing.expect(t, !exists(in_dir(out, "/b.json")))
	}
}

@(test)
documents_failed_output_keeps_committed_files :: proc(t: ^testing.T) {
	base := documents_fixture(t)
	p := Probe{fail_out = true}
	run := documents_publish(t, &p, base, 2)
	testing.expect_value(t, run.status, 1)
	testing.expect_value(t, read_text(in_dir(base, "/a/out/a.json")), "document-bytes")
	testing.expect_value(t, read_text(in_dir(base, "/a/out/b.json")), "second-bytes")
}

// The directory or its parent fails to close after every effect: the call fails,
// each is closed once and in reverse order, and nothing is rolled back.
@(test)
documents_late_release_failures_fail_the_command :: proc(t: ^testing.T) {
	Fault :: struct {
		dir, parent: bool,
	}
	for fault in ([4]Fault{{}, {dir = true}, {parent = true}, {true, true}}) {
		for mixed in ([2]bool{false, true}) {
			base := documents_fixture(t)
			out := in_dir(base, "/a/out")
			late := fault.dir || fault.parent
			p := Probe{fail_dir_release = fault.dir, fail_parent_release = fault.parent, fail_rename_at = 2 if mixed else 0}
			run := documents_publish(t, &p, base, 2)
			testing.expect_value(t, run.status, 1 if late || mixed else 0)
			testing.expect_value(t, run.diagnostic,
				strings.concatenate({"cannot close the destination ", out}, context.temp_allocator) if late else "")
			testing.expect_value(t, p.last_closed, [2]i32{p.dir_fd, p.parent_fd})
			testing.expect_value(t, p.closed, p.opened)
			testing.expect_value(t, p.dir_syncs, 1)
			testing.expect_value(t, p.unlinks, 1 if mixed else 0)
			testing.expect_value(t, read_text(in_dir(out, "/a.json")), "document-bytes")
			testing.expect_value(t, exists(in_dir(out, "/b.json")), !mixed)
			second := strings.concatenate({"converted b -> ", report_path(in_dir(out, "/b.json"), false), "\n  note result-limit: workflow\n"}, context.temp_allocator)
			if mixed {
				second = "refused b (/s/b.json)\n  refused write-failed: document: b.json\n"
			}
			testing.expect_value(t, strings.to_string(p.out), strings.concatenate({
				"converted a -> ", report_path(in_dir(out, "/a.json"), false), "\n  note result-limit: workflow\n", second,
			}, context.temp_allocator))
		}
	}
}

// Two rows, the second refused with a detail that cannot fit a report. Every
// request is made through `a` and checked.
@(private = "file")
oversized_results :: proc(a: mem.Allocator) -> (results: []wc.Result, ready: bool) {
	rows, built := documents_results(a, 2, a)
	if !built {return nil, false}
	huge, huge_error := make([]u8, wc.MAX_REPORT_BYTES, a)
	if huge_error != nil {return nil, false}
	for &c in huge {c = 'x'}
	if _, err := append(&rows[1].refusals, wc.Finding{.Memory, "workflow", "memories", string(huge)}); err != nil {
		return nil, false
	}
	return rows, true
}

// Nothing is walked unless the whole fixture exists.
@(private = "file")
oversized_publication :: proc(t: ^testing.T, p: ^Probe, base: string, a: mem.Allocator) -> (ran: bool) {
	results, ready := oversized_results(a)
	if !ready {return false}
	out := in_dir(base, "/a/out")
	trees := []Identity{identity_of(t, in_dir(base, "/src"))}
	io := probe_io(p)
	dest, opened := destination_open(io, out, trees, context.temp_allocator)
	defer destination_close(io, &dest)
	testing.expect_value(t, opened, Destination_Status.Ok)
	status, diagnostic := convert_finish(io, SOURCES[:], results, &dest, out, trees, true, context.temp_allocator)
	testing.expect_value(t, status, 1)
	testing.expect_value(t, diagnostic, "workflow convert: the report would exceed 16 MiB")
	return true
}

// A report past its cap stops the command before the destination is made.
@(test)
documents_oversized_report_writes_nothing :: proc(t: ^testing.T) {
	base := documents_fixture(t)
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	unused: Probe
	count := Sweep{backing = a, probe = &unused}
	_, complete := oversized_results({sweep_proc, &count})
	if !testing.expect(t, complete && count.count >= 3) {
		return
	}
	// Control: each setup request refused in turn ends before any traversal.
	for k in 1 ..= count.count {
		p: Probe
		sweep := Sweep{backing = a, probe = &unused, fail = k}
		ran := oversized_publication(t, &p, base, {sweep_proc, &sweep})
		testing.expectf(t, !ran && sweep.count >= k, "setup request %d", k)
		testing.expectf(t, p.walk_calls == 0 && p.made == 0 && p.creates == 0, "setup request %d went on", k)
	}

	p: Probe
	testing.expect(t, oversized_publication(t, &p, base, a))
	testing.expect_value(t, p.made, 0)
	testing.expect_value(t, p.creates, 0)
	testing.expect_value(t, p.closed, p.opened)
	testing.expect_value(t, strings.to_string(p.out), "")
	testing.expect(t, !exists(in_dir(base, "/a/out")))
}

// Fails the allocation with this 1-based number and notes any made after the
// first effect.
@(private = "file")
Sweep :: struct {
	backing:       mem.Allocator,
	probe:         ^Probe,
	count, fail:   int,
	late:          int,
	// Bytes asked for, and the last allocation of size `mark`.
	bytes, mark:   int,
	marked:        []u8,
}

@(private = "file")
sweep_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	s := (^Sweep)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		s.count += 1
		if s.probe.effect {s.late += 1}
		if s.count == s.fail {return nil, .Out_Of_Memory}
		s.bytes += size
	}
	out, err := s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, loc)
	if err == .None && size == s.mark && size > 0 {s.marked = out}
	return out, err
}

// One run of the publication with its request `fault` refused; 0 refuses none.
@(private = "file")
Attempt :: struct {
	fault:     int,
	reached:   bool, // the refused request was made
	refused:   bool, // status 1, "not enough memory"
	completed: bool, // status 0 with exactly the committed files and report
	effects:   bool,
}

// Every request from the first to the last was refused without an effect, and
// the first one that does not exist ended in a complete publication.
@(private = "file")
sweep_complete :: proc(baseline: int, attempts: []Attempt) -> bool {
	// Two results need names, paths, C strings and refusal slots at least.
	if baseline < 8 || len(attempts) != baseline + 1 {
		return false
	}
	for attempt, i in attempts {
		if attempt.fault != i + 1 {
			return false
		}
		if i < baseline {
			if !attempt.reached || !attempt.refused || attempt.completed || attempt.effects {
				return false
			}
		} else if attempt.reached || attempt.refused || !attempt.completed {
			return false
		}
	}
	return true
}

@(private = "file")
expected_report :: proc(out: string, json: bool) -> string {
	first := report_path(in_dir(out, "/a.json"), json)
	second := report_path(in_dir(out, "/b.json"), json)
	if json {
		NOTE :: `","notes":[{"code":"result-limit","detail":"","field":"","where":"workflow"}],"source":"/s/`
		return strings.concatenate({
			`{"converted":[{"file":"`, first, `","id":"a`, NOTE, `a.json"},`,
			`{"file":"`, second, `","id":"b`, NOTE, `b.json"}],"refused":[]}`, "\n",
		}, context.temp_allocator)
	}
	return strings.concatenate({
		"converted a -> ", first, "\n  note result-limit: workflow\n",
		"converted b -> ", second, "\n  note result-limit: workflow\n",
	}, context.temp_allocator)
}

@(private = "file")
publication_attempt :: proc(t: ^testing.T, json: bool, fault: int) -> (attempt: Attempt, requests: int) {
	base := documents_fixture(t)
	out := in_dir(base, "/a/out")
	trees := []Identity{identity_of(t, in_dir(base, "/src"))}
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	p: Probe
	io := probe_io(&p)
	sweep := Sweep{backing = virtual.arena_allocator(&arena), probe = &p}
	a := mem.Allocator{sweep_proc, &sweep}
	// The results exist before the sweep starts to count and to fail.
	results, built := documents_results(a, 2)
	if !built {testing.fail_now(t, "the result fixture")}
	before := sweep.count
	sweep.fail = before + fault if fault > 0 else 0
	dest, opened := destination_open(io, out, trees, context.temp_allocator)
	defer destination_close(io, &dest)
	testing.expect_value(t, opened, Destination_Status.Ok)
	status, diagnostic := convert_finish(io, SOURCES[:], results, &dest, out, trees, json, a)
	testing.expect_value(t, sweep.late, 0)
	requests = sweep.count - before
	attempt = {
		fault   = fault,
		reached = fault > 0 && requests >= fault,
		refused = status == 1 && diagnostic == "not enough memory",
		effects = p.made > 0 || p.creates > 0 || strings.builder_len(p.out) > 0 || exists(out),
	}
	attempt.completed = status == 0 && diagnostic == "" &&
		read_text(in_dir(out, "/a.json")) == "document-bytes" && read_text(in_dir(out, "/b.json")) == "second-bytes" &&
		strings.to_string(p.out) == expected_report(out, json)
	return
}

@(test)
documents_allocation_failures_write_nothing :: proc(t: ^testing.T) {
	// Controls of the verdict: a truncated sequence, a skipped index, a swallowed
	// refusal and a missing final completion earn nothing.
	good: [9]Attempt
	for &attempt, i in good[:8] {
		attempt = {fault = i + 1, reached = true, refused = true}
	}
	good[8] = {fault = 9, completed = true, effects = true}
	testing.expect(t, sweep_complete(8, good[:]))
	testing.expect(t, !sweep_complete(8, good[:8]))
	skipped, swallowed, unfinished := good, good, good
	skipped[3].fault = 5
	swallowed[3] = {fault = 4, reached = true, completed = true, effects = true}
	unfinished[8].completed = false
	testing.expect(t, !sweep_complete(8, skipped[:]))
	testing.expect(t, !sweep_complete(8, swallowed[:]))
	testing.expect(t, !sweep_complete(8, unfinished[:]))

	for json in ([2]bool{false, true}) {
		clean, baseline := publication_attempt(t, json, 0)
		testing.expectf(t, clean.completed, "the clean publication, json %v", json)
		attempts := make([dynamic]Attempt, context.temp_allocator)
		for k in 1 ..= baseline + 1 {
			attempt, _ := publication_attempt(t, json, k)
			append(&attempts, attempt)
		}
		testing.expectf(t, sweep_complete(baseline, attempts[:]), "json %v, baseline %d: %v", json, baseline, attempts[:])
	}
}

// Stands for everything after preparation: it counts, keeps the values and
// touches nothing, so a broken guard cannot reach the file system.
@(private = "file")
Handoff :: struct {
	count:    int,
	// Borrowed from the arena of the call.
	prepared: Convert_Prepared,
}

@(private = "file")
HANDED_OVER :: "handed over"

@(private = "file")
handoff_run :: proc(ctx: rawptr, prepared: Convert_Prepared) -> (int, string) {
	h := (^Handoff)(ctx)
	h.count += 1
	h.prepared = prepared
	return 7, HANDED_OVER
}

// Each allocation of the path preparation fails once, later ones succeeding.
// Nothing may then be handed over, so nothing sees a partial path.
@(test)
documents_path_allocation_failures_stop_before_any_effect :: proc(t: ^testing.T) {
	base := documents_fixture(t)
	input := `{"id":"solo","nodes":[{"id":"only","kind":"agent","prompt":"Go."}]}`
	testing.expect(t, os.write_entire_file(in_dir(base, "/src/solo.json"), transmute([]u8)input) == nil)
	// Relative to the synthetic working directory base.
	command := wc.Command{paths = {"src/solo.json"}, bases = {"./src"}, dir = "a/b/c/out"}
	out := in_dir(base, "/a/b/c/out")

	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	unused: Probe
	count := Sweep{backing = virtual.arena_allocator(&arena), probe = &unused}
	// lifetime: clean and count live in this frame; both calls are synchronous.
	clean: Handoff
	passed, sentinel := convert_run_with(command, base, mem.Allocator{sweep_proc, &count}, {ctx = &clean, run = handoff_run})
	testing.expect_value(t, passed, 7)
	testing.expect_value(t, sentinel, HANDED_OVER)
	testing.expect_value(t, clean.count, 1)
	testing.expect_value(t, clean.prepared.output, out)
	testing.expect(t, clean.prepared.dir_valid)
	testing.expect_value(t, len(clean.prepared.arguments), 2)
	if len(clean.prepared.arguments) == 2 {
		testing.expect_value(t, clean.prepared.arguments[0], Convert_Argument{given = "src/solo.json", path = in_dir(base, "/src/solo.json"), valid = true})
		testing.expect_value(t, clean.prepared.arguments[1], Convert_Argument{given = "./src", path = in_dir(base, "/src"), base = true, valid = true})
	}
	// The working directory, the argument list and two for each of three paths.
	testing.expect(t, count.count >= 8)

	for k in 1 ..= count.count {
		handoff: Handoff
		sweep := Sweep{backing = virtual.arena_allocator(&arena), probe = &unused, fail = k}
		status, diagnostic := convert_run_with(command, base, mem.Allocator{sweep_proc, &sweep}, {ctx = &handoff, run = handoff_run})
		testing.expectf(t, sweep.count >= k, "allocation %d was not reached", k)
		testing.expectf(t, handoff.count == 0, "allocation %d was handed over", k)
		testing.expectf(t, status == 1 && diagnostic == "not enough memory", "allocation %d: %d %q", k, status, diagnostic)
	}
	testing.expect(t, !exists(out))
	testing.expect_value(t, read_text(in_dir(base, "/src/solo.json")), input)

	p: Probe
	io := probe_io(&p)
	status, diagnostic := convert_run(io, command, base, virtual.arena_allocator(&arena))
	testing.expect_value(t, status, 0)
	testing.expect_value(t, diagnostic, "")
	testing.expect_value(t, p.made, 1)
	testing.expect_value(t, p.opened, p.closed)
	testing.expect(t, exists(in_dir(out, "/solo.json")))

	// Past preparation: a direct bundle, a nested one and a scanned file. Every
	// allocation before the destination walk fails once.
	found := documents_fixture(t)
	for name in ([]string{"/src/direct", "/src/scan", "/src/scan/nested"}) {
		testing.expect(t, posix.mkdir(strings.clone_to_cstring(in_dir(found, name), context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	}
	files := [3]string{"/src/direct/workflow.json", "/src/scan/nested/workflow.json", "/src/scan/file.json"}
	ids := [3]string{"wa", "wb", "wc"}
	texts: [3]string
	for name, i in files {
		texts[i] = strings.concatenate({`{"id":"`, ids[i], `","nodes":[{"id":"only","kind":"agent","prompt":"Go."}]}`}, context.temp_allocator)
		testing.expect(t, os.write_entire_file(in_dir(found, name), transmute([]u8)texts[i]) == nil)
	}
	// The control and the sweep differ only in names of one length.
	discovery := wc.Command{paths = {"src/direct", "src/scan"}, dir = "a/b/c/ctl"}
	counted := Sweep{backing = virtual.arena_allocator(&arena), probe = &unused}
	control := Probe{sweep = &counted}
	control_io := probe_io(&control)
	status, diagnostic = convert_run(control_io, discovery, found, {sweep_proc, &counted})
	testing.expect_value(t, status, 0)
	testing.expect_value(t, diagnostic, "")
	for id in ids {
		testing.expect(t, exists(strings.concatenate({found, "/a/b/c/ctl/", id, ".json"}, context.temp_allocator)))
	}
	// The destination's own leaf name is the one request before its first open.
	last := control.walk_at - 1
	testing.expect(t, last > count.count)

	discovery.dir = "a/b/c/nvr"
	held := open_descriptors()
	for k in 1 ..= last {
		failing: Probe
		failing_io := probe_io(&failing)
		sweep := Sweep{backing = virtual.arena_allocator(&arena), probe = &unused, fail = k}
		status, diagnostic = convert_run(failing_io, discovery, found, {sweep_proc, &sweep})
		testing.expectf(t, sweep.count >= k, "allocation %d was not reached", k)
		testing.expectf(t, status == 1 && diagnostic == "not enough memory", "allocation %d: %d %q", k, status, diagnostic)
		// Nothing was walked, so nothing was converted or written.
		testing.expectf(t, failing.walk_calls == 0 && failing.made == 0 && failing.creates == 0, "allocation %d went on", k)
		testing.expectf(t, open_descriptors() == held, "allocation %d left a descriptor", k)
	}
	testing.expect(t, !exists(in_dir(found, "/a/b/c/nvr")))
	for name, i in files {
		testing.expect_value(t, read_text(in_dir(found, name)), texts[i])
	}

	higher_descriptor_is_seen(t)
	input_close_failures_stop_before_publication(t)
	discovery_failures_stop_at_the_entry(t)
	discovery_keeps_only_registered_paths(t)
	discovery_asks_nothing_for_real_files(t)
	discovery_refuses_in_byte_order(t)

	invalid := command
	invalid.dir = "../out"
	never: Handoff
	refused, _ := convert_run_with(invalid, base, virtual.arena_allocator(&arena), {ctx = &never, run = handoff_run})
	testing.expect_value(t, refused, 2)
	testing.expect_value(t, never.count, 0)
}

// Which of the first descriptors are open. Two equal values mean that nothing
// stayed open, also above a free slot.
@(private = "file")
Descriptors :: [1024]bool

@(private = "file")
open_descriptors :: proc() -> (held: Descriptors) {
	for &open, fd in held {
		open = posix.fcntl(posix.FD(fd), .GETFD) != -1
	}
	return
}

// A leak above a free slot leaves the lowest free descriptor as it was.
@(private = "file")
higher_descriptor_is_seen :: proc(t: ^testing.T) {
	before := open_descriptors()
	low := i32(posix.open("/", {.DIRECTORY, .CLOEXEC}, {}))
	high := i32(posix.open("/", {.DIRECTORY, .CLOEXEC}, {}))
	testing.expect(t, low >= 0 && high > low)
	testing.expect(t, posix.close(posix.FD(low)) == .OK)
	testing.expect_value(t, free_descriptor(), low)
	testing.expect(t, open_descriptors() != before)
	testing.expect(t, posix.close(posix.FD(high)) == .OK)
	testing.expect(t, open_descriptors() == before)
}

// The lowest free descriptor.
@(private = "file")
free_descriptor :: proc() -> i32 {
	fd := i32(posix.open("/", {.DIRECTORY, .CLOEXEC}, {}))
	_ = posix.close(posix.FD(fd))
	return fd
}

// Every handle of the inputs is closed for real and then reported as failed:
// nothing is published, and a refusal that came first is kept.
@(private = "file")
input_close_failures_stop_before_publication :: proc(t: ^testing.T) {
	base := documents_fixture(t)
	for name in ([]string{"/src/direct", "/src/scan", "/src/scan/nested", "/src/linked"}) {
		testing.expect(t, posix.mkdir(strings.clone_to_cstring(in_dir(base, name), context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	}
	files := [3]string{"/src/direct/workflow.json", "/src/scan/nested/workflow.json", "/src/scan/file.json"}
	for name, i in files {
		ids := [3]string{"wa", "wb", "wc"}
		text := strings.concatenate({`{"id":"`, ids[i], `","nodes":[{"id":"only","kind":"agent","prompt":"Go."}]}`}, context.temp_allocator)
		testing.expect(t, os.write_entire_file(in_dir(base, name), transmute([]u8)text) == nil)
	}
	target := strings.clone_to_cstring(in_dir(base, "/src/scan/file.json"), context.temp_allocator)
	link := strings.clone_to_cstring(in_dir(base, "/src/linked/entry.json"), context.temp_allocator)
	testing.expect(t, posix.symlink(target, link) == .OK)

	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	command := wc.Command{paths = {"src/direct", "src/scan"}, dir = "a/b/c/ctl"}
	held := open_descriptors()

	// Two arguments hold a parent and a directory each, the scan one child, and
	// the reads the root.
	clean: Probe
	clean_io := probe_io(&clean)
	status, diagnostic := convert_run(clean_io, command, base, a)
	testing.expect_value(t, status, 0)
	testing.expect_value(t, diagnostic, "")
	testing.expect_value(t, clean.releases, 6)
	testing.expect_value(t, clean.freed, 6)
	testing.expect(t, open_descriptors() == held)
	testing.expect(t, exists(in_dir(base, "/a/b/c/ctl/wc.json")))

	command.dir = "a/b/c/nvr"
	Refused :: struct {
		named:    string,
		releases: int,
	}
	expected := [6]Refused{
		{"/src/direct", 2}, {"/src/direct", 2}, {"/src/scan/nested", 5}, {"/src/scan", 5}, {"/src/scan", 5}, {"", 6},
	}
	for want, i in expected {
		p := Probe{fail_release = i + 1}
		failing := probe_io(&p)
		got, said := convert_run(failing, command, base, a)
		testing.expectf(t, got == 1, "release %d: status %d", i + 1, got)
		testing.expect_value(t, said, "cannot close the file system root" if want.named == "" else
			strings.concatenate({"cannot close '", base, want.named, "'"}, context.temp_allocator))
		testing.expect_value(t, p.releases, want.releases)
		testing.expect_value(t, p.freed, want.releases)
		testing.expect_value(t, p.made, 0)
		testing.expect_value(t, p.creates, 0)
		testing.expect_value(t, strings.to_string(p.out), "")
		testing.expect(t, open_descriptors() == held)
	}

	linked := wc.Command{paths = {"src/linked"}, dir = "a/b/c/nvr"}
	for k in 1 ..= 2 {
		p := Probe{fail_release = k}
		failing := probe_io(&p)
		got, said := convert_run(failing, linked, base, a)
		testing.expect_value(t, got, 1)
		testing.expect_value(t, said,
			strings.concatenate({"convert directory contains symlink: ", base, "/src/linked/entry.json"}, context.temp_allocator))
		testing.expect_value(t, p.releases, 2)
		testing.expect_value(t, p.freed, 2)
		testing.expect(t, open_descriptors() == held)
	}
	testing.expect(t, !exists(in_dir(base, "/a/b/c/nvr")))
}

// The steps of one discovery, each with the count of requests made before it.
@(private = "file")
Discovery_Record :: struct {
	sweep:              ^Sweep,
	events:             [dynamic]Discovery_Event,
	acquired, released: int,
	// The allocator of the copied names, outside the measured one.
	names:              mem.Allocator,
	// A name or an event could not be kept: the trace proves nothing.
	lost:               bool,
}

@(private = "file")
Discovery_Event :: struct {
	step:  Discovery_Step,
	name:  string,
	count: int,
}

@(private = "file")
discovery_step :: proc(ctx: rawptr, step: Discovery_Step, name: cstring) {
	r := (^Discovery_Record)(ctx)
	#partial switch step {
	case .Acquired:
		r.acquired += 1
	case .Released:
		r.released += 1
	}
	text, text_error := strings.clone(string(name), r.names)
	if text_error != nil {
		r.lost = true
		return
	}
	if _, err := append(&r.events, Discovery_Event{step, text, r.sweep.count}); err != nil {
		r.lost = true
	}
}

@(private = "file")
Discovered :: struct {
	host:       Convert_Host,
	record:     Discovery_Record,
	status:     int,
	diagnostic: string,
	requests:   int,
	bytes:      int,
	marked:     []u8,
}

// The record and the lists of one discovery. ready is false when they could not
// be had; nothing may then be walked.
@(private = "file")
discovery_setup :: proc(a: mem.Allocator) -> (d: ^Discovered, ready: bool) {
	record, err := new(Discovered, a)
	if err != nil {return nil, false}
	made: bool
	record.host, made = convert_host_make(a)
	if !made {return nil, false}
	return record, true
}

// Runs discovery over d, failing its request `fail` (0 = none). The lists exist
// before counting starts. Everything but the trace belongs to a; names and
// events serve the trace and are not used after the call.
@(private = "file")
discover_recorded :: proc(d: ^Discovered, arguments: []Convert_Argument, fail: int, a: mem.Allocator, mark: int, names, events: mem.Allocator) {
	unused: Probe
	sweep := Sweep{backing = a, probe = &unused, fail = fail, mark = mark}
	d.record = {sweep = &sweep, names = names, events = make([dynamic]Discovery_Event, events)}
	// lifetime: d outlives the call; the sweep is used only during it.
	d.host.observer = {ctx = &d.record, step = discovery_step}
	d.status, d.diagnostic = convert_discover(&d.host, arguments, {sweep_proc, &sweep})
	d.requests, d.bytes, d.marked = sweep.count, sweep.bytes, sweep.marked
	d.record.sweep, d.record.names, d.host.observer = nil, {}, {}
}

// A discovery whose whole trace was kept; an incomplete one fails the test.
@(private = "file")
discover_with :: proc(t: ^testing.T, arguments: []Convert_Argument, fail: int, a: mem.Allocator, mark := 0) -> ^Discovered {
	d, ready := discovery_setup(a)
	if !ready {testing.fail_now(t, "the discovery fixture")}
	discover_recorded(d, arguments, fail, a, mark, context.temp_allocator, context.temp_allocator)
	if d.record.lost {testing.fail_now(t, "the discovery trace is incomplete")}
	return d
}

// A refused name copy and a refused event each mark the trace, although the
// walk itself succeeds and every handle is released.
@(private = "file")
incomplete_traces_are_refused :: proc(t: ^testing.T, arguments: []Convert_Argument, clean: ^Discovered, a: mem.Allocator) {
	for refuse_name in ([2]bool{true, false}) {
		unused: Probe
		refusing := Sweep{backing = context.temp_allocator, probe = &unused, fail = 1}
		names, events := context.temp_allocator, context.temp_allocator
		if refuse_name {
			names = {sweep_proc, &refusing}
		} else {
			events = {sweep_proc, &refusing}
		}
		d, ready := discovery_setup(a)
		if !ready {testing.fail_now(t, "the discovery fixture")}
		discover_recorded(d, arguments, 0, a, 0, names, events)
		testing.expect(t, refusing.count >= 1)
		testing.expect_value(t, d.status, 0)
		testing.expect_value(t, d.record.acquired, d.record.released)
		testing.expect_value(t, len(d.record.events), len(clean.record.events) - 1)
		testing.expect(t, d.record.lost)
	}
}

// The count at the first such step, or -1.
@(private = "file")
count_at :: proc(d: ^Discovered, step: Discovery_Step, name: string, after := 0) -> int {
	for event in d.record.events {
		if event.step == step && event.name == name && event.count >= after {
			return event.count
		}
	}
	return -1
}

@(private = "file")
saw :: proc(d: ^Discovered, step: Discovery_Step, name: string) -> bool {
	return count_at(d, step, name) >= 0
}

// What a failed discovery must look like: only a prefix of the control's
// registrations, no empty name looked up or opened, every handle closed.
@(private = "file")
expect_stopped :: proc(t: ^testing.T, d, clean: ^Discovered, k: int) {
	testing.expectf(t, d.requests >= k, "allocation %d was not reached", k)
	testing.expectf(t, d.status == 1 && d.diagnostic == "not enough memory", "allocation %d: %d %q", k, d.status, d.diagnostic)
	n := len(d.host.sources)
	testing.expectf(t, len(d.host.definitions) == n && len(d.host.folders) == n, "allocation %d: lists out of step", k)
	testing.expectf(t, n <= len(clean.host.sources), "allocation %d registered more", k)
	for i in 0 ..< min(n, len(clean.host.sources), len(d.host.definitions), len(d.host.folders)) {
		testing.expect_value(t, d.host.sources[i], clean.host.sources[i])
		testing.expect_value(t, d.host.definitions[i], clean.host.definitions[i])
		testing.expect_value(t, d.host.folders[i], clean.host.folders[i])
	}
	for event in d.record.events {
		if event.step == .Lookup || event.step == .Open {
			testing.expectf(t, event.name != "", "allocation %d: an empty name was used", k)
		}
	}
	testing.expectf(t, d.record.acquired == d.record.released, "allocation %d: %d opened, %d closed", k, d.record.acquired, d.record.released)
}

@(private = "file")
discovery_failures_stop_at_the_entry :: proc(t: ^testing.T) {
	base := documents_fixture(t)
	for name in ([]string{"/src/direct", "/src/scan", "/src/scan/nested", "/src/empty", "/src/linked"}) {
		testing.expect(t, posix.mkdir(strings.clone_to_cstring(in_dir(base, name), context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	}
	for name in ([]string{"/src/direct/workflow.json", "/src/scan/nested/workflow.json", "/src/scan/file.json"}) {
		testing.expect(t, os.write_entire_file(in_dir(base, name), transmute([]u8)string("{}")) == nil)
	}
	target := strings.clone_to_cstring(in_dir(base, "/src/scan/file.json"), context.temp_allocator)
	link := strings.clone_to_cstring(in_dir(base, "/src/linked/entry.json"), context.temp_allocator)
	testing.expect(t, posix.symlink(target, link) == .OK)

	argument :: proc(base, name: string) -> Convert_Argument {
		path := in_dir(base, name)
		return {given = path, path = path, valid = true}
	}
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

	// Control: each refused setup request yields no fixture to walk with.
	counted: Probe
	setup := Sweep{backing = a, probe = &counted}
	_, complete := discovery_setup({sweep_proc, &setup})
	testing.expect(t, complete && setup.count >= 4)
	for k in 1 ..= setup.count {
		refusing := Sweep{backing = a, probe = &counted, fail = k}
		d, ready := discovery_setup({sweep_proc, &refusing})
		testing.expectf(t, !ready && d == nil && refusing.count >= k, "setup request %d", k)
	}

	arguments := []Convert_Argument{argument(base, "/src/direct"), argument(base, "/src/scan")}
	clean := discover_with(t, arguments, 0, a)
	incomplete_traces_are_refused(t, arguments, clean, a)
	testing.expect_value(t, clean.status, 0)
	testing.expect_value(t, clean.record.acquired, clean.record.released)
	// A parent and a directory for each argument, and the one child.
	testing.expect_value(t, clean.record.acquired, 5)
	if !testing.expect_value(t, len(clean.host.sources), 3) {
		return
	}
	testing.expect_value(t, clean.host.definitions[0], in_dir(base, "/src/direct/workflow.json"))
	testing.expect_value(t, clean.host.folders[0], in_dir(base, "/src/direct"))
	testing.expect_value(t, clean.host.definitions[1], in_dir(base, "/src/scan/file.json"))
	testing.expect_value(t, clean.host.folders[1], "")
	testing.expect_value(t, clean.host.definitions[2], in_dir(base, "/src/scan/nested/workflow.json"))
	testing.expect_value(t, clean.host.folders[2], in_dir(base, "/src/scan/nested"))

	for k in 1 ..= clean.requests {
		expect_stopped(t, discover_with(t, arguments, k, a), clean, k)
	}

	// The first request copies the first component on the way to a parent. When
	// it fails there is no parent and nothing more is requested, not even a
	// diagnostic. "/src/missing" below keeps the ordinary diagnostic.
	first := discover_with(t, arguments, 1, a)
	expect_stopped(t, first, clean, 1)
	testing.expect_value(t, first.requests, 1)
	testing.expect_value(t, first.record.acquired, 0)
	testing.expect_value(t, len(first.host.sources), 0)

	// Listing asks for nothing: every entry, and the nested folder's definition,
	// is looked up after the same request. The last three requests before it are
	// the pool's slots, its order and the entry buffer.
	at_file := count_at(clean, .Lookup, "file.json")
	at_nested := count_at(clean, .Lookup, "nested")
	if !testing.expect(t, at_file > 3 && at_nested == at_file) {
		return
	}
	testing.expect_value(t, count_at(clean, .Lookup, "workflow.json", at_nested), at_file)
	// Then one copy of each kept path, and the bundle's definition path.
	testing.expect_value(t, clean.requests, at_file + 3)
	for k in ([3]int{at_file - 2, at_file - 1, at_file}) {
		d := discover_with(t, arguments, k, a)
		expect_stopped(t, d, clean, k)
		testing.expect_value(t, len(d.host.sources), 1)
		testing.expect(t, !saw(d, .Lookup, "file.json"))
		testing.expect(t, !saw(d, .Lookup, "nested"))
		testing.expect(t, !saw(d, .Open, "nested"))
	}
	// The registrations, in byte order: the file's copy, then the folder's copy
	// and its joined definition path.
	for offset, i in ([3]int{1, 2, 3}) {
		d := discover_with(t, arguments, at_file + offset, a)
		expect_stopped(t, d, clean, at_file + offset)
		testing.expect_value(t, len(d.host.sources), 1 if i == 0 else 2)
		testing.expect(t, saw(d, .Open, "nested"))
	}
	// The leaf copy is the last request before the parent is held.
	leaf_at := count_at(clean, .Acquired, "")
	leaf := discover_with(t, arguments, leaf_at, a)
	expect_stopped(t, leaf, clean, leaf_at)
	testing.expect_value(t, len(leaf.host.sources), 0)
	testing.expect_value(t, leaf.record.acquired, 1)
	testing.expect(t, !saw(leaf, .Lookup, "direct") && !saw(leaf, .Lookup, ""))

	// A refusal whose text cannot be built is still a failure.
	for refused in ([]string{"/src/empty", "/src/linked", "/src/missing"}) {
		one := []Convert_Argument{argument(base, refused)}
		whole := discover_with(t, one, 0, a)
		testing.expect_value(t, whole.status, 1)
		testing.expect(t, strings.contains(whole.diagnostic, refused))
		for k in 1 ..= whole.requests {
			expect_stopped(t, discover_with(t, one, k, a), whole, k)
		}
	}
}

// Two ignored regular files that a test creates in a folder before it asks
// Reversed_Names to repeat them.
@(private = "file")
IGNORED_SEEDS := [2]string{"zz000000.txt", "zz000001.txt"}

// A listing in reverse byte order, followed by `ignored` further reads of the
// two seeds in turn, each written over the one before in a single buffer. The
// lookup behind every read is real, so it finds a regular file. A folder that
// lacks a seed, or cannot be listed whole, fails the read.
@(private = "file")
Reversed_Names :: struct {
	names:                   [dynamic]string,
	loaded:                  bool,
	at, ignored, yielded:    int,
	buffer:                  [16]u8,
	read_fails, close_fails: bool,
}

@(private = "file")
reversed_read :: proc(ctx: rawptr, handle: posix.DIR) -> (name: string, more, ok: bool) {
	f := (^Reversed_Names)(ctx)
	if !f.loaded {
		f.names = make([dynamic]string, context.temp_allocator)
		for {
			posix.set_errno(.NONE)
			entry := posix.readdir(handle)
			if entry == nil {
				if posix.errno() != .NONE {return "", false, false}
				break
			}
			text, err := strings.clone(string(cstring(rawptr(&entry.d_name[0]))), context.temp_allocator)
			if err != nil {return "", false, false}
			if _, full := append(&f.names, text); full != nil {return "", false, false}
		}
		if f.ignored > 0 {
			for seed in IGNORED_SEEDS {
				if !slice.contains(f.names[:], seed) {return "", false, false}
			}
		}
		slice.reverse_sort(f.names[:])
		f.loaded, f.at = true, 0
	}
	if f.at < len(f.names) {
		f.at += 1
		f.yielded += 1
		return f.names[f.at - 1], true, true
	}
	index := f.at - len(f.names)
	if index < f.ignored {
		f.at += 1
		f.yielded += 1
		return string(f.buffer[:copy(f.buffer[:], IGNORED_SEEDS[index % 2])]), true, true
	}
	return "", false, !f.read_fails
}

@(private = "file")
reversed_close :: proc(ctx: rawptr, handle: posix.DIR) -> bool {
	f := (^Reversed_Names)(ctx)
	f.loaded = false
	return posix.closedir(handle) == .OK && !f.close_fails
}

@(private = "file")
Listed :: struct {
	host:       Convert_Host,
	status:     int,
	diagnostic: string,
	bytes:      int,
}

// One discovery over the reversed listing. bytes is what it asked a for.
@(private = "file")
discover_reversed :: proc(t: ^testing.T, names: ^Reversed_Names, arguments: []Convert_Argument, a: mem.Allocator, mark := 0, marked: ^[]u8 = nil) -> (out: Listed) {
	made: bool
	out.host, made = convert_host_make(a)
	if !made {testing.fail_now(t, "the discovery fixture")}
	out.host.names = {ctx = names, read = reversed_read, close = reversed_close}
	unused: Probe
	sweep := Sweep{backing = a, probe = &unused, mark = mark}
	out.status, out.diagnostic = convert_discover(&out.host, arguments, {sweep_proc, &sweep})
	out.bytes = sweep.bytes
	if marked != nil {marked^ = sweep.marked}
	return
}

@(private = "file")
path_argument :: proc(path: string, base := false) -> Convert_Argument {
	return {given = path, path = path, base = base, valid = true}
}

@(private = "file")
make_private_folder :: proc(t: ^testing.T, path: string) {
	testing.expect(t, posix.mkdir(strings.clone_to_cstring(path, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR}) == .OK)
}

@(private = "file")
make_entry :: proc(t: ^testing.T, path: string) {
	testing.expect(t, os.write_entire_file(path, transmute([]u8)string("{}")) == nil)
}

// Ignored entries keep nothing: a hundred times more reads of two ignored
// regular files ask for not one byte more, and the registered paths do not point
// into the reused buffers. The names repeat; distinct files are counted by
// discovery_asks_nothing_for_real_files.
@(private = "file")
discovery_keeps_only_registered_paths :: proc(t: ^testing.T) {
	base := documents_fixture(t)
	folder := in_dir(base, "/src/group")
	bundle := in_dir(base, "/src/group/a-bundle")
	definition := in_dir(base, "/src/group/a-bundle/workflow.json")
	source := in_dir(base, "/src/group/b.json")
	make_private_folder(t, folder)
	make_private_folder(t, bundle)
	make_entry(t, definition)
	make_entry(t, source)
	for seed in IGNORED_SEEDS {
		make_entry(t, fmt.tprintf("%s/%s", folder, seed))
	}

	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	// "path/", the longest name and "/workflow.json".
	buffer := len(folder) + 1 + 1023 + 14
	bytes: [2]int
	for ignored, n in ([2]int{1000, 100_000}) {
		names := Reversed_Names{ignored = ignored}
		marked: []u8
		d := discover_reversed(t, &names, {path_argument(folder)}, a, buffer, &marked)
		testing.expect_value(t, d.status, 0)
		// ".", "..", the two sources, the two seeds and every repeat were read.
		testing.expect_value(t, names.yielded, ignored + 6)
		bytes[n] = d.bytes
		if !testing.expect_value(t, len(marked), buffer) {continue}
		mem.set(raw_data(marked), 0xAA, len(marked))
		mem.set(raw_data(d.host.pool.slots), 0xAA, len(d.host.pool.slots) * size_of(Convert_Candidate))
		if !testing.expect_value(t, len(d.host.sources), 2) {continue}
		testing.expect_value(t, d.host.sources[0].name, bundle)
		testing.expect_value(t, d.host.folders[0], bundle)
		testing.expect_value(t, d.host.definitions[0], definition)
		testing.expect_value(t, d.host.sources[1].name, source)
		testing.expect_value(t, d.host.folders[1], "")
		testing.expect_value(t, d.host.definitions[1], source)
	}
	testing.expect(t, bytes[0] > 0)
	testing.expect_value(t, bytes[1], bytes[0])
}

// Real directories read by the command's own reader: every ignored file is
// looked up after the same request, and twenty times more of them ask for not
// one byte more. The parent length is the control that the bytes are counted.
@(private = "file")
discovery_asks_nothing_for_real_files :: proc(t: ^testing.T) {
	base := documents_fixture(t)
	long_name := strings.concatenate({"zz", strings.repeat("p", 200, context.temp_allocator), ".txt"}, context.temp_allocator)
	parents := [2]string{"s", strings.repeat("l", 100, context.temp_allocator)}
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)

	bytes: [2][2]int // by count, then by parent
	for ignored, n in ([2]int{10, 200}) {
		// Both group names are equally long.
		group := in_dir(base, fmt.tprintf("/src/g%03d", ignored))
		make_private_folder(t, group)
		for parent, p in parents {
			folder := fmt.tprintf("%s/%s", group, parent)
			bundle := fmt.tprintf("%s/a-bundle", folder)
			definition := fmt.tprintf("%s/workflow.json", bundle)
			source := fmt.tprintf("%s/b.json", folder)
			make_private_folder(t, folder)
			make_private_folder(t, bundle)
			make_entry(t, definition)
			make_entry(t, source)
			make_entry(t, fmt.tprintf("%s/%s", folder, long_name))
			for i in 0 ..< ignored {
				make_entry(t, fmt.tprintf("%s/zz%03d.txt", folder, i))
			}

			// "path/", the longest name and "/workflow.json".
			buffer := len(folder) + 1 + 1023 + len("/workflow.json")
			d := discover_with(t, {path_argument(folder)}, 0, a, buffer)
			testing.expect_value(t, d.status, 0)
			bytes[n][p] = d.bytes
			at := count_at(d, .Lookup, long_name)
			testing.expect(t, at > 0)
			for i in 0 ..< ignored {
				testing.expect_value(t, count_at(d, .Lookup, fmt.tprintf("zz%03d.txt", i)), at)
			}
			if !testing.expect_value(t, len(d.marked), buffer) {continue}
			mem.set(raw_data(d.marked), 0xAA, len(d.marked))
			mem.set(raw_data(d.host.pool.slots), 0xAA, len(d.host.pool.slots) * size_of(Convert_Candidate))
			if !testing.expect_value(t, len(d.host.sources), 2) {continue}
			testing.expect_value(t, d.host.sources[0].name, bundle)
			testing.expect_value(t, d.host.folders[0], bundle)
			testing.expect_value(t, d.host.definitions[0], definition)
			testing.expect_value(t, d.host.sources[1].name, source)
			testing.expect_value(t, d.host.folders[1], "")
			testing.expect_value(t, d.host.definitions[1], source)
		}
	}
	testing.expect(t, bytes[0][1] > bytes[0][0])
	testing.expect_value(t, bytes[1][1] - bytes[1][0], bytes[0][1] - bytes[0][0])
	testing.expect_value(t, bytes[1][0], bytes[0][0])
	testing.expect_value(t, bytes[1][1], bytes[0][1])
}

// The limit of 256 under a reverse listing: which names are kept, which refusal
// comes first, bases that repeat a PATH and late stream failures.
@(private = "file")
discovery_refuses_in_byte_order :: proc(t: ^testing.T) {
	base := documents_fixture(t)
	TOO_MANY :: "workflow convert accepts at most 256 sources"
	many, two := in_dir(base, "/src/many"), in_dir(base, "/src/two")
	three, four := in_dir(base, "/src/three"), in_dir(base, "/src/four")
	extra := in_dir(base, "/src/extra")
	for folder in ([]string{many, two, three, four, extra}) {
		make_private_folder(t, folder)
	}
	for i in 0 ..< 254 {
		make_entry(t, fmt.tprintf("%s/f%03d.json", many, i))
	}
	for name, i in ([]string{"c.json", "d.json", "e.json", "f.json"}) {
		if i < 2 {make_entry(t, fmt.tprintf("%s/%s", two, name))}
		if i < 3 {make_entry(t, fmt.tprintf("%s/%s", three, name))}
		make_entry(t, fmt.tprintf("%s/%s", four, name))
	}
	make_entry(t, fmt.tprintf("%s/new.json", extra))

	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	names: Reversed_Names

	full := discover_reversed(t, &names, {path_argument(many), path_argument(two)}, a)
	testing.expect_value(t, full.status, 0)
	if testing.expect_value(t, len(full.host.sources), 256) {
		testing.expect_value(t, full.host.definitions[0], in_dir(many, "/f000.json"))
		testing.expect_value(t, full.host.definitions[253], in_dir(many, "/f253.json"))
		testing.expect_value(t, full.host.definitions[254], in_dir(two, "/c.json"))
		testing.expect_value(t, full.host.definitions[255], in_dir(two, "/d.json"))
	}
	for over in ([]string{three, four}) {
		d := discover_reversed(t, &names, {path_argument(many), path_argument(over)}, a)
		testing.expect_value(t, d.status, 1)
		testing.expect_value(t, d.diagnostic, TOO_MANY)
		testing.expect_value(t, len(d.host.sources), 254)
	}

	// A link before the 257th source in byte order wins; one after it does not.
	// With four files, "e2" is after the kept e.json and before the dropped f.json.
	for link, i in ([]string{"b-link", "d2-link", "e2-link"}) {
		path := strings.clone_to_cstring(fmt.tprintf("%s/%s", four, link), context.temp_allocator)
		testing.expect(t, posix.symlink("c.json", path) == .OK)
		d := discover_reversed(t, &names, {path_argument(many), path_argument(four)}, a)
		testing.expect_value(t, d.status, 1)
		testing.expect_value(t, d.diagnostic, TOO_MANY if i == 2 else
			strings.concatenate({"convert directory contains symlink: ", four, "/", link}, context.temp_allocator))
		testing.expect(t, posix.unlink(path) == .OK)
	}

	// Bases that repeat a PATH take no place and leave their folder non-empty.
	repeated := discover_reversed(t, &names, {path_argument(many), path_argument(two), path_argument(many, true), path_argument(two, true)}, a)
	testing.expect_value(t, repeated.status, 0)
	testing.expect_value(t, len(repeated.host.sources), 256)
	added := discover_reversed(t, &names, {path_argument(many), path_argument(two), path_argument(extra, true)}, a)
	testing.expect_value(t, added.diagnostic, TOO_MANY)

	for seed in IGNORED_SEEDS {
		make_entry(t, fmt.tprintf("%s/%s", two, seed))
	}
	for late_read in ([2]bool{true, false}) {
		failing := Reversed_Names{ignored = 3, read_fails = late_read, close_fails = !late_read}
		d := discover_reversed(t, &failing, {path_argument(two)}, a)
		testing.expect_value(t, d.status, 1)
		testing.expect_value(t, d.diagnostic, strings.concatenate({"cannot inspect '", two, "'"}, context.temp_allocator))
		testing.expect_value(t, len(d.host.sources), 0)
		testing.expect_value(t, failing.yielded, 9)
	}
}

// The steps of one copy, with every acquisition and release recorded.
@(private = "file")
Copy_Fake :: struct {
	open_err, detail_err, select_err:    catalog.Error,
	close_result:                        Copy_Close,
	evidence_bad, finish_bad, write_bad: bool,
	// The folders, and which of their releases, numbered from bit 0, fail.
	folders:                             catalog.Verified_Root,
	release_faults:                      u8,
	folder_calls:                        int,
	outcome:                                     Copy_Outcome,
	events:                                      [dynamic]string,
	// Held until the matching release succeeds.
	owner, detail, selection, root:              bool,
	finishes, releases, closes, root_closes: int,
	// Writes made while the owner, detail, selection or root was held.
	held_writes:                                 int,
	out, err:                                    strings.Builder,
}

@(private = "file")
fake_open :: proc(ctx: rawptr) -> catalog.Error {
	f := (^Copy_Fake)(ctx)
	append(&f.events, "open")
	f.owner = f.open_err == .None
	return f.open_err
}

@(private = "file")
fake_detail :: proc(ctx: rawptr) -> catalog.Error {
	f := (^Copy_Fake)(ctx)
	append(&f.events, "detail")
	f.detail = f.detail_err == .None
	return f.detail_err
}

@(private = "file")
fake_evidence :: proc(ctx: rawptr) -> bool {
	f := (^Copy_Fake)(ctx)
	return !f.evidence_bad
}

@(private = "file")
fake_select :: proc(ctx: rawptr) -> catalog.Error {
	f := (^Copy_Fake)(ctx)
	append(&f.events, "select")
	f.selection = f.select_err == .None
	return f.select_err
}

@(private = "file")
fake_work :: proc(ctx: rawptr) -> Copy_Outcome {
	f := (^Copy_Fake)(ctx)
	// The last callback of the publisher still has every resource.
	if f.owner && f.detail && f.selection && f.root {append(&f.events, "callbacks")}
	if f.outcome.end == .Reported {append(&f.events, "publish")}
	return f.outcome
}

@(private = "file")
fake_finish :: proc(ctx: rawptr) -> bool {
	f := (^Copy_Fake)(ctx)
	append(&f.events, "finish")
	f.finishes += 1
	// catalog.finish releases the slot also when closing the pin fails.
	f.selection = false
	return !f.finish_bad
}

@(private = "file")
fake_release :: proc(ctx: rawptr) {
	f := (^Copy_Fake)(ctx)
	append(&f.events, "release")
	f.releases += 1
	f.detail = false
}

@(private = "file")
fake_close :: proc(ctx: rawptr) -> Copy_Close {
	f := (^Copy_Fake)(ctx)
	append(&f.events, "close")
	f.closes += 1
	f.owner = f.close_result == .Retained
	return f.close_result
}

@(private = "file")
fake_release_folder :: proc(ctx: rawptr, fd: i32) -> bool {
	f := (^Copy_Fake)(ctx)
	append(&f.events, fmt.tprintf("root:%d", fd))
	bit := u8(1) << u8(f.folder_calls)
	f.folder_calls += 1
	return f.release_faults & bit == 0
}

@(private = "file")
fake_close_root :: proc(ctx: rawptr) -> bool {
	f := (^Copy_Fake)(ctx)
	f.root_closes += 1
	released := copy_release_folders(f.folders, f, fake_release_folder)
	f.root = false
	return released
}

@(private = "file")
fake_note :: proc(f: ^Copy_Fake) {
	if f.owner || f.detail || f.selection || f.root {f.held_writes += 1}
	append(&f.events, "output")
}

@(private = "file")
fake_write :: proc(ctx: rawptr, stream: pdfcli.Stream, data: string) -> bool {
	f := (^Copy_Fake)(ctx)
	fake_note(f)
	strings.write_string(&f.out if stream == .Out else &f.err, data)
	return !f.write_bad
}

@(private = "file")
fake_exit :: proc(ctx: rawptr, err: catalog.Error) -> int {
	f := (^Copy_Fake)(ctx)
	fake_note(f)
	strings.write_string(&f.err, "catalog\n")
	return 130 if err == .Cancelled else 1
}

@(private = "file")
fake_prepare :: proc(f: ^Copy_Fake) {
	f.root = true
	f.events = make([dynamic]string, context.temp_allocator)
	f.out = strings.builder_make(context.temp_allocator)
	f.err = strings.builder_make(context.temp_allocator)
}

@(private = "file")
Copy_Case :: struct {
	fake:                             Copy_Fake,
	status:                           int,
	order, out, err:                  string,
	finishes, releases, closes, held: int,
}

@(test)
documents_copy_closes_the_owner_before_output :: proc(t: ^testing.T) {
	published := Copy_Outcome{end = .Reported, report = {status = .Published}}
	retained := Copy_Outcome{end = .Reported, report = {status = .Recovery_Required}}
	retained.report.path_len = copy(retained.report.path[:], "/dest/.noko-copy-kept")
	unconfined := Copy_Outcome{end = .Refused, message = "workflow definition identity cannot be proven"}
	full :: "open,detail,select,callbacks,publish,finish,release,close,root:40,root:41,output"
	kept :: "open,detail,select,callbacks,publish,finish,release,close,output"
	folders :: "catalog folders did not close cleanly\n"
	// Store is 40 and config 41, unless a case says otherwise.
	cases := []Copy_Case{
		{fake = {close_result = .Closed, outcome = published}, status = 0, order = full, out = "/dest/bundle\n", finishes = 1, releases = 1, closes = 1},
		{fake = {open_err = .Busy}, status = 1, order = "open,root:40,root:41,output", err = "catalog\n"},
		{fake = {open_err = .Busy, release_faults = 1}, status = 1, order = "open,root:40,root:41,output", err = "catalog\n" + folders},
		{fake = {close_result = .Closed, detail_err = .Missing}, status = 1, order = "open,detail,close,root:40,root:41,output", err = "unknown workflow 'one'\n", closes = 1},
		// A cancellation keeps its status over a failed release.
		{fake = {close_result = .Closed, detail_err = .Cancelled, release_faults = 3}, status = 130, order = "open,detail,close,root:40,root:41,output", err = "catalog\n" + folders, closes = 1},
		{fake = {close_result = .Closed, evidence_bad = true, release_faults = 2}, status = 1, order = "open,detail,release,close,root:40,root:41,output", err = "catalog evidence does not match the source\n" + folders, releases = 1, closes = 1},
		{fake = {close_result = .Closed, select_err = .Conflict}, status = 1, order = "open,detail,select,release,close,root:40,root:41,output", err = "catalog\n", releases = 1, closes = 1},
		{fake = {close_result = .Closed, outcome = unconfined}, status = 1, order = "open,detail,select,callbacks,finish,release,close,root:40,root:41,output", err = "workflow definition identity cannot be proven\n", finishes = 1, releases = 1, closes = 1},
		{fake = {close_result = .Closed, outcome = {end = .Reported, report = {status = .Exists}}}, status = 1, order = full, err = "destination already exists; use --overwrite\n", finishes = 1, releases = 1, closes = 1},
		{fake = {close_result = .Closed, outcome = retained, release_faults = 3}, status = 1, order = full, err = "recovery required: inspect /dest/.noko-copy-kept\n" + folders, finishes = 1, releases = 1, closes = 1},
		// The committed result is told first, then the failed cleanup.
		{fake = {close_result = .Closed, outcome = published, finish_bad = true}, status = 1, order = full, out = "/dest/bundle\n", err = "catalog selection did not close cleanly\n", finishes = 1, releases = 1, closes = 1},
		// Each release fault alone and both: every folder is tried once, the
		// published result stays and nothing is retried.
		{fake = {close_result = .Closed, outcome = published, release_faults = 1}, status = 1, order = full, out = "/dest/bundle\n", err = folders, finishes = 1, releases = 1, closes = 1},
		{fake = {close_result = .Closed, outcome = published, release_faults = 2}, status = 1, order = full, out = "/dest/bundle\n", err = folders, finishes = 1, releases = 1, closes = 1},
		{fake = {close_result = .Closed, outcome = published, release_faults = 3}, status = 1, order = full, out = "/dest/bundle\n", err = folders, finishes = 1, releases = 1, closes = 1},
		// A consumed owner releases the folders although its own cleanup failed.
		{fake = {close_result = .Cleanup_Failed, outcome = published}, status = 1, order = full, out = "/dest/bundle\n", err = "catalog did not close cleanly\n", finishes = 1, releases = 1, closes = 1},
		{fake = {close_result = .Cleanup_Failed, outcome = published, release_faults = 1}, status = 1, order = full, out = "/dest/bundle\n", err = "catalog did not close cleanly\n" + folders, finishes = 1, releases = 1, closes = 1},
		// A retained owner keeps both folders, and every write (path, newline,
		// diagnostic, newline) sees them held.
		{fake = {close_result = .Retained, outcome = published}, status = 1, order = kept, out = "/dest/bundle\n", err = "catalog did not close cleanly\n", finishes = 1, releases = 1, closes = 1, held = 4},
		// One descriptor for both folders is released once.
		{fake = {close_result = .Closed, outcome = published, folders = {store_fd = 40, config_fd = 40}}, status = 0, order = "open,detail,select,callbacks,publish,finish,release,close,root:40,output", out = "/dest/bundle\n", finishes = 1, releases = 1, closes = 1},
		{fake = {close_result = .Closed, outcome = published, folders = {store_fd = 40, config_fd = 40}, release_faults = 1}, status = 1, order = "open,detail,select,callbacks,publish,finish,release,close,root:40,output", out = "/dest/bundle\n", err = folders, finishes = 1, releases = 1, closes = 1},
		// A failed stream reports the publication; nothing is undone.
		{fake = {close_result = .Closed, outcome = published, write_bad = true}, status = 1, order = full, out = "/dest/bundle", err = "published /dest/bundle but reporting failed\n", finishes = 1, releases = 1, closes = 1},
	}
	for c, i in cases {
		f := c.fake
		if f.folders == {} {f.folders = {store_fd = 40, config_fd = 41}}
		fake_prepare(&f)
		status := copy_complete({
			ctx = &f, open = fake_open, detail = fake_detail, evidence = fake_evidence, select = fake_select,
			work = fake_work, finish = fake_finish, release = fake_release, close = fake_close,
			close_root = fake_close_root, write = fake_write, exit = fake_exit,
		}, "one", "/dest/bundle")
		// Repeated writes collapse to the first one.
		seen := make([dynamic]string, context.temp_allocator)
		for event in f.events {
			if event == "output" && len(seen) > 0 && seen[len(seen) - 1] == event {continue}
			append(&seen, event)
		}
		order := strings.join(seen[:], ",", context.temp_allocator)
		testing.expectf(t, status == c.status, "case %d: status %d", i, status)
		testing.expectf(t, order == c.order, "case %d: %s", i, order)
		testing.expectf(t, strings.to_string(f.out) == c.out, "case %d: out %q", i, strings.to_string(f.out))
		testing.expectf(t, strings.to_string(f.err) == c.err, "case %d: err %q", i, strings.to_string(f.err))
		roots := 0 if f.close_result == .Retained && f.open_err == .None else 1
		testing.expectf(t, f.finishes == c.finishes && f.releases == c.releases && f.closes == c.closes && f.root_closes == roots,
			"case %d: finish %d, release %d, close %d, root %d", i, f.finishes, f.releases, f.closes, f.root_closes)
		testing.expectf(t, f.held_writes == c.held, "case %d: %d writes while held", i, f.held_writes)
	}
}
