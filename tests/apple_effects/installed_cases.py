"""Offline CLI acceptance from a companion installed by stage.sh."""
import argparse
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import signal

from check import (Case, HELPER_ID, TEL, absolute_private, build, cross_consent,
                   data, grant, identity_cases, loss_cases, notification_cases, refused, require)
from install_cases import APP, EXE, Stage, absent, snapshot

READ = grant("notifications_read")


def fixture_pin(image, log_dir, identifier=HELPER_ID):
    # Independently inspect the real seal and selected slice, without the
    # staging double or an Apple trust requirement on the ad-hoc fixture.
    build(["/usr/bin/codesign", "--verify", "--strict", "--all-architectures",
           "--test-requirement", f'=identifier "{identifier}"', image], log_dir)
    output = build(["/usr/bin/codesign", "--display", "--verbose=4", "--arch",
                    os.uname().machine, image], log_dir)
    hashes = re.findall(r"^CDHash=([0-9a-f]{40})$", output, flags=re.M)
    require(len(hashes) == 1 and re.search(r"^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*\badhoc\b", output, re.M)
            and "TeamIdentifier=not set" in output, "expected an ad-hoc fixture and one selected-slice CDHash")
    return hashes[0]


def stage_fixture(folder, source_host, source_bundle, pin):
    stage = Stage(folder, source_bundle, faults=True)
    host = stage.bin / "noko"
    shutil.copy2(source_host, host)
    (stage.bin / "noko-storage").write_bytes(b"offline storage sibling\n")
    return stage, host, pin


def verify_install(deployment, retained=()):
    stage, host, pin = deployment
    immutable = [host, stage.bin / "noko-storage", stage.fixture, stage.home, stage.tmp]
    before = [snapshot(path) for path in immutable]
    stage.success(pin=pin, retained=retained)
    observed = [json.loads(line) for line in (stage.root / "strict.jsonl").read_text().splitlines()]
    require(observed == [str(host), str(stage.workspace() / APP), str(host),
                         str(stage.workspace() / APP), str(stage.final)],
            "real strict verification did not cover both handoff inspections and the published seal")
    require(fixture_pin(stage.final, stage.root) == pin, "installer acknowledgement differed from real pin")
    require([snapshot(path) for path in immutable] == before, "staging changed an input or operator state")
    return host, pin


def persisted(c):
    return ((c.fixture / "state.json").read_bytes(), (c.fixture / "key.opens").read_bytes(),
            snapshot(c.exports), (c.private / "attachment.key").read_bytes())


def delivered(c, ids):
    require([row["id"] for row in data(c.run("notifications", "list"))] == ids, "wrong owned deliveries")


def read_only_cases(c):
    c.policy([READ])
    original = persisted(c)
    delivered(c, ["a", "b"])
    require(data(c.run("notifications", "settings")) == {"authorization": "authorized"},
            "wrong authorized settings")
    refused(c.run("notifications", "dismiss", "--id", "a"), "PERMISSION_DENIED", 4, "not_dispatched")
    require(persisted(c) == original, "read scope or refused dismissal changed persisted state")
    require([line for line in c.events() if not line.startswith("launch ")] ==
            ["notifications read", "settings read"], "unexpected native activity under read consent")

    c.state["authorization"] = 1
    c.save_state()
    original = persisted(c)
    require(data(c.run("notifications", "settings")) == {"authorization": "denied"},
            "system denial was not returned by settings")
    refused(c.run("notifications", "list"), "PERMISSION_DENIED", 4)
    require(persisted(c) == original and c.events().count("dismiss attempt") == 0,
            "system denial changed persisted state")


def audio_cases(c):
    pcm = bytes.fromhex("0000 0180 ff7f")
    original = persisted(c)
    for only in (READ, grant("continuity_call", uri=TEL)):
        c.policy([only], phone=True)
        refused(c.run("phone", "audio", "--device", "Loopback", pcm=pcm),
                "PERMISSION_DENIED", 4, "not_dispatched")
        require(not c.events() and absent(c.fixture / "pcm.bin"), "unrelated consent reached audio")

    c.policy([grant("phone_audio", device="Loopback", uid="fixture-device")], phone=True)
    reply = c.run("phone", "audio", "--device", "Loopback", pcm=pcm)
    require(data(reply) == {"uid": "fixture-device", "frames": 3}, "wrong audio UID or frame count")
    require((c.fixture / "pcm.bin").read_bytes() == pcm
            and (c.fixture / "uid").read_text() == "fixture-device", "wrong PCM or routed device")
    events = [line for line in c.events() if not line.startswith("launch ")]
    require(events.count("audio start") == events.count("audio teardown") == 1
            and events.index("audio start") < events.index("audio teardown")
            and not any(line.startswith(("call ", "end ")) for line in events),
            "audio did not start and drain once without call or end")
    require(persisted(c) == original, "audio modified unrelated persisted state")


def rollback_cases(c, old, old_pin, new, new_pin):
    require(old_pin != new_pin, "upgrade did not change the selected-slice pin")
    grants = [READ, grant("notes_attachments", note_id=c.note)]
    c.policy(grants, generation=1)
    delivered(c, ["a", "b"])
    original = persisted(c)
    events = c.events()

    def unavailable(host, *, attachments_granted=True):
        refused(c.run("notifications", "list", host=host), "APP_UNAVAILABLE", 5)
        # A removed grant must fail before helper selection. Generations one
        # and two exercise the stale helper with a valid attachment grant.
        attachment = c.run("notes", "attachments", "--id", c.note, host=host)
        if attachments_granted:
            refused(attachment, "APP_UNAVAILABLE", 5)
        else:
            refused(attachment, "PERMISSION_DENIED", 4)
        require(c.events() == events and persisted(c) == original,
                "rejected helper reached fixture state or opened the attachment key")

    # Generation 1 still pins the old deployment, although the new helper is
    # otherwise valid and its only difference is a separately sealed resource.
    unavailable(new)
    c.hash = new_pin
    c.policy(grants, generation=2)
    unavailable(old)

    # The executable discovery slot cannot dispatch a shell script or fall
    # back to another executable when the selected bundle can't be verified.
    bundle = new.parent / APP
    saved = new.parent / "saved-fixture.app"
    canary = c.scratch / "interpreter-ran"
    bundle.rename(saved)
    try:
        fallback = new.parent / "NokoAppleNotifier"
        shutil.copy2(saved / EXE, fallback)
        try:
            unavailable(new)
            script = bundle / EXE
            script.parent.mkdir(parents=True)
            script.write_text(f"#!/bin/sh\n: > {shlex.quote(str(canary))}\n")
            script.chmod(0o700)
            unavailable(new)
            require(absent(canary), "interpreter fallback ran the discovery-slot script")
        finally:
            fallback.unlink()
            if bundle.exists():
                shutil.rmtree(bundle)
    finally:
        saved.rename(bundle)

    c.host = new
    delivered(c, ["a", "b"])
    events = c.events()
    c.hash = old_pin
    c.policy([READ], generation=3)
    unavailable(new, attachments_granted=False)
    c.host = old
    refused(c.run("notes", "attachments", "--id", c.note), "PERMISSION_DENIED", 4)
    require(c.events() == events and persisted(c) == original, "rollback restored a revoked attachment grant")
    delivered(c, ["a", "b"])
    refused(c.run("notifications", "dismiss", "--id", "a"), "PERMISSION_DENIED", 4, "not_dispatched")
    reopened = json.loads((c.private / "effects.json").read_bytes())
    require(reopened["generation"] == 3 and reopened["helper_cdhash"] == old_pin and reopened["grants"] == [READ]
            and persisted(c) == original, "rollback reused stale authority or changed state")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--fixture-bin", type=Path, required=True,
                        help="fixture-bin generated by tests/apple_effects/check.py in this private run")
    parser.add_argument("--shipped", type=Path, required=True, help="ordinary CLI supplied by the coordinator")
    options = parser.parse_args()
    require(options.fixture_bin.is_absolute() and options.shipped.is_absolute(),
            "pass absolute paths to coordinator-owned fixture and ordinary binaries")
    os.umask(0o022)
    root = absolute_private(options.directory)
    fixture_host = options.fixture_bin / "noko"
    fixture_bundle = options.fixture_bin / APP
    fixture_pin(fixture_host, root, "com.tacogips.noko")
    old_pin = fixture_pin(fixture_bundle, root)
    old_deployment = stage_fixture(root / "previous", fixture_host, fixture_bundle, old_pin)
    old, old_pin = verify_install(old_deployment)
    prior = snapshot(old.parent)

    update = absolute_private(root / "upgrade-input") / APP
    shutil.copytree(fixture_bundle, update)
    (update / "Contents/Resources/fixture.txt").write_text("independently sealed upgrade resource\n")
    build(["/usr/bin/codesign", "--force", "--sign", "-", "--identifier", HELPER_ID, update], root)
    new_pin = fixture_pin(update, root)
    new_deployment = stage_fixture(root / "upgrade", fixture_host, update, new_pin)
    upgrade = new_deployment[0]
    active = Case(root / "active-during-failed-upgrade", old, old_pin)
    active.policy([READ])
    active_policy = snapshot(active.private)

    def before_publication():
        require(absent(upgrade.final), "strict verification saw an early final bundle")
        require(fixture_pin(upgrade.workspace() / APP, root) == new_pin, "failed upgrade did not stage a sealed fixture")
        delivered(active, ["a", "b"])
        require(snapshot(old.parent) == prior and snapshot(active.private) == active_policy,
                "in-flight upgrade changed the previous deployment or its policy")

    upgrade.attempt("failed upgrade verification", mode="verify", status=1,
                    diagnostic="strict signature verification failed",
                    point="signed-before-strict-failure", at_barrier=before_publication)
    require(absent(upgrade.final) and not upgrade.stage_names(), "failed upgrade left a public or partial bundle")
    delivered(active, ["a", "b"])
    upgrade.attempt("interrupted sealed upgrade", mode="before", status=-signal.SIGKILL,
                    point="before-exclusive-rename", at_barrier=before_publication, stop=signal.SIGKILL)
    require(absent(upgrade.final), "pre-publication interruption exposed the new companion")
    abandoned = {name: snapshot(upgrade.bin / name) for name in upgrade.stage_names()}
    require(len(abandoned) == 1, "pre-publication interruption lost owned scratch evidence")
    new, new_pin = verify_install(new_deployment, retained=abandoned)
    require(all(snapshot(upgrade.bin / name) == image for name, image in abandoned.items()),
            "retry changed abandoned scratch")
    require(snapshot(old.parent) == prior and snapshot(active.private) == active_policy,
            "retry changed the previous deployment or its policy")
    print("PASS sealed fixture installation and previous deployment reopen", flush=True)

    lost, recovered_host, _ = stage_fixture(root / "lost-acknowledgement", fixture_host, update, new_pin)

    def after_publication():
        require(fixture_pin(lost.final, root) == new_pin, "post-rename seal or pin changed")
        delivered(active, ["a", "b"])

    lost.attempt("publication without acknowledgement", mode="after", status=-signal.SIGKILL,
                 point="after-exclusive-rename", at_barrier=after_publication, stop=signal.SIGKILL)
    after_publication()
    retained = snapshot(lost.bin)
    lost.attempt("refuse post-publication retry", status=1, diagnostic="destination already exists")
    require(not lost.calls() and snapshot(lost.bin) == retained, "retry changed the recovered deployment")
    recovered = Case(root / "recovered", recovered_host, new_pin)
    recovered.policy([READ], generation=2)
    delivered(recovered, ["a", "b"])
    require(snapshot(old.parent) == prior and snapshot(active.private) == active_policy,
            "lost acknowledgement changed the active deployment or policy")
    print("PASS sealed post-publication interruption and independent recovery", flush=True)

    def installed_case(name):
        return Case(root / name, new, new_pin)

    read_only_cases(installed_case("read-only"))
    notification = installed_case("notifications")
    notification_cases(notification)
    require(notification.events().count("settings read") == 2 and notification.events().count("dismiss attempt") == 1,
            "installed notifications did not independently observe both settings and one named dismissal")
    print("PASS installed notification reads, refusal and named dismissal", flush=True)

    audio_cases(installed_case("audio"))
    cross_consent(installed_case("cross-consent"))
    loss_cases(installed_case("loss"))
    print("PASS installed audio, cross-consent and effect loss", flush=True)

    shipped = new.parent / "production-noko"
    shutil.copyfile(options.shipped, shipped)
    shipped.chmod(0o700)
    identity = installed_case("identity")
    original = persisted(identity)
    identity_cases(identity, shipped)
    require(persisted(identity) == original, "identity controls mutated fixture state or accessed the key")
    require(fixture_pin(new.parent / APP, root) == new_pin, "identity controls did not restore the staged seal")
    print("PASS installed signature and direct-entry refusals", flush=True)

    rollback_cases(Case(root / "rollback", old, old_pin), old, old_pin, new, new_pin)
    require(snapshot(old.parent) == prior, "rollback modified the previous standalone deployment")
    print("PASS stale pin, no interpreter fallback and fresh-generation rollback", flush=True)


if __name__ == "__main__":
    main()
