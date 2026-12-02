---
name: verify-rsiapi-revision-arbiter
description: >-
  Use when a change touches the RSIAPI revision arbiter
  (arbitrateRevisionPush in packages/rsi-protocol/src/merge.ts), the session
  digests it trusts, or JCS. Runs the bounded check that a stored revision is
  replaced only by a strictly newer push whose records match the header digests.
---

# RSIAPI revision arbiter

**Property.** A stored RSIAPI revision is replaced only by a strictly newer push whose records hash to the digest the header claims.

**Harm.** An older or forged `traces.push` would overwrite a newer self-improvement trace, and later readers would trust a digest that does not match the stored bytes.

The check calls the real `arbitrateRevisionPush`. It enumerates every push inside the bound below. TypeScript has no verifier in this repo, and the question is whether this pure function accepts a bad push. A hand model would be a second implementation. `tsx@4.20.6` runs the TypeScript source as it is.

This is not a TLA+ model, so `/statechart` does not apply. There is no TLC trace to read. After a merge or a refactor that touched the covered files without re-running this check, use `/maintain-formal-verification-skill`.

## When a change needs this check

Run it when a diff touches any of these:

| File | What the check depends on |
| --- | --- |
| `packages/rsi-protocol/src/merge.ts` | `arbitrateRevisionPush`, `verified` |
| `packages/rsi-protocol/src/hash.ts` | `computeSessionContentSha256`, `computeSessionMetadataSha256` |
| `packages/rsi-protocol/src/jcs.ts` | `canonicalize` |
| `packages/rsi-protocol/src/types.ts` | `TracesPushPayload`, `SnapshotHeader`, `StoredRevision` |
| `.agents/skills/verify-rsiapi-revision-arbiter/check.ts` | the bound and the properties |

A comment, a changelog line, or a caller that only stores the decision the function already returned does not need a new run. `packages/rsi-server` applying the decision inside its transaction is outside this check: a server that writes on `stale_ignored` can still lose a trace while this check stays green.

The arbiter is on PR [#1985](https://github.com/Prism-Shadow/penguin-harness/pull/1985) (`feat/rsi-api`). `main` does not contain `packages/rsi-protocol`. If the import fails because that package is absent, stop. The code is not on this commit yet. Do not replace the check with a hand model.

## Run

From the repo root, with Node >= 24 (this confirmation ran on Node 22.23.4; the script uses `node:crypto` and `node:assert` only):

```sh
npx --yes tsx@4.20.6 .agents/skills/verify-rsiapi-revision-arbiter/check.ts
```

A pass prints `PASS` and a count for every decision kind. Anything else is a failure. The run is a few seconds.

## How to read a failure

The checker prints the property name, the stored revision, the push (mode, revision, strict, whether `source_id` matches the header), and the decision kind.

| Printed property | What it means |
| --- | --- |
| `strictly-newer` | `accepted_new` for a revision at or below the stored one. The caller would replace a newer trace with an older one. |
| `older-is-stale` | A comparable older push was not `stale_ignored` (or `stale_rejected` when `strict` is true). |
| `content-digest` / `metadata-digest` | An accept whose bytes do not match the header digest. |
| `records-follow-the-push` | A snapshot accept dropped or rewrote records, or a delta accept is not the stored records plus `append_records`. |
| `stored-untouched` | The function wrote into the stored object. It decides; the caller stores. |
| `no-records-unless-accepted` | A refusal still carried records. |
| `bound-reaches-every-decision` | The generator no longer reaches a decision kind. That is a hole in this checker, or a decision kind the code removed on purpose. |

A property row above, on a push the type allows, is a bug in the arbiter. Replay that push with `arbitrateRevisionPush` and keep the property. Do not loosen the bound or the expected kind to make it pass, and do not edit product code unless the user asks.

A thrown `JcsError`, a crash on a value the wire cannot carry, or `bound-reaches-every-decision` is a modeling error in `check.ts`. Fix the checker so it only sends values `TracesPushPayload` can hold. If a decision kind disappeared on purpose, cite the PRFC change, the tests, or the commit message before you edit the required-kind list.

## Bound and what a pass covers

The pass on the sync commit below was `PASS 26208 pushes` with `accepted_new=768`, `accepted_duplicate=72`, `stale_ignored=1440`, `stale_rejected=288`, `conflict=1848`, `gap=1440`, `invalid=20352`.

Inside the bound:

- stored state is absent, or revision 1 or 3, with 0, 1, or 2 records drawn from `task_begin` and `task_end`, and visibility all-available or `tool_calls: unavailable`
- a push revision is 1, 2, 3, 4, or the illegal 0, -1, 1.5
- snapshot and delta; `strict` omitted, false, or true; `source_id` matching or not
- digests honest, content zeroed, or metadata zeroed
- a delta's `base_revision` is the stored revision, one below it, or 0, and its visibility either matches the stored map or switches `tool_calls`

A pass covers that set. It says nothing about other AMSP record types, skill or proof pushes, two overlapping writers, or the server transaction that applies the decision. Equal revision with the stored digests is a duplicate even when the resent body differs: that is the lost-ack rule, and the check requires that path to store nothing.

## Showing the check can fail

Confirmed on `packages/rsi-protocol/src/merge.ts` at the sync commit. Deleting the `if (header.revision < stored)` branch makes an older honest snapshot fall through to `accepted_new`. The check then fails with:

```text
strictly-newer
  accepted revision 1 while the receiver holds 3
  stored revision 3
  push snapshot revision 1 strict=undefined source matches
  decision accepted_new
```

`stale_ignored` and `stale_rejected` also drop out of the counts. Restore the branch. The same command returns `PASS 26208 pushes`.

## Keeping the check in step with the code

**Sync commit:** `138343296eca48a2d793f4e61f191b166492917a`

That is PR #1985's head when this check was confirmed. The commit that adds this skill does not change the covered files. Move the sync commit forward only after you have re-read `arbitrateRevisionPush` and `verified` at the new commit, the table above still names the code a reviewer can open, the check passes, and you have seen it fail on the broken variant (delete the older-revision branch, run, restore). Then write the new commit here.

One call to `arbitrateRevisionPush` is one step. Do not split the stale check, the digest rebuild, and the decision into separate models.

A close second target, still in this package and not covered here, is `verifyVerificationProof` in `packages/rsi-protocol/src/proof.ts`: the first failing step of the eight must be the one the spec names, for every proof inside a similar bound.
