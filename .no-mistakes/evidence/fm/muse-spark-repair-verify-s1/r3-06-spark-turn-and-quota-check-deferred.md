# Round 3: Spark worker turn and file-source quota check deferred

Target commit 20cb7f1f. The lab spawns in r3-01 through r3-05 drove the real
`bin/fm-spawn.sh` against real tmux on a private lab socket and real treehouse
with a pool rooted in the lab.

## Approved slot

The approved default slot `~/.config/muse/auth.json` is still a Keychain
pointer. A redacted `jq` read that printed no values shows:

- `schema_version: 2`
- `providers.meta.storage: "keychain"`
- no inline `access_token` or `api_key`

The live preflight refuses this slot before it creates an endpoint, and the
refusal now reports `(keychain-backed)` instead of `(malformed)`. The hint now
names `'TBH_CREDENTIAL_BACKEND=file muse login'`. See r3-01.

## Why the Spark turn and quota check did not run

The intent says to stop if the approved file credential is missing or
refused. The recorded captain decision deferred the attended login for this
pipeline. So in this round:

- No Spark turn ran.
- `quota-axi` and `muse usage` did not run.
- Nothing touched the Keychain.
- `muse login` did not run.

## What re-enables both checks

The captain must separately approve one attended
`TBH_CREDENTIAL_BACKEND=file muse login` into `~/.config/muse/auth.json`. The
synthetic real-login layout passes the preflight in r3-04, so the repaired
preflight would then accept that slot.

## Observation

The approved slot's mtime moved from 21:46:59 to 22:20:09 during this run. The
content is the same Keychain-pointer layout. This run did not cause it:

- fm-spawn only reads that file with `jq` and never runs the Muse binary.
- Every accepted lab spawn launched a recording shim with the lab's
  `XDG_CONFIG_HOME`.

Earlier rounds saw the same file rewritten at 21:42 and 21:46, which points to
ambient Keychain-backend Muse activity on the host.
