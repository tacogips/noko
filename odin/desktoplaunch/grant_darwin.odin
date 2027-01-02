#+build darwin
package desktoplaunch

import "core:crypto/sha2"
import aa "../agentaccess"
import as "../appservice"
import fp "../flowplan"
import ms "../modelswitch"
import pv "../providers"
import rh "../runhost"

Access_Row :: struct {
	node: pv.Text,
	level: aa.Level,
	source: aa.Source,
}

Access_Review :: struct {
	rows: [128]Access_Row,
	count: int,
	max_issues, max_width: u32,
}

// Call with the effective compiled plan, after application of Create and any
// instance patches. Rows include all agent nodes and borrow no plan memory.
access_review :: proc(plan: ^fp.Plan) -> (Access_Review, bool) {
	s, ok := fp.summary(plan)
	out := Access_Review{max_issues = s.max_issues, max_width = s.max_width}
	if !ok || s.nodes > u32(len(out.rows)) {return {}, false}
	for i in 0 ..< s.nodes {
		node, found := fp.node(plan, fp.Node_Index(i))
		if !found {return {}, false}
		if node.kind != .Agent {continue}
		id, fits := pv.text_make(node.id)
		if !fits || aa.name(node.access.level) == "" || aa.source_name(node.access.source) == "" ||
		   node.access.source == .None {return {}, false}
		out.rows[out.count] = {id, node.access.level, node.access.source}
		out.count += 1
	}
	return out, true
}

Grant_Choice :: struct {
	model: Choice,
	executable, private_home: Path,
}

Grant_Mode :: enum u8 {None, Legacy_Claude, Profile_Set}

Grant_Selection :: struct {
	mode: Grant_Mode,
	workspace: Path,
	default: ms.Profile_ID,
	count: u8,
	members: [ms.MAX_PROFILES]Grant_Choice,
}

Grant_Review :: struct {
	stamp: as.Desktop_Stamp,
	providers_revision, models_revision: u64,
	models_present: bool,
	selected: Grant_Selection,
	workspace: Path_Pin,
	executables, homes: [ms.MAX_PROFILES]Path_Pin,
}

// Largest profile vector uses 23 tokens. Existing instance and catalog
// parsers still validate their own complete public command tails.
GRANT_TOKENS :: 5 + 6 * ms.MAX_PROFILES

// Borrows the reviewed path and model bytes for this call site. For preview
// feed the vector to the existing parser as data. Only approved Source
// consumption may hand it to the foreground launcher.
grant_args :: proc(review: ^Grant_Review, out: ^[GRANT_TOKENS]string) -> (int, bool) {
	g := &review.selected
	if g.count == 0 || g.count > ms.MAX_PROFILES {return 0, false}
	wd := path_text(&g.workspace)
	first := &g.members[0]
	switch g.mode {
	case .Legacy_Claude:
		if g.count != 1 || g.default != .Claude || first.model.profile != .Claude || first.model.driver != .Claude_Code {return 0, false}
		out[0], out[1], out[2] = "--authorize-launch", "--claude", path_text(&first.executable)
		out[3], out[4] = "--workdir", wd
		out[5], out[6] = "--home", path_text(&first.private_home)
		out[7], out[8] = "--model", model_text(&first.model.model)
		return 9, true
	case .Profile_Set:
		spec, known := ms.profile_spec(g.default)
		if !known {return 0, false}
		out[0], out[1], out[2] = "--authorize-launch", "--workdir", wd
		out[3], out[4] = "--default-profile", spec.id
		for i in 0 ..< int(g.count) {
			member := &g.members[i]
			route, present := ms.profile_spec(member.model.profile)
			if !present {return 0, false}
			at := 5 + i * 6
			out[at], out[at + 1] = "--profile", route.id
			out[at + 2], out[at + 3] = path_text(&member.executable), path_text(&member.private_home)
			out[at + 4], out[at + 5] = "--grant-model", model_text(&member.model.model)
		}
		return 5 + int(g.count) * 6, true
	case .None:
		return 0, false
	}
	return 0, false
}

grant_preview :: proc(home: string, stamp: as.Desktop_Stamp, selected: Grant_Selection, a := context.allocator) -> (Grant_Review, bool) {
	configured, ok := choices_read(home, stamp, a)
	if !ok {return {}, false}
	defer choices_release(&configured)
	out := Grant_Review{
		stamp = stamp, providers_revision = configured.providers_revision,
		models_revision = configured.models_revision, models_present = configured.models_present,
		selected = selected,
	}
	args: [GRANT_TOKENS]string
	n, formed := grant_args(&out, &args)
	if !formed {return {}, false}
	vector: [GRANT_TOKENS + 5]string
	vector[0], vector[1], vector[2], vector[3] = "--store", "/run", "--run-id", "1"
	copy(vector[4:], args[:n])
	vector[4+n] = "/plan.json"
	req, parsed := rh.parse("run", vector[:5+n])
	if parsed != .Ok || req.has_grant == req.profile_mode {return {}, false}
	out.workspace, ok = inspect_path(path_text(&out.selected.workspace), .Workspace)
	if !ok {return {}, false}
	for i in 0 ..< int(selected.count) {
		member := &out.selected.members[i]
		matches := 0
		for row in configured.rows {if row == member.model {matches += 1}}
		if matches != 1 {return {}, false}
		out.executables[i], ok = inspect_path(path_text(&member.executable), .Executable)
		if !ok {return {}, false}
		out.homes[i], ok = inspect_path(path_text(&member.private_home), .Private_Home)
		if !ok {return {}, false}
	}
	if !as.desktop_profile_current(home, stamp) {return {}, false}
	return out, true
}

grant_current :: proc(home: string, review: ^Grant_Review, a := context.allocator) -> bool {
	fresh, ok := grant_preview(home, review.stamp, review.selected, a)
	return ok && fresh == review^
}

// Length-prefix each argument so argument boundaries cannot collide. This
// digest binds bytes; it does not establish authorization.
ordered_args_digest :: proc(args: []string) -> [32]u8 {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	for arg in args {
		n: u64le = u64le(len(arg))
		bytes := transmute([8]u8)n
		sha2.update(&ctx, bytes[:])
		sha2.update(&ctx, transmute([]u8)arg)
	}
	out: [32]u8
	sha2.final(&ctx, out[:])
	return out
}

@(private)
model_text :: proc(model: ^pv.Text) -> string {
	return pv.text_of(model) if int(model.n) <= len(model.buf) else ""
}
