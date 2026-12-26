#+build darwin
package main

// The durable inventory behind the version two console grant
// (docs/migration/noko-graphql-console-inventory.md). Membership comes from the
// private instance store. Controller, source and time evidence come from the
// trusted parent. A load is staged in the spare slot and published only after
// the read ticket is released.

import "core:fmt"
import "core:mem"
import ch "../../consolehost"
import cgql "../../consolegraphql"
import cv "../../consoleview"
import fp "../../flowplan"
import ins "../../instances"
import x "../../instanceexecution"
import sa "../../servingadmission"

#assert(cv.MAX_KEYS == ins.PAGE_LIMIT)

CONSOLE_SLOT_TEXT :: 48 * 1024

// One owned publication. Strings of the definitions point into text.
Console_Slot :: struct {
	text:           [CONSOLE_SLOT_TEXT]u8,
	used, count:    int,
	definitions:    [cv.MAX_KEYS]cv.Definition,
	metadata:       [cv.MAX_KEYS]cv.Metadata,
	bindings:       [cv.MAX_KEYS]cv.Binding,
	env_store:      [cv.MAX_KEYS][cv.MAX_ENV]string,
	row_revision:   [cv.MAX_KEYS]u64,
	owner:          [cv.MAX_KEYS]u64, // zero is this process
	workflow_scope: [cv.MAX_KEYS]string,
	plan_revision:  [cv.MAX_KEYS]string,
	plan_instance:  [cv.MAX_KEYS]string,
}

Console_Inventory :: struct {
	slots:     [2]Console_Slot,
	current:   int,
	staged:    bool,
	candidate: cv.Candidate, // the staged load
	pin:       ins.Root_Pin,
	// Controller generation floors, applied only when a read is released.
	floor:     [cv.MAX_KEYS]u64,
	pending:   [cv.MAX_KEYS]u64,
}

@(private = "file")
console_target :: proc(console: ^Console_Host) -> ins.Target {
	scope := ins.Scope.User if console.v2.partition == ch.PARTITION_USER else ins.Scope.Project
	return {root = console.g.root, profile = console.profile, scope = scope}
}

@(private = "file")
slot_text :: proc(slot: ^Console_Slot, s: string) -> (string, bool) {
	if len(s) > CONSOLE_SLOT_TEXT - slot.used { return "", false }
	start := slot.used
	slot.used += copy(slot.text[start:], s)
	return string(slot.text[start:slot.used]), true
}

@(private = "file")
console_clone :: proc(arena: mem.Allocator, s: string) -> (string, bool) {
	out, err := make([]u8, len(s), arena)
	if err != nil { return "", false }
	copy(out, s)
	return string(out), true
}

@(private = "file")
digest_hex :: proc(digest: [32]u8) -> (out: [64]u8) {
	alphabet := "0123456789abcdef"
	digits := digest
	for b, i in digits {
		out[i * 2] = alphabet[b >> 4]
		out[i * 2 + 1] = alphabet[b & 15]
	}
	return
}

// The one record of a key. A second record with the same key refuses.
@(private = "file")
index_of :: proc(records: []$T, id: string) -> (int, bool) {
	found := -1
	for record, i in records {
		if record.id != id { continue }
		if found >= 0 { return 0, false }
		found = i
	}
	return found, found >= 0
}

// Copy the authorized rows and their parent records into an empty slot.
@(private = "file")
console_fill :: proc(console: ^Console_Host, slot: ^Console_Slot, reply: ^ch.Reply_V2, rows: []ins.Instance) -> bool {
	ids, ids_err := make([]string, len(rows), context.allocator)
	if ids_err != nil { return false }
	defer delete(ids)
	for &row, i in rows { ids[i] = ins.text_string(&row.identity) }
	visible: [cv.MAX_KEYS]int
	n, ok := cv.select_visible(ids, ch.launch_allow(&console.v2), visible[:])
	if !ok || reply.n_members != n || reply.n_metas != n || reply.n_controllers != n { return false }
	for at in 0 ..< n {
		row := &rows[visible[at]]
		id := ids[visible[at]]
		mi := index_of(reply.members[:reply.n_members], id) or_return
		ti := index_of(reply.metas[:reply.n_metas], id) or_return
		ci := index_of(reply.controllers[:reply.n_controllers], id) or_return
		member, meta, control := reply.members[mi], reply.metas[ti], reply.controllers[ci]
		if member.row_revision != row.revision { return false }
		if row.workflow_scope != .Auto && ins.workflow_scope_names[row.workflow_scope] != member.workflow_scope { return false }
		d := &slot.definitions[at]
		d.id = slot_text(slot, id) or_return
		d.workflow_id = slot_text(slot, ins.text_string(&row.binding.workflow)) or_return
		d.source_id = slot_text(slot, meta.source_id) or_return
		d.name = slot_text(slot, ins.text_string(&row.display_name)) or_return
		cursor, names := 0, 0
		for {
			variable := ins.env_next(&row.env, &cursor) or_break
			if names == cv.MAX_ENV { return false }
			slot.env_store[at][names] = slot_text(slot, variable.name) or_return
			names += 1
		}
		d.env = slot.env_store[at][:names]
		slot.metadata[at] = {id = d.id, kind = meta.kind, is_default = meta.is_default, enabled_at_launch = meta.enabled}
		bound := slot_text(slot, control.bound_to) or_return
		owner := uintptr(rawptr(&console.controller)) if control.owner == 0 else uintptr(control.owner)
		slot.bindings[at] = {key = d.id, bound_to = bound, owner = owner}
		slot.row_revision[at] = row.revision
		slot.owner[at] = control.owner
		slot.workflow_scope[at] = slot_text(slot, member.workflow_scope) or_return
		slot.plan_revision[at] = slot_text(slot, member.plan_revision) or_return
		slot.plan_instance[at] = slot_text(slot, member.plan_instance) or_return
	}
	slot.count = n
	return true
}

// Validate one load into the spare slot. The published value is untouched.
@(private = "file")
console_stage :: proc(console: ^Console_Host, reply: ^ch.Reply_V2) -> bool {
	inv := console.inventory
	if !cv.revision_admits(console.publication.published, console.publication.value.revision, reply.revision, true) { return false }
	result := ins.execute(console_target(console), {verb = .List, all = true})
	defer {
		if len(result.items) > 0 { mem.zero_explicit(raw_data(result.items), len(result.items) * size_of(ins.Instance)) }
		ins.result_release(&result)
	}
	if result.error != .None { return false }
	slot := &inv.slots[1 - inv.current]
	mem.zero_explicit(slot, size_of(Console_Slot))
	if !console_fill(console, slot, reply, result.items) { return false }
	n := slot.count
	inv.candidate = {
		profile = console.profile,
		revision = reply.revision,
		definitions = slot.definitions[:n],
		metadata = slot.metadata[:n],
		controllers = slot.bindings[:n],
	}
	if !cv.candidate_valid(inv.candidate, console.profile) { return false }
	inv.staged = true
	return true
}

// Commit or discard the staged load after the ticket was checked.
console_inventory_settle :: proc(console: ^Console_Host, released: bool) -> bool {
	inv := console.inventory
	if inv == nil { return released }
	ok := released
	if inv.staged {
		if ok && cv.publish(&console.publication, inv.candidate, console.profile) == .Ok {
			inv.current = 1 - inv.current
			mem.zero_explicit(&inv.slots[1 - inv.current], size_of(Console_Slot))
			inv.floor = {}
		} else {
			mem.zero_explicit(&inv.slots[1 - inv.current], size_of(Console_Slot))
			ok = false
		}
		inv.staged = false
		inv.candidate = {}
	}
	if ok {
		for generation, i in inv.pending {
			if generation > inv.floor[i] { inv.floor[i] = generation }
		}
	}
	inv.pending = {}
	return ok
}

// Every key needs one fresh observation. Only the key bound to this process
// takes the actual admission sample.
@(private = "file")
console_observe_keys :: proc(console: ^Console_Host, slot: ^Console_Slot, reply: ^ch.Reply_V2, own: cv.Sample, out: []cv.Observed) -> bool {
	inv := console.inventory
	external := 0
	for i in 0 ..< slot.count {
		sample := own
		if slot.owner[i] != 0 {
			external += 1
			at := index_of(reply.samples[:reply.n_samples], slot.definitions[i].id) or_return
			s := reply.samples[at]
			if s.owner != slot.owner[i] || (s.attached && s.generation < (0 if inv.staged else inv.floor[i])) { return false }
			sample = {known = true, attached = s.attached, admission_open = s.open, generation = s.generation, running = int(s.running), queued = int(s.queued)}
			if s.attached { inv.pending[i] = s.generation }
		}
		out[i] = cv.observe(sample) or_return
	}
	return reply.n_samples == external
}

// The owned copy of one key's locked projection.
@(private = "file")
Console_Key_Read :: struct {
	arena:        mem.Allocator,
	ok, live:     bool,
	row_revision: u64,
	workflow:     string,
	selection:    x.Selection,
	source:       []u8,
	history:      []x.Record, // nonretired, admission order
}

@(private = "file")
console_visit :: proc(ctx: rawptr, p: ^ins.Key_View) -> ins.Change {
	read := cast(^Console_Key_Read)ctx
	read.live = p.live
	read.row_revision = p.row.revision
	read.selection = p.selection
	workflow := p.row.binding.workflow
	name, cloned := console_clone(read.arena, ins.text_string(&workflow))
	source, source_err := make([]u8, len(p.source), read.arena)
	count := 0
	for item in p.history {
		if !item.retired { count += 1 }
	}
	history, history_err := make([]x.Record, count, read.arena)
	if !cloned || source_err != nil || history_err != nil { return {} }
	copy(source, p.source)
	at := 0
	for item in p.history {
		if item.retired { continue }
		history[at] = item.record
		at += 1
	}
	read.workflow, read.source, read.history, read.ok = name, source, history, true
	return {}
}

@(private = "file")
console_read_keys :: proc(console: ^Console_Host, slot: ^Console_Slot, arena: mem.Allocator, out: []Console_Key_Read) -> bool {
	for i in 0 ..< slot.count {
		out[i] = {arena = arena}
		why := ins.execution_transact(console_target(console), slot.definitions[i].id, false, &console.inventory.pin, &out[i], console_visit)
		k := out[i]
		if why != .None || !k.ok || !k.live || k.row_revision != slot.row_revision[i] || k.workflow != slot.definitions[i].workflow_id {
			return false
		}
	}
	return true
}

// Rows, selections and histories did not move during the slow reads.
@(private = "file")
console_unchanged :: proc(before, after: []Console_Key_Read) -> bool {
	for k, i in before {
		other := after[i]
		if k.row_revision != other.row_revision || k.selection != other.selection || len(k.history) != len(other.history) { return false }
		for record, j in k.history {
			if record != other.history[j] { return false }
		}
	}
	return true
}

// Compile the selected source and copy its graph. Branch transitions carry a
// condition the console cannot describe, so such a graph is refused.
@(private = "file")
console_graph :: proc(slot: ^Console_Slot, i: int, key: Console_Key_Read, source: ch.Source_Record, arena: mem.Allocator) -> (out: cv.Workflow, ok: bool) {
	if !key.selection.present || len(key.source) == 0 { return }
	plan, diagnostic := fp.compile(key.source, nil, context.allocator)
	defer fp.release(&plan)
	if plan == nil || diagnostic.code != .None || fp.admit(&plan, {roles = {.Compute}}).code != .None { return }
	summary := fp.summary(&plan) or_return
	revision, instance := digest_hex(summary.revision), digest_hex(summary.instance)
	if summary.revision != key.selection.digests.revision || summary.instance != key.selection.digests.instance ||
	   string(revision[:]) != slot.plan_revision[i] || string(instance[:]) != slot.plan_instance[i] || summary.id != key.workflow {
		return
	}
	if summary.nodes > cv.MAX_NODES || summary.steps > cv.MAX_STEPS { return }
	nodes, nodes_err := make([]cv.Node, int(summary.nodes), arena)
	steps, steps_err := make([]cv.Step, int(summary.steps), arena)
	edges, edges_err := make([]cv.Transition, int(summary.steps), arena)
	if nodes_err != nil || steps_err != nil || edges_err != nil { return }
	for &node, at in nodes {
		view := fp.node(&plan, fp.Node_Index(at)) or_return
		node.id = console_clone(arena, view.id) or_return
		#partial switch view.kind {
		case .Literal: node.kind = "literal"
		case .Pass: node.kind = "pass"
		case .Fail: node.kind = "fail"
		case: return
		}
		switch view.role {
		case .Compute: node.role = "compute"
		case .Assistant, .Reviewer: return
		}
	}
	for &step, at in steps {
		view := fp.step(&plan, fp.Step_Index(at)) or_return
		if int(view.node) >= len(nodes) { return }
		step.id = console_clone(arena, view.id) or_return
		step.node_id = nodes[int(view.node)].id
		switch view.role {
		case .Ordinary: step.role = ""
		case .Worker: step.role = "worker"
		case .Join: step.role = "join"
		}
	}
	count := 0
	for _, at in steps {
		view := fp.step(&plan, fp.Step_Index(at)) or_return
		switch view.route {
		case .Finish:
		case .Branch: return
		case .Local, .Fanout:
			edge := fp.edge(&plan, view.first) or_return
			if int(edge.destination) >= len(steps) { return }
			join := ""
			if view.route == .Fanout {
				if int(edge.join) >= len(steps) { return }
				join = steps[int(edge.join)].id
			}
			edges[count] = {from = steps[at].id, to = steps[int(edge.destination)].id, join = join}
			count += 1
		}
	}
	if int(summary.entry) >= len(steps) { return }
	d := slot.definitions[i]
	out = {
		source_id = d.source_id,
		name = console_clone(arena, source.name) or_return,
		workflow_id = d.workflow_id,
		scope = slot.workflow_scope[i],
		source_kind = cv.source_kind_name(slot.metadata[i].kind),
		entry = steps[int(summary.entry)].id,
		manager = console_clone(arena, source.manager) or_return,
		steps = steps,
		transitions = edges[:count],
		nodes = nodes,
	}
	return out, cv.workflow_valid(out) && cv.transitions_unique(out)
}

// Graphs, then the newest runs across every visible key, each confirmed by its
// own run store.
@(private = "file")
console_overview_view :: proc(console: ^Console_Host, slot: ^Console_Slot, reply: ^ch.Reply_V2, arena: mem.Allocator, view: ^cgql.View) -> bool {
	n := slot.count
	keys, keys_err := make([]Console_Key_Read, n, arena)
	graphs, graphs_err := make([]cv.Workflow, n, arena)
	unique, unique_err := make([]cv.Workflow, n, arena)
	owner_of, owner_err := make([]int, n, arena)
	if keys_err != nil || graphs_err != nil || unique_err != nil || owner_err != nil { return false }
	if reply.n_sources != n || !console_read_keys(console, slot, arena, keys) { return false }
	count, total := 0, 0
	for i in 0 ..< n {
		source := index_of(reply.sources[:reply.n_sources], slot.definitions[i].id) or_return
		graphs[i] = console_graph(slot, i, keys[i], reply.sources[source], arena) or_return
		total += len(keys[i].history)
		key := cv.workflow_key(graphs[i])
		place := 0
		for place < count && cv.workflow_key_less(cv.workflow_key(unique[place]), key) { place += 1 }
		if place < count && cv.workflow_key(unique[place]) == key {
			if !cv.workflow_equal(unique[place], graphs[i]) || keys[owner_of[place]].selection.digests != keys[i].selection.digests { return false }
			continue
		}
		for j := count; j > place; j -= 1 { unique[j], owner_of[j] = unique[j - 1], owner_of[j - 1] }
		unique[place], owner_of[place] = graphs[i], i
		count += 1
	}
	sessions, sessions_err := make([]u64, total, arena)
	records, records_err := make([]x.Record, total, arena)
	key_of, key_of_err := make([]int, total, arena)
	order, order_err := make([]int, total, arena)
	if sessions_err != nil || records_err != nil || key_of_err != nil || order_err != nil { return false }
	at := 0
	for i in 0 ..< n {
		for record in keys[i].history {
			sessions[at], records[at], key_of[at] = record.session, record, i
			at += 1
		}
	}
	if !cv.order_sessions(sessions, order) { return false }
	shown := min(total, cv.MAX_RUNS)
	if reply.n_runs != shown { return false }
	runs, runs_err := make([]cgql.Run_View, shown, arena)
	if runs_err != nil { return false }
	for index, position in order[:shown] {
		record, i := records[index], key_of[index]
		found := -1
		for evidence, j in reply.runs[:reply.n_runs] {
			if evidence.session != record.session { continue }
			if found >= 0 { return false }
			found = j
		}
		if found < 0 { return false }
		evidence := reply.runs[found]
		id := slot.definitions[i].id
		if evidence.id != id || evidence.revision != record.revision || record.selected != keys[i].selection.digests { return false }
		root := fmt.aprintf("%s/run-%d", console.g.root, record.session, allocator = arena)
		// An ended run is read once: its end and its receipt facts come from the
		// same head.
		receipt: Console_Receipt
		if x.active(record.phase) {
			receipt = console.read(console.read_ctx, root, record.session) or_return
		} else {
			pinned := console.terminal(console.read_ctx, root, record.session, record.selected.revision, record.selected.instance)
			confirmed := (record.phase == .Completed && pinned.end == .Completed) || (record.phase == .Failed && pinned.end == .Failed) ||
				(record.phase == .Cancelled && pinned.end == .Cancelled)
			if !confirmed { return false }
			receipt = console_receipt({run_id = record.session, revision = pinned.revision, chain = pinned.chain, terminal = {cause = pinned.cause}})
			if receipt.cause == "" { return false }
		}
		active, active_err := make([]string, evidence.actives, arena)
		if active_err != nil { return false }
		for &step, j in active { step = console_clone(arena, reply.active[evidence.active_from + j]) or_return }
		run := cv.Run{
			instance = id,
			workflow = slot.definitions[i].workflow_id,
			status = console_clone(arena, evidence.status) or_return,
			current = console_clone(arena, evidence.current) or_return,
			updated_at = console_clone(arena, evidence.updated_at) or_return,
			active = active,
		}
		chain := receipt.chain
		if !cv.run_valid(run, graphs[i], id, {revision = receipt.revision, chain = string(chain[:]), cause = receipt.cause}) { return false }
		runs[position] = {run = run, session = record.session}
	}
	again, again_err := make([]Console_Key_Read, n, arena)
	if again_err != nil || !console_read_keys(console, slot, arena, again) || !console_unchanged(keys, again) { return false }
	view.workflows = unique[:count]
	view.runs = runs
	view.runs_truncated = total > shown || reply.runs_truncated
	view.workflows_truncated = reply.workflows_truncated
	return true
}

// One version two observation: request, evidence, then the store.
console_inventory_read :: proc(console: ^Console_Host, grant: Console_Grant, request: cgql.Request, arena: mem.Allocator) -> (view: cgql.View, ok: bool) {
	g := console.g
	inv := console.inventory
	if inv == nil || console.channel.fenced { return }
	operation := ch.Operation.List
	switch request.query {
	case .Instances: operation = .List
	case .Instance: operation = .Detail
	case .Overview: operation = .Overview
	}
	buffer, buffer_err := make([]u8, ch.MAX_FRAME, arena)
	reply, reply_err := new(ch.Reply_V2, arena)
	if buffer_err != nil || reply_err != nil { return }
	if !ch.channel_ready(&console.channel) || !console_request(console, ch.operation_names[operation]) { return }
	wait := Console_Wait{g = g, deadline = sa.sat_add(grant.started, CONSOLE_INVENTORY_NS)}
	if !ch.channel_reply_v2(&console.channel, buffer, reply, console.profile, console.v2.partition,
		grant.ticket.generation, grant.ticket.ordinal, operation, console_alive, &wait) {
		return
	}
	slot := &inv.slots[inv.current]
	revision: i64
	if reply.load {
		if !console_stage(console, reply) { return }
		slot = &inv.slots[1 - inv.current]
		revision = reply.revision
	} else {
		if !console.publication.published || reply.revision != console.publication.value.revision { return }
		revision = reply.revision
	}
	observed, observed_err := make([]cv.Observed, slot.count, arena)
	items, items_err := make([]cgql.Instance_View, slot.count, arena)
	keys, keys_err := make([]string, slot.count, arena)
	if observed_err != nil || items_err != nil || keys_err != nil { return }
	if !console_observe_keys(console, slot, reply, grant.sample, observed) { return }
	for i in 0 ..< slot.count {
		keys[i] = slot.definitions[i].id
		items[i] = {
			definition = slot.definitions[i],
			metadata = slot.metadata[i],
			observed = observed[i],
			scope = console.v2.partition,
			workflow_scope = slot.workflow_scope[i],
		}
	}
	view = {profile = console.profile, revision = revision, items = items}
	switch request.query {
	case .Instances:
		from, to, more := cv.page_bounds(keys, request.after, request.has_after, request.limit)
		view.items, view.has_more = items[from:to], more
	case .Instance:
		view.items = nil
		for key, i in keys {
			if key == request.identity { view.items = items[i:i + 1] }
		}
	case .Overview:
		if !console_overview_view(console, slot, reply, arena, &view) { return view, false }
	}
	return view, true
}
