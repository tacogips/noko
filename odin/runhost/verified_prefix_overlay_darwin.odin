#+build darwin
package runhost

import "core:crypto/sha2"
import rs "../runstate"

// The verified V1 event stream has exactly one local transfer per edge and
// admits no runtime overrides, patches or review events. Each transferred
// Ref is checked against the same sealed literal on replay.
@(private)
prefix_projection :: proc(identity: ^Identity_Record, rows: []rs.Imported_Closure, first_input: rs.Ref = {}) -> (digest: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	prefix_hash_field(&ctx, transmute([]u8)string("noko.runhost.prefix-projection.v2"))
	prefix_hash_field(&ctx, identity[:])
	counts := [8]u8{1, u8(len(rows)), 2, 0, 3, 0, 4, 0}
	prefix_hash_field(&ctx, counts[:])
	input := first_input
	for &row in rows {
		raw: [LINEAGE_KEY_BYTES + 2 * LINEAGE_REF_BYTES + 32 + 8]u8
		c := Lin_Cursor{buf = raw[:], ok = true}
		lin_put_key(&c, row.key)
		lin_put_ref(&c, input)
		lin_put_ref(&c, row.output)
		lin_put_bytes(&c, row.publisher[:])
		lin_put(&c, u64(row.receiving_step), 4)
		lin_put(&c, 0, 4) // input slot
		prefix_hash_field(&ctx, raw[:])
		input = row.output
	}
	sha2.final(&ctx, digest[:])
	return
}

@(private)
prefix_hash_field :: proc(ctx: ^sha2.Context_256, raw: []u8) {
	size: [8]u8
	c := Lin_Cursor{buf = size[:], ok = true}
	lin_put(&c, u64(len(raw)), 8)
	sha2.update(ctx, size[:])
	sha2.update(ctx, raw)
}

@(private)
prefix_suffix_projection :: proc(identity: ^Identity_Record, rows: []rs.Imported_Closure) -> [32]u8 {
	if len(rows) < 1 || len(rows) > rs.DERIVED_PREFIX_MAX {return {}}
	prior := rs.Ref{}
	if len(rows) > 1 {prior = rows[len(rows) - 2].output}
	return prefix_projection(identity, rows[len(rows) - 1:], prior)
}
