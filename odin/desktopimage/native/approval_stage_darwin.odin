#+build darwin
package imagenative

import dd "../../desktopdelivery"

@(private)
APPROVAL_STAGE_MAX :: 2628

#assert(dd.BUNDLE_MEMBER_COUNT == 8 && dd.MAX_VERSION_BYTES == 128)

@(private = "file")
approval_stage_value_valid :: proc(stage: ^dd.Bundle) -> bool {
	if stage == nil || stage.build_digest == {} || stage.build_number == 0 ||
	   stage.tree_digest == {} {
		return false
	}
	_, version_error := dd.short_version(stage.version)
	// The eight unsigned members are the same rows as in R. The Darwin
	// digest uses a separate tree marker and u32 kind, role and mode.
	return version_error == .None && engine_stage_valid(stage) &&
		approval_stage_tree(stage) == stage.tree_digest
}

// Both bundles and their strings must stay immutable through the comparison.
// Bundle and Member equality compares all fields, including string contents.
// The caller supplies its independently frozen bundle.
@(private)
approval_stage_matches :: proc(candidate, frozen: ^dd.Bundle) -> bool {
	return frozen != nil && approval_stage_value_valid(candidate) && candidate^ == frozen^
}

@(private = "file")
approval_stage_wire :: proc(c: ^Approval_Cursor, value: dd.Bundle) -> dd.Bundle {
	stage := value
	stage.build_digest = approval_fixed(c, stage.build_digest)
	stage.version = approval_text(c, stage.version, dd.MAX_VERSION_BYTES)
	stage.build_number = approval_uint(c, stage.build_number)
	stage.tree_digest = approval_fixed(c, stage.tree_digest)
	for &member in stage.members {
		member.name = approval_text(c, member.name, 255)
		member.kind = approval_enum(c, member.kind)
		member.role = approval_enum(c, member.role)
		member.mode = approval_uint(c, member.mode)
		member.length = approval_uint(c, member.length)
		member.digest = approval_fixed(c, member.digest)
	}
	return stage
}

@(private = "file")
approval_stage_measure :: proc(value: dd.Bundle) -> (int, dd.Error) {
	stage := value
	if !approval_stage_value_valid(&stage) do return 0, .Record
	count := Approval_Cursor{limit = APPROVAL_STAGE_MAX}
	approval_stage_wire(&count, stage)
	if count.bad do return 0, .Record
	return count.at, .None
}

// Compose one Stage at c.at in read, compare, measure or write mode. The
// enclosing codec owns the limit, its following fields and the final EOF
// check. On failure set bad, leave at and output unchanged, and return {}.
// In read mode pass an empty value. Returned version and names borrow the
// immutable input; all other fields are copied. No allocation takes place.
// In write mode the destination must be disjoint from the value's strings.
@(private)
approval_stage_fields :: proc(c: ^Approval_Cursor, value: dd.Bundle) -> dd.Bundle {
	if c == nil || c.bad do return {}
	if c.at < 0 || c.limit < c.at ||
	   (c.reading && c.comparing) ||
	   ((c.reading || c.comparing) && c.limit > len(c.input)) ||
	   (c.output != nil && c.limit > len(c.output)) {
		c.bad = true
		return {}
	}
	row := c^
	if row.reading {
		stage := approval_stage_wire(&row, {})
		if row.bad || !approval_stage_value_valid(&stage) {
			c.bad = true
			return {}
		}
		check := Approval_Cursor{input = row.input, comparing = true, at = c.at, limit = row.at}
		approval_stage_wire(&check, stage)
		if check.bad || check.at != row.at {
			c.bad = true
			return {}
		}
		c.at = row.at
		return stage
	}

	size, err := approval_stage_measure(value)
	if err != .None || size > row.limit - row.at {
		c.bad = true
		return {}
	}
	approval_stage_wire(&row, value)
	if row.bad {
		c.bad = true
		return {}
	}
	c.at = row.at
	return value
}

// Decode exactly one Stage. The input must stay immutable while any
// returned version or member name is used. Copy those strings to retain an
// independent bundle beyond the input's lifetime.
@(private)
approval_stage_decode :: proc(bytes: []u8) -> (dd.Bundle, dd.Error) {
	if len(bytes) > APPROVAL_STAGE_MAX do return {}, .Bounds
	c := Approval_Cursor{input = bytes, reading = true, limit = len(bytes)}
	stage := approval_stage_fields(&c, {})
	if c.bad || c.at != len(bytes) do return {}, .Record
	return stage, .None
}

// A nil destination measures. Other destinations must be disjoint from the
// Stage strings. Invalid values and short buffers leave all bytes untouched.
@(private)
approval_stage_encode :: proc(buffer: []u8, stage: dd.Bundle) -> (int, dd.Error) {
	size, err := approval_stage_measure(stage)
	if err != .None do return 0, err
	if buffer == nil do return size, .None
	if len(buffer) < size do return 0, .Bounds
	c := Approval_Cursor{output = buffer, limit = size}
	approval_stage_wire(&c, stage)
	return size, .None
}
