# Noko Apple helper

The standalone Apple effects commands use a headless macOS bundle. Build on
macOS with the local Swift toolchain. The signing identity must already be
provisioned, and the host and helper must have the same Apple signing team.
Use a directory that is writable only by its owner, with no symlinks between
it and the helper executable.

With the finished `noko` binary in that directory, sign the host and stage the
helper beside it.

```sh
codesign --force --sign "$identity" --identifier com.tacogips.noko --options runtime "$bin_dir/noko"
sh odin/connectors/applehelper/stage.sh "$bin_dir" "$identity"
```

The staging script creates `NokoAppleNotifier.app` and seals its resources. It
prints the helper CDHash. Set `helper_cdhash` in the owner's effects policy to
that lowercase hash and advance the policy generation when replacing the
bundle. On a universal installation provision the CDHash for the architecture
selected by the host. Provision system Automation, Accessibility or notification
access separately where your macOS installation supports it.

The host validates the bundle and the suspended child. The helper checks the
signed parent before reading its private pipes. A normal build requires an Apple
signing chain. The test target compiles a separate endpoint with an exact
fixture parent pin and ad-hoc signatures. It exercises the protocol and signed
bundle checks with synthetic state.
