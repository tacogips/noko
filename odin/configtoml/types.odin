// Package configtoml locates, admits and edits the default noko config.toml.
//
// Every procedure that returns strings or tables allocates them from the
// caller's allocator. Callers own one arena per operation and destroy it.
package configtoml

MAX_CONFIG_BYTES :: 1024 * 1024
CONFIG_SUFFIX_XDG :: "noko/config.toml"
CONFIG_SUFFIX_HOME :: ".config/noko/config.toml"
DATABASE_SUFFIX :: ".noko/nokoapp/sessions/runtime-message-log.sqlite"
ARTIFACT_SUFFIX :: ".noko/nokoapp/artifacts"
EVENT_SUFFIX :: ".noko/nokoapp/events"
WEB_AUTH_SUFFIX :: ".noko/web-auth"

Path_Source :: enum u8 {
	Xdg,
	Home,
}

source_name :: proc(s: Path_Source) -> string {
	return s == .Xdg ? "xdg" : "home"
}

Location :: struct {
	path:   string,
	source: Path_Source,
}

Locate_Error :: enum u8 {
	None,
	Invalid_Xdg_Config_Home,
	Missing_Or_Invalid_Home,
	Out_Of_Memory,
}

locate_message :: proc(e: Locate_Error) -> string {
	switch e {
	case .None: return ""
	case .Invalid_Xdg_Config_Home: return "XDG_CONFIG_HOME is not a valid absolute path"
	case .Missing_Or_Invalid_Home: return "missing or invalid home directory"
	case .Out_Of_Memory: return "out of memory"
	}
	return ""
}

Admission_Kind :: enum u8 {
	None,
	Insecure_Permissions,
	Symlink_Or_Hardlink,
	Unreadable,
	Invalid_Utf8,
	Toml_Syntax,
	Unknown_Field,
	Invalid_Path,
	Invalid_Url,
	Invalid_Default_Container,
}

kind_name :: proc(k: Admission_Kind) -> string {
	switch k {
	case .None: return "none"
	case .Insecure_Permissions: return "insecure_permissions"
	case .Symlink_Or_Hardlink: return "symlink_or_hardlink"
	case .Unreadable: return "unreadable"
	case .Invalid_Utf8: return "invalid_utf8"
	case .Toml_Syntax: return "toml_syntax"
	case .Unknown_Field: return "unknown_field"
	case .Invalid_Path: return "invalid_path"
	case .Invalid_Url: return "invalid_url"
	case .Invalid_Default_Container: return "invalid_default_container"
	}
	return "unreadable"
}

// Messages name the field and the rule. They never repeat file contents or
// values, which may carry secrets.
Admission_Error :: struct {
	kind:    Admission_Kind,
	message: string,
}

Default_Container :: struct {
	profile, runtime, image: Maybe(string),
}

Runtime_Paths :: struct {
	database, artifact_root, event_root, web_auth_root: string,
	plugin_catalog_url, git_executable, voice_helper_path: Maybe(string),
	default_container: Default_Container,
}

Plugin_Catalog :: struct {
	url, registry_id: Maybe(string),
	keys:             []string,
}

Runtime_Config :: struct {
	paths:          Runtime_Paths,
	plugin_catalog: Plugin_Catalog,
}

Admission_State :: enum u8 {
	Absent_Defaults,
	Valid,
	Invalid,
}

Admission :: struct {
	state:   Admission_State,
	config:  Runtime_Config,
	error:   Admission_Error,
	// Persisted text and parsed document, set only when state is Valid.
	text:    string,
	root:    ^Table,
	present: bool,
}

Key_Rule :: enum u8 {
	Required_Path,
	Optional_Path,
	Catalog_Url,
	Container,
}

Set_Key :: struct {
	name: string,
	rule: Key_Rule,
}

// The only keys `config set` accepts.
SET_KEYS := [10]Set_Key{
	{"paths.database", .Required_Path},
	{"paths.artifact_root", .Required_Path},
	{"paths.event_root", .Required_Path},
	{"paths.web_auth_root", .Required_Path},
	{"plugin.catalog.url", .Catalog_Url},
	{"tools.git_executable", .Optional_Path},
	{"tools.voice_helper_path", .Optional_Path},
	{"sandbox.default_container.profile", .Container},
	{"sandbox.default_container.runtime", .Container},
	{"sandbox.default_container.image", .Container},
}

Write_Error :: enum u8 {
	None,
	Already_Exists,
	Inadmissible_Target,
	Io,
	Busy, // another writer held the guard until the deadline; nothing changed
	Unconfirmed, // the new file is in place, but syncing or releasing it failed
}

write_error_name :: proc(e: Write_Error) -> string {
	switch e {
	case .None: return "none"
	case .Already_Exists: return "already_exists"
	case .Inadmissible_Target: return "inadmissible_target"
	case .Io: return "io_error"
	case .Busy: return "busy"
	case .Unconfirmed: return "write_unconfirmed"
	}
	return "io_error"
}

write_error_message :: proc(e: Write_Error) -> string {
	switch e {
	case .None: return ""
	case .Already_Exists: return "configuration file already exists (pass --force to overwrite)"
	case .Inadmissible_Target: return "refusing to overwrite inadmissible configuration path"
	case .Io: return "failed writing configuration"
	case .Busy: return "another writer is holding the configuration; nothing was changed"
	case .Unconfirmed: return "configuration was replaced, but syncing or releasing it failed; check it with `noko config validate`"
	}
	return ""
}

Set_Status :: enum u8 {
	Updated,
	Usage, // unknown key or invalid value
	Corrupt_Existing,
	Write_Failed, // the file keeps its old bytes
	Write_Unconfirmed, // the new bytes are visible, see Write_Error.Unconfirmed
}

Set_Result :: struct {
	status:  Set_Status,
	message: string,
	config:  Runtime_Config,
}
