"""Fixed synthetic records for the independent final desktop image oracle."""

from dataclasses import replace
from hashlib import sha256
from struct import pack
import unittest

import offline_final_records as oracle


def sha(raw):
    return sha256(raw).digest()


def text(raw):
    return pack(">I", len(raw)) + raw


def measured(raw):
    return pack(">Q", len(raw)) + sha(raw)


# Source evidence and fake tool results for two separate attempts.
SAMPLES = (
    (b"3.12.5", None, False),
    (b"12.0.7-rc.3+fixture.009", (b"", b"org.fixture.ticket-v1"), True),
)
CASK = b'''cask "noko-app" do
  version "%s"
  sha256 "%s"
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
'''


class Fixture:
    def __init__(self, sample=0):
        self.version, attribute, hardened = SAMPLES[sample]
        self.asset = b"noko-app-%s-darwin-arm64.dmg" % self.version
        self.checksum_name = self.asset + b".sha256"
        self.cask_name = b"Casks/noko-app.rb"
        raw = b"fixture " + self.version + b"\0"
        app_zip = raw + b"ZIP: outer-signed app before app staple".ljust(64, b"\0")
        signed_dmg = raw + b"DMG: signed, contains app after app staple".ljust(64, b"\0")
        final_dmg = signed_dmg + b"\0embedded DMG ticket"
        plist = raw + b"unchanged plist"
        icon = raw + b"unchanged icon"
        ticket = raw + b"app ticket"
        storage = raw + b"signed storage helper"
        cli = raw + b"signed CLI helper"
        main = raw + b"main rewritten by outer signing"
        rows = [
            (b"", 1, 0, 0o755, None),
            (b"Contents", 1, 0, 0o755, None),
            (b"Contents/Info.plist", 3, 0, 0o644, plist),
            (b"Contents/MacOS", 1, 0, 0o755, None),
            (b"Contents/MacOS/noko", 2, 1, 0o755, cli),
            (b"Contents/MacOS/noko-app", 2, 0, 0o755, main),
            (b"Contents/MacOS/noko-storage", 2, 2, 0o755, storage),
            (b"Contents/Resources", 1, 0, 0o755, None),
            (b"Contents/Resources/NokoAppIcon.icns", 4, 0, 0o644, icon),
            (b"Contents/_CodeSignature", 1, 0, 0o755, None),
            (b"Contents/_CodeSignature/CodeResources", 5, 0, 0o644, raw + b"signed resources"),
        ]
        if attribute is None:
            rows.insert(2, (b"Contents/CodeResources", 6, 0, 0o644, ticket))
        attrs = {} if attribute is None else {attribute: ticket}

        def snapshot():
            return oracle.App({path: (mode, data) for path, _, _, mode, data in reversed(rows)}, dict(attrs))

        dest = oracle.Destination(0x11223344 + sample, 0x123456789abcdef + sample, b"private handoff A B")
        self.observed = oracle.Observations(plist, icon, app_zip, signed_dmg, snapshot(), snapshot(), dest, hardened)
        request = oracle.Request(
            sha(raw + b"immutable request"), bytes.fromhex("0102030405060708090a0b0c0d0e0f10"),
            bytes.fromhex("102030405060708090a0b0c0d0e0f010"), sha(raw + b"build record"),
            bytes.fromhex("2131435464758697a8b9bacbdcedfe0f"), sha(raw + b"bundle record"),
            sha(raw + b"Darwin stage tree"), sha(raw + b"host policy"),
            b"fedcba9876543210fedcba9876543210fedcba98", self.version, 0x0102030405060708 + sample,
        )
        policy = oracle.Policy(
            b"Developer ID Application: Offline Fixture (MOCK123456)", b"MOCK123456",
            sha(raw + b"leaf certificate"),
            (b"org.fixture.storage", b"org.fixture.cli", b"com.tacogips.noko.app",
             b"com.tacogips.noko.app", b"org.fixture.image"),
            tuple(sha(raw + b"empty plist for target " + bytes([target])) for target in range(5)),
            attribute,
        )
        app_id = bytes.fromhex("11112222333344445555666677778888")
        disk_id = bytes.fromhex("9999aaaabbbbccccddddeeeeffff0000")
        image_hex = sha(final_dmg).hex().encode("ascii")
        checksum = b"%s  %s\n" % (image_hex, self.asset)
        cask = CASK % (self.version, image_hex)

        # A fixture writer independent of the reader and its layout constants.
        self.fields = {
            "format": text(b"noko.desktop.image.v1"), "namespace": b"\x02",
            "request": request.request, "attempt": request.attempt,
            "build generation": request.build_generation, "build digest": request.build_digest,
            "bundle generation": request.bundle_generation, "bundle digest": request.bundle_digest,
            "stage tree": request.stage_tree, "policy": request.policy,
            "revision": text(request.revision), "version": text(self.version), "target": text(b"darwin-arm64"),
            "build number": pack(">Q", request.build_number), "image layout": b"\x01",
        }
        shape = {"app layout": b"\x01" if attribute is None else b"\x02",
                 "inventory count": pack(">I", len(rows))}
        for index, (path, kind, role, mode, data) in enumerate(rows):
            shape[f"member {index}"] = text(path) + pack(">BBH", kind, role, mode) + (
                bytes(40) if data is None else measured(data))
        if attribute is not None:
            shape["attribute path"] = text(attribute[0])
            shape["attribute name"] = text(attribute[1])
            shape["attribute"] = measured(ticket)
        app_subject = sha(text(b"noko.desktop.image.inventory.v1") + b"".join(shape.values()))
        self.fields.update(shape)
        for name, submission, data, kind in (("app", app_id, app_zip, 1), ("image", disk_id, signed_dmg, 2)):
            self.fields.update({
                f"{name} submission request": request.request,
                f"{name} submission attempt": request.attempt,
                f"{name} submission ID": submission, f"{name} submission kind": bytes([kind]),
                f"{name} submission input": measured(data), f"{name} submission accepted": b"\x01",
            })
        for target, subject in enumerate((sha(storage), sha(cli), sha(main), app_subject, sha(final_dmg))):
            self.fields.update({
                f"code {target} target": bytes([target]),
                f"code {target} signer": text(policy.signer), f"code {target} team": text(policy.team),
                f"code {target} identifier": text(policy.identifiers[target]),
                f"code {target} leaf": policy.leaf, f"code {target} entitlements": policy.entitlements[target],
                f"code {target} subject": subject,
                f"code {target} trust": b"\x01", f"code {target} effective": b"\x01",
                f"code {target} timestamp": b"\x01", f"code {target} hardened": bytes([target < 4 or hardened]),
            })
        self.fields.update({
            "app ticket": app_id + app_subject + b"\x01",
            "image ticket": disk_id + sha(final_dmg) + b"\x01",
            "app assessment": b"\x01" + app_subject + b"\x01",
            "image assessment": b"\x02" + sha(final_dmg) + b"\x01",
            "asset": text(self.asset), "image": measured(final_dmg), "sidecar digest": sha(checksum),
        })

        def measure(data):
            return oracle.Measurement(len(data), sha(data))

        manifest = b"".join(self.fields.values())
        self.approved = oracle.Approval(
            request, policy, oracle.Submission(app_id, measure(app_zip)), oracle.Submission(disk_id, measure(signed_dmg)),
            sha(manifest), sha(cask), measure(final_dmg), dest,
        )
        self.files = {self.asset: final_dmg, self.checksum_name: checksum,
                      b"image.record": manifest, self.cask_name: cask}

    def check(self, files=None, approved=None, observed=None):
        return oracle.verify_final_records(self.files if files is None else files,
                                           self.approved if approved is None else approved,
                                           self.observed if observed is None else observed)

    def check_record(self, **changes):
        # Refresh just the comparison pin so the mutated field reaches its own check.
        manifest = b"".join((self.fields | changes).values())
        return self.check(self.files | {b"image.record": manifest}, replace(self.approved, manifest=sha(manifest)))


class OfflineFinalRecordTests(unittest.TestCase):
    def test_exact_sets_in_both_app_ticket_layouts(self):
        for sample, (version, _, _) in enumerate(SAMPLES):
            with self.subTest(version=version):
                fixture = Fixture(sample)
                result = fixture.check()
                self.assertEqual(result.asset, fixture.asset)
                self.assertEqual(result.image, fixture.approved.image)
                self.assertEqual(result.url, b"https://github.com/tacogips/noko/releases/download/v"
                                 + version + b"/" + fixture.asset)
                self.assertEqual(result.binary, b"Noko.app/Contents/MacOS/noko")

    def test_requires_independent_exact_pins(self):
        fixture = Fixture()
        with self.assertRaisesRegex(oracle.RecordError, "^independent approval required$"):
            oracle.verify_final_records(fixture.files, None, fixture.observed)
        for name in ("manifest", "cask"):
            with self.subTest(name=name), self.assertRaisesRegex(oracle.RecordError, f"^approved {name} pin$"):
                fixture.check(approved=replace(fixture.approved, **{name: sha(b"unapproved bytes")}))

    def test_signed_disk_and_final_image_are_distinct_measurements(self):
        fixture = Fixture()
        final = fixture.files[fixture.asset]
        other = final[:-1] + bytes([final[-1] ^ 1])
        for wrong in (other, fixture.observed.signed_dmg):
            with self.subTest(wrong=wrong), self.assertRaisesRegex(oracle.RecordError, "^approved final image$"):
                fixture.check(fixture.files | {fixture.asset: wrong})
        for raw in (other, fixture.observed.signed_dmg):
            reason = "length" if len(raw) != len(final) else "digest"
            with self.subTest(reason=reason), self.assertRaisesRegex(oracle.RecordError, f"^final image {reason}$"):
                fixture.check_record(image=measured(raw))

    def test_submission_inputs_are_bound_to_kind_phase_and_retained_id(self):
        fixture = Fixture()
        original = fixture.fields
        controls = (
            ({"app submission input": original["image submission input"],
              "image submission input": original["app submission input"]}, "app submission input digest"),
            ({"image submission input": original["image"]}, "image submission input length"),
            ({"app submission kind": b"\x02"}, "app submission kind"),
            ({"image submission ID": original["app submission ID"]}, "image submission ID"),
            ({"image submission accepted": b"\x00"}, "image submission Accepted"),
            ({"app submission attempt": bytes(16)}, "app submission attempt"),
            ({"image submission request": sha(b"foreign request")}, "image submission request"),
        )
        for fields, reason in controls:
            with self.subTest(reason=reason), self.assertRaisesRegex(oracle.RecordError, f"^{reason}$"):
                fixture.check_record(**fields)
        app_zip, signed_dmg = fixture.observed.app_zip, fixture.observed.signed_dmg
        with self.assertRaisesRegex(oracle.RecordError, "^retained app ZIP$"):
            fixture.check(observed=replace(fixture.observed, app_zip=signed_dmg, signed_dmg=app_zip))
        with self.assertRaisesRegex(oracle.RecordError, "^retained signed DMG$"):
            fixture.check(observed=replace(fixture.observed, signed_dmg=fixture.files[fixture.asset]))
        with self.assertRaisesRegex(oracle.RecordError, "^distinct submission IDs$"):
            reused_id = replace(fixture.approved.image_submission, id=fixture.approved.app_submission.id)
            fixture.check(approved=replace(fixture.approved, image_submission=reused_id))
        with self.assertRaisesRegex(oracle.RecordError, "^distinct submission and final digests$"):
            reused_bytes = replace(fixture.approved.image_submission, input=fixture.approved.image)
            fixture.check(approved=replace(fixture.approved, image_submission=reused_bytes),
                          observed=replace(fixture.observed, signed_dmg=fixture.files[fixture.asset]))

    def test_closed_record_and_bounded_text(self):
        fixture = Fixture()
        record_cap = 256 * 1024
        controls = (
            ({"sidecar digest": b""}, "truncated sidecar digest"),
            ({"extra": b"\0"}, "trailing manifest bytes"),
            ({"extra": bytes(record_cap)}, "manifest size"),
            ({"version": pack(">I", 129) + fixture.version}, "version bound"),
            ({"inventory count": pack(">I", 0xffffffff)}, "inventory count"),
            ({"namespace": b"\x01"}, "fixture namespace"),
            ({"image layout": b"\x00"}, "embedded image ticket layout"),
            ({"code 4 hardened": b"\x02"}, "signature hardened"),
        )
        for fields, reason in controls:
            with self.subTest(reason=reason), self.assertRaisesRegex(oracle.RecordError, f"^{reason}$"):
                fixture.check_record(**fields)
        raw = fixture.files[b"image.record"]
        for end in range(len(raw)):
            with self.subTest(end=end), self.assertRaises(oracle.RecordError):
                fixture.check({**fixture.files, b"image.record": raw[:end]},
                              replace(fixture.approved, manifest=sha(raw[:end])))

    def test_provenance_and_exact_release_version(self):
        fixture = Fixture(1)
        for field, value in (
            ("request", sha(b"foreign request")), ("build generation", bytes(16)),
            ("build digest", sha(b"other build")), ("bundle generation", bytes(16)),
            ("bundle digest", sha(b"other bundle")), ("stage tree", sha(b"other tree")),
            ("policy", sha(b"other policy")), ("revision", text(b"0" * 40)),
            ("version", text(b"12.0.7")), ("target", text(b"darwin_arm64")),
            ("build number", pack(">Q", 1)),
        ):
            with self.subTest(field=field), self.assertRaisesRegex(oracle.RecordError, f"^{field}$"):
                fixture.check_record(**{field: value})
        for version in (b"1.0", b"2.1.0-rc.03", b"2.1.0+", b"2.1.0+abc+def", b"1234567890.1.1",
                        b"02.1.0", b"2.1.0\n"):
            with self.subTest(version=version), self.assertRaisesRegex(oracle.RecordError, "^approved version$"):
                fixture.check(approved=replace(fixture.approved, request=replace(fixture.approved.request, version=version)))

    def test_original_resources_frozen_app_and_ticket_layout(self):
        fixture = Fixture(1)
        obs = fixture.observed
        for field in ("original_plist", "original_icon"):
            reason = field.replace("_", " ")
            with self.subTest(field=field), self.assertRaisesRegex(oracle.RecordError, f"^{reason}$"):
                fixture.check(observed=replace(obs, **{field: b"different original"}))
        with self.assertRaisesRegex(oracle.RecordError, "^mounted app differs from frozen app$"):
            path = b"Contents/MacOS/noko-app"
            different = obs.mounted_app.nodes | {path: (0o755, b"pre-outer-signing main")}
            fixture.check(observed=replace(obs, mounted_app=replace(obs.mounted_app, nodes=different)))
        with self.assertRaisesRegex(oracle.RecordError, "^inventory digest$"):
            path = b"Contents/MacOS/noko-app"
            main = obs.frozen_app.nodes[path][1]
            changed = {path: (0o755, main[:-1] + b"!")}
            fixture.check(observed=replace(
                obs, frozen_app=replace(obs.frozen_app, nodes=obs.frozen_app.nodes | changed),
                mounted_app=replace(obs.mounted_app, nodes=obs.mounted_app.nodes | changed),
            ))
        with self.assertRaisesRegex(oracle.RecordError, "^mounted app differs from frozen app$"):
            changed = {fixture.approved.policy.ticket_attribute: b"wrong ticket"}
            fixture.check(observed=replace(obs, mounted_app=replace(obs.mounted_app, attributes=changed)))
        for fields, reason in (
            ({"attribute name": text(b"org.fixture.different")}, "ticket attribute name"),
            ({"member 1": fixture.fields["member 2"]}, "inventory path"),
            ({"member 1": text(b"Contents") + pack(">BBH", 1, 0, 0o700) + bytes(40)}, "inventory mode"),
        ):
            with self.subTest(reason=reason), self.assertRaisesRegex(oracle.RecordError, f"^{reason}$"):
                fixture.check_record(**fields)

    def test_signature_ticket_and_assessment_identities(self):
        fixture = Fixture()
        fields = fixture.fields
        for field, value, reason in (
            ("code 0 target", b"\x01", "signature target"),
            ("code 0 signer", text(b"Other Fixture"), "signature signer"),
            ("code 1 team", text(b"FAIL123456"), "signature team"),
            ("code 2 identifier", text(b"com.example.wrong"), "signature identifier"),
            ("code 3 leaf", sha(b"wrong certificate"), "signature leaf certificate"),
            ("code 0 trust", b"\x00", "signature Developer ID trust"),
            ("code 1 entitlements", sha(b"wrong entitlement digest"), "signature entitlement digest"),
            ("code 2 effective", b"\x00", "signature empty effective entitlements"),
            ("code 2 subject", sha(b"main before outer signing"), "signature subject"),
            ("code 3 timestamp", b"\x00", "signature timestamp"),
            ("code 3 hardened", b"\x00", "signature hardened"),
            ("app ticket", fields["image submission ID"] + fields["app ticket"][16:], "app ticket submission"),
            ("app ticket", fields["app ticket"][:-1] + b"\x00", "app ticket validation"),
            ("image ticket", fields["image ticket"][:16] + sha(fixture.observed.signed_dmg) + b"\x01",
             "image ticket subject"),
            ("app assessment", b"\x02" + fields["app assessment"][1:], "app assessment kind"),
            ("image assessment", fields["image assessment"][:-1] + b"\x00", "image assessment verdict"),
        ):
            with self.subTest(field=field), self.assertRaisesRegex(oracle.RecordError, f"^{reason}$"):
                fixture.check_record(**{field: value})

    def test_checksum_requires_final_digest_and_exact_framing(self):
        fixture = Fixture()
        checksum = fixture.files[fixture.checksum_name]
        with self.assertRaisesRegex(oracle.RecordError, "^sidecar digest$"):
            fixture.check_record(**{"sidecar digest": sha(checksum[:-1])})
        with self.assertRaisesRegex(oracle.RecordError, "^asset$"):
            fixture.check_record(asset=text(fixture.asset.replace(b"darwin-arm64", b"darwin_arm64")))
        for other in (sha(fixture.observed.signed_dmg).hex().encode() + checksum[64:],
                      checksum[:64].upper() + checksum[64:], checksum.replace(b"  ", b" ", 1),
                      checksum[:-1], checksum + b"\n", checksum.replace(fixture.asset, b"other.dmg")):
            with self.subTest(other=other), self.assertRaisesRegex(oracle.RecordError, "^exact checksum bytes$"):
                fixture.check(fixture.files | {fixture.checksum_name: other})

    def test_full_cask_text_url_and_cli_path(self):
        fixture = Fixture(1)
        cask = fixture.files[fixture.cask_name]
        for old, new in (
            (b"github.com/tacogips/noko", b"example.test/tacogips/noko"),
            (b"v#{version}/", b"#{version}/"), (b".dmg", b".tar.gz"),
            (fixture.version, b"12.0.7"), (b'arch arm: "arm64"', b'arch intel: "x86_64"'),
            (b":sonoma", b":ventura"), (b'app "Noko.app"', b'app "Other.app"'),
            (b"MacOS/noko", b"MacOS/noko-app"), (b"brew install tacogips/tap/noko", b"brew install noko-app"),
            (b" is a conflict.", b" is replaced."), (b"end\n", b"end"),
            (fixture.approved.image.digest.hex().encode(), sha(fixture.observed.signed_dmg).hex().encode()),
        ):
            other = cask.replace(old, new, 1)
            self.assertNotEqual(cask, other)
            with self.subTest(old=old), self.assertRaisesRegex(oracle.RecordError, "^exact cask bytes$"):
                fixture.check(fixture.files | {fixture.cask_name: other},
                              approved=replace(fixture.approved, cask=sha(other)))

    def test_exact_file_set_and_observed_destination_identity(self):
        fixture = Fixture()
        for missing in fixture.files:
            files = fixture.files.copy()
            del files[missing]
            with self.subTest(missing=missing), self.assertRaisesRegex(oracle.RecordError, "^handoff file set$"):
                fixture.check(files)
        with self.assertRaisesRegex(oracle.RecordError, "^handoff file set$"):
            fixture.check(fixture.files | {b"unexpected": b""})
        for field, value in (("device", 2), ("inode", 89), ("leaf", b"other handoff"), ("leaf", b"../other")):
            with self.subTest(field=field, value=value), self.assertRaisesRegex(oracle.RecordError, "^approved destination$"):
                fixture.check(observed=replace(fixture.observed, destination=replace(
                    fixture.observed.destination, **{field: value})))
