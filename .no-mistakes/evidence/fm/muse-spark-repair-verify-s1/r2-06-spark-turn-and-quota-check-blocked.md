# Round 2: Spark worker turn + file-source quota check still stopped (approved credential absent)

Target commit 6bd993a3 fixes the round-1 classification blocker. A synthetic
file in the exact layout a real `TBH_CREDENTIAL_BACKEND=file muse login` writes
(schema 1, inline access_token plus OAuth-minted api_key, mechanism=oauth,
obtained_via=device_code, no storage field) now passes the subscription
preflight. fm-spawn creates the worker with META_API_KEY unset and
TBH_CREDENTIAL_BACKEND=file. See r2-04.

The approved default slot `~/.config/muse/auth.json` still holds a Keychain
pointer, checked in this run with redacted `jq` that printed no values:
`schema_version: 2`, `providers.meta.storage: "keychain"`, and no inline
`access_token` or `api_key` (mtime Dec 17 21:46). The live preflight refuses it
before creating any endpoint. See r2-01.

The intent says to stop here. So no Spark turn ran, `quota-axi` and
`muse usage` did not run, nothing touched the Keychain, and nothing ran
`muse login`. One attended `TBH_CREDENTIAL_BACKEND=file muse login` into the
approved slot still needs separate captain approval. After that login, the
round-1 classification blocker no longer applies.
