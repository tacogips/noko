#+build darwin
package eventstore

// Private Darwin time zone access for one-shot occurrence evaluation. A zone
// is exact UTC or a case sensitive identifier listed in the platform zone list
// at the fixed path below. The identifier is checked for syntax and listed
// before any file is opened, so a caller can never name a path. The zone data
// is read from the listed TZif file and parsed in memory. Offsets come from
// the transition table. The process TZ variable and the local time zone are
// never read or changed.

import "../occurrence"

@(private = "file")
ZONE_LIST :: "/usr/share/zoneinfo/tzdata.zi"
@(private = "file")
ZONE_LIST_MAX :: 1 << 20
@(private = "file")
ZONE_DIR :: "/usr/share/zoneinfo/"
@(private = "file")
ZONE_FILE_MAX :: 1 << 18

// Syntax only: path segments of ASCII letters, digits, underscore, hyphen and
// plus, separated by single slashes. No dots, no leading slash, no NUL.
@(private)
zone_syntax_ok :: proc "contextless" (id: string) -> bool {
	if len(id) == 0 || len(id) > occurrence.ZONE_MAX || id[0] == '/' || id[len(id) - 1] == '/' {
		return false
	}
	for i in 0 ..< len(id) {
		c := id[i]
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '+' || c == '/'
		if !ok || (c == '/' && i > 0 && id[i - 1] == '/') {
			return false
		}
	}
	return true
}

@(private = "file")
next_token :: proc "contextless" (line: string, from: int) -> (token: string, next: int) {
	i := from
	for i < len(line) && line[i] == ' ' {
		i += 1
	}
	start := i
	for i < len(line) && line[i] != ' ' {
		i += 1
	}
	return line[start:i], i
}

// True when the list names id as a zone or as a link.
@(private = "file")
listed :: proc "contextless" (list: string, id: string) -> bool {
	at := 0
	for at < len(list) {
		end := at
		for end < len(list) && list[end] != '\n' {
			end += 1
		}
		line := list[at:end]
		at = end + 1
		if len(line) < 2 || line[1] != ' ' {
			continue
		}
		name, after := next_token(line, 2)
		if line[0] == 'L' {
			name, _ = next_token(line, after)
		} else if line[0] != 'Z' {
			continue
		}
		if name == id {
			return true
		}
	}
	return false
}

// Parsed transition table. Times are UTC seconds and kinds index offsets.
@(private = "file")
Tzif :: struct {
	times:   []i64,
	kinds:   []u8,
	offsets: []i32,
	first:   int, // kind used before the first transition
}

// A zone handle for one evaluation. exact_utc needs no table.
@(private)
Zone_Handle :: struct {
	tz:        rawptr,
	exact_utc: bool,
}

@(private = "file")
be32 :: proc "contextless" (b: []u8) -> i64 {
	return i64(i32(u32(b[0]) << 24 | u32(b[1]) << 16 | u32(b[2]) << 8 | u32(b[3])))
}

@(private = "file")
be64 :: proc "contextless" (b: []u8) -> i64 {
	return (be32(b[0:4]) << 32) | (be32(b[4:8]) & 0xffffffff)
}

@(private = "file")
tzif_count :: proc "contextless" (b: []u8, i: int) -> int {
	return int(be32(b[20 + 4 * i:24 + 4 * i]))
}

// Size of one data block with the given time width, or -1 when malformed.
@(private = "file")
tzif_size :: proc "contextless" (b: []u8, wide: bool) -> int {
	if len(b) < 44 || string(b[0:4]) != "TZif" {
		return -1
	}
	isut, isstd, leap, timecnt, typecnt, charcnt :=
		tzif_count(b, 0), tzif_count(b, 1), tzif_count(b, 2), tzif_count(b, 3), tzif_count(b, 4), tzif_count(b, 5)
	if typecnt <= 0 || timecnt < 0 || leap < 0 || isut < 0 || isstd < 0 || charcnt < 0 {
		return -1
	}
	tw := 8 if wide else 4
	size := 44 + timecnt * tw + timecnt + typecnt * 6 + charcnt + leap * (tw + 4) + isstd + isut
	if size > len(b) {
		return -1
	}
	return size
}

// Fills the table from one validated block.
@(private = "file")
tzif_fill :: proc(b: []u8, wide: bool, out: ^Tzif) -> bool {
	timecnt, typecnt := tzif_count(b, 3), tzif_count(b, 4)
	tw := 8 if wide else 4
	at := 44
	out.times = make([]i64, timecnt)
	out.kinds = make([]u8, timecnt)
	out.offsets = make([]i32, typecnt)
	for i in 0 ..< timecnt {
		out.times[i] = be64(b[at:at + 8]) if wide else be32(b[at:at + 4])
		at += tw
	}
	for i in 0 ..< timecnt {
		if int(b[at]) >= typecnt {
			return false
		}
		out.kinds[i] = b[at]
		at += 1
	}
	out.first = -1
	for i in 0 ..< typecnt {
		out.offsets[i] = i32(be32(b[at:at + 4]))
		if b[at + 4] == 0 && out.first < 0 {
			out.first = i
		}
		at += 6
	}
	if out.first < 0 {
		out.first = 0
	}
	return true
}

@(private = "file")
tzif_free :: proc(t: ^Tzif) {
	delete(t.times)
	delete(t.kinds)
	delete(t.offsets)
	free(t)
}

@(private = "file")
read_file :: proc(path: cstring, max: int) -> (data: []u8, ok: bool) {
	fd := ev_openat(-2, path, O_RDONLY | O_CLOEXEC)
	if fd < 0 {
		return nil, false
	}
	buf := make([]u8, max)
	n, too_big, read_ok := read_all(fd, buf)
	ev_close(fd)
	if !read_ok || too_big || n == 0 {
		delete(buf)
		return nil, false
	}
	return buf[:n], true
}

@(private)
zone_open :: proc(id: string, h: ^Zone_Handle) -> Error {
	h^ = {}
	if id == "UTC" {
		h.exact_utc = true
		return .None
	}
	if !zone_syntax_ok(id) {
		return .Invalid_Input
	}
	list, list_ok := read_file(ZONE_LIST, ZONE_LIST_MAX)
	if !list_ok {
		return .Unsupported
	}
	is_listed := listed(string(list), id)
	delete(list)
	if !is_listed {
		return .Invalid_Input
	}
	path := make([]u8, len(ZONE_DIR) + len(id) + 1)
	defer delete(path)
	copy(path, ZONE_DIR)
	copy(path[len(ZONE_DIR):], id)
	data, data_ok := read_file(cstring(&path[0]), ZONE_FILE_MAX)
	if !data_ok {
		return .Unsupported
	}
	defer delete(data)
	block := data
	wide := false
	used := tzif_size(data, false)
	if used < 0 {
		return .Unsupported
	}
	if data[4] >= '2' {
		block = data[used:]
		wide = true
		if tzif_size(block, true) < 0 {
			return .Unsupported
		}
	}
	t := new(Tzif)
	if !tzif_fill(block, wide, t) {
		tzif_free(t)
		return .Unsupported
	}
	h.tz = t
	return .None
}

@(private)
zone_close :: proc(h: ^Zone_Handle) {
	if h.tz != nil {
		tzif_free((^Tzif)(h.tz))
		h.tz = nil
	}
}

@(private = "file")
zone_offset :: proc(data: rawptr, utc: i64) -> (offset: i32, ok: bool) {
	t := (^Tzif)(data)
	if t == nil {
		return 0, false
	}
	// First transition after utc. The one before it is in effect.
	lo, hi := 0, len(t.times)
	for lo < hi {
		mid := (lo + hi) / 2
		if t.times[mid] <= utc {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo == 0 {
		return t.offsets[t.first], true
	}
	return t.offsets[t.kinds[lo - 1]], true
}

@(private)
zone_of :: proc(h: ^Zone_Handle) -> occurrence.Zone {
	if h.exact_utc {
		return {}
	}
	return occurrence.Zone{data = h.tz, offset = zone_offset}
}
