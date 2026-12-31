# External browser inventory assembly

[The combined file](cases.json) contains 60,213 distinct synthetic case IDs in
five sections. The [contract](external-cases.md) defines the axes. These are
authored coordinates with **zero execution credit**. The independent reviews
covered the inventory of each section. No review here authorizes a browser,
a credential, an installed operation or a production state transition.

| Section | Rows | Reviewed authoring revision |
| --- | ---: | --- |
| [ceremony_matrix](ceremony-coverage.md) | 1,476 | `ddd2e549d47040a7c18e8c47094105449eae0114` |
| [custody_matrix](custody-coverage.md) | 4,331 | `e226f0d55dd8c0e38c703385c6ef8cc8bd861881` |
| [head_matrix](head-coverage.md) | 4,462 | `c3de3c9babfaa2dd1116a2885e5f1883edfca371` |
| [installed_matrix](installed-coverage.md) | 850 | `751431dc2a343c3a1b1400f2315e6ba6b330dbd5` |
| [publication_matrix](publication-coverage.md) | 49,094 | `e18038b6832cc309344467714d667e224fc96f71` |

## Reproducing the comparison

Read exactly one compact ASCII JSON object with sorted keys, no repeated
key at any depth, array order preserved and one final LF. The 62,323,604
bytes have SHA-256
`0f7cace884c548e18e74a52c4079fe81e35804973211cabc7a93ef8d6241fde7`.
Re-encode each section as its own object with the single named root and
the same serialization. Each original section is recoverable byte for byte
without the local authoring branches. The first digest in each pair covers
that object. The second covers the ordered IDs, one ASCII ID per line with a
final LF, except for installed_matrix which uses a compact JSON array with
a final LF.

* ceremony_matrix
  * Section `2e6a2c9f6bea8bc7da67933f2915eb8cccc2365359b6f9c449ac620185e20222`
  * IDs `40063112c087a55a9afa3a50380257c4df4939533e8063214d899a7966e504fe`
* custody_matrix
  * Section `0c1c51ac00c05b09644a1beacddc1d3eb02a219f19eafa55904c7ef9afe4dc08`
  * IDs `43aa0a47d1a3566b5d2f21c705893db744a66b9a5f2dccd6187007a0a618e4b1`
* head_matrix
  * Section `a92d9f85218c2e7ec388ba0f305df6565577b51a9e7f9c5c7f544f1ef2bdbea5`
  * IDs `e167a1026623a013b91040d16d932f39a51706d013163417fc8f34e5bfd4d9ca`
* installed_matrix
  * Section `e8014433381bb93eb78c800b95ea498573f2b532d2cc855b17575bce810d58a5`
  * IDs `f861fdc633969320fb10811f60df3d069398ed04b334125d8e64cfa379ef3d7d`
* publication_matrix
  * Section `190724c87de6ffe89f525878850709ed173a4382e2944173acae4f67de18a935`
  * IDs `d72daa9f661b6c6dafa4d056f365060b0271f632f90161b4d0df90f02e88d39e`

The independent assembly check compared the extracted sections to the
reviewed blobs. It checked 12 columns per row, ordered list membership,
cross-section ID uniqueness, declared counts and open status. Retain the
local dictionaries and domain-specific deficit lists. Repeated references
remain in their original order, including the duplicate joins citation in
232 ceremony rows. They create no additional execution or claim.

## Outstanding evidence

The classification and reference checks do not establish the full
[external case obligation](../proofs/binding/remaining.md#L159-L177).
Keep the independent review of unresolved branches, complete fixture
literals, reachable joins at actual cuts, installation identity, dynamic
allocation sites, wire offsets and production observation anchors open.
The earlier five-model directed inventory is a separate comparison. The
binding exhaustive search still has no verdict. Nothing here supersedes it.
