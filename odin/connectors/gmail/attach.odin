package gmail

// Nested MIME parts of one message and the bounded decode of one attachment.
// Everything here is pure. Responses are untrusted. Only the selected fields
// survive, filenames are data and nothing touches a file. A part is planned
// before any download. Known oversized, PDF, binary and id-less parts never
// leave the provider.

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import secret "../secret"

MAX_DETAIL :: MAX_LIST_BODY
MAX_PART_DEPTH :: 6
MAX_PARTS :: 200 // visited parts per message
MAX_PAGE_ATTACHMENTS :: 2000
MAX_PART_ID :: 32
MAX_FILENAME :: 255
MAX_MIME :: 127
MAX_CATEGORY :: 32 // classify_text names are shorter
ENVELOPE_SLACK :: 256

Part_Status :: enum u8 {
	Extracted,
	Metadata_Only,
	Skipped_No_Download,
	Skipped_Too_Large,
	Skipped_Missing_Gemini_Key,
}

part_status_name :: proc(s: Part_Status) -> string {
	switch s {
	case .Extracted:
		return "extracted"
	case .Metadata_Only:
		return "metadata_only"
	case .Skipped_No_Download:
		return "skipped_no_download"
	case .Skipped_Too_Large:
		return "skipped_too_large"
	case .Skipped_Missing_Gemini_Key:
		return "skipped_missing_gemini_key"
	}
	return "metadata_only"
}

part_status_parse :: proc(name: string) -> (s: Part_Status, ok: bool) {
	for v in Part_Status {
		if part_status_name(v) == name {return v, true}
	}
	return .Metadata_Only, false
}

// One projected attachment under its owning message. key is the provider
// attachment id, or "p." and the part id when the part has none. The dot is
// not a valid id byte, so the two forms cannot collide.
Attachment :: struct {
	message:  string,
	key:      string,
	part:     string,
	filename: string,
	mime:     string,
	size:     int,
	status:   Part_Status,
	category: string,
	summary:  string,
}

// One part as read from a message detail response.
Part :: struct {
	part:     string,
	key:      string,
	filename: string,
	mime:     string,
	size:     int,
	has_id:   bool,
}

@(private)
PART_FIELDS :: "partId,filename,mimeType,body(attachmentId,size)"

// The query of a detail read, percent encoded at compile time. The mask names the
// part fields down to the nesting limit and never selects inline data, headers or
// addresses. One level further it asks only whether children exist, so that
// deeper nesting is refused as Limit instead of looking complete.
#assert(MAX_PART_DEPTH == 6) // DETAIL_QUERY opens exactly this many levels
@(private)
PART_QUERY :: "partId%2Cfilename%2CmimeType%2Cbody%28attachmentId%2Csize%29"
@(private)
LEVEL_QUERY :: "%2Cparts%28" + PART_QUERY
@(private)
DETAIL_QUERY :: "?format=full&fields=id%2CthreadId%2Csnippet%2Cpayload%28" + PART_QUERY +
	LEVEL_QUERY + LEVEL_QUERY + LEVEL_QUERY + LEVEL_QUERY + LEVEL_QUERY + LEVEL_QUERY
@(private)
CHILD_MARKER :: "%2Cparts%28partId%29"
// Closes payload and the six levels.
@(private)
DETAIL_CLOSE :: "%29%29%29%29%29%29%29"

// Detail target for collection. st is Bad_Response for an id that may not enter
// a path and Storage without memory; target is then empty.
detail_target :: proc(id: string, allocator: mem.Allocator) -> (target: string, st: Status) {
	if !valid_id(id) {return "", .Bad_Response}
	marker := CHILD_MARKER
	when MUTANT == "depth_masked" {
		if id == "depth7" {marker = ""}
	}
	made, err := strings.concatenate({API_PREFIX, "messages/", id, DETAIL_QUERY, marker, DETAIL_CLOSE}, allocator)
	if err != nil {return "", .Storage}
	return made, .Ok
}

// Largest envelope the stated size can legitimately need.
envelope_cap :: proc(size: int) -> int {
	return min((size + 2) / 3 * 4 + ENVELOPE_SLACK, MAX_ENVELOPE)
}

@(private)
valid_part_id :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > MAX_PART_ID || s[0] == '.' || s[len(s) - 1] == '.' {return false}
	prev_dot := false
	for c in transmute([]u8)s {
		if c == '.' {
			if prev_dot {return false}
			prev_dot = true
		} else if c >= '0' && c <= '9' {
			prev_dot = false
		} else {
			return false
		}
	}
	return true
}

part_destroy :: proc(p: ^Part, allocator: mem.Allocator) {
	delete(p.part, allocator)
	delete(p.key, allocator)
	delete(p.filename, allocator)
	delete(p.mime, allocator)
	p^ = {}
}

parts_destroy :: proc(parts: ^[dynamic]Part, allocator: mem.Allocator) {
	for &p in parts {part_destroy(&p, allocator)}
	delete(parts^)
	parts^ = nil
}

// project_detail reads one message detail response. It returns the message
// fields and the unique attachment-bearing parts in bytewise part id order.
// A repeated attachment id keeps the lowest part id. A repeat with another size
// is an inconsistent identity. Results are copies owned by the allocator.
project_detail :: proc(body: []u8, want_id: string, allocator: mem.Allocator) -> (m: Message, parts: [dynamic]Part, st: Status) {
	if len(body) > MAX_DETAIL {return {}, nil, .Limit}
	tmp := context.temp_allocator
	value, o, ok := parse_object(body, MAX_DETAIL, tmp)
	if !ok {return {}, nil, .Bad_Response}
	defer json.destroy_value(value, tmp)
	m, st = message_fields(o, want_id, allocator)
	if st != .Ok {return {}, nil, st}
	made, merr := make([dynamic]Part, 0, 0, allocator)
	if merr != nil {
		message_destroy(&m, allocator)
		return {}, nil, .Storage
	}
	parts = made
	if pst := collect_parts(o, &parts, allocator); pst != .Ok {
		parts_destroy(&parts, allocator)
		message_destroy(&m, allocator)
		return {}, nil, pst
	}
	if dst := unique_parts(&parts, allocator); dst != .Ok {
		parts_destroy(&parts, allocator)
		message_destroy(&m, allocator)
		return {}, nil, dst
	}
	return m, parts, .Ok
}

@(private)
Pending :: struct {
	o:     json.Object,
	depth: int,
}

// Depth first walk with a fixed stack. Part count and depth are bounded before
// anything is pushed.
@(private)
collect_parts :: proc(o: json.Object, list: ^[dynamic]Part, allocator: mem.Allocator) -> Status {
	root, has := o["payload"]
	if !has {return .Ok}
	po, is_obj := root.(json.Object)
	if !is_obj {return .Bad_Response}
	stack: [MAX_PARTS]Pending
	stack[0] = Pending{po, 0}
	n := 1
	visited := 0
	for n > 0 {
		n -= 1
		cur := stack[n]
		visited += 1
		if visited > MAX_PARTS {return .Limit}
		if st := read_part(cur.o, cur.depth == 0, list, allocator); st != .Ok {return st}
		v, has_parts := cur.o["parts"]
		if !has_parts {continue}
		arr, is_arr := v.(json.Array)
		if !is_arr {return .Bad_Response}
		if len(arr) == 0 {continue}
		if cur.depth >= MAX_PART_DEPTH || n + len(arr) > MAX_PARTS {return .Limit}
		for child in arr {
			co, child_obj := child.(json.Object)
			if !child_obj {return .Bad_Response}
			stack[n] = Pending{co, cur.depth + 1}
			n += 1
		}
	}
	return .Ok
}

// A file name up to the first NUL and at most MAX_FILENAME bytes, cut between
// code points. It borrows from s and never allocates.
@(private)
clean_name :: proc(s: string) -> string {
	name := s
	if at := strings.index_byte(name, 0); at >= 0 {name = name[:at]}
	if len(name) > MAX_FILENAME {
		n := MAX_FILENAME
		for n > 0 && (name[n] & 0xc0) == 0x80 {n -= 1}
		name = name[:n]
	}
	return name
}

// read_part keeps a part only when it names a file or an attachment id. Body
// parts without either are not attachments and are dropped. The root part of a
// mail that consists of one file has no part id.
@(private)
read_part :: proc(o: json.Object, root: bool, list: ^[dynamic]Part, allocator: mem.Allocator) -> Status {
	filename := ""
	if v, has := o["filename"]; has {
		s, is_str := v.(json.String)
		if !is_str || !utf8.valid_string(string(s)) {return .Bad_Response}
		filename = clean_name(string(s))
	}
	att_id := ""
	size := 0
	if bv, has := o["body"]; has {
		bo, is_obj := bv.(json.Object)
		if !is_obj {return .Bad_Response}
		if iv, has_id := bo["attachmentId"]; has_id {
			s, is_str := iv.(json.String)
			if !is_str || !valid_attachment_id(string(s)) {return .Bad_Response}
			att_id = string(s)
		}
		if _, has_size := bo["size"]; has_size {
			n, ok := int_field(bo, "size", MAX_COUNT)
			if !ok {return .Bad_Response}
			size = n
		}
	}
	if len(filename) == 0 && len(att_id) == 0 {return .Ok}
	part_id, found_part, ok_part := optional_string(o, "partId")
	if !ok_part {return .Bad_Response}
	if !(root && part_id == "") {
		if !found_part || !valid_part_id(part_id) {return .Bad_Response}
	}
	mime := ""
	if v, has := o["mimeType"]; has {
		s, is_str := v.(json.String)
		if !is_str {return .Bad_Response}
		// An odd type is dropped, so the part is recorded and not downloaded.
		if len(s) <= MAX_MIME && secret.visible(string(s)) {mime = string(s)}
	}
	for p in list {
		if p.part == part_id {return .Bad_Response}
	}
	// Build every owned copy first. A failed copy releases the earlier ones.
	np := Part {
		size   = size,
		has_id = len(att_id) > 0,
	}
	appended := false
	defer if !appended {part_destroy(&np, allocator)}
	ok_c: bool
	if np.part, ok_c = clone_checked(part_id, allocator); !ok_c {return .Storage}
	if len(att_id) > 0 {
		if np.key, ok_c = clone_checked(att_id, allocator); !ok_c {return .Storage}
	} else {
		k, kerr := strings.concatenate({"p.", part_id}, allocator)
		if kerr != nil {return .Storage}
		np.key = k
	}
	if np.filename, ok_c = clone_checked(filename, allocator); !ok_c {return .Storage}
	if len(mime) > 0 {
		lm, lerr := strings.to_lower(mime, allocator)
		if lerr != nil {return .Storage}
		np.mime = lm
	}
	if _, aerr := append(list, np); aerr != nil {return .Storage}
	appended = true
	return .Ok
}

// Sort by part id bytewise so the kept part never depends on arrival order,
// then drop repeats of one key.
@(private)
unique_parts :: proc(parts: ^[dynamic]Part, allocator: mem.Allocator) -> Status {
	for i in 1 ..< len(parts) {
		x := parts[i]
		j := i
		for j > 0 && x.part < parts[j - 1].part {
			parts[j] = parts[j - 1]
			j -= 1
		}
		parts[j] = x
	}
	// Validate first without changing ownership. The first part of a key is the
	// one kept.
	for i in 1 ..< len(parts) {
		for k in 0 ..< i {
			if parts[k].key == parts[i].key {
				if parts[k].size != parts[i].size {return .Bad_Response}
				break
			}
		}
	}
	w := 0
	for i in 0 ..< len(parts) {
		dup := false
		for k in 0 ..< w {
			if parts[k].key == parts[i].key {
				dup = true
				break
			}
		}
		if dup {
			part_destroy(&parts[i], allocator)
			continue
		}
		parts[w] = parts[i]
		w += 1
	}
	resize(parts, w)
	return .Ok
}

// plan_part decides before any download. download is true only for a text part
// with an id whose stated size fits the inspection cap. Configuration is never
// probed for a PDF.
plan_part :: proc(p: Part) -> (status: Part_Status, download: bool) {
	if !p.has_id {return .Skipped_No_Download, false}
	if p.size > MAX_ATTACHMENT {return .Skipped_Too_Large, false}
	if p.mime == "application/pdf" {return .Skipped_Missing_Gemini_Key, false}
	if strings.has_prefix(p.mime, "text/") {return .Extracted, true}
	return .Metadata_Only, false
}

// attachment_of builds the projection of a part that was not downloaded.
attachment_of :: proc(message: string, p: Part, status: Part_Status) -> Attachment {
	return Attachment{message = message, key = p.key, part = p.part, filename = p.filename, mime = p.mime, size = p.size, status = status}
}

// attachment_extract builds the projection of a decoded text part. Preview and
// category come from the bounded prefix only. ok is false when a copy had no
// memory, so a cut preview is never taken for the whole one. The preview is in
// allocator; the whole text that decides the category is in full and its
// lowercase copy in lower.
attachment_extract :: proc(message: string, p: Part, prefix: []u8, allocator: mem.Allocator, full := context.temp_allocator, lower := context.temp_allocator) -> (a: Attachment, ok: bool) #optional_ok {
	a = attachment_of(message, p, .Extracted)
	a.summary = text_normalize(prefix, MAX_SUMMARY_SCALARS, allocator) or_return
	text := text_normalize(prefix, MAX_TEXT_PREFIX, full) or_return
	a.category = classify_text(text, lower) or_return
	return a, true
}

@(private)
ws_skip :: proc(b: []u8, i: ^int) {
	for i^ < len(b) && (b[i^] == ' ' || b[i^] == '\t' || b[i^] == '\n' || b[i^] == '\r') {i^ += 1}
}

// Plain string with no escapes. The scan stops at the closing quote.
@(private)
plain_string :: proc(b: []u8, i: ^int) -> (s: string, ok: bool) {
	if i^ >= len(b) || b[i^] != '"' {return "", false}
	i^ += 1
	start := i^
	for i^ < len(b) && b[i^] != '"' {
		if b[i^] == '\\' || b[i^] < 0x20 {return "", false}
		i^ += 1
	}
	if i^ >= len(b) {return "", false}
	s = transmute(string)b[start:i^]
	i^ += 1
	return s, true
}

// The data string. Some services write the padding "=" as a unicode escape.
// s is what stands before the padding and borrows from b; pad counts the "="
// after it, literal and escaped alike in either order. Nothing may follow the
// padding, and every other escape is refused.
@(private)
data_string :: proc(b: []u8, i: ^int) -> (s: string, pad: int, ok: bool) {
	if i^ >= len(b) || b[i^] != '"' {return "", 0, false}
	i^ += 1
	start := i^
	for i^ < len(b) && b[i^] != '"' && b[i^] != '\\' && b[i^] != '=' {
		if b[i^] < 0x20 {return "", 0, false}
		i^ += 1
	}
	end := i^
	for i^ < len(b) && pad <= 2 {
		if b[i^] == '=' {
			i^ += 1
		} else if len(b) - i^ >= 6 && (string(b[i^:i^ + 6]) == "\\u003d" || string(b[i^:i^ + 6]) == "\\u003D") {
			i^ += 6
		} else {
			break
		}
		pad += 1
	}
	if pad > 2 || i^ >= len(b) || b[i^] != '"' {return "", 0, false}
	s = transmute(string)b[start:end]
	i^ += 1
	return s, pad, true
}

// scan_envelope reads the two selected fields without building a value tree,
// so the encoded data is never copied. Unknown or repeated keys are refused. A
// missing field means an empty attachment. data and pad are of data_string.
@(private)
scan_envelope :: proc(b: []u8) -> (size: int, data: string, pad: int, ok: bool) {
	i := 0
	ws_skip(b, &i)
	if i >= len(b) || b[i] != '{' {return 0, "", 0, false}
	i += 1
	seen_size, seen_data := false, false
	ws_skip(b, &i)
	if i < len(b) && b[i] == '}' {
		i += 1
	} else {
		for {
			ws_skip(b, &i)
			key, kok := plain_string(b, &i)
			if !kok {return 0, "", 0, false}
			ws_skip(b, &i)
			if i >= len(b) || b[i] != ':' {return 0, "", 0, false}
			i += 1
			ws_skip(b, &i)
			switch key {
			case "size":
				if seen_size {return 0, "", 0, false}
				seen_size = true
				start := i
				for i < len(b) && b[i] >= '0' && b[i] <= '9' {
					size = size * 10 + int(b[i] - '0')
					i += 1
					if i - start > 10 {return 0, "", 0, false}
				}
				if i == start || (b[start] == '0' && i - start > 1) || size > MAX_COUNT {return 0, "", 0, false}
			case "data":
				if seen_data {return 0, "", 0, false}
				seen_data = true
				s, p, sok := data_string(b, &i)
				if !sok {return 0, "", 0, false}
				data, pad = s, p
			case:
				return 0, "", 0, false
			}
			ws_skip(b, &i)
			if i < len(b) && b[i] == ',' {
				i += 1
				continue
			}
			if i < len(b) && b[i] == '}' {
				i += 1
				break
			}
			return 0, "", 0, false
		}
	}
	ws_skip(b, &i)
	return size, data, pad, i == len(b)
}

@(private)
b64_value :: proc(c: u8) -> u32 {
	switch {
	case c >= 'A' && c <= 'Z':
		return u32(c - 'A')
	case c >= 'a' && c <= 'z':
		return u32(c - 'a') + 26
	case c >= '0' && c <= '9':
		return u32(c - '0') + 52
	case c == '-':
		return 62
	}
	return 63
}

// decode_envelope streams the base64url data of one attachment envelope. The
// decoded bytes are counted as they appear and only the first keep bytes are
// kept, so a collection never holds a full part. The stated size from the
// message detail (want_size, -1 when there is none), the size in the envelope
// and the decoded count must all agree and stay under the inspection cap. Any
// excess or shortfall fails the whole part. The caller owns prefix.
decode_envelope :: proc(body: []u8, want_size: int, allocator: mem.Allocator, keep_limit := MAX_TEXT_PREFIX) -> (prefix: []u8, st: Status) {
	if len(body) > MAX_ENVELOPE {return nil, .Limit}
	size, data, pad, ok := scan_envelope(body)
	if !ok {return nil, .Bad_Response}
	if size > MAX_ATTACHMENT || want_size > MAX_ATTACHMENT {return nil, .Limit}
	if want_size >= 0 && size != want_size {return nil, .Bad_Response}
	declared, ok_b64 := base64url_length(data, pad)
	if !ok_b64 || declared != size {return nil, .Bad_Response}
	// The capacity is exactly the final length, so buf[:] frees it in full.
	keep := min(size, keep_limit)
	buf, berr := make([dynamic]u8, 0, keep, allocator)
	if berr != nil {return nil, .Storage}
	total := 0
	acc: u32
	bits: uint
	for c in transmute([]u8)data {
		acc = (acc << 6) | b64_value(c)
		bits += 6
		if bits >= 8 {
			bits -= 8
			value := u8((acc >> bits) & 0xff)
			acc &= (u32(1) << bits) - 1
			total += 1
			if total > size {
				delete(buf)
				return nil, .Limit
			}
			if len(buf) < keep {append(&buf, value)}
		}
	}
	if total != size {
		delete(buf)
		return nil, .Bad_Response
	}
	return buf[:], .Ok
}
