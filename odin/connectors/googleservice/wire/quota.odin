package google_service_wire

import "core:encoding/json"
import "core:strconv"
import "core:strings"
import "../spec"

@(private)
quota_record :: proc(id: spec.ID, root: json.Object, operands: ^spec.Operands, secrets: []string, dst: ^Buffer) -> bool {
	if operands == nil || !spec.valid(id, operands) {return false}
	name, named := root["name"].(json.String)
	if !named || len(name) > MAX_PATH_BYTES {return false}
	for secret in secrets {
		if secret != "" && strings.contains(name, secret) {return false}
	}
	path: [MAX_PATH_BYTES]u8
	canonical := Buffer{data = path[:]}
	quota_path(&canonical, operands)
	write(&canonical, "/")
	const_prefix :: "/v1beta1/"
	if canonical.failed {return false}
	prefix := string(path[len(const_prefix):canonical.used])
	if !strings.has_prefix(name, prefix) {return false}

	if id == .Overrides_List {
		leaf := name[len(prefix):]
		value, numeric := root["overrideValue"].(json.String)
		if !spec.identifier(leaf) || !numeric {return false}
		bound: spec.Operands
		if !spec.set_field(&bound, .Value, value) || bound.value < -1 {return false}
		digits: [32]u8
		decimal, ok := strconv.write_int(digits[:], bound.value, 10)
		if !ok {return false}
		write(dst, "{\"name\":\"", name, "\",\"overrideValue\":\"", decimal, "\"}")
	} else {
		metric, reported := root["metric"].(json.String)
		if !reported {return false}
		// Validating a complete synthetic override lookup reuses the public
		// component rules without admitting an additional provider operand.
		parts := operands^
		if !spec.set_field(&parts, .Metric, metric) || !spec.set_field(&parts, .Limit, "check") ||
		   !spec.valid(.Overrides_List, &parts) {return false}
		quota_segment(&canonical, metric)
		if canonical.failed || name != string(path[len(const_prefix):canonical.used]) {return false}
		for secret in secrets {
			if secret != "" && strings.contains(metric, secret) {return false}
		}
		write(dst, "{\"name\":\"", name, "\",\"metric\":\"", metric, "\"}")
	}
	return !dst.failed
}
