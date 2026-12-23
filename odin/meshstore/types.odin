// Private SQLite storage of local mesh administration. Every public call opens
// the store, runs one transaction and closes it, so no handle escapes and no
// stale handle can be presented. Returned values own their memory and each has
// one destroy procedure.
package meshstore

import rules "../meshrules"
import "core:mem"

Error :: enum u8 {
	None,
	Invalid, // the caller passed a value outside the grammar
	Unsafe, // a path, owner, mode, link or sidecar is not private
	Unsupported, // unknown layout or version
	Unsupported_Record, // telemetry holds nested records without a verified contract
	Busy,
	Corrupt,
	Out_Of_Memory,
	IO,
	Indeterminate, // the commit may or may not be durable
}

Config_Input :: struct {
	env_id:     string,
	role:       rules.Role,
	has_listen: bool,
	listen:     string,
	socket:     string,
}

Config :: struct {
	env_id:     string,
	role:       rules.Role,
	has_listen: bool,
	listen:     string,
	socket:     string,
	allocator:  mem.Allocator,
}

Peer :: struct {
	env_id:         string,
	peer_id:        string,
	role:           rules.Role,
	has_addr:       bool,
	addr:           string,
	has_telemetry:  bool,
	received_at_ms: i64,
	active_drones:  u64,
	dead_letters:   i64,
}

Peer_List :: struct {
	rows:      [dynamic]Peer,
	allocator: mem.Allocator,
}

Policy :: struct {
	tags:      [dynamic]string,
	allocator: mem.Allocator,
}

Snapshot :: struct {
	node_id:          string,
	role:             rules.Role,
	cpu_utilization:  string, // validated finite JSON number, kept verbatim
	memory_free_mib:  u64,
	disk_free_mib:    u64,
	active_drones:    u64,
	max_drones:       u64,
	epoch:            u64,
	catalog_digest:   string,
	toolchains:       [dynamic]string,
	delegatable_tags: [dynamic]string,
	capability_tags:  [dynamic]string,
}

Telemetry :: struct {
	node:           string,
	received_at_ms: i64,
	snapshot:       Snapshot,
}

Telemetry_List :: struct {
	rows:      [dynamic]Telemetry,
	allocator: mem.Allocator,
}

config_destroy :: proc(c: ^Config) {
	if c.allocator.procedure != nil {
		delete(c.env_id, c.allocator)
		delete(c.listen, c.allocator)
		delete(c.socket, c.allocator)
	}
	c^ = {}
}

@(private)
peer_free :: proc(p: Peer, allocator: mem.Allocator) {
	delete(p.env_id, allocator)
	delete(p.peer_id, allocator)
	delete(p.addr, allocator)
}

peers_destroy :: proc(list: ^Peer_List) {
	if list.allocator.procedure != nil {
		for p in list.rows {
			peer_free(p, list.allocator)
		}
		delete(list.rows)
	}
	list^ = {}
}

@(private)
strings_free :: proc(list: [dynamic]string, allocator: mem.Allocator) {
	for s in list {
		delete(s, allocator)
	}
	delete(list)
}

policy_destroy :: proc(p: ^Policy) {
	if p.allocator.procedure != nil {
		strings_free(p.tags, p.allocator)
	}
	p^ = {}
}

@(private)
snapshot_free :: proc(s: ^Snapshot, allocator: mem.Allocator) {
	delete(s.node_id, allocator)
	delete(s.cpu_utilization, allocator)
	delete(s.catalog_digest, allocator)
	strings_free(s.toolchains, allocator)
	strings_free(s.delegatable_tags, allocator)
	strings_free(s.capability_tags, allocator)
	s^ = {}
}

telemetry_destroy :: proc(list: ^Telemetry_List) {
	if list.allocator.procedure != nil {
		for &row in list.rows {
			delete(row.node, list.allocator)
			snapshot_free(&row.snapshot, list.allocator)
		}
		delete(list.rows)
	}
	list^ = {}
}
