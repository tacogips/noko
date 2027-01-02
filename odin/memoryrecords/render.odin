// Output spellings. Writers append to a caller-bounded builder. A full builder
// truncates, so callers compare the final length with the capacity.
package memoryrecords

import "core:slice"
import "core:strings"

write_strings :: proc(b: ^strings.Builder, list: []string) {
	strings.write_byte(b, '[')
	for s, i in list {
		if i > 0 {
			strings.write_byte(b, ',')
		}
		write_string(b, s)
	}
	strings.write_byte(b, ']')
}

write_ids :: proc(b: ^strings.Builder, list: []i64) {
	strings.write_byte(b, '[')
	for id, i in list {
		if i > 0 {
			strings.write_byte(b, ',')
		}
		strings.write_i64(b, id)
	}
	strings.write_byte(b, ']')
}

@(private)
write_node :: proc(b: ^strings.Builder, r: Record) {
	if r.has_node {
		write_string(b, r.node)
	} else {
		strings.write_string(b, "null")
	}
}

// The field order of a successful write.
write_record :: proc(b: ^strings.Builder, r: Record) {
	strings.write_string(b, `{"recordId":`)
	strings.write_i64(b, r.id)
	strings.write_string(b, `,"memoryId":`)
	write_string(b, r.memory_id)
	strings.write_string(b, `,"workflowId":`)
	write_string(b, r.workflow)
	strings.write_string(b, `,"nodeId":`)
	write_node(b, r)
	strings.write_string(b, `,"registeredAt":`)
	write_string(b, r.registered_at)
	strings.write_string(b, `,"tags":`)
	write_strings(b, r.tags)
	strings.write_string(b, `,"relatedRecordIds":`)
	write_ids(b, r.related)
	strings.write_string(b, `,"files":`)
	write_strings(b, r.files)
	strings.write_string(b, `,"payload":`)
	strings.write_string(b, r.payload)
	strings.write_byte(b, '}')
}

// The recursively sorted form used by queries and stored snapshots.
write_sorted_record :: proc(b: ^strings.Builder, r: Record) {
	strings.write_string(b, `{"files":`)
	write_strings(b, r.files)
	strings.write_string(b, `,"memoryId":`)
	write_string(b, r.memory_id)
	strings.write_string(b, `,"nodeId":`)
	write_node(b, r)
	strings.write_string(b, `,"payload":`)
	strings.write_string(b, r.payload)
	strings.write_string(b, `,"recordId":`)
	strings.write_i64(b, r.id)
	strings.write_string(b, `,"registeredAt":`)
	write_string(b, r.registered_at)
	strings.write_string(b, `,"relatedRecordIds":`)
	write_ids(b, r.related)
	strings.write_string(b, `,"tags":`)
	write_strings(b, r.tags)
	strings.write_string(b, `,"workflowId":`)
	write_string(b, r.workflow)
	strings.write_byte(b, '}')
}

// Sorted distinct copy by UTF-8 bytes. Entries borrow the input strings.
distinct_strings :: proc(list: []string, allocator := context.allocator) -> ([]string, bool) {
	out, err := make([]string, len(list), allocator)
	if err != nil {
		return nil, false
	}
	copy(out, list)
	slice.sort(out)
	return slice.unique(out), true
}

distinct_ids :: proc(list: []i64, allocator := context.allocator) -> ([]i64, bool) {
	out, err := make([]i64, len(list), allocator)
	if err != nil {
		return nil, false
	}
	copy(out, list)
	slice.sort(out)
	return slice.unique(out), true
}
