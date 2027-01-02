// Package specialistcli parses the specialist job leaves and renders their
// replies. It reads no host state.
package specialistcli

import "core:strings"

Leaf :: enum {
	Submit,
	Status,
	Cancel,
	Smoke,
	Reconcile,
	Execute,
	Serve,
}

LEAF_NAMES := [Leaf]string {
	.Submit    = "submit",
	.Status    = "status",
	.Cancel    = "cancel",
	.Smoke     = "smoke",
	.Reconcile = "reconcile",
	.Execute   = "execute",
	.Serve     = "serve",
}

Option :: enum {
	Workflow,
	Specialist_Config,
	Variables,
	State_Root,
	Catalog_Root,
	Working_Dir,
	Event_Id,
	Expected_Generation,
	Remote_Receipt_Id,
	Task_Id,
	Request_Id,
	Expected_Version,
	Outcome,
	Evidence,
	Once,
	Authorize_Launch,
	Trusted_Profile,
	Cursor,
	Limit,
	Deadline_Ms,
	Mock_Scenario,
	Mock_Workflow,
	Transport_Config,
	Classifier,
	Claude,
	Codex,
	Antigravity,
	Protocol,
	Grant_Launcher,
	Executable,
	Home,
	Scratch_Root,
	Model,
	Grant_Model,
	Node,
	Tracker_Policy,
}

OPTION_NAMES := [Option]string {
	.Workflow            = "--workflow",
	.Specialist_Config   = "--specialist-config",
	.Variables           = "--variables",
	.State_Root          = "--state-root",
	.Catalog_Root        = "--catalog-root",
	.Working_Dir         = "--working-dir",
	.Event_Id            = "--event-id",
	.Expected_Generation = "--expected-generation",
	.Remote_Receipt_Id   = "--remote-receipt-id",
	.Task_Id             = "--task-id",
	.Request_Id          = "--request-id",
	.Expected_Version    = "--expected-version",
	.Outcome             = "--outcome",
	.Evidence            = "--evidence",
	.Once                = "--once",
	.Authorize_Launch    = "--authorize-launch",
	.Trusted_Profile     = "--trusted-profile",
	.Cursor              = "--cursor",
	.Limit               = "--limit",
	.Deadline_Ms         = "--deadline-ms",
	.Mock_Scenario       = "--mock-scenario",
	.Mock_Workflow       = "--mock-workflow",
	.Transport_Config    = "--transport-config",
	.Classifier          = "--classifier",
	.Claude              = "--claude",
	.Codex               = "--codex",
	.Antigravity         = "--antigravity",
	.Protocol            = "--protocol",
	.Grant_Launcher      = "--grant-launcher",
	.Executable          = "--executable",
	.Home                = "--home",
	.Scratch_Root        = "--scratch-root",
	.Model               = "--model",
	.Grant_Model         = "--grant-model",
	.Node                = "--node",
	.Tracker_Policy      = "--tracker-policy",
}

// Bare flags never consume the following word.
BARE_OPTIONS :: bit_set[Option]{.Once, .Authorize_Launch, .Trusted_Profile}

// The same bound as flowrun.MAX_DEADLINE_MS, which this package does not import.
MAX_DEADLINE_MS :: 86_399_000

GRANT_OPTIONS :: bit_set[Option] {
	.Trusted_Profile,
	.Claude,
	.Codex,
	.Antigravity,
	.Protocol,
	.Grant_Launcher,
	.Executable,
	.Home,
	.Scratch_Root,
	.Model,
	.Grant_Model,
	.Node,
}

LAUNCH_OPTIONS :: GRANT_OPTIONS + {.State_Root, .Catalog_Root, .Working_Dir, .Deadline_Ms, .Authorize_Launch}

// One complete launch grant. None means the command carries no authority.
Launch_Route :: enum {
	None,
	Claude,
	Codex,
	Antigravity,
	Protocol,
}

// What one route needs and what it may add.
Route_Rule :: struct {
	selector:           Option,
	required, optional: bit_set[Option],
}

route_rule :: proc(route: Launch_Route) -> Route_Rule {
	switch route {
	case .None:
	case .Claude:
		return {.Claude, {.Claude, .Home}, {.Model}}
	case .Codex:
		return {.Codex, {.Codex, .Trusted_Profile, .Home, .Model, .Node}, {}}
	case .Antigravity:
		return {.Antigravity, {.Antigravity, .Scratch_Root, .Model, .Node}, {}}
	case .Protocol:
		return {.Protocol, {.Protocol, .Grant_Launcher, .Executable, .Scratch_Root, .Model, .Grant_Model, .Node}, {}}
	}
	return {}
}

DELIVERY_GROUP :: bit_set[Option]{.Event_Id, .Expected_Generation, .Remote_Receipt_Id}
DISPATCH_GROUP :: bit_set[Option]{.Task_Id, .Request_Id, .Expected_Version, .Outcome, .Evidence}

LEAF_OPTIONS := [Leaf]bit_set[Option] {
	.Submit    = {.Workflow, .Specialist_Config, .Variables, .State_Root, .Catalog_Root},
	.Status    = {.State_Root},
	.Cancel    = {.State_Root},
	.Smoke     = {.State_Root},
	.Reconcile = {
		.State_Root,
		.Working_Dir,
		.Event_Id,
		.Expected_Generation,
		.Remote_Receipt_Id,
		.Task_Id,
		.Request_Id,
		.Expected_Version,
		.Outcome,
		.Evidence,
	},
	.Execute   = LAUNCH_OPTIONS,
	.Serve     = LAUNCH_OPTIONS + {.Once, .Cursor, .Limit, .Mock_Scenario, .Mock_Workflow, .Transport_Config, .Classifier, .Workflow, .Specialist_Config, .Variables, .Tracker_Policy},
}

// Values borrow argv. An empty id means the leaf takes none.
Command :: struct {
	leaf:    Leaf,
	help:    bool,
	id:      string,
	route:   Launch_Route,
	present: bit_set[Option],
	values:  [Option]string,
}

leaf_of :: proc(word: string) -> (Leaf, bool) {
	for name, leaf in LEAF_NAMES {
		if name == word {return leaf, true}
	}
	return .Submit, false
}

takes_id :: proc(leaf: Leaf) -> bool {
	return leaf == .Submit || leaf == .Status || leaf == .Cancel || leaf == .Execute
}

@(private)
option_of :: proc(name: string) -> (Option, bool) {
	for known, option in OPTION_NAMES {
		if known == name {return option, true}
	}
	return .Workflow, false
}

// tail starts at the leaf word. False is a usage error.
parse :: proc(tail: []string) -> (out: Command, ok: bool) {
	if len(tail) == 0 {return {}, false}
	out.leaf = leaf_of(tail[0]) or_return
	if len(tail) == 2 && (tail[1] == "-h" || tail[1] == "--help") {
		out.help = true
		return out, true
	}
	has_id := false
	i := 1
	for i < len(tail) {
		word := tail[i]
		i += 1
		if !strings.has_prefix(word, "-") || len(word) == 1 {
			if has_id || !takes_id(out.leaf) {return {}, false}
			has_id, out.id = true, word
			continue
		}
		name, value := word, ""
		equals := strings.index_byte(word, '=')
		if equals >= 0 {
			name, value = word[:equals], word[equals + 1:]
			if value == "" {return {}, false}
		}
		option := option_of(name) or_return
		if option not_in LEAF_OPTIONS[out.leaf] || option in out.present {return {}, false}
		if option in BARE_OPTIONS {
			if equals >= 0 {return {}, false}
		} else if equals < 0 {
			// A flag-like word is never consumed as a value.
			if i >= len(tail) || (len(tail[i]) > 1 && tail[i][0] == '-') {return {}, false}
			value = tail[i]
			i += 1
		}
		out.present += {option}
		out.values[option] = value
	}
	if has_id != takes_id(out.leaf) {return {}, false}
	delivery, dispatch := out.present & DELIVERY_GROUP, out.present & DISPATCH_GROUP
	if delivery != {} && delivery != DELIVERY_GROUP {return {}, false}
	if dispatch != {} && dispatch != DISPATCH_GROUP {return {}, false}
	if delivery != {} && dispatch != {} {return {}, false}
	if .Mock_Workflow in out.present && .Mock_Scenario not_in out.present {return {}, false}
	if .Deadline_Ms in out.present {
		deadline_ms, numeric := parse_i64(out.values[.Deadline_Ms])
		if !numeric || deadline_ms < 1 || deadline_ms > MAX_DEADLINE_MS {return {}, false}
	}
	out.route = launch_route(out.present) or_return
	if out.leaf == .Serve {
		if (.Workflow in out.present) != (.Specialist_Config in out.present) {return {}, false}
		routing := out.present & {.Workflow, .Specialist_Config, .Variables}
		if routing != {} && .Mock_Scenario in out.present {return {}, false}
		if .Classifier in out.present {
			if routing != {} || .Mock_Scenario in out.present ||
			   .Transport_Config not_in out.present || out.route == .None || out.values[.Classifier] == "" {return {}, false}
		}
	}
	return out, true
}

// Grant options need --authorize-launch and exactly one complete route with no
// foreign option. --authorize-launch alone is also refused.
launch_route :: proc(present: bit_set[Option]) -> (Launch_Route, bool) {
	grant := present & GRANT_OPTIONS
	if .Authorize_Launch not_in present {return .None, grant == {}}
	for route in Launch_Route {
		if route == .None {continue}
		rule := route_rule(route)
		if rule.selector not_in grant {continue}
		// A second selector is foreign to this rule, so it fails here.
		return route, rule.required <= grant && grant <= rule.required + rule.optional
	}
	return .None, false
}

// Signed 64-bit decimal with an optional sign. Overflow is refused.
parse_i64 :: proc(text: string) -> (i64, bool) {
	digits := text
	negative := false
	if len(digits) > 0 && (digits[0] == '+' || digits[0] == '-') {
		negative = digits[0] == '-'
		digits = digits[1:]
	}
	if len(digits) == 0 {return 0, false}
	// Accumulate below zero so that the minimum stays representable.
	value: i64
	for i in 0 ..< len(digits) {
		c := digits[i]
		if c < '0' || c > '9' {return 0, false}
		digit := i64(c - '0')
		if value < (min(i64) + digit) / 10 {return 0, false}
		value = value * 10 - digit
	}
	if negative {return value, true}
	if value == min(i64) {return 0, false}
	return -value, true
}

usage :: proc(leaf: Leaf, b: ^strings.Builder) {
	strings.write_string(b, "Usage: noko specialist ")
	strings.write_string(b, LEAF_NAMES[leaf])
	if takes_id(leaf) {strings.write_string(b, " ID")}
	strings.write_string(b, " [options]\n")
	first := true
	for option in Option {
		if option not_in LEAF_OPTIONS[leaf] {continue}
		if !first {strings.write_byte(b, ' ')}
		first = false
		strings.write_string(b, OPTION_NAMES[option])
	}
	strings.write_byte(b, '\n')
	if leaf == .Serve {
		strings.write_string(b, "--classifier FILE routes unrouted Matrix work using a private policy and an explicit launch grant.\n")
		strings.write_string(b, "Use it with --transport-config, optionally with --once. Fixed routing and mock transport are exclusive.\n")
	}
}
