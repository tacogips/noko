# Native filesystem S3 mount acceptance

Run the driver on Darwin with a matched host and worker from the same integrated
commit. It uses Python 3.9 or later, a private working directory and synthetic
credentials. The only TCP peer is the ephemeral numeric IPv4 loopback listener
announced by `noko storage s3 serve`.

Supply the coordinator's ordinary checked `noko` and `noko-storage` binaries.
Build one additional observer worker from the same sources. It logs its actual
PID and checks descriptor inheritance before opening fixture files. For an
overwrite already in progress, it can pause on either side of Soko's real
rename using Soko's existing durable sync hook. These hooks are compiled out
of the ordinary worker. The fixture observes whether the publication took
place and lets the host cancel and reap the stopped process without inventing
a successful reply.

From the checkout root, with `NOKO_CHECKED` and `NOKO_STORAGE_CHECKED` set to
the absolute paths of the coordinator's ordinary checked binaries:

```sh
set -eu
root=$(python3 -B scripts/odin_paths.py)
work=$(mktemp -d "$root/run.XXXXXXXX")
export TMPDIR="$work" TMP="$work" TEMP="$work"
odin build odin/cmd/noko-storage -o:none -vet -vet-nil-deref -vet-uninitialized \
  -vet-atomic-access -define:NOKO_STORAGE_S3_TEST_OBSERVE=true \
  -out:"$work/noko-storage-observed"
driver_status=0
python3 -B tests/storage_s3_mount/run.py \
  --noko "$NOKO_CHECKED" --worker "$NOKO_STORAGE_CHECKED" \
  --observed-worker "$work/noko-storage-observed" --run-dir "$work" \
  >"$work/storage-s3-mount.log" 2>&1 || driver_status=$?
printf '\nexit=%s\n' "$driver_status" >>"$work/storage-s3-mount.log"
printf '%s\n' "$work/storage-s3-mount.log"
cat "$work/storage-s3-mount.log"
test "$driver_status" -eq 0
```

Record the integrated commit, build results, driver exit and complete log.
The driver removes only its own fixture directory. Keep the checked binaries
and log under the coordinator's evidence policy. Keep the existing
`storage_soko` and outbound S3 acceptance gates independently.

The v1 worker reply carries object key, size and ETag for each list row. The
mount leaves the XML `LastModified` field empty because the worker supplies no
timestamp. It validates each generated page with Soko's ListObjectsV2 decoder.
