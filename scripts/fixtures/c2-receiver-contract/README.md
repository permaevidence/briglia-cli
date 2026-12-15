# C2 receiver contract

`c2_receiver_contract.json` is the frozen table shared with the Mac app (the
starter's side runs the same file in its FakeBriglia). Source: `briglia-mac`
commit `81fd1a6` (branch `wip/014-int`), `App/Tests/HostKitTests/Resources/c2_receiver_contract.json`,
copied byte for byte.

SHA-256 `275d485cc8895237992849410c24265b53f2c5102a1f69906e9500ec7c887bc7`

`__upgrade-intent-selftest` checks the digest and runs every row (132: 45 accepted, 87 refused) through the real receiver.
The original rows keep their relative order and expected results except
where the history below says otherwise.

## History (the only sanctioned changes)

- `651f48b` (70 rows) → `5f3c235` (124 rows), 2026-12-14, coordinator-approved:
  54 rows added; 3 existing rows gained executable metadata (`grammar`,
  `after`/`change`) with the same expected reply. Refusal codes follow the
  coordinator's split (plan §3.3): a **missing or mistyped field** is
  `request_unreadable`; **well-formed fields with invalid values** are
  `invalid_report`.
- `5f3c235` (124 rows) → `6e64ac2` (132 rows), 2026-12-14, coordinator-approved
  (plan §3.3 amendments of 2026-12-14; hash forwarded by the coordinator):
  - row "missing outcome uses state" (`ok`) renamed **"null outcome"**, result
    changed to `request_unreadable` (outcome is never null); new row
    **"missing outcome"** → `request_unreadable`;
  - `adoption_id` added to every existing `host_updates_report` request and the
    bound `adoption_id` to the `start` of every existing claimed/authorized row,
    with no result change; new start field `reported_adoption_id` (current
    management's adoption);
  - 7 adoption rows added: "adoption id missing", "adoption id mistyped",
    "adoption id matches", "adoption id changed, unauthorized step",
    "adoption id changed, authorized step", "done after adoption change
    recorded", "authorize after adoption change refused";
  - verified locally by row name: no other retained row changed; `ref` stays
    outside the table (enforced and tested at the socket framing).
- `6e64ac2` → `81fd1a6` (132 rows), 2026-12-15. Under §3.3, the first
  report after an adoption change can reconcile an authorized transaction.
  Only "adoption id changed, authorized step" changed. The matching receipt
  now records `done` immediately (`skipReceipts` is false). The claim,
  transaction, generation and original adoption binding stay intact.
  All requests and reply codes are unchanged.

The table is never edited to make a test pass. If a row and the receiver
disagree, the side that is wrong against plan §3.3 is fixed; a row that seems
wrong is reported to the coordinator.
