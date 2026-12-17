# claude-api-lane Test-phase evidence

Lab: a disposable HOME under $TMPDIR (fake helper key, fresh ledger per scenario), removed after the run.
In scenario 01, the real Claude Code 2.1.347 CLI called the real Anthropic API with an invalid key.
In scenarios 02-09, it called a localhost Anthropic Messages emulator through a lab shim that sets ANTHROPIC_BASE_URL.
The wrapper under test is bin/claude-api-lane from the run worktree.

- 01: The real API rejected the invalid helper key with 401, and the CLI did not fall back to Max OAuth. After a SIGTERM, the reservation was held and the child was reaped.
- 02: The success path booked the reported actual spend. The ledger stores metadata only.
- 03: FAIL. A resumed session reports cumulative total_cost_usd, so the ledger double-counts it and trips the whole-cycle breaker.
- 04a/04b: Credit-balance exhaustion before and after the fix. Before the fix it was not recognized: no quota signal and no breaker. After the fix it is terminal and the breaker is open.
- 05: Workspace limit exhaustion is terminal, the breaker opens, and the next call makes no API request.
- 06: The offline suite, bin/fm-test-run.sh tests/claude-api-lane.test.sh, passes with the new credit-stream regression case.
- 07: Of 5 concurrent calls, 3 were admitted and 2 were refused because all slots were occupied.
- 08: With $90 booked, 5 concurrent calls admitted exactly 1, because of the $95 hard cap.
- 09: The $80 soft warning appeared on stderr and in the soft_warnings row.
- 10: The activation patch was applied to a copy of the live config and rolled back byte-exact. The live file was not changed.
