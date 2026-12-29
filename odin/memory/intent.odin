package memory

INTENT_MAX_VALUE :: 16 * 1024 * 1024

Intent_Reference :: struct {
	version:     int,
	ownerSHA256: string,
	slot:        int,
	key:         string,
	sha256:      string,
}

Intent_Slot :: struct {
	key:   string,
	value: Transaction_Value,
}

intent_reference :: proc(slots: ^[2]Intent_Slot, owner: string, slot: int) -> (Intent_Reference, bool) {
	if slot < 0 || slot >= len(slots) || slots[slot].value.length == 0 {return {}, false}
	return {1, owner, slot, slots[slot].key, slots[slot].value.digest}, true
}

// A non-null selection has already been checked against the live slots.
intent_target :: proc(selected: Intent_Reference, key, digest: string) -> (slot: int, reuse: bool) {
	if selected.version == 0 {return 0, false}
	if selected.key == key && selected.sha256 == digest {return selected.slot, true}
	return 1 - selected.slot, false
}
