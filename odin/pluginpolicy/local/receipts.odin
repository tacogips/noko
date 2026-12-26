#+build darwin
// The persisted release receipts of one layer. Every entry is validated, so a
// malformed, legacy or ambiguous collection is never rewritten.
package pluginpolicy_local

import "base:runtime"
import "core:strings"
import policy ".."
import reg "../../pluginregistry"

@(private)
KIND_KEYS := [policy.Kind]string {
	.Unsandboxed = UNSANDBOXED_KEY,
	.Egress      = EGRESS_KEY,
}
@(private)
KIND_NAMES := [policy.Kind]string {
	.Unsandboxed = "unsandboxed",
	.Egress      = "egress",
}

// Strings view the document. positions index each receipt in its own array.
@(private)
Stored :: struct {
	receipts:  [dynamic]policy.Receipt,
	positions: [dynamic]int,
	allocator: runtime.Allocator,
}

@(private)
destroy_stored :: proc(s: ^Stored) {
	for receipt in s.receipts {delete(receipt.hosts, s.allocator)}
	delete(s.receipts)
	delete(s.positions)
	s^ = {}
}

@(private)
text_member :: proc(t: ^Table, key: string) -> (out: string, ok: bool) {
	i := find(t, key) or_return
	return t.entries[i].value.(string)
}

@(private)
utc_instant :: proc(text: string) -> bool {
	_, ok := reg.parse_instant(text)
	return ok && (strings.has_suffix(text, "Z") || strings.has_suffix(text, "+00:00"))
}

// Lowercase exact hosts in strictly ascending order, as this command writes.
@(private)
read_hosts :: proc(t: ^Table, a: runtime.Allocator) -> (out: []string, err: Error) {
	i, found := find(t, "egress_hosts")
	if !found {return nil, .Invalid_Receipt}
	list, is_array := t.entries[i].value.(^Array)
	if !is_array || len(list.items) == 0 {return nil, .Invalid_Receipt}
	hosts, alloc_err := make([]string, len(list.items), a)
	if alloc_err != nil {return nil, .Memory}
	if !fill_hosts(hosts, list) {
		delete(hosts, a)
		return nil, .Invalid_Receipt
	}
	return hosts, .None
}

@(private)
fill_hosts :: proc(hosts: []string, list: ^Array) -> bool {
	for item, n in list.items {
		host, is_string := item.(string)
		if !is_string || !policy.valid_host(host) {return false}
		for j in 0 ..< len(host) {
			if host[j] >= 'A' && host[j] <= 'Z' {return false}
		}
		if n > 0 && hosts[n - 1] >= host {return false}
		hosts[n] = host
	}
	return true
}

// The hosts slice of the result is owned by the caller.
@(private)
read_receipt :: proc(t: ^Table, kind: policy.Kind, a: runtime.Allocator) -> (out: policy.Receipt, err: Error) {
	members := kind == .Egress ? 5 : 4
	if len(t.entries) != members {return {}, .Invalid_Receipt}
	i, found := find(t, "release_id")
	if !found {return {}, .Invalid_Receipt}
	id, is_table := t.entries[i].value.(^Table)
	if !is_table || len(id.entries) != 5 {return {}, .Invalid_Receipt}
	ok: [8]bool
	out.identity.registry, ok[0] = text_member(id, "registry")
	out.identity.plugin, ok[1] = text_member(id, "plugin")
	out.identity.version, ok[2] = text_member(id, "version")
	out.identity.target, ok[3] = text_member(id, "target")
	out.identity.artifact_sha256, ok[4] = text_member(id, "artifact_sha256")
	out.tree_digest, ok[5] = text_member(t, "installed_dir_digest")
	out.approved_at, ok[6] = text_member(t, "approved_at")
	name: string
	name, ok[7] = text_member(t, "kind")
	for present in ok {
		if !present {return {}, .Invalid_Receipt}
	}
	out.kind = kind
	if name != KIND_NAMES[kind] || out.identity.registry == "" || out.identity.target == "" {return {}, .Invalid_Receipt}
	if !reg.valid_digest(out.tree_digest) || !utc_instant(out.approved_at) {return {}, .Invalid_Receipt}
	release, alloc_err := strings.concatenate(
		{out.identity.plugin, "@", out.identity.version, "+sha256:", out.identity.artifact_sha256},
		a,
	)
	if alloc_err != nil {return {}, .Memory}
	defer delete(release, a)
	// The joined text must split back into the same three members.
	if !policy.valid_release_id(release) || policy.release_plugin(release) != out.identity.plugin {
		return {}, .Invalid_Receipt
	}
	if kind == .Egress {out.hosts = read_hosts(t, a) or_return}
	return
}

// The exec table of a document, or nil when it has none.
@(private)
exec_table :: proc(root: ^Table) -> (out: ^Table, err: Error) {
	plugin := subtable(root, "plugin", .Invalid_Plugin) or_return
	if plugin == nil {return}
	return subtable(plugin, "exec", .Invalid_Exec)
}

// Both collections of an exec table, which may be nil. The caller owns out only
// when there is no error.
@(private)
stored_receipts :: proc(exec: ^Table, a: runtime.Allocator) -> (out: Stored, err: Error) {
	built := Stored{allocator = a}
	built.receipts.allocator = a
	built.positions.allocator = a
	err = collect_receipts(&built, exec, a)
	if err != .None {
		destroy_stored(&built)
		return {}, err
	}
	return built, .None
}

@(private)
collect_receipts :: proc(out: ^Stored, exec: ^Table, a: runtime.Allocator) -> Error {
	if exec == nil {return .None}
	for kind in policy.Kind {
		i, found := find(exec, KIND_KEYS[kind])
		if !found {continue}
		list, is_array := exec.entries[i].value.(^Array)
		if !is_array {return .Invalid_Receipt}
		for item, position in list.items {
			table, is_table := item.(^Table)
			if !is_table {return .Invalid_Receipt}
			receipt := read_receipt(table, kind, a) or_return
			// The hosts slice moves to out here, or is released here.
			if _, append_err := append(&out.receipts, receipt); append_err != nil {
				delete(receipt.hosts, a)
				return .Memory
			}
			if _, append_err := append(&out.positions, position); append_err != nil {return .Memory}
		}
	}
	for first, i in out.receipts {
		for second in out.receipts[i + 1:] {
			if first.kind == second.kind && first.identity.plugin == second.identity.plugin &&
			   first.identity.version == second.identity.version &&
			   first.identity.artifact_sha256 == second.identity.artifact_sha256 {
				return .Invalid_Receipt
			}
		}
	}
	return .None
}

@(private)
insert_text :: proc(t: ^Table, key, value: string, a: runtime.Allocator) -> Error {
	copied, clone_err := strings.clone(value, a)
	if clone_err != nil {return .Memory}
	return insert(t, key, copied, a)
}

// A nested value is linked into its parent before it is filled, so one
// destroy of the parent releases every partial state.
@(private)
fill_receipt :: proc(t: ^Table, r: policy.Receipt, a: runtime.Allocator) -> Error {
	id := child(t, "release_id", a) or_return
	insert_text(id, "registry", r.identity.registry, a) or_return
	insert_text(id, "plugin", r.identity.plugin, a) or_return
	insert_text(id, "version", r.identity.version, a) or_return
	insert_text(id, "target", r.identity.target, a) or_return
	insert_text(id, "artifact_sha256", r.identity.artifact_sha256, a) or_return
	insert_text(t, "installed_dir_digest", r.tree_digest, a) or_return
	insert_text(t, "approved_at", r.approved_at, a) or_return
	insert_text(t, "kind", KIND_NAMES[r.kind], a) or_return
	if r.kind != .Egress {return .None}
	hosts, alloc_err := new(Array, a)
	if alloc_err != nil {return .Memory}
	hosts.items.allocator = a
	insert(t, "egress_hosts", hosts, a) or_return
	for host in r.hosts {
		copied, clone_err := strings.clone(host, a)
		if clone_err != nil {return .Memory}
		if _, err := append(&hosts.items, Value(copied)); err != nil {
			delete(copied, a)
			return .Memory
		}
	}
	return .None
}

// Apply one admitted change to the collection of one kind. The added receipt
// is copied before the dropped one is freed, since it may borrow from it.
@(private)
write_change :: proc(
	root: ^Table,
	stored: Stored,
	change: policy.Change,
	added: policy.Receipt,
	a: runtime.Allocator,
) -> Error {
	plugin := child(root, "plugin", a) or_return
	exec := child(plugin, "exec", a) or_return
	list: ^Array
	if i, found := find(exec, KIND_KEYS[added.kind]); found {
		existing, is_array := exec.entries[i].value.(^Array)
		if !is_array {return .Invalid_Receipt}
		list = existing
	} else {
		made, alloc_err := new(Array, a)
		if alloc_err != nil {return .Memory}
		made.items.allocator = a
		insert(exec, KIND_KEYS[added.kind], made, a) or_return
		list = made
	}
	list.tables = true
	if change.add {
		item := new_table(a) or_return
		if _, err := append(&list.items, Value(item)); err != nil {
			destroy_table(item, a)
			return .Memory
		}
		fill_receipt(item, added, a) or_return
	}
	if change.drop != policy.NO_DROP {
		at := stored.positions[change.drop]
		destroy_value(list.items[at], a)
		ordered_remove(&list.items, at)
	}
	return .None
}
