package imagenative

import dd "../../desktopdelivery"

// Independent host observations associate the backing image, whole disk,
// mounted filesystem device and mounted root with the original mountpoint.
// Strings borrow the immutable invocation and host observation storage.
Attachment :: struct {
	attempt, invocation: dd.ID,
	request_digest: dd.Digest,
	scope: Tool_Scope,
	image: Named_Pin,
	mountpoint, device, volume_device: string,
	mountpoint_id, device_id, volume_device_id, mounted_root: dd.Root_ID,
}

Mount_Observation :: struct {
	image: Named_Pin,
	mountpoint, device, volume_device: string,
	mountpoint_id, device_id, volume_device_id, mounted_root: dd.Root_ID,
	mounted, read_only, unique_filesystem: bool,
}

Mounted_App_Observation :: struct {
	mount: Mount_Observation,
	// Independently walked and verified on mount.mounted_root.
	only_noko_app, strict_code, resource_seal, empty_entitlements, ticket, assessed: bool,
	inventory: dd.Digest,
}

Verified_Mount :: struct {
	attachment: Attachment,
	inventory: dd.Digest,
}

Detach_Observation :: struct {
	attachment: Attachment,
	mountpoint_id: dd.Root_ID,
	unmounted, device_detached: bool,
}

@(private)
attachment_for :: proc(attachment: Attachment, authority: Tool_Authority) -> bool {
	disk, part, ok := parse_disk_device(attachment.device)
	volume_disk, _, volume_ok := parse_disk_device(attachment.volume_device)
	return attachment.attempt == authority.attempt && attachment.invocation != (dd.ID{}) &&
		attachment.request_digest == authority.request_digest && attachment.scope == authority.scope &&
		named_pin_valid(attachment.image) && tool_path_valid(attachment.mountpoint) &&
		root_pin_valid(attachment.mountpoint_id) && root_pin_valid(attachment.mounted_root) &&
		attachment.mountpoint_id != attachment.mounted_root && root_pin_valid(attachment.device_id) &&
		root_pin_valid(attachment.volume_device_id) && ok && volume_ok && part == 0 && disk == volume_disk &&
		((attachment.device == attachment.volume_device) == (attachment.device_id == attachment.volume_device_id))
}

@(private)
mount_current :: proc(mount: Attachment, observed: Mount_Observation) -> bool {
	return observed.mounted && observed.read_only && observed.unique_filesystem &&
		observed.image == mount.image && observed.mountpoint == mount.mountpoint &&
		observed.mountpoint_id == mount.mountpoint_id && observed.device == mount.device &&
		observed.device_id == mount.device_id && observed.volume_device == mount.volume_device &&
		observed.volume_device_id == mount.volume_device_id && observed.mounted_root == mount.mounted_root
}

// The producer and both verifier passes call this after doing the actual
// mounted walk and checks. Attachment and clean child exit are insufficient.
verify_mounted_app :: proc(mount: Attachment, authority: Tool_Authority, frozen_inventory: dd.Digest,
                           observed: Mounted_App_Observation) -> (Verified_Mount, Tool_Error) {
	if !attachment_for(mount, authority) || !mount_current(mount, observed.mount) ||
	   frozen_inventory == (dd.Digest{}) || observed.inventory != frozen_inventory ||
	   !observed.only_noko_app || !observed.strict_code || !observed.resource_seal ||
	   !observed.empty_entitlements || !observed.ticket || !observed.assessed {
		return {}, .Identity
	}
	return {mount, observed.inventory}, .None
}
