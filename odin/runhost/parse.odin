package runhost

// Pure argv boundary for the durable prefix. `noko workflow run` without a
// leading --store never reaches here (cmd/noko keeps it on the standalone
// path, malformed tails included). Grant syntax, path/model checks, option
// order within a suffix, defaults and bounds are flowrun.decide's, reused
// verbatim for the run suffix and for grant-only parsing on resume.

import fr "../flowrun"
import "core:unicode/utf8"

@(private)
no_nul :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return false
		}
	}
	return true
}

// Canonical unsigned decimal 1..max(u64): no leading zeros, no sign, and the
// multiply is guarded before it runs.
canonical_run_id :: proc(s: string) -> (u64, bool) {
	if len(s) == 0 || !no_nul(s) {
		return 0, false
	}
	if len(s) > 1 && s[0] == '0' {
		return 0, false
	}
	v: u64
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		d := u64(c - '0')
		if v > (max(u64) - d) / 10 {
			return 0, false
		}
		v = v * 10 + d
	}
	return v, v != 0
}

// ROOT spelling: absolute, at most 1023 UTF-8 bytes, no NUL, no empty, dot
// or dot-dot components, no trailing slash (except "/" itself, which is
// then refused as a store root by the private-directory checks).
root_spelling_ok :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 1023 || s[0] != '/' || !no_nul(s) || !utf8.valid_string(s) {
		return false
	}
	if s == "/" {
		return true
	}
	if s[len(s) - 1] == '/' {
		return false
	}
	start := 1
	for start < len(s) {
		end := start
		for end < len(s) && s[end] != '/' {
			end += 1
		}
		comp := s[start:end]
		if len(comp) == 0 || comp == "." || comp == ".." {
			return false
		}
		start = end + 1
	}
	return true
}

@(private)
verb_operation :: proc(verb: string) -> (Operation, bool) {
	switch verb {
	case "run": return .Run, true
	case "status": return .Status, true
	case "cancel": return .Cancel, true
	case "resume": return .Resume, true
	}
	return .Run, false
}

parse_request :: proc(verb: string, tail: []string) -> (Request, Parse_Kind) {
	op, known := verb_operation(verb)
	if !known {
		return {}, .Usage
	}
	req := Request{op = op, verb = verb, max_steps = fr.MAX_BUDGET, deadline_ms = fr.DEFAULT_DEADLINE_MS}
	// Sole --help for each new verb; run --store --help keeps its own form.
	if len(tail) == 1 && tail[0] == "--help" && op != .Run {
		return req, .Help
	}
	if op == .Run && len(tail) == 2 && tail[0] == "--store" && tail[1] == "--help" {
		return req, .Help
	}
	if len(tail) < 4 || tail[0] != "--store" {
		return {}, .Usage
	}
	root := tail[1]
	if len(root) == 0 || root[0] == '-' || !root_spelling_ok(root) {
		return {}, .Usage
	}
	req.root = root
	if tail[2] != "--run-id" {
		return {}, .Usage
	}
	id, id_ok := canonical_run_id(tail[3])
	if !id_ok {
		return {}, .Usage
	}
	req.run_id = id
	rest := tail[4:]
	switch op {
	case .Status, .Cancel:
		if len(rest) != 0 {
			return {}, .Usage
		}
		return req, .Ok
	case .Resume:
		// Grant-only: reject budget overrides, help and operands before
		// delegating the grant grammar to flowrun.decide with a fixed
		// dummy operand that is never opened.
		for tok in rest {
			if tok == "--max-steps" || tok == "--deadline-ms" || tok == "--help" {
				return {}, .Usage
			}
			if len(tok) == 0 || !no_nul(tok) {
				return {}, .Usage
			}
		}
		dummy: [1]string
		args: []string
		if len(rest) == 0 {
			dummy[0] = "resume-dummy"
			args = dummy[:]
		} else {
			// Copy pointers only: appending the dummy without mutating the
			// caller's argv slice storage is impossible in general, so use
			// a small fixed stack extension when it fits.
			if len(rest) + 1 > 16 {
				return {}, .Usage
			}
			ext: [16]string
			copy(ext[:], rest)
			ext[len(rest)] = "resume-dummy"
			dec, code := fr.decide(ext[:len(rest) + 1])
			if code != .None || dec.help {
				return {}, .Usage
			}
			req.has_grant = dec.has_grant
			req.grant = dec.grant
			return req, .Ok
		}
		dec, code := fr.decide(args)
		if code != .None || dec.help {
			return {}, .Usage
		}
		req.has_grant = dec.has_grant
		req.grant = dec.grant
		return req, .Ok
	case .Run:
		dec, code := fr.decide(rest)
		if code != .None || dec.help {
			return {}, .Usage
		}
		req.file = dec.path
		req.max_steps = dec.max_steps
		req.deadline_ms = dec.deadline_ms
		req.has_grant = dec.has_grant
		req.grant = dec.grant
		return req, .Ok
	}
	return {}, .Usage
}
