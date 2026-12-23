// Separate consumer of the public decisions. Each argument is one recorded step
// of one trace, comma separated in the order of replay_check.py FIELDS.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import th "../../../odin/taskhandover"

FIELD_COUNT :: 32

Field :: enum {
	Op,
	Prior_Phase,
	Current,
	Root_Same,
	Receipt_Same,
	Attempt_Same,
	Live_Ok,
	Request_Same,
	Decision,
	Packet_Count,
	Flag,
	At_A,
	Id_A,
	At_B,
	Id_B,
	Presence,
	Confirmed,
	Submitted,
	Identified,
	Mutating,
	Profile,
	Root_Name,
	Has_Current,
	Same_Attempt,
	Prior_Terminal,
	Run_Used,
	Generation_Now,
	Expected_Generation,
	Visible_Tasks,
	Terminal_B,
	Supplied,
	Screen_Trait,
}

decision_name :: proc(d: th.Decision) -> string {
	switch d {
	case .Conflict: return "Conflict"
	case .Apply:    return "Apply"
	case .Replay:   return "Replay"
	case .Absent:   return "Absent"
	}
	return ""
}

profile_of :: proc(name: string) -> th.Profile {
	switch name {
	case "Request":  return .Request
	case "Packet":   return .Packet
	case "Awaiting": return .Awaiting
	}
	return .None
}

flag :: proc(s: string) -> bool {
	return s == "true"
}

small :: proc(s: string) -> (v: int) {
	for i in 0 ..< len(s) {
		v = v * 10 + int(s[i] - '0')
	}
	return
}

// The stored fence and a live view that differs only where the step says so.
fixture :: proc(f: []string) -> (row: th.Row, live: th.Live) {
	fence := th.Fence{root_device = 1, root_inode = 2, run_id = 3, generation = 1, park_revision = 4, head_revision = 4}
	fence.question[0] = 'a'
	row = {phase = th.Phase(small(f[Field.Prior_Phase])), current = flag(f[Field.Current]), fence = fence}
	live = {fence = fence, pending = flag(f[Field.Live_Ok]), sole_reserved = true, in_budget = true}
	if !flag(f[Field.Root_Same]) {live.fence.root_inode += 1}
	if !flag(f[Field.Receipt_Same]) {live.fence.head_chain[0] = 1}
	if !flag(f[Field.Attempt_Same]) {live.fence.question[0] = 'b'}
	return
}

main :: proc() {
	packets := 0
	if len(os.args) < 2 {os.exit(2)}
	for line, index in os.args[1:] {
		f, err := strings.split(line, ",", context.temp_allocator)
		if err != nil || len(f) != FIELD_COUNT {os.exit(2)}
		ok := true
		switch f[Field.Op] {
		case "init":
			packets = 0
		case "request":
			row, live := fixture(f)
			ok = decision_name(th.decide_request(row, live)) == f[Field.Decision]
		case "seal":
			row, live := fixture(f)
			d := th.decide_seal(row, live, flag(f[Field.Request_Same]))
			if d == .Apply {packets += 1}
			ok = decision_name(d) == f[Field.Decision]
		case "order":
			ok = th.newer(f[Field.At_A], f[Field.Id_A], f[Field.At_B], f[Field.Id_B]) == flag(f[Field.Flag])
		case "answer":
			ok = th.needs_answer(flag(f[Field.Presence]), flag(f[Field.Confirmed]), flag(f[Field.Submitted])) == flag(f[Field.Flag])
		case "grant":
			ok = th.admit(profile_of(f[Field.Profile]), flag(f[Field.Identified]), flag(f[Field.Mutating]), f[Field.Root_Name]) == flag(f[Field.Flag])
		case "bind":
			input := th.Bind {
				has_current        = flag(f[Field.Has_Current]),
				same_attempt       = flag(f[Field.Same_Attempt]),
				current_terminal   = flag(f[Field.Prior_Terminal]),
				run_used           = flag(f[Field.Run_Used]),
				live               = flag(f[Field.Live_Ok]),
				current_generation = u64(small(f[Field.Generation_Now])),
				expected           = u64(small(f[Field.Expected_Generation])),
				visible_tasks      = small(f[Field.Visible_Tasks]),
			}
			ok = decision_name(th.decide_bind(input)) == f[Field.Decision]
		case "select":
			candidates := []th.Candidate {
				{task_id = "t-a", handover_id = f[Field.Id_A], created_at = f[Field.At_A], current = true},
				{
					task_id = "t-a",
					handover_id = f[Field.Id_B],
					created_at = f[Field.At_B],
					current = flag(f[Field.Current]),
					terminal = flag(f[Field.Terminal_B]),
					presence = flag(f[Field.Presence]),
				},
			}
			traits := []string{"screen" if flag(f[Field.Screen_Trait]) else "other"}
			order: [2]int
			listed := th.select_awaiting(candidates, flag(f[Field.Supplied]), traits, order[:])
			ok = (listed == 1) == flag(f[Field.Flag])
		case:
			os.exit(2)
		}
		if !ok || packets != small(f[Field.Packet_Count]) {
			fmt.eprintfln("diverged at step %d: %s", index, line)
			os.exit(1)
		}
	}
}
