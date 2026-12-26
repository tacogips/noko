#+test
#+build darwin
package tui

// The answer of the Needs You screen with a synthetic child in place of this
// program: no terminal, profile or store.

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import tc "../tuicontrol"

// What the source was asked, and the shell script it answers with.
// lifetime: owned by the test frame, which outlives the view that borrows it.
@(private = "file")
Answering :: struct {
	script: string,
	asked:  int,
	id:     [tc.SUBJECT_BYTES]u8,
	id_n:   int,
	stamp:  u64,
}

@(private = "file")
answer_command :: proc(user: rawptr, _: tc.Act, id: string, stamp: u64, _: string, a: mem.Allocator) -> (args: []string, ok: bool) {
	q := (^Answering)(user)
	q.asked += 1
	q.id_n = copy(q.id[:], id)
	q.stamp = stamp
	list, err := make([]string, 2, a)
	if err != nil {return}
	list[0], list[1] = "-c", q.script
	return list, true
}

@(test)
an_answer_is_sent_only_when_its_child_ends_well :: proc(t: ^testing.T) {
	Row :: struct {
		script:  string,
		program: cstring,
		stolen:  bool, // another waiter reaps the child first
		says:    string,
	}
	UNKNOWN :: "answer: the result is unknown; see the list"
	rows := [6]Row {
		{"exit 1", "/bin/sh", false, "answer: failed with status 1; see the list"},
		{"echo half done >&2; kill -KILL $$", "/bin/sh", false, UNKNOWN},
		{"exit 0", "/bin/sh", true, UNKNOWN},
		{"echo grant refused >&2; exit 3", "/bin/sh", false, "answer: grant refused"},
		{"exit 0", "/bin/sh", false, ANSWER_SENT},
		{"exit 0", "/nonexistent/noko-answer", false, ""},
	}
	for row in rows {
		v := new(Desk_View)
		defer free(v)
		asked := Answering{script = row.script}
		v.source = {user = &asked, command = answer_command}
		v.program = row.program
		subject, made := tc.subject_make("7", 42)
		testing.expect(t, made)
		// The decision the operator takes: arm, see the whole prompt, confirm.
		testing.expect(t, tc.desk_arm(&v.core, .Answer_Yes, subject, true, true))
		tc.desk_drawn(&v.core, true)
		desk_commit(v, true)
		testing.expect_value(t, asked.asked, 1)
		testing.expect_value(t, string(asked.id[:asked.id_n]), "7")
		testing.expect_value(t, asked.stamp, u64(42))

		refused := row.says == ""
		if refused {
			testing.expect(t, !v.children[0].live)
			testing.expect_value(t, v.core.notice, tc.Desk_Notice.Not_Started)
			testing.expect_value(t, v.core.children[0].act, tc.Act.None)
			testing.expect_value(t, desk_status(v), "")
			continue
		}
		testing.expect(t, v.children[0].live)
		testing.expect_value(t, desk_status(v), ANSWER_PENDING)
		// Moving on does not end the pending state.
		desk_quiet(v)
		testing.expect_value(t, desk_status(v), ANSWER_PENDING)
		if row.stolen {
			status: i32
			for posix.waitpid(v.children[0].pid, &status, {}) < 0 && posix.errno() == .EINTR {}
		}
		v.stale = false
		started := time.tick_now()
		for v.children[0].live && time.tick_since(started) < 30 * time.Second {
			desk_children(v)
			time.sleep(time.Millisecond)
		}
		if !testing.expect(t, !v.children[0].live, row.script) {return}
		testing.expect_value(t, desk_status(v), row.says)
		testing.expect(t, strings.contains(row.says, "answer sent") == (row.says == ANSWER_SENT))
		testing.expect_value(t, v.core.children[0].act, tc.Act.None)
		testing.expect(t, v.stale)
		desk_children(v)
		testing.expect_value(t, asked.asked, 1)
	}
}
