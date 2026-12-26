#+test
#+build darwin
package pluginexec_local

import "core:testing"

@(test)
archive_addresses_follow_the_catalog :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	secure := "https://catalog.example.test/index.json"
	local := "http://127.0.0.1:8/index.json"
	Row :: struct {
		catalog, archive, url: string,
		route:                 Route,
	}
	for row in ([]Row {
		{secure, "https://assets.example.test/a", "https://assets.example.test/a", .Https},
		{secure, "https://assets.example.test:443/a", "https://assets.example.test:443/a", .Https},
		{secure, "https://assets.example.test:8443/a", "", .Refused},
		{secure, "https://127.0.0.1/a", "", .Refused},
		{secure, "https://user@assets.example.test/a", "", .Refused},
		{secure, "http://127.0.0.1:9/a", "", .Refused},
		{secure, "http://assets.example.test/a", "", .Refused},
		{local, "http://127.0.0.1:9/a", "http://127.0.0.1:9/a", .Loopback},
		{local, "https://published.example.test/pkg/a.nokopkg?x=1", "http://127.0.0.1:8/pkg/a.nokopkg?x=1", .Loopback},
		{"http://[::1]:8/index.json", "https://published.example.test/a", "http://[::1]:8/a", .Loopback},
		{local, "http://assets.example.test/a", "", .Refused},
		{local, "file:///etc/passwd", "", .Refused},
		{"http://catalog.example.test/index.json", "https://assets.example.test/a", "", .Refused},
		{"https://127.0.0.1/index.json", "https://assets.example.test/a", "", .Refused},
		{"https://catalog.example.test:8443/index.json", "https://assets.example.test/a", "", .Refused},
		{"https://catalog.example.test/index.json#part", "https://assets.example.test/a", "", .Refused},
	}) {
		url, route, lost := archive_address(row.catalog, row.archive)
		testing.expect(t, !lost)
		testing.expect_value(t, route, row.route)
		testing.expect_value(t, url, row.url)
	}
}

@(private = "file")
put :: proc(out: ^[dynamic]u8, value, width: int) {
	for i in 0 ..< width {
		append(out, u8(value >> uint(8 * i)))
	}
}

@(private = "file")
Member :: struct {
	name, content: string,
	crc, unix:     int,
}

// A stored ZIP written by hand. 0x3610a686 is the CRC-32 of "hello".
@(private = "file")
stored_zip :: proc(members: []Member) -> []u8 {
	out := make([dynamic]u8)
	central := make([dynamic]u8)
	for m in members {
		offset := len(out)
		put(&out, 0x04034b50, 4)
		put(&out, 20, 2)
		put(&out, 0, 2) // flags
		put(&out, 0, 2) // stored
		put(&out, 0, 4) // time and date
		put(&out, m.crc, 4)
		put(&out, len(m.content), 4)
		put(&out, len(m.content), 4)
		put(&out, len(m.name), 2)
		put(&out, 0, 2) // extra
		append(&out, m.name)
		append(&out, m.content)

		put(&central, 0x02014b50, 4)
		put(&central, 0x0314, 2)
		put(&central, 20, 2)
		put(&central, 0, 2)
		put(&central, 0, 2)
		put(&central, 0, 4)
		put(&central, m.crc, 4)
		put(&central, len(m.content), 4)
		put(&central, len(m.content), 4)
		put(&central, len(m.name), 2)
		put(&central, 0, 2) // extra
		put(&central, 0, 2) // comment
		put(&central, 0, 2) // disk
		put(&central, 0, 2) // internal
		put(&central, m.unix << 16, 4)
		put(&central, offset, 4)
		append(&central, m.name)
	}
	start := len(out)
	append(&out, ..central[:])
	put(&out, 0x06054b50, 4)
	put(&out, 0, 4)
	put(&out, len(members), 2)
	put(&out, len(members), 2)
	put(&out, len(central), 4)
	put(&out, start, 4)
	put(&out, 0, 2)
	return out[:]
}

@(test)
zip_bounds_are_checked :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	data := stored_zip({
		{"noko-plugin.toml", "hello", 0x3610a686, 0o100600},
		{"bin/", "", 0, 0o040700},
		{"bin/run", "hello", 0x3610a686, 0o100700},
	})
	files, ok := read_archive(data)
	testing.expect(t, ok)
	testing.expect_value(t, len(files), 2)
	if len(files) == 2 {
		testing.expect_value(t, files[0].path, "noko-plugin.toml")
		testing.expect_value(t, files[1].path, "bin/run")
		testing.expect(t, !files[0].executable && files[1].executable)
		testing.expect_value(t, string(files[1].data), "hello")
	}
	for length in 0 ..< len(data) {
		_, accepted := read_archive(data[:length])
		testing.expect(t, !accepted)
	}
}
