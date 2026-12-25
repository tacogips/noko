#+test
#+build darwin
package gmail

import "core:encoding/base64"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
an_echoed_token_is_found_as_written_or_escaped :: proc(t: ^testing.T) {
	TOKEN :: "ya29.a/b-c"
	cases := [?]struct {
		data:  string,
		found: bool,
	} {
		{`{"s":"Bearer ya29.a/b-c"}`, true},
		{`{"s":"ya29.a\/b-c"}`, true},
		{`{"s":"ya29\u002ea\u002Fb\u002dc"}`, true},
		{`{"ya29.a\/b-c":1}`, true},
		{`ya29.a/b-c`, true},
		// An escaped backslash does not start a second escape.
		{`{"s":"ya29.a\\/b-c"}`, false},
		{`{"s":"ya29.a\nb-c"}`, false},
		{`{"s":"ya29.a\/b_c"}`, false},
		{`{"s":"ya29.a\u00e9b-c"}`, false},
		{`{"s":"\u00"}`, false},
		// A backslash before a byte that JSON does not escape is kept.
		{`{"s":"ya29\.a/b-c"}`, false},
		{`ya29.a/b\-c`, false},
		{`ya29.a/b\u-c`, false},
		{``, false},
	}
	for c in cases {
		found, ok := echoed(transmute([]u8)c.data, TOKEN)
		testing.expectf(t, ok && found == c.found, "%s: %v %v", c.data, found, ok)
	}
	found, ok := echoed(transmute([]u8)string(`{"s":"x"}`), "")
	testing.expect(t, ok && !found)
	// Without memory for the decoded copy nothing is known.
	f := Flaky{backing = context.allocator, fail_at = 1}
	found, ok = echoed(transmute([]u8)string(`{"s":"ya29.a\/b-c"}`), TOKEN, flaky_allocator(&f))
	testing.expect(t, !ok && !found)
}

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

// The attachment answer of Gmail for raw, from context.allocator.
@(private = "file")
attachment_body :: proc(raw: string) -> []u8 {
	data := base64.encode(transmute([]u8)raw, base64.ENC_URL_TABLE, context.temp_allocator, {.No_Padding})
	text := fmt.tprintf(`{{"size":%d,"data":"%s"}}`, len(raw), data)
	body := make([]u8, len(text))
	copy(body, text)
	return body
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

	rows := [?]struct {
		raw:      string,
		fail_at:  int, // the allocation that fails, after the body's own
		want:     Status,
		releases: int, // blocks of the decoded size, every one zero when refused
	} {
		{"Bearer canary-access-0", 0, .Bad_Response, 1},
		{`Bearer canary\u002daccess-0`, 0, .Bad_Response, 2},
		{`Bearer canary\u002daccess-0`, 2, .Storage, 1},
		{`binary \-\x00 canary\-access-0 \`, 0, .Ok, 2},
	}
	env := Env{token = "canary-access-0"}
	for row, i in rows {
		// --save
		path := fmt.tprintf("%s/out-%d", root, i)
		body := attachment_body(row.raw)
		defer delete(body)
		releases := Releases{backing = context.allocator, size = len(row.raw)}
		// The decoded buffer is the first allocation, the scanner's copy the second.
		flaky := Flaky{backing = {procedure = releases_proc, data = &releases}, fail_at = row.fail_at}
		out := strings.builder_make(context.temp_allocator)
		req := Request{op = .Attachment_Get, message = "m1", id = "ATT1", save = path}
		context.allocator = flaky_allocator(&flaky)
		st := save_attachment(&env, req, body, &out)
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

		// The same bytes in a collection.
		releases = {backing = context.allocator, size = len(row.raw)}
		flaky = {backing = {procedure = releases_proc, data = &releases}, fail_at = row.fail_at}
		staged := make([dynamic]Attachment, context.temp_allocator)
		rs := Run_State{env = &env, staging = context.temp_allocator}
		part := Part{part = "1", key = "ATT1", filename = "a.txt", mime = "text/plain", size = len(row.raw), has_id = true}
		owned := attachment_body(row.raw) // stage_body takes it
		context.allocator = flaky_allocator(&flaky)
		st = stage_body(&rs, "m1", part, owned, &staged)
		context.allocator = releases.backing
		testing.expectf(t, st == row.want, "stage %d: %v", i, st)
		testing.expectf(t, releases.freed == row.releases, "stage %d: %d releases", i, releases.freed)
		testing.expectf(t, len(staged) == (row.want == .Ok ? 1 : 0), "stage %d: %d staged", i, len(staged))
		testing.expectf(t, releases.zeroed == (row.want == .Ok ? 0 : releases.freed), "stage %d: %d of %d zero", i, releases.zeroed, releases.freed)
	}
}
