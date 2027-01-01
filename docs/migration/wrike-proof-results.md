# Wrike proof checkpoint on 2027-01-01

This branch captures work through `bce4d9d9e`. The direct Readers entry
was checked at its own revision. Each other row concerns only the selected
source excerpt at the named revision. A success does not transfer across
an import change. Complete fixture files and the combined gate remain open.

Raven `9fb5bc05a5e8e5299daec843e15e59b1f72c0258` ran with a 180 second
limit including imports. The last two columns identify the local
verification record and the raw output in that record. Logs and generated
modules remain outside Git. The table includes the failed attempts that
led to the suffix and length changes. Counts are declarations/theorems.

| Check | Source | Result | Coordinator log | Evidence key | Raw log SHA-256 |
| --- | --- | --- | --- | --- | --- |
| Readers, full entry | `5bdb8f5464` | 426/183 | `wrd192.log` | `848933dbd0851b3b23eee1056c52257cad336161affd85e37b44c295d3f0006c` | `2f97be2d41cf68986bd319848fe89e253f66f224dde2b1193e088f719e7432c4` |
| Escaped duplicate, wire | `ced7f1363a` | 39/36 | `wpws195.log` | `19d5843dbc1167664d43f1f133cc44cdaf8bdcece75d67bd5447b7090d57ea44` | `610d735eaf8c9536b21a40bbdbf0d1b941a5adf311d4b87aba951ae19d841113` |
| Escaped duplicate, both readers | `ced7f1363a` | 58/55 | `wpps195.log` | `47a99bc54d5722e3ff346f2d117d909b591f38e5e3f45347649b67ec061816b3` | `dfe4474d43fc11bb53b852b70e8b9b5a0a2dcbbf2ef6fba3774a81e2254ea38b` |
| TasksBoth before suffix repair | `29d6976543` | Failed | `wbt196.log` | `90296a7a193ffcbec09562f0e554b0fa348720d5816b0619b8585555f44b5b87` | `52d6067b4ce2972c4a03bb9af2d06ff4ad2f07099c1193531683fdb0ee21458f` |
| TasksBoth after suffix repair | `07c36b4e12` | 105/99 | `wbt198.log` | `9c0b14e34361f45816c7a86a355f0b485834cbb60f6a5162857c5bdaa84cc6cb` | `8d9454c40c3ff0d04d900729244e6242ff1f8f7550d133930144e86229a9f1e0` |
| Repeated ASCII | `50c86e1ff2` | 133/130 | `wrp199.log` | `c0ae0bd65744704162580d41303011f6965f6fb0fb7030d84a2fd41a576ebcad` | `f2aa201363f16adfe7b5ff4406d6f108bea18b4158518f0645c2fb5497131932` |
| Width before symbolic lengths | `0013376725` | Failed | `ww201.log` | `58da36bd62a54133f35b2d0ad17b30641a0e730c7c80051a2523758d0a10d93e` | `696df3a028e9a210d017d37ceb69281ed47718b8c2375e29ea2297bcf21293f9` |
| Width after symbolic lengths | `bce4d9d9e5` | 3/3 | `ww202.log` | `a2362286c07b61e1d469f1e4701884599b279fc5a1a2d49411b6938b2731b601` | `8d1dfda4a26ec9a45deff8af5a43a8ddebaa85ce7f0bd03088403eb5a9f01455` |

The width argument handles both 510 and 511 interior bytes by proving
the length for every input size first. The two quote bytes still count
against the limit of 512. No timeout, memory stop or killed process is a pass.
Earlier inconclusive searches remain in the coordinator records.

This checkpoint does not activate an implementation or a new Raven pin.
The other fixture closures, full entries, generated declaration comparison,
negative controls, runtime correspondence, package checks, replays and
final integration suite are outstanding.

## Structural reader laws on 2027-01-02

The full Readers audit at `7f330fd96` passed with raw and final exit 0.
Raven stayed at `9fb5bc05a`. The 180-second limit was unchanged.
The coordinator retained `wrd203.log`, evidence key
`84de9775c35af937f196ef780b17a3d9de1c7d1ddb5761feddd0266dcee68137`
and raw log SHA-256
`d96b23ff55433856c7c052b48e44ad6e8054f0bfc62f48852068ec2ce76f4fcc`.

We expected 431 declarations and 188 theorems. The audit counted 432 and
189. The earlier module had 426 and 183. All 426 names, types, values,
flags and dependencies match, including private names. The relative
order stayed the same and 285 indices moved. The five public theorems
cover the two colon errors, the wire separator error and the two core
member and closing rules. One generated theorem,
`WrikeVariables.coreObjectCloseRefuses._proof_1_1`, proves that
`d < 128` rules out `d + 1 > 128` for a natural number. Its only use is
the local `within` proof in `coreObjectCloseRefuses`.

The first metadata reader rejected Lean 4.36's second implicit Init
descriptor in `wo206.log`. The corrected reader requires the ordinary
and meta Init imports in order followed by WrikeVariables. It read both
retained modules without replaying the proof. The capture contains 54,324 nodes. An independent review confirmed the
row comparison recorded in `wo207.log` and `wrec207.log`. The metadata observation key is
`6187ae44677d795283d51326a01a0a6611fc2282e33bd98cf603fee79b4d7aae`
with raw stream SHA-256
`f2fb74f3b4266ddac5493372fbbf91ff2e284a5771e08e82fbc2f4a73ddbc881`.

These records resolve the declaration count for this entry. The next
fixture is the wire reader's missing colon at byte 5. The paired core
case, remaining structural fixtures, full proofs, negative controls and
native integration remain open.
