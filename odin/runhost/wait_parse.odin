package runhost

// Pure argv boundary of `noko workflow continue` (R2-F2 / RC2):
//
//   continue --store ROOT --run-id ID --question-id Q --if-revision N
//            --answer true|false GRANT
//
// The three question options may appear in any order after the run ID. Every
// other token is the grant, parsed by the resume grammar verbatim so no second
// grant rule exists. Nothing is opened here. Strings borrow argv.

import rs "../runstate"

QUESTION_ID_HEX_BYTES :: 224 // 104 key bytes plus 8 revision bytes, lowercase hex
MAX_CONTINUE_TAIL :: 72

@(private)
question_id_ok :: proc(s: string) -> bool {
	if len(s) != QUESTION_ID_HEX_BYTES {
		return false
	}
	for i in 0 ..< len(s) {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return false
		}
	}
	return true
}

@(private)
parse_continue_request :: proc(tail: []string) -> (Request, Parse_Kind) {
	if len(tail) == 1 && tail[0] == "--help" {
		return Request{op = .Continue, verb = "continue"}, .Help
	}
	if len(tail) < 4 || len(tail) > MAX_CONTINUE_TAIL {
		return {}, .Usage
	}
	full: [MAX_CONTINUE_TAIL]string
	copy(full[:4], tail[:4])
	n := 4
	question: string
	revision: u32
	answer: bool
	have_q, have_n, have_a := false, false, false
	i := 4
	for i < len(tail) {
		tok := tail[i]
		if tok != "--question-id" && tok != "--if-revision" && tok != "--answer" {
			full[n] = tok
			n += 1
			i += 1
			continue
		}
		if i + 1 >= len(tail) {
			return {}, .Usage
		}
		v := tail[i + 1]
		if len(v) == 0 || !no_nul(v) {
			return {}, .Usage
		}
		switch tok {
		case "--question-id":
			if have_q || !question_id_ok(v) {
				return {}, .Usage
			}
			have_q = true
			question = v
		case "--if-revision":
			r, ok := canonical_run_id(v)
			if have_n || !ok || r > rs.MAX_REVISION {
				return {}, .Usage
			}
			have_n = true
			revision = u32(r)
		case "--answer":
			if have_a || (v != "true" && v != "false") {
				return {}, .Usage
			}
			have_a = true
			answer = v == "true"
		}
		i += 2
	}
	if !have_q || !have_n || !have_a {
		return {}, .Usage
	}
	req, kind := parse_request("resume", full[:n])
	if kind != .Ok {
		return {}, .Usage
	}
	req.op = .Continue
	req.verb = "continue"
	req.question_id = question
	req.if_revision = revision
	req.answer = answer
	return req, .Ok
}
