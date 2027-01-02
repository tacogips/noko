#+test
package desktopdelivery

import "core:mem"
import "core:strings"
import "core:testing"

@(test)
legacy_cask_matches_the_historical_renderer :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	digest: Digest
	for &b in digest {b = 0xaa}
	text, err := render_cask(.Legacy_Tar, {version = "1.0", digest = digest}, mem.dynamic_arena_allocator(&arena))
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, text, `cask "noko-app" do
  version "1.0"
  sha256 "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  arch arm: "arm64"
  url "https://github.com/tacogips/noko/releases/download/v#{version}/noko-app-#{version}-darwin-#{arch}.tar.gz"
  name "Noko"
  desc "Native GPUI desktop application for noko"
  app "Noko.app"
end
`)
}

@(test)
planned_dmg_preview_cannot_install_without_final_bytes :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	artifact := Artifact{version = "2.0.0-rc.1"}
	preview, err := render_cask(.Planned_DMG, artifact, a)
	testing.expect_value(t, err, Error.None)
	testing.expect(t, strings.has_prefix(preview, "=begin\n") && strings.has_suffix(preview, "\n=end\n"))
	testing.expect(t, strings.contains(preview, "sha256 \"<final-dmg-sha256>\""))
	artifact.digest[0] = 0xab
	unverified, unverified_err := render_cask(.Planned_DMG, artifact, a)
	testing.expect_value(t, unverified_err, Error.Invalid)
	testing.expect_value(t, unverified, "")

	artifact.finalized = true
	final, final_err := render_cask(.Planned_DMG, artifact, a)
	testing.expect_value(t, final_err, Error.None)
	testing.expect_value(t, final, `cask "noko-app" do
  version "2.0.0-rc.1"
  sha256 "ab00000000000000000000000000000000000000000000000000000000000000"
  arch arm: "arm64"
  url "https://github.com/tacogips/noko/releases/download/v#{version}/noko-app-#{version}-darwin-#{arch}.dmg"
  name "Noko"
  desc "Native macOS desktop application for Noko"
  depends_on arch: :arm64
  depends_on macos: :sonoma
  app "Noko.app"
  binary "#{appdir}/Noko.app/Contents/MacOS/noko"
  caveats <<~EOS
    An existing noko command at the Homebrew link destination is a conflict.
    For the command-line tool alone, use brew install tacogips/tap/noko.
  EOS
end
`)
	artifact.digest = {}
	missing, missing_err := render_cask(.Planned_DMG, artifact, a)
	testing.expect_value(t, missing_err, Error.Pin)
	testing.expect_value(t, missing, "")
}
