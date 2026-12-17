# Spark worker turn + file-source quota check: stopped (credential rejected)

Approved slot: the default XDG slot `~/.config/muse/auth.json`. Option B
(`~/firstmate/data/muse-quota-option-b-s1/report.md`) installed a file-backend
login there on 2026-12-15.

Current state, from redacted `jq` (no values printed): the file was rewritten on
2026-12-17 21:42. It now holds `schema_version: 2`, `providers.meta.storage:
"keychain"`, and no inline `access_token` or `api_key`. That is a Keychain
pointer, not a file credential.

The live `fm-spawn.sh` preflight refuses it with `(malformed)` and creates no
endpoint (see 01-approved-default-slot-refused.txt).

The intent says to stop here. So no Spark turn ran, `quota-axi` and
`muse usage` did not run, nothing touched the Keychain, and nothing ran
`muse login`. One attended `TBH_CREDENTIAL_BACKEND=file muse login` needs
separate captain approval.

Before that approval would help, a second blocker applies. Option B recorded the
key layout that a real file-backend login writes: `schema_version 1`, and under
`providers.meta` both `access_token` and `api_key`, with `mechanism=oauth`,
`obtained_via=device_code`, and no `storage` field. The subscription preflight
refuses that layout as "stored API key" (see
04-real-file-login-shape-refused-in-subscription-mode.txt). A fresh attended
login would therefore still be refused in subscription mode.
