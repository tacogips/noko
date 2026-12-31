# Google Document OCR

Use `noko connector google-document-ocr` for Document AI reads, paid OCR and dataset document deletion. `discovery --version v1` and `discovery --version v1beta3` list method metadata offline. `--help` lists executable operations. A grant uses the canonical method suffix, such as `projects.locations.processors.list`. An operation name may include the optional `documentai.` prefix. The API version defaults to `v1`. Dataset methods require `--version v1beta3`.

## Bound accounts

Create a Google desktop OAuth client and place its private client file under your control. Create a mode 0600 policy file under the private Noko application root, usually `$HOME/.noko/nokoapp`. Use a separate account alias for each role and sign in with that role and policy.

```sh
noko google auth login --account ocr-read --service google-document-ocr:reader --policy "$HOME/.noko/nokoapp/ocr-read.json" --client-file "$HOME/.noko/nokoapp/google-client.json" --no-browser
noko google auth status --account ocr-read --service google-document-ocr:reader
```

Finish OAuth in the running login command. The provider identity and OAuth client must match the policy. The three OCR roles request `https://www.googleapis.com/auth/cloud-platform`. The Storage reader requests exactly `https://www.googleapis.com/auth/devstorage.read_only`. Each role has independent local authority even when the provider scopes match. Use the same service and account to refresh, log out or revoke. Revocation also requires `--confirm-account` with the account alias. A refresh or new login changes the binding and requires a new preview. [Bound connector accounts](bound-account.md)

Here is a reader policy. Substitute your effective UID, application root device and inode, OAuth client ID, Google subject ID, project and location. The application root is the directory that contains `credentials`, and its identity is in the device and inode fields of its filesystem metadata. Policies are closed JSON objects. Operation names must be sorted and unique, with one positive `bytes`, `count` and `pages` limit for each operation.

```json
{
  "version": 1,
  "owner": {"uid": 501, "device": 123, "inode": 456},
  "family": "google-document-ocr",
  "account": "ocr-read",
  "subject": "GOOGLE_SUBJECT_ID",
  "role": "reader",
  "origin": "https://us-documentai.googleapis.com",
  "credentialKind": "google-oauth",
  "clientId": "CLIENT_ID.apps.googleusercontent.com",
  "operations": ["projects.locations.processors.list"],
  "targets": {"api": "v1", "project": "demo-project", "location": "us"},
  "limits": {
    "projects.locations.processors.list": {"bytes": 16777216, "count": 100, "pages": 10}
  }
}
```

Document AI requests for `global` use `documentai.googleapis.com`. Other locations use the validated location prefix followed by `-documentai.googleapis.com`. A policy can pin a processor, a processor version or the processor's dataset in its `targets` object. `processor` is required for dataset operations and all processing operations. The version-specific processing methods also require `processorVersion`. Account policy edits take effect on a new login.

## Reads

```sh
noko connector google-document-ocr projects.locations.processors.list --account ocr-read --grant projects.locations.processors.list --project demo-project --location us --all-pages --page-limit 5
```

For a single page, pass an optional `--page-token` and `--page-size`. Multi-page reads require a fresh starting position and publish only after all pages have arrived. `projects.locations.processors.dataset.listDocuments` also accepts a JSON object via `--body` with the discovery-defined `filter`, `skip`, `pageSize`, `pageToken` and `returnTotalSize` fields. Its cursor travels in the body. Operation lookup requires the exact `projects.locations.operations.get` grant and a local `--operation-id` under the pinned project and location. It returns the operation name and state.

## Paid processing from a local file

Use a writer login with the exact `projects.locations.processors.process` operation in its policy. Add `file` and `mimeType` to `targets`, with the absolute path and approved MIME type. The file must be a regular file you own, at least one byte and at most 10 MiB. The operation can use a processor version by selecting the distinct `projects.locations.processors.processorVersions.process` operation and adding `--processor-version`.

```sh
noko connector google-document-ocr projects.locations.processors.process --account ocr-write --grant projects.locations.processors.process --project demo-project --location us --processor scanner --file /absolute/report.pdf --mime-type application/pdf --allow-input-read --allow-paid --plan
```

Preview reads the pinned file locally and shows the destination, byte count, MIME type, content digest and cost exposure. The price is reported as unknown. To apply, repeat the exact operands and paid approval and replace `--plan` with `--apply ID --confirm DIGEST`, using the returned `id` and `confirm`. The approval expires after 300 seconds. The command refuses a substituted file or a changed account. A synchronous success returns document text and ordered pages with half-open Unicode character spans. Confidence is omitted when absent and emitted as zero when the provider reports zero.

## Paid batch processing with Cloud Storage

Give the writer the exact `projects.locations.processors.batchProcess` grant or the distinct processor-version batch grant. The writer policy pins `input`, `output`, a decimal-string `generation`, `storageAccount` and `readerAccount` in `targets`. The OCR reader uses the same region and API version and holds the exact `projects.locations.operations.get` grant. The separate `google-storage:reader` policy uses `https://storage.googleapis.com` and the three sorted grants `buckets.get`, `objects.get` and `objects.list`. Its `targets` pins `input`, `output`, `generation`, `mimeType`, `writerAccount`, `readerAccount` and a positive `protectionSeconds` of at most 86400.

Only set the required Storage policy fields `inputImmutable` and `exclusiveOutput` to true after you have restricted the input and output to the approved principals. Provision Document AI's own permission to read the single live input object and write its output. Use a nonversioned input bucket with locked retention that protects the live name through the preview's processing deadline. Reserve a fresh slash-terminated output prefix exclusively for this approval and processor.

```sh
noko connector google-document-ocr projects.locations.processors.batchProcess --account ocr-write --grant projects.locations.processors.batchProcess --project demo-project --location us --processor scanner --gcs-input gs://input-bucket/documents/report.pdf --input-generation 123456 --gcs-output gs://output-bucket/reports/approval-one/ --storage-account ocr-storage --storage-grant buckets.get --storage-grant objects.get --storage-grant objects.list --ocr-reader ocr-read --reader-grant projects.locations.operations.get --allow-paid --plan
```

Apply by repeating the same arguments with `--apply ID --confirm DIGEST`. Noko checks the live object with a generation precondition and verifies retention, complete bytes and the empty output prefix. A submitted batch returns a pending operation name. Reopen the intent with the original account, API version and operation grant and `--status ID`. The status call validates the matching OCR reader, Storage reader, operation name and output directory. It checks every shard generation, the complete inventory and input protection before returning text. An expired protection interval or changed object leaves the operation evidence available and withholds results. Storage requests are GET-only and use the pinned Storage JSON API. The batch operation performs no local upload or model call.

## Dataset deletion

Use the dedicated deleter profile with the v1beta3 `projects.locations.processors.dataset.batchDeleteDocuments` operation and the exact target project, region and processor. Provide a JSON array of distinct dataset-local IDs and exact revision IDs. The typed forms are `unmanagedDocId.docId` and `gcsManagedDocId.cwDocId`, each paired with `revisionRef.revisionId`.

```sh
noko connector google-document-ocr projects.locations.processors.dataset.batchDeleteDocuments --version v1beta3 --account ocr-delete --grant projects.locations.processors.dataset.batchDeleteDocuments --project demo-project --location us --processor scanner --documents '[{"unmanagedDocId":{"docId":"doc-1"},"revisionRef":{"revisionId":"rev-2"}}]' --plan
```

Review the canonical revision set and digest and apply with the same complete set and the returned confirmation. For terminal polling, add `readerAccount` to the deleter policy, with a separate v1beta3 OCR reader for that location and operation. Include `--ocr-reader NAME --reader-grant projects.locations.operations.get` on plan and apply. Reopening the intent uses the saved reader binding. Without a linked reader grant, status reports the authenticated local acceptance as pending.

## Status

Use `--status ID` in place of operands, with the original account, operation and API version. Exit 4 reports a known pending operation. Exit 5 reports `outcome_unknown`, such as when a submission reply was lost or its receipt became unreadable. A consumed approval cannot be used again. An authenticated terminal receipt remains available after a restart and contains state and an operation name where available. It contains no document text.
