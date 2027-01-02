package desktopimage

import dd "../desktopdelivery"

Manifest_Destination :: struct {
	parent: dd.Root_ID,
	leaf: string,
}

// The launcher authenticates and consumes a fresh grant before forwarding
// this binding. The candidate manifest never carries the binding itself.
Manifest_Handoff_Binding :: struct {
	request, manifest: dd.Digest,
	attempt: dd.ID,
	asset: string,
	image: Image_Measurement,
	destination: Manifest_Destination,
}

// Check an independent approval against the records and fresh observations
// of the actual private copy. The caller owns grant authentication, freshness,
// destination custody, exclusivity, and clean detach. On success it may
// continue with the transition's cask step using desktopdelivery.render_cask.
verify_release_handoff :: proc(
	record: []u8, pin: dd.Digest, authority: ^Manifest_Authority, stage: ^dd.Bundle,
	retained: Manifest_Submissions, fresh: ^Manifest_Observations, sidecar: []u8,
	approved: Manifest_Handoff_Binding, destination: Manifest_Destination,
) -> dd.Error {
	if authority == nil || fresh == nil do return .Invalid
	if destination.parent.device == 0 || destination.parent.inode == 0 ||
	   !manifest_destination_leaf(destination.leaf) {
		return .Authority
	}
	binding := Manifest_Handoff_Binding{
		authority.request.request, pin, authority.request.attempt,
		fresh.asset, fresh.image, destination,
	}
	if approved != binding do return .Authority
	return verify_release_manifest(record, pin, authority, stage, retained, fresh, sidecar)
}

@(private)
manifest_destination_leaf :: proc(leaf: string) -> bool {
	if len(leaf) == 0 || len(leaf) > 255 || leaf == "." || leaf == ".." do return false
	for c in transmute([]u8)leaf {
		if c == '/' || c == 0 do return false
	}
	return true
}
