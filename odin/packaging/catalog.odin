// Package packaging describes what a release holds: the unit catalog, versions,
// the Mach-O check, the archive bytes and the Homebrew formula text. It opens
// no file, starts no process and reads no clock.
//
// Every returned string or slice lives in the allocator the caller passed. The
// package releases only its own readers, writers and buffers, so callers give
// an arena and destroy it.
package packaging

import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import "../configtoml"

MAX_CATALOG_BYTES :: 256 * 1024
MAX_IMAGE_BYTES :: 512 * 1024 * 1024 // one program
MAX_ARCHIVE_BYTES :: 512 * 1024 * 1024
MAX_UNITS :: 64
MAX_NAMES :: 16 // binaries and companions of one unit together
MAX_NAME_BYTES :: 64
MAX_DESCRIPTION_BYTES :: 80
VERSION_TOKEN :: "{version}"

Target :: enum u8 {
	Darwin_Arm64,
	Darwin_X64,
}
Targets :: bit_set[Target;u8]

Error :: enum u8 {
	None,
	Too_Large,
	Out_Of_Memory,
	Catalog_Syntax,
	Catalog_Field,
	Catalog_Rule,
	Unknown_Unit,
	Unknown_Formula,
	Unsupported_Target,
	Bad_Version,
	Image_Format,
	Image_Target,
	Image_Library,
	Image_Unsigned,
	Image_System,
	Archive_Format,
	Archive_Member,
	Checksum_Format,
	Checksum_Mismatch,
}

error_name :: proc(e: Error) -> string {
	switch e {
	case .None: return "none"
	case .Too_Large: return "too_large"
	case .Out_Of_Memory: return "out_of_memory"
	case .Catalog_Syntax: return "catalog_syntax"
	case .Catalog_Field: return "catalog_field"
	case .Catalog_Rule: return "catalog_rule"
	case .Unknown_Unit: return "unknown_unit"
	case .Unknown_Formula: return "unknown_formula"
	case .Unsupported_Target: return "unsupported_target"
	case .Bad_Version: return "bad_version"
	case .Image_Format: return "image_format"
	case .Image_Target: return "image_target"
	case .Image_Library: return "image_library"
	case .Image_Unsigned: return "image_unsigned"
	case .Image_System: return "image_system"
	case .Archive_Format: return "archive_format"
	case .Archive_Member: return "archive_member"
	case .Checksum_Format: return "checksum_format"
	case .Checksum_Mismatch: return "checksum_mismatch"
	}
	return "unknown"
}

target_name :: proc(t: Target) -> string {
	switch t {
	case .Darwin_Arm64: return "darwin-arm64"
	case .Darwin_X64: return "darwin-x64"
	}
	return "unknown"
}

Unit :: struct {
	name:                          string,
	binaries, companions:          []string,
	formulas:                      []string,
	targets:                       Targets,
	version_command, version_line: string,
	description, homepage, license: string,
}

Catalog :: struct {
	release_url: string,
	units:       []Unit,
}

// Three decimal numbers joined by dots, each 1 to 9 digits without a leading
// zero. The value is therefore safe in a file name and a URL.
valid_version :: proc(v: string) -> bool {
	parts, digits := 1, 0
	for i in 0 ..< len(v) {
		c := v[i]
		switch {
		case c >= '0' && c <= '9':
			if digits > 0 && v[i - digits] == '0' {
				return false
			}
			digits += 1
			if digits > 9 {
				return false
			}
		case c == '.':
			if digits == 0 {
				return false
			}
			parts += 1
			digits = 0
		case:
			return false
		}
	}
	return parts == 3 && digits > 0
}

// Requires an arena: configtoml has no destroy procedure and does not report an
// allocation failure. The strings of the result live in that arena.
parse_catalog :: proc(text: string, allocator: mem.Allocator) -> (Catalog, Error) {
	if len(text) > MAX_CATALOG_BYTES {
		return {}, .Too_Large
	}
	if !utf8.valid_string(text) {
		return {}, .Catalog_Syntax
	}
	owned, clone_err := strings.clone(text, allocator)
	if clone_err != nil {
		return {}, .Out_Of_Memory
	}
	root, ok := configtoml.parse_toml(owned, allocator)
	if !ok {
		return {}, .Catalog_Syntax
	}
	return read_catalog(root, allocator)
}

find_unit :: proc(c: ^Catalog, name: string) -> (^Unit, Error) {
	for &u in c.units {
		if u.name == name {
			return &u, .None
		}
	}
	return nil, .Unknown_Unit
}

formula_unit :: proc(c: ^Catalog, formula: string) -> (^Unit, Error) {
	for &u in c.units {
		for f in u.formulas {
			if f == formula {
				return &u, .None
			}
		}
	}
	return nil, .Unknown_Formula
}

// What the version command of every binary of the unit must print, with LF.
version_output :: proc(u: ^Unit, version: string, allocator: mem.Allocator) -> (string, Error) {
	if !valid_version(version) {
		return "", .Bad_Version
	}
	at := strings.index(u.version_line, VERSION_TOKEN)
	if at < 0 {
		return "", .Catalog_Rule
	}
	out, err := strings.concatenate(
		{u.version_line[:at], version, u.version_line[at + len(VERSION_TOKEN):], "\n"},
		allocator,
	)
	if err != nil {
		return "", .Out_Of_Memory
	}
	return out, .None
}

@(private)
ROOT_KEYS := [?]string{"release_url", "units"}

@(private)
UNIT_KEYS := [?]string{
	"name", "kind", "binaries", "companions", "formulas", "targets",
	"version_command", "version_line", "description", "homepage", "license",
}

@(private)
only_keys :: proc(t: ^configtoml.Table, allowed: []string) -> bool {
	for entry in t.entries {
		if entry.removed {
			continue
		}
		found := false
		for name in allowed {
			if entry.key == name {
				found = true
				break
			}
		}
		if !found {
			return false
		}
	}
	return true
}

@(private)
string_key :: proc(t: ^configtoml.Table, name: string) -> (string, Error) {
	value, found := configtoml.table_get(t, name)
	if !found {
		return "", .Catalog_Field
	}
	text, is_string := value.(string)
	if !is_string || text == "" {
		return "", .Catalog_Field
	}
	return text, .None
}

// An absent key gives an empty list, which the caller accepts only for
// `companions`.
@(private)
list_key :: proc(t: ^configtoml.Table, name: string, required: bool, allocator: mem.Allocator) -> ([]string, Error) {
	value, found := configtoml.table_get(t, name)
	if !found {
		return nil, required ? .Catalog_Field : .None
	}
	array, is_array := value.(^configtoml.Array)
	if !is_array || (required && len(array.items) == 0) {
		return nil, .Catalog_Field
	}
	if len(array.items) > MAX_NAMES {
		return nil, .Catalog_Rule
	}
	out, err := make([]string, len(array.items), allocator)
	if err != nil {
		return nil, .Out_Of_Memory
	}
	for item, i in array.items {
		text, is_string := item.(string)
		if !is_string || text == "" {
			return nil, .Catalog_Field
		}
		out[i] = text
	}
	return out, .None
}

@(private)
has_control :: proc(s: string) -> bool {
	for r in s {
		if r < 0x20 || (r >= 0x7f && r <= 0x9f) {
			return true
		}
	}
	return false
}

// [a-z][a-z0-9]*(-[a-z0-9]+)*, at most MAX_NAME_BYTES.
@(private)
valid_name :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > MAX_NAME_BYTES || s[0] < 'a' || s[0] > 'z' || s[len(s) - 1] == '-' {
		return false
	}
	for i in 0 ..< len(s) {
		c := s[i]
		switch {
		case (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9'):
		case c == '-' && s[i - 1] != '-':
		case:
			return false
		}
	}
	return true
}

@(private)
names_gateway :: proc(s: string) -> bool {
	word := "gateway"
	for i := 0; i + len(word) <= len(s); i += 1 {
		if strings.equal_fold(s[i:i + len(word)], word) {
			return true
		}
	}
	return false
}

@(private)
valid_url :: proc(s: string) -> bool {
	if !strings.has_prefix(s, "https://") || len(s) == len("https://") {
		return false
	}
	for i in 0 ..< len(s) {
		c := s[i]
		if c <= 0x20 || c >= 0x7f || c == '"' || c == '\'' || c == '\\' {
			return false
		}
	}
	return true
}

@(private)
read_catalog :: proc(root: ^configtoml.Table, allocator: mem.Allocator) -> (Catalog, Error) {
	if !only_keys(root, ROOT_KEYS[:]) {
		return {}, .Catalog_Field
	}
	c: Catalog
	err: Error
	if c.release_url, err = string_key(root, "release_url"); err != .None {
		return {}, err
	}
	value, found := configtoml.table_get(root, "units")
	array, is_array := value.(^configtoml.Array)
	if !found || !is_array || len(array.items) == 0 {
		return {}, .Catalog_Field
	}
	if has_control(c.release_url) || !valid_url(c.release_url) || strings.has_suffix(c.release_url, "/") {
		return {}, .Catalog_Rule
	}
	if len(array.items) > MAX_UNITS {
		return {}, .Catalog_Rule
	}
	units, make_err := make([]Unit, len(array.items), allocator)
	if make_err != nil {
		return {}, .Out_Of_Memory
	}
	for item, i in array.items {
		table, is_table := item.(^configtoml.Table)
		if !is_table {
			return {}, .Catalog_Field
		}
		units[i], err = read_unit(table, allocator)
		if err != .None {
			return {}, err
		}
		for j in 0 ..< i {
			if clashes(&units[j], &units[i]) {
				return {}, .Catalog_Rule
			}
		}
	}
	c.units = units
	return c, .None
}

// Unit names, installed file names and formula names are unique in a catalog.
@(private)
clashes :: proc(a, b: ^Unit) -> bool {
	if a.name == b.name {
		return true
	}
	for files in ([2][]string{a.binaries, a.companions}) {
		for name in files {
			if contains(b.binaries, name) || contains(b.companions, name) {
				return true
			}
		}
	}
	for name in a.formulas {
		if contains(b.formulas, name) {
			return true
		}
	}
	return false
}

@(private)
contains :: proc(list: []string, s: string) -> bool {
	for item in list {
		if item == s {
			return true
		}
	}
	return false
}

@(private)
read_unit :: proc(t: ^configtoml.Table, allocator: mem.Allocator) -> (u: Unit, err: Error) {
	if !only_keys(t, UNIT_KEYS[:]) {
		return {}, .Catalog_Field
	}
	// Shapes first, rules second, so a missing key is always reported as such.
	kind: string
	targets: []string
	if u.name, err = string_key(t, "name"); err != .None {
		return {}, err
	}
	if kind, err = string_key(t, "kind"); err != .None {
		return {}, err
	}
	if u.binaries, err = list_key(t, "binaries", true, allocator); err != .None {
		return {}, err
	}
	if u.companions, err = list_key(t, "companions", false, allocator); err != .None {
		return {}, err
	}
	if u.formulas, err = list_key(t, "formulas", true, allocator); err != .None {
		return {}, err
	}
	if targets, err = list_key(t, "targets", true, allocator); err != .None {
		return {}, err
	}
	if u.version_command, err = string_key(t, "version_command"); err != .None {
		return {}, err
	}
	if u.version_line, err = string_key(t, "version_line"); err != .None {
		return {}, err
	}
	if u.description, err = string_key(t, "description"); err != .None {
		return {}, err
	}
	if u.homepage, err = string_key(t, "homepage"); err != .None {
		return {}, err
	}
	if u.license, err = string_key(t, "license"); err != .None {
		return {}, err
	}

	if kind != "formula" {
		return {}, .Catalog_Rule
	}
	if !valid_name(u.name) || len(u.binaries) + len(u.companions) > MAX_NAMES {
		return {}, .Catalog_Rule
	}
	if names_gateway(u.name) || names_gateway(u.description) {
		return {}, .Catalog_Rule
	}
	for list in ([3][]string{u.binaries, u.companions, u.formulas}) {
		for name, i in list {
			if !valid_name(name) || names_gateway(name) || contains(list[:i], name) {
				return {}, .Catalog_Rule
			}
		}
	}
	for name in u.companions {
		if contains(u.binaries, name) {
			return {}, .Catalog_Rule
		}
	}
	// Binaries and formulas correspond one to one by name.
	if len(u.binaries) != len(u.formulas) {
		return {}, .Catalog_Rule
	}
	for name in u.binaries {
		if !contains(u.formulas, name) {
			return {}, .Catalog_Rule
		}
	}
	for name in targets {
		target: Target
		switch {
		case name == target_name(.Darwin_Arm64):
			target = .Darwin_Arm64
		case name == target_name(.Darwin_X64):
			target = .Darwin_X64
		case strings.has_prefix(name, "linux-"):
			return {}, .Unsupported_Target
		case:
			return {}, .Catalog_Rule
		}
		if target in u.targets {
			return {}, .Catalog_Rule
		}
		u.targets += {target}
	}
	if has_control(u.version_command) || has_control(u.version_line) ||
	   has_control(u.description) || has_control(u.homepage) || has_control(u.license) {
		return {}, .Catalog_Rule
	}
	if strings.count(u.version_line, VERSION_TOKEN) != 1 {
		return {}, .Catalog_Rule
	}
	if len(u.description) > MAX_DESCRIPTION_BYTES || !valid_url(u.homepage) {
		return {}, .Catalog_Rule
	}
	return u, .None
}
