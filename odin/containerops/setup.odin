package containerops

import "core:strings"

YES_MESSAGE :: "no pinned installation steps are available for this platform; use --open-installer"
OPEN_MESSAGE :: "could not open installer"
CONFLICT_MESSAGE :: "setup modes are mutually exclusive"

Platform :: enum u8 {
	Darwin,
	Other,
}

Setup_Mode :: enum u8 {
	Dry_Run,
	Print_Script,
	Yes,
	Open_Installer,
}

Setup_Modes :: bit_set[Setup_Mode;u8]

Setup_Action :: enum u8 {
	Conflict,
	Render_Plan,
	Print_Script,
	Refuse_No_Pinned_Installer,
	Launch_Opener,
}

decide_setup :: proc(modes: Setup_Modes) -> Setup_Action {
	if card(modes) > 1 {return .Conflict}
	if .Yes in modes {return .Refuse_No_Pinned_Installer}
	if .Open_Installer in modes {return .Launch_Opener}
	if .Print_Script in modes {return .Print_Script}
	return .Render_Plan
}

// --print-script stays raw even with --output json.
setup_renders_json :: proc(action: Setup_Action, json_requested: bool) -> bool {
	return action == .Render_Plan && json_requested
}

setup_exit :: proc(action: Setup_Action, opened: bool) -> int {
	switch action {
	case .Conflict: return 2
	case .Refuse_No_Pinned_Installer: return 1
	case .Launch_Opener: return 0 if opened else 1
	case .Render_Plan, .Print_Script: return 0
	}
	return 1
}

platform_runtime :: proc(platform: Platform) -> string {
	return "apple-container" if platform == .Darwin else "podman"
}

installer_url :: proc(platform: Platform) -> string {
	if platform == .Darwin {return "https://github.com/apple/container/releases"}
	return "https://podman.io/docs/installation"
}

// The caller owns the result.
setup_script :: proc(platform: Platform, allocator := context.allocator) -> string {
	return strings.concatenate(
		{
			"# Install ", platform_runtime(platform),
			"\n# Official installer: ", installer_url(platform),
			"\n# No pinned installation command is available for this platform.\n",
		},
		allocator,
	)
}

// Compact sorted-key JSON plus a newline. The caller owns the result.
setup_json :: proc(platform: Platform, allocator := context.allocator) -> string {
	script := setup_script(platform, allocator)
	defer delete(script, allocator)
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"installer":`)
	write_json_string(&b, installer_url(platform))
	strings.write_string(&b, `,"runtime":`)
	write_json_string(&b, platform_runtime(platform))
	strings.write_string(&b, `,"script":`)
	write_json_string(&b, script)
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}
