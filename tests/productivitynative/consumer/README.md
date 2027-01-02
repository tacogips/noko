# Saved productivity consumer gates

Run discovery against the joined ordinary macOS CLI and a baseline CLI from
before saved productivity (for example `4caa4652`). Discovery compares the
181 core and 36 service extension entries byte for byte, including direct
help and retained plugin search. The new operation lists and detail help are
checked separately under complete network denial.

```sh
python3 -B tests/productivitynative/consumer/discovery.py "$NOKO" "$BASELINE" "$EVIDENCE/discovery"
```

The journey gate stages a private copy of the production source with two
test-only changes. The transport constructor accepts the existing
`transport.Test_Setup` for the fixed Google hosts. The CLI fixture installs
private roots and a synthetic credential seeder. The compiled operation
registrations, catalog and worker, grant and review code, builders, TLS
exchange, journal and recovery run normally. Each process is restricted to
the fixture listeners by a macOS sandbox. Each journey has private HOME,
catalog descriptors, separate runstore, independent loopback peers and
complete per-command stdout, stderr and exit logs.

From the integrated revision, with the normal CLI dependencies prepared by
the coordinator, use fresh private paths under the designated evidence root.

```sh
python3 -B tests/productivitynative/consumer/stage.py "$EVIDENCE/staged"
odin build "$EVIDENCE/staged/odin/cmd/noko" -o:none -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access -vet-packages:main -custom-attribute:raven_checked,raven_wrap -define:RUNHOST_DRIVER=true -out:"$EVIDENCE/noko-productivity-fixture"
python3 -B tests/productivitynative/consumer/journeys.py "$EVIDENCE/noko-productivity-fixture" "$EVIDENCE/journeys"
odin test odin/guides -o:none -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=productivity_help_preserves_exact_families_and_suffixes
odin test odin/cmd/noko -o:none -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access -vet-packages:main -custom-attribute:raven_checked,raven_wrap -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=productivity_help_requires_a_registered_family_handler
```

Use the repository check modes for builds and tests. Keep complete gate
logs and final exit statuses, including timeouts or failures. Run existing
service workflow discovery and the historical catalog, trust, tool and
family gates alongside these fixtures. The fixture invokes no live
provider and assumes no atomic provider contract for Gmail draft send.
