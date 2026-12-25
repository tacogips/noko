package main

// `noko model list|show`: the local legacy catalog. The command reads one
// owner namespace through the provider List admission, of the named profile or
// of the default profile. Without HOME and without the pair it lists built-ins
// and opens no provider store. `list` and `show` also read the private models
// file and never write, start a process or contact a network.
// All catalog decisions live in odin/modelcatalog.

import "core:strings"
import approot "../../approot"
import cliargs "../../cliargs"
import lc "../../localconfig"
import mc "../../modelcatalog"
import pdfcli "../../pdfcli"
import pv "../../providers"

MODEL_USAGE :: "noko: error: usage: noko model list [--provider NAME] | show ID, with [--output text|json] [--profile-dir ROOT --profile NAME [--actor ACTOR]]\n"

// Larger than any checked catalog in either format.
MODEL_RENDER_CAP :: 1 << 22

Model_Flag :: enum u8 {
	Provider,
	Output,
	Root,
	Name,
	Actor,
}

Model_Args :: struct {
	show:              bool,
	json:              bool,
	id:                string,
	filter:            mc.Filter,
	root, name, actor: string,
	seen:              bit_set[Model_Flag],
}

// args is everything after `model`. Purely structural.
model_parse :: proc(args: []string) -> (a: Model_Args, ok: bool) {
	if len(args) == 0 {return}
	switch args[0] {
	case "list":
	case "show": a.show = true
	case: return
	}
	a.actor = PROVIDER_DEFAULT_ACTOR
	has_id := false
	for i := 1; i < len(args); i += 1 {
		t := cliargs.classify(args[i])
		value := t.value
		switch t.kind {
		case .Positional:
			if !a.show || has_id {return}
			a.id, has_id = t.value, true
			continue
		case .Long_Attached:
		case .Long:
			// A flag-like argument is never consumed as a value.
			if i + 1 >= len(args) || cliargs.classify(args[i + 1]).kind != .Positional {return}
			i += 1
			value = args[i]
		case .Terminator, .Short:
			return
		}
		flag: Model_Flag
		switch t.name {
		case "provider": flag = .Provider
		case "output": flag = .Output
		case "profile-dir": flag = .Root
		case "profile": flag = .Name
		case "actor": flag = .Actor
		case: return
		}
		if flag in a.seen {return}
		a.seen += {flag}
		switch flag {
		case .Provider:
			if a.show {return}
			a.filter = {present = true, value = value}
		case .Output:
			if value != "text" && value != "json" {return}
			a.json = value == "json"
		case .Root: a.root = value
		case .Name: a.name = value
		case .Actor: a.actor = value
		}
	}
	if a.show && !has_id {return}
	if (.Root in a.seen) != (.Name in a.seen) {return}
	if .Actor in a.seen && .Root not_in a.seen {return}
	return a, true
}

@(private = "file")
model_fail :: proc(reason: string, code: int) -> int {
	_ = pdfcli.write_all(.Err, "noko: error: model: ")
	_ = pdfcli.write_all(.Err, reason)
	_ = pdfcli.write_all(.Err, "\n")
	return code
}

model_main :: proc(args: []string) -> int {
	if text, ok := model_help(args); ok {return help_write(text)}
	if len(args) > 0 && args[0] == "refresh" {return model_refresh_main(args[1:])}
	if len(args) > 0 && args[0] == "default" {return model_default_main(args[1:])}
	a, ok := model_parse(args)
	if !ok {
		_ = pdfcli.write_all(.Err, MODEL_USAGE)
		return 2
	}
	choice := approot.choose(.Root in a.seen, process_home())
	loc: lc.Locator
	lr: pv.Reason
	switch choice {
	case .Explicit:
		loc, lr = provider_resolve(a.root, a.name, a.actor)
		if lr != .None {return model_fail(pv.reason_text(lr), 2)}
	case .Default:
		loc, lr = default_profile_locator(process_home(), a.actor)
		if lr != .None {return model_fail(pv.reason_text(lr), pv.reason_exit(lr))}
	case .No_Home:
	}
	if r := mc.filter_syntax(a.filter); r != .None {return model_fail(mc.reason_text(r), mc.reason_exit(r))}

	snap, err := new(pv.Snapshot)
	if err != nil {return model_fail(mc.reason_text(.Memory), 1)}
	defer free(snap)
	if choice != .No_Home {
		// A refused private read is never downgraded to the anonymous view.
		scope := Provider_Scope{loc = loc, actor = a.actor, grant = {.List}}
		cmd := pv.Command{op = .List}
		if choice == .Explicit {
			if r := provider_apply(&scope, &cmd, snap); r != .None {return model_fail(pv.reason_text(r), 1)}
		} else {
			r := default_provider_apply(process_home(), &scope, &cmd, snap)
			if r != .None {return model_fail(pv.reason_text(r), pv.reason_exit(r))}
		}
	}

	// Configured defaults and fetched lists. Without HOME there is no config.
	models: Models_Config
	models_config_load(&models, process_home())
	defer models_config_destroy(&models)
	if reason := models_status_reason(models.status); reason != "" {return model_fail(reason, 1)}
	snapshot_defaults(snap, &models.config)
	reported, listed := reported_candidates(&models.config, context.allocator)
	if !listed {return model_fail(mc.reason_text(.Memory), 1)}
	defer delete(reported)

	storage, rows, r := mc.catalog(snap, a.filter, reported = reported)
	if r != .None {return model_fail(mc.reason_text(r), mc.reason_exit(r))}
	defer delete(storage)
	shown := 0
	if a.show {
		shown = mc.show_index(rows, a.id)
		if shown < 0 {return model_fail(mc.reason_text(.Model_Unknown), mc.reason_exit(.Model_Unknown))}
	}

	b, berr := strings.builder_make_len_cap(0, MODEL_RENDER_CAP)
	if berr != nil {return model_fail(mc.reason_text(.Memory), 1)}
	defer strings.builder_destroy(&b)
	switch {
	case a.show && a.json: mc.show_json(&b, &rows[shown])
	case a.show: mc.entry_text(&b, &rows[shown])
	case a.json: mc.list_json(&b, rows)
	case: mc.list_text(&b, rows)
	}
	if strings.builder_len(b) >= MODEL_RENDER_CAP {return model_fail(mc.reason_text(.Too_Many), 1)}
	if !pdfcli.write_all(.Out, strings.to_string(b)) {
		_ = pdfcli.write_all(.Err, "noko: error: writing the result failed\n")
		return 1
	}
	return 0
}
