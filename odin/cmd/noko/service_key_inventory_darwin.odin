#+build darwin
package main

import "core:mem"
import pdfcli "../../pdfcli"
import sk "../../servicekeys"
import keylocal "../../servicekeys/local"

KEY_OBJECT_BYTES :: 512
KEY_LIST_BYTES :: 3 + sk.MAX_RECORDS * (KEY_OBJECT_BYTES + 1)

Key_JSON :: struct {
	buffer: []u8,
	used:   int,
	failed: bool,
}

key_append :: proc(out: ^Key_JSON, text: string) {
	if out.failed {return}
	if len(text) > len(out.buffer) - out.used {
		out.failed = true
		return
	}
	out.used += copy(out.buffer[out.used:], text)
}

@(private = "file")
key_append_number :: proc(out: ^Key_JSON, value: u64) {
	digits: [20]u8
	start := len(digits)
	n := value
	for {
		start -= 1
		digits[start] = '0' + u8(n % 10)
		n /= 10
		if n == 0 {break}
	}
	key_append(out, string(digits[start:]))
}

key_append_info :: proc(out: ^Key_JSON, entry: keylocal.Entry) {
	info := entry.info
	hex: [2 * keylocal.ID_BYTES]u8
	key_append(out, `{"id":"`)
	key_append(out, id_text(&hex, entry.id))
	key_append(out, `","instance":"`)
	key_append(out, id_text(&hex, info.instance))
	key_append(out, `","generation":"`)
	key_append_number(out, info.generation)
	key_append(out, `","scopes":[`)
	first := true
	for scope in sk.Scope {
		if scope not_in info.scopes {continue}
		if !first {key_append(out, ",")}
		first = false
		key_append(out, `"`)
		key_append(out, sk.scope_name(scope))
		key_append(out, `"`)
	}
	key_append(out, `],"issuedAt":`)
	key_append_number(out, info.issued)
	key_append(out, `,"expiresAt":`)
	key_append_number(out, info.expires)
	key_append(out, `,"state":"`)
	states := [keylocal.State]string{.Pending = "pending", .Active = "active", .Expired = "expired", .Revoked = "revoked"}
	key_append(out, states[info.state])
	key_append(out, `"}`)
}

// The caller owns the exact returned slice and must delete it with allocator.
key_list_buffer :: proc(dir: string, opts: keylocal.Options, allocator: mem.Allocator) -> (buffer: []u8, used: int, err: keylocal.Error) {
	entries, entries_err := make([]keylocal.Entry, sk.MAX_RECORDS, allocator)
	if entries_err != .None {return nil, 0, .Unavailable}
	defer delete(entries, allocator)
	storage, storage_err := make([]u8, KEY_LIST_BYTES, allocator)
	if storage_err != .None {return nil, 0, .Unavailable}
	published := false
	defer if !published {delete(storage, allocator)}

	count := keylocal.list(dir, entries, opts) or_return
	out := Key_JSON{buffer = storage}
	key_append(&out, "[")
	for entry, i in entries[:count] {
		if i != 0 {key_append(&out, ",")}
		key_append_info(&out, entry)
	}
	key_append(&out, "]\n")
	if out.failed {return nil, 0, .Unavailable}
	published = true
	return storage, out.used, .None
}

key_list :: proc(dir: string, opts: keylocal.Options) -> int {
	allocator := context.allocator
	buffer, used, err := key_list_buffer(dir, opts, allocator)
	if err != .None {return key_fail(err, "")}
	defer delete(buffer, allocator)
	return 0 if pdfcli.write_all(.Out, string(buffer[:used])) else 1
}
