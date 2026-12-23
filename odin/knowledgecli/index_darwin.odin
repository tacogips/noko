#+build darwin
package knowledgecli

// The one search projection of the note store and its publication through the
// shared generation engine. Search is the only writer of the index.

import kn "../knowledge"
import engine "../searchindex/engine"
import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:sys/posix"

KEY_FORMAT :: "note:%020d" // the existing note document key
NOTES_SOURCE :: 1 // policy.Vector slot of the note store

Projection :: struct {
	allocator: mem.Allocator,
	docs:      [dynamic]engine.Doc, // key owned, title and body borrow the state
}

projection_release :: proc(p: ^Projection) {
	for d in p.docs {delete(d.key, p.allocator)}
	delete(p.docs)
	p^ = {}
}

// The complete live projection the grant may read, never a query-filtered one.
// Stored text is already redacted. The result borrows the state.
project_notes :: proc(s: ^kn.State, grant: kn.Grant, a: mem.Allocator) -> (p: Projection, ok: bool) {
	g := grant
	p = Projection{allocator = a, docs = make([dynamic]engine.Doc, a)}
	for &n in s.notes {
		if !kn.note_permits(&g, &n, .Read_Content) {continue}
		key := fmt.aprintf(KEY_FORMAT, u64(n.id), allocator = a)
		if _, err := append(&p.docs, engine.Doc{key, n.title, n.markdown}); err != nil || len(key) == 0 {
			if err != nil {delete(key, a)}
			projection_release(&p)
			return {}, false
		}
	}
	return p, true
}

@(private)
projection_image :: proc(docs: []engine.Doc) -> (out: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	for d in docs {
		fp := engine.fingerprint(d.title, d.body)
		sha2.update(&ctx, transmute([]u8)d.key)
		sha2.update(&ctx, fp[:])
	}
	sha2.final(&ctx, out[:])
	return
}

// Borrows identity and the projection for as long as the target is used.
index_target :: proc(s: ^kn.State, p: ^Projection, identity: string) -> engine.Target {
	t := engine.Target {
		identity      = identity,
		field_scalars = kn.MAX_MARKDOWN,
		docs          = p.docs[:],
		encode        = engine.encode_literal_limit,
	}
	t.vector.present[NOTES_SOURCE] = true
	t.vector.version[NOTES_SOURCE] = s.version
	t.vector.image[NOTES_SOURCE] = projection_image(p.docs[:])
	t.vector.principal = u64(posix.geteuid())
	return t
}

// Sync the published generation, building it only when none was ever published.
// Corruption, a binding mismatch and uncertainty are reported, never repaired.
refresh_index :: proc(dir: engine.Dir, t: ^engine.Target, hooks: ^engine.Hooks, a: mem.Allocator) -> (engine.Report, engine.Failure) {
	report, failure := engine.sync(dir, t, hooks, a)
	if failure == .Missing {return engine.rebuild(dir, t, hooks, a)}
	return report, failure
}
