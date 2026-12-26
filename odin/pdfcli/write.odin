package pdfcli

// The effect shell of the write commands (design section 9). Parsing is pure
// and runs before any I/O. The rewriting is done by odin/pdfwrite; this file
// reads the inputs, stages the outputs in a private name, publishes them with
// one exclusive rename and writes one JSON line. An input is never modified
// and an existing path is never replaced.

import "core:crypto"
import "core:mem"
import "../pdfinspect"
import "../pdfwrite"

Secret_Status :: enum u8 {
	Ok,
	Open_Failed,
	Not_Regular,
	Too_Large,
	Read_Failed,
}

// Everything effectful, replaceable in package tests.
Write_Host :: struct {
	base:     Host, // snapshot and write only
	fs:       pdfinspect.Fs, // stat, create, mkdir, write, close, rename_excl, unlink, rmdir, exists
	open_dir: proc(ctx: rawptr, path: string) -> (fd: i32, err: pdfinspect.Fs_Err),
	sync:     proc(ctx: rawptr, fd: i32) -> pdfinspect.Fs_Err,
	secret:   proc(ctx: rawptr, path: string, dst: []u8) -> (n: int, st: Secret_Status),
	agree:    proc(ctx: rawptr, bytes: []u8, pages: int, encrypted: bool) -> bool,
	random:   proc(ctx: rawptr, dst: []u8),
}

@(private)
SECRET_MAX :: 4096

@(private)
STAGE_TRIES :: 8

// The exit code and the fixed words of a failed step; code 0 is success.
@(private)
Write_Fault :: struct {
	code:        int,
	msg, detail: string,
	residue:     bool,
}

@(private)
write_fault :: proc "contextless" (code: int, msg: string, detail := "") -> Write_Fault {
	return Write_Fault{code = code, msg = msg, detail = detail}
}

@(private)
write_failure :: proc "contextless" (f: pdfwrite.Failure) -> Write_Fault {
	detail := pdfwrite.code_of(f)
	switch pdfwrite.status_of(f) {
	case .Ok:
		return {}
	case .Usage:
		switch detail {
		case "page-range":
			return write_fault(2, "a page is beyond the last page")
		case "page-duplicate":
			return write_fault(2, "a page is named more than once")
		}
		return write_fault(2, "the page list is not usable")
	case .Damaged:
		return write_fault(4, "the PDF is damaged", detail)
	case .Unsupported:
		return write_fault(4, "the PDF uses an unsupported feature", detail)
	case .Limit:
		return write_fault(5, "a fixed limit was exceeded", detail)
	case .Password_Required, .Wrong_Password:
		return write_fault(6, "password missing or wrong")
	case .No_Memory:
		return write_fault(1, "out of memory")
	case .Internal:
		return write_fault(1, "internal error")
	}
	return write_fault(1, "internal error")
}

@(private)
write_fs_fault :: proc "contextless" (err: pdfinspect.Fs_Err) -> Write_Fault {
	switch err {
	case .None:
		return {}
	case .Exists:
		return write_fault(3, "the output already exists")
	case .Denied, .Missing:
		return write_fault(3, "the output directory is unusable")
	case .Io, .Unsupported:
		return write_fault(7, "writing the output failed")
	}
	return write_fault(7, "writing the output failed")
}

@(private)
write_error_line :: proc(buf: []u8, f: Write_Fault) -> string {
	n := 0
	put :: proc(buf: []u8, n: ^int, s: string) {
		k := min(len(s), len(buf) - n^)
		copy(buf[n^:], s[:k])
		n^ += k
	}
	put(buf, &n, "noko: error: ")
	put(buf, &n, f.msg)
	if len(f.detail) > 0 {
		put(buf, &n, " (")
		put(buf, &n, f.detail)
		put(buf, &n, ")")
	}
	if f.residue {
		put(buf, &n, ", a private staging file may remain")
	}
	put(buf, &n, "\n")
	return string(buf[:n])
}

// Reads one password file into `buf` and strips trailing CR and LF.
@(private)
write_password :: proc(host: Write_Host, path: string, buf: []u8) -> (password: []u8, f: Write_Fault) {
	n, status := host.secret(host.base.ctx, path, buf)
	switch status {
	case .Ok:
	case .Open_Failed:
		return nil, write_fault(7, "the password file could not be opened")
	case .Not_Regular:
		return nil, write_fault(3, "the password file is not a regular file")
	case .Too_Large:
		return nil, write_fault(5, "the password file is larger than 4096 bytes")
	case .Read_Failed:
		return nil, write_fault(7, "reading the password file failed")
	}
	if n > SECRET_MAX || n < 0 || n > len(buf) {
		return nil, write_fault(5, "the password file is larger than 4096 bytes")
	}
	for n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r') {
		n -= 1
	}
	return buf[:n], {}
}

// A new password is printable ASCII, which every reader spells the same way.
@(private)
write_password_ok :: proc "contextless" (password: []u8, algorithm: pdfwrite.Algorithm) -> bool {
	limit := 127 if algorithm == .Aes_256 else 32
	if len(password) < 1 || len(password) > limit {
		return false
	}
	for c in password {
		if c < 0x20 || c > 0x7E {
			return false
		}
	}
	return true
}

// The parts of one command. A split keeps only the boundary of each part in
// `ends`: the end of its range in the --ranges text, or with --each-page its
// page number. `picks` holds one part at a time, `write_fill_part` fills it.
// Every other verb has one part, whose picks stay.
@(private)
Write_Parts :: struct {
	picks: [dynamic]pdfwrite.Pick,
	ends:  [dynamic]int,
	list:  [dynamic]u32, // scratch for one resolved list
	mode:  pdfwrite.Mode,
	reordered: bool,
}

@(private)
write_add_pages :: proc(out: ^Write_Parts, source: u32, pages: []u32) -> bool {
	for page in pages {
		if _, err := append(&out.picks, pdfwrite.Pick{source = source, page = page}); err != nil {
			return false
		}
	}
	return true
}

@(private)
write_end_part :: proc(out: ^Write_Parts, end: int) -> bool {
	_, err := append(&out.ends, end)
	return err == nil
}

// Puts the picks of split part `i` into `picks`. The planner has resolved every
// range once and reserved room for the largest.
@(private)
write_fill_part :: proc(d: Write_Decision, out: ^Write_Parts, i: int, count: u32) -> Write_Fault {
	memory := write_fault(1, "out of memory")
	clear(&out.picks)
	if d.each_page {
		one := [1]u32{u32(out.ends[i] - 1)}
		return {} if write_add_pages(out, 0, one[:]) else memory
	}
	start := out.ends[i - 1] + 1 if i > 0 else 0 // past the ';'
	clear(&out.list)
	if f := pdfwrite.list_resolve(d.list[start:out.ends[i]], count, &out.list); f != nil {
		return write_failure(f)
	}
	return {} if write_add_pages(out, 0, out.list[:]) else memory
}

// Turns the page options into the picks of every part.
@(private)
write_plan_parts :: proc(d: Write_Decision, sources: []pdfwrite.Source, out: ^Write_Parts) -> Write_Fault {
	memory := write_fault(1, "out of memory")
	list := &out.list
	count := u32(pdfwrite.source_pages(&sources[0]))

	// Every page of one source, in order.
	all :: proc(out: ^Write_Parts, source: u32, pages: int) -> bool {
		for page in 0 ..< pages {
			if _, err := append(&out.picks, pdfwrite.Pick{source = source, page = u32(page)}); err != nil {
				return false
			}
		}
		return true
	}

	out.mode = .Full
	#partial switch d.verb {
	case .Merge:
		out.mode = .Merge
		for &s, i in sources {
			if !all(out, u32(i), pdfwrite.source_pages(&s)) {
				return memory
			}
		}
	case .Split:
		out.mode = .Subset
		if d.each_page {
			if count > pdfwrite.MAX_PARTS {
				return write_fault(5, "a fixed limit was exceeded", "parts")
			}
			for page in 0 ..< count {
				if !write_end_part(out, int(page) + 1) {
					return memory
				}
			}
			return {}
		}
		// Every range is judged before anything is staged.
		start, largest := 0, 0
		for k in 0 ..= len(d.list) {
			if k < len(d.list) && d.list[k] != ';' {
				continue
			}
			clear(list)
			if f := pdfwrite.list_resolve(d.list[start:k], count, list); f != nil {
				return write_failure(f)
			}
			largest = max(largest, len(list))
			if !write_end_part(out, k) {
				return memory
			}
			start = k + 1
		}
		if err := reserve(&out.picks, largest); err != nil {
			return memory
		}
		return {}
	case .Extract_Pages:
		out.mode = .Subset
		if f := pdfwrite.list_resolve(d.list, count, list); f != nil {
			return write_failure(f)
		}
		if !write_add_pages(out, 0, list[:]) {
			return memory
		}
	case .Delete_Pages:
		out.mode = .Subset
		if f := pdfwrite.list_resolve(d.list, count, list); f != nil {
			return write_failure(f)
		}
		gone: [(pdfwrite.MAX_PAGES + 63) / 64]u64
		for page in list^ {
			gone[page / 64] |= u64(1) << (page % 64)
		}
		for page in 0 ..< count {
			if gone[page / 64] & (u64(1) << (page % 64)) == 0 {
				one := [1]u32{page}
				if !write_add_pages(out, 0, one[:]) {
					return memory
				}
			}
		}
		if len(out.picks) == 0 {
			return write_fault(2, "no page would remain")
		}
	case .Reorder:
		if f := pdfwrite.list_resolve(d.list, count, list); f != nil {
			return write_failure(f)
		}
		if len(list) != int(count) {
			return write_fault(2, "--order must name every page once")
		}
		for page, i in list^ {
			out.reordered |= page != u32(i)
		}
		if !write_add_pages(out, 0, list[:]) {
			return memory
		}
	case .Rotate:
		if f := pdfwrite.list_resolve(d.list, count, list); f != nil {
			return write_failure(f)
		}
		if !all(out, 0, int(count)) {
			return memory
		}
		for page in list^ {
			out.picks[page].delta = d.degrees
		}
	case:
		if !all(out, 0, int(count)) {
			return memory
		}
	}
	if !write_end_part(out, len(out.picks)) {
		return memory
	}
	return {}
}

// ".noko-pdf-" and 16 hex digits.
@(private)
write_stage_name :: proc(host: Write_Host, buf: ^[26]u8) -> string {
	raw: [8]u8
	host.random(host.base.ctx, raw[:])
	copy(buf[:], ".noko-pdf-")
	digits := "0123456789abcdef"
	for b, i in raw {
		buf[10 + 2 * i] = digits[b >> 4]
		buf[11 + 2 * i] = digits[b & 15]
	}
	return string(buf[:])
}

// "part-N.pdf".
@(private)
write_part_name :: proc "contextless" (buf: ^[24]u8, number: int) -> string {
	n := copy(buf[:], "part-")
	tmp: [8]u8
	k := len(tmp)
	v := number
	for {
		k -= 1
		tmp[k] = u8('0') + u8(v % 10)
		v /= 10
		if v == 0 {
			break
		}
	}
	n += copy(buf[n:], tmp[k:])
	n += copy(buf[n:], ".pdf")
	return string(buf[:n])
}

// Writes all bytes, syncs and closes. The descriptor is closed on every path.
@(private)
write_file :: proc(host: Write_Host, fd: i32, data: []u8) -> Write_Fault {
	f: Write_Fault
	rest := data
	for len(rest) > 0 {
		n, err := host.fs.write(host.fs.ctx, fd, rest)
		if err != .None || n <= 0 || n > len(rest) {
			f = write_fault(7, "writing the output failed")
			break
		}
		rest = rest[n:]
	}
	if f.code == 0 && host.sync(host.base.ctx, fd) != .None {
		f = write_fault(7, "writing the output failed")
	}
	if host.fs.close(host.fs.ctx, fd) != .None && f.code == 0 {
		f = write_fault(7, "writing the output failed")
	}
	return f
}

// What publishing needs beyond the plan.
@(private)
Write_Publish :: struct {
	d:       Write_Decision,
	parts:   Write_Parts,
	encrypt: ^pdfwrite.Encrypt_Request,
	emitter: ^pdfwrite.Emitter,
	before:  u64, // bytes of the first input
	objects: int, // objects of the first input
	pages:   u32, // pages of the first input
}

@(private)
write_render :: proc(w: ^Writer, p: ^Write_Publish, warnings: pdfwrite.Warnings, after: u64, objects: int) {
	d := &p.d
	w_str(w, `{"schema":"noko.pdf.write/1","operation":"`)
	w_str(w, write_operation(d.verb))
	w_str(w, `","result":{`)
	if d.verb == .Optimize {
		w_str(w, `"bytesBefore":`)
		w_u64(w, p.before)
		w_str(w, `,"bytesAfter":`)
		w_u64(w, after)
		w_str(w, `,"objectsBefore":`)
		w_u64(w, u64(p.objects))
		w_str(w, `,"objectsAfter":`)
		w_u64(w, u64(objects))
		w_str(w, `,"prunedObjects":`)
		w_u64(w, u64(max(p.objects - objects, 0)))
		w_byte(w, ',')
	}
	w_str(w, `"warnings":[`)
	first := true
	for warning in pdfwrite.Warning {
		if warning not_in warnings {
			continue
		}
		if !first {
			w_byte(w, ',')
		}
		first = false
		w_byte(w, '"')
		w_escaped(w, transmute([]u8)pdfwrite.warning_text(warning))
		w_byte(w, '"')
	}
	w_str(w, `]},"outputs":[`)
	if d.verb == .Split {
		for i in 0 ..< len(p.parts.ends) {
			if i > 0 {
				w_byte(w, ',')
			}
			name: [24]u8
			w_byte(w, '"')
			w_escaped(w, transmute([]u8)d.output)
			w_byte(w, '/')
			w_str(w, write_part_name(&name, i + 1))
			w_byte(w, '"')
		}
	} else {
		w_byte(w, '"')
		w_escaped(w, transmute([]u8)d.output)
		w_byte(w, '"')
	}
	w_str(w, "]}\n")
}

// What the creating descriptor reported about one staged entry, and for a file
// the bytes written to it.
@(private)
Write_Staged :: struct {
	id:    pdfinspect.Stat_Info,
	known: bool,
	size:  u64,
}

@(private)
write_identify :: proc(host: Write_Host, fd: i32, kind: pdfinspect.File_Kind) -> Write_Staged {
	info, err := host.fs.stat(host.fs.ctx, fd)
	return Write_Staged{id = info, known = err == .None && info.kind == kind}
}

// The split parts found in the stage directory.
@(private)
Write_Members :: struct {
	count, found: int,
	bad:          bool,
	seen:         [pdfwrite.MAX_PARTS]bool,
}

// N of "part-N.pdf" as `write_part_name` spells it, 0 for any other name.
@(private)
write_part_number :: proc "contextless" (name: string) -> int {
	if len(name) < 10 || len(name) > 13 || name[:5] != "part-" || name[len(name) - 4:] != ".pdf" {
		return 0
	}
	digits := name[5:len(name) - 4]
	number := 0
	for k in 0 ..< len(digits) {
		if digits[k] < '0' || digits[k] > '9' || k == 0 && digits[k] == '0' {
			return 0
		}
		number = number * 10 + int(digits[k] - '0')
	}
	return number
}

@(private)
write_visit_member :: proc(user: rawptr, name: string) -> bool {
	m := (^Write_Members)(user)
	if name == "." || name == ".." {
		return true
	}
	number := write_part_number(name)
	if number < 1 || number > min(m.count, len(m.seen)) || m.seen[number - 1] {
		// The stage is already refused; nothing further is listed.
		m.bad = true
		return false
	}
	m.seen[number - 1] = true
	m.found += 1
	return true
}

// Whether the names about to be published still are what this command made: the
// stage itself and, for a split, exactly its parts, each private and complete.
// Nothing is followed. A later change before the rename is not seen.
@(private)
write_stage_intact :: proc(
	host: Write_Host,
	dir: i32,
	stage: string,
	stage_fd: i32,
	split: bool,
	entry: Write_Staged,
	files: []Write_Staged,
) -> bool {
	euid := host.fs.euid(host.fs.ctx)
	now, err := host.fs.stat_at(host.fs.ctx, dir, stage)
	if err != .None {
		return false
	}
	if !split {
		return pdfinspect.file_intact(now, entry.id, entry.known, entry.size, euid)
	}
	if !pdfinspect.dir_intact(now, entry.id, entry.known, euid) {
		return false
	}
	members := Write_Members{count = len(files)}
	if host.fs.entries(host.fs.ctx, stage_fd, write_visit_member, &members) != .None || members.bad || members.found != len(files) {
		return false
	}
	for file, k in files {
		name: [24]u8
		now, err = host.fs.stat_at(host.fs.ctx, stage_fd, write_part_name(&name, k + 1))
		if err != .None || !pdfinspect.file_intact(now, file.id, file.known, file.size, euid) {
			return false
		}
	}
	return true
}

// Removes one entry only while its name still is what this command created.
// False means something may remain.
@(private)
write_remove :: proc(host: Write_Host, dir: i32, name: string, entry: Write_Staged, is_dir: bool) -> bool {
	switch pdfinspect.held_entry(host.fs, dir, name, entry.id, entry.known) {
	case .Gone:
		return true
	case .Ours:
		remove := host.fs.rmdir if is_dir else host.fs.unlink
		err := remove(host.fs.ctx, dir, name)
		return err == .None || err == .Missing
	case .Unverified:
	}
	return false
}

// Stages, checks, renames and reports. Each created entry is remembered by the
// identity its descriptor reported. Before the rename the names must still be
// those entries, and a failure removes only the ones that still are; anything
// else stays and `residue` reports it, as does a creation that failed after
// making its entry. The check and the rename are two calls: another writer in
// the output directory can still replace a name between them.
@(private)
write_publish :: proc(host: Write_Host, p: ^Write_Publish, a: mem.Allocator) -> Write_Fault {
	d := &p.d
	split := d.verb == .Split
	cut := -1
	for k in 0 ..< len(d.output) {
		if d.output[k] == '/' {
			cut = k
		}
	}
	parent, leaf := ".", d.output
	if cut >= 0 {
		parent, leaf = d.output[:max(cut, 1)], d.output[cut + 1:]
	}
	dir, derr := host.open_dir(host.base.ctx, parent)
	if derr != .None {
		if derr == .Io {
			return write_fault(7, "writing the output failed")
		}
		return write_fault(3, "the output directory is unusable")
	}
	// Closed once: here on a refusal, or explicitly after the commit, where a failure counts.
	dir_open := true
	defer if dir_open {
		_ = host.fs.close(host.fs.ctx, dir)
	}
	found, xerr := host.fs.exists(host.fs.ctx, dir, leaf)
	if xerr != .None {
		return write_fs_fault(xerr)
	}
	if found {
		return write_fault(3, "the output already exists")
	}

	// The part identities have their room before anything exists on disk.
	files, merr := make([]Write_Staged, len(p.parts.ends) if split else 0, a)
	if merr != nil {
		return write_fault(1, "out of memory")
	}
	defer delete(files, a)

	// lifetime: the stage name lives until the end of this call.
	stage_buf: [26]u8
	stage: string
	stage_fd := i32(-1) // the staged file, or the staged directory
	serr := pdfinspect.Fs_Err.Exists
	left := false // a failed creation may have left something behind
	for _ in 0 ..< STAGE_TRIES {
		stage = write_stage_name(host, &stage_buf)
		partial: bool
		if split {
			stage_fd, serr, partial = host.fs.mkdir(host.fs.ctx, dir, stage)
		} else {
			stage_fd, serr, partial = host.fs.create(host.fs.ctx, dir, stage)
		}
		left ||= partial
		// Only a collision that made nothing is tried again under another name.
		if serr != .Exists || partial {
			break
		}
	}
	state := pdfwrite.pub_step(pdfwrite.pub_init(), {op = .Begin, parts = u32(len(p.parts.ends)), ok = serr == .None})
	if serr != .None {
		refused := write_fault(7, "writing the output failed") if serr == .Exists else write_fs_fault(serr)
		refused.residue = left
		return refused
	}
	file_open := !split
	made := 0 // part files created inside the staged directory

	fault: Write_Fault
	entry := write_identify(host, stage_fd, .Dir if split else .Regular)
	if !entry.known {
		fault = write_fault(7, "writing the output failed")
		state = pdfwrite.pub_step(state, {op = .Part, ok = false})
	}
	warnings: pdfwrite.Warnings
	after: u64
	objects := 0
	for _, i in p.parts.ends {
		if state.phase != .Staging {
			break
		}
		if split {
			if fault = write_fill_part(d^, &p.parts, i, p.pages); fault.code != 0 {
				state = pdfwrite.pub_step(state, {op = .Part, ok = false})
				break
			}
		}
		plan := pdfwrite.Plan {
			mode      = p.parts.mode,
			picks     = p.parts.picks[:],
			reordered = p.parts.reordered,
			info      = {clear = d.clear, set = d.info},
			encrypt   = p.encrypt,
			compress  = d.verb == .Optimize,
		}
		out, f := pdfwrite.emitter_write(p.emitter, plan)
		if f != nil {
			fault = write_failure(f)
		} else if !host.agree(host.base.ctx, out.buf[:], out.pages, p.encrypt != nil) {
			fault = write_fault(1, "internal error", "native-disagreement")
		} else {
			warnings += out.warnings
			after = u64(len(out.buf))
			objects = out.objects
			fd := stage_fd
			cerr := pdfinspect.Fs_Err.None
			known := true
			if split {
				name: [24]u8
				partial: bool
				fd, cerr, partial = host.fs.create(host.fs.ctx, stage_fd, write_part_name(&name, i + 1))
				left ||= partial
				if cerr == .None {
					made += 1
					files[i] = write_identify(host, fd, .Regular)
					files[i].size = after
					known = files[i].known
				}
			} else {
				file_open = false
				entry.size = after
			}
			if cerr != .None {
				fault = write_fs_fault(cerr)
			} else if !known {
				_ = host.fs.close(host.fs.ctx, fd)
				fault = write_fault(7, "writing the output failed")
			} else {
				fault = write_file(host, fd, out.buf[:])
			}
		}
		pdfwrite.output_destroy(&out)
		state = pdfwrite.pub_step(state, {op = .Part, ok = fault.code == 0})
	}

	// The line is made before the commit, so that only writing it can fail after.
	w: Writer
	defer writer_destroy(&w)
	if state.phase == .Staging {
		if !writer_init(&w, 4096 + len(p.parts.ends) * (6 * 1064 + 3), a) {
			fault = write_fault(1, "out of memory")
		} else {
			write_render(&w, p, warnings, after, objects)
			if !writer_ok(&w) {
				fault = write_fault(1, "out of memory")
			}
		}
		if fault.code == 0 && split && host.sync(host.base.ctx, stage_fd) != .None {
			fault = write_fault(7, "writing the output failed")
		}
		if fault.code == 0 && !write_stage_intact(host, dir, stage, stage_fd, split, entry, files) {
			fault = write_fault(7, "writing the output failed")
		}
		state = pdfwrite.pub_step(state, {op = .Seal, ok = fault.code == 0})
	}
	if state.may_commit {
		rerr := host.fs.rename_excl(host.fs.ctx, dir, stage, leaf)
		if rerr != .None {
			fault = write_fs_fault(rerr) if rerr == .Exists else write_fault(7, "writing the output failed")
		}
		state = pdfwrite.pub_step(state, {op = .Commit, ok = rerr == .None})
	}
	if state.phase == .Failed && state.stage_exists {
		removed := true
		if split {
			for k in 0 ..< made {
				name: [24]u8
				removed = write_remove(host, stage_fd, write_part_name(&name, k + 1), files[k], false) && removed
			}
			removed = write_remove(host, dir, stage, entry, true) && removed
		} else {
			removed = write_remove(host, dir, stage, entry, false)
		}
		if file_open {
			removed = host.fs.close(host.fs.ctx, stage_fd) == .None && removed
			file_open = false
		}
		state = pdfwrite.pub_step(state, {op = .Clean, ok = removed})
		fault.residue = state.stage_exists || left
	}
	// A failed close before the commit keeps the earlier error.
	stage_closed := true
	if split {
		stage_closed = host.fs.close(host.fs.ctx, stage_fd) == .None
	}
	if !state.committed {
		if fault.code == 0 {
			fault = write_fault(1, "internal error")
		}
		return fault
	}
	// Every step is attempted; the output stays whatever they report.
	synced := host.sync(host.base.ctx, dir) == .None
	dir_open = false
	dir_closed := host.fs.close(host.fs.ctx, dir) == .None
	confirmed := stage_closed && synced && dir_closed
	state = pdfwrite.pub_step(state, {op = .Confirm, ok = confirmed})
	if !confirmed {
		return write_fault(7, "the output was published but could not be confirmed on disk")
	}
	reported := host.base.write(host.base.ctx, .Out, string(w.buf[:]))
	state = pdfwrite.pub_step(state, {op = .Report, ok = reported})
	if !reported {
		return write_fault(1, "the output was published but the result could not be written")
	}
	return {}
}

@(private)
Write_Rng :: struct {
	host: Write_Host,
}

@(private)
write_rng_fill :: proc(ctx: rawptr, dst: []u8) {
	r := (^Write_Rng)(ctx)
	r.host.random(r.host.base.ctx, dst)
}

@(private)
write_run :: proc(d: Write_Decision, host: Write_Host, a: mem.Allocator) -> Write_Fault {
	memory := write_fault(1, "out of memory")

	// Passwords live only in these two buffers, which are wiped on every exit.
	user_buf, owner_buf: [SECRET_MAX + 1]u8
	defer {
		crypto.zero_explicit(&user_buf, size_of(user_buf))
		crypto.zero_explicit(&owner_buf, size_of(owner_buf))
	}
	user, owner: []u8 // lifetime: views of the buffers above
	if d.verb == .Encrypt {
		f: Write_Fault
		user, f = write_password(host, d.user_file, user_buf[:])
		if f.code != 0 {
			return f
		}
		if !write_password_ok(user, d.algorithm) {
			return write_fault(2, "a new password must be 1 to 127 (aes-128: 1 to 32) printable ASCII characters")
		}
		if d.has_owner {
			owner, f = write_password(host, d.owner_file, owner_buf[:])
			if f.code != 0 {
				return f
			}
			if !write_password_ok(owner, d.algorithm) {
				return write_fault(2, "a new password must be 1 to 127 (aes-128: 1 to 32) printable ASCII characters")
			}
		}
	} else if d.has_password {
		f: Write_Fault
		user, f = write_password(host, d.password_file, user_buf[:])
		if f.code != 0 {
			return f
		}
	}

	// Release order (defers run backwards): emitter, sources, snapshots.
	snaps: [pdfwrite.MAX_INPUTS]Snapshot
	taken := 0
	defer for i in 0 ..< taken {
		release_snapshot(snaps[i], a)
	}
	total := 0
	for i in 0 ..< d.count {
		if total > pdfwrite.MAX_INPUT_TOTAL {
			break
		}
		snap := host.base.snapshot(host.base.ctx, d.files[i], a)
		if snap.status != .Ok {
			code, msg := snapshot_exit(snap.status)
			return write_fault(code, msg)
		}
		snaps[i] = snap
		taken += 1
		total += len(snap.bytes)
	}
	if total > pdfwrite.MAX_INPUT_TOTAL {
		return write_fault(5, "a fixed limit was exceeded", "input-total")
	}

	budget: pdfwrite.Budget
	sources, err := make([]pdfwrite.Source, d.count, a)
	if err != nil {
		return memory
	}
	defer {
		#reverse for &s in sources {
			pdfwrite.source_close(&s)
		}
		delete(sources, a)
	}
	for &s, i in sources {
		// lifetime: snaps[i].bytes outlives the source.
		f := pdfwrite.source_open(&s, snaps[i].bytes, d.verb == .Decrypt, user, &budget, a)
		if f != nil {
			return write_failure(f)
		}
	}

	publish := Write_Publish {
		d       = d,
		before  = u64(len(snaps[0].bytes)),
		objects = pdfwrite.source_objects(&sources[0]),
		pages   = u32(pdfwrite.source_pages(&sources[0])),
	}
	perr, eerr, lerr: mem.Allocator_Error
	publish.parts.picks, perr = make([dynamic]pdfwrite.Pick, 0, 16, a)
	publish.parts.ends, eerr = make([dynamic]int, 0, 4, a)
	publish.parts.list, lerr = make([dynamic]u32, 0, 16, a)
	defer {
		delete(publish.parts.picks)
		delete(publish.parts.ends)
		delete(publish.parts.list)
	}
	if perr != nil || eerr != nil || lerr != nil {
		return memory
	}
	if f := write_plan_parts(d, sources, &publish.parts); f.code != 0 {
		return f
	}

	request := pdfwrite.Encrypt_Request{algorithm = d.algorithm, user = user, owner = owner, has_owner = d.has_owner}
	if d.verb == .Encrypt {
		publish.encrypt = &request // lifetime: this frame
	}

	rng := Write_Rng{host = host}
	emitter: pdfwrite.Emitter
	defer pdfwrite.emitter_destroy(&emitter)
	// lifetime: rng and emitter live in this frame, which outlives every write.
	if f := pdfwrite.emitter_init(&emitter, sources, {ctx = &rng, fill = write_rng_fill}, &budget, a); f != nil {
		return write_failure(f)
	}
	publish.emitter = &emitter
	return write_publish(host, &publish, a)
}

// Runs one write command. Nothing reaches stdout before the output is
// published. Returns the process exit code.
execute_write :: proc(tail: []string, host: Write_Host, a: mem.Allocator) -> int {
	d := write_decide(tail)
	ebuf: [512]u8
	if d.stop == .Help {
		return 0 if host.base.write(host.base.ctx, .Out, HELP_TEXT) else 1
	}
	if d.verb == .None {
		return 2
	}
	if d.stop == .Legacy_Algorithm || d.stop == .Too_Many_Parts {
		code := 4 if d.stop == .Legacy_Algorithm else 5
		_ = host.base.write(host.base.ctx, .Err, write_error_line(ebuf[:], write_fault(code, write_stop_message(d.stop))))
		return code
	}
	if d.stop != .None {
		_ = host.base.write(host.base.ctx, .Err, write_usage_line(ebuf[:], d.stop))
		return 2
	}
	f := write_run(d, host, a)
	if f.code != 0 {
		_ = host.base.write(host.base.ctx, .Err, write_error_line(ebuf[:], f))
	}
	return f.code
}

@(private)
write_usage_line :: proc(buf: []u8, s: Write_Stop) -> string {
	n := 0
	put :: proc(buf: []u8, n: ^int, s: string) {
		k := min(len(s), len(buf) - n^)
		copy(buf[n^:], s[:k])
		n^ += k
	}
	put(buf, &n, "noko: usage: ")
	put(buf, &n, write_stop_message(s))
	put(buf, &n, "\nnoko: try 'noko pdf --help'\n")
	return string(buf[:n])
}
