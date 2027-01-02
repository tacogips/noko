#+test
package servicemanifest

import "core:testing"

@(test)
selected_entry_checks_the_whole_frame_and_full_entry_path :: proc(t: ^testing.T) {
	content: [256]byte
	at := 0
	put_u64(content[:], &at, CONTENT_VERSION)
	put_bytes(content[:], &at, transmute([]byte)string("manifest"))
	put_u64(content[:], &at, 2)
	put_bytes(content[:], &at, transmute([]byte)string("other/list"))
	put_bytes(content[:], &at, transmute([]byte)string("wrong"))
	put_bytes(content[:], &at, transmute([]byte)string("bin/list"))
	put_bytes(content[:], &at, transmute([]byte)string("right"))
	payload, ok := entry_frame(content[:at], "bin/list")
	testing.expect(t, ok)
	testing.expect_value(t, string(payload), "right")
	for count in 0 ..< at {
		_, valid := entry_frame(content[:count], "bin/list")
		testing.expectf(t, !valid, "accepted a partial frame at byte %v", count)
	}
	_, ok = entry_frame(content[:at+1], "bin/list")
	testing.expect(t, !ok)
	_, ok = entry_frame(content[:at], "list")
	testing.expect(t, !ok)
}

@(test)
selected_entry_does_not_return_an_unrelated_row :: proc(t: ^testing.T) {
	svc, err := compile(Input{platform = .Darwin})
	if !testing.expect_value(t, err, Error.None) {return}
	view := Service{catalog = svc}
	defer close_service(&view)
	for i in -1 ..= len(view.catalog.rows) {
		entry, found := selected_entry(&view, i)
		testing.expect(t, !found && entry.bytes == nil && entry.operation == nil)
	}
}
