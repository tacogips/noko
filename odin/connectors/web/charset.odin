// Which character set a body uses, decoding to UTF-8 and the cleaning of W7.
package connector_web

import "core:strings"
import "core:unicode/utf8"

@(private)
Charset :: struct {
	label, name, iconv: string,
}

// iconv "" is decoded here.
@(private)
CHARSETS := [?]Charset {
	{"utf-8", "utf-8", ""}, {"utf8", "utf-8", ""}, {"unicode-1-1-utf-8", "utf-8", ""},
	{"windows-1252", "windows-1252", ""}, {"cp1252", "windows-1252", ""}, {"iso-8859-1", "windows-1252", ""},
	{"latin1", "windows-1252", ""}, {"us-ascii", "windows-1252", ""}, {"ascii", "windows-1252", ""},
	{"shift_jis", "shift_jis", "CP932"}, {"shift-jis", "shift_jis", "CP932"}, {"sjis", "shift_jis", "CP932"},
	{"x-sjis", "shift_jis", "CP932"}, {"ms_kanji", "shift_jis", "CP932"}, {"ms932", "shift_jis", "CP932"},
	{"windows-31j", "shift_jis", "CP932"}, {"csshiftjis", "shift_jis", "CP932"},
	{"euc-jp", "euc-jp", "EUC-JP-MS"}, {"x-euc-jp", "euc-jp", "EUC-JP-MS"},
	{"cseucpkdfmtjapanese", "euc-jp", "EUC-JP-MS"},
	{"iso-2022-jp", "iso-2022-jp", "ISO-2022-JP"}, {"csiso2022jp", "iso-2022-jp", "ISO-2022-JP"},
	{"euc-kr", "euc-kr", "CP949"}, {"ks_c_5601-1987", "euc-kr", "CP949"},
	{"gb18030", "gb18030", "GB18030"}, {"gbk", "gb18030", "GB18030"}, {"gb2312", "gb18030", "GB18030"},
	{"big5", "big5", "BIG5-HKSCS"}, {"big5-hkscs", "big5", "BIG5-HKSCS"},
	{"windows-1250", "windows-1250", "windows-1250"}, {"windows-1251", "windows-1251", "windows-1251"},
	{"windows-1253", "windows-1253", "windows-1253"}, {"windows-1254", "windows-1254", "windows-1254"},
	{"windows-1255", "windows-1255", "windows-1255"}, {"windows-1256", "windows-1256", "windows-1256"},
	{"windows-1257", "windows-1257", "windows-1257"}, {"windows-1258", "windows-1258", "windows-1258"},
	{"iso-8859-2", "iso-8859-2", "iso-8859-2"}, {"iso-8859-3", "iso-8859-3", "iso-8859-3"},
	{"iso-8859-4", "iso-8859-4", "iso-8859-4"}, {"iso-8859-5", "iso-8859-5", "iso-8859-5"},
	{"iso-8859-6", "iso-8859-6", "iso-8859-6"}, {"iso-8859-7", "iso-8859-7", "iso-8859-7"},
	{"iso-8859-8", "iso-8859-8", "iso-8859-8"}, {"iso-8859-9", "iso-8859-9", "iso-8859-9"},
	{"iso-8859-10", "iso-8859-10", "iso-8859-10"}, {"iso-8859-11", "iso-8859-11", "iso-8859-11"},
	{"iso-8859-13", "iso-8859-13", "iso-8859-13"}, {"iso-8859-14", "iso-8859-14", "iso-8859-14"},
	{"iso-8859-15", "iso-8859-15", "iso-8859-15"}, {"iso-8859-16", "iso-8859-16", "iso-8859-16"},
	{"koi8-r", "koi8-r", "koi8-r"},
}

@(private)
charset_of :: proc(label: string) -> (Charset, bool) {
	l := strings.trim(label, " \t\r\n\f\"'")
	for c in CHARSETS {
		if strings.equal_fold(c.label, l) {return c, true}
	}
	return {}, false
}

@(private)
allowed_rune :: proc "contextless" (r: rune) -> bool {
	switch {
	case r == '\t' || r == '\n':
		return true
	case r < 0x20, r >= 0x7f && r <= 0x9f:
		return false
	case r >= 0x202a && r <= 0x202e, r >= 0x2066 && r <= 0x2069, r >= 0xe0000 && r <= 0xe007f:
		return false
	}
	return true
}

// Writes the clean form of s into out and returns its length. With no out it only
// measures, so the caller can allocate exactly that.
@(private = "file")
clean_into :: proc(s: string, out: []u8) -> (n: int) {
	for i := 0; i < len(s); {
		c := s[i]
		if c < 0x80 {
			i += 1
			if c == '\r' {
				if i < len(s) && s[i] == '\n' {continue}
				c = '\n'
			}
			if !allowed_rune(rune(c)) {continue}
			if out != nil {out[n] = c}
			n += 1
			continue
		}
		r, size := utf8.decode_rune_in_string(s[i:])
		i += size
		if !allowed_rune(r) {continue}
		buf, width := utf8.encode_rune(r)
		if out != nil {copy(out[n:], buf[:width])}
		n += width
	}
	return
}

// W7: removes controls, bidirectional controls and tag characters, turns CR LF
// and CR into LF and makes every invalid sequence U+FFFD. The text is one exact
// allocation of the caller's.
@(private)
clean_text :: proc(s: string, allocator := context.allocator) -> (string, Status) {
	out, err := make([]u8, clean_into(s, nil), allocator)
	if err != nil {return "", .Memory}
	clean_into(s, out)
	return string(out), .Ok
}

// 0x80 to 0x9F of windows-1252; the five unassigned bytes are C1 controls.
@(private)
WINDOWS_1252 := [32]rune {
	0x20ac, 0x81, 0x201a, 0x192, 0x201e, 0x2026, 0x2020, 0x2021, 0x2c6, 0x2030, 0x160, 0x2039, 0x152, 0x8d, 0x17d, 0x8f,
	0x90, 0x2018, 0x2019, 0x201c, 0x201d, 0x2022, 0x2013, 0x2014, 0x2dc, 0x2122, 0x161, 0x203a, 0x153, 0x9d, 0x17e, 0x178,
}

// The UTF-8 of a windows-1252 body, one exact allocation of the caller's.
@(private)
from_1252 :: proc(body: []u8, allocator := context.allocator) -> ([]u8, Status) {
	rune_of :: proc(b: u8) -> rune {
		return WINDOWS_1252[b - 0x80] if b >= 0x80 && b < 0xa0 else rune(b)
	}
	size := 0
	for b in body {
		_, width := utf8.encode_rune(rune_of(b))
		size += width
	}
	out, err := make([]u8, size, allocator)
	if err != nil {return nil, .Memory}
	n := 0
	for b in body {
		buf, width := utf8.encode_rune(rune_of(b))
		n += copy(out[n:], buf[:width])
	}
	return out, .Ok
}

// The value of name="..." or name=... in tag, any case.
@(private)
value_after :: proc(tag, name: string) -> (string, bool) {
	for i := 0; i + len(name) <= len(tag); i += 1 {
		if !strings.equal_fold(tag[i:i + len(name)], name) {continue}
		if i > 0 && !is_space(tag[i - 1]) && tag[i - 1] != ';' && tag[i - 1] != '"' && tag[i - 1] != '\'' && tag[i - 1] != '/' {continue}
		j := i + len(name)
		for j < len(tag) && is_space(tag[j]) {j += 1}
		if j >= len(tag) || tag[j] != '=' {continue}
		j += 1
		for j < len(tag) && is_space(tag[j]) {j += 1}
		if j >= len(tag) {return "", false}
		if tag[j] == '"' || tag[j] == '\'' {
			end := strings.index_byte(tag[j + 1:], tag[j])
			if end < 0 {return "", false}
			return tag[j + 1:j + 1 + end], true
		}
		end := j
		for end < len(tag) && !is_space(tag[end]) && tag[end] != ';' && tag[end] != '>' && tag[end] != '/' && tag[end] != '"' && tag[end] != '\'' {end += 1}
		return tag[j:end], true
	}
	return "", false
}

// The label of a meta element in the first 4,096 bytes. Comments are skipped.
@(private)
meta_charset :: proc(body: string) -> (string, bool) {
	s := body[:min(len(body), 4096)]
	for i := 0; i < len(s); {
		if s[i] != '<' {
			i += 1
			continue
		}
		if strings.has_prefix(s[i:], "<!--") {
			end := strings.index(s[i + 2:], "-->")
			if end < 0 {break}
			i += 2 + end + 3
			continue
		}
		end := strings.index_byte(s[i:], '>')
		if end < 0 {break}
		tag := s[i:i + end]
		i += end + 1
		if len(tag) < 6 || !strings.equal_fold(tag[1:5], "meta") || !is_space(tag[5]) && tag[5] != '/' {continue}
		if v, ok := value_after(tag, "charset"); ok {return v, true}
	}
	return "", false
}

@(private)
xml_charset :: proc(body: string) -> (string, bool) {
	if !strings.has_prefix(body, "<?xml") {return "", false}
	s := body[:min(len(body), 4096)]
	end := strings.index(s, "?>")
	if end < 0 {return "", false}
	return value_after(s[:end], "encoding")
}

@(private)
media_of :: proc(content_type: string, allocator := context.allocator) -> string {
	m := content_type
	if at := strings.index_byte(m, ';'); at >= 0 {m = m[:at]}
	return strings.to_lower(strings.trim(m, " \t"), allocator)
}

// The first matching source wins: byte order mark, header, meta or XML
// declaration, then UTF-8 if valid, else windows-1252. The text is cleaned.
decode_body :: proc(body: []u8, content_type: string, allocator := context.allocator) -> (text, charset, source: string, st: Status) {
	data := body
	chosen: Charset
	switch {
	case len(data) >= 3 && data[0] == 0xef && data[1] == 0xbb && data[2] == 0xbf:
		data, chosen, source = data[3:], {"", "utf-8", ""}, "bom"
	case len(data) >= 2 && data[0] == 0xff && data[1] == 0xfe:
		data, chosen, source = data[2:], {"", "utf-16le", "UTF-16LE"}, "bom"
	case len(data) >= 2 && data[0] == 0xfe && data[1] == 0xff:
		data, chosen, source = data[2:], {"", "utf-16be", "UTF-16BE"}, "bom"
	}
	if source == "" {
		header: string
		rest := content_type
		for {
			at := strings.index_byte(rest, ';')
			if at < 0 {break}
			rest = rest[at + 1:]
			part := rest
			if end := strings.index_byte(part, ';'); end >= 0 {part = part[:end]}
			if v, ok := value_after(part, "charset"); ok {
				header = v
				break
			}
		}
		when MUTANT == "header_ignored" {
			header = ""
		}
		if c, ok := charset_of(header); ok {chosen, source = c, "header"}
	}
	if source == "" {
		s := string(data)
		label: string
		found: bool
		if label, found = xml_charset(s); !found {
			media := media_of(content_type, context.temp_allocator)
			if media == "" || media == "text/html" || media == "application/xhtml+xml" {label, found = meta_charset(s)}
		}
		if found {
			if strings.equal_fold(label, "utf-16") || strings.equal_fold(label, "utf-16le") || strings.equal_fold(label, "utf-16be") {label = "utf-8"}
			if c, ok := charset_of(label); ok {chosen, source = c, "meta"}
		}
	}
	if source == "" {
		source = "default"
		chosen = utf8.valid_string(string(data)) ? {"", "utf-8", ""} : {"", "windows-1252", ""}
	}

	// The owners of the decoded form live until it is cleaned; UTF-8 borrows body.
	wide: []u8
	converted: [dynamic]u8
	defer delete(wide)
	defer delete(converted)
	decoded := string(data)
	switch {
	case chosen.iconv != "":
		converted, st = from_iconv(data, chosen.iconv, context.allocator)
		decoded = string(converted[:])
	case chosen.name == "windows-1252":
		wide, st = from_1252(data, context.allocator)
		decoded = string(wide)
	case:
		st = .Ok
	}
	if st != .Ok {return "", "", "", st}
	cleaned, cleaned_st := clean_text(decoded, allocator)
	if cleaned_st != .Ok {return "", "", "", cleaned_st}
	return cleaned, chosen.name, source, .Ok
}
