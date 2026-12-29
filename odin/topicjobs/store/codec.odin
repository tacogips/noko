package topicjobs_store

import "core:bytes"
import "core:encoding/json"
import "core:strings"
import "core:mem"
import jobs ".."
import routine "../../routine"
import wb "../../workboard"

MAX_IMAGE :: 16 * 1024 * 1024
VERSION :: 1

Identity :: struct {device, inode: u64}
Header :: struct {
	version: int,
	owner, directory, lock: Identity,
	last: u64,
}

@(private)
Wire :: struct {
	header: Header,
	bindings: []jobs.Binding,
	occurrences: []jobs.Occurrence,
	entries: []jobs.Entry,
	feedback: []jobs.Feedback,
	suggestions: []jobs.Suggestion,
}

@(private)
wire :: proc(image: ^jobs.Image, header: Header) -> Wire {
	h := header
	h.last = image.last_id
	return {
		h, image.bindings[:image.binding_count], image.occurrences[:image.occurrence_count],
		image.entries[:image.entry_count], image.feedback[:image.feedback_count],
		image.suggestions[:image.suggestion_count],
	}
}

@(private)
valid_subject :: proc(s: jobs.Subject, owner: Identity) -> bool {
	return s.device == owner.device && s.inode == owner.inode && s.bot != 0 &&
	       wb.topic_valid(s.topic) && (s.kind == .Upkeep || s.kind == .Look_Around)
}

@(private)
valid :: proc(data: ^Wire, header: Header) -> bool {
	if data.header.version != VERSION || data.header.owner != header.owner ||
	   data.header.directory != header.directory || data.header.lock != header.lock ||
	   len(data.bindings) == 0 || len(data.bindings) > jobs.MAX_BINDINGS ||
	   len(data.occurrences) > jobs.MAX_OCCURRENCES || len(data.entries) > jobs.MAX_RECORDS ||
	   len(data.feedback) > jobs.MAX_FEEDBACK || len(data.suggestions) > jobs.MAX_SUGGESTIONS {
		return false
	}
	for b, i in data.bindings {
		if !valid_subject(b.subject, header.owner) || !routine.record_valid(b.record) ||
		   b.record.deleted || b.record.status != .Active ||
		   (b.record.policy != .Queue && b.record.policy != .Skip) ||
		   b.policy == 0 || b.generation == 0 || b.watermark < b.record.anchor_ms / 1000 ||
		   b.clock.queued < 0 || b.clock.queued > len(b.clock.queue) {
			return false
		}
		if b.provision.policy == 0 || (b.provision.request != {} &&
		   (b.provision.request.action != .Bind || b.provision.request.id == 0 || b.provision.request.base != 0)) {
			return false
		}
		if b.change != {} &&
		   (b.change.prior != b.generation - 1 || b.change.policy == 0 ||
		    (b.change.request.action != .Rebind && b.change.request.action != .Revoke) ||
		    b.revoked != (b.change.request.action == .Revoke)) {return false}
		for prior in data.bindings[:i] {
			if b.subject == prior.subject || b.record.id == prior.record.id {return false}
		}
	}
	MAX_IDS :: jobs.MAX_OCCURRENCES + jobs.MAX_RECORDS + jobs.MAX_FEEDBACK + 2 * jobs.MAX_SUGGESTIONS
	used: [MAX_IDS+1]bool
	mark :: proc(used: ^[MAX_IDS+1]bool, id, ceiling: u64) -> bool {
		if id == 0 || id > ceiling || used[id] {return false}
		used[id] = true
		return true
	}
	last := data.header.last
	if last > MAX_IDS {return false}
	occurrences: [MAX_IDS+1]^jobs.Occurrence
	for &o, i in data.occurrences {
		if !mark(&used, o.id, last) || (i > 0 && data.occurrences[i-1].id >= o.id) ||
		   o.second < 0 || o.fired_at < o.second || len(o.payload) > 64 * 1024 || len(o.inputs) > 64 * 1024 ||
		   o.pins.input_digest != wb.sha256(transmute([]u8)o.inputs) ||
		   o.pins.generation == 0 || o.pins.policy == 0 || o.pins.schedule < 1 ||
		   (o.manual.action != .Run && o.manual != {}) ||
		   (o.manual.action == .Run && (o.manual.id == 0 || o.manual.base != o.pins.schedule)) {
			return false
		}
		found := false
		for b in data.bindings {
			if b.subject != o.subject {continue}
			found = b.record.link == o.pins.link && b.generation >= o.pins.generation &&
			        b.record.revision >= o.pins.schedule && (o.manual != {} || o.second <= b.watermark)
			break
		}
		if !found {return false}
		for prior in data.occurrences[:i] {
			if prior.subject != o.subject {continue}
			if (o.manual == {} && prior.manual == {} && o.second == prior.second) ||
			   (o.manual != {} && o.manual.id == prior.manual.id) {return false}
		}
		occurrences[o.id] = &o
	}
	terminal: [MAX_IDS+1]^jobs.Entry
	for &e, i in data.entries {
		if !mark(&used, e.sequence, last) || (i > 0 && data.entries[i-1].sequence >= e.sequence) ||
		   e.occurrence == 0 || e.occurrence >= e.sequence {return false}
		o := occurrences[e.occurrence]
		if o == nil || e.subject != o.subject {return false}
		previous := terminal[e.occurrence]
		prior := previous^ if previous != nil else jobs.Entry{}
		#partial switch e.stage {
		case .Due:
			if prior.stage != .Invalid || e.sequence != o.id + 1 {return false}
		case .Queued:
			if prior.stage != .Due {return false}
		case .Skipped:
			if prior.stage != .Due && prior.stage != .Queued && prior.stage != .Claimed {return false}
		case .Claimed:
			if prior.stage != .Queued || e.attempt != e.sequence {return false}
		case .Dispatched:
			if prior.stage != .Claimed || e.attempt != prior.attempt || e.event_receipt == "" {return false}
		case .Finished:
			if prior.stage != .Dispatched || e.attempt != prior.attempt ||
			   e.event_receipt != prior.event_receipt || e.run_number != prior.run_number {return false}
		case:
			return false
		}
		if e.stage != .Skipped && e.stage != .Finished && e.outcome != .None {return false}
		if e.stage == .Skipped && e.outcome != .Collapsed && e.outcome != .Overlap &&
		   e.outcome != .Stale && e.outcome != .Refused {return false}
		if e.stage == .Finished && (e.outcome != .Succeeded && e.outcome != .Failed &&
		   e.outcome != .Cancelled && e.outcome != .Refused) {return false}
		terminal[e.occurrence] = &e
	}
	for o in data.occurrences {
		e := terminal[o.id]
		if e == nil || e.stage == .Invalid || e.stage == .Due || e.stage != o.stage || e.outcome != o.outcome ||
		   e.attempt != o.attempt || e.event_receipt != o.event_receipt || e.run_number != o.run_number {
			return false
		}
	}
	facts: [MAX_IDS+1]^jobs.Feedback
	for &f, i in data.feedback {
		if !mark(&used, f.id, last) || (i > 0 && data.feedback[i-1].id >= f.id) ||
		   f.policy == 0 || f.generation == 0 || f.command.action != .Feedback ||
		   f.command.id == 0 || f.command.target >= f.id ||
		   (f.command.rating != .Helpful && f.command.rating != .Too_Frequent) {return false}
		o := occurrences[f.command.target]
		if o == nil || o.subject != f.subject || o.stage != .Finished || o.outcome != .Succeeded ||
		   terminal[o.id].sequence >= f.id {return false}
		for prior in data.feedback[:i] {
			if prior.subject == f.subject &&
			   (prior.command.target == f.command.target || prior.command.id == f.command.id) {return false}
		}
		facts[f.id] = &f
	}
	for s, i in data.suggestions {
		if !mark(&used, s.id, last) || (i > 0 && data.suggestions[i-1].id >= s.id) ||
		   s.feedback >= s.id || s.base < 1 || s.policy == 0 || s.generation == 0 ||
		   s.before != .Queue || !routine.workflow_valid(s.workflow) || s.digest != jobs.preview_digest(s) {
			return false
		}
		f := facts[s.feedback]
		if f == nil || f.subject != s.subject || f.suggestion != s.id ||
		   f.command.target != s.occurrence || f.command.base != s.base ||
		   f.policy != s.policy || f.generation != s.generation ||
		   f.command.rating != .Too_Frequent {return false}
		facts[s.feedback] = nil
		if s.choice == .Pending {
			if s.decision != {} || s.receipt != 0 {return false}
		} else {
			wanted := jobs.Action.Accept if s.choice == .Accepted else jobs.Action.Dismiss
			if (s.choice != .Accepted && s.choice != .Dismissed) || !mark(&used, s.receipt, last) ||
			   s.receipt <= s.id || s.decision.action != wanted || s.decision.id == 0 ||
			   s.decision.target != s.id || s.decision.base != s.base || s.decision.digest != s.digest {
				return false
			}
		}
	}
	for f in facts {
		if f != nil && f.suggestion != 0 {return false}
	}
	for id in u64(1)..=last {
		if !used[id] {return false}
	}
	return true
}

@(private)
MAGIC :: "NOKOTOPICJOBS1"
@(private)
COUNTS_BYTES :: 10
@(private)
DIGEST_BYTES :: 32
@(private)
HEADER_BYTES :: len(MAGIC) + COUNTS_BYTES
@(private)
READ_FLAGS :: json.Unmarshal_Flags{.Disallow_Unknown_Fields, .Disallow_Short_Arrays, .Disallow_Integer_Wrap}

@(private)
add_line :: proc(out: ^[dynamic]u8, value: any, allocator: mem.Allocator) -> jobs.Failure {
	line, err := json.marshal(value, allocator = allocator)
	if err != nil {return .IO}
	if len(line) >= MAX_IMAGE - DIGEST_BYTES - len(out^) {return .Exhausted}
	if _, failure := append(out, ..line); failure != nil {return .IO}
	if _, failure := append(out, '\n'); failure != nil {return .IO}
	return .None
}

@(private)
add_rows :: proc(out: ^[dynamic]u8, rows: []$T, allocator: mem.Allocator) -> jobs.Failure {
	for &row in rows {
		if f := add_line(out, row, allocator); f != .None {return f}
	}
	return .None
}

// Each frame contains one typed record. Counts are checked before decoding
// any rows, so a corrupt image cannot allocate an attacker-sized JSON array.
// Encoded bytes and decoded strings belong to the transaction arena.
encode :: proc(image: ^jobs.Image, header: Header, allocator: mem.Allocator) -> ([dynamic]u8, jobs.Failure) {
	data := wire(image, header)
	if !valid(&data, header) {return nil, .Corrupt}
	result, err := make([dynamic]u8, HEADER_BYTES, 4096, allocator)
	if err != nil {return nil, .IO}
	copy(result[:], MAGIC)
	for count, i in ([]int{image.binding_count, image.occurrence_count, image.entry_count,
	                       image.feedback_count, image.suggestion_count}) {
		result[len(MAGIC) + 2*i], result[len(MAGIC) + 2*i + 1] = u8(count), u8(uint(count) >> 8)
	}
	if f := add_line(&result, data.header, allocator); f != .None {return nil, f}
	if f := add_rows(&result, data.bindings, allocator); f != .None {return nil, f}
	if f := add_rows(&result, data.occurrences, allocator); f != .None {return nil, f}
	if f := add_rows(&result, data.entries, allocator); f != .None {return nil, f}
	if f := add_rows(&result, data.feedback, allocator); f != .None {return nil, f}
	if f := add_rows(&result, data.suggestions, allocator); f != .None {return nil, f}
	digest := wb.sha256(result[:])
	if _, failure := append(&result, ..digest[:]); failure != nil {return nil, .IO}
	return result, .None
}

@(private)
decode_line :: proc(rest: ^string, row: ^$T, allocator: mem.Allocator) -> bool {
	line := strings.split_iterator(rest, "\n") or_return
	return len(line) != 0 && json.unmarshal_string(line, row, allocator = allocator, flags = READ_FLAGS) == nil
}

@(private)
decode_rows :: proc(rest: ^string, rows: []$T, allocator: mem.Allocator) -> bool {
	for &row in rows {
		if !decode_line(rest, &row, allocator) {return false}
	}
	return true
}

decode :: proc(buf: []u8, image: ^jobs.Image, header: Header, allocator: mem.Allocator) -> jobs.Failure {
	if len(buf) <= HEADER_BYTES + DIGEST_BYTES || len(buf) > MAX_IMAGE ||
	   string(buf[:len(MAGIC)]) != MAGIC {return .Corrupt}
	end := len(buf) - DIGEST_BYTES
	digest := wb.sha256(buf[:end])
	if !bytes.equal(digest[:], buf[end:]) || buf[end-1] != '\n' {return .Corrupt}
	counts: [5]int
	for &n, i in counts {
		at := len(MAGIC) + 2*i
		n = int(buf[at]) + 256 * int(buf[at+1])
	}
	if counts[0] > jobs.MAX_BINDINGS || counts[1] > jobs.MAX_OCCURRENCES || counts[2] > jobs.MAX_RECORDS ||
	   counts[3] > jobs.MAX_FEEDBACK || counts[4] > jobs.MAX_SUGGESTIONS {return .Corrupt}
	image.binding_count = counts[0]
	image.occurrence_count = counts[1]
	image.entry_count = counts[2]
	image.feedback_count = counts[3]
	image.suggestion_count = counts[4]
	rest := string(buf[HEADER_BYTES:end])
	data := wire(image, header)
	if !decode_line(&rest, &data.header, allocator) ||
	   !decode_rows(&rest, data.bindings, allocator) ||
	   !decode_rows(&rest, data.occurrences, allocator) ||
	   !decode_rows(&rest, data.entries, allocator) ||
	   !decode_rows(&rest, data.feedback, allocator) ||
	   !decode_rows(&rest, data.suggestions, allocator) || rest != "" ||
	   !valid(&data, header) {return .Corrupt}
	image.last_id = data.header.last
	return .None
}
