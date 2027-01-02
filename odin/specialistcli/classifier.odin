package specialistcli

import sp "../specialist"
import "core:strings"
import "core:unicode/utf8"

Classifier_Policy :: struct {
	account, room, workflow: string,
	eligible: [sp.CLASSIFIER_CANDIDATES]sp.Classifier_Candidate,
	priority: [sp.CLASSIFIER_CANDIDATES]string,
	count, ranked: int,
}

Classifier_Votes :: struct {
	items: [sp.CLASSIFIER_CANDIDATES]sp.Classifier_Vote,
	count: int,
}

@(private = "file")
complete :: proc(s: ^Scan) -> bool {
	skip_space(s)
	return s.at == len(s.text)
}

@(private = "file")
string_value :: proc(s: ^Scan) -> (out: string, ok: bool) {
	take(s, '"') or_return
	value := scan_temp_string(s) or_return
	if strings.index_byte(value, 0) >= 0 {return "", false}
	return value, true
}

// Read each key once using its decoded spelling. Values are consumed by the
// schema-specific caller. All returned text belongs to the temporary allocator.
@(private = "file")
next_field :: proc(s: ^Scan, keys: []string, seen: ^u32) -> (field: int, ok: bool) {
	if seen^ != 0 && !take(s, ',') {return 0, false}
	key := string_value(s) or_return
	for name, index in keys {
		if key != name {continue}
		bit := u32(1) << u32(index)
		if seen^ & bit != 0 || !take(s, ':') {return 0, false}
		seen^ |= bit
		return index, true
	}
	return 0, false
}

@(private = "file")
candidate_value :: proc(s: ^Scan, valid_name: proc(string) -> bool) -> (out: sp.Classifier_Candidate, ok: bool) {
	take(s, '{') or_return
	keys := []string{"id", "workflow"}
	seen: u32
	fields: [2]string
	for _ in keys {
		i := next_field(s, keys, &seen) or_return
		fields[i] = string_value(s) or_return
		if !valid_name(fields[i]) {return {}, false}
	}
	take(s, '}') or_return
	return {fields[0], fields[1]}, true
}

@(private = "file")
policy_candidates :: proc(s: ^Scan, policy: ^Classifier_Policy, valid_name: proc(string) -> bool) -> bool {
	take(s, '[') or_return
	for {
		if policy.count == len(policy.eligible) {return false}
		candidate := candidate_value(s, valid_name) or_return
		if sp.classifier_index(policy.eligible[:policy.count], candidate.id) >= 0 {return false}
		for other in policy.eligible[:policy.count] {
			if other.workflow == candidate.workflow {return false}
		}
		policy.eligible[policy.count] = candidate
		policy.count += 1
		if take(s, ']') {return true}
		take(s, ',') or_return
	}
}

@(private = "file")
policy_priority :: proc(s: ^Scan, policy: ^Classifier_Policy) -> bool {
	take(s, '[') or_return
	if take(s, ']') {return true}
	for {
		if policy.ranked == len(policy.priority) {return false}
		id := string_value(s) or_return
		for prior in policy.priority[:policy.ranked] {
			if prior == id {return false}
		}
		policy.priority[policy.ranked] = id
		policy.ranked += 1
		if take(s, ']') {return true}
		take(s, ',') or_return
	}
}

// Strict policy schema. The catalog supplies its existing identifier validator.
// Both the caller's configuration limit and the fixed candidate bound apply.
classifier_policy :: proc(text: string, limit: int, valid_name: proc(string) -> bool) -> (out: Classifier_Policy, ok: bool) {
	if len(text) > limit || !utf8.valid_string(text) {return {}, false}
	s := Scan{text = text}
	take(&s, '{') or_return
	keys := []string{"account", "room", "classifier", "eligible", "priority"}
	policy: Classifier_Policy
	seen: u32
	for _ in keys {
		switch next_field(&s, keys, &seen) or_return {
		case 0: policy.account = string_value(&s) or_return
		case 1: policy.room = string_value(&s) or_return
		case 2: policy.workflow = string_value(&s) or_return
		case 3: policy_candidates(&s, &policy, valid_name) or_return
		case 4: policy_priority(&s, &policy) or_return
		}
	}
	colon := strings.index_byte(policy.room, ':')
	if !valid_name(policy.account) || !valid_name(policy.workflow) ||
	   !strings.has_prefix(policy.room, "!") || colon <= 1 || colon + 1 >= len(policy.room) ||
	   strings.contains_any(policy.room, " \t\r\n") {return {}, false}
	for c in policy.room {
		if c < 0x21 || c == 0x7f {return {}, false}
	}
	for candidate in policy.eligible[:policy.count] {
		if candidate.workflow == policy.workflow {return {}, false}
	}
	for id in policy.priority[:policy.ranked] {
		if sp.classifier_index(policy.eligible[:policy.count], id) < 0 {return {}, false}
	}
	if !take(&s, '}') || !complete(&s) {return {}, false}
	return policy, true
}

@(private = "file")
vote_value :: proc(s: ^Scan) -> (out: sp.Classifier_Vote, ok: bool) {
	take(s, '{') or_return
	keys := []string{"specialistId", "kind", "reason"}
	vote: sp.Classifier_Vote
	seen: u32
	for _ in keys {
		field := next_field(s, keys, &seen) or_return
		switch field {
		case 0: vote.id = string_value(s) or_return
		case 1:
			switch string_value(s) or_return {
			case "claim": vote.kind = .Claim
			case "clarify": vote.kind = .Clarify
			case "status": vote.kind = .Status
			case: return {}, false
			}
		case 2:
			// Validate even the discarded suffix. Fixed outcome codes use
			// zero of the permitted 512 reason scalars and hold no model text.
			take(s, '"') or_return
			reason: Sink
			if !scan_string(s, &reason) || reason.has_nul {return {}, false}
		}
	}
	take(s, '}') or_return
	return vote, true
}

// Decode the full successful result before projecting it to eligible votes.
// Reasons are discarded, including any suffix beyond the projection bound.
classifier_votes :: proc(text: string, limit: int, eligible: []sp.Classifier_Candidate) -> (out: Classifier_Votes, ok: bool) {
	if len(text) > limit || len(eligible) > sp.CLASSIFIER_CANDIDATES || !utf8.valid_string(text) {return {}, false}
	s := Scan{text = text}
	take(&s, '[') or_return
	if take(&s, ']') {return {}, complete(&s)}
	list: Classifier_Votes
	seen: bit_set[0..<sp.CLASSIFIER_CANDIDATES; u64]
	for {
		if list.count == len(eligible) {return {}, false}
		vote := vote_value(&s) or_return
		i := sp.classifier_index(eligible, vote.id)
		if i < 0 || i in seen {return {}, false}
		seen += {i}
		list.items[list.count] = vote
		list.count += 1
		if take(&s, ']') {
			if !complete(&s) {return {}, false}
			return list, true
		}
		take(&s, ',') or_return
	}
}

// Replace the original decoded literal in a temporary canonical representation,
// then delegate all substitution to the ordinary whole-literal filler.
classifier_fill :: proc(source, original, prompt: string, out: ^strings.Builder) -> (replaced: bool, ok: bool) {
	canonical_doc := strings.builder_make(context.temp_allocator)
	canonical(source, &canonical_doc) or_return
	document := strings.to_string(canonical_doc)
	nodes, found := json_member(document, "nodes")
	if !found {return false, true}
	items := json_elements(nodes) or_return
	for item in items {
		kind, _ := json_member(item, "kind")
		if kind != `"literal"` {continue}
		value, has_text := json_member(item, "text")
		if !has_text {return false, true}
		decoded := json_text(value) or_return
		if decoded != original {return false, true}
		at := int(uintptr(raw_data(value)) - uintptr(raw_data(document)))
		normalized := strings.builder_make(context.temp_allocator)
		if !put_string(&normalized, document[:at]) ||
		   !put_quoted(&normalized, MESSAGE_PLACEHOLDER) ||
		   !put_string(&normalized, document[at + len(value):]) {return false, false}
		return fill_message(strings.to_string(normalized), prompt, out)
	}
	return false, true
}

// The classifier accepts just the Matrix route. Other transport consumers keep
// their existing configuration contract.
classifier_matrix_only :: proc(text: string) -> bool {
	s := Scan{text = text}
	take(&s, '{') or_return
	take(&s, '"') or_return
	key := Sink{want = "matrix"}
	scan_string(&s, &key) or_return
	if !sink_matched(key) {return false}
	take(&s, ':') or_return
	skip_space(&s)
	if !strings.has_prefix(s.text[s.at:], "{") {return false}
	skip_value(&s, 0) or_return
	return take(&s, '}') && complete(&s)
}
