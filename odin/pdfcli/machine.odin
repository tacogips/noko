package pdfcli

// Pure transitions of the command (design section 13, Lean `step`).
//
// A call in a phase not listed refuses: it returns false and changes nothing
// except `faults`, which saturates at 255. Counters are incremented, never
// assigned, so "at most one open, load and publication" is a fact about the
// phase order.

machine_init :: proc "contextless" () -> Machine {
	return Machine{}
}

@(private)
refuse :: proc "contextless" (m: ^Machine) -> bool {
	if m.faults < 255 {
		m.faults += 1
	}
	return false
}

@(private)
to_report :: proc "contextless" (m: ^Machine, s: Stop) {
	m.phase = .Report
	m.stop = s
}

// The guard of an accepted Run decision (design review R4).
@(private)
run_ok :: proc "contextless" (r: Request) -> bool {
	if r.command == .None || r.max_text_bytes < 1 || r.max_text_bytes > MAX_TEXT_BYTES {
		return false
	}
	if r.command == .Info || r.command == .Outline {
		return r.selection.all && r.selection.count == 0
	}
	return selection_ok(r.selection)
}

machine_decide :: proc "contextless" (m: ^Machine, d: Decision) -> bool {
	if m.phase != .Start {
		return refuse(m)
	}
	switch d.kind {
	case .Help:
		m.phase = .Report
		m.stop = .Help
		m.stdout = .Help
	case .Usage:
		// A forged usage decision can never carry Help, Completed or a later stop.
		to_report(m, d.stop if usage_stop(d.stop) else Stop.Internal)
	case .Run:
		if run_ok(d.request) {
			m.phase = .Need_Input
			m.command = d.request.command
			m.selection = d.request.selection
		} else {
			to_report(m, .Internal)
		}
	}
	return true
}

// `bytes` is the length of the accepted snapshot; `header` says whether
// "%PDF-" starts within the first 1024 bytes.
machine_snapshot :: proc "contextless" (m: ^Machine, status: Snapshot_Status, bytes: u64, header: bool) -> bool {
	if m.phase != .Need_Input {
		return refuse(m)
	}
	m.opens += 1
	switch status {
	case .Ok:
		if bytes < 1 || bytes > MAX_INPUT_BYTES {
			to_report(m, .Internal)
		} else if header {
			m.phase = .Loaded
		} else {
			to_report(m, .Invalid_Pdf)
		}
	case .Open_Failed:
		to_report(m, .Open_Failed)
	case .Not_Regular:
		to_report(m, .Not_Regular)
	case .Empty:
		to_report(m, .Input_Empty)
	case .Too_Large:
		to_report(m, .Input_Too_Large)
	case .No_Memory:
		to_report(m, .No_Memory)
	case .Read_Failed:
		to_report(m, .Read_Failed)
	case .Changed:
		to_report(m, .Input_Changed)
	}
	return true
}

machine_loaded :: proc "contextless" (m: ^Machine, status: Load_Status, page_count: u64) -> bool {
	if m.phase != .Loaded {
		return refuse(m)
	}
	m.loads += 1
	switch status {
	case .Invalid:
		to_report(m, .Invalid_Pdf)
	case .Encrypted:
		to_report(m, .Encrypted)
	case .No_Memory:
		to_report(m, .No_Memory)
	case .Ok:
		if page_count == 0 {
			to_report(m, .Invalid_Pdf)
		} else if page_count > MAX_DOC_PAGES {
			to_report(m, .Too_Many_Pages)
		} else if m.command == .Info || m.command == .Outline {
			m.phase = .Ready
			m.page_count = u32(page_count)
			m.selected = 0
		} else {
			r, stop := resolve(m.selection, u32(page_count))
			if stop != .None {
				to_report(m, stop)
			} else {
				m.phase = .Ready
				m.page_count = u32(page_count)
				m.selected = r.total
				m.resolved = r
			}
		}
	}
	return true
}

machine_rendered :: proc "contextless" (m: ^Machine, status: Render_Status) -> bool {
	if m.phase != .Ready {
		return refuse(m)
	}
	switch status {
	case .Ok:
		m.phase = .Report
		m.stop = .Completed
		m.stdout = .Result
	case .Geometry_Invalid:
		to_report(m, .Geometry_Invalid)
	case .Native_Failed:
		to_report(m, .Native_Failed)
	case .No_Memory:
		to_report(m, .No_Memory)
	case .Outline_Limit:
		to_report(m, .Outline_Limit)
	}
	return true
}

// Called exactly once in every Report; `stdout_ok` is true when nothing was written.
machine_written :: proc "contextless" (m: ^Machine, stdout_ok: bool) -> bool {
	if m.phase != .Report {
		return refuse(m)
	}
	if m.stdout != .None {
		m.publications += 1
		if !stdout_ok {
			m.stop = .Output_Failed
		}
	}
	m.phase = .Done
	return true
}

machine_exit :: proc "contextless" (m: ^Machine) -> (code: int, done: bool) {
	if m.phase != .Done {
		return 1, false
	}
	return exit_code(m.stop), true
}
