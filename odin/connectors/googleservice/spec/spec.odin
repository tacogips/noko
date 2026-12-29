// Pure catalog and normalized operand validation. A row conveys no authority.
package google_service_spec

import "core:strconv"
import "core:strings"

FAMILY :: "google-service"
VERSION :: 1
MAX_ID_BYTES :: 256
MAX_SEGMENT_BYTES :: 1024
MAX_PERMISSIONS :: 32
MAX_PAGES :: 10
MAX_ITEMS :: 100
MAX_BODY_BYTES :: 1024 * 1024
MAX_STATE_BYTES :: 16 * 1024
MAX_JSON_DEPTH :: 16
MAX_OUTPUT_BYTES :: 65536

Role :: enum u8 {Invalid, Reader, Writer, Deleter, Admin}
Origin :: enum u8 {Invalid, Resource_Manager, Service_Usage, API_Keys, Billing}
Method :: enum u8 {Invalid, Get, Post, Patch, Delete, Put}
Result :: enum u8 {
	Invalid, Projects, Project, Services, Service_State, Keys, Key, Permissions,
	Quotas, Overrides, Operation, Billing_Info,
}
Field :: enum u8 {Project, Service, Key, Metric, Limit, Override, Value, Permissions, Billing_Account}
Fields :: bit_set[Field; u16]
ID :: enum u8 {
	Invalid,
	Projects_List, Projects_Get, Services_List, Services_Get, Keys_List, Keys_Get,
	IAM_Test, Quotas_List, Overrides_List, Services_Enable, Overrides_Create,
	Overrides_Update, Overrides_Delete, Keys_Create, Keys_Restrict,
	Projects_Delete, Projects_Restore, Keys_Delete, Keys_Restore, Billing_Get,
	Billing_Link, Billing_Unlink,
}

Descriptor :: struct {
	version: u8,
	id: ID,
	suffix, qualified, grant: string,
	role: Role,
	origin: Origin,
	method: Method,
	fields: Fields,
	result: Result,
	mutation: bool,
	help: string,
}

@(private)
PROJECTION_PREFIX :: "noko.connector." + FAMILY + "."
@(private)
OVERRIDE_FIELDS :: Fields{.Project, .Service, .Metric, .Limit}

@(private)
rows := [ID]Descriptor {
	.Invalid = {},
	.Projects_List = {VERSION, .Projects_List, "projects.list", PROJECTION_PREFIX + "projects.list", "projects.list", .Reader, .Resource_Manager, .Get, {}, .Projects, false, "Search for projects"},
	.Projects_Get = {VERSION, .Projects_Get, "projects.get", PROJECTION_PREFIX + "projects.get", "projects.get", .Reader, .Resource_Manager, .Get, {.Project}, .Project, false, "Read a project"},
	.Services_List = {VERSION, .Services_List, "services.list", PROJECTION_PREFIX + "services.list", "services.list", .Reader, .Service_Usage, .Get, {.Project}, .Services, false, "List enabled services for a project number"},
	.Services_Get = {VERSION, .Services_Get, "services.get", PROJECTION_PREFIX + "services.get", "services.get", .Reader, .Service_Usage, .Get, {.Project, .Service}, .Service_State, false, "Read service state"},
	.Keys_List = {VERSION, .Keys_List, "keys.list", PROJECTION_PREFIX + "keys.list", "keys.list", .Reader, .API_Keys, .Get, {.Project}, .Keys, false, "List API key metadata"},
	.Keys_Get = {VERSION, .Keys_Get, "keys.get", PROJECTION_PREFIX + "keys.get", "keys.get", .Reader, .API_Keys, .Get, {.Project, .Key}, .Key, false, "Read API key metadata"},
	.IAM_Test = {VERSION, .IAM_Test, "iam.test", PROJECTION_PREFIX + "iam.test", "iam.test", .Reader, .Resource_Manager, .Post, {.Project, .Permissions}, .Permissions, false, "Test explicit IAM permissions"},
	.Quotas_List = {VERSION, .Quotas_List, "quotas.list", PROJECTION_PREFIX + "quotas.list", "quotas.list", .Reader, .Service_Usage, .Get, {.Project, .Service}, .Quotas, false, "List service quota metrics"},
	.Overrides_List = {VERSION, .Overrides_List, "overrides.list", PROJECTION_PREFIX + "overrides.list", "overrides.list", .Reader, .Service_Usage, .Get, OVERRIDE_FIELDS, .Overrides, false, "List quota overrides"},
	.Services_Enable = {VERSION, .Services_Enable, "services.enable", PROJECTION_PREFIX + "services.enable", "services.enable", .Writer, .Service_Usage, .Post, {.Project, .Service}, .Operation, true, "Enable a service"},
	.Overrides_Create = {VERSION, .Overrides_Create, "overrides.create", PROJECTION_PREFIX + "overrides.create", "overrides.create", .Writer, .Service_Usage, .Post, OVERRIDE_FIELDS + {.Value}, .Operation, true, "Create a quota override"},
	.Overrides_Update = {VERSION, .Overrides_Update, "overrides.update", PROJECTION_PREFIX + "overrides.update", "overrides.update", .Writer, .Service_Usage, .Patch, OVERRIDE_FIELDS + {.Override, .Value}, .Operation, true, "Update a quota override"},
	.Overrides_Delete = {VERSION, .Overrides_Delete, "overrides.delete", PROJECTION_PREFIX + "overrides.delete", "overrides.delete", .Deleter, .Service_Usage, .Delete, OVERRIDE_FIELDS + {.Override}, .Operation, true, "Delete a quota override"},
	.Keys_Create = {VERSION, .Keys_Create, "keys.create", PROJECTION_PREFIX + "keys.create", "keys.create", .Writer, .API_Keys, .Post, {.Project, .Service}, .Operation, true, "Create a restricted API key"},
	.Keys_Restrict = {VERSION, .Keys_Restrict, "keys.restrict", PROJECTION_PREFIX + "keys.restrict", "keys.restrict", .Writer, .API_Keys, .Patch, {.Project, .Key, .Service}, .Operation, true, "Change API key restrictions"},
	.Projects_Delete = {VERSION, .Projects_Delete, "projects.delete", PROJECTION_PREFIX + "projects.delete", "projects.delete", .Deleter, .Resource_Manager, .Delete, {.Project}, .Operation, true, "Delete a project"},
	.Projects_Restore = {VERSION, .Projects_Restore, "projects.restore", PROJECTION_PREFIX + "projects.restore", "projects.restore", .Deleter, .Resource_Manager, .Post, {.Project}, .Operation, true, "Restore a project"},
	.Keys_Delete = {VERSION, .Keys_Delete, "keys.delete", PROJECTION_PREFIX + "keys.delete", "keys.delete", .Deleter, .API_Keys, .Delete, {.Project, .Key}, .Operation, true, "Delete an API key"},
	.Keys_Restore = {VERSION, .Keys_Restore, "keys.restore", PROJECTION_PREFIX + "keys.restore", "keys.restore", .Deleter, .API_Keys, .Post, {.Project, .Key}, .Operation, true, "Restore an API key"},
	.Billing_Get = {VERSION, .Billing_Get, "billing.get", PROJECTION_PREFIX + "billing.get", "billing.get", .Admin, .Billing, .Get, {.Project}, .Billing_Info, false, "Read project billing information"},
	.Billing_Link = {VERSION, .Billing_Link, "billing.link", PROJECTION_PREFIX + "billing.link", "billing.link", .Admin, .Billing, .Put, {.Project, .Billing_Account}, .Billing_Info, true, "Link a billing account"},
	.Billing_Unlink = {VERSION, .Billing_Unlink, "billing.unlink", PROJECTION_PREFIX + "billing.unlink", "billing.unlink", .Admin, .Billing, .Put, {.Project}, .Billing_Info, true, "Unlink a billing account"},
}

COUNT :: len(rows) - 1

at :: proc "contextless" (index: int) -> Descriptor {
	if index < 0 || index >= COUNT {return {}}
	return rows[ID(index + 1)]
}

get :: proc(id: ID) -> Descriptor {
	if int(id) > COUNT {return {}}
	return rows[id]
}

select :: proc(version: int, suffix: string) -> Descriptor {
	if version != VERSION || suffix == "" {return {}}
	for index in 0..<COUNT {
		row := at(index)
		if row.suffix == suffix {return row}
	}
	return {}
}

host :: proc(origin: Origin) -> string {
	switch origin {
	case .Invalid: return ""
	case .Resource_Manager: return "cloudresourcemanager.googleapis.com"
	case .Service_Usage: return "serviceusage.googleapis.com"
	case .API_Keys: return "apikeys.googleapis.com"
	case .Billing: return "cloudbilling.googleapis.com"
	}
	return ""
}

// Operands borrow the source or argv through the call. Every field must be
// present exactly when its row requires it. Permissions have a fixed capacity.
Operands :: struct {
	fields: Fields,
	project, service, key, metric, limit, override, billing_account: string,
	value: i64,
	permissions: [MAX_PERMISSIONS]string,
	permission_count: int,
}

identifier :: proc(value: string) -> bool {
	return len(value) <= MAX_ID_BYTES && component(value)
}

@(private)
component :: proc(value: string) -> bool {
	if value == "" || value == "." || value == ".." {return false}
	for index in 0..<len(value) {
		c := value[index]
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' ||
		     c == '-' || c == '_' || c == '.') {return false}
	}
	return true
}

@(private)
quota_segment :: proc(value: string) -> bool {
	if value == "" || len(value) > MAX_SEGMENT_BYTES {return false}
	start := 0
	for index in 0..<len(value) {
		if value[index] != '/' {continue}
		if !component(value[start:index]) {return false}
		start = index + 1
	}
	return component(value[start:])
}

valid :: proc(id: ID, args: ^Operands) -> bool {
	row := get(id)
	if args == nil || row.id == .Invalid || args.fields != row.fields {return false}
	if !field_valid(args.fields, .Project, args.project) ||
	   !field_valid(args.fields, .Service, args.service) ||
	   !field_valid(args.fields, .Key, args.key) ||
	   !field_valid(args.fields, .Override, args.override) ||
	   !field_valid(args.fields, .Billing_Account, args.billing_account) {return false}
	if quota_segment(args.metric) != (.Metric in args.fields) ||
	   quota_segment(args.limit) != (.Limit in args.fields) ||
	   (.Metric not_in args.fields && args.metric != "") ||
	   (.Limit not_in args.fields && args.limit != "") {return false}
	if args.value < -1 || (.Value not_in args.fields && args.value != 0) {return false}
	if args.permission_count < 0 || args.permission_count > MAX_PERMISSIONS ||
	   (args.permission_count > 0) != (.Permissions in args.fields) {return false}
	for permission, index in args.permissions {
		if index >= args.permission_count {
			if permission != "" {return false}
			continue
		}
		if !identifier(permission) {return false}
		for prior in args.permissions[:index] {
			if prior == permission {return false}
		}
	}
	return true
}

@(private)
field_valid :: proc(fields: Fields, field: Field, value: string) -> bool {
	if field in fields {return identifier(value)}
	return value == ""
}

field_name :: proc(field: Field) -> string {
	switch field {
	case .Project: return "project"
	case .Service: return "service"
	case .Key: return "key"
	case .Metric: return "metric"
	case .Limit: return "limit"
	case .Override: return "override"
	case .Value: return "value"
	case .Permissions: return "permissions"
	case .Billing_Account: return "billing-account"
	}
	return ""
}

// Text input is normalized once into a typed value before wire construction.
// Permissions use a comma-separated list of distinct identifiers.
set_field :: proc(args: ^Operands, field: Field, value: string) -> bool {
	if args == nil || field_name(field) == "" || field in args.fields || value == "" {return false}
	next := args^
	switch field {
	case .Project: next.project = value
	case .Service: next.service = value
	case .Key: next.key = value
	case .Metric: next.metric = value
	case .Limit: next.limit = value
	case .Override: next.override = value
	case .Billing_Account: next.billing_account = value
	case .Value:
		if value != "-1" {
			for index in 0..<len(value) {
				if value[index] < '0' || value[index] > '9' {return false}
			}
		}
		parsed, ok := strconv.parse_i64(value, 10)
		if !ok {return false}
		next.value = parsed
	case .Permissions:
		rest := value
		for {
			if next.permission_count == MAX_PERMISSIONS {return false}
			comma := strings.index_byte(rest, ',')
			word := rest if comma < 0 else rest[:comma]
			if !identifier(word) {return false}
			next.permissions[next.permission_count] = word
			next.permission_count += 1
			if comma < 0 {break}
			rest = rest[comma + 1:]
		}
	}
	next.fields += {field}
	args^ = next
	return true
}
