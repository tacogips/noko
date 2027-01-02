#+build darwin
// `package registry add` and `package registry list` on local configuration.
package pkgcli

import "core:fmt"
import "core:strings"
import "core:time"
import reg "../pkgregistry"

@(private)
CONFIG_FOLDER :: ".noko/workflow-packages"
@(private)
CONFIG_FILE :: "registries.json"

// An object that keeps the order in which members were added.
@(private)
Fields :: struct {
	keys:  [dynamic]string,
	items: [dynamic]Value,
}

// keys[i] and items[i] stay paired when an append fails. The member is then
// missing, which the caller's latch reports.
@(private)
field :: proc(f: ^Fields, key: string, value: Value) {
	if _, failed := append(&f.keys, key); failed != nil {return}
	if _, failed := append(&f.items, value); failed != nil {pop(&f.keys)}
}

@(private)
ordered :: proc(f: Fields) -> Value {
	return Value{kind = .Object, keys = f.keys[:], items = f.items[:], ordered = true}
}

@(private)
array :: proc(items: []Value) -> Value {
	return Value{kind = .Array, items = items}
}

@(private)
row_value :: proc(r: reg.Row) -> Value {
	f: Fields
	field(&f, "id", str(r.id))
	field(&f, "url", str(r.url))
	field(&f, "defaultBranch", str(r.branch))
	if r.has_local {field(&f, "localPath", str(r.local))}
	if r.has_registered {field(&f, "registeredAt", str(r.registered))}
	if r.has_updated {field(&f, "updatedAt", str(r.updated))}
	return ordered(f)
}

// Callers latch their allocator: a lost list here or a lost member in field
// refuses the whole document.
@(private)
row_values :: proc(rows: []reg.Row) -> []Value {
	items, failed := make([]Value, len(rows))
	if failed != nil || len(items) != len(rows) {return nil}
	for r, i in rows {items[i] = row_value(r)}
	return items
}

@(private)
config_value :: proc(rows: []reg.Row) -> Value {
	items := row_values(rows)
	f: Fields
	field(&f, "registries", array(items))
	return ordered(f)
}

// UTC RFC 3339 to whole seconds.
@(private)
timestamp :: proc() -> string {
	now := time.now()
	year, month, day := time.date(now)
	hour, minute, second := time.clock_from_time(now)
	return fmt.aprintf("%04d-%02d-%02dT%02d:%02d:%02dZ", year, int(month), day, hour, minute, second)
}

@(private)
config_base :: proc(c: Command, cwd: string) -> (string, string) {
	if !c.has_destination {return cwd, ""}
	return typed_path(cwd, c.destination)
}

@(private)
read_stamped :: proc(base: string) -> (rows: []reg.Row, stamp: string, err: string) {
	b := strings.builder_make()
	rows, err = read_config(base, &b)
	return rows, strings.to_string(b), err
}

@(private)
config_current :: proc(data: rawptr) -> string {
	_, stamp, err := read_stamped((^string)(data)^)
	return strings.concatenate({"!", err}) if err != "" else stamp
}

@(private)
proposed :: proc(rows: []reg.Row, id, url, now: string) -> (string, string) {
	all := make([dynamic]reg.Row)
	append(&all, ..rows)
	append(&all, reg.Row{id = id, url = url, branch = reg.DEFAULT_BRANCH, registered = now, updated = now, has_registered = true, has_updated = true})
	if problem := reg.problem(all[:]); problem != "" {return "", problem}
	text := encode_json(config_value(all[:]), true, true)
	if len(text) > CONFIG_LIMIT {return "", "registry config is too large"}
	return text, ""
}

@(private)
run_registry_add :: proc(c: Command, cwd: string) -> (int, string, string) {
	if len(c.operands) > 2 {return failure("unexpected package argument")}
	id := c.registry
	if !c.has_registry {
		if len(c.operands) < 1 {return failure("expected registry ID")}
		id = c.operands[0]
	}
	url := c.registry_url
	if !c.has_url {
		if len(c.operands) < 2 {return failure("expected registry URL")}
		url = c.operands[1]
	}
	// lifetime: latch is this frame; every container using it dies with the call.
	latch := Latch{backing = context.allocator}
	context.allocator = latch_allocator(&latch)
	context.temp_allocator = context.allocator
	base, problem := config_base(c, cwd)
	if problem != "" {return failure(problem)}
	now := timestamp()
	// Refuse an invalid proposal before any folder is created.
	rows, stamp, err := read_stamped(base)
	if err != "" {return failure(err)}
	content, rejected := proposed(rows, id, url, now)
	path := join(join(base, CONFIG_FOLDER), CONFIG_FILE)
	if latch.failed {return memory_failure()}
	if rejected != "" {return failure(rejected)}
	target, unsafe := open_target(path, !c.check)
	defer close_fd(target.parent)
	if unsafe != "" {return failure(unsafe)}
	if !c.check {
		// Propose again from the configuration read under the writer lock.
		rows, stamp, err = read_stamped(base)
		if err != "" {return failure(err)}
		content, rejected = proposed(rows, id, url, now)
		if latch.failed {return memory_failure()}
		if rejected != "" {return failure(rejected)}
	}
	refused := commit_write(
		target,
		{kind = .Add, check = c.check, overwrite = true, captured = stamp, content = content, data = &base, current = config_current},
	)
	if refused != "" {return failure(refused)}
	return 0, "", ""
}

// The proposed configuration without the selected rows, or the refusal.
@(private)
reduced :: proc(rows: []reg.Row, c: Command, id: string) -> (content, problem: string) {
	kept, outcome := reg.plan_removal(rows, id, c.registry_url, c.has_url, c.check)
	switch outcome {
	case .Exhausted: return "", "out of memory"
	case .Missing: return "", fmt.aprintf("registry not found: %s", id)
	case .Checked, .Commit:
	}
	return encode_json(config_value(kept), true, true), ""
}

// Configuration rows only. Registry roots and packages are never touched.
@(private)
run_registry_remove :: proc(c: Command, cwd: string) -> (int, string, string) {
	if len(c.operands) > 1 {return failure("unexpected package argument")}
	id := c.registry
	if !c.has_registry {
		if len(c.operands) < 1 {return failure("expected registry ID")}
		id = c.operands[0]
	}
	// lifetime: latch is this frame; every container using it dies with the call.
	latch := Latch{backing = context.allocator}
	context.allocator = latch_allocator(&latch)
	context.temp_allocator = context.allocator
	base, problem := config_base(c, cwd)
	if problem != "" {return failure(problem)}
	// A missing row is refused before any folder is created.
	rows, stamp, err := read_stamped(base)
	if err != "" {return failure(err)}
	content, rejected := reduced(rows, c, id)
	path := join(join(base, CONFIG_FOLDER), CONFIG_FILE)
	if latch.failed {return memory_failure()}
	if rejected != "" {return failure(rejected)}
	target, unsafe := open_target(path, !c.check)
	defer close_fd(target.parent)
	if unsafe != "" {return failure(unsafe)}
	if !c.check {
		// Plan again from the configuration read under the writer lock.
		rows, stamp, err = read_stamped(base)
		if err != "" {return failure(err)}
		content, rejected = reduced(rows, c, id)
		if latch.failed {return memory_failure()}
		if rejected != "" {return failure(rejected)}
	}
	refused := commit_write(
		target,
		{kind = .Add, check = c.check, overwrite = true, captured = stamp, content = content, data = &base, current = config_current},
	)
	if refused != "" {return failure(refused)}
	return 0, "", ""
}

@(private)
run_registry_list :: proc(c: Command, cwd: string) -> (int, string, string) {
	if len(c.operands) != 0 {return failure("unexpected package argument")}
	// lifetime: latch is this frame; every container using it dies with the call.
	latch := Latch{backing = context.allocator}
	context.allocator = latch_allocator(&latch)
	context.temp_allocator = context.allocator
	base, problem := config_base(c, cwd)
	if problem != "" {return failure(problem)}
	rows, stamp, err := read_stamped(base)
	if err != "" {return failure(err)}
	interrupt_point("read")
	changed := config_current(&base) != stamp
	if latch.failed {return memory_failure()}
	if changed {return failure("package evidence changed while reading")}
	kept := reg.filter(rows, c.registry, c.has_registry, c.registry_url, c.has_url)
	out: string
	if c.json {
		v := object({"registries"}, {array(row_values(kept))})
		out = strings.concatenate({encode_json(v), "\n"})
	} else {
		b := strings.builder_make()
		for r in kept {fmt.sbprintf(&b, "%s %s\n", r.id, r.url)}
		out = strings.to_string(b)
	}
	if latch.failed {return memory_failure()}
	return 0, out, ""
}
