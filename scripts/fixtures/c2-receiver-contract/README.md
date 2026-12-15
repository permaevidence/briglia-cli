# C2 receiver contract

`c2_receiver_contract.json` is the frozen table shared with the Mac helper.
The source is `briglia-mac` commit `651f48b`,
`App/Tests/HostKitTests/Resources/c2_receiver_contract.json`. The coordinator
copied it byte for byte via
`~/.cache/briglia-unified-updates/c2_contract/c2_receiver_contract.json`.

SHA-256 `46430d269ab4e34bf7827428b3fbaa9cdef7c1b6e7752d639ddc5295cc837ab9`

`__upgrade-intent-selftest` checks the digest and exercises all 70 rows
(14 accepted and 56 refused). Report discrepancies to the coordinator
so both receivers keep the same inputs and expectations.
