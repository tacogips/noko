package desktopimage

import dd "../desktopdelivery"

@(private)
manifest_asset_matches :: proc(asset, version: string) -> bool {
	prefix :: "noko-app-"
	suffix :: "-darwin-arm64.dmg"
	at := len(prefix) + len(version)
	return len(asset) == at + len(suffix) && asset[:len(prefix)] == prefix &&
	       asset[len(prefix):at] == version && asset[at:] == suffix
}

// Fixed storage for lowercase hex, two spaces, the exact DMG leaf and LF.
// Keep the value alive when borrowing bytes[:size].
Image_Checksum :: struct {
	bytes: [64 + 2 + IMAGE_ASSET_MAX_BYTES + 1]u8,
	size: int,
}

// Returns the exact checksum sidecar for a final image measurement and version.
image_checksum :: proc(version, asset: string, image: Image_Measurement) -> (Image_Checksum, dd.Error) {
	if _, err := dd.short_version(version); err != .None do return {}, err
	if !manifest_asset_matches(asset, version) || !manifest_measurement_valid(image) do return {}, .Image
	return manifest_checksum(asset, image.digest), .None
}

@(private)
manifest_checksum :: proc(asset: string, digest: dd.Digest) -> Image_Checksum {
	hex := "0123456789abcdef"
	out: Image_Checksum
	for b, i in digest {
		out.bytes[2*i], out.bytes[2*i+1] = hex[b >> 4], hex[b & 15]
	}
	out.bytes[64], out.bytes[65] = ' ', ' '
	out.size = 66 + copy(out.bytes[66:], asset) + 1
	out.bytes[out.size-1] = '\n'
	return out
}
