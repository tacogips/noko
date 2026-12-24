#+build darwin
package modelfetch

// `model/list` of a `codex app-server` child over stdio. The child gets a fixed
// argument vector, five environment entries and a new empty working directory.

import "core:mem"
import "core:os"
import "core:strings"
import "core:time"
import process "../../vendor/miko/process"
import mc "../modelconfig"

@(private) CODEX_PAGES :: 8
@(private) CODEX_LINE_CAP :: 1024 * 1024
@(private) CODEX_TOTAL_CAP :: 4 * 1024 * 1024
@(private) CODEX_LIMIT :: 30 * time.Second / TIME_DIVISOR
@(private) CODEX_STOP_MS :: 2000

@(private)
Session :: struct {
	child:  process.Child,
	start:  time.Tick,
	cancel: proc() -> bool,
	buf:    [dynamic]u8,
	read:   int, // bytes consumed from buf
	total:  int,
}

@(private)
session_check :: proc(s: ^Session) -> Reason {
	if s.cancel != nil && s.cancel() {
		return .Cancelled
	}
	if time.tick_since(s.start) > CODEX_LIMIT {
		return .Timeout
	}
	return .None
}

@(private)
send :: proc(s: ^Session, line: string) -> Reason {
	rest := transmute([]u8)line
	for len(rest) > 0 {
		if why := session_check(s); why != .None {
			return why
		}
		n, status, _ := process.write_some(&s.child, rest)
		#partial switch status {
		case .Progress:
			rest = rest[n:]
		case .Would_Block, .Interrupted:
			_ = process.wait_ready(&s.child, true, false, 20)
		case:
			return .Child
		}
	}
	return .None
}

// The next complete line, borrowed until the following call.
@(private)
receive :: proc(s: ^Session) -> (line: []u8, why: Reason) {
	for {
		pending := s.buf[s.read:]
		for b, i in pending {
			if b == '\n' {
				if i > CODEX_LINE_CAP {
					return nil, .Too_Large
				}
				s.read += i + 1
				return pending[:i], .None
			}
		}
		if len(pending) > CODEX_LINE_CAP {
			return nil, .Too_Large
		}
		if why = session_check(s); why != .None {
			return nil, why
		}
		if s.read > 0 {
			remove_range(&s.buf, 0, s.read)
			s.read = 0
		}
		chunk: [16 * 1024]u8
		n, status, _ := process.read_some(&s.child, chunk[:])
		#partial switch status {
		case .Progress:
			s.total += n
			if s.total > CODEX_TOTAL_CAP {
				return nil, .Too_Large
			}
			if _, err := append(&s.buf, ..chunk[:n]); err != nil {
				return nil, .Memory
			}
		case .Would_Block, .Interrupted:
			_ = process.wait_ready(&s.child, false, true, 20)
		case:
			return nil, .Child
		}
	}
}

// The `result` of the answer to request `id`. Notifications are ignored and a
// request from the server ends the fetch.
@(private)
answer :: proc(s: ^Session, id: string) -> (result: []u8, why: Reason) {
	for {
		line := receive(s) or_return
		scan := Scanner{data = line}
		if peek_kind(&scan) != .Object || !enter(&scan, '{') {
			return nil, .Malformed
		}
		first := true
		got_id, got_method, got_result, got_error := false, false, false, false
		got: string
		start, end := 0, 0
		key: [64]u8
		for {
			k, more := next_member(&scan, &first, key[:])
			if !more {
				break
			}
			skip_space(&scan)
			from := scan.pos
			switch k {
			case "id":
				once(&scan, &got_id)
				skip_value(&scan)
				got = string(line[from:scan.pos])
			case "method":
				once(&scan, &got_method)
				skip_value(&scan)
			case "result":
				once(&scan, &got_result)
				skip_value(&scan)
				start, end = from, scan.pos
			case "error":
				once(&scan, &got_error)
				skip_value(&scan)
			case:
				skip_value(&scan)
			}
			if scan.bad {
				return nil, .Malformed
			}
		}
		if !at_end(&scan) {
			return nil, .Malformed
		}
		if got_method {
			if got_id {
				return nil, .Child
			}
			continue
		}
		if !got_id || got != id {
			return nil, .Malformed
		}
		if got_error {
			return nil, .Child
		}
		if !got_result {
			return nil, .Malformed
		}
		return line[start:end], .None
	}
}

// A JSON string literal of a cursor the server sent.
@(private)
quoted :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		ch := s[i]
		switch {
		case ch == '"' || ch == '\\':
			strings.write_byte(b, '\\')
			strings.write_byte(b, ch)
		case ch < 0x20:
			hex := "0123456789abcdef"
			strings.write_string(b, `\u00`)
			strings.write_byte(b, hex[ch >> 4])
			strings.write_byte(b, hex[ch & 15])
		case:
			strings.write_byte(b, ch)
		}
	}
	strings.write_byte(b, '"')
}

@(private)
converse :: proc(s: ^Session, a: mem.Allocator) -> (listing: mc.Listing, why: Reason) {
	send(s, `{"id":1,"method":"initialize","params":{"clientInfo":{"name":"noko","title":"Noko","version":"1"}}}` + "\n") or_return
	_ = answer(s, "1") or_return
	send(s, `{"method":"initialized"}` + "\n") or_return

	names := names_make(a)
	defaults := 0
	declared, cursor: string
	for index in 0 ..< CODEX_PAGES {
		ids := "23456789"
		id := ids[index:index + 1]
		b := strings.builder_make(a)
		defer strings.builder_destroy(&b)
		strings.write_string(&b, `{"id":`)
		strings.write_string(&b, id)
		strings.write_string(&b, `,"method":"model/list","params":{"limit":200,"includeHidden":false`)
		if cursor != "" {
			strings.write_string(&b, `,"cursor":`)
			quoted(&b, cursor)
		}
		strings.write_string(&b, "}}\n")
		send(s, strings.to_string(b)) or_return
		result := answer(s, id) or_return

		page: Codex_Page
		scan := Scanner{data = result}
		decode_codex_result(&scan, &names, &page, a)
		if !at_end(&scan) {
			return {}, .Malformed
		}
		defaults += page.defaults
		if defaults > 1 {
			return {}, .Malformed
		}
		if page.defaults == 1 {
			declared = page.declared
		}
		if names.why != .None {
			return {}, names.why
		}
		cursor = page.cursor
		if cursor == "" {
			if len(names.list) == 0 {
				return {}, .Empty
			}
			return mc.Listing{source = .Codex_App_Server, declared = declared, models = names.list[:]}, .None
		}
	}
	return {}, .Partial
}

@(private)
clone_c :: proc(s: string, a: mem.Allocator) -> (cstring, bool) {
	out, err := strings.clone_to_cstring(s, a)
	return out, err == nil
}

@(private)
codex_fetch :: proc(r: Request, a: mem.Allocator) -> (mc.Listing, Reason) {
	if !process.abs_clean(r.executable) || len(r.executable) >= process.PATH_MAX_BYTES || r.home == "" {
		return {}, .Launch
	}
	exe, ok := clone_c(r.executable, a)
	if !ok {
		return {}, .Memory
	}
	defer delete(exe, a)
	if !process.is_regular_executable(exe) {
		return {}, .Launch
	}

	tmp := os.get_env_alloc("TMPDIR", a)
	defer delete(tmp, a)
	work, werr := os.make_directory_temp(tmp if tmp != "" else "/tmp", "noko-models-*", a)
	if werr != nil {
		return {}, .Launch
	}
	defer {
		os.remove_all(work)
		delete(work, a)
	}

	entries: [6]cstring
	count := 0
	defer for i in 0 ..< count {
		delete(entries[i], a)
	}
	add :: proc(entries: []cstring, count: ^int, name, value: string, a: mem.Allocator) -> bool {
		joined, err := strings.concatenate({name, "=", value}, a)
		if err != nil {
			return false
		}
		defer delete(joined, a)
		entry, ok := clone_c(joined, a)
		if ok {
			entries[count^] = entry
			count^ += 1
		}
		return ok
	}
	if !add(entries[:], &count, "HOME", r.home, a) ||
	   (r.codex_home != "" && !add(entries[:], &count, "CODEX_HOME", r.codex_home, a)) ||
	   !add(entries[:], &count, "TMPDIR", tmp if tmp != "" else "/tmp", a) ||
	   !add(entries[:], &count, "LANG", "en_US.UTF-8", a) ||
	   !add(entries[:], &count, "PATH", "/usr/bin:/bin", a) {
		return {}, .Memory
	}
	cwd, cwd_ok := clone_c(work, a)
	if !cwd_ok {
		return {}, .Memory
	}
	defer delete(cwd, a)

	argv := [3]cstring{exe, "app-server", nil}
	s := Session{start = time.tick_now(), cancel = r.cancel}
	s.buf.allocator = a
	defer delete(s.buf)
	spec := process.Launch_Spec{exe = exe, argv = raw_data(argv[:]), envp = raw_data(entries[:]), cwd = cwd}
	if res := process.launch(&s.child, spec); res.stage != .None {
		return {}, .Launch
	}

	listing, why := converse(&s, a)
	known := process.inspect_exit(&s.child).state
	stopped := process.shutdown(&s.child, known, {grace_ms = CODEX_STOP_MS, reap_ms = CODEX_STOP_MS}, {})
	if stopped.lost {
		return {}, .Child
	}
	if why != .None {
		return {}, why
	}
	listing.at = r.now
	return listing, .None
}
