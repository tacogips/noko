#+build darwin
// Step names. A journal has step indices only; the names are in the run's
// source, which must be the one the journal header names.
package timeline_screen

import "core:crypto/sha2"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"

import flowplan "../../flowplan"

@(private)
MAX_SOURCE :: 1 << 20
@(private)
MAX_PARAMETERS :: 64

// Adds the parameters of one definition that have no default. The inputs of a
// run are not stored, so each gets its own placeholder: equal texts could make
// two branch labels equal. Only names and kinds are used, never a bound text.
@(private)
add_required :: proc(definition: json.Object, out: ^[MAX_PARAMETERS]flowplan.Binding, values: ^[MAX_PARAMETERS][4]u8, count: ^int) -> bool {
	list, listed := definition["parameters"].(json.Array)
	if !listed {return true}
	next: for item in list {
		parameter, is_object := item.(json.Object)
		if !is_object {return false}
		if "default" in parameter {continue}
		name, named := parameter["name"].(json.String)
		if !named {return false}
		for b in out[:count^] {
			if b.name == name {continue next}
		}
		if count^ >= MAX_PARAMETERS {return false}
		out[count^] = {name = name, value = fmt.bprintf(values[count^][:], "p%d", count^)}
		count^ += 1
	}
	return true
}

// Fills r.steps and r.kinds. Any failure leaves them empty: the screen then
// numbers the steps, and that is no problem of the run.
@(private)
read_names :: proc(r: ^Reader, run: u64, definition: [32]u8) {
	r.steps, r.kinds = nil, nil
	free_all(virtual.arena_allocator(&r.names))
	source, err := make([]u8, MAX_SOURCE, r.allocator)
	if err != nil {return}
	defer delete(source, r.allocator)
	n, state := r.store.file(r.store.user, r.home, run, "source", source)
	if state != .Read || n <= 0 || n > len(source) {return}
	// The digest first: nothing of another source is parsed.
	digest: [32]u8
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, source[:n])
	sha2.final(&hash, digest[:])
	if digest != definition {return}
	scratch := virtual.arena_allocator(&r.scratch)
	context.allocator = scratch
	value, jerr := json.parse(source[:n], .JSON, false, scratch)
	if jerr != .None {return}
	root, is_object := value.(json.Object)
	if !is_object {return}
	bindings: [MAX_PARAMETERS]flowplan.Binding
	values: [MAX_PARAMETERS][4]u8
	count := 0
	if !add_required(root, &bindings, &values, &count) {return}
	if bases, has_bases := root["bases"].(json.Array); has_bases {
		for base in bases {
			object, ok := base.(json.Object)
			if ok && !add_required(object, &bindings, &values, &count) {return}
		}
	}
	plan, _ := flowplan.compile(source[:n], bindings[:count], r.allocator)
	if plan == nil {return}
	defer flowplan.release(&plan)
	total := 0
	for {
		_, ok := flowplan.step(&plan, flowplan.Step_Index(total))
		if !ok {break}
		total += 1
	}
	names := virtual.arena_allocator(&r.names)
	ids, ierr := make([]string, total, names)
	kinds, kerr := make([]flowplan.Node_Kind, total, names)
	if ierr != nil || kerr != nil {return}
	for i in 0 ..< total {
		step, ok := flowplan.step(&plan, flowplan.Step_Index(i))
		if !ok {return}
		node, found := flowplan.node(&plan, step.node)
		if !found {return}
		id, cerr := strings.clone(step.id, names) // the view borrows the plan
		if cerr != nil {return}
		ids[i], kinds[i] = id, node.kind
	}
	r.steps, r.kinds = ids, kinds
}
