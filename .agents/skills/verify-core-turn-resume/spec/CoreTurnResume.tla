--------------------------- MODULE CoreTurnResume ---------------------------
(***************************************************************************
 * Formal protocol model of PenguinHarness Core Engine Turn Loop & Trace
 * Resume:
 *   - packages/core/src/engine/context-engine.ts
 *       (runToCompletion, runTurn, decideAndRun, executeOne, buildCarryOver,
 *        summarizeContext, rotate, adoptContext, rotateIfPending)
 *   - packages/core/src/trace/resume.ts
 *       (resumeTrace)
 *   - packages/amsp/src/records/context-state.ts
 *       (closingCompaction)
 *
 * Every reachable state is checked BOTH for the live engine's MMSP/carry-over
 * state AND for an immediate crash-and-resume via ResumeTrace(trace).
 ***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
  MaxCalls,        \* Max distinct tool_call IDs generated per run (e.g. 2)
  MaxTurns,        \* Turn cap in outer loop (e.g. 2)
  MaxTurnAttempts, \* Hard retry ceiling per turn (e.g. 2)
  MaxReconnects    \* Consecutive no-content retry ladder cap (e.g. 1)

CallIds == 1..MaxCalls

(* Trace record constructors matching packages/core/src/trace/resume.ts *)
RecUser          == << "user_text" >>
RecCompactPrompt == << "compact_prompt" >>
RecReqBegin      == << "request_begin" >>
RecToolCall(c)   == << "tool_call", c >>
RecToolOut(c)    == << "tool_out", c >>
RecReqEnd(s)     == << "request_end", s >>
RecCompBegin     == << "compaction_begin" >>
RecCompEnd(s)    == << "compaction_end", s >>

VARIABLES
  phase,                \* Engine lifecycle phase
  trace,                \* Current Trace file record sequence
  pendingTraceRotation, \* ContextEngine.pendingTraceRotation
  mmspCommitted,        \* tool_call IDs committed to MMSP _history
  mmspAnswered,         \* tool_call IDs answered in MMSP _history
  mmspOrphan,           \* TRUE if an orphan/duplicate tool_call_output ever entered MMSP
  mmspTurns,            \* ContextEngine.sessionTurns (completed non-compaction turns)
  nextInputTools,       \* Structured tool_call_outputs in nextInput / pendingCarryOver / compact pending
  turnCount,            \* Outer loop turnCount
  attempts,             \* Current turn attempts counter
  consecutive,          \* Current turn consecutive no-content retries counter
  receivedContent,      \* Current attempt receivedContent flag
  aborted,              \* AbortSignal.aborted
  outcome,              \* Current attempt LLMOutcome.status
  turnCalls,            \* tool_calls streamed in current runTurn
  inFlightTools,        \* Approved tools currently running in executeOne
  turnOutputs,          \* Complete tool_call_outputs collected in runTurn
  uncommittedCalls,     \* Ghost set: tool_calls emitted by any non-completed attempt in this context
  midTask,              \* Whether compaction started mid-Task (turn.toolOutputs.length > 0)
  nextCallId            \* Fresh monotonic tool_call ID generator

vars == <<
  phase, trace, pendingTraceRotation,
  mmspCommitted, mmspAnswered, mmspOrphan, mmspTurns,
  nextInputTools, turnCount, attempts, consecutive,
  receivedContent, aborted, outcome,
  turnCalls, inFlightTools, turnOutputs, uncommittedCalls,
  midTask, nextCallId
>>

(* =========================================================================
 * Pure TLA+ translation of closingCompaction (packages/amsp/src/records/context-state.ts)
 * and resumeTrace (packages/core/src/trace/resume.ts)
 * ========================================================================= *)

(* Index of the closing compaction_end("completed"), or 0 if not closed.
   Matches closingCompaction(messages) in context-state.ts:34-47. *)
RECURSIVE ClosingCompactionIdx(_, _)
ClosingCompactionIdx(tr, i) ==
  IF i = 0 THEN 0
  ELSE IF tr[i] = RecReqBegin THEN 0
  ELSE IF tr[i][1] = "compaction_end" THEN
    IF tr[i][2] = "completed" THEN i ELSE 0
  ELSE ClosingCompactionIdx(tr, i - 1)

(* Drop an uncommitted round in resumeTrace (resume.ts:436-448). *)
DropUncommitted(st) ==
  LET keepCompactPrompt == IF st.inCompaction THEN FALSE ELSE st.snapCompactPrompt
  IN [st EXCEPT
        !.pendingTools         = st.snapTools \cup st.pendingTools,
        !.pendingCompactPrompt = keepCompactPrompt \/ st.pendingCompactPrompt,
        !.snapTools            = {},
        !.snapCompactPrompt    = FALSE,
        !.outputs              = {},
        !.inRequest            = FALSE]

(* Single record step in resumeTrace's turn-by-turn loop (resume.ts:450-547). *)
ResumeStep(st, rec) ==
  CASE rec[1] = "user_text" -> st
    [] rec[1] = "compact_prompt" ->
         \* resume.ts:524: every user complete model message is pushed into pending
         [st EXCEPT !.pendingCompactPrompt = TRUE]
    [] rec[1] = "tool_out" ->
         \* resume.ts:524: tool_call_output is a user complete model message
         [st EXCEPT !.pendingTools = @ \cup {rec[2]}]
    [] rec[1] = "tool_call" ->
         \* resume.ts:526: assistant messages inside a request enter outputs
         IF st.inRequest
         THEN [st EXCEPT !.outputs = @ \cup {rec[2]}]
         ELSE st
    [] rec[1] = "compaction_begin" ->
         \* resume.ts:535-536
         [st EXCEPT !.inCompaction = TRUE, !.danglingCompaction = TRUE]
    [] rec[1] = "compaction_end" ->
         \* resume.ts:538-539
         [st EXCEPT !.inCompaction = FALSE, !.danglingCompaction = FALSE]
    [] rec[1] = "request_begin" ->
         \* resume.ts:453-460
         LET base == IF st.inRequest THEN DropUncommitted(st) ELSE st
         IN [base EXCEPT
               !.inRequest            = TRUE,
               !.snapTools            = base.pendingTools,
               !.snapCompactPrompt    = base.pendingCompactPrompt,
               !.pendingTools         = {},
               !.pendingCompactPrompt = FALSE,
               !.outputs              = {}]
    [] rec[1] = "request_end" ->
         \* resume.ts:462-515
         IF rec[2] = "completed" THEN
           LET eligible == { id \in st.snapTools : id \in st.committed /\ id \notin st.answered }
               \* resume.ts:481-485 backfills any committed unanswered id before pushing eligible
               newAnswered == st.committed
           IN [st EXCEPT
                 !.answered          = newAnswered,
                 !.committed         = st.committed \cup st.outputs,
                 !.snapTools         = {},
                 !.snapCompactPrompt = FALSE,
                 !.outputs           = {},
                 !.inRequest         = FALSE]
         ELSE
           DropUncommitted(st)
    [] OTHER -> st

RECURSIVE ResumeFold(_, _, _)
ResumeFold(tr, i, st) ==
  IF i > Len(tr) THEN st
  ELSE ResumeFold(tr, i + 1, ResumeStep(st, tr[i]))

InitResumeAcc == [
  committed            |-> {},
  answered             |-> {},
  pendingTools         |-> {},
  pendingCompactPrompt |-> FALSE,
  snapTools            |-> {},
  snapCompactPrompt    |-> FALSE,
  outputs              |-> {},
  inRequest            |-> FALSE,
  inCompaction         |-> FALSE,
  danglingCompaction   |-> FALSE
]

(* Full resumeTrace(trace) evaluation (resume.ts:340-625). *)
ResumeTrace(tr) ==
  LET closeIdx == ClosingCompactionIdx(tr, Len(tr))
  IN IF closeIdx > 0 THEN
       \* File closed by completed compaction (resume.ts:375-406).
       \* inputBehind filters toolCallOutputId(msg) === null (resume.ts:361).
       [
         closed             |-> TRUE,
         committed          |-> {},
         answered           |-> {},
         carryTools         |-> {},
         carryCompactPrompt |-> \E j \in (closeIdx + 1)..Len(tr) : tr[j] = RecCompactPrompt,
         danglingCompaction |-> FALSE
       ]
     ELSE
       LET folded == ResumeFold(tr, 1, InitResumeAcc)
           \* resume.ts:550: file ends mid-request -> treat as uncommitted
           settled == IF folded.inRequest THEN DropUncommitted(folded) ELSE folded
           \* resume.ts:558-561: eligibility filter
           filtered == { id \in settled.pendingTools :
                           id \in settled.committed /\ id \notin settled.answered }
           \* resume.ts:567-576: pairing backfill
           backfill == settled.committed \ (settled.answered \cup filtered)
       IN [
         closed             |-> FALSE,
         committed          |-> settled.committed,
         answered           |-> settled.answered,
         carryTools         |-> filtered \cup backfill,
         carryCompactPrompt |-> settled.pendingCompactPrompt,
         danglingCompaction |-> settled.danglingCompaction
       ]

(* True iff the current Trace file has an unmatched compaction_begin. *)
RECURSIVE HasUnclosedCompactionAt(_, _, _)
HasUnclosedCompactionAt(tr, i, open) ==
  IF i > Len(tr) THEN open
  ELSE IF tr[i] = RecCompBegin THEN HasUnclosedCompactionAt(tr, i + 1, TRUE)
  ELSE IF tr[i][1] = "compaction_end" THEN HasUnclosedCompactionAt(tr, i + 1, FALSE)
  ELSE HasUnclosedCompactionAt(tr, i + 1, open)

HasUnclosedCompaction(tr) == HasUnclosedCompactionAt(tr, 1, FALSE)

(* =========================================================================
 * Initial State & Transitions (packages/core/src/engine/context-engine.ts)
 * ========================================================================= *)

Init ==
  /\ phase = "Init"
  /\ trace = << >>
  /\ pendingTraceRotation = FALSE
  /\ mmspCommitted = {}
  /\ mmspAnswered = {}
  /\ mmspOrphan = FALSE
  /\ mmspTurns = 0
  /\ nextInputTools = {}
  /\ turnCount = 0
  /\ attempts = 0
  /\ consecutive = 0
  /\ receivedContent = FALSE
  /\ aborted = FALSE
  /\ outcome = "none"
  /\ turnCalls = {}
  /\ inFlightTools = {}
  /\ turnOutputs = {}
  /\ uncommittedCalls = {}
  /\ midTask = FALSE
  /\ nextCallId = 1

(* Write initial user Prompt and enter the turn loop (context-engine.ts:787-838). *)
StartRun ==
  /\ phase = "Init"
  /\ trace' = Append(trace, RecUser)
  /\ phase' = "TurnReady"
  /\ UNCHANGED << pendingTraceRotation, mmspCommitted, mmspAnswered, mmspOrphan,
                  mmspTurns, nextInputTools, turnCount, attempts, consecutive,
                  receivedContent, aborted, outcome, turnCalls, inFlightTools,
                  turnOutputs, uncommittedCalls, midTask, nextCallId >>

(* Begin a new turn (context-engine.ts:844-890). *)
StartTurn ==
  /\ phase = "TurnReady"
  /\ IF turnCount >= MaxTurns THEN
       \* max_turns guard (context-engine.ts:844-855): pending tool outputs held as carry-over
       /\ phase' = "Ended"
       /\ UNCHANGED << trace, pendingTraceRotation, mmspCommitted, mmspAnswered,
                       mmspOrphan, mmspTurns, nextInputTools, turnCount, attempts,
                       consecutive, receivedContent, aborted, outcome, turnCalls,
                       inFlightTools, turnOutputs, uncommittedCalls, midTask, nextCallId >>
     ELSE
       /\ turnCount' = turnCount + 1
       /\ attempts' = 0
       /\ consecutive' = 0
       /\ receivedContent' = FALSE
       /\ outcome' = "none"
       /\ turnCalls' = {}
       /\ inFlightTools' = {}
       /\ turnOutputs' = {}
       /\ trace' = Append(trace, RecReqBegin)
       /\ phase' = "Streaming"
       /\ UNCHANGED << pendingTraceRotation, mmspCommitted, mmspAnswered, mmspOrphan,
                       mmspTurns, nextInputTools, aborted, uncommittedCalls,
                       midTask, nextCallId >>

(* Model streams text/thinking without a tool call (sets receivedContent, context-engine.ts:1484). *)
StreamText ==
  /\ phase = "Streaming"
  /\ ~receivedContent
  /\ receivedContent' = TRUE
  /\ UNCHANGED << phase, trace, pendingTraceRotation, mmspCommitted, mmspAnswered,
                  mmspOrphan, mmspTurns, nextInputTools, turnCount, attempts,
                  consecutive, aborted, outcome, turnCalls, inFlightTools,
                  turnOutputs, uncommittedCalls, midTask, nextCallId >>

(* Model streams a complete tool_call and decideAndRun approves ("allow") it concurrently
   (context-engine.ts:1511-1542, 1610-1615). *)
StreamToolCallAllow ==
  /\ phase = "Streaming"
  /\ nextCallId <= MaxCalls
  /\ ~aborted
  /\ LET c == nextCallId
     IN /\ trace' = Append(trace, RecToolCall(c))
        /\ turnCalls' = turnCalls \cup {c}
        /\ inFlightTools' = inFlightTools \cup {c}
        /\ nextCallId' = nextCallId + 1
        /\ receivedContent' = TRUE
  /\ UNCHANGED << phase, pendingTraceRotation, mmspCommitted, mmspAnswered, mmspOrphan,
                  mmspTurns, nextInputTools, turnCount, attempts, consecutive,
                  aborted, outcome, turnOutputs, uncommittedCalls, midTask >>

(* Model streams a complete tool_call and decideAndRun denies it immediately
   (context-engine.ts:1617-1629). *)
StreamToolCallDeny ==
  /\ phase = "Streaming"
  /\ nextCallId <= MaxCalls
  /\ ~aborted
  /\ LET c == nextCallId
     IN /\ trace' = trace \o << RecToolCall(c), RecToolOut(c) >>
        /\ turnCalls' = turnCalls \cup {c}
        /\ turnOutputs' = turnOutputs \cup {c}
        /\ nextCallId' = nextCallId + 1
        /\ receivedContent' = TRUE
  /\ UNCHANGED << phase, pendingTraceRotation, mmspCommitted, mmspAnswered, mmspOrphan,
                  mmspTurns, nextInputTools, turnCount, attempts, consecutive,
                  aborted, outcome, inFlightTools, uncommittedCalls, midTask >>

(* Model streams a complete tool_call AFTER signal.aborted fired: recorded in turnCalls,
   not dispatched (context-engine.ts:1515-1519). *)
StreamToolCallWhileAborted ==
  /\ phase = "Streaming"
  /\ nextCallId <= MaxCalls
  /\ aborted
  /\ LET c == nextCallId
     IN /\ trace' = Append(trace, RecToolCall(c))
        /\ turnCalls' = turnCalls \cup {c}
        /\ nextCallId' = nextCallId + 1
        /\ receivedContent' = TRUE
  /\ UNCHANGED << phase, pendingTraceRotation, mmspCommitted, mmspAnswered, mmspOrphan,
                  mmspTurns, nextInputTools, turnCount, attempts, consecutive,
                  aborted, outcome, inFlightTools, turnOutputs, uncommittedCalls, midTask >>

(* Concurrent executeOne finishes BEFORE request_end (context-engine.ts:1646-1699). *)
ToolFinishWhileStreaming(c) ==
  /\ phase = "Streaming"
  /\ c \in inFlightTools
  /\ inFlightTools' = inFlightTools \ {c}
  /\ turnOutputs' = turnOutputs \cup {c}
  /\ trace' = Append(trace, RecToolOut(c))
  /\ UNCHANGED << phase, pendingTraceRotation, mmspCommitted, mmspAnswered, mmspOrphan,
                  mmspTurns, nextInputTools, turnCount, attempts, consecutive,
                  receivedContent, aborted, outcome, turnCalls, uncommittedCalls,
                  midTask, nextCallId >>

(* User abort signal fires mid-stream (context-engine.ts:909, 1519, 1606). *)
AbortDuringStream ==
  /\ phase = "Streaming"
  /\ ~aborted
  /\ aborted' = TRUE
  /\ UNCHANGED << phase, trace, pendingTraceRotation, mmspCommitted, mmspAnswered,
                  mmspOrphan, mmspTurns, nextInputTools, turnCount, attempts,
                  consecutive, receivedContent, outcome, turnCalls, inFlightTools,
                  turnOutputs, uncommittedCalls, midTask, nextCallId >>

(* LLM stream finishes with outcome = "completed": MMSP commits input + toolCalls
   (context-engine.ts:1425-1480). Can still race with signal.aborted (Case A). *)
StreamFinishCompleted ==
  /\ phase = "Streaming"
  /\ LET badInput == ~(nextInputTools \subseteq (mmspCommitted \ mmspAnswered))
     IN /\ mmspOrphan' = (mmspOrphan \/ badInput)
        /\ mmspAnswered' = mmspAnswered \cup nextInputTools
        /\ mmspCommitted' = mmspCommitted \cup turnCalls
        /\ mmspTurns' = IF mmspTurns < MaxTurns THEN mmspTurns + 1 ELSE mmspTurns
        /\ outcome' = "completed"
        /\ trace' = Append(trace, RecReqEnd("completed"))
        /\ phase' = IF inFlightTools /= {} THEN "DrainingTools" ELSE "TurnSettled"
  /\ UNCHANGED << pendingTraceRotation, nextInputTools, turnCount, attempts, consecutive,
                  receivedContent, aborted, turnCalls, inFlightTools, turnOutputs,
                  uncommittedCalls, midTask, nextCallId >>

(* LLM stream finishes with retryable / aborted / fatal: MMSP does NOT commit
   (context-engine.ts:858-870, 1425-1480). *)
StreamFinishNonCompleted(st) ==
  /\ phase = "Streaming"
  /\ st \in {"retryable", "aborted", "fatal"}
  /\ (st = "aborted") => aborted
  /\ uncommittedCalls' = uncommittedCalls \cup turnCalls
  /\ outcome' = st
  /\ trace' = Append(trace, RecReqEnd(st))
  /\ phase' = IF inFlightTools /= {} THEN "DrainingTools" ELSE "TurnSettled"
  /\ UNCHANGED << pendingTraceRotation, mmspCommitted, mmspAnswered, mmspOrphan,
                  mmspTurns, nextInputTools, turnCount, attempts, consecutive,
                  receivedContent, aborted, turnCalls, inFlightTools, turnOutputs,
                  midTask, nextCallId >>

(* Concurrent executeOne finishes AFTER request_end while MergeQueue drains
   (context-engine.ts:1552-1558, 1646-1699). *)
ToolFinishAfterRequestEnd(c) ==
  /\ phase = "DrainingTools"
  /\ c \in inFlightTools
  /\ LET remaining == inFlightTools \ {c}
     IN /\ inFlightTools' = remaining
        /\ turnOutputs' = turnOutputs \cup {c}
        /\ trace' = Append(trace, RecToolOut(c))
        /\ phase' = IF remaining = {} THEN "TurnSettled" ELSE "DrainingTools"
  /\ UNCHANGED << pendingTraceRotation, mmspCommitted, mmspAnswered, mmspOrphan,
                  mmspTurns, nextInputTools, turnCount, attempts, consecutive,
                  receivedContent, aborted, outcome, turnCalls, uncommittedCalls,
                  midTask, nextCallId >>

(* runToCompletion handles TurnResult (context-engine.ts:905-1030). *)
SettleTurnAbortOrFatal ==
  /\ phase = "TurnSettled"
  /\ (aborted \/ outcome \in {"aborted", "fatal"})
  /\ attempts' = attempts + 1
  /\ nextInputTools' =
       IF outcome = "completed" THEN
         \* buildCarryOver Case A (context-engine.ts:2207-2228): outputs + backfill for committed turnCalls
         turnOutputs \cup (turnCalls \ turnOutputs)
       ELSE
         \* buildCarryOver Case B (context-engine.ts:2251-2260): keep structured tool_call_outputs from attemptInput
         nextInputTools
  /\ phase' = "Ended"
  /\ UNCHANGED << trace, pendingTraceRotation, mmspCommitted, mmspAnswered, mmspOrphan,
                  mmspTurns, turnCount, consecutive, receivedContent, aborted, outcome,
                  turnCalls, inFlightTools, turnOutputs, uncommittedCalls, midTask, nextCallId >>

SettleTurnCompleted ==
  /\ phase = "TurnSettled"
  /\ ~aborted
  /\ outcome = "completed"
  /\ attempts' = attempts + 1
  /\ phase' = "PostTurn"
  /\ UNCHANGED << trace, pendingTraceRotation, mmspCommitted, mmspAnswered, mmspOrphan,
                  mmspTurns, nextInputTools, turnCount, consecutive, receivedContent,
                  aborted, outcome, turnCalls, inFlightTools, turnOutputs,
                  uncommittedCalls, midTask, nextCallId >>

SettleTurnRetryable ==
  /\ phase = "TurnSettled"
  /\ ~aborted
  /\ outcome = "retryable"
  /\ LET nextAttempts == attempts + 1
         nextConsec   == IF receivedContent THEN 0 ELSE consecutive
     IN IF nextConsec >= MaxReconnects \/ nextAttempts >= MaxTurnAttempts THEN
          \* Exhausted (context-engine.ts:1014-1022): pendingCarryOver = attemptInput
          /\ attempts' = nextAttempts
          /\ consecutive' = nextConsec
          /\ phase' = "Ended"
        ELSE
          \* Enter backoff (context-engine.ts:1023-1024)
          /\ attempts' = nextAttempts
          /\ consecutive' = nextConsec + 1
          /\ phase' = "Backoff"
  /\ UNCHANGED << trace, pendingTraceRotation, mmspCommitted, mmspAnswered, mmspOrphan,
                  mmspTurns, nextInputTools, turnCount, receivedContent, aborted, outcome,
                  turnCalls, inFlightTools, turnOutputs, uncommittedCalls, midTask, nextCallId >>

(* Reconnect backoff completes and issues retry attempt (context-engine.ts:1024, 888). *)
BackoffRetry ==
  /\ phase = "Backoff"
  /\ receivedContent' = FALSE
  /\ outcome' = "none"
  /\ turnCalls' = {}
  /\ inFlightTools' = {}
  /\ turnOutputs' = {}
  /\ trace' = Append(trace, RecReqBegin)
  /\ phase' = "Streaming"
  /\ UNCHANGED << pendingTraceRotation, mmspCommitted, mmspAnswered, mmspOrphan,
                  mmspTurns, nextInputTools, turnCount, attempts, consecutive,
                  aborted, uncommittedCalls, midTask, nextCallId >>

(* User interrupts backoff wait (context-engine.ts:1024-1029). *)
BackoffAbort ==
  /\ phase = "Backoff"
  /\ aborted' = TRUE
  /\ phase' = "Ended"
  /\ UNCHANGED << trace, pendingTraceRotation, mmspCommitted, mmspAnswered, mmspOrphan,
                  mmspTurns, nextInputTools, turnCount, attempts, consecutive,
                  receivedContent, outcome, turnCalls, inFlightTools, turnOutputs,
                  uncommittedCalls, midTask, nextCallId >>

(* Post-turn without compaction: either end Task or continue to next turn with toolOutputs
   (context-engine.ts:1035, 1122-1131). *)
PostTurnContinueOrEnd ==
  /\ phase = "PostTurn"
  /\ IF turnOutputs = {} THEN
       /\ nextInputTools' = {}
       /\ phase' = "Ended"
     ELSE
       /\ nextInputTools' = turnOutputs
       /\ phase' = "TurnReady"
  /\ UNCHANGED << trace, pendingTraceRotation, mmspCommitted, mmspAnswered, mmspOrphan,
                  mmspTurns, turnCount, attempts, consecutive, receivedContent,
                  aborted, outcome, turnCalls, inFlightTools, turnOutputs,
                  uncommittedCalls, midTask, nextCallId >>

(* Compaction checkpoint triggers summarize compaction (context-engine.ts:1041-1057, 1862). *)
StartCompaction ==
  /\ phase = "PostTurn"
  /\ mmspTurns > 0
  /\ midTask' = (turnOutputs /= {})
  /\ nextInputTools' = IF turnOutputs /= {} THEN turnOutputs ELSE {}
  /\ trace' = Append(trace, RecCompBegin)
  /\ phase' = "CompactPrompt"
  /\ UNCHANGED << pendingTraceRotation, mmspCommitted, mmspAnswered, mmspOrphan,
                  mmspTurns, turnCount, attempts, consecutive, receivedContent,
                  aborted, outcome, turnCalls, inFlightTools, turnOutputs,
                  uncommittedCalls, nextCallId >>

(* summarizeContext writes compaction Prompt to Trace before checking signal.aborted
   (context-engine.ts:1863). *)
WriteCompactionPrompt ==
  /\ phase = "CompactPrompt"
  /\ trace' = Append(trace, RecCompactPrompt)
  /\ phase' = "CompactPreReq"
  /\ UNCHANGED << pendingTraceRotation, mmspCommitted, mmspAnswered, mmspOrphan,
                  mmspTurns, nextInputTools, turnCount, attempts, consecutive,
                  receivedContent, aborted, outcome, turnCalls, inFlightTools,
                  turnOutputs, uncommittedCalls, midTask, nextCallId >>

(* signal.aborted detected right after prompt write, before runTurn (context-engine.ts:1865-1868, 1948). *)
CompactAbortBeforeRequest ==
  /\ phase = "CompactPreReq"
  /\ aborted' = TRUE
  /\ trace' = Append(trace, RecCompEnd("aborted"))
  /\ phase' = "Ended"
  /\ UNCHANGED << pendingTraceRotation, mmspCommitted, mmspAnswered, mmspOrphan,
                  mmspTurns, nextInputTools, turnCount, attempts, consecutive,
                  receivedContent, outcome, turnCalls, inFlightTools, turnOutputs,
                  uncommittedCalls, midTask, nextCallId >>

(* Compaction starts its LLM request (context-engine.ts:1869). *)
CompactStartRequest ==
  /\ phase = "CompactPreReq"
  /\ trace' = Append(trace, RecReqBegin)
  /\ phase' = "CompactReq"
  /\ UNCHANGED << pendingTraceRotation, mmspCommitted, mmspAnswered, mmspOrphan,
                  mmspTurns, nextInputTools, turnCount, attempts, consecutive,
                  receivedContent, aborted, outcome, turnCalls, inFlightTools,
                  turnOutputs, uncommittedCalls, midTask, nextCallId >>

(* Compaction request completes with summary: MMSP commits folded tool outputs, pending becomes []
   (context-engine.ts:1883-1906). *)
CompactReqCompleted ==
  /\ phase = "CompactReq"
  /\ LET badInput == ~(nextInputTools \subseteq (mmspCommitted \ mmspAnswered))
     IN /\ mmspOrphan' = (mmspOrphan \/ badInput)
        /\ mmspAnswered' = mmspAnswered \cup nextInputTools
        /\ nextInputTools' = {}
        /\ trace' = Append(trace, RecReqEnd("completed"))
        /\ phase' = "CompactRotating"
  /\ UNCHANGED << pendingTraceRotation, mmspCommitted, mmspTurns, turnCount,
                  attempts, consecutive, receivedContent, aborted, outcome,
                  turnCalls, inFlightTools, turnOutputs, uncommittedCalls,
                  midTask, nextCallId >>

(* Compaction request aborted by user: keeps old context & folded pending (context-engine.ts:1879-1881, 1948). *)
CompactReqAborted ==
  /\ phase = "CompactReq"
  /\ aborted' = TRUE
  /\ trace' = trace \o << RecReqEnd("aborted"), RecCompEnd("aborted") >>
  /\ phase' = "Ended"
  /\ UNCHANGED << pendingTraceRotation, mmspCommitted, mmspAnswered, mmspOrphan,
                  mmspTurns, nextInputTools, turnCount, attempts, consecutive,
                  receivedContent, outcome, turnCalls, inFlightTools, turnOutputs,
                  uncommittedCalls, midTask, nextCallId >>

(* Compaction request fails (fatal/exhausted): falls back to hand-off note and rotates
   (context-engine.ts:1927-1965). *)
CompactReqFailedFallback ==
  /\ phase = "CompactReq"
  /\ trace' = Append(trace, RecReqEnd("fatal"))
  /\ phase' = "CompactRotating"
  /\ UNCHANGED << pendingTraceRotation, mmspCommitted, mmspAnswered, mmspOrphan,
                  mmspTurns, nextInputTools, turnCount, attempts, consecutive,
                  receivedContent, aborted, outcome, turnCalls, inFlightTools,
                  turnOutputs, uncommittedCalls, midTask, nextCallId >>

(* rotate() fails to open next context: writes compaction_end("fatal"), keeps old context & pending
   (context-engine.ts:2095-2100, 1966-1968). *)
CompactRotateFailed ==
  /\ phase = "CompactRotating"
  /\ trace' = Append(trace, RecCompEnd("fatal"))
  /\ phase' = "Ended"
  /\ UNCHANGED << pendingTraceRotation, mmspCommitted, mmspAnswered, mmspOrphan,
                  mmspTurns, nextInputTools, turnCount, attempts, consecutive,
                  receivedContent, aborted, outcome, turnCalls, inFlightTools,
                  turnOutputs, uncommittedCalls, midTask, nextCallId >>

(* rotate() succeeds: writes compaction_end("completed"), adopts fresh context
   (context-engine.ts:2101-2150, 1064-1082). *)
CompactRotateSucceeded ==
  /\ phase = "CompactRotating"
  /\ mmspCommitted' = {}
  /\ mmspAnswered' = {}
  /\ mmspTurns' = 0
  /\ uncommittedCalls' = {}
  /\ nextInputTools' = {}
  /\ IF ~midTask THEN
       \* Task boundary: deferred Trace rotation stays pending; old Trace ends with compaction_end("completed")
       /\ trace' = Append(trace, RecCompEnd("completed"))
       /\ pendingTraceRotation' = TRUE
       /\ phase' = "Ended"
     ELSE
       \* Mid-Task: openPendingContext() rotates Trace immediately and continues in new context
       /\ trace' = << RecUser >>
       /\ pendingTraceRotation' = FALSE
       /\ phase' = "TurnReady"
  /\ UNCHANGED << mmspOrphan, turnCount, attempts, consecutive, receivedContent,
                  aborted, outcome, turnCalls, inFlightTools, turnOutputs,
                  midTask, nextCallId >>

(* Terminal stuttering step so valid end states do not trigger false deadlock. *)
Done ==
  /\ phase = "Ended"
  /\ UNCHANGED vars

Next ==
  \/ StartRun
  \/ StartTurn
  \/ StreamText
  \/ StreamToolCallAllow
  \/ StreamToolCallDeny
  \/ StreamToolCallWhileAborted
  \/ \E c \in CallIds : ToolFinishWhileStreaming(c)
  \/ AbortDuringStream
  \/ StreamFinishCompleted
  \/ \E st \in {"retryable", "aborted", "fatal"} : StreamFinishNonCompleted(st)
  \/ \E c \in CallIds : ToolFinishAfterRequestEnd(c)
  \/ SettleTurnAbortOrFatal
  \/ SettleTurnCompleted
  \/ SettleTurnRetryable
  \/ BackoffRetry
  \/ BackoffAbort
  \/ PostTurnContinueOrEnd
  \/ StartCompaction
  \/ WriteCompactionPrompt
  \/ CompactAbortBeforeRequest
  \/ CompactStartRequest
  \/ CompactReqCompleted
  \/ CompactReqAborted
  \/ CompactReqFailedFallback
  \/ CompactRotateFailed
  \/ CompactRotateSucceeded
  \/ Done

Spec == Init /\ [][Next]_vars

(* =========================================================================
 * Invariants (the 4 agreed properties)
 * ========================================================================= *)

(* 1a. Live engine tool pairing: MMSP never receives an orphan/duplicate tool output,
   and whenever the engine is ready to send a turn or settled at exit, nextInputTools
   matches the exact set of committed-but-unanswered tool_calls. *)
LiveToolPairing ==
  /\ ~mmspOrphan
  /\ (phase \in {"TurnReady", "Ended", "Backoff"}) =>
       (nextInputTools = mmspCommitted \ mmspAnswered)

(* 1b. Crash-recovery tool pairing: crashing at ANY atomic step and running resumeTrace(trace)
   always yields structurally valid pairing:
     - when context is open: carryTools == committed \ answered (every committed call paired,
       zero orphan tool_call_outputs, zero duplicates);
     - when context is closed: carryTools == {} (no old tool outputs leak to next context). *)
ResumeToolPairing ==
  LET r == ResumeTrace(trace)
  IN IF r.closed
     THEN r.carryTools = {}
     ELSE /\ r.answered \subseteq r.committed
          /\ r.carryTools = r.committed \ r.answered

(* 2. Uncommitted attempt isolation: no tool_call from a retryable/aborted/fatal attempt
   ever enters MMSP committed calls, nor replayed committed calls, nor replayed carryTools. *)
UncommittedNeverCommitted ==
  LET r == ResumeTrace(trace)
  IN /\ uncommittedCalls \cap mmspCommitted = {}
     /\ uncommittedCalls \cap r.committed = {}
     /\ uncommittedCalls \cap r.carryTools = {}

(* 3. Compaction crash safety:
   - whenever current Trace has an unclosed compaction span, resumeTrace flags danglingCompaction;
   - compaction's internal prompt NEVER leaks into resumeTrace.carryOver. *)
CompactionCrashSafety ==
  LET r == ResumeTrace(trace)
  IN /\ HasUnclosedCompaction(trace) => r.danglingCompaction
     /\ ~r.carryCompactPrompt

(* 4. Retry termination bound: attempts never exceeds MaxTurnAttempts, and consecutive
   never exceeds MaxReconnects, even when receivedContent resets consecutive. *)
RetryBounded ==
  /\ attempts <= MaxTurnAttempts
  /\ consecutive <= MaxReconnects

=============================================================================
