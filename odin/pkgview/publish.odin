// The pure commit decision of pack, registry add and registry index. The same
// order is proved in proofs/Publish.lean and modeled in publish.qnt.
package pkgview

Write_Kind :: enum u8 {
	Pack,
	Add,
	Index_Default,
	Index_File,
}

Publish_Outcome :: enum u8 {
	Refused,
	Checked,
	Unchanged,
	Committed,
}

// Order is the detection order.
Publish_Reason :: enum u8 {
	None,
	Cancelled,
	Invalid,
	Stale_Inputs,
	Stale_Destination,
	Stale_Index,
	Exists,
	Not_Staged,
	Not_Flushed,
}

Publication :: struct {
	kind:                             Write_Kind,
	check, valid, cancelled:          bool,
	overwrite, staged, flushed:       bool,
	identical:                        bool, // destination bytes equal the new bytes
	captured, current:                string, // generation of the input evidence
	expected_destination, destination: string, // "" when absent
}

// Only Committed may replace the previously accepted destination.
decide_publish :: proc(p: Publication) -> (Publish_Outcome, Publish_Reason) {
	index := p.kind == .Index_Default || p.kind == .Index_File
	if p.cancelled {return .Refused, .Cancelled}
	if !p.valid {return .Refused, .Invalid}
	if p.captured != p.current {return .Refused, .Stale_Inputs}
	if p.expected_destination != p.destination {return .Refused, .Stale_Destination}
	if p.check {
		if index && !p.identical {return .Refused, .Stale_Index}
		return .Checked, .None
	}
	if p.kind == .Index_Default && p.identical {return .Unchanged, .None}
	if p.kind == .Pack && p.destination != "" && !p.overwrite {return .Refused, .Exists}
	if !p.staged {return .Refused, .Not_Staged}
	if !p.flushed {return .Refused, .Not_Flushed}
	return .Committed, .None
}
