package webcollect

import "core:strings"

SOURCE_LIMIT :: 160
KEY_LIMIT :: 32
URL_LIMIT :: 192
ALIAS :: "index.html"

Url :: struct {
	size: u8,
	bytes: [URL_LIMIT]u8,
}

url_text :: proc(u: ^Url) -> string {
	return string(u.bytes[:u.size])
}

@(private)
segment :: proc(s: string) -> bool {
	if s == "" {return false}
	for i in 0..<len(s) {
		switch s[i] {
		case 'a'..='z', 'A'..='Z', '0'..='9', '-', '_':
		case: return false
		}
	}
	return true
}

valid_key :: proc(key: string) -> bool {
	if len(key) < 1 || len(key) > KEY_LIMIT || key[0] < 'a' || key[0] > 'z' {return false}
	for i in 1..<len(key) {
		switch key[i] {
		case 'a'..='z', '0'..='9', '-', '_':
		case: return false
		}
	}
	return true
}

Source :: struct {
	url, origin, path: string, // borrows validated input
}

source_of :: proc(text: string) -> (Source, bool) {
	if len(text) > SOURCE_LIMIT || !strings.has_prefix(text, "https://") {return {}, false}
	slash := strings.index_byte(text[8:], '/')
	if slash <= 0 {return {}, false}
	slash += 8
	host := text[8:slash]
	label_start := 0
	for i in 0..=len(host) {
		if i == len(host) || host[i] == '.' {
			n := i - label_start
			if n < 1 || n > 63 || host[label_start] == '-' || host[i-1] == '-' {return {}, false}
			if i == len(host) {
				last := host[label_start:i]
				numeric, hex := true, strings.has_prefix(last, "0x")
				for j in 0..<len(last) {
					c := last[j]
					numeric &= c >= '0' && c <= '9'
					if j >= 2 {hex &= (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')}
				}
				if numeric || hex {return {}, false}
			}
			label_start = i + 1
			continue
		}
		switch host[i] {
		case 'a'..='z', '0'..='9', '-':
		case: return {}, false
		}
	}
	for at := slash + 1; at < len(text); {
		end := strings.index_byte(text[at:], '/')
		if end < 0 || !segment(text[at:at+end]) {return {}, false}
		at += end + 1
	}
	return {text, text[:slash], text[slash:]}, true
}

// Accept only an exact origin or one leading slash, checked before joining.
reference_path :: proc(s: Source, ref: string) -> string {
	if strings.has_prefix(ref, "/") && !strings.has_prefix(ref, "//") {return ref}
	if strings.has_prefix(ref, s.origin) && len(ref) > len(s.origin) && ref[len(s.origin)] == '/' {
		return ref[len(s.origin):]
	}
	return ""
}

Link_Kind :: enum u8 { Invalid, Bookmark, Next }

link_url :: proc(s: Source, ref: string, kind: Link_Kind) -> (Url, bool) {
	path := reference_path(s, ref)
	if len(path) > URL_LIMIT - len(s.origin) || !strings.has_prefix(path, s.path) {return {}, false}
	tail := path[len(s.path):]
	switch kind {
	case .Bookmark:
		if !strings.has_prefix(tail, "article/") || !segment(tail[8:]) {return {}, false}
	case .Next:
		if tail != "" {
			if len(tail) < 7 || !strings.has_prefix(tail, "page/") || tail[len(tail)-1] != '/' ||
			   !segment(tail[5:len(tail)-1]) {return {}, false}
		}
	case .Invalid:
		return {}, false
	}
	url: Url
	n := copy(url.bytes[:], s.origin)
	n += copy(url.bytes[n:], path)
	url.size = u8(n)
	return url, true
}

redirect_allowed :: proc(s: Source, page: ^Url, location: string) -> bool {
	path := reference_path(s, location)
	current := url_text(page)[len(s.origin):]
	return strings.has_prefix(path, current) && path[len(current):] == ALIAS
}
