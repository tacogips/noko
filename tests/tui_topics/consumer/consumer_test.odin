package consumer

// Public behaviour of the topic and Needs You screens of `noko tui`: the key
// decoding, the pure limits, whole sessions against a recording host and a fake
// source, and the two store readers. Expected values come from
// docs/migration/noko-tui-topics.md, section 8.1. No process is started.

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import ui "../../../vendor/neko"
import dstore "../../../odin/delegate/store"
import input "../../../odin/terminalinput"
import tc "../../../odin/tuicontrol"
import tui "../../../odin/tui"
import wb "../../../odin/workboard"
import workstore "../../../odin/workboard/store"

// --- keys ------------------------------------------------------------------

// Every key and effect that one stream produced. Other and None are left out.
Decoded :: struct {
	keys:     [64]input.Desk_Key,
	effects:  [64]input.Effect,
	key_n:    int,
	effect_n: int,
}

note :: proc(d: ^Decoded, effect: input.Effect, key: input.Desk_Key) {
	if effect != .None && d.effect_n < len(d.effects) {
		d.effects[d.effect_n] = effect
		d.effect_n += 1
	}
	if key != .Other && d.key_n < len(d.keys) {
		d.keys[d.key_n] = key
		d.key_n += 1
	}
}

// One read: the clock once, then its bytes, as the session loop does.
feed :: proc(s: ^input.Desk_State, d: ^Decoded, part: string, now: i64) {
	effect, key := input.desk_tick(s, now)
	note(d, effect, key)
	for i in 0 ..< len(part) {
		effect, key = input.desk_step(s, part[i], now)
		note(d, effect, key)
	}
}

@(test)
late_escape_tail_is_no_key :: proc(t: ^testing.T) {
	for tail in ([]string{"[B", "[1;2c"}) {
		s: input.Desk_State
		d: Decoded
		feed(&s, &d, "\x1b", 0)
		feed(&s, &d, "", 600)
		feed(&s, &d, tail, 600)
		testing.expectf(t, d.key_n == 1 && d.keys[0] == .Back, "%q: %d keys, first %v", tail, d.key_n, d.keys[0])
		testing.expectf(t, s.fault == .None, "%q faulted", tail)
	}
}

@(test)
late_paste_stays_a_paste :: proc(t: ^testing.T) {
	s: input.Desk_State
	d: Decoded
	feed(&s, &d, "\x1b", 0)
	feed(&s, &d, "", 600)
	feed(&s, &d, "[200~yca", 600)
	feed(&s, &d, "\x1b[201~", 600)
	// Back is the lone escape itself; nothing that follows is a key.
	testing.expect_value(t, d.key_n, 1)
	testing.expect_value(t, d.keys[0], input.Desk_Key.Back)
	testing.expect_value(t, d.effect_n, 1)
	testing.expect_value(t, d.effects[0], input.Effect.Redraw)
	testing.expect_value(t, s.notice, input.Notice.Paste_Ignored)
}

@(test)
every_split_is_equal :: proc(t: ^testing.T) {
	for stream in ([]string{"\x1b[1;2c", "\x1bOa", "\x1b[200~y\x1b[201~"}) {
		for cut in 0 ..= len(stream) {
			for pause in ([]i64{0, 600}) {
				s: input.Desk_State
				d: Decoded
				feed(&s, &d, stream[:cut], 0)
				feed(&s, &d, "", pause)
				feed(&s, &d, stream[cut:], pause)
				for key in d.keys[:d.key_n] {
					acts := key == .Cancel || key == .Confirm || key == .Yes || key == .No
					testing.expectf(t, !acts, "%q cut %d pause %d gave %v", stream, cut, pause, key)
				}
				testing.expectf(t, s.fault == .None, "%q cut %d pause %d faulted", stream, cut, pause)
			}
		}
	}
}

@(test)
draft_keys :: proc(t: ^testing.T) {
	s: input.Desk_State
	d: Decoded
	feed(&s, &d, "m", 0)
	testing.expect(t, d.key_n == 1 && d.keys[0] == .Message)
	input.desk_edit(&s)
	d = {}
	feed(&s, &d, "ayc/", 0)
	testing.expect_value(t, d.key_n, 0)
	testing.expect_value(t, input.draft(&s), "ayc/")
	feed(&s, &d, "\t\r", 0)
	testing.expect(t, d.key_n == 2 && d.keys[0] == .Line && d.keys[1] == .Submit)
	testing.expect_value(t, input.draft(&s), "ayc/")
	feed(&s, &d, "\x1b[200~a\nb\x1b[201~", 0)
	testing.expect_value(t, s.notice, input.Notice.Paste_Rejected)
	testing.expect_value(t, input.draft(&s), "ayc/")
}

// --- pure limits -------------------------------------------------------------

@(test)
expiry_boundaries :: proc(t: ^testing.T) {
	// wb.proposal_decide calls a proposal expired from an age of 86400 s, and
	// never while the clock is behind its creation.
	cases := [][3]i64{
		{1000, 999, 86400},
		{1000, 1000, 86400},
		{1000, 87399, 1},
		{1000, 87400, 0},
		{min(i64), max(i64), 0},
	}
	for c in cases {
		testing.expect_value(t, tc.expiry_left(c[0], c[1], wb.PROPOSAL_EXPIRY_SECONDS), c[2])
	}
}

@(test)
subject_limits :: proc(t: ^testing.T) {
	long: [129]u8
	for &b in long {b = 'a'}
	_, ok := tc.subject_make("", 1)
	testing.expect(t, !ok)
	_, ok = tc.subject_make(string(long[:]), 1)
	testing.expect(t, !ok)
	s, kept := tc.subject_make(string(long[:128]), 7)
	testing.expect(t, kept && s.used == 128 && s.stamp == 7)
}

// --- whole sessions ----------------------------------------------------------

// The session loop, a host that replays reads, and a source with one row.
Fake :: struct {
	reads:     []string, // "q" once they are used up
	at:        int,
	clock:     i64,
	change_at: int, // the read that changes the row, -1 for none
	stamp:     u64,
	// Host faults.
	fail_size, fail_draw, fail_read, fail_list: bool,
	opens, closes, ons, offs:                   int,
	saw_changed, saw_unreadable:                bool,
	// Source calls.
	acts, commands:   int,
	commands_at_read: [16]int, // the count when read i was asked for
	acted_id:         [8]u8,
	acted_n:          int,
	screen:           tui.Desk_Screen,
}

fake_open :: proc(user: rawptr) -> bool {
	(^Fake)(user).opens += 1
	return true
}

fake_close :: proc(user: rawptr) -> bool {
	(^Fake)(user).closes += 1
	return true
}

fake_write :: proc(user: rawptr, data: []byte) -> (int, bool) {
	f := (^Fake)(user)
	if string(data) == tui.PASTE_ON {f.ons += 1}
	if string(data) == tui.PASTE_OFF {f.offs += 1}
	return len(data), false
}

fake_size :: proc(user: rawptr) -> (int, int, bool) {
	return 80, 12, !(^Fake)(user).fail_size
}

fake_draw :: proc(user: rawptr, screen: ^ui.Screen) -> bool {
	f := (^Fake)(user)
	if f.fail_draw {return false}
	for y in 0 ..< screen.height {
		line: [320]u8
		n := 0
		for x in 0 ..< screen.width {
			cell := &screen.current[y * screen.width + x]
			if cell.span == 1 {continue}
			if cell.n == 0 {
				n += copy(line[n:], " ")
			} else {
				n += copy(line[n:], cell.bytes[:cell.n])
			}
		}
		text := string(line[:n])
		if strings.contains(text, "it changed; nothing was done") {f.saw_changed = true}
		if strings.contains(text, "cannot be read") {f.saw_unreadable = true}
	}
	return true
}

READS_PAST_SCRIPT :: 4

fake_read :: proc(user: rawptr, dst: []byte) -> (int, bool) {
	f := (^Fake)(user)
	if f.fail_read {return 0, false}
	if f.at < len(f.commands_at_read) {f.commands_at_read[f.at] = f.commands}
	data := "q"
	if f.at < len(f.reads) {data = f.reads[f.at]}
	// Past the script q must end the desk. A session that keeps reading fails.
	if f.at >= len(f.reads) + READS_PAST_SCRIPT {return 0, false}
	if f.at == f.change_at {
		// Past the poll time, so the row is read again after this read.
		f.stamp = 2
		f.clock += 3000
	}
	f.at += 1
	return copy(dst, data), true
}

fake_waiting :: proc(user: rawptr) -> bool {
	return false
}

fake_now :: proc(user: rawptr) -> i64 {
	return (^Fake)(user).clock
}

fake_list :: proc(user: rawptr, screen: tui.Desk_Screen, topic: string, _: tui.Desk_Answers, a: mem.Allocator) -> (rows: []tui.Desk_Row, warning: string, ok: bool) {
	f := (^Fake)(user)
	if f.fail_list {return nil, "", false}
	if screen != .Needs_You {return nil, "", true}
	out, err := make([]tui.Desk_Row, 1, a)
	if err != nil {return nil, "", false}
	out[0] = {kind = .Approval, id = "p-1", state = "approval", text = "drone d", stamp = f.stamp, created = 1000, eligible = true}
	return out, "", true
}

fake_detail :: proc(user: rawptr, row: tui.Desk_Row, a: mem.Allocator) -> (string, bool) {
	return "drone d\n\n{}", true
}

fake_act :: proc(user: rawptr, act: tc.Act, id: string) -> tui.Desk_Done {
	f := (^Fake)(user)
	if act == .Approve {
		f.acts += 1
		f.acted_n = copy(f.acted_id[:], id)
	}
	return .Ok
}

// Counts and refuses, so no process is started.
fake_command :: proc(user: rawptr, act: tc.Act, id: string, stamp: u64, message: string, a: mem.Allocator) -> ([]string, bool) {
	(^Fake)(user).commands += 1
	return nil, false
}

fake_unix :: proc() -> i64 {
	return 1000
}

session :: proc(f: ^Fake) -> bool {
	host := tui.Host{
		user = f, open = fake_open, write = fake_write, size = fake_size, read = fake_read,
		draw = fake_draw, now = fake_now, close = fake_close, waiting = fake_waiting,
	}
	source := tui.Desk_Source{
		user = f, permitted = true, list = fake_list, detail = fake_detail,
		act = fake_act, command = fake_command, unix_now = fake_unix,
	}
	topic := "topic:general" if f.screen == .Topic else ""
	return tui.run_desk(host, source, f.screen, topic)
}

@(test)
desk_confirms_only_the_shown_subject :: proc(t: ^testing.T) {
	// Open, ask to approve, one idle read, confirm.
	reads := []string{"\r", "a", "", "y"}
	{
		f := Fake{reads = reads, change_at = -1, stamp = 1, screen = .Needs_You}
		testing.expect(t, session(&f))
		testing.expect_value(t, f.acts, 1)
		testing.expect_value(t, string(f.acted_id[:f.acted_n]), "p-1")
		testing.expect(t, !f.saw_changed)
	}
	{
		// The row changes its stamp between the prompt and the y.
		f := Fake{reads = reads, change_at = 2, stamp = 1, screen = .Needs_You}
		testing.expect(t, session(&f))
		testing.expect_value(t, f.acts, 0)
		testing.expect(t, f.saw_changed)
	}
}

@(test)
desk_sends_once :: proc(t: ^testing.T) {
	f := Fake{reads = []string{"m", "hi", "\rx", "\r", "\x07"}, change_at = -1, screen = .Topic}
	testing.expect(t, session(&f))
	// Enter came with another byte, then alone.
	testing.expect_value(t, f.commands_at_read[3], 0)
	testing.expect_value(t, f.commands, 1)
}

@(test)
desk_restores_the_terminal :: proc(t: ^testing.T) {
	faults := []Fake{
		{change_at = -1, fail_read = true},
		{change_at = -1, fail_draw = true},
		{change_at = -1, fail_size = true},
		{change_at = -1, fail_list = true},
	}
	for &f, i in faults {
		ran := session(&f)
		// Only an unreadable list is survived: it is shown and q quits.
		testing.expectf(t, ran == (i == 3), "fault %d: %v", i, ran)
		testing.expectf(t, f.opens == 1 && f.ons == 1 && f.offs == 1 && f.closes == 1,
		                "fault %d: open %d on %d off %d close %d", i, f.opens, f.ons, f.offs, f.closes)
		testing.expectf(t, f.saw_unreadable == (i == 3), "fault %d: warning %v", i, f.saw_unreadable)
	}
}

// --- stores --------------------------------------------------------------

// A new private folder with its links resolved. The caller removes it.
private_dir :: proc(t: ^testing.T) -> string {
	made, err := os.make_directory_temp("", "tui-topics-*", context.allocator)
	testing.expect(t, err == nil)
	defer delete(made)
	buf: [posix.PATH_MAX]u8
	name := strings.clone_to_cstring(made, context.temp_allocator)
	real := posix.realpath(name, raw_data(buf[:]))
	testing.expect(t, real != nil)
	path := strings.clone(string(real))
	mode_700(path)
	return path
}

mode_700 :: proc(path: string) {
	_ = posix.chmod(strings.clone_to_cstring(path, context.temp_allocator), transmute(posix.mode_t)u16(0o700))
}

drop :: proc(path: string) {
	_ = os.remove_all(path)
	delete(path)
}

under :: proc(root, leaf: string) -> string {
	return strings.concatenate({root, "/", leaf}, context.temp_allocator)
}

add_drone :: proc(t: ^testing.T, s: ^dstore.Store, id, topic, message: string) {
	r := dstore.Record{id = id, topic = topic, working_dir = "/w", model = "m", agent = .Claude_Code, started_ms = 1000, deadline_ms = 1000}
	r.access = {.Danger_Full_Access, .Default}
	_, status := dstore.insert(s, r, {message, "/bin/agent", "/h"}, .Queued)
	testing.expect_value(t, status, dstore.Status.Ok)
}

@(test)
timeline_reads :: proc(t: ^testing.T) {
	root := private_dir(t)
	defer drop(root)
	fd := posix.open(strings.clone_to_cstring(root, context.temp_allocator), {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	testing.expect(t, fd >= 0)
	defer posix.close(fd)
	s, opened := dstore.open(i32(fd), root, .Create)
	testing.expect_value(t, opened, dstore.Status.Ok)
	defer dstore.close(&s)

	// 401 characters of two bytes each: the start is counted in characters.
	long := strings.repeat("é", 401, context.temp_allocator)
	add_drone(t, &s, "a1", "topic:general", "first\nmessage")
	add_drone(t, &s, "a2", "topic:other", "elsewhere")
	add_drone(t, &s, "a3", "topic:general", long)

	rows, more, status := dstore.timeline(&s, "topic:general", 1)
	testing.expect(t, status == .Ok && more && len(rows) == 1)
	if len(rows) == 1 {
		testing.expect_value(t, rows[0].id, "a3")
		testing.expect_value(t, len(rows[0].start), 800)
		testing.expect(t, strings.has_prefix(long, rows[0].start))
	}
	rows, more, status = dstore.timeline(&s, "topic:general", 10)
	testing.expect(t, status == .Ok && !more && len(rows) == 2)
	if len(rows) == 2 {
		testing.expect(t, rows[0].id == "a1" && rows[1].id == "a3")
		testing.expect_value(t, rows[0].start, "first\nmessage")
	}
	message, got := dstore.message(&s, "a1")
	testing.expect(t, got == .Ok && message == "first\nmessage")
	message, got = dstore.message(&s, "a3")
	testing.expect(t, got == .Ok && message == long)

	counts, listed := dstore.topics(&s, 10)
	testing.expect(t, listed == .Ok && len(counts) == 2)
	if len(counts) == 2 {
		testing.expect_value(t, counts[0], dstore.Topic_Row{"topic:general", 2, 2})
		testing.expect_value(t, counts[1], dstore.Topic_Row{"topic:other", 1, 1})
	}
}

seed :: proc(t: ^testing.T, root, id, preview: string, created: i64) {
	why := workstore.proposal_seed_store(root, id, "drone", "digest", preview, created, "local")
	testing.expect_value(t, why, wb.Proposal_Error.None)
}

@(test)
proposals_listed :: proc(t: ^testing.T) {
	root := private_dir(t)
	defer drop(root)
	NOW :: i64(1_000_000)
	seed(t, root, "p-new", "{}", NOW)
	seed(t, root, "p-old", "{}", NOW - 86399)
	seed(t, root, "p-expired", "{}", NOW - 86400)
	seed(t, root, "p-rejected", "{}", NOW - 10)
	decided := workstore.proposal_decide_store(root, "p-rejected", .Reject, NOW)
	testing.expect_value(t, decided.err, wb.Proposal_Error.None)

	database := under(root, "bot/orchestrator.sqlite")
	before, e1 := os.read_entire_file(database, context.temp_allocator)
	testing.expect(t, e1 == nil && len(before) > 0)

	arena: [64 * 1024]u8
	backing: mem.Arena
	mem.arena_init(&backing, arena[:])
	rows, hidden, more, why := workstore.proposal_list_store(root, NOW, mem.arena_allocator(&backing))
	testing.expect_value(t, why, wb.Proposal_Error.None)
	testing.expect(t, hidden == 0 && !more)
	testing.expect_value(t, len(rows), 2)
	if len(rows) == 2 {
		testing.expect(t, rows[0].id == "p-old" && rows[1].id == "p-new")
		testing.expect(t, rows[0].whole && rows[0].preview == "{}" && rows[0].created_at == NOW - 86399)
	}
	after, e2 := os.read_entire_file(database, context.temp_allocator)
	testing.expect(t, e2 == nil && string(after) == string(before))
}

@(test)
proposals_absent_and_unsafe :: proc(t: ^testing.T) {
	root := private_dir(t)
	defer drop(root)
	arena := make([]u8, 256 * 1024)
	defer delete(arena)
	backing: mem.Arena
	mem.arena_init(&backing, arena)
	a := mem.arena_allocator(&backing)

	missing := under(root, "missing")
	rows, _, _, why := workstore.proposal_list_store(missing, 1000, a)
	testing.expect(t, why == .None && len(rows) == 0)
	testing.expect(t, !os.exists(missing))
	rows, _, _, why = workstore.proposal_list_store(root, 1000, a)
	testing.expect(t, why == .None && len(rows) == 0)
	testing.expect(t, !os.exists(under(root, "bot")))

	long := strings.repeat("a", 65537, context.temp_allocator)
	seed(t, root, "p-long", long, 1000)
	rows, _, _, why = workstore.proposal_list_store(root, 1000, a)
	testing.expect(t, why == .None && len(rows) == 1)
	if len(rows) == 1 {testing.expect(t, !rows[0].whole && rows[0].preview == "")}

	bot := strings.clone_to_cstring(under(root, "bot"), context.temp_allocator)
	testing.expect(t, posix.chmod(bot, transmute(posix.mode_t)u16(0o755)) == .OK)
	rows, _, _, why = workstore.proposal_list_store(root, 1000, a)
	testing.expect_value(t, why, wb.Proposal_Error.Unsafe_Store)
	testing.expect_value(t, len(rows), 0)
}
