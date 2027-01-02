package local

// Invocation-owned mechanical view of the immutable compiler records. It is
// never admitted here: execute must finish authority and conversion checks first.
import "core:mem"
import fp ".."
import fr "../../flowrun"
import statestep "../../statestep"

#assert(fr.MAX_NODES == 128 && fr.MAX_STEPS == 128 && fr.MAX_ITEMS == 8 &&
	fr.MAX_CONCURRENCY == 2 && fr.MAX_BUDGET == 256 &&
	fr.MAX_JOINED_BYTES == 196633 && fr.MAX_TEXT_BYTES == 4096)
#assert(fr.MAX_DYNAMIC_ITEMS + 2 == fr.MAX_BUDGET)
#assert(fp.MAX_SLEEP_MS == fr.MAX_DEADLINE_MS && fr.MAX_RESULT_BYTES == 65536)

@(private)
POOL_LIMIT :: 2 * 128 * 128 + (128 + 256 + 256 * 8) * 4096 + fp.QUESTION_MAX_PROMPT

@(private)
View :: struct {
	plan: ^fr.Plan,
	pool: []u8,
	a: mem.Allocator,
}

@(private)
release_view :: proc(v: ^View) {
	if v.pool != nil {
		mem.zero_explicit(raw_data(v.pool), len(v.pool))
		delete(v.pool, v.a)
	}
	if v.plan != nil {
		mem.zero_explicit(v.plan, size_of(fr.Plan))
		free(v.plan, v.a)
	}
	v^ = {}
}

@(private)
put :: proc(v: ^View, s: string) -> (fr.Span, bool) {
	p := v.plan
	if p.pool_len > len(v.pool) || len(s) > len(v.pool) - p.pool_len {return {}, false}
	span := fr.Span{off = u32(p.pool_len), len = u32(len(s))}
	copy(v.pool[p.pool_len:p.pool_len + len(s)], transmute([]u8)s)
	p.pool_len += len(s)
	return span, true
}

// Builds from checked accessors only. A failure never publishes an admitted view.
@(private)
make_view :: proc(source: ^fp.Plan, a: mem.Allocator, windows := false) -> (v: View, code: fp.Code) {
	v.a = a
	s, ok := fp.summary(source)
	if !ok || s.nodes > fr.MAX_NODES || s.steps > fr.MAX_STEPS {return v, .Internal}
	p, err := new(fr.Plan, a)
	if err != nil {return v, .Out_Of_Memory}
	v.plan = p
	pool, perr := make([]u8, POOL_LIMIT, a)
	if perr != nil {release_view(&v); return v, .Out_Of_Memory}
	v.pool = pool
	p.pool = pool
	p.n_nodes, p.n_steps, p.entry, p.agents = int(s.nodes), int(s.steps), u32(s.entry), int(s.agents)
	width := s.max_width if s.max_width != 0 else fr.MAX_CONCURRENCY
	p.commands = int(s.commands)
	p.plugins = int(s.plugins)
	if p.entry >= s.steps {release_view(&v); return v, .Internal}
	for i in 0 ..< s.nodes {
		n, found := fp.node(source, fp.Node_Index(i))
		if !found {release_view(&v); return v, .Internal}
		id, copied := put(&v, n.id)
		if !copied {release_view(&v); return v, .Internal}
		p.nodes[i].id = id
		p.nodes[i].access = n.access
		switch n.kind {
		case .Literal:
			p.nodes[i].kind = .Literal
			value, d := fp.literal(source, fp.Node_Index(i))
			if d.code != .None {release_view(&v); return v, .Internal}
			span, success := put(&v, value)
			if !success {release_view(&v); return v, .Internal}
			p.nodes[i].text = span
		case .Pass: p.nodes[i].kind = .Pass
		case .Fail: p.nodes[i].kind = .Fail
		case .Agent: p.nodes[i].kind = .Agent
		case .Command:
			p.nodes[i].kind = .Command
			c, known := fp.command(source, fp.Node_Index(i))
			if !known {release_view(&v); return v, .Internal}
			p.nodes[i].repeatable = c.repeatable
		case .Sleep: p.nodes[i].kind = .Sleep
		case .Data: p.nodes[i].kind = .Data
		case .Container:
			p.nodes[i].kind = .Container
			c, known := fp.container(source, fp.Node_Index(i))
			if !known {release_view(&v); return v, .Internal}
			p.nodes[i].repeatable = c.repeatable
		case .Records:
			p.nodes[i].kind = .Records
			r, known := fp.records(source, fp.Node_Index(i))
			if !known {release_view(&v); return v, .Internal}
			p.nodes[i].repeatable = r.repeatable || statestep.effect_of(r.op, r.load) != .Write
		case .Git: p.nodes[i].kind, p.nodes[i].repeatable = .Git, true
		case .Plugin:
			p.nodes[i].kind = .Plugin
			g, known := fp.plugin(source, fp.Node_Index(i))
			if !known {release_view(&v); return v, .Internal}
			p.nodes[i].repeatable = g.repeatable
		case .Workflow: p.nodes[i].kind = .Workflow
		case .Native:
			if _, _, known := fp.native(source, fp.Node_Index(i)); !known {release_view(&v); return v, .Internal}
			p.nodes[i].kind = .Plugin
		case .Media:
			if _, known := fp.media(source, fp.Node_Index(i)); !known {release_view(&v); return v, .Internal}
			p.nodes[i].kind = .Plugin
		}
	}
	for i in 0 ..< s.steps {
		st, found := fp.step(source, fp.Step_Index(i))
		if !found || u32(st.node) >= s.nodes {release_view(&v); return v, .Internal}
		row := &p.steps[i]
		id, copied := put(&v, st.id)
		if !copied {release_view(&v); return v, .Internal}
		row.id, row.node = id, u32(st.node)
		switch st.role {
		case .Ordinary: row.role = .Ordinary
		case .Join: row.role, row.owner = .Join, u32(st.owner)
		case .Worker:
			row.role, row.owner = .Worker, u32(st.owner)
			owner, exists := fp.step(source, st.owner)
			if !exists || owner.route != .Fanout {release_view(&v); return v, .Internal}
			e, valid := fp.edge(source, owner.first)
			if !valid || u32(e.join) >= s.steps {release_view(&v); return v, .Internal}
			row.follow = u32(e.join)
			row.dynamic_worker = e.dynamic_items
		}
		switch st.route {
		case .Finish: row.succ = .Finish
		case .Local, .Branch, .Fanout:
			e, valid := fp.edge(source, st.first)
			if !valid || u32(e.source) != i || u32(e.destination) >= s.steps {release_view(&v); return v, .Internal}
			row.a = u32(e.destination)
			switch st.route {
			case .Local: row.succ = .Local
			case .Branch:
				row.succ = .Branch
				other, valid_other := fp.edge(source, fp.Edge_Index(u32(st.first) + 1))
				if !valid_other || u32(other.source) != i || u32(other.destination) >= s.steps {release_view(&v); return v, .Internal}
				row.b = u32(other.destination)
				value, d := fp.operand(source, st.first)
				if d.code != .None {release_view(&v); return v, .Internal}
				span, success := put(&v, value)
				if !success {release_view(&v); return v, .Internal}
				row.eq = span
			case .Fanout:
				if e.dynamic_items {
					d, known := fp.items_source(source, st.first)
					if !known || !e.wave || e.items != 0 || u32(e.join) >= s.steps ||
					   e.concurrency == 0 || e.concurrency > fr.MAX_CONCURRENCY {release_view(&v); return v, .Internal}
					from, success := put(&v, d.pointer)
					if !success {release_view(&v); return v, .Internal}
					row.succ, row.b, row.conc = .Fanout, u32(e.join), min(e.concurrency, width)
					row.dynamic_source, row.items_from = true, from
					if d.dependencies {
						branch, branch_ok := put(&v, d.branch_id_from)
						parents, parents_ok := put(&v, d.depends_on_from)
						if !branch_ok || !parents_ok {release_view(&v); return v, .Internal}
						row.dependencies, row.retry_failed = true, d.retry_failed
						row.branch_id_from, row.depends_on_from = branch, parents
						switch d.failure_policy {
						case .Fail_Fast: row.failure_policy = .Fail_Fast
						case .Collect_All: row.failure_policy = .Collect_All
						case .Collect_Partial: row.failure_policy = .Collect_Partial
						}
					}
					if d.mixed {
						if !project_mixed(source, e, d, s.steps, row) {
							release_view(&v); return v, .Internal
						}
					}
					p.dynamics += 1
					break
				}
				// A window source keeps zero legacy items. Its operands live in the
					// companion table and only an opted in caller may project it.
					w, known := fp.window_edge(source, st.first)
					if !known {release_view(&v); return v, .Internal}
					if w.tagged {
						if !windows || !e.wave || e.items != 0 || u32(e.join) >= s.steps ||
						   w.count > fp.WINDOW_MAX_ITEMS || w.concurrency == 0 || w.concurrency > fr.MAX_CONCURRENCY {
							release_view(&v); return v, .Internal
						}
						row.succ, row.b, row.conc = .Fanout, u32(e.join), min(w.concurrency, width)
						break
					}
					if !e.wave || u32(e.join) >= s.steps || e.items == 0 || e.items > fr.MAX_ITEMS || e.concurrency == 0 || e.concurrency > fr.MAX_CONCURRENCY || e.concurrency > e.items {release_view(&v); return v, .Internal}
				row.succ, row.b, row.n_items, row.conc = .Fanout, u32(e.join), e.items, min(e.concurrency, width)
				for k in 0 ..< e.items {
					value, d := fp.item_text(source, st.first, k)
					if d.code != .None {release_view(&v); return v, .Internal}
					span, success := put(&v, value)
					if !success {release_view(&v); return v, .Internal}
					row.items[k] = span
				}
			case .Finish: unreachable()
			}
		}
	}
	for row in p.steps[:p.n_steps] {
		if fr.kind_traits(p.nodes[row.node].kind).versioned {p.versioned += 1}
		if p.nodes[row.node].kind == .Container {p.containers += 1}
		if p.nodes[row.node].kind == .Records {p.records += 1}
		if p.nodes[row.node].kind == .Git {
			p.gits += 1
			if g, known := fp.git(source, fp.Node_Index(row.node)); known && g.op == .Push {p.pushes += 1}
		}
		if p.nodes[row.node].kind == .Workflow {p.calls += 1}
	}
	// A dynamic fan-out needs versioned records even over old kinds only.
	p.versioned += p.dynamics
	if s.natives != 0 && (p.versioned != int(s.natives) || p.plugins != 0) {
		release_view(&v); return v, .Internal
	}
	if !put_question(&v, source) {release_view(&v); return v, .Internal}
	return v, .None
}

// Lowers the checked question record onto its source row. The durable host
// reads it back through the flowrun accessors.
@(private)
put_question :: proc(v: ^View, source: ^fp.Plan) -> bool {
	q, status := fp.question(source)
	if status == .Absent {return true}
	p := v.plan
	if status != .Present || q.response != .Boolean || !q.required || int(q.source) >= int(p.n_steps) {return false}
	row := &p.steps[q.source]
	if row.succ != .Fanout || row.a != u32(q.worker) || row.b != u32(q.join) || row.conc != 1 ||
	   q.item >= u32(row.n_items) || p.nodes[p.steps[q.worker].node].kind != .Agent {
		return false
	}
	span, copied := put(v, q.prompt)
	if !copied {return false}
	row.has_q, row.q_item, row.q_prompt = true, q.item, span
	return true
}
