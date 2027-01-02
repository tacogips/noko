// The historical `noko board` spellings. link and the --store forms of show and
// list bind the same store, grants, planner and host as `noko work`. Only
// parsing and rendering differ. Every other form uses the default local board
// and lives in board_public.odin.
package workcli

import wb "../workboard"
import wp "../workplan"
import wv "../workview"

BOARD_HELP :: "noko board: items, locations, comments and references of the local work board\n" +
	"Default board under HOME. TOPIC is SLUG or topic:SLUG. LANE is a status name.\n" +
	"  noko board create --title T (--topic TOPIC | --parent ID) [--kind task|folder|project] [--status LANE]\n" +
	"  noko board move ID (--parent ID | --root)\n" +
	"  noko board locate ID --parent ID\n" +
	"  noko board unlocate ID --parent ID\n" +
	"  noko board status ID LANE --expected-revision R\n" +
	"  noko board comment ID --body TEXT [--reply-to COMMENT]\n" +
	"  noko board promote COMMENT\n" +
	"  noko board list [--topic TOPIC | --parent ID] [--status LANE] [--output text|json]\n" +
	"  noko board show ID [--output text|json]\n" +
	"  noko board view (ID | topic:SLUG) [--output text|json]\n" +
	"Explicit store\n" +
	"  noko board link --store DIR --topic topic:SLUG ID (--drone TARGET | --note TARGET)\n" +
	"      --profile local --target local --operation noko.work.link --write --expected VERSION\n" +
	"  noko board show --store DIR --topic topic:SLUG ID [--output text|json]\n" +
	"  noko board list --store DIR --topic topic:SLUG [--status S] [--output text|json]\n" +
	"      direct children of the topic anchor\n" +
	"  noko board list --store DIR --scope topic:SLUG [--parent ID] [--status S] [--output text|json]\n" +
	"      every item of the topic, or the direct children of ID\n" +
	"Also: noko work link --store DIR --topic topic:SLUG (--drone TARGET | --note TARGET) ... ID\n" +
	"      noko work list --store DIR --topic topic:SLUG [--parent ID] [--status S] [--json]\n" +
	"A target is stored text. Nothing is fetched, contacted or opened.\n"

// Flags may surround the positional. Every malformed form is rejected before
// any IO and no argument is echoed.
parse_board :: proc(args: []string) -> (p: Parsed, why: Usage) {
	if len(args) == 0 {return {}, .Missing_Action}
	p.board = true
	if len(args) == 1 && (args[0] == "--help" || args[0] == "-h") {
		p.help = true
		return
	}
	action, is_public := public_action(args[0])
	if !is_public && args[0] != "link" {return {}, .Unknown_Action}
	if len(args) == 2 && (args[1] == "--help" || args[1] == "-h") {
		p.help = true
		return
	}
	if is_public && !explicit_form(args[1:]) {return parse_public(action, args[1:])}
	switch args[0] {
	case "link": p.op = .Link
	case "show": p.op = .Show
	case "list": p.op = .List
	case: return {}, .Unknown_Action
	}

	authority_opts := bit_set[Opt;u32]{.Profile, .Target, .Operation, .Expected, .Write}
	allowed := bit_set[Opt;u32]{.Store, .Topic}
	switch {
	case p.op == .Link: allowed += authority_opts + {.Drone, .Note}
	case p.op == .Show: allowed += {.Output}
	case: allowed += {.Output, .Scope, .Parent, .Status}
	}

	seen: bit_set[Opt;u32]
	values: [Opt]string
	positional: string
	count := 0
	i := 1
	for i < len(args) {
		arg := args[i]
		i += 1
		if len(arg) < 2 || arg[0] != '-' {
			positional = arg
			count += 1
			continue
		}
		if arg == "--help" || arg == "-h" {return {}, .Help_Not_Alone}
		opt, takes, ok := opt_of(arg)
		if ok && p.op != .Link && opt in authority_opts {return {}, .Write_Option_On_Read}
		if !ok || opt not_in allowed {return {}, .Unknown_Option}
		if opt in seen {return {}, .Repeated_Option}
		seen += {opt}
		if takes {
			if i >= len(args) {return {}, .Missing_Value}
			values[opt] = args[i]
			i += 1
		}
	}

	if .Store not_in seen {return {}, .Missing_Store}
	if !path_ok(values[.Store]) {return {}, .Invalid_Store}
	p.store = values[.Store]

	selector := Opt.Topic
	if p.op == .List {
		if (.Topic in seen) == (.Scope in seen) {return {}, .One_Selector}
		if .Topic in seen && .Parent in seen {return {}, .One_Selector}
		if .Scope in seen {selector = .Scope}
	}
	if selector not_in seen {return {}, .Missing_Topic}
	topic, tok := wb.topic_make(values[selector])
	if !tok {return {}, .Invalid_Topic}

	if .Output in seen {
		switch values[.Output] {
		case "text":
		case "json": p.json = true
		case: return {}, .Invalid_Output
		}
	}

	if count != (p.op == .List ? 0 : 1) {return {}, .Wrong_Arguments}
	if p.op == .Link && (.Drone in seen) == (.Note in seen) {return {}, .One_Target}
	if why = authority(&p, topic, seen, &values); why != .None {return {}, why}

	switch {
	case p.op == .Link:
		p.request, why = external_request(topic, seen, &values, positional)
	case p.op == .Show:
		task, ok := parse_id(positional)
		if !ok {return {}, .Invalid_Number}
		p.request = wp.Show_Req{topic, wb.Task_ID(task)}
	case:
		p.request, why = select_request(topic, seen, &values, selector == .Topic)
	}
	return
}

execute_board :: proc(args: []string, out: ^Buffer) -> (code: int, to_err: bool) {
	p, why := parse_board(args)
	if why != .None {return usage_failure(out, "board", why)}
	defer parsed_release(&p)
	if p.help {
		put(out, BOARD_HELP)
		return 0, false
	}
	if p.local {return run_public(&p, out)}
	return execute_parsed(&p, out)
}

// One diagnostic line for a refusal or failure. A successful link is silent.
@(private)
render_board :: proc(r: ^Report, json: bool, b: ^Buffer) {
	if exit_code(r.outcome) != 0 {
		put(b, "noko board: error: ")
		put(b, outcome_name(r.outcome))
		if len(r.reason) > 0 {
			put(b, " (")
			put(b, r.reason)
			put_byte(b, ')')
		}
		if r.outcome == .Indeterminate {put(b, "; read the store before retrying")}
		put_byte(b, '\n')
		return
	}
	v := r.view
	if v == nil || v.status != .Ok {return}
	if v.kind == .Detail {
		if json {
			board_item_json(b, v.detail.row, wv.row_externals(v, 0))
			put(b, `,"store_version":`)
			j_id(b, v.version)
			put(b, "}\n")
		} else {
			line_u64(b, "store-version", v.version)
			board_item_text(b, v.detail.row, wv.row_externals(v, 0))
		}
		return
	}
	if json {
		put(b, `{"items":[`)
		for row, i in v.rows {
			if i > 0 {put_byte(b, ',')}
			board_item_json(b, row, wv.row_externals(v, i))
			put_byte(b, '}')
		}
		put(b, `],"store_version":`)
		j_id(b, v.version)
		put(b, "}\n")
		return
	}
	line_u64(b, "store-version", v.version)
	for row, i in v.rows {board_item_text(b, row, wv.row_externals(v, i))}
}

// The item object without its closing brace.
@(private)
board_item_json :: proc(b: ^Buffer, row: wb.Row, targets: []wb.External) {
	put(b, `{"id":`)
	j_id(b, u64(row.id))
	put(b, `,"kind":"`)
	put(b, KIND_NAMES[row.kind])
	put(b, `","title":`)
	put_quoted(b, row.title, true)
	put(b, `,"status":"`)
	put(b, wb.status_names[row.status])
	put(b, `","revision":`)
	j_id(b, row.revision)
	json_targets(b, targets)
}

@(private)
board_item_text :: proc(b: ^Buffer, row: wb.Row, targets: []wb.External) {
	put(b, "item ")
	put_u64(b, u64(row.id))
	put_byte(b, ' ')
	put(b, KIND_NAMES[row.kind])
	put_byte(b, ' ')
	put(b, wb.status_names[row.status])
	put(b, " revision ")
	put_u64(b, row.revision)
	put_byte(b, ' ')
	put_quoted(b, row.title, false)
	put_byte(b, '\n')
	human_targets(b, targets)
}
