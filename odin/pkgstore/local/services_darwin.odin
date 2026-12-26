#+build darwin
// The values both hosts of Services build from package service results, so a
// failed service can never read as permission.
package pkgstore_local

import "core:encoding/json"
import "core:strings"

SERVICE_FAILED :: "package service failed"

// The refusal of a download whose own message could not be made. "" is success,
// so a host must never pass a failed message through.
GITHUB_FAILED :: "the GitHub download failed"
UNREADABLE_VALIDATION :: "unreadable package validation"

// A refusal of the package service without its command prefix. It is never
// empty. A cloned reason belongs to context.allocator.
service_reason :: proc(text: string) -> string {
	reason := strings.trim_suffix(strings.trim_prefix(text, "package: "), "\n")
	if reason == "" {return SERVICE_FAILED}
	copied, err := strings.clone(reason)
	if err != nil || copied == "" {return SERVICE_FAILED}
	return copied
}

// The fields of `package validate --output json`. All of them or none; they
// belong to context.allocator.
validated_result :: proc(out: string) -> (v: Validated, err: string) {
	parsed, problem := json.parse(transmute([]u8)out, .JSON, true)
	defer json.destroy_value(parsed)
	object, is_object := parsed.(json.Object)
	if problem != nil || !is_object {return v, UNREADABLE_VALIDATION}
	name, named := object["name"].(json.String)
	version, versioned := object["version"].(json.String)
	digest, digested := object["digest"].(json.String)
	if !named || !versioned || !digested || name == "" || version == "" || digest == "" {return v, UNREADABLE_VALIDATION}
	owned_name, name_err := strings.clone(name)
	if name_err != nil {return v, UNREADABLE_VALIDATION}
	owned_version, version_err := strings.clone(version)
	if version_err != nil {
		delete(owned_name)
		return v, UNREADABLE_VALIDATION
	}
	owned_digest, digest_err := strings.clone(digest)
	if digest_err != nil {
		delete(owned_name)
		delete(owned_version)
		return v, UNREADABLE_VALIDATION
	}
	return {owned_name, owned_version, owned_digest}, ""
}
