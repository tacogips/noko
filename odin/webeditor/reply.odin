package webeditor

// Fixed JSON projections. Every projected string is a public identifier, a hex
// revision or token, or a fixed word, so none needs escaping. Instructions,
// literals, paths and diagnostics are never projected.

import "core:strings"

@(private)
pair :: proc(b: ^strings.Builder, key, value: string) {
	quoted(b, key)
	strings.write_byte(b, ':')
	quoted(b, value)
}

@(private)
quoted :: proc(b: ^strings.Builder, value: string) {
	strings.write_byte(b, '"')
	strings.write_string(b, value)
	strings.write_byte(b, '"')
}

@(private)
number :: proc(b: ^strings.Builder, key: string, value: int) {
	quoted(b, key)
	strings.write_byte(b, ':')
	strings.write_int(b, value)
}

@(private)
comma :: proc(b: ^strings.Builder) {
	strings.write_byte(b, ',')
}

error_body :: proc(b: ^strings.Builder, status: Status) {
	_, code := status_http(status)
	strings.write_byte(b, '{')
	pair(b, "error", code)
	strings.write_byte(b, '}')
}

// Settings metadata of the step's node. Choices are exposed as indices only.
Node_View :: struct {
	editable: bool,
	choice:   int,
	asset:    Revision,
}

definition_body :: proc(b: ^strings.Builder, g: ^Graph, views: ^[STEPS_MAX]Node_View, revision: Revision) {
	kinds := [Kind]string{.Literal = "literal", .Pass = "pass", .Fail = "fail"}
	rev := revision
	strings.write_byte(b, '{')
	pair(b, "workflowId", g.workflow)
	comma(b)
	pair(b, "revision", string(rev[:]))
	comma(b)
	pair(b, "entryStepId", g.steps[g.entry].id)
	strings.write_string(b, `,"steps":[`)
	for i in 0 ..< g.count {
		if i > 0 {comma(b)}
		strings.write_byte(b, '{')
		pair(b, "stepId", g.steps[i].id)
		comma(b)
		pair(b, "nodeId", g.steps[i].node)
		comma(b)
		pair(b, "kind", kinds[g.steps[i].kind])
		strings.write_byte(b, '}')
	}
	strings.write_string(b, `],"edges":[`)
	edges := 0
	edge :: proc(b: ^strings.Builder, edges: ^int, from, to, condition: string) {
		if edges^ > 0 {comma(b)}
		edges^ += 1
		strings.write_byte(b, '{')
		pair(b, "fromStepId", from)
		comma(b)
		pair(b, "toStepId", to)
		comma(b)
		pair(b, "condition", condition)
		strings.write_byte(b, '}')
	}
	for i in 0 ..< g.count {
		s := &g.steps[i]
		switch s.succ {
		case .Finish:
		case .Local: edge(b, &edges, s.id, g.steps[s.a].id, "always")
		case .Branch:
			edge(b, &edges, s.id, g.steps[s.a].id, "equals")
			edge(b, &edges, s.id, g.steps[s.b].id, "otherwise")
		}
	}
	strings.write_string(b, `],"nodes":[`)
	nodes := 0
	for i in 0 ..< g.count {
		seen := false
		for k in 0 ..< i {
			if g.steps[k].node == g.steps[i].node {seen = true}
		}
		if seen {continue}
		if nodes > 0 {comma(b)}
		nodes += 1
		strings.write_byte(b, '{')
		pair(b, "nodeId", g.steps[i].node)
		comma(b)
		pair(b, "kind", kinds[g.steps[i].kind])
		view := &views[i]
		if view.editable {
			strings.write_string(b, `,"editable":true,`)
			number(b, "choice", view.choice)
			strings.write_string(b, `,"choices":[0,1],`)
			pair(b, "assetRevision", string(view.asset[:]))
		} else {
			strings.write_string(b, `,"editable":false`)
		}
		strings.write_byte(b, '}')
	}
	strings.write_string(b, "]}")
}

copy_body :: proc(b: ^strings.Builder, source: string, base, revision: Revision) {
	first, second := base, revision
	strings.write_byte(b, '{')
	pair(b, "sourceId", source)
	comma(b)
	pair(b, "baseRevision", string(first[:]))
	comma(b)
	pair(b, "revision", string(second[:]))
	strings.write_byte(b, '}')
}

settings_body :: proc(b: ^strings.Builder, source, node: string, choice: int, revision, asset: Revision) {
	first, second := revision, asset
	strings.write_byte(b, '{')
	pair(b, "sourceId", source)
	comma(b)
	pair(b, "nodeId", node)
	comma(b)
	number(b, "choice", choice)
	strings.write_string(b, `,"choices":[0,1],`)
	pair(b, "revision", string(first[:]))
	comma(b)
	pair(b, "assetRevision", string(second[:]))
	strings.write_byte(b, '}')
}

@(private)
binding :: proc(b: ^strings.Builder, s: ^Session) {
	strings.write_byte(b, '{')
	pair(b, "launchId", string(s.launch[:]))
	comma(b)
	pair(b, "sessionId", string(s.session[:]))
	comma(b)
	pair(b, "sourceId", text(&s.source))
	comma(b)
	pair(b, "workflowId", text(&s.workflow))
	comma(b)
	pair(b, "revision", string(s.revision[:]))
	comma(b)
	pair(b, "state", state_text(s.state))
}

launch_body :: proc(b: ^strings.Builder, s: ^Session) {
	binding(b, s)
	strings.write_byte(b, '}')
}

run_body :: proc(b: ^strings.Builder, s: ^Session) {
	binding(b, s)
	strings.write_string(b, `,"executions":[`)
	for i in 0 ..< s.count {
		e := &s.executions[i]
		if i > 0 {comma(b)}
		strings.write_byte(b, '{')
		pair(b, "executionId", string(e.id[:]))
		comma(b)
		pair(b, "stepId", text(&e.step))
		comma(b)
		pair(b, "outcome", outcome_text(e.outcome))
		strings.write_byte(b, '}')
	}
	strings.write_string(b, "]}")
}

execution_body :: proc(b: ^strings.Builder, s: ^Session, index: int) {
	e := &s.executions[index]
	strings.write_byte(b, '{')
	pair(b, "sessionId", string(s.session[:]))
	comma(b)
	pair(b, "executionId", string(e.id[:]))
	comma(b)
	number(b, "ordinal", index + 1)
	comma(b)
	pair(b, "stepId", text(&e.step))
	comma(b)
	pair(b, "nodeId", text(&e.node))
	comma(b)
	pair(b, "outcome", outcome_text(e.outcome))
	strings.write_byte(b, '}')
}

recorded_launch_body :: proc(b: ^strings.Builder, s: ^Session, label: string) {
	binding(b, s)
	comma(b)
	pair(b, "receiptId", label)
	strings.write_byte(b, '}')
}

receipt_body :: proc(b: ^strings.Builder, r: ^Receipt, sealed, active: bool) {
	strings.write_byte(b, '{')
	pair(b, "receiptId", text(&r.label))
	comma(b)
	pair(b, "sourceId", text(&r.source))
	comma(b)
	pair(b, "workflowId", text(&r.source))
	comma(b)
	pair(b, "revision", string(r.revision[:]))
	comma(b)
	pair(b, "state", receipt_state(r, sealed, active))
	strings.write_string(b, `,"executions":[`)
	for i in 0 ..< int(r.count) {
		if i > 0 {comma(b)}
		row := &r.rows[i]
		strings.write_byte(b, '{')
		number(b, "ordinal", i + 1)
		comma(b)
		pair(b, "stepId", text(&row.step))
		comma(b)
		pair(b, "nodeId", text(&row.node))
		comma(b)
		pair(b, "outcome", outcome_text(receipt_outcome(r, i, sealed)))
		strings.write_byte(b, '}')
	}
	strings.write_string(b, "]}")
}
