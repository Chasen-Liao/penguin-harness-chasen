---
name: verify-core-turn-resume
description: Use when changing PenguinHarness's core turn loop, tool dispatch/carry-over, reconnect retries, summarize compaction, Trace rotation, or Trace replay/resume (`packages/core/src/engine/context-engine.ts`, `packages/core/src/trace/resume.ts`, `packages/amsp/src/records/context-state.ts`). Runs the TLA+ model check for tool_call/tool_call_output pairing, uncommitted-attempt isolation, compaction crash safety, and retry termination.
---

# Formally Verify Core Engine Turn Loop & Trace Resume

This skill verifies the protocol between `ContextEngine` (writing Trace records and managing MMSP history, carry-over, retries, and compaction) and `resumeTrace` (reconstructing valid history and carry-over after a crash or restart).

## Properties Verified

1. **Tool pairing (live & crash recovery)** — `LiveToolPairing`, `ResumeToolPairing`
   - *Promise*: Every committed `tool_call` in MMSP history or replayed history has a paired `tool_call_output` before the next request, with no orphan `tool_call_output` and no duplicates; a closed context leaks zero old `tool_call_output`s into `carryOver`.
   - *Harm if broken*: Providers reject the next request with HTTP 400 (unanswered `tool_use` or orphan `tool_result`), permanently bricking the conversation.
2. **Uncommitted attempt isolation** — `UncommittedNeverCommitted`
   - *Promise*: No `tool_call` from a `retryable`, `aborted`, or `fatal` attempt ever enters MMSP history or replayed history/carry-over, even if concurrent `executeOne` tasks flush `tool_call_output` to Trace before or after `request_end`.
   - *Harm if broken*: Retrying or resuming duplicates or orphans tool results and corrupts the conversation history.
3. **Compaction crash safety** — `CompactionCrashSafety`
   - *Promise*: Crashing between `compaction_begin` and `compaction_end` sets `danglingCompaction` in `resumeTrace` (so later messages are not hidden inside an unclosed span), and compaction's internal prompt never leaks into `resumeTrace.carryOver`.
   - *Harm if broken*: Unclosed compaction spans hide subsequent conversation records (issue #288), or the internal compaction prompt is sent to the model as user input on resume.
4. **Retry termination** — `RetryBounded`
   - *Promise*: Per-turn retry attempts stay bounded by `maxTurnAttempts` and `consecutive` stays bounded by `maxReconnects`, even when `receivedContent` resets `consecutive` to `0`.
   - *Harm if broken*: A streaming endpoint that yields partial tokens before dropping traps the turn in an infinite retry loop.

## Coverage Record & Sync Commit

- **Sync commit**: `652aa111c4f68640a052e74b4a5daa484602230b`
- **Covered files and functions**:
  - `packages/core/src/engine/context-engine.ts`: `runToCompletion`, `runTurn`, `decideAndRun`, `executeOne`, `buildCarryOver`, `flattenCarryOver`, `summarizeContext`, `rotate`, `adoptContext`, `rotateIfPending`
  - `packages/core/src/trace/resume.ts`: `resumeTrace`
  - `packages/amsp/src/records/context-state.ts`: `closingCompaction`
- **Model files**:
  - `.agents/skills/verify-core-turn-resume/spec/CoreTurnResume.tla`
  - `.agents/skills/verify-core-turn-resume/spec/CoreTurnResume.cfg`
  - `.agents/skills/verify-core-turn-resume/spec/CoreTurnResume.view.mjs`

### Check whether your change touches covered code

Run:

```sh
git diff 652aa111c4f68640a052e74b4a5daa484602230b -- \
  packages/core/src/engine/context-engine.ts \
  packages/core/src/trace/resume.ts \
  packages/amsp/src/records/context-state.ts
```

If this diff is non-empty, inspect whether any state transition, guard, Trace write ordering, carry-over rule, retry counter, compaction span step, or replay rule changed, and update `CoreTurnResume.tla` to stay faithful to the code BEFORE judging the result.

## How to Run & Read Results

1. **Read every TLA+ result with the pstack `/statechart` skill** (invoke `/statechart` on `.agents/skills/verify-core-turn-resume/spec/CoreTurnResume.tla` with config `.agents/skills/verify-core-turn-resume/spec/CoreTurnResume.cfg` and view `.agents/skills/verify-core-turn-resume/spec/CoreTurnResume.view.mjs`, writing output to a scratch directory outside the repo). `/statechart` reports each broken invariant as its shortest plain-language path and draws the statechart when checks pass.
2. For a quick raw TLC check (pinned `tla2tools.jar` v1.7.4, SHA-256 verified, Java >= 11 required, ~1–2 s over 5,777 distinct states):

```sh
node .agents/skills/verify-core-turn-resume/scripts/check.mjs
```

## Known Finding at Sync Commit (`652aa111c`)

At commit `652aa111c4f68640a052e74b4a5daa484602230b`, `LiveToolPairing`, `ResumeToolPairing`, `UncommittedNeverCommitted`, `RetryBounded`, and `NoDeadlock` all hold across all 5,777 distinct states, while **`CompactionCrashSafety` fails** on a real bug in the current code:

- In `packages/core/src/engine/context-engine.ts` (`summarizeContext`), `await line(settings.prompt)` writes the internal compaction prompt to Trace as a `user` text message *before* checking `if (signal?.aborted)` and before `runTurn` writes `request_begin`.
- If the user aborts right on `compaction_begin` (so `compaction_end("aborted")` is written with no `request_begin`) or the process crashes right after writing the prompt, `resumeTrace` (`packages/core/src/trace/resume.ts`) pushes that prompt into `pending` and never runs `dropUncommittedRound()`, leaking the internal compaction prompt into `carryOver`.
- Do **not** weaken `CompactionCrashSafety` to hide this finding. Once the real bug in `context-engine.ts` / `resume.ts` is fixed, update `CoreTurnResume.tla` to match the fix and remove this Known Finding note.

## Triage: Real Bug vs. Modeling Error

When an invariant fails:

1. Read the shortest counterexample path via `/statechart`.
2. Trace each step in the counterexample directly to the named line in `context-engine.ts`, `resume.ts`, or `context-state.ts`.
3. Confirm whether the real TypeScript code actually allows that sequence:
   - If the real code allows it (verify with a targeted Vitest / Node reproduction calling `resumeTrace` or `ContextEngine`): **it is a real bug**. Report the counterexample in the code's words; do not weaken the invariant.
   - If the real code has a guard that `CoreTurnResume.tla` omitted or mistranslated: **it is a modeling error**. Fix `CoreTurnResume.tla` to match the real code (citing the exact function/lines) and rerun.

## Updating the Verification After an Intended Change

1. Edit `CoreTurnResume.tla` (and `CoreTurnResume.view.mjs` if phases/actions changed) so every modeled step and guard matches the updated TypeScript code 1-to-1.
2. Run the check and inspect the result with `/statechart`.
3. Only after confirming that `CoreTurnResume.tla` accurately describes the covered functions at the new commit, update the **Sync commit** hash above to the new `HEAD`.

## Scope, Bounds & Exclusions

- **Bounds**: `MaxCalls = 2`, `MaxTurns = 2`, `MaxTurnAttempts = 2`, `MaxReconnects = 1` (5,777 distinct states, depth 25).
- **Verified**: Interleaving of streaming `tool_call`s, allow/deny approval, concurrent `executeOne` completing before or after `request_end`, user aborts racing with `completed`/`retryable`/`aborted`/`fatal` outcomes, backoff retries with `receivedContent` resetting `consecutive`, summarize compaction (success, abort before/during request, fallback handoff, opener failure, deferred vs. mid-Task Trace rotation), and crashing at any atomic step followed by `resumeTrace`.
- **Not covered**: JSONL parsing/truncation (`parseTraceLines`), `[turn_aborted]`/`[turn_retried]` text formatting, image-rejection rewriting (`image_rejected`), multi-round compaction tool calls (`answerCompactionCalls`), refusal hand-off (`handOffContext`), pending model switches (`switchContext`/`pendingModel`), `discard` compaction mode, subagent `origin` filtering, and real MMSP/provider wire formatting.
