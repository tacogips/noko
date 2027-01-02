// Package pkgview owns the pure facts and decisions of local workflow
// packages. It has no filesystem, CLI, transport, database or provider imports.
package pkgview

// Classification of one installed or local package.
State :: enum u8 {
	Invalid,
	ValidLocal,
	Installed,
	Blocked,
	Ready,
}

// Why a candidate is not admitted. Order is the detection order.
Reason :: enum u8 {
	None,
	Cancelled,
	Roots_Changed,
	Evidence_Changed,
	Identity,
	Version,
	Pin,
	Fingerprint,
	Workflows,
	Dependency,
	Loop,
}

Workflow_Ref :: struct {
	id, path: string,
}

// One side of the installed join: what evidence claims or what was observed.
Facts :: struct {
	store_root, lock_root, installation: string,
	lock_name:                           string, // which lock file won
	generation:                          string, // digest of captured evidence
	name, version, kind:                 string,
	pin, fingerprint:                    string,
	workflows:                           []Workflow_Ref, // sorted by id
}

Dependency :: struct {
	name, kind, registry, branch: string,
}

// One installed row as seen by dependency closure.
Installed_Row :: struct {
	name, kind, registry, branch: string,
	verified:                     bool,
	dependencies:                 []Dependency,
}

// One offline discovery record.
Record :: struct {
	registry, name, directory: string,
	tags, backends:            []string,
}

Filter :: struct {
	name:           string,
	tags, backends: []string,
}

Row :: struct {
	name, version: string,
	payload:       string, // canonical JSON of the lock entry
}
