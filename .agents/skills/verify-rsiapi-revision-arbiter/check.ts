/**
 * Bounded exhaustive check of `arbitrateRevisionPush`.
 *
 * Runs the real function. A failure is a push the arbiter decided wrongly, printed as the
 * receiver's stored revision and the push that was judged. Exit 0 is a pass inside the bound
 * in the skill, not a proof of every RSIAPI push.
 */
import { deepEqual } from "node:assert";
import { pathToFileURL } from "node:url";

import {
  arbitrateRevisionPush,
  computeSessionContentSha256,
  computeSessionMetadataSha256,
  type RevisionDecision,
  type SessionSnapshot,
  type StoredRevision,
  type TracesPushPayload,
  type VisibilityMap,
} from "../../../packages/rsi-protocol/src/index.ts";

const SOURCE = "codex-dev-laptop";
const OTHER_SOURCE = "someone-else";
const ZERO = "0".repeat(64);

const ALL_AVAILABLE: VisibilityMap = {
  messages: "available",
  tool_calls: "available",
  skill_usage: "available",
  subagents: "available",
  raw_log: "available",
};

const TOOLS_HIDDEN: VisibilityMap = { ...ALL_AVAILABLE, tool_calls: "unavailable" };

const RECORD_SETS = [
  [],
  [event("task_begin")],
  [event("task_begin"), event("task_end")],
  [event("abort")],
];

const STORED_REVISIONS = [1, 3];
const PUSH_REVISIONS = [1, 2, 3, 4, 0, -1, 1.5];
const STRICT = [undefined, false, true] as const;
const DIGESTS = ["honest", "zero-content", "zero-metadata"] as const;

interface Failure {
  property: string;
  detail: string;
}

const failures: Failure[] = [];
const kinds = new Map<string, number>();
let cases = 0;

function event(name: string) {
  return {
    timestamp: "2026-11-26T10:00:00.000Z",
    type: "event_msg",
    payload: { type: name },
  };
}

function snapshot(args: {
  revision: number;
  records: SessionSnapshot["records"];
  visibility: VisibilityMap;
  digest: (typeof DIGESTS)[number];
}): SessionSnapshot {
  const body: SessionSnapshot = {
    session_id: "s1",
    source_id: SOURCE,
    harness_type: "codex",
    started_at: "2026-11-26T10:00:00.000Z",
    started_at_source: "transcript",
    updated_at: "2026-11-26T10:05:00.000Z",
    status: "completed",
    revision: args.revision,
    content_sha256: "",
    metadata_sha256: "",
    visibility: args.visibility,
    records: args.records,
  };
  const { records, ...header } = body;
  body.content_sha256 = computeSessionContentSha256(records);
  body.metadata_sha256 = computeSessionMetadataSha256(header);
  if (args.digest === "zero-content") body.content_sha256 = ZERO;
  if (args.digest === "zero-metadata") body.metadata_sha256 = ZERO;
  return body;
}

function hold(snap: SessionSnapshot): StoredRevision {
  return {
    revision: snap.revision,
    content_sha256: snap.content_sha256,
    metadata_sha256: snap.metadata_sha256,
    visibility: snap.visibility,
    records: snap.records,
  };
}

function storedStates(): Array<StoredRevision | null> {
  const states: Array<StoredRevision | null> = [null];
  for (const revision of STORED_REVISIONS) {
    for (const records of RECORD_SETS.slice(0, 3)) {
      for (const visibility of [ALL_AVAILABLE, TOOLS_HIDDEN]) {
        states.push(
          hold(snapshot({ revision, records, visibility, digest: "honest" })),
        );
      }
    }
  }
  return states;
}

function judge(existing: StoredRevision | null, incoming: TracesPushPayload): RevisionDecision {
  const before = structuredClone(existing);
  const decision = arbitrateRevisionPush(existing, incoming);
  cases += 1;
  kinds.set(decision.kind, (kinds.get(decision.kind) ?? 0) + 1);
  if (existing !== null && before !== null && !sameJson(existing, before)) {
    fail("stored-untouched", "arbitrateRevisionPush mutated the stored revision", existing, incoming, decision);
  }
  checkDecision(existing, incoming, decision);
  return decision;
}

function sameJson(a: unknown, b: unknown): boolean {
  try {
    deepEqual(a, b);
    return true;
  } catch {
    return false;
  }
}

function checkDecision(
  existing: StoredRevision | null,
  incoming: TracesPushPayload,
  decision: RevisionDecision,
): void {
  const header = incoming.mode === "snapshot" ? incoming.snapshot : incoming.header;
  const stored = existing?.revision ?? 0;

  if (decision.kind === "accepted_new") {
    if (!(decision.revision > stored)) {
      fail(
        "strictly-newer",
        `accepted revision ${decision.revision} while the receiver holds ${stored}`,
        existing,
        incoming,
        decision,
      );
    }
    if (decision.revision !== header.revision) {
      fail(
        "reported-revision",
        `accepted revision ${decision.revision} but the push header says ${header.revision}`,
        existing,
        incoming,
        decision,
      );
    }
    const content = computeSessionContentSha256(decision.records);
    if (content !== decision.header.content_sha256) {
      fail(
        "content-digest",
        "accepted records do not hash to the header content_sha256",
        existing,
        incoming,
        decision,
      );
    }
    const metadata = computeSessionMetadataSha256(decision.header);
    if (metadata !== decision.header.metadata_sha256) {
      fail(
        "metadata-digest",
        "accepted header does not hash to its metadata_sha256",
        existing,
        incoming,
        decision,
      );
    }
    const expected =
      incoming.mode === "snapshot"
        ? incoming.snapshot.records
        : [...(existing?.records ?? []), ...incoming.append_records];
    if (!sameJson(decision.records, expected)) {
      fail(
        "records-follow-the-push",
        incoming.mode === "snapshot"
          ? "accepted records are not the snapshot records"
          : "accepted records are not the stored records plus append_records",
        existing,
        incoming,
        decision,
      );
    }
    return;
  }

  if ("records" in decision) {
    fail("no-records-unless-accepted", "a non-accept decision carries records", existing, incoming, decision);
  }

  const comparable =
    Number.isInteger(header.revision) &&
    header.revision >= 1 &&
    incoming.source_id === header.source_id;
  if (comparable && header.revision < stored) {
    const expected = incoming.strict === true ? "stale_rejected" : "stale_ignored";
    if (decision.kind !== expected) {
      fail(
        "older-is-stale",
        `revision ${header.revision} against stored ${stored} (strict=${String(incoming.strict)}) decided ${decision.kind}, expected ${expected}`,
        existing,
        incoming,
        decision,
      );
    }
  }
}

function fail(
  property: string,
  detail: string,
  existing: StoredRevision | null,
  incoming: TracesPushPayload,
  decision: RevisionDecision,
): void {
  if (failures.length >= 8) return;
  const header = incoming.mode === "snapshot" ? incoming.snapshot : incoming.header;
  failures.push({
    property,
    detail: [
      detail,
      `stored revision ${existing?.revision ?? 0}`,
      `push ${incoming.mode} revision ${header.revision} strict=${String(incoming.strict)} source ${incoming.source_id === header.source_id ? "matches" : "mismatches"}`,
      `decision ${decision.kind}`,
    ].join("\n  "),
  });
}

function run(): void {
  for (const existing of storedStates()) {
    for (const revision of PUSH_REVISIONS) {
      for (const records of RECORD_SETS) {
        for (const visibility of [ALL_AVAILABLE, TOOLS_HIDDEN]) {
          for (const strict of STRICT) {
            for (const digest of DIGESTS) {
              for (const mismatch of [false, true]) {
                const snap = snapshot({ revision, records, visibility, digest });
                const push: TracesPushPayload = {
                  mode: "snapshot",
                  source_id: mismatch ? OTHER_SOURCE : SOURCE,
                  snapshot: snap,
                  ...(strict === undefined ? {} : { strict }),
                };
                judge(existing, push);
              }
            }
          }
        }
      }
    }
  }

  for (const existing of storedStates()) {
    const stored = existing?.revision ?? 0;
    const bases = [stored, Math.max(0, stored - 1), 0];
    for (const revision of PUSH_REVISIONS) {
      for (const appended of RECORD_SETS) {
        for (const visibility of [ALL_AVAILABLE, TOOLS_HIDDEN]) {
          for (const base_revision of bases) {
            for (const digest of DIGESTS) {
              for (const mismatch of [false, true]) {
                const baseRecords = existing?.records ?? [];
                const merged = [...baseRecords, ...appended];
                const snap = snapshot({
                  revision,
                  records: merged,
                  visibility,
                  digest,
                });
                const { records: _records, ...header } = snap;
                const push: TracesPushPayload = {
                  mode: "delta",
                  source_id: mismatch ? OTHER_SOURCE : SOURCE,
                  base_revision,
                  header,
                  append_records: appended,
                };
                judge(existing, push);
              }
            }
          }
        }
      }
    }
  }

  const required = [
    "accepted_new",
    "accepted_duplicate",
    "stale_ignored",
    "stale_rejected",
    "conflict",
    "gap",
    "invalid",
  ];
  for (const kind of required) {
    if ((kinds.get(kind) ?? 0) === 0) {
      failures.push({
        property: "bound-reaches-every-decision",
        detail: `the bound produced no ${kind} decision, so a pass would not exercise that branch`,
      });
    }
  }

  const summary = [...kinds.entries()]
    .sort((a, b) => a[0].localeCompare(b[0]))
    .map(([kind, n]) => `${kind}=${n}`)
    .join(" ");

  if (failures.length > 0) {
    console.error(`FAIL ${failures.length} property break(s) in ${cases} pushes`);
    console.error(summary);
    for (const item of failures) {
      console.error(`\n${item.property}\n  ${item.detail}`);
    }
    process.exit(1);
  }
  console.log(`PASS ${cases} pushes`);
  console.log(summary);
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) run();
