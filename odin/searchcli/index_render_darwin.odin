#+build darwin
package searchcli

// Output of the index actions. Reports carry numbers and fixed words only,
// never document text, keys, paths or the index identity.

import "core:fmt"
import "core:mem"
import "core:strings"
import si "../searchindex"

@(private)
SOURCE_NAMES := [SOURCE_COUNT]string{"board", "notes"}

@(private)
action_word :: proc "contextless" (a: Index_Action) -> string {
	switch a {
	case .None: return "none"
	case .Rebuild: return "rebuild"
	case .Sync: return "sync"
	case .Status: return "status"
	case .Query: return "query"
	}
	return "none"
}

@(private)
copy_out :: proc(b: ^strings.Builder, allocator: mem.Allocator) -> ([]u8, bool) {
	text := strings.to_string(b^)
	buf, err := make([]u8, len(text), allocator)
	if err != .None {return nil, false}
	copy(buf, text)
	return buf, true
}

// Rendered completely before the first byte is written. Caller frees.
render_index :: proc(res: ^Index_Result, out: Output, allocator: mem.Allocator) -> ([]u8, bool) {
	if res.action == .Query {return render(res.rows.rows, out, allocator)}
	b := strings.builder_make(allocator)
	defer strings.builder_destroy(&b)
	json := out == .Json
	switch res.action {
	case .Rebuild, .Sync:
		r := res.report
		if json {
			fmt.sbprintf(&b, "{{\"action\":\"%s\",\"generation\":%d,\"docs\":%d,\"upserted\":%d,\"removed\":%d,\"unchanged\":%v,\"bytes\":%d}}\n", action_word(res.action), r.generation, r.docs, r.upserted, r.removed, r.unchanged, r.bytes)
		} else if r.unchanged {
			fmt.sbprintf(&b, "unchanged generation %d docs %d bytes %d\n", r.generation, r.docs, r.bytes)
		} else {
			verb := "rebuilt" if res.action == .Rebuild else "synced"
			fmt.sbprintf(&b, "%s generation %d docs %d upserted %d removed %d bytes %d\n", verb, r.generation, r.docs, r.upserted, r.removed, r.bytes)
		}
	case .Status:
		i := res.info
		all_fresh := res.grant
		for s in 0 ..< SOURCE_COUNT {
			if res.want[s] && !res.fresh[s] {all_fresh = false}
		}
		if json {
			fmt.sbprintf(&b, "{{\"generation\":%d,\"format\":%d,\"docs\":%d,\"bytes\":%d,\"fresh\":%v,\"grant_fresh\":%v,\"sources\":[", i.generation, si.FORMAT, i.docs, i.bytes, all_fresh, res.grant)
			first := true
			for s in 0 ..< SOURCE_COUNT {
				if !res.want[s] {continue}
				if !first {strings.write_byte(&b, ',')}
				first = false
				fmt.sbprintf(&b, "{{\"name\":\"%s\",\"indexed\":%v,\"applied\":%d,\"current\":%d,\"fresh\":%v}}", SOURCE_NAMES[s], i.vector.present[s], i.vector.version[s], res.current.version[s], res.fresh[s])
			}
			strings.write_string(&b, "]}\n")
		} else {
			fmt.sbprintf(&b, "index generation %d format %d docs %d bytes %d fresh %v\n", i.generation, si.FORMAT, i.docs, i.bytes, all_fresh)
			for s in 0 ..< SOURCE_COUNT {
				if !res.want[s] {continue}
				if i.vector.present[s] {
					fmt.sbprintf(&b, "%s applied %d current %d fresh %v\n", SOURCE_NAMES[s], i.vector.version[s], res.current.version[s], res.fresh[s])
				} else {
					fmt.sbprintf(&b, "%s not indexed current %d fresh false\n", SOURCE_NAMES[s], res.current.version[s])
				}
			}
			fmt.sbprintf(&b, "grant fresh %v\n", res.grant)
		}
	case .Query, .None:
		return nil, false
	}
	return copy_out(&b, allocator)
}
