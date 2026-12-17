# claude-api-lane Test-phase evidence, round 2 (target 38b1a57e)

Lab: a disposable HOME under $TMPDIR (fake helper key, synthetic credit-only attestation, fresh ledger per scenario), removed after the run.
The wrapper under test is bin/claude-api-lane from the run worktree. Claude is the real Claude Code 2.1.347 CLI.
In r2-01 it called the real Anthropic API with a fake helper key. Elsewhere a lab shim set ANTHROPIC_BASE_URL to a localhost Anthropic Messages emulator (synthetic usage; the error bodies use the Anthropic credit and workspace wording).

- r2-01: The real API returned 401 for the helper key. Claude retried internally and then failed with $0 booked. There was no Max OAuth fallback, and the caller's ANTHROPIC_API_KEY and CLAUDE_CODE_OAUTH_TOKEN were stripped.
- r2-03: Supersedes the round-1 FAIL in 03. A resumed session books only each call's increment: $1.56 x3 while Claude reported cumulative 1.56 / 3.12 / 4.68. No breaker opened, and the next fresh call was admitted.
- r2-03b: Resuming a session whose prior spend the ledger never saw fails closed. The cumulative cost is booked in full, the overrun opens the breaker, and the next call makes 0 API requests.
- r2-04-credit / r2-04-workspace: An HTTP 400 credit or workspace refusal gives a terminal "insufficient quota" result with the success result withheld. The breaker opens, and the next call is refused locally with 0 API requests.
- r2-06: The offline suite, bin/fm-test-run.sh tests/claude-api-lane.test.sh, passes.
- r2-07: Of 5 concurrent calls, 3 were admitted and 2 were refused because all slots were occupied. After those finished, 3 more calls were all admitted.
- r2-08: With $90 booked, 3 concurrent calls admitted exactly 1, because of the $95 hard cap.
- r2-09: The $80 soft warning appeared on stderr and in the soft_warnings row.
- r2-10: The activation patch was applied to a copy of the live config and parsed as YAML. Rollback was byte-exact, and the live sha256 was unchanged.
- r2-11: When the Claude executable is missing, the reservation settles at $0 and the next call is admitted.
- r2-12: Claude's Bash tool backgrounded `sleep 45 &`. The wrapper returned in about 1s, no process held a slot file, and 3 concurrent calls were admitted while the sleeper was still alive.
- r2-13: This incidental case came from an emulator bug that answered every turn with a Bash tool_use. The runaway tool loop was stopped by the wrapper's --max-budget-usd 3. The overrun opened the breaker and no success result was released.
- r2-14: A stale attestation, purchased funds, auto-reload, or an unexpected argument is refused before any API request.
