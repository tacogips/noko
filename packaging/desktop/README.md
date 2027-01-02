# Noko desktop resources

The desktop bundle holds `Info.plist`, the three executables in
`Contents/MacOS` and `Contents/Resources/NokoAppIcon.icns`. The CLI, desktop
app and storage worker travel together. Keep the build and bundle records
outside `Noko.app`.

The fixed Noko metadata and deterministic plist writer are in
[`odin/desktopdelivery/bundle.odin`](../../odin/desktopdelivery/bundle.odin).
The bundle ID is `com.tacogips.noko.app` and the deployment minimum is macOS
14.0. A desktop version such as `1.2.3-beta.1+fixture` retains its full value
in the delivery record. Finder receives `1.2.3` as its short version and the
separately supplied positive build number as its bundle version. TCC usage
descriptions explain the requested actions. The staged bundle is unprovisioned.

Staging requires an independently reviewed `NokoAppIcon.icns` and its expected
SHA-256. The core accepts modern ICNS with eight-bit, non-interlaced RGB or RGBA
PNG representations, including a 512-pixel `ic09` and a Retina 1024-pixel
`ic10`. Keep color metadata to the standard `sRGB`, `gAMA`, `cHRM` and
`pHYs` chunks. The core verifies container lengths, PNG checksums, zlib
decoding, dimensions and scanline filter bytes. The icon size limit is 16 MiB.
Keep the approved asset and its independently recorded digest in the
launcher's reviewed inputs. This checkout has no approved production icon.
The generated test fixture is for content validation only.

The [delivery design](../../docs/migration/desktopdelivery.md) describes the
offline command, its launcher and the operator's preview and apply flow.
