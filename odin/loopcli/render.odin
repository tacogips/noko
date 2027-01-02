package loopcli

// Compact JSON with keys in sorted order and one final LF. Arrays keep
// closure order or page order. A full buffer is a failure, never a cut answer.

import lv "../loopviews"

@(private)
Writer :: struct {
	buf:  []u8,
	n:    int,
	full: bool,
}

@(private)
put :: proc "contextless" (w: ^Writer, text: string) {
	if w.full || len(text) > len(w.buf) - w.n {
		w.full = true
		return
	}
	copy(w.buf[w.n:], text)
	w.n += len(text)
}

@(private)
put_uint :: proc "contextless" (w: ^Writer, value: u64) {
	digits: [20]u8
	i, v := len(digits), value
	for {
		i -= 1
		digits[i] = '0' + u8(v % 10)
		v /= 10
		if v == 0 { break }
	}
	put(w, string(digits[i:]))
}

@(private)
put_hex :: proc "contextless" (w: ^Writer, digest: [32]u8) {
	table := "0123456789abcdef"
	text: [64]u8
	for b, i in digest {
		text[2 * i], text[2 * i + 1] = table[b >> 4], table[b & 15]
	}
	put(w, string(text[:]))
}

@(private)
put_rows :: proc(w: ^Writer, rows: []lv.Step_Row) {
	put(w, "[")
	for row, i in rows {
		if i > 0 { put(w, ",") }
		put(w, `{"executionId":"`)
		put_uint(w, u64(row.execution))
		put(w, `","status":"`)
		put(w, lv.disposition_label(row.disposition))
		put(w, `","stepId":`)
		put_uint(w, u64(row.step))
		put(w, "}")
	}
	put(w, "]")
}

@(private)
put_gates :: proc(w: ^Writer, gates: []lv.Gate_Row) {
	put(w, "[")
	for gate, i in gates {
		if i > 0 { put(w, ",") }
		put(w, `{"decision":"`)
		put(w, lv.decision_label(gate.decision))
		put(w, `","executionId":"`)
		put_uint(w, u64(gate.execution))
		put(w, `","stepId":`)
		put_uint(w, u64(gate.step))
		put(w, "}")
	}
	put(w, "]")
}

@(private)
put_quoted_uint :: proc(w: ^Writer, value: u64) {
	put(w, `"`)
	put_uint(w, value)
	put(w, `"`)
}

@(private)
put_snapshot :: proc(w: ^Writer, s: ^lv.Session) {
	put(w, `{"executions":`)
	put_rows(w, s.rows[:s.n_rows])
	put(w, `,"revision":`)
	put_quoted_uint(w, s.revision)
	put(w, `,"sessionId":`)
	put_quoted_uint(w, s.id)
	put(w, `,"status":"`)
	put(w, lv.status_label(s.status))
	put(w, `","workflowId":"`)
	put_hex(w, s.contract.definition)
	put(w, `"}`)
}

@(private)
put_evidence :: proc(w: ^Writer, s: ^lv.Session) {
	put(w, `{"gates":[],"manifestId":`)
	put_quoted_uint(w, s.id)
	put(w, `,"revision":`)
	put_quoted_uint(w, s.revision)
	put(w, `,"schemaVersion":1,"sessionId":`)
	put_quoted_uint(w, s.id)
	put(w, `,"steps":`)
	put_rows(w, s.rows[:s.n_rows])
	put(w, `,"verification":[],"workflowId":"`)
	put_hex(w, s.contract.definition)
	put(w, `"}`)
}

@(private)
put_summary_row :: proc(w: ^Writer, s: ^lv.Session) {
	accepted, passed, rejected: u64
	for gate in s.gates[:s.n_gates] {
		switch gate.decision {
		case .Accepted: accepted += 1
		case .Passed: passed += 1
		case .Rejected: rejected += 1
		}
	}
	put(w, `{"gateOutcomes":`)
	put_gates(w, s.gates[:s.n_gates])
	put(w, `,"gateSummary":{"accepted":`)
	put_uint(w, accepted)
	put(w, `,"passed":`)
	put_uint(w, passed)
	put(w, `,"rejected":`)
	put_uint(w, rejected)
	put(w, `},"revision":`)
	put_quoted_uint(w, s.revision)
	put(w, `,"sessionId":`)
	put_quoted_uint(w, s.id)
	put(w, `,"sessionStatus":"`)
	put(w, lv.status_label(s.status))
	put(w, `","workflowId":"`)
	put_hex(w, s.contract.definition)
	put(w, `"}`)
}

@(private)
put_page :: proc(w: ^Writer, page: ^Page, output: Output) {
	switch output {
	case .Table:
		put(w, "SESSION\tWORKFLOW\tSTATUS\tGATES\n")
		for index in page.selected[:page.n] {
			s := page.sessions[index]
			put_uint(w, s.id)
			put(w, "\t")
			put_hex(w, s.contract.definition)
			put(w, "\t")
			put(w, lv.status_label(s.status))
			put(w, "\t")
			put_uint(w, u64(s.n_gates))
			put(w, "\n")
		}
	case .Json:
		put(w, `{"sessions":[`)
		for index, i in page.selected[:page.n] {
			if i > 0 { put(w, ",") }
			put_summary_row(w, page.sessions[index])
		}
		put(w, "]}\n")
	case .Default:
		put(w, "[")
		for index, i in page.selected[:page.n] {
			s := page.sessions[index]
			if i > 0 { put(w, ",") }
			put(w, "[")
			put_snapshot(w, s)
			put(w, ",")
			put_gates(w, s.gates[:s.n_gates])
			put(w, "]")
		}
		put(w, "]\n")
	}
}

// Stage one answer privately. code is the exit the answer carries once published.
@(private)
render :: proc(p: ^Publication, req: ^Request, out: []u8) -> (n, code: int, ok: bool) {
	w := Writer{buf = out}
	switch req.verb {
	case .Status:
		put_snapshot(&w, &p.sessions[0])
		put(&w, "\n")
	case .Evidence:
		put_evidence(&w, &p.sessions[0])
		put(&w, "\n")
	case .Gates:
		gates: [lv.MAX_GATES]lv.Gate_Row
		count := gate_select(&p.sessions[0], req.selector, &gates)
		put_gates(&w, gates[:count])
		put(&w, "\n")
		if req.check { code = gate_exit(gates[:count], req.selector) }
	case .List, .History, .Stats:
		page: Page
		if !pub_page(p, req.filter, &page) { return 0, 0, false }
		if req.verb == .Stats {
			put(&w, `{"gates":`)
			put_uint(&w, u64(page.gates))
			put(&w, `,"sessions":`)
			put_uint(&w, u64(page.count))
			put(&w, "}\n")
		} else {
			put_page(&w, &page, req.output)
		}
	}
	return w.n, code, !w.full
}
