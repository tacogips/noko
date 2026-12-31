// A resumable upload to Drive (noko-gdocs-write.md, section 5): the step after
// each answer, the two headers of an answer, and the loop over the parts.
package connector_googledocs

import "core:mem"
import "core:strings"
import transport "../transport"

@(private)
CHUNK :: u64(4 * 1024 * 1024)
when MUTANT == "stall_more" {
	@(private)
	MAX_STALLS :: 4
} else {
	@(private)
	MAX_STALLS :: 3
}
@(private)
MAX_PARTS :: 256

// What Google has of a file that is being uploaded. Public for
// tests/google_docs/vectors, which compares upload_next with the Lean model.
Upload :: struct {
	offset, total: u64, // Google has the bytes before offset
	stalls:        int, // answers in a row that brought no new byte
	parts:         int, // answered parts
}

Upload_Step :: enum u8 {
	Invalid,
	Again,
	Done,
	Unknown,
}

// The step after the answer to the part u.offset ..< end. complete says a 2xx,
// otherwise Google has acked bytes. Needs offset < end <= total.
upload_next :: proc "contextless" (u: Upload, end: u64, complete: bool, acked: u64) -> (Upload, Upload_Step) {
	if complete {
		done := end == u.total
		when MUTANT == "early_done" {
			done = true
		}
		return u, done ? .Done : .Unknown
	}
	if acked < u.offset || acked > end {return u, .Invalid}
	if acked == u.total {return u, .Unknown}
	next := u
	next.parts += 1
	next.stalls = acked == u.offset ? u.stalls + 1 : 0
	next.offset = acked
	if next.stalls > MAX_STALLS || next.parts >= MAX_PARTS {return u, .Invalid}
	return next, .Again
}

// The number of bytes that "bytes=0-LAST" reports; none without the header.
@(private)
acked_bytes :: proc(value: string, count: int) -> (u64, bool) {
	if count == 0 {return 0, true}
	PREFIX :: "bytes=0-"
	if count > 1 || !strings.has_prefix(value, PREFIX) {return 0, false}
	last, ok := parse_number(value[len(PREFIX):])
	if !ok || last == max(u64) {return 0, false}
	return last + 1, true
}

// The host of a session address, which must be one of Google's two upload hosts.
// A "/" must follow it, so a port or a user name is refused.
@(private)
session_host :: proc(url: string) -> (string, bool) {
	if len(url) > URL_LIMIT {return "", false}
	for i in 0 ..< len(url) {
		if url[i] <= ' ' || url[i] > '~' || url[i] == '#' || url[i] == '\\' {return "", false}
	}
	if strings.has_prefix(url, "https://" + DRIVE_HOST + "/") {return DRIVE_HOST, true}
	if strings.has_prefix(url, "https://" + UPLOAD_HOST + "/") {return UPLOAD_HOST, true}
	return "", false
}

// The session addresses of an upload. Each is a private capability, so all of
// them are kept to check the answer and are wiped on release. An address is at
// most URL_LIMIT bytes, and upload_next allows fewer than MAX_PARTS moves.
@(private)
Address :: struct {
	url:   string, // the current one; borrows history
	host:  string, // a constant
	known: [dynamic]string, // owned copies, in the order they were given
}

// Makes a copy of url the current address; the old one stays on failure.
@(private)
address_set :: proc(a: ^Address, url, host: string) -> bool {
	if url == a.url {
		a.host = host
		return true
	}
	made, err := strings.clone(url)
	if err != nil {return false}
	if _, aerr := append(&a.known, made); aerr != nil {
		address_wipe(made)
		return false
	}
	a.url, a.host = made, host
	return true
}

@(private)
address_wipe :: proc(url: string) {
	mem.zero_explicit(raw_data(url), len(url))
	delete(url)
}

@(private)
address_destroy :: proc(a: ^Address) {
	for url in a.known {address_wipe(url)}
	delete(a.known)
	a^ = {}
}

// Opens the session: the metadata goes out, the address comes back. No file
// exists before the last byte.
@(private)
start_upload :: proc(s: ^Session, url: string, metadata: []u8, total: u64, a: ^Address) -> Outcome {
	sent, o := fetch(s, {kind = .Start, url = url, host = DRIVE_HOST, body = metadata, total = total})
	if o.status != .Ok {return o}
	defer transport.response_destroy(&sent.response)
	location, count := transport.header_counted(&sent.response, "Location")
	host, ok := session_host(location)
	if count != 1 || !ok {return {status = .Response_Invalid}}
	if !address_set(a, location, host) {return {status = .Memory}}
	return {status = .Ok}
}

// Sends the file in parts, each from the last byte that Google reported.
@(private)
run_upload :: proc(s: ^Session, url: string, metadata, data: []u8, out: ^strings.Builder) -> Outcome {
	total := u64(len(data))
	address: Address
	defer address_destroy(&address)
	if o := start_upload(s, url, metadata, total, &address); o.status != .Ok {return o}
	u := Upload{total = total}
	// upload_next allows at most MAX_PARTS answers, so the loop ends.
	for {
		end := min(u.offset + CHUNK, total)
		sent, o := fetch(
			s,
			{
				kind = end == total ? .Last : .Part,
				url = address.url,
				host = address.host,
				body = data[int(u.offset):int(end)],
				from = u.offset,
				total = total,
			},
		)
		if o.status != .Ok {return o}
		defer transport.response_destroy(&sent.response)
		complete := sent.status != 308
		acked: u64
		location: string // lifetime: sent.response, destroyed at the end of this turn
		host: string
		bad_location := false
		if !complete {
			range, ranges := transport.header_counted(&sent.response, "Range")
			got, ok := acked_bytes(range, ranges)
			if !ok {
				if s.saved != nil && end == total {return {status = .Outcome_Unknown, effect = .Unknown}}
				return {status = .Response_Invalid}
			}
			acked = got
			moved, count := transport.header_counted(&sent.response, "Location")
			if count > 0 {
				name, valid := session_host(moved)
				bad_location = count != 1 || !valid
				if !bad_location {location, host = moved, name}
			}
		}
		next, step := upload_next(u, end, complete, acked)
		switch step {
		case .Again:
			if bad_location || s.saved != nil && location != "" && location != address.url {
				if s.saved != nil && end == total {return {status = .Outcome_Unknown, effect = .Unknown}}
				return {status = .Response_Invalid}
			}
			u = next
			if location != "" && !address_set(&address, location, host) {return {status = .Memory}}
		case .Done:
			return finish_change(s, &sent, out, address.known[:])
		case .Unknown:
			return {status = .Outcome_Unknown, effect = .Unknown}
		case .Invalid:
			if s.saved != nil && end == total {return {status = .Outcome_Unknown, effect = .Unknown}}
			return {status = .Response_Invalid}
		}
	}
}
