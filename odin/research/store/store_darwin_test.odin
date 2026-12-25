#+test
package researchstore

import rs ".."
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// Public UUID constants of this test only.
@(private = "file")
DRONE_A :: "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a5b"
@(private = "file")
DRONE_B :: "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a5c"
@(private = "file")
DRONE_C :: "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a5d"
@(private = "file")
OWNER :: u64(7)

// A private mode 0700 folder, as open_conn requires.
@(private = "file")
folder :: proc(t: ^testing.T) -> string {
	made, err := os.make_directory_temp("", "research-store-*", context.allocator)
	testing.expect(t, err == nil)
	name := strings.clone_to_cstring(made, context.temp_allocator)
	testing.expect(t, posix.chmod(name, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	return made
}

@(private = "file")
discard :: proc(root: string) {
	_ = os.remove_all(root)
	delete(root)
}

@(private = "file")
ref_of :: proc(t: ^testing.T, text: string) -> rs.Thread_Ref {
	ref, ok := rs.thread_ref_parse(text)
	testing.expect(t, ok)
	return ref
}

@(private = "file")
ask_request :: proc(id: string) -> Request {
	return {id = id, owner = OWNER, op = .Ask, input = "ask"}
}

@(test)
drone_turns_commit_between_question_and_answer :: proc(t: ^testing.T) {
	root := folder(t)
	defer discard(root)
	ids := []string{DRONE_A, DRONE_B}

	// A new thread.
	ref := ref_of(t, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a01")
	q := ask_request("0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a11")
	testing.expect_value(t, request_begin(root, q), Error.None)
	committed := commit_ask(root, q, {
		ref = ref, topic = "topic:ops", create = true, question = "why", answer = "because",
		drones = ids, now_ms = 1,
	}, {json = "{}", body = "because"})
	testing.expect_value(t, committed, Error.None)
	s, err := load(root, OWNER, ref)
	testing.expect_value(t, err, Error.None)
	defer snapshot_release(&s)
	testing.expect_value(t, len(s.turns), 4)
	if len(s.turns) == 4 {
		roles := [4]rs.Role{.User, .DroneRef, .DroneRef, .Bot}
		texts := [4]string{"why", DRONE_A, DRONE_B, "because"}
		drones := [4]string{"", DRONE_A, DRONE_B, ""}
		for turn, i in s.turns {
			testing.expect_value(t, turn.seq, u64(i))
			testing.expect_value(t, turn.role, roles[i])
			testing.expect_value(t, turn.text, texts[i])
			testing.expect_value(t, turn.drone, drones[i])
		}
	}

	// A pending question is not stored twice.
	pending := ref_of(t, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a02")
	testing.expect_value(t, create_handoff(root, OWNER, pending, "topic:ops", "why", 1), Error.None)
	p := ask_request("0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a12")
	testing.expect_value(t, request_begin(root, p), Error.None)
	follow := commit_ask(root, p, {
		ref = pending, topic = "topic:ops", question = "why", answer = "because",
		drones = ids[:1], now_ms = 2,
	}, {json = "{}", body = "because"})
	testing.expect_value(t, follow, Error.None)
	after, aerr := load(root, OWNER, pending)
	testing.expect_value(t, aerr, Error.None)
	defer snapshot_release(&after)
	testing.expect_value(t, len(after.turns), 3)
	if len(after.turns) == 3 {
		testing.expect_value(t, after.turns[0].role, rs.Role.User)
		testing.expect_value(t, after.turns[1].role, rs.Role.DroneRef)
		testing.expect_value(t, after.turns[2].role, rs.Role.Bot)
	}
	free_all(context.temp_allocator)
}

@(test)
bad_drone_ids_write_nothing :: proc(t: ^testing.T) {
	root := folder(t)
	defer discard(root)
	ref := ref_of(t, "0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a03")
	q := ask_request("0190a1b2-c3d4-4e5f-8a9b-0c1d2e3f4a13")
	testing.expect_value(t, request_begin(root, q), Error.None)
	for drones in ([][]string{{DRONE_A, DRONE_B, DRONE_C}, {"not-a-drone"}}) {
		committed := commit_ask(root, q, {
			ref = ref, topic = "topic:ops", create = true, question = "why", answer = "because",
			drones = drones, now_ms = 1,
		}, {json = "{}", body = "because"})
		testing.expect_value(t, committed, Error.Invalid)
		_, err := load(root, OWNER, ref)
		testing.expect_value(t, err, Error.Not_Found)
	}
	free_all(context.temp_allocator)
}
