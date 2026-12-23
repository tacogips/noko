package main

// Targeted mutants of the production decisions. The default build calls the
// policy unchanged. Each mutant must diverge on its named trace.

import wc ".."

MUTANT :: #config(WFC_MUTANT, "")

scope_decision :: proc(scope: wc.Scope, bound: bool) -> wc.Scope_Result {
	when MUTANT == "scope" {
		if scope == .User {return .Ok}
	}
	return wc.admit_scope(scope, bound)
}

permission :: proc(selected, head: wc.Evidence, target: wc.Target, overwrite: bool) -> wc.Decision {
	when MUTANT == "sequence" {
		observed := head
		observed.sequence = selected.sequence
		return wc.decide(selected, observed, target, overwrite)
	} else {
		return wc.decide(selected, head, target, overwrite)
	}
}

tree_matches :: proc(tree, expected: []wc.Entry) -> bool {
	when MUTANT == "extra" {
		// Looks only for the expected files and ignores unrelated ones.
		for want in expected {
			present := false
			for have in tree {
				if wc.same_tree([]wc.Entry{have}, []wc.Entry{want}) {present = true}
			}
			if !present {return false}
		}
		return true
	} else {
		return wc.same_tree(tree, expected)
	}
}

// The caller owns the result.
rename :: proc(source: []u8, source_id, result: string) -> ([]u8, bool) {
	when MUTANT == "nested" {
		if result == source_id {
			same, err := wc.render(source, source_id, result, context.allocator)
			return same, err == .None
		}
		return rename_every(source), true
	} else {
		out, err := wc.render(source, source_id, result, context.allocator)
		if err != .None {return nil, false}
		if !wc.rename_is_confined(source, out, source_id, result) {
			delete(out)
			return nil, false
		}
		return out, true
	}
}

publish_gate :: proc(g: wc.Gate) -> bool {
	when MUTANT == "race" {
		ignored := g
		ignored.leaf, ignored.inventory = true, true
		return wc.may_publish(ignored)
	} else {
		return wc.may_publish(g)
	}
}

recovery :: proc(published, committed, exchanged, leaf_is_new, displaced_is_old: bool) -> wc.Recovery {
	when MUTANT == "rollback" {
		return wc.recover(published, true, exchanged, leaf_is_new, displaced_is_old)
	} else {
		return wc.recover(published, committed, exchanged, leaf_is_new, displaced_is_old)
	}
}
