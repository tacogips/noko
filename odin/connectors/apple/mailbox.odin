// The mailbox identifiers the mailbox list writes:
// imap|ews|local://ACCOUNT/NAME/NAME, each part percent-encoded.
package connector_apple

import "core:mem"
import "core:strings"
import "core:unicode/utf8"

@(private = "file")
hex_value :: proc(c: u8) -> (u8, bool) {
	switch c {
	case '0' ..= '9': return c - '0', true
	case 'a' ..= 'f': return c - 'a' + 10, true
	case 'A' ..= 'F': return c - 'A' + 10, true
	}
	return 0, false
}

// Decodes %XX into a new string. NUL, a bad escape and invalid UTF-8 are refused.
@(private = "file")
decode_part :: proc(s: string, allocator: mem.Allocator) -> (string, Status) {
	out, err := make([]u8, len(s), allocator)
	if err != nil {return "", .Memory}
	n := 0
	for i := 0; i < len(s); n += 1 {
		c := s[i]
		if c == '%' {
			if i + 2 >= len(s) {return "", .Usage}
			high, high_ok := hex_value(s[i + 1])
			low, low_ok := hex_value(s[i + 2])
			if !high_ok || !low_ok {return "", .Usage}
			c = high << 4 | low
			i += 3
		} else {
			i += 1
		}
		if c == 0 {return "", .Usage}
		out[n] = c
	}
	text := string(out[:n])
	if !utf8.valid_string(text) {return "", .Usage}
	return text, .Ok
}

// account is absent exactly for local mailboxes. The strings and path are
// allocated with allocator.
@(private)
mailbox_parse :: proc(id: string, allocator: mem.Allocator) -> (account: Maybe(string), path: []string, st: Status) {
	rest: string
	local := false
	switch {
	case strings.has_prefix(id, "imap://"): rest = id[len("imap://"):]
	case strings.has_prefix(id, "ews://"): rest = id[len("ews://"):]
	case strings.has_prefix(id, "local://"): rest, local = id[len("local://"):], true
	case: return nil, nil, .Usage
	}
	slash := strings.index_byte(rest, '/')
	if slash < 0 {return nil, nil, .Usage}
	raw_account, raw_path := rest[:slash], rest[slash + 1:]
	if (len(raw_account) == 0) != local || strings.index_any(raw_account, "@:?#") >= 0 {return nil, nil, .Usage}
	if strings.index_any(raw_path, "?#") >= 0 {return nil, nil, .Usage}
	names, err := make([]string, strings.count(raw_path, "/") + 1, allocator)
	if err != nil {return nil, nil, .Memory}
	for i in 0 ..< len(names) {
		end := strings.index_byte(raw_path, '/')
		name := raw_path if end < 0 else raw_path[:end]
		raw_path = "" if end < 0 else raw_path[end + 1:]
		if name == "" || name == "." || name == ".." {return nil, nil, .Usage}
		decoded, status := decode_part(name, allocator)
		if status != .Ok {return nil, nil, status}
		names[i] = decoded
	}
	if !local {
		decoded, status := decode_part(raw_account, allocator)
		if status != .Ok {return nil, nil, status}
		account = decoded
	}
	return account, names, .Ok
}
