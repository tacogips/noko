package topicmemory

import "core:unicode/utf8"
import tp "../topics"

MAX_PATH :: 1024

path_valid :: proc(path: string) -> bool {
	if len(path) < 2 || len(path) > MAX_PATH || path[0] != '/' || !utf8.valid_string(path) {return false}
	at := 1
	for i in 1..=len(path) {
		if i < len(path) && path[i] == 0 {return false}
		if i < len(path) && path[i] != '/' {continue}
		part := path[at:i]
		if part == "" || part == "." || part == ".." {return false}
		at = i + 1
	}
	return true
}

parse_number :: proc(s: string) -> (u64, bool) {
	if len(s) == 0 || len(s) > 20 || (len(s) > 1 && s[0] == '0') {return 0, false}
	n: u64
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {return 0, false}
		d := u64(c-'0')
		if n > (max(u64)-d)/10 {return 0, false}
		n = n*10+d
	}
	return n, true
}

Grant_Request :: struct {
	topic: tp.Topic_ID,
	revision: tp.Revision,
}

