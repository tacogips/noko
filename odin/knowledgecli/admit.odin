package knowledgecli

import kn "../knowledge"

// Exact minimal operations of the one store call each verb makes. The frozen
// knowledge access rule requires Read before any note operation, so every
// existing-note verb carries Read; list and find scan with List only and
// create needs only Create.
required_ops :: proc(v: Verb) -> kn.Operations {
	switch v {
	case .List, .Find: return {.List}
	case .Create: return {.Create}
	case .Show, .Related: return {.Read}
	case .Export, .Read_Attachment: return {.Read, .Read_Content}
	case .Edit: return {.Read, .Edit}
	case .Attach: return {.Read, .Attach}
	case .Link: return {.Read, .Link}
	case .Delete: return {.Read, .Delete}
	}
	return {}
}

topic_equal :: proc(a, b: Maybe(string)) -> bool {
	ta, ha := a.?
	tb, hb := b.?
	return ha == hb && (!ha || ta == tb)
}

// Every field of the consent token equals the invocation. The peer appears
// for link and only for link.
@(private)
consent_matches :: proc(r: ^Request) -> bool {
	c := &r.confirm
	if c.verb != r.verb || c.id != u64(r.id) || c.library != r.library || c.notebook != r.notebook {return false}
	if !topic_equal(c.topic, r.topic) || c.version != r.version || c.revision != r.revision {return false}
	if r.verb == .Link {
		return c.has_peer && c.peer == u64(r.peer)
	}
	return !c.has_peer && c.peer == 0
}

@(private)
refuse :: proc(why: Why) -> Decision {
	return Decision{why = why}
}

// Pure decision. Input may be opened only when ok and the verb takes input,
// so a refusal of any kind forbids every transfer.
admit :: proc(r: Request, f: Facts) -> Decision {
	req := r
	d := Decision {
		ops = required_ops(req.verb),
	}
	if is_write(req.verb) {
		when MUTANT != "consent_skip" {
			if !consent_matches(&req) {return refuse(.Consent_Mismatch)}
		}
		when MUTANT != "stale_version_skip" {
			if f.version != req.version {return refuse(.Stale_Version)}
		}
	}
	switch req.verb {
	case .List, .Find:
	case .Create:
		if !f.id_available {return refuse(.ID_Unavailable)}
	case .Show, .Related:
		if !f.target.eligible {return refuse(.Not_Found)}
	case .Export, .Read_Attachment, .Edit, .Attach, .Delete, .Link:
		if !f.target.eligible {return refuse(.Not_Found)}
		when MUTANT != "stale_revision_skip" {
			if f.target.revision != req.revision {return refuse(.Stale_Revision)}
		}
		if req.verb == .Read_Attachment && !f.has_digest {return refuse(.Not_Found)}
		if req.verb == .Link {
			if req.id == req.peer {return refuse(.Self_Link)}
			when MUTANT != "peer_visible_skip" {
				if !f.peer.eligible {return refuse(.Not_Found)}
			}
			if f.peer.revision != req.peer_revision {return refuse(.Stale_Revision)}
		}
	}
	d.ok = true
	d.read_input = takes_input(req.verb)
	return d
}
