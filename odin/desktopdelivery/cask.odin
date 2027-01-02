package desktopdelivery

import "../packaging"
import "core:mem"
import "core:strings"

@(private)
valid_dry_version_identifiers :: proc(text: string, prerelease: bool) -> bool {
	start := 0
	numeric := true
	for i in 0 ..= len(text) {
		if i == len(text) || text[i] == '.' {
			if i == start || (prerelease && numeric && i - start > 1 && text[start] == '0') {
				return false
			}
			start = i + 1
			numeric = true
			continue
		}
		c := text[i]
		if !signing_alnum(c) && c != '-' {return false}
		if c < '0' || c > '9' {numeric = false}
	}
	return true
}

@(private)
valid_dry_desktop_version :: proc(text: string) -> bool {
	if len(text) == 0 || len(text) > MAX_VERSION_BYTES {return false}
	core := text
	if plus := strings.index_byte(core, '+'); plus >= 0 {
		if !valid_dry_version_identifiers(core[plus + 1:], false) {return false}
		core = core[:plus]
	}
	if dash := strings.index_byte(core, '-'); dash >= 0 {
		if !valid_dry_version_identifiers(core[dash + 1:], true) {return false}
		core = core[:dash]
	}
	return packaging.valid_version(core)
}

@(private)
valid_legacy_cask_version :: proc(text: string) -> bool {
	if valid_dry_desktop_version(text) {return true}
	// The historical renderer was exercised with a two-component version.
	buf: [9 + 1 + 9 + len(".0")]u8
	if len(text) > len(buf) - len(".0") {return false}
	dot := strings.index_byte(text, '.')
	if dot < 0 || strings.index_byte(text[dot + 1:], '.') >= 0 {return false}
	n := copy(buf[:], text)
	n += copy(buf[n:], ".0")
	return packaging.valid_version(string(buf[:n]))
}

// The caller supplies an arena. A finalized DMG digest must come from an
// independent hash of the final stapled bytes. A dry Plan contains no such hash.
render_cask :: proc(kind: Cask_Kind, artifact: Artifact, allocator: mem.Allocator) -> (string, Error) {
	if kind != .Legacy_Tar && kind != .Planned_DMG {return "", .Invalid}
	valid := valid_legacy_cask_version(artifact.version) if kind == .Legacy_Tar else
	         valid_dry_desktop_version(artifact.version)
	if !valid {return "", .Version}

	hex := "0123456789abcdef"
	digest: [64]u8
	for b, i in artifact.digest {
		digest[2 * i] = hex[b >> 4]
		digest[2 * i + 1] = hex[b & 15]
	}

	text: string
	err: mem.Allocator_Error
	if kind == .Legacy_Tar {
		text, err = strings.concatenate({
			"cask \"noko-app\" do\n  version \"", artifact.version, "\"\n  sha256 \"",
			string(digest[:]), "\"\n  arch arm: \"arm64\"\n",
			"  url \"https://github.com/tacogips/noko/releases/download/v#{version}/noko-app-#{version}-darwin-#{arch}.tar.gz\"\n",
			"  name \"Noko\"\n  desc \"Native GPUI desktop application for noko\"\n  app \"Noko.app\"\nend\n",
		}, allocator)
	} else {
		if artifact.finalized && artifact.digest == (Digest{}) {return "", .Pin}
		if !artifact.finalized && artifact.digest != (Digest{}) {return "", .Invalid}
		prefix, suffix := "", ""
		checksum := string(digest[:])
		if !artifact.finalized {
			prefix = "=begin\nDry preview. Final DMG checksum and approval pending.\n"
			suffix = "=end\n"
			checksum = "<final-dmg-sha256>"
		}
		text, err = strings.concatenate({
			prefix, "cask \"noko-app\" do\n  version \"", artifact.version, "\"\n  sha256 \"",
			checksum, "\"\n  arch arm: \"arm64\"\n",
			"  url \"https://github.com/tacogips/noko/releases/download/v#{version}/noko-app-#{version}-darwin-#{arch}.dmg\"\n",
			"  name \"Noko\"\n  desc \"Native macOS desktop application for Noko\"\n",
			"  depends_on arch: :arm64\n  depends_on macos: :sonoma\n",
			"  app \"Noko.app\"\n  binary \"#{appdir}/Noko.app/Contents/MacOS/noko\"\n",
			"  caveats <<~EOS\n",
			"    An existing noko command at the Homebrew link destination is a conflict.\n",
			"    For the command-line tool alone, use brew install tacogips/tap/noko.\n",
			"  EOS\nend\n", suffix,
		}, allocator)
	}
	if err != nil {return "", .Allocation}
	return text, .None
}
