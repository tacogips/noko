package pdfcli

// Thin shell for the five bounded inspection verbs. Parsing is pure and runs
// before any I/O. The work is done by odin/pdfinspect. This file maps its
// results to exit codes, fixed diagnostics and one JSON line.
//
// Contract: docs/migration/noko-pdf-inspection.md.

import "core:mem"
import "../pdfinspect"

Inspect_Verb :: enum u8 {
	None,
	Validate,
	Attachments,
	Images,
	Extract_Attachments,
	Extract_Images,
}

Inspect_Stop :: enum u8 {
	None,
	Help,
	Option_Unknown,
	Option_Repeated,
	Option_Missing_Value,
	Option_Misplaced,
	Dir_Required,
	File_Required,
	File_Arity,
	File_Invalid,
	File_Stdin,
	File_Too_Long,
	File_Url,
}

Inspect_Decision :: struct {
	verb: Inspect_Verb,
	stop: Inspect_Stop,
	path: string, // borrowed from argv
	dir:  string, // borrowed from argv
}

inspect_verb_of :: proc "contextless" (word: string) -> Inspect_Verb {
	switch word {
	case "validate":            return .Validate
	case "attachments":         return .Attachments
	case "images":              return .Images
	case "extract-attachments": return .Extract_Attachments
	case "extract-images":      return .Extract_Images
	}
	return .None
}

@(private)
is_extract :: proc "contextless" (v: Inspect_Verb) -> bool {
	return v == .Extract_Attachments || v == .Extract_Images
}

// Pure. `tail` is argv after `noko pdf`. Only the verb names are matched
// exactly. Options come before the single operand and `--` ends them.
inspect_decide :: proc "contextless" (tail: []string) -> Inspect_Decision {
	d: Inspect_Decision
	if len(tail) == 0 {
		return d
	}
	d.verb = inspect_verb_of(tail[0])
	if d.verb == .None {
		return d
	}
	operands := 0
	has_dir := false
	k := 1
	ended := false
	for k < len(tail) {
		arg := tail[k]
		k += 1
		if !ended && len(arg) >= 2 && arg[0] == '-' {
			if arg == "--" {
				ended = true
				continue
			}
			if arg == "--help" || arg == "-h" {
				d.stop = .Help
				return d
			}
			if arg == "--output-dir" && is_extract(d.verb) {
				if operands > 0 {
					d.stop = .Option_Misplaced
					return d
				}
				if has_dir {
					d.stop = .Option_Repeated
					return d
				}
				if k >= len(tail) {
					d.stop = .Option_Missing_Value
					return d
				}
				d.dir = tail[k]
				k += 1
				has_dir = true
				continue
			}
			if operands > 0 && arg == "--output-dir" {
				d.stop = .Option_Misplaced
				return d
			}
			d.stop = .Option_Unknown
			return d
		}
		operands += 1
		d.path = arg
	}
	if is_extract(d.verb) && !has_dir {
		d.stop = .Dir_Required
		return d
	}
	if operands == 0 {
		d.stop = .File_Required
		return d
	}
	if operands > 1 {
		d.stop = .File_Arity
		return d
	}
	switch {
	case len(d.path) == 0:
		d.stop = .File_Invalid
	case d.path == "-":
		d.stop = .File_Stdin
	case len(d.path) > MAX_PATH_BYTES:
		d.stop = .File_Too_Long
	case has_url_prefix(d.path):
		d.stop = .File_Url
	}
	if has_dir && (len(d.dir) == 0 || len(d.dir) > MAX_PATH_BYTES) {
		d.stop = .File_Invalid
	}
	return d
}

@(private)
inspect_usage_message :: proc "contextless" (s: Inspect_Stop) -> string {
	switch s {
	case .None, .Help:          return "help"
	case .Option_Unknown:       return "unknown option"
	case .Option_Repeated:      return "an option was given more than once"
	case .Option_Missing_Value: return "--output-dir needs a directory"
	case .Option_Misplaced:     return "options must come before the file"
	case .Dir_Required:         return "--output-dir is required"
	case .File_Required:        return "a file is required"
	case .File_Arity:           return "exactly one file must be named"
	case .File_Invalid:         return "the file or directory name is not usable"
	case .File_Stdin:           return "standard input is not supported; name a local file"
	case .File_Too_Long:        return "the file name is longer than 1023 bytes"
	case .File_Url:             return "URLs are not supported; name a local file"
	}
	return "invalid command line"
}

// Everything effectful, replaceable in package tests.
Inspect_Host :: struct {
	base:  Host, // snapshot and write only
	fs:    pdfinspect.Fs,
	agree: proc(ctx: rawptr, bytes: []u8, pages: int) -> bool,
	// Sees the state after the Report step. Nil in the command.
	observe: proc(ctx: rawptr, state: pdfinspect.Pub_State),
}

// The one Report step of a committed extraction: its line was written, or it
// was not. It never undoes the commit. Nothing else has a Report step.
@(private)
report_committed :: proc(host: Inspect_Host, state: pdfinspect.Pub_State, ok: bool) {
	if !state.committed {
		return
	}
	next := pdfinspect.pub_step(state, {op = .Report, ok = ok})
	if host.observe != nil {
		host.observe(host.base.ctx, next)
	}
}

@(private)
snapshot_exit :: proc "contextless" (s: Snapshot_Status) -> (code: int, msg: string) {
	switch s {
	case .Ok:          return 0, ""
	case .Open_Failed: return 7, "the file could not be opened"
	case .Not_Regular: return 3, "not a regular file"
	case .Empty:       return 4, "the file is empty"
	case .Too_Large:   return 5, "the file is larger than 67108864 bytes"
	case .No_Memory:   return 1, "out of memory"
	case .Read_Failed: return 7, "reading the file failed"
	case .Changed:     return 7, "the file changed while it was read"
	}
	return 1, "internal error"
}

@(private)
failure_exit :: proc "contextless" (f: pdfinspect.Failure) -> (code: int, msg: string, detail: string) {
	switch f.status {
	case .Ok:          return 0, "", ""
	case .Damaged:     return 4, "the PDF is damaged", pdfinspect.finding_code(f.finding)
	case .Unsupported: return 4, "the PDF uses an unsupported feature", pdfinspect.finding_code(f.finding)
	case .Limit:       return 5, "a fixed limit was exceeded", pdfinspect.limit_code(f.limit)
	case .Encrypted:   return 6, "encrypted documents are not supported", "encrypted"
	case .No_Memory:   return 1, "out of memory", ""
	case .Internal:    return 1, "internal error", ""
	}
	return 1, "internal error", ""
}

@(private)
extract_exit :: proc "contextless" (o: pdfinspect.Extract_Outcome) -> (code: int, msg: string, detail: string) {
	switch o.err {
	case .None:      return 0, "", ""
	case .Denied:    return 3, "the output directory was refused", "grant"
	case .Collision: return 3, "the destination already exists", "collision"
	case .Io:        return 7, "writing the output failed", "filesystem"
	case .Limit:     return failure_exit(o.failure)
	case .Damaged:   return failure_exit(o.failure)
	case .No_Memory: return 1, "out of memory", ""
	case .Internal:  return 1, "internal error", ""
	}
	return 1, "internal error", ""
}

@(private)
error_line :: proc(buf: []u8, msg, detail: string, residue: bool) -> string {
	n := 0
	put :: proc(buf: []u8, n: ^int, s: string) {
		k := min(len(s), len(buf) - n^)
		copy(buf[n^:], s[:k])
		n^ += k
	}
	put(buf, &n, "noko: error: ")
	put(buf, &n, msg)
	if len(detail) > 0 {
		put(buf, &n, " (")
		put(buf, &n, detail)
		put(buf, &n, ")")
	}
	if residue {
		put(buf, &n, ", private staging files may remain")
	}
	put(buf, &n, "\n")
	return string(buf[:n])
}

@(private)
usage_line :: proc(buf: []u8, s: Inspect_Stop) -> string {
	n := 0
	put :: proc(buf: []u8, n: ^int, s: string) {
		k := min(len(s), len(buf) - n^)
		copy(buf[n^:], s[:k])
		n^ += k
	}
	put(buf, &n, "noko: usage: ")
	put(buf, &n, inspect_usage_message(s))
	put(buf, &n, "\nnoko: try 'noko pdf --help'\n")
	return string(buf[:n])
}

// Runs one inspection verb. Nothing reaches stdout before every check and
// every publication step is over. Returns the process exit code.
execute_inspect :: proc(tail: []string, host: Inspect_Host, a: mem.Allocator) -> int {
	d := inspect_decide(tail)
	ebuf: [512]u8
	if d.stop == .Help {
		return 0 if host.base.write(host.base.ctx, .Out, HELP_TEXT) else 1
	}
	if d.stop != .None {
		_ = host.base.write(host.base.ctx, .Err, usage_line(ebuf[:], d.stop))
		return 2
	}

	snap := host.base.snapshot(host.base.ctx, d.path, a)
	if snap.status != .Ok {
		code, msg := snapshot_exit(snap.status)
		_ = host.base.write(host.base.ctx, .Err, error_line(ebuf[:], msg, "", false))
		return code
	}
	defer release_snapshot(snap, a)

	budget: pdfinspect.Budget
	ins, f := pdfinspect.inspect(snap.bytes, &budget, a)
	if f.status != .Ok {
		code, msg, detail := failure_exit(f)
		_ = host.base.write(host.base.ctx, .Err, error_line(ebuf[:], msg, detail, false))
		return code
	}
	defer pdfinspect.release(&ins)

	if !host.agree(host.base.ctx, snap.bytes, ins.pages) {
		code, msg, detail := failure_exit(pdfinspect.Failure{status = .Damaged, finding = .Native_Disagreement})
		_ = host.base.write(host.base.ctx, .Err, error_line(ebuf[:], msg, detail, false))
		return code
	}

	line: []u8
	rf: pdfinspect.Failure
	published: pdfinspect.Pub_State // committed only after an extraction published
	switch d.verb {
	case .Validate:
		line, rf = pdfinspect.render_validate(ins, a)
	case .Attachments:
		line, rf = pdfinspect.render_attachments(ins, a)
	case .Images:
		line, rf = pdfinspect.render_images(ins, a)
	case .Extract_Attachments, .Extract_Images:
		kind := pdfinspect.Extract_Kind.Attachments
		if d.verb == .Extract_Images {
			kind = .Images
		}
		out := pdfinspect.extract(host.fs, d.dir, kind, snap.bytes, ins, &budget, a)
		if out.err != .None {
			code, msg, detail := extract_exit(out)
			if out.state.committed {
				msg = "the output was published but could not be confirmed on disk"
				report_committed(host, out.state, false)
			}
			_ = host.base.write(host.base.ctx, .Err, error_line(ebuf[:], msg, detail, out.residue))
			return code
		}
		published = out.state
		line, rf = pdfinspect.render_files(ins, kind == .Images, a)
	case .None:
		return 1
	}
	if rf.status != .Ok {
		code, msg, detail := failure_exit(rf)
		if published.committed {
			msg = "the output was published but the result could not be reported"
		}
		report_committed(host, published, false)
		_ = host.base.write(host.base.ctx, .Err, error_line(ebuf[:], msg, detail, false))
		return code
	}
	defer delete(line, a)
	if !host.base.write(host.base.ctx, .Out, string(line)) {
		msg := "writing the result failed"
		if published.committed {
			msg = "the output was published but the result could not be written"
		}
		report_committed(host, published, false)
		_ = host.base.write(host.base.ctx, .Err, error_line(ebuf[:], msg, "", false))
		return 1
	}
	report_committed(host, published, true)
	return 0
}
