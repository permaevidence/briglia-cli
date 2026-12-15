# C2 receiver contract

`c2_receiver_contract.json` is the frozen table shared with the Mac app (the
starter's side runs the same file in its FakeBriglia). Source: `briglia-mac`
commit `5f3c235`, `App/Tests/HostKitTests/Resources/c2_receiver_contract.json`,
copied byte for byte.

SHA-256 `b021170833292c1a1de072d32e76c825c11e7e296b43940e2aeb048961d5e294`

`__upgrade-intent-selftest` checks the digest and runs every row (124: the
original 70 from commit `651f48b` in their original order with unchanged
expected results, plus 54 new rows) through the real receiver.

## History (the only sanctioned changes)

- `651f48b` (70 rows) → `5f3c235` (124 rows), 2026-12-14, coordinator-approved:
  54 rows added; 3 existing rows gained executable metadata (`grammar`,
  `after`/`change`) with the same expected reply. Refusal codes follow the
  coordinator's split (plan §3.3): a **missing or mistyped field** is
  `request_unreadable`; **well-formed fields with invalid values** are
  `invalid_report`.

The table is never edited to make a test pass. If a row and the receiver
disagree, the side that is wrong against plan §3.3 is fixed; a row that seems
wrong is reported to the coordinator.
