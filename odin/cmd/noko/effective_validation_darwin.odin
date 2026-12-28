#+build darwin
package main

import "core:mem"
import "core:strings"
import "../../agentaccess"
import fp "../../flowplan"
import fr "../../flowrun"
import mc "../../modelconfig"
import "../../pdfcli"
import ph "../../planhost"
import description "../../workflowdescription"

foreign import libc "system:c"
@(default_calling_convention = "c")
foreign libc {
	@(link_name = "getenv")
	validation_getenv :: proc(name: cstring) -> cstring ---
}

VALIDATION_USAGE :: "usage: noko workflow validate (ID|--file FILE) [--scope auto|user|project] [--working-dir DIR] [--node-patch JSON] [--structure] [--executable] [--host HOST] [--strict-host] [--output text|json|jsonl]\n"

@(private)
Validation_Inventory :: struct {
	models: Models_Config,
	loaded: bool,
	present: [fp.MAX_ENVIRONMENT_NAMES]string,
}

@(private)
validation_inventory :: proc(ctx: rawptr, key: description.Snapshot_Key, executable, agents, local_host: bool, required: []string) -> (description.Inventory, description.Refusal) {
	state := (^Validation_Inventory)(ctx)
	inventory := description.Inventory{available = true, key = key}
	if key.origin == .Registered {
		inventory.caps = ph.runtime_caps(false, {})
	} else {
		inventory.caps = ph.run_caps(false, false)
		// The file runner has more routes than this observation can attest.
		inventory.caps.kinds &= {.Sleep, .Data}
		inventory.caps.dynamic_items = false
	}
	if executable && agents {
		models_config_load(&state.models, process_home())
		state.loaded = true
		if state.models.status == .Memory {return {}, .Out_Of_Memory}
		if state.models.status == .Ready {
			route := mc.Route.Claude_Code
			model := mc.resolve(&state.models.config, route, "").model
			if model != "" {
				inventory.agent = {
					backend = "claude-code-agent",
					default_model = model,
					models = state.models.config.routes[route].models,
					efforts = {.Medium},
				}
				for level in agentaccess.Level {
					if fr.route_expresses(.Claude_Code, level) {inventory.agent.access += {level}}
				}
				inventory.caps.agent = true
			}
		}
	}
	if local_host {
		count := 0
		for name in required {
			nul: [fp.MAX_ENVIRONMENT_NAME_BYTES + 1]u8
			copy(nul[:], name)
			// An empty value is present. The pointer is only compared to nil.
			if validation_getenv(cstring(raw_data(nul[:]))) != nil {
				state.present[count] = name
				count += 1
			}
		}
		inventory.host = {available = true, names = state.present[:count]}
	}
	return inventory, .None
}

@(private)
checked_description :: proc(request: description.Request, rights: description.Rights, subject: description.Subject) -> (description.Report, description.Refusal) {
	state: Validation_Inventory
	defer if state.loaded {models_config_destroy(&state.models)}
	// lifetime: the callback and all returned inventory records are synchronous.
	return description.describe_with_source(request, rights, subject, {&state, validation_inventory}, context.allocator)
}

effective_validation_main :: proc(args: []string) -> int {
	fr.native_ignore_sigpipe()
	request, parsed := description.parse(args, context.allocator)
	switch parsed {
	case .Usage:
		_ = pdfcli.write_all(.Err, VALIDATION_USAGE)
		return 2
	case .Out_Of_Memory: return publish_description(request, {}, .Out_Of_Memory)
	case .Ok:
	}
	if request.file == "" {return registered_description(request)}
	if request.scope != .Auto {return publish_description(request, {}, .Hidden)}

	path := request.file
	if request.working_dir != "" && !strings.has_prefix(path, "/") {
		work := request.working_dir
		if len(work) >= fr.MAX_PATH_BYTES || len(path) > fr.MAX_PATH_BYTES - len(work) - 1 {
			return publish_description(request, {}, .Too_Large)
		}
		joined, err := strings.concatenate({work, "/", path}, context.allocator)
		if err != nil {return publish_description(request, {}, .Out_Of_Memory)}
		defer delete(joined, context.allocator)
		return validate_file(request, joined)
	}
	return validate_file(request, path)
}

@(private)
validate_file :: proc(request: description.Request, path: string) -> int {
	a := context.allocator
	snapshot := fr.darwin_snapshot_strict(nil, path, a)
	switch snapshot.status {
	case .Ok:
	case .Out_Of_Memory: return publish_description(request, {}, .Out_Of_Memory)
	case .Limit: return publish_description(request, {}, .Too_Large)
	case .Io:
		_ = pdfcli.write_all(.Err, "noko: workflow validate: file unavailable\n")
		return 1
	}
	defer {
		mem.zero_explicit(raw_data(snapshot.backing), len(snapshot.backing))
		delete(snapshot.backing, a)
	}
	report, refusal := checked_description(request, {read = true, source = true}, {origin = .File, source = snapshot.bytes})
	defer description.release(&report)
	return publish_description(request, report, refusal)
}
