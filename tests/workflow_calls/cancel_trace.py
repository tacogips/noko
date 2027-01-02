"""Test-only driver instrumentation for workflow-call cancellation."""

from contextlib import contextmanager
from pathlib import Path
import sys

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402


DRIVER = """#+build darwin
package flowrun

import "core:os"
import "core:strings"
import "core:sys/posix"

trace_pipe :: proc(name: string, flags: posix.O_Flags) -> posix.FD {
	path := os.get_env(name, context.temp_allocator)
	if path == "" {return -1}
	cpath, err := strings.clone_to_cstring(path, context.temp_allocator)
	if err != nil {return -1}
	return posix.open(cpath, flags)
}

// This procedure is only compiled into the staged cancellation driver.
call_trace :: proc(event: string) {
	fd := trace_pipe("NOKO_CALL_EVENT_PIPE", {.WRONLY, .NONBLOCK, .CLOEXEC})
	if fd < 0 {return}
	defer posix.close(fd)
	line: [96]u8
	n := copy(line[:len(line)-1], event)
	line[n] = '\\n'
	_ = posix.write(fd, raw_data(line[:]), uint(n+1))
}

call_trace_barrier :: proc() {
	fd := trace_pipe("NOKO_CALL_RELEASE_PIPE", {.NONBLOCK, .CLOEXEC})
	if fd < 0 {return}
	defer posix.close(fd)
	call_trace("child-barrier")
	p := posix.pollfd{fd = fd, events = {.IN}}
	byte: u8
	if posix.poll(&p, 1, 45000) != 1 || posix.read(fd, &byte, 1) != 1 || byte != 'R' {
		call_trace("barrier-failed")
	}
}
"""

COORD = "odin/runhost/coordinator.odin"
VIEW = "odin/runhost/call_view_darwin.odin"
POOL = "odin/flowrun/pool_darwin.odin"
EDITS = [
    (COORD, "\tresult, successor := st.append(", """	child_cancel := record.event.op == .Stop && record.event.reason == .Cancel && s.calls.frame != nil
	if record.event.op == .Stop && record.event.reason == .Cancel {
		if child_cancel {fr.call_trace_barrier()} else {fr.call_trace("root-stop")}
	}
	result, successor := st.append("""),
    (COORD, "\t\ts.stamp = successor\n\t\ttrace_record(s, record)",
     '\t\ts.stamp = successor\n\t\tif child_cancel {fr.call_trace("child-terminal")}\n\t\ttrace_record(s, record)'),
    (COORD, "pause_and_report :: proc(s: ^Session, out: ^Report) {",
     'pause_and_report :: proc(s: ^Session, out: ^Report) {\n\tfr.call_trace("pause-drain")'),
    (COORD, "\tif adv == .Error || adv == .Unknown {\n\t\tdrain_slots(s)",
     '\tif adv == .Error || adv == .Unknown {\n\t\tfr.call_trace("loss-drain")\n\t\tdrain_slots(s)'),
    (COORD, "\t\tif sibling == .Error || sibling == .Unknown {\n\t\t\tdrain_slots(s)",
     '\t\tif sibling == .Error || sibling == .Unknown {\n\t\t\tfr.call_trace("sibling-drain")\n\t\t\tdrain_slots(s)'),
    (COORD, "drain_slots :: proc(s: ^Session) {", """drain_slots :: proc(s: ^Session) {
	if s.calls.frame == nil {fr.call_trace("root-drain-enter")}
	defer if s.calls.frame == nil {fr.call_trace("root-drain-exit")}"""),
    (VIEW, 'import "core:slice"', 'import "core:slice"\nimport fr "../flowrun"'),
    (VIEW, "\tterminal := is_terminal(s)", '\tterminal := is_terminal(s)\n\tif terminal {fr.call_trace("report-drain-site")}'),
    (VIEW, '''	if reason != .None {return "unknown"}
	if receipt.terminal.cause != .None {return cause_name(receipt.terminal.cause)}
	return "interrupted" if root_terminal else "unfinished"''',
     '''	if reason != .None {
		fr.call_trace("row-unknown")
		return "unknown"
	}
	status := "interrupted" if root_terminal else "unfinished"
	if receipt.terminal.cause != .None {status = cause_name(receipt.terminal.cause)}
	switch status {
	case "cancelled": fr.call_trace("row-cancelled")
	case "interrupted": fr.call_trace("row-interrupted")
	case: fr.call_trace("row-other")
	}
	return status'''),
    (VIEW, "\tv.calls_n = b.n", '\tfr.call_trace("report-row-ready")\n\tv.calls_n = b.n'),
    (POOL, "\thost_join(&pool.rc, job)", """	if job.eff.kind == .Workflow {call_trace("join-workflow-enter")}
	host_join(&pool.rc, job)
	if job.eff.kind == .Workflow {call_trace("join-workflow-exit")}"""),
    (POOL, "\t\t\thost_join(&pool.rc, j)", """			if j.eff.kind == .Workflow {call_trace("drain-workflow-enter")}
			host_join(&pool.rc, j)
			if j.eff.kind == .Workflow {call_trace("drain-workflow-exit")}"""),
    (POOL, "\t\teffect_pool_drain(pool)\n\t\tmem.zero_explicit",
     '\t\tcall_trace("pool-destroy-enter")\n\t\teffect_pool_drain(pool)\n\t\tcall_trace("pool-destroy-exit")\n\t\tmem.zero_explicit'),
]


@contextmanager
def instrument(tree):
    originals = {}
    driver = tree / "odin/flowrun/call_trace_darwin.odin"
    created = False
    try:
        for name, old, new in EDITS:
            source = tree / name
            current = source.read_text()
            originals.setdefault(source, current)
            fault_controls.adapt(source, old, new)
        with driver.open("x") as output:
            created = True
            output.write(DRIVER)
        yield
    finally:
        for path, content in originals.items():
            path.write_text(content)
        if created:
            driver.unlink()
