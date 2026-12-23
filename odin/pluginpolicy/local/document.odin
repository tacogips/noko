#+build darwin
// Mapping between a parsed layer and its typed settings.
package pluginpolicy_local

import "base:runtime"
import "core:strings"
import policy ".."

@(private)
subtable :: proc(t: ^Table, key: string, bad: Error) -> (out: ^Table, err: Error) {
	i, found := find(t, key)
	if !found {return nil, .None}
	existing, is_table := t.entries[i].value.(^Table)
	if !is_table {return nil, bad}
	return existing, .None
}

// The rules slice is owned by the caller and borrows strings from the document.
@(private)
extract :: proc(root: ^Table, a: runtime.Allocator) -> (out: policy.Settings, err: Error) {
	plugin := subtable(root, "plugin", .Invalid_Plugin) or_return
	if plugin == nil {return}
	exec := subtable(plugin, "exec", .Invalid_Exec) or_return
	if exec == nil {return}
	// Receipts carry no setting. Both collections are still validated, and a
	// project layer's receipts are never merged.
	receipts := stored_receipts(exec, a) or_return
	destroy_stored(&receipts)
	list: ^Array
	for entry in exec.entries {
		switch entry.key {
		case "denied_commands":
			items, is_array := entry.value.(^Array)
			if !is_array {return {}, .Invalid_Rules}
			for item in items.items {
				rule, is_string := item.(string)
				if !is_string || !policy.valid_rule(rule) {return {}, .Invalid_Rules}
			}
			list = items
		case "auto_install":
			enabled, is_bool := entry.value.(bool)
			if !is_bool {return {}, .Invalid_Auto_Install}
			out.auto_install = enabled
		case UNSANDBOXED_KEY, EGRESS_KEY:
		case:
			return {}, .Unsupported_Record
		}
	}
	if list != nil {
		rules, alloc_err := make([]string, len(list.items), a)
		if alloc_err != nil {return {}, .Memory}
		for item, i in list.items {rules[i] = item.(string)}
		out.rules = rules
		out.has_rules = true
	}
	return
}

// Takes ownership of value.
@(private)
replace :: proc(t: ^Table, key: string, value: Value, a: runtime.Allocator) -> Error {
	if i, found := find(t, key); found {
		destroy_value(t.entries[i].value, a)
		t.entries[i].value = value
		return .None
	}
	return insert(t, key, value, a)
}

// Write the two settings into the document and leave all other data alone.
// The settings may borrow strings from this document.
@(private)
store :: proc(root: ^Table, s: policy.Settings, a: runtime.Allocator) -> Error {
	plugin := child(root, "plugin", a) or_return
	exec := child(plugin, "exec", a) or_return
	if s.has_rules {
		list, alloc_err := new(Array, a)
		if alloc_err != nil {return .Memory}
		list.items.allocator = a
		for rule in s.rules {
			copied, clone_err := strings.clone(rule, a)
			if clone_err != nil {
				destroy_value(list, a)
				return .Memory
			}
			if _, err := append(&list.items, Value(copied)); err != nil {
				delete(copied, a)
				destroy_value(list, a)
				return .Memory
			}
		}
		replace(exec, "denied_commands", list, a) or_return
	}
	if enabled, present := s.auto_install.?; present {
		replace(exec, "auto_install", enabled, a) or_return
	}
	return .None
}
