export const title = "Core engine turn loop & trace resume";

const traceItems = (tr) => {
  if (!tr) return [];
  const keys = Object.keys(tr)
    .map(Number)
    .filter((n) => !Number.isNaN(n))
    .sort((a, b) => a - b);
  return keys.map((k) => tr[k]);
};

const endedWithLeakedPrompt = (v) => {
  const items = traceItems(v.trace);
  const n = items.length;
  return (
    n >= 2 &&
    items[n - 1]?.[1] === "compaction_end" &&
    items[n - 1]?.[2] === "aborted" &&
    items[n - 2]?.[1] === "compact_prompt"
  );
};

export const state = (v) => {
  switch (v.phase) {
    case "Init":
      return "Session idle";
    case "TurnReady":
      return "Ready for turn";
    case "Streaming":
      return "Streaming model reply";
    case "DrainingTools":
      return "Waiting for running tools";
    case "TurnSettled":
      return "Evaluating turn outcome";
    case "Backoff":
      return "Waiting to retry";
    case "PostTurn":
      return "Post-turn checkpoint";
    case "CompactPrompt":
      return "Compaction started";
    case "CompactPreReq":
      return "Compaction prompt written";
    case "CompactReq":
      return "Summarizing context";
    case "CompactRotating":
      return "Opening next context";
    case "Ended":
      return endedWithLeakedPrompt(v) ? "Ended after pre-request compaction abort" : "Run ended";
    default:
      return v.phase;
  }
};

export const group = (v) => {
  switch (v.phase) {
    case "Init":
    case "TurnReady":
      return "Setup";
    case "Streaming":
    case "DrainingTools":
    case "TurnSettled":
    case "Backoff":
    case "PostTurn":
      return "Turn";
    case "CompactPrompt":
    case "CompactPreReq":
    case "CompactReq":
    case "CompactRotating":
      return "Compaction";
    case "Ended":
      return "Done";
    default:
      return undefined;
  }
};

export const colors = {
  Setup: "blue",
  Turn: "teal",
  Compaction: "purple",
  Done: "tan",
};

export const step = (action, from, to) => {
  switch (action) {
    case "StartRun":
      return "user sends prompt";
    case "StartTurn":
      return to.phase === "Ended" ? "turn cap reached" : "send turn request";
    case "StreamText":
    case "StreamToolCallAllow":
    case "StreamToolCallDeny":
    case "StreamToolCallWhileAborted":
    case "ToolFinishWhileStreaming":
    case "AbortDuringStream":
      return "stream or run tool";
    case "StreamFinishCompleted":
      return to.phase === "DrainingTools"
        ? "reply completes with tools running"
        : "reply completes";
    case "StreamFinishNonCompleted":
      return to.phase === "DrainingTools"
        ? "reply fails with tools running"
        : "reply fails or aborts";
    case "ToolFinishAfterRequestEnd":
      return "running tools finish";
    case "SettleTurnAbortOrFatal":
      return "stop on abort or fatal error";
    case "SettleTurnCompleted":
      return "turn succeeds";
    case "SettleTurnRetryable":
      return to.phase === "Ended" ? "retry budget exhausted" : "schedule retry";
    case "BackoffRetry":
      return "retry turn";
    case "BackoffAbort":
      return "user cancels retry";
    case "PostTurnContinueOrEnd":
      return to.phase === "Ended" ? "final reply done" : "feed tool results to next turn";
    case "StartCompaction":
      return "trigger summarize compaction";
    case "WriteCompactionPrompt":
      return "write compaction prompt to trace";
    case "CompactAbortBeforeRequest":
      return "abort before compaction request";
    case "CompactStartRequest":
      return "send compaction request";
    case "CompactReqCompleted":
      return "summary completes";
    case "CompactReqAborted":
      return "abort compaction request";
    case "CompactReqFailedFallback":
      return "summary fails, use handoff note";
    case "CompactRotateFailed":
      return "opening next context fails";
    case "CompactRotateSucceeded":
      return to.phase === "Ended"
        ? "close context at task boundary"
        : "rotate trace and continue mid-task";
    case "Done":
      return "stay ended";
    default:
      return action;
  }
};
