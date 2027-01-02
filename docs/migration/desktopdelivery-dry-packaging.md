# Offline desktop packaging plans

The maintainer command's packaging syntax is
`noko-desktop-delivery package --bundle PIN --dry-run --signing FILE`.
Use the pin from an independently inspected staging generation. The trusted
offline launcher supplies the private workspace. The signing file is a single
workspace leaf of up to 255 ASCII bytes. Its first character is alphanumeric.
The remaining characters may also include periods, underscores and hyphens.
The flag is optional when `NOKO_PACKAGING_DRY_RUN=1` is set. Every other
explicit value, including an empty value, is a usage error even with the flag.
The command's sole `--help` can show this syntax before opening the workspace.

The file accepts a flat subset of TOML with bare keys, single-line quoted
values without escapes, and comments. The size limit is 256 KiB. A bundle
stays unprovisioned with this configuration.

```toml
mode = "unprovisioned"
```

To preview the Developer ID requirements with a fixture origin, use synthetic
references and an explicit team and app association.

```toml
mode = "developer-id-plan"
identity_ref = "fixture-identity"
team_id = "TESTTEAM01"
bundle_id = "com.tacogips.noko.app"
notary_profile = "fixture-notary"
origin = "https://login.example.test"
application_id = "TESTTEAM01.com.tacogips.noko.app"
```

To preview the same signing sequence without associated domains, replace the
`origin` and `application_id` lines with `domains = "none"`. Configured origins
must be canonical HTTPS origins with a dotted DNS host and no explicit port.
The example produces one planned entitlement entry,
`webcredentials:login.example.test`. References are redacted in action
vectors. The vectors describe outstanding requirements, including acceptance
of two separate notarization submissions. Passkeys remain unavailable in
both plan modes. Future provisioning requires the matching team and bundle
association in the profile and site's Web Credentials apps list, as well as
the running application's native capability check.

The DMG cask preview is Ruby comment text. It shows the arm64 Sonoma bundle
and the CLI link with a placeholder for the final checksum. A finalized
rendering requires the independently supplied digest of the final stapled
DMG. Resolve an existing `noko` link conflict before any future installation.
CLI-only users can use `brew install tacogips/tap/noko`. The historical tar
cask is available for compatibility comparison, with its own archive URL and
digest.

## Command integration

Use `PACKAGE_HELP` when composing the maintainer command's help. Supply
`package_dry_run` with the flag and either the exact environment value or
`nil` for absence. Check it and `validate_package_request` before opening
descriptors. On a valid package request, read the signing leaf through the
pinned workspace with a 256 KiB bound, independently inspect the bundle, and
pass the observed generation and digest alongside the resulting bundle to
`plan_package`. Map its typed error to a sanitized diagnostic. For each
action, report the typed tool, redacted argument vector and applicable
`action_requirement` as pending in command output. For a DMG preview, call
`render_cask(.Planned_DMG, ...)` with the inspected version and a zero digest,
leaving `finalized` false. The plan and rendered text live in the caller's
operation arena. `plan` consumes an already inspected bundle directly, and
`compare_domains` consumes a separately decoded entitlement view.

The native tests in `odin/desktopdelivery` and the external consumer in
`tests/desktop_delivery/dry` use only synthetic inputs. They cover both casks,
the pinned package call, the ordered action vectors, independent plist
decoding, exact capability matches, refusals and allocator failures.
