# Native social external consumers

The standalone Odin test uses the shipped registry, guides and operator APIs.
It requires all eight family registrations. The Python consumer invokes the
linked production CLI under a sandbox with network disabled, an empty private
home and separate private catalog descriptors. It exercises analogous public
paths without sharing any family parser or workflow lowering logic.

From the integrated checkout, use the coordinator's foreground runner and
normal check mode. Put the test artifact and complete logs under the owned
verification run.

```sh
odin test odin/connectors/registry -o:none -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$verification_run/registry"
odin test tests/socialnative/consumer -o:none -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$verification_run/social-consumer"
python3 -B tests/socialnative/discovery.py "$integrated_noko" --baseline "$previous_noko" --inventory "$social_inventory"
```

The baseline is the pre-social executable. The inventory is a JSON object with
one key per family. Each value has an `executable` array of exact canonical
names and a disjoint `schemaOnly` array of refusal names. Take them from the
reviewed historical dispatcher and reachable builders, including unsupported
rows. Fixture authors should supply the inventories with their family
execution probes. Keep this check independent of the production registry and
help renderer. The test also has independent exact Analytics and TikTok
inventories and one reviewed read fixture per family.

Run the family-owned synthetic transport and receipt probes separately.
They establish request bytes and counts, authorized positive results and
restart behavior with the actual family adapter. The discovery consumer
covers exact public help composition and output failures, direct parse
refusals, one local intent, saved-arm registration, malformed definitions
and pre-dispatch grant refusal. Capture revision, inputs, exit status and
complete logs for both classes of checks.
