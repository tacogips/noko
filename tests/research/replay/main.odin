// Replays ITF traces of odin/research/research.qnt through the public
// production decisions. Trace text is untrusted data. Expected observations are
// decoded on their own, compared and never written into the computed state.
package main

import rs "../../../odin/research"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"

Model :: struct {
	out, receipt:                                              string,
	is_open, failed, archived, conflict, card_present:         bool,
	card_match, linked:                                        bool,
	revision, last, board_version, planned, card_edit:         i64,
	card_rev, cards, queued:                                   i64,
	slot, tag, published, publications, size:                  i64,
}

Input :: struct {
	op, source:               string,
	who, topic, rev, width:   i64,
	added, seen:              i64,
	flag, extra:              bool,
}

fail :: proc(message: string, args: ..any) -> ! {
	fmt.eprintf(message, ..args)
	fmt.eprintln()
	os.exit(1)
}

integer :: proc(state: json.Object, name: string) -> i64 {
	object, ok := state[name].(json.Object)
	if ok {
		text, tok := object["#bigint"].(json.String)
		if tok {
			value, vok := strconv.parse_i64_of_base(string(text), 10)
			if vok {return value}
		}
	}
	fail("bad integer %s", name)
}

boolean :: proc(state: json.Object, name: string) -> bool {
	value, ok := state[name].(json.Boolean)
	if !ok {fail("bad boolean %s", name)}
	return bool(value)
}

word :: proc(state: json.Object, name: string) -> string {
	value, ok := state[name].(json.String)
	if !ok {fail("bad string %s", name)}
	return string(value)
}

observed :: proc(s: json.Object) -> Model {
	return {
		out = word(s, "out"), receipt = word(s, "receipt"),
		is_open = boolean(s, "isOpen"), failed = boolean(s, "failed"), archived = boolean(s, "archived"),
		conflict = boolean(s, "conflict"), card_present = boolean(s, "cardPresent"), card_match = boolean(s, "cardMatch"),
		linked = boolean(s, "linked"), revision = integer(s, "revision"), last = integer(s, "last"),
		board_version = integer(s, "boardVersion"), planned = integer(s, "planned"), card_edit = integer(s, "cardEdit"),
		card_rev = integer(s, "cardRev"), cards = integer(s, "cards"), queued = integer(s, "queued"),
		slot = integer(s, "slot"), tag = integer(s, "tag"), published = integer(s, "published"), publications = integer(s, "publications"),
		size = integer(s, "transcriptBytes"),
	}
}

inputs :: proc(s: json.Object) -> Input {
	return {
		op = word(s, "op"), source = word(s, "inSource"), who = integer(s, "inWho"), topic = integer(s, "inTopic"),
		rev = integer(s, "inRev"), width = integer(s, "inWidth"), flag = boolean(s, "inFlag"), extra = boolean(s, "inExtra"),
		added = integer(s, "inAdded"), seen = integer(s, "inSeen"),
	}
}

admit_names := [rs.Admit_Result]string{
	.Admitted = "Admitted", .Foreign = "Foreign", .Not_Writable = "Not_Writable", .Stale = "Stale", .Overflow = "Overflow",
}
recovery_names := [rs.Recovery]string{
	.Apply = "Apply", .Replace = "Replace", .Adopt = "Adopt", .Corrupt = "Corrupt", .Indeterminate = "Indeterminate",
}
intent_names := [rs.Intent_Step]string{.Write = "Write", .Stale = "Stale", .Finished = "Finished"}
observation_names := [rs.Observation]string{
	.Wait = "Wait", .Succeed = "Succeed", .Fail = "Fail", .Stopped = "Stopped", .Not_Found = "Not_Found",
}

status_of :: proc(text: string) -> rs.Receipt_Status {
	switch text {
	case "missing": return .Missing
	case "pending": return .Pending
	case "done": return .Done
	case "failed": return .Failed
	}
	fail("unknown receipt %s", text)
}

apply :: proc(prev: Model, in_: Input) -> Model {
	m := prev
	switch in_.op {
	case "ask":
		one, _ := rs.topic_normalize("one")
		other, _ := rs.topic_normalize("two")
		if in_.who < 0 || in_.topic < 0 || in_.rev < 0 || in_.width < 0 || in_.added < 0 {fail("negative input")}
		facts := rs.Thread_Facts{
			owner = 1, topic = one, status = m.is_open ? .Open : .Closed, failed = m.failed,
			archived = m.archived, conflict = m.conflict, revision = u64(m.revision), last_seq = m.last, bytes = u64(m.size),
		}
		d := rs.admit_append(facts, {owner = u64(in_.who), topic = in_.topic == 1 ? one : other, revision = u64(in_.rev), width = u64(in_.width), added = u64(in_.added)})
		m.out = admit_names[d]
		if d == .Admitted {
			m.last += in_.width
			m.revision += 1
			m.size += in_.added
			m.receipt = "done"
		} else {
			m.receipt = "failed"
		}
	case "archive":
		m.out, m.archived = "archived", true
		m.revision += 1
	case "close":
		m.out = m.is_open ? "closed" : "repeat"
		if m.is_open {m.revision += 1}
		m.archived, m.is_open, m.receipt = true, false, "done"
	case "fail":
		m.out, m.failed = "failed", true
		m.revision += 1
	case "seed":
		m.out, m.last = "seeded", in_.rev
	case "size":
		m.out, m.size = "sized", in_.rev
	case "plan":
		m.out, m.planned, m.archived, m.conflict, m.receipt = "planned", m.board_version, true, true, "pending"
		m.revision += 1
	case "apply":
		m.out = "applied"
		m.board_version += 1
		m.card_present, m.card_edit, m.card_rev, m.card_match = true, m.board_version, 0, true
		m.cards += 1
	case "other":
		m.out = "written"
		m.board_version += 1
		m.card_present, m.card_edit, m.card_rev, m.card_match = true, m.board_version, 0, in_.flag
	case "edit":
		m.out = "edited"
		m.board_version += 1
		m.card_rev += 1
		m.card_edit = m.board_version
	case "rewind":
		m.out, m.board_version = "rewound", m.planned - 1
	case "recover":
		d := rs.recover_promotion(u64(m.planned), {
			version = u64(m.board_version), present = m.card_present, edit_version = u64(m.card_edit),
			revision = u64(m.card_rev), content_match = m.card_match,
		})
		m.out = recovery_names[d]
		if d == .Apply {
			m.board_version += 1
			m.card_present, m.card_edit, m.card_rev, m.card_match = true, m.board_version, 0, true
			m.cards += 1
		}
		if d == .Apply || d == .Adopt {
			m.planned, m.conflict, m.linked, m.receipt = -1, false, true, "done"
			m.queued += 1
		} else {
			if d == .Replace {m.card_present, m.planned = false, m.board_version}
			m.linked, m.receipt = false, "failed"
		}
	case "repeat":
		if rs.repeat_promotion(m.linked) {
			m.out, m.receipt = "linked", "done"
		} else {
			m.out = "fresh"
		}
	case "observe":
		m.out = observation_names[rs.observe_receipt(status_of(m.receipt), in_.flag, in_.extra)]
	case "claim":
		if in_.who <= 0 || in_.rev < 0 || in_.seen < 0 {fail("bad claim input")}
		// The store compares the whole intent; the model's is (slot, tag).
		unchanged := m.slot == in_.rev && m.tag == in_.seen
		when rs.MUTANT == "prior_tag_ignored" {unchanged = m.slot == in_.rev}
		d := rs.claim_intent(m.published != 0, unchanged)
		m.out = intent_names[d]
		if d == .Write {m.slot, m.tag = in_.who, in_.width}
	case "complete":
		if in_.who < 0 {fail("bad completion input")}
		same := m.slot == in_.who && m.tag == in_.width
		d := rs.complete_intent(u64(m.published), u64(m.slot), u64(in_.who), same)
		m.out = intent_names[d]
		if d == .Write {
			m.slot, m.tag, m.published = 0, 0, in_.who
			m.publications += 1
		}
	case "hit":
		m.out = rs.allow_hit(in_.source, "topic:a", in_.flag) ? "kept" : "dropped"
	case:
		fail("unknown operation %s", in_.op)
	}
	return m
}

main :: proc() {
	if len(os.args) < 2 {fail("usage: replay TRACE...")}
	for path in os.args[1:] {
		data, ok := os.read_entire_file(path, context.allocator)
		if ok != nil {fail("cannot read %s", path)}
		root, err := json.parse(data, json.DEFAULT_SPECIFICATION, true)
		if err != .None {fail("bad trace %s", path)}
		top, tok := root.(json.Object)
		if !tok {fail("bad trace %s", path)}
		states, sok := top["states"].(json.Array)
		if !sok || len(states) < 2 {fail("trace has no steps %s", path)}
		model: Model
		for value, at in states {
			state, vok := value.(json.Object)
			if !vok {fail("bad state")}
			want := observed(state)
			if at == 0 {
				model = want
				initial := Model{out = "", receipt = "missing", is_open = true, last = -1, board_version = 3, planned = -1}
				if model != initial {fail("initial state differs in %s", path)}
				continue
			}
			model = apply(model, inputs(state))
			if model != want {
				fail("divergence in %s at step %d op %s\nwant %v\ngot %v", path, at, word(state, "op"), want, model)
			}
		}
	}
	fmt.println("replayed", len(os.args) - 1, "traces")
}
