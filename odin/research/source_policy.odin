package research

import wb "../workboard"

// Snapshot facts are values. The caller attests that they come from one
// owner-scoped image of the named directory.
Policy_Identity :: struct {
	device, inode: u64,
}

Policy_Topic :: struct {
	owner:    u64,
	id:       wb.Topic_ID,
	revision: u64,
	active:   bool,
}

Policy_Capture :: struct {
	identity:      Policy_Identity,
	chosen:        Policy_Topic,
	general:       Policy_Topic, // zero when unavailable or an alias of chosen
	kept_general:  bool,
	sealed:        bool,
}

@(private)
policy_topic :: proc(rows: []Policy_Topic, owner: u64, id: wb.Topic_ID) -> (Policy_Topic, bool) {
	if owner == 0 || !wb.topic_valid(id) {return {}, false}
	match: Policy_Topic
	for row in rows {
		if row.id != id {continue}
		if match.revision != 0 || row.owner != owner || !row.active || row.revision == 0 {
			return {}, false
		}
		match = row
	}
	return match, match.revision != 0
}

policy_capture :: proc(rows: []Policy_Topic, identity: Policy_Identity, owner: u64, chosen: wb.Topic_ID) -> (Policy_Capture, bool) {
	if identity.inode == 0 {return {}, false}
	required, ok := policy_topic(rows, owner, chosen)
	if !ok {return {}, false}
	general, _ := wb.topic_make(GENERAL_TOPIC)
	optional: Policy_Topic
	if general != chosen {optional, _ = policy_topic(rows, owner, general)}
	return {identity = identity, chosen = required, general = optional}, true
}

policy_general_allowed :: proc(c: ^Policy_Capture) -> bool {
	general, _ := wb.topic_make(GENERAL_TOPIC)
	return c.chosen.active && (c.chosen.id == general || c.general.active)
}

// Record a nonempty snippet after its bytes have been retained.
policy_keep :: proc(c: ^Policy_Capture, id: wb.Topic_ID) -> bool {
	if c.sealed || !c.chosen.active {return false}
	if id == c.chosen.id {return true}
	if !c.general.active || id != c.general.id {return false}
	c.kept_general = true
	return true
}

policy_validate :: proc(c: ^Policy_Capture, rows: []Policy_Topic, identity: Policy_Identity, owner: u64, chosen: wb.Topic_ID) -> bool {
	if !c.sealed || identity.inode == 0 || c.identity != identity || c.chosen.id != chosen {return false}
	row, ok := policy_topic(rows, owner, chosen)
	if !ok || row != c.chosen {return false}
	if c.kept_general {
		general, _ := wb.topic_make(GENERAL_TOPIC)
		if chosen == general || c.general.id != general {return false}
		current, found := policy_topic(rows, owner, general)
		if !found || current != c.general {return false}
	}
	return true
}
