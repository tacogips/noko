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

## Structural refusal fixtures on 2027-01-02

The wire reader and the pair of wire and core readers now have separate
checked proofs for five malformed inputs. For example, in the last input
the same key appears twice, once as UTF-8 and once as an escape. Preflight
with bound 65536 reports a duplicate at byte 10. The core reader reports
the duplicate at byte 22.

Each row is an isolated selection from `WrikeFixtureControls.lean` at
the named revision. All ten ran once with the existing limits and Raven
`9fb5bc05a`. The raw and final exit codes were zero. Each log passed its
independent review, and `wrec231.log` reconciles the entries with the
original evidence and process records. Counts overlap between rows.

| Selection | Source | Log | Source theorems | Audited theorems | Audited declarations |
| --- | --- | --- | ---: | ---: | ---: |
| missingColonWire | `6398d4a7b` | `wmcw209.log` | 14 | 14 | 15 |
| missingColonPair | `85df0ff5a` | `wmcp211.log` | 20 | 20 | 21 |
| missingCommaWire | `7a581fd2b` | `wcom213.log` | 16 | 16 | 17 |
| missingCommaPair | `315c0a0f9` | `wcomp216.log` | 22 | 22 | 23 |
| missingCloseWire | `c08df402d` | `wclose217.log` | 16 | 16 | 17 |
| missingClosePair | `3a8f8873e` | `wclosep218.log` | 22 | 22 | 23 |
| trailingCommaWire | `d2ca9640c` | `wtrailf221.log` | 18 | 20 | 22 |
| trailingCommaPair | `5adfd15e1` | `wtrailp223.log` | 23 | 25 | 27 |
| nonAsciiDuplicateWire | `6448cf6f0` | `wnawf226b.log` | 18 | 18 | 20 |
| nonAsciiDuplicatePair | `fa6a432fe` | `wnap228.log` | 26 | 26 | 28 |

The evidence keys and raw log SHA-256 values below are in table order.

```text
wmcw209    ae95a05d6dfb7aa676bdabd8a90bfd28ce164b26f24de61be5774e859afc2249 67df2b8d8d4f2550aca3a82be3d5b6bcbc373e6bebc6abb3e662f3b4143065ed
wmcp211    92430863115d6ee0bfe3b13b029be8af5cd559bec3d55be755c12a67b71479e0 a18711efdee095394d2950bd0b08853f0acb3a910cd6fbd32e2566917ed0e384
wcom213    2bcdb7fbc9190d34fae3d7da65ea07ca6310a3ce6e737dded6a67a5a00cc1d31 dbc00e6ad8f4545576416b61c973d35e3f487b01cacc6501e764e556a80b7fed
wcomp216   8264636f9624b3cd70b02972fce6b3cd1ef8a6a42ca90373b9a99f1231bf2dae ecade8a7d2b50c7d06a2885547a33178c9696e303ce80a5485222a5d565de5d5
wclose217  585b202fd3e06146664fb4dbabdeb983b51222b33f9258b5dd63c4023744a4a9 c9c4d8bbeb2c28d92db4b52df19d85b2398cb0e81660e09c0c6c80a17d2f25f8
wclosep218 194646e3c7a7d1f84f1f5c7bfb2ca5397444cc13480a0580a856c47a19e0adc2 918f8147403bbf7185ce2e93941b04dd0b7bbbeca89330a3410e7a218d961289
wtrailf221 1cb869eb45645ae590d829ef801bb979998f1bb1f02110f71f9b815434b3e4c8 8945f73a6e165a9f344323b6fa626a44381d0e4d7b859c346c2c9c90586ac5f1
wtrailp223 9c8271f7009741fbd4a2dd7b7b58fb7e144ec83e0d5656fc4f98339e227b4847 f58bfbb4e3522c8d42a65525a73fac278ece35e0c7d24c1a48bde2e8c58351b4
wnawf226b  75d3f26dc680a25383d39b5e07b4452865b569d852d3784a51756f6f176515fc 8e468dd02c0a980797e10d630f55b0c88ac22ae866a866d7769c128b477dfe5a
wnap228    991b9574b488d757ba9d65b7ff66d83130306c76d28720bc48c6e64aa719f085 1197a3512c8707b11ee79c9f8f0f3e9cc10edd2ee1e3a1bf58ab210ef643699d
```

The earlier failed missing-comma and duplicate attempts remain in
`wcomp215.log` and `wnaw224.log`. The corrected proofs use different
keys. The trailing-comma audits each report two more theorems than the
source count. Their generated names, types and dependencies still need
to be mapped in the complete module. The Front cases, complete proof
files, negative controls, replay and integration gates remain open.
