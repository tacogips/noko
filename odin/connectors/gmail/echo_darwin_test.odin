#+test
#+build darwin
package gmail

// Decoded attachment bytes on the two routes that hold them, saving and staging.
// The pure echo scan is tested on every platform in echo_test.odin.

import "core:encoding/base64"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

// Records every release of a block of the size of the decoded bytes: the decoded
// buffer itself and, for an escaped spelling, the scanner's copy of it.
@(private = "file")
Releases :: struct {
	backing:       mem.Allocator,
	size:          int,
	freed, zeroed: int,
}

@(private = "file")
releases_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	r := (^Releases)(data)
	if mode == .Free && old_size == r.size {
		r.freed += 1
		zero := true
		for b in ([^]u8)(old_memory)[:old_size] {zero &&= b == 0}
		if zero {r.zeroed += 1}
	}
	return r.backing.procedure(r.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
refuse_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

// The attachment answer of Gmail for raw. The bytes come from allocator. ok is
// false, and nothing is held, when the envelope could not be built whole.
@(private = "file")
attachment_body :: proc(raw: string, allocator: mem.Allocator) -> (body: []u8, ok: bool) {
	data, derr := base64.encode(transmute([]u8)raw, base64.ENC_URL_TABLE, context.temp_allocator, {.No_Padding})
	if derr != nil || len(data) == 0 {return nil, false}
	text := fmt.tprintf(`{{"size":%d,"data":"%s"}}`, len(raw), data)
	if !strings.contains(text, data) || !strings.has_suffix(text, `"}`) {return nil, false}
	made, merr := make([]u8, len(text), allocator)
	if merr != nil {return nil, false}
	copy(made, text)
	return made, true
}

@(private = "file")
Row :: struct {
	raw:      string,
	fail_at:  int, // the allocation that fails, after the body's own
	want:     Status,
	releases: int, // blocks of the decoded size, every one zero when refused
}

// The --save route of one row. ready is false when the answer could not be set
// up; the route was then not called.
@(private = "file")
save_row :: proc(t: ^testing.T, env: ^Env, path: string, i: int, row: Row, bodies: mem.Allocator) -> (ready: bool) {
	body := attachment_body(row.raw, bodies) or_return
	// save_attachment borrows the body.
	defer delete(body, bodies)
	releases := Releases{backing = context.allocator, size = len(row.raw)}
	// The decoded buffer is the first allocation, the scanner's copy the second.
	flaky := Flaky{backing = {procedure = releases_proc, data = &releases}, fail_at = row.fail_at}
	out := strings.builder_make(context.temp_allocator)
	req := Request{op = .Attachment_Get, message = "m1", id = "ATT1", save = path}
	context.allocator = flaky_allocator(&flaky)
	st := save_attachment(env, req, body, &out)
	context.allocator = releases.backing
	testing.expectf(t, st == row.want, "save %d: %v", i, st)
	testing.expectf(t, releases.freed == row.releases, "save %d: %d releases", i, releases.freed)
	saved, read := os.read_entire_file(path, context.temp_allocator)
	if row.want == .Ok {
		testing.expectf(t, read == nil && string(saved) == row.raw, "save %d: the bytes", i)
		testing.expectf(t, releases.zeroed == 0, "save %d: cleared bytes were wiped", i)
	} else {
		testing.expectf(t, !os.exists(path), "save %d: a file", i)
		testing.expectf(t, releases.zeroed == releases.freed, "save %d: %d of %d zero", i, releases.zeroed, releases.freed)
	}
	return true
}

// The same bytes in a collection, with the same meaning of ready. bodies must be
// context.allocator or one that refuses, because stage_body frees the body with
// context.allocator.
@(private = "file")
stage_row :: proc(t: ^testing.T, env: ^Env, i: int, row: Row, bodies: mem.Allocator) -> (ready: bool) {
	owned := attachment_body(row.raw, bodies) or_return
	releases := Releases{backing = context.allocator, size = len(row.raw)}
	flaky := Flaky{backing = {procedure = releases_proc, data = &releases}, fail_at = row.fail_at}
	staged := make([dynamic]Attachment, context.temp_allocator)
	rs := Run_State{env = env, staging = context.temp_allocator}
	part := Part{part = "1", key = "ATT1", filename = "a.txt", mime = "text/plain", size = len(row.raw), has_id = true}
	context.allocator = flaky_allocator(&flaky)
	st := stage_body(&rs, "m1", part, owned, &staged) // takes owned
	context.allocator = releases.backing
	testing.expectf(t, st == row.want, "stage %d: %v", i, st)
	testing.expectf(t, releases.freed == row.releases, "stage %d: %d releases", i, releases.freed)
	testing.expectf(t, len(staged) == (row.want == .Ok ? 1 : 0), "stage %d: %d staged", i, len(staged))
	testing.expectf(t, releases.zeroed == (row.want == .Ok ? 0 : releases.freed), "stage %d: %d of %d zero", i, releases.zeroed, releases.freed)
	return true
}

// Decoded bytes that hold the token, or that could not be scanned, are zero when
// they are released, and nothing is saved or staged. Other bytes are not touched.
@(test)
refused_attachment_bytes_are_wiped :: proc(t: ^testing.T) {
	made, merr := os.make_directory_temp("", "gmail-wipe-*", context.temp_allocator)
	if !testing.expect(t, merr == nil && made != "") {return}
	root, rerr := os.get_absolute_path(made, context.temp_allocator)
	if !testing.expect(t, rerr == nil && root != "") {return}
	defer os.remove_all(root)

	rows := [?]Row {
		{"Bearer canary-access-0", 0, .Bad_Response, 1},
		{`Bearer canary\u002daccess-0`, 0, .Bad_Response, 2},
		{`Bearer canary\u002daccess-0`, 2, .Storage, 1},
		{`binary \-\x00 canary\-access-0 \`, 0, .Ok, 2},
	}
	env := Env{token = "canary-access-0"}
	for row, i in rows {
		testing.expectf(t, save_row(t, &env, fmt.tprintf("%s/out-%d", root, i), i, row, context.allocator), "save %d: no setup", i)
		testing.expectf(t, stage_row(t, &env, i, row, context.allocator), "stage %d: no setup", i)
	}
	// Without memory for the answer the setup fails and neither route is called.
	refusing := mem.Allocator{procedure = refuse_proc}
	path := fmt.tprintf("%s/unset", root)
	testing.expect(t, !save_row(t, &env, path, 0, rows[3], refusing))
	testing.expect(t, !os.exists(path))
	testing.expect(t, !stage_row(t, &env, 0, rows[3], refusing))
}
