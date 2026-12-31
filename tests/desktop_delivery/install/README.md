# Private Darwin installer fixture

Run the counted
`delivery_install_test.native_installer_reopen_swap_rollback_uninstall_and_refusals`
entry in the coordinator's private offline launcher. Use a temporary directory
on each supported test volume. Retain separate evidence for ordinary creation
with OS provenance and for genuinely empty metadata. The fixture observes the
metadata the filesystem supplies and leaves OS attributes intact.

The entry compares independent descriptor observations across publication,
rename, exchange and restart. Its refusal cases use one fixture-owned attribute,
creation callbacks on disposable roots, an equal-content staged substitution
and an input without creation evidence. It checks v1/v2 reopen against the
observed control and state metadata and rejects malformed v3 records with
recomputed checksums. Filesystem mutation is confined to the temporary trees
created by the entry.

Also run these Darwin package tests in `odin/desktopdelivery/local` with memory
checking enabled.

- `deliverylocal.provenance_observation_refuses_inconsistent_or_extra_metadata`
- `deliverylocal.install_record_metadata_is_canonical_and_legacy_implies_absence`

The controlled reader covers malformed names, bounded opaque values, absence
disagreement, ACL refusal, syscall failures, short reads, and changes between
observations. For mutation controls, test name-only admission and removing the
second observation against the controlled reader. Test trusting inode alone or
refreshing a stamp on mismatch against the counted installer entry. Keep the
existing policy, replay, importer, safety and composed command checks.
