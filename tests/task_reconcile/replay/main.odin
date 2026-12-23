#+build darwin
package main

// Replays model inputs through the public reconcile decision. stdin holds one
// "op dt" line per state and each output line is the observed state.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import tr "../../../odin/taskreconcile"

TTL :: i64(100)

World :: struct {
	active, selected:                          bool,
	expires, now:                              i64,
	pending:                                   string,
	task_fence, lease_fence, version, writes:  i64,
}

decide :: proc(w: ^World) -> tr.Decision {
	return tr.decide({
		found = w.active, expiry_valid = true, expires = {w.expires, 0}, now = {w.now, 0}, consistent = true,
		task_fence = w.task_fence, lease_fence = w.lease_fence, version = w.version, has_launch = true,
		session_readable = true, pending_cancel = w.pending == "cancel", pending_handover = w.pending == "handover",
	})
}

main :: proc() {
	input: [64 * 1024]u8
	total := 0
	for total < len(input) {
		n := posix.read(posix.STDIN_FILENO, raw_data(input[total:]), uint(len(input) - total))
		if n <= 0 {break}
		total += int(n)
	}
	w := World{active = true, expires = 150, now = 100, pending = "-", task_fence = 3, lease_fence = 4, version = 1}
	rest := string(input[:total])
	for line in strings.split_lines_iterator(&rest) {
		space := strings.index_byte(line, ' ')
		if space < 0 {os.exit(2)}
		op := line[:space]
		dt, ok := strconv.parse_i64(line[space + 1:])
		if !ok {os.exit(2)}
		reason := fmt.tprint(tr.Refusal.None)
		switch op {
		case "init":
		case "tick": w.now += dt
		case "scan", "preview": w.selected = w.active && tr.before({w.expires, 0}, {w.now, 0})
		case "renew":
			if w.active {w.expires = w.now + TTL} else {reason = fmt.tprint(tr.Refusal.Not_Found)}
		case "cancel", "handover": w.pending = "cancel" if op == "cancel" else "handover"
		case "ack": w.pending = "-"
		case "apply", "rollback":
			d := decide(&w)
			reason = fmt.tprint(d.refusal)
			if d.refusal == .None {
				if op == "rollback" {
					reason = "Rolled_Back"
				} else {
					w.active = false
					w.task_fence, w.version = d.fence, d.version
					w.writes += 1
				}
			}
		case:
			os.exit(2)
		}
		fmt.println(reason, int(w.active), w.expires, w.now, w.pending, w.task_fence, w.lease_fence, w.version, w.writes, int(w.selected))
	}
}
