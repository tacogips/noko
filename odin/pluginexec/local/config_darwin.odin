#+build darwin
// Effective execution policy through the pluginpolicy merge rules, and the
// user-only catalog enrollment.
package pluginexec_local

import "core:strings"
import px ".."
import policy_store "../../pluginpolicy/local"

@(private)
MAX_CONFIG_BYTES :: 1024 * 1024
@(private)
MAX_KEYS :: 16

@(private)
Catalog :: struct {
	url:         string,
	registry_id: string,
	keys:        [][32]u8,
}

@(private)
Config :: struct {
	denials:      []string,
	auto_install: bool,
	catalog:      Maybe(Catalog),
}

// XDG_CONFIG_HOME when non-empty and absolute, else HOME/.config.
@(private)
config_base :: proc(env: Env) -> string {
	if len(env.xdg_config_home) > 0 && env.xdg_config_home[0] == '/' {return env.xdg_config_home}
	return join(env.home, ".config")
}

@(private)
valid_registry_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 128 {return false}
	for i in 0 ..< len(name) {
		switch name[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '_', '-':
		case:
			return false
		}
	}
	return true
}

@(private)
read_catalog :: proc(plugin: ^px.Table) -> (catalog: Maybe(Catalog), ok: bool) {
	value, declared := px.lookup(plugin, "catalog")
	if !declared {return nil, true}
	table := value.(^px.Table) or_return
	c: Catalog
	c.url = px.lookup_string(table, "url") or_return
	c.registry_id = px.lookup_string(table, "registry_id") or_return
	if !valid_registry_name(c.registry_id) {return}
	keys_value := px.lookup(table, "keys") or_return
	list := keys_value.(^px.List) or_return
	if len(list.items) == 0 || len(list.items) > MAX_KEYS {return}
	keys, error := make([][32]u8, len(list.items))
	if error != nil {return}
	c.keys = keys
	for item, i in list.items {
		text := item.(string) or_return
		if !px.parse_publisher_key(text, &c.keys[i]) {return}
	}
	return c, true
}

// A project layer may never enroll a catalog. Only a name that certainly is not
// there counts as absent.
@(private)
project_enrolls_catalog :: proc(env: Env, work: string) -> (declared, ok: bool) {
	path := walk_path(work, ".noko/config.toml") or_return
	switch presence(path) {
	case .Absent:
		return false, true
	case .Unknown:
		return
	case .Present:
	}
	project := canonical(path) or_return
	mine := walk_path(config_base(env), "noko/config.toml") or_return
	switch presence(mine) {
	case .Unknown:
		return
	case .Present:
		user := canonical(mine) or_return
		if user == project {return false, true}
	case .Absent:
	}
	data, _, status := read_file(project, MAX_CONFIG_BYTES)
	if status != .Ok {return}
	root := px.parse_toml(string(data), context.allocator) or_return
	plugin := px.lookup_table(root, "plugin") or_else nil
	_, declared = px.lookup(plugin, "catalog")
	return declared, true
}

// The merged view of both layers. The message is empty on success, and only
// then is config complete: a lost allocation is a problem, never a default.
@(private)
load_config :: proc(env: Env, work: string) -> (config: Config, problem: string) {
	faulty := env.fault != nil && env.fault.config_memory.procedure != nil
	context.allocator = env.fault.config_memory if faulty else context.allocator
	roots := policy_store.Roots{config_base(env), work, env.home}
	text, err := policy_store.show(roots, context.allocator)
	if err != .None {return config, policy_store.error_text(err)}
	root, parsed := px.parse_toml(text, context.allocator)
	if !parsed {return config, "invalid plugin configuration"}
	config.auto_install = true
	plugin, has_plugin := px.lookup_table(root, "plugin")
	if has_plugin {
		if exec, has_exec := px.lookup_table(plugin, "exec"); has_exec {
			if value, set := px.lookup(exec, "auto_install"); set {
				enabled, is_bool := value.(bool)
				if !is_bool {return config, "invalid plugin auto_install"}
				config.auto_install = enabled
			}
			if value, set := px.lookup(exec, "denied_commands"); set {
				list, is_list := value.(^px.List)
				if !is_list {return config, "invalid denied_commands"}
				rules, error := make([]string, len(list.items))
				if error != nil {return config, "out of memory"}
				for item, i in list.items {
					rule, is_text := item.(string)
					if !is_text {return config, "invalid denied_commands"}
					copied, clone_error := strings.clone(rule)
					if clone_error != nil || len(copied) != len(rule) {return config, "out of memory"}
					rules[i] = copied
				}
				config.denials = rules
			}
		}
	}
	enrolls, readable := project_enrolls_catalog(env, work)
	if !readable {return config, "invalid plugin configuration"}
	if enrolls {return config, "plugin catalog enrollment is user-only"}
	if has_plugin {
		catalog, valid := read_catalog(plugin)
		if !valid {return config, "invalid plugin catalog"}
		config.catalog = catalog
	}
	return config, ""
}
