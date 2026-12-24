#+build darwin
package main

// The runtime model catalog behind every GraphQL configuration view, and the
// typed registration of the configuration and provider roots. Registration
// takes the host's resolver and subset of roots. It owns no listener, argv or
// store, so a general /graphql host can compose it. Publication of a staged
// configuration change stays with the host that stages it.

import "core:mem"
import "core:sys/posix"
import ca "../../configadmin"
import lc "../../localconfig"
import mc "../../modelcatalog"
import pv "../../providers"
import gql "../../../vendor/odin-graphql/graphql"

Noko_Root :: enum u8 {
	Configuration,
	Update_Appearance,
	Create_Profile,
	Switch_Profile,
	Remove_Profile,
	Update_Assistant,
	Update_Http,
	Add_Directory,
	Update_Storage,
	Update_Instance,
	Register_Event,
	Providers,
	Provider,
	Model_Catalog,
	Refresh_Providers,
	Save_Provider,
	Remove_Provider,
}

Noko_Roots :: bit_set[Noko_Root]

NOKO_PROVIDER_ROOTS :: Noko_Roots{.Providers, .Provider, .Model_Catalog, .Refresh_Providers, .Save_Provider, .Remove_Provider}

NOKO_CONFIG_OUTPUTS :: 7
NOKO_CONFIG_INPUTS :: 8
NOKO_PROVIDER_TYPES :: 9
NOKO_MAX_INPUT_FIELDS :: 10

noko_root_name :: proc(root: Noko_Root) -> string {
	switch root {
	case .Configuration: return "configuration"
	case .Update_Appearance: return "updateAppearanceConfiguration"
	case .Create_Profile: return "createProfileConfiguration"
	case .Switch_Profile: return "switchProfileConfiguration"
	case .Remove_Profile: return "removeProfileConfiguration"
	case .Update_Assistant: return ca.field_name(.Assistant)
	case .Update_Http: return ca.field_name(.Http)
	case .Add_Directory: return ca.field_name(.Add_Directory)
	case .Update_Storage: return ca.field_name(.Storage)
	case .Update_Instance: return ca.field_name(.Instance)
	case .Register_Event: return ca.field_name(.Event)
	case .Providers: return "providers"
	case .Provider: return "provider"
	case .Model_Catalog: return "modelCatalog"
	case .Refresh_Providers: return "refreshProviders"
	case .Save_Provider: return "saveProviderInstance"
	case .Remove_Provider: return "removeProviderInstance"
	}
	return ""
}

noko_admin_root :: proc(kind: ca.Kind) -> (Noko_Root, bool) {
	switch kind {
	case .None:
	case .Assistant: return .Update_Assistant, true
	case .Http: return .Update_Http, true
	case .Add_Directory: return .Add_Directory, true
	case .Storage: return .Update_Storage, true
	case .Instance: return .Update_Instance, true
	case .Event: return .Register_Event, true
	}
	return .Configuration, false
}

// Only these three mutations answer with a profile and revision.
revision_only :: proc(kind: ca.Kind) -> bool {
	return kind == .Add_Directory || kind == .Instance || kind == .Event
}

// Keep this storage at a stable address until the mounted server is unused.
Noko_Schema :: struct {
	catalog_fields:    [2]gql.Field_Def,
	assistant_fields:  [4]gql.Field_Def,
	appearance_fields: [2]gql.Field_Def,
	server_fields:     [5]gql.Field_Def,
	storage_fields:    [4]gql.Field_Def,
	view_fields:       [8]gql.Field_Def,
	revision_fields:   [2]gql.Field_Def,
	inputs:            [NOKO_CONFIG_INPUTS][NOKO_MAX_INPUT_FIELDS]gql.Input_Field,
	provider:          Provider_Schema,
	types:             [NOKO_CONFIG_OUTPUTS + NOKO_CONFIG_INPUTS + NOKO_PROVIDER_TYPES]gql.Type_Def,
	args:              [len(Noko_Root)][1]gql.Input_Field,
	queries:           [len(Noko_Root)]gql.Root,
	mutations:         [len(Noko_Root)]gql.Root,
	schema:            gql.Schema,
}

@(private = "file")
noko_output_types :: proc(s: ^Noko_Schema) {
	s.catalog_fields = {{"vendor", gql.ty_nn("String")}, {"models", gql.ty_nn_list_nn_items("String")}}
	s.assistant_fields = {
		{"assistance", gql.ty_nn("String")},
		{"vendor", gql.ty_nn("String")},
		{"model", gql.ty_nn("String")},
		{"modelCatalogs", gql.ty_nn_list_nn_items("ConfigurationModelCatalog")},
	}
	s.appearance_fields = {{"colorScheme", gql.ty_nn("String")}, {"options", gql.ty_nn_list_nn_items("String")}}
	s.server_fields = {
		{"isEnabled", gql.ty_nn("Boolean")},
		{"configuredPort", gql.ty_nn("Int")},
		{"boundPort", gql.ty("Int")},
		{"restartRequired", gql.ty_nn("Boolean")},
		{"state", gql.ty_nn("String")},
	}
	s.storage_fields = {
		{"directory", gql.ty_nn("String")},
		{"defaultDirectory", gql.ty_nn("String")},
		{"isDefault", gql.ty_nn("Boolean")},
		{"cliWorkflowHome", gql.ty_nn("String")},
	}
	s.view_fields = {
		{"profile", gql.ty_nn("String")},
		{"revision", gql.ty_nn("Int")},
		{"assistant", gql.ty_nn("AssistantConfiguration")},
		{"appearance", gql.ty_nn("AppearanceConfiguration")},
		{"server", gql.ty_nn("HTTPServerConfiguration")},
		{"profiles", gql.ty_nn_list_nn_items("String")},
		{"workflowDirectories", gql.ty_nn_list_nn_items("String")},
		{"workflowStorage", gql.ty("WorkflowStorageConfiguration")},
	}
	s.revision_fields = {{"profile", gql.ty_nn("String")}, {"revision", gql.ty_nn("Int")}}
	s.types[0] = {name = "ConfigurationModelCatalog", kind = .Object, fields = s.catalog_fields[:]}
	s.types[1] = {name = "AssistantConfiguration", kind = .Object, fields = s.assistant_fields[:]}
	s.types[2] = {name = "AppearanceConfiguration", kind = .Object, fields = s.appearance_fields[:]}
	s.types[3] = {name = "HTTPServerConfiguration", kind = .Object, fields = s.server_fields[:]}
	s.types[4] = {name = "WorkflowStorageConfiguration", kind = .Object, fields = s.storage_fields[:]}
	s.types[5] = {name = "Configuration", kind = .Object, fields = s.view_fields[:]}
	s.types[6] = {name = "ConfigurationRevision", kind = .Object, fields = s.revision_fields[:]}
}

// The input type of one configuration mutation. HTTP alone has no profile.
@(private = "file")
noko_input_type :: proc(root: Noko_Root, in_: ^[NOKO_MAX_INPUT_FIELDS]gql.Input_Field) -> (name: string, count: int) {
	in_[0] = {name = "expectedRevision", type = gql.ty_nn("Int")}
	in_[1] = {name = "expectedProfile", type = gql.ty_nn("String")}
	#partial switch root {
	case .Update_Appearance:
		in_[2] = {name = "colorScheme", type = gql.ty_nn("String")}
		return "UpdateAppearanceConfigurationInput", 3
	case .Create_Profile, .Switch_Profile, .Remove_Profile:
		in_[2] = {name = "name", type = gql.ty_nn("String")}
		return "ProfileConfigurationInput", 3
	case .Update_Assistant:
		in_[2] = {name = "assistance", type = gql.ty("String")}
		in_[3] = {name = "vendor", type = gql.ty("String")}
		in_[4] = {name = "model", type = gql.ty("String")}
		return "UpdateAssistantConfigurationInput", 5
	case .Update_Http:
		in_[1] = {name = "configuredPort", type = gql.ty("Int")}
		in_[2] = {name = "isEnabled", type = gql.ty("Boolean")}
		return "UpdateHTTPServerConfigurationInput", 3
	case .Add_Directory:
		in_[2] = {name = "path", type = gql.ty_nn("String")}
		return "WorkflowDirectoryConfigurationInput", 3
	case .Update_Storage:
		in_[2] = {name = "directory", type = gql.ty("String")}
		return "UpdateWorkflowStorageConfigurationInput", 3
	case .Update_Instance:
		in_[2] = {name = "identity", type = gql.ty_nn("String")}
		in_[3] = {name = "workingDirectory", type = gql.ty("String")}
		in_[4] = {name = "environmentFilePath", type = gql.ty("String")}
		in_[5] = {name = "environmentVariableUpdates", type = gql.ty("JSON")}
		in_[6] = {name = "environmentVariablesToClear", type = gql.ty_list_nn_items("String")}
		in_[7] = {name = "environmentResolution", type = gql.ty("JSON")}
		in_[8] = {name = "clearEnvironmentResolution", type = gql.ty("Boolean")}
		in_[9] = {name = "workflowVariables", type = gql.ty("JSON")}
		return "WorkflowInstanceConfigurationInput", 10
	case .Register_Event:
		in_[2] = {name = "identity", type = gql.ty_nn("String")}
		in_[3] = {name = "source", type = gql.ty_nn("JSON")}
		in_[4] = {name = "binding", type = gql.ty_nn("JSON")}
		return "EventSourceConfigurationInput", 5
	}
	return "", 0
}

// Register the requested roots with the host's resolver. A host that mounts
// configuration mutations without the read root gets the nullable
// configuration anchor, which its authorization must deny. Shared types are
// defined once.
noko_register :: proc(s: ^Noko_Schema, roots: Noko_Roots, resolve: gql.Resolve_Proc) {
	s^ = {}
	noko_output_types(s)
	types, inputs, queries, mutations := NOKO_CONFIG_OUTPUTS, 0, 0, 0
	anchor := false
	for root in Noko_Root {
		if root not_in roots || root == .Configuration || root in NOKO_PROVIDER_ROOTS {continue}
		anchor = true
		name, count := noko_input_type(root, &s.inputs[inputs])
		known := false
		for def in s.types[NOKO_CONFIG_OUTPUTS:types] {
			if def.name == name {known = true}
		}
		if !known {
			s.types[types] = {name = name, kind = .Input_Object, inputs = s.inputs[inputs][:count]}
			types += 1
			inputs += 1
		}
		result := "Configuration"
		#partial switch root {
		case .Add_Directory, .Update_Instance, .Register_Event: result = "ConfigurationRevision"
		}
		s.args[int(root)] = {{name = "input", type = gql.ty_nn(name)}}
		s.mutations[mutations] = {name = noko_root_name(root), args = s.args[int(root)][:], result = gql.ty_nn(result), resolve = resolve}
		mutations += 1
	}
	if .Configuration in roots {
		s.queries[queries] = {name = noko_root_name(.Configuration), result = gql.ty_nn("Configuration"), resolve = resolve}
		queries += 1
	} else if anchor {
		s.queries[queries] = {name = noko_root_name(.Configuration), result = gql.ty("Configuration"), resolve = resolve}
		queries += 1
	}
	if roots & NOKO_PROVIDER_ROOTS != {} {
		provider_schema_init(&s.provider)
		for def in s.provider.types {
			s.types[types] = def
			types += 1
		}
		for root in Noko_Root {
			if root not_in roots || root not_in NOKO_PROVIDER_ROOTS {continue}
			for field in s.provider.queries {
				if field.name != noko_root_name(root) {continue}
				s.queries[queries] = field
				s.queries[queries].resolve = resolve
				queries += 1
			}
			for field in s.provider.mutations {
				if field.name != noko_root_name(root) {continue}
				s.mutations[mutations] = field
				s.mutations[mutations].resolve = resolve
				mutations += 1
			}
		}
	}
	s.schema = {types = s.types[:types], queries = s.queries[:queries], mutations = s.mutations[:mutations]}
}

// What one member can offer. A generated member has no registration owner, so
// it offers built-in descriptors only.
Member_Scope :: enum u8 {
	Registry,
	Descriptors_Only,
}

// One checked provider sample and its selectable choices. The catalog borrows
// the snapshot, so keep the value at a stable address.
Runtime_Models :: struct {
	scope:    Member_Scope,
	snapshot: pv.Snapshot,
	catalog:  mc.Runtime_Catalog,
}

// The owner's generation tag of one member. A root without a profile index and
// a name outside the index are ordinary store-backed profiles.
member_generation :: proc(root, name: string) -> (generation: u64, ok: bool) {
	path: [lc.MAX_PATH_BYTES + 1]u8
	_, fits := lc.join_path(path[:lc.MAX_PATH_BYTES], root, lc.CATALOG_NAME, "")
	if !fits {return 0, false}
	info: posix.stat_t
	if posix.lstat(cstring(&path[0]), &info) != .OK {
		return 0, posix.errno() == .ENOENT
	}
	members: lc.Catalog
	if lc.catalog_observe(root, &members) != .None {return 0, false}
	for i in 0 ..< members.count {
		if lc.name_string(&members.members[i].name) == name {return members.members[i].generation, true}
	}
	return 0, true
}

// The configuration record owns the vendor spellings.
NOKO_VENDORS :: mc.Vendor_Names{ca.VENDOR_ANTHROPIC, ca.VENDOR_OPENAI, ca.VENDOR_GOOGLE, ca.CUSTOM_VENDOR_PREFIX}

// Every selectable pair in catalog order. The strings borrow catalog.
noko_choices :: proc(catalog: ^mc.Runtime_Catalog, allocator: mem.Allocator) -> (out: []ca.Choice, ok: bool) {
	total := mc.runtime_pair_count(catalog)
	if total == 0 {return nil, true}
	rows, err := make([]ca.Choice, total, allocator)
	if err != nil {return nil, false}
	at := 0
	for i in 0 ..< catalog.count {
		group := &catalog.groups[i]
		for k in 0 ..< group.model_count {
			rows[at] = {mc.runtime_vendor(group), group.models[k], group.models[k] == group.default_model}
			at += 1
		}
	}
	return rows, true
}

// Sample through the provider List admission. The caller must not hold the
// configuration owner lock. A failed load is never an empty registry.
runtime_models_load :: proc(root, name: string, generation: u64, allocator: mem.Allocator, actor := PROVIDER_DEFAULT_ACTOR) -> (^Runtime_Models, ca.Outcome) {
	models, err := new(Runtime_Models, allocator)
	if err != nil {return nil, .Io}
	if generation != 0 {
		models.scope = .Descriptors_Only
	} else {
		loc, resolved := provider_resolve(root, name, actor)
		if resolved != .None {return nil, .Io}
		scope := Provider_Scope{loc = loc, actor = actor, grant = {.List}}
		cmd := pv.Command{op = .List}
		#partial switch provider_apply(&scope, &cmd, &models.snapshot) {
		case .None:
		case .Busy: return nil, .Unavailable
		case: return nil, .Io
		}
	}
	if snapshot_load_defaults(&models.snapshot, process_home()) != "" {return nil, .Unavailable}
	mc.runtime_catalog(&models.snapshot, NOKO_VENDORS, &models.catalog)
	return models, .Admit
}

// The choices of a member that does not exist yet. A new profile is always a
// generated member.
runtime_models_descriptors :: proc(allocator: mem.Allocator) -> (^Runtime_Models, bool) {
	models, err := new(Runtime_Models, allocator)
	if err != nil {return nil, false}
	models.scope = .Descriptors_Only
	// An unusable models file offers no default, so a saved one is unavailable.
	_ = snapshot_load_defaults(&models.snapshot, process_home())
	mc.runtime_catalog(&models.snapshot, NOKO_VENDORS, &models.catalog)
	return models, true
}

// Everything one full Configuration result is projected from.
Config_View_Input :: struct {
	name:                      string,
	revision:                  i64,
	record:                    ^ca.Record,
	color:                     lc.Color,
	enabled:                   bool,
	port:                      u16, // 0 means unset
	listener:                  Maybe(u16),
	profiles:                  []string,
	default_storage, cli_home: string,
	models:                    ^Runtime_Models,
}

@(private = "file")
config_view_catalogs :: proc(models: ^Runtime_Models, arena: mem.Allocator) -> (gql.Value, bool) {
	catalogs, err := make([]gql.Value, models.catalog.count, arena)
	if err != nil {return {}, false}
	for i in 0 ..< models.catalog.count {
		group := &models.catalog.groups[i]
		ids, ids_err := make([]gql.Value, group.model_count, arena)
		if ids_err != nil {return {}, false}
		for k in 0 ..< group.model_count {ids[k] = gql.v_str(group.models[k])}
		catalogs[i] = config_admin_object(arena,
			config_admin_field("vendor", gql.v_str(mc.runtime_vendor(group))),
			config_admin_field("models", gql.v_list(ids)))
	}
	return gql.v_list(catalogs), true
}

// The one full view. A saved selection that no eligible instance serves makes
// the view unavailable. Nothing is rewritten or substituted.
config_view_value :: proc(input: Config_View_Input, arena: mem.Allocator) -> (gql.Value, ca.Outcome) {
	if input.models == nil {return {}, .Io}
	record := input.record
	vendor, model, _, selection := mc.runtime_select(&input.models.catalog, NOKO_VENDORS, record.vendor, record.model)
	if selection == .Missing {return {}, .Unavailable}
	catalogs, listed := config_view_catalogs(input.models, arena)
	if !listed {return {}, .Io}
	port := input.port != 0 ? input.port : ca.DEFAULT_PORT
	status := ca.http_status(input.enabled, port, input.listener)
	bound := gql.v_null()
	if value, present := status.bound_port.?; present {bound = gql.v_int(i64(value))}
	directory := record.storage != "" ? record.storage : input.default_storage
	assistant := config_admin_object(arena,
		config_admin_field("assistance", gql.v_str(record.assistance != "" ? record.assistance : ca.DEFAULT_ASSISTANCE)),
		config_admin_field("vendor", gql.v_str(vendor)),
		config_admin_field("model", gql.v_str(model)),
		config_admin_field("modelCatalogs", catalogs))
	appearance := config_admin_object(arena,
		config_admin_field("colorScheme", gql.v_str(lc.color_text(input.color))),
		config_admin_field("options", config_admin_strings(arena, ca.COLOR_OPTIONS[:])))
	http := config_admin_object(arena,
		config_admin_field("isEnabled", gql.v_bool(input.enabled)),
		config_admin_field("configuredPort", gql.v_int(i64(port))),
		config_admin_field("boundPort", bound),
		config_admin_field("restartRequired", gql.v_bool(status.restart_required)),
		config_admin_field("state", gql.v_str(status.running ? "running" : "stopped")))
	storage := config_admin_object(arena,
		config_admin_field("directory", gql.v_str(directory)),
		config_admin_field("defaultDirectory", gql.v_str(input.default_storage)),
		config_admin_field("isDefault", gql.v_bool(directory == input.default_storage)),
		config_admin_field("cliWorkflowHome", gql.v_str(input.cli_home)))
	return config_admin_object(arena,
		config_admin_field("profile", gql.v_str(input.name)),
		config_admin_field("revision", gql.v_int(input.revision)),
		config_admin_field("assistant", assistant),
		config_admin_field("appearance", appearance),
		config_admin_field("server", http),
		config_admin_field("profiles", config_admin_strings(arena, input.profiles)),
		config_admin_field("workflowDirectories", config_admin_strings(arena, record.directories[:record.directory_count])),
		config_admin_field("workflowStorage", storage)), .Admit
}
