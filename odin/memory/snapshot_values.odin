package memory

SNAPSHOT_MAX_PINS :: 256
SNAPSHOT_MAX_GENERATIONS :: SNAPSHOT_MAX_PINS + 1

Snapshot_Head_Value :: struct {
	recordId: i64,
	version:  i64,
	scope:    string,
}

Snapshot_Generation :: struct {
	version: i64,
	value:   Transaction_Value,
}

Snapshot_Pin :: struct {
	label:   string,
	version: i64,
	expires: i64, // zero represents an indefinite pin
}

snapshot_pin_active :: proc(pin: Snapshot_Pin, now: i64) -> bool {
	return pin.expires == 0 || now < pin.expires
}

snapshot_pin_before :: proc(a, b: Snapshot_Pin) -> bool {
	if a.version != b.version {return a.version > b.version}
	// Record ID is constant within the manifest.
	return a.label < b.label
}

snapshot_next_version :: proc(current: Snapshot_Generation, digest: string) -> (i64, bool) {
	if current.value.digest == digest {return current.version, true}
	if current.version == max(i64) {return 0, false}
	return current.version + 1, true
}

// An exact issued pair may renew even after expiry. An active label cannot
// move to another generation, and an expired label can move only to the head.
snapshot_retain_version :: proc(current, expected: i64, prior: Snapshot_Pin, now: i64) -> (i64, bool) {
	if prior.version != 0 && prior.version == expected {return prior.version, true}
	if prior.version != 0 && snapshot_pin_active(prior, now) {return 0, false}
	if current == 0 || expected != current {return 0, false}
	return current, true
}
