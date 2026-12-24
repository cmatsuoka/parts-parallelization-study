------------------------------ MODULE SlotCore ------------------------------
(***************************************************************************)
(* The slot executor, independent of any particular plan.                  *)
(*                                                                         *)
(* A plan is given as N actions, identified by their plan index 1..N, a   *)
(* set of resources Res, a read set Reads(i) and a write set Writes(i)    *)
(* per action, and the prerequisites Prereq(i) the executor obeys.  The   *)
(* executor has `Slots` slots; an action may start when a slot is free    *)
(* and all its prerequisites have completed.                              *)
(*                                                                         *)
(* Actions are NOT atomic: an action reads its inputs when it starts and   *)
(* writes its outputs when it finishes.  This is what exposes read/write   *)
(* races that an atomic model would hide.                                  *)
(*                                                                         *)
(* Resource contents are uninterpreted.  The state records, per resource, *)
(* the index of its last writer (`val`), and per completed action, the    *)
(* writer of every resource it read (`rf`, the reads-from relation).  If  *)
(* two executions agree on `rf` and on the final writers, then by          *)
(* induction over the plan they agree on every resource's content under   *)
(* *every* interpretation of the actions (any plugin, any scriptlet) --    *)
(* provided the declared read/write footprints over-approximate the real  *)
(* ones.  Footprint soundness is the assumption the proof rests on.       *)
(*                                                                         *)
(* Instantiated by SlotExecutor.tla (hand-written plans) and by the        *)
(* modules slot_conformance.py generates from the real sequencer.          *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
  N,          \* number of actions in the plan
  Res,        \* the shared and per-part resources
  Reads(_),   \* Reads(i): resources action i reads
  Writes(_),  \* Writes(i): resources action i writes
  Prereq(_),  \* Prereq(i): plan indices that must complete before i starts
  Slots,      \* number of execution slots, >= 1
  Policy,     \* "lowest": dispatch the lowest-index ready action
              \* "any":    dispatch any ready action
  Fails       \* set of plan indices whose execution fails

ASSUME Slots \in Nat \ {0}
ASSUME Policy \in {"lowest", "any"}

Idx == 1..N

Conflict(i, j) ==
  \/ Writes(i) \cap (Reads(j) \cup Writes(j)) /= {}
  \/ Reads(i) \cap Writes(j) /= {}

(***************************************************************************)
(* The serial baseline as a pure fold over the plan, restricted to a set  *)
(* of completed indices.                                                   *)
(***************************************************************************)
\* Writer 0 stands for the initial content.  A fold state is
\* <<last writer per resource, reads-from per action>>.
NoRF == [x \in {} |-> 0]
Init0 == << [r \in Res |-> 0], [i \in Idx |-> NoRF] >>
Apply(v, i) == << [r \in Res |-> IF r \in Writes(i) THEN i ELSE v[1][r]],
                  [v[2] EXCEPT ![i] = [x \in Reads(i) |-> v[1][x]]] >>
RECURSIVE Fold(_, _)
Fold(S, k) == IF k = 0 THEN Init0
              ELSE LET v == Fold(S, k - 1) IN IF k \in S THEN Apply(v, k) ELSE v

\* `started` is a set, not a sequence: a start-order history would make
\* every interleaving a distinct state.
VARIABLES val, rf, snap, running, done, failed, started
vars == <<val, rf, snap, running, done, failed, started>>

\* After a failure, drain only actions that the serial run would also run.
Limit == IF failed = {} THEN N + 1
         ELSE CHOOSE m \in failed : \A f \in failed : m <= f
Ready == { i \in Idx : i \notin started /\ i < Limit /\ Prereq(i) \subseteq done }

TypeOK == running \subseteq started /\ started \subseteq Idx /\ done \subseteq Idx /\ failed \subseteq Idx

Init == /\ val = Init0[1]
        /\ rf = Init0[2]
        /\ snap = [i \in Idx |-> NoRF]
        /\ running = {} /\ done = {} /\ failed = {}
        /\ started = {}

Start(i) ==
  /\ i \in Ready
  /\ Cardinality(running) < Slots
  /\ Policy = "lowest" => \A j \in Ready : i <= j
  /\ snap' = [snap EXCEPT ![i] = [x \in Reads(i) |-> val[x]]]
  /\ running' = running \cup {i}
  /\ started' = started \cup {i}
  /\ UNCHANGED <<val, rf, done, failed>>

Finish(i) ==
  /\ i \in running
  /\ running' = running \ {i}
  /\ IF i \in Fails
     THEN /\ failed' = failed \cup {i}
          /\ UNCHANGED <<val, rf, done>>
     ELSE /\ val' = [r \in Res |-> IF r \in Writes(i) THEN i ELSE val[r]]
          /\ rf' = [rf EXCEPT ![i] = snap[i]]
          /\ done' = done \cup {i}
          /\ UNCHANGED failed
  \* The snapshot is only needed while running; clearing it keeps the
  \* state space small.
  /\ snap' = [snap EXCEPT ![i] = NoRF]
  /\ UNCHANGED started

Terminated == running = {} /\ Ready = {}

Next == \E i \in Idx : Start(i) \/ Finish(i)

\* No stuttering step at termination and no fairness: the configurations
\* disable TLC's deadlock report and instead check NoStuckState, i.e. that
\* every state without a successor is a proper termination.  This is a safety
\* check, not a liveness proof: Spec permits stuttering forever.  Eventual
\* termination requires an additional progress assumption and proof.
Spec == Init /\ [][Next]_vars

(***************************************************************************)
(* Properties                                                              *)
(***************************************************************************)
\* Every prerequisite points backwards in the plan: the plan is a linear
\* extension of the prerequisite DAG, so the DAG is acyclic and Slots = 1
\* can always reproduce the plan.
PrereqBackward == \A i \in Idx : Prereq(i) \subseteq 1..(i-1)

\* At every quiescent point the trees equal the serial fold over what ran.
QuiescentConverges == running = {} => <<val, rf>> = Fold(done, N)

\* A successful run ends in exactly the serial result.
Converges == (Terminated /\ failed = {}) => (done = Idx /\ <<val, rf>> = Fold(Idx, N))

\* A failing run reports the same first failure as the serial run, and
\* everything the serial run completed before it has completed.
MinFails == CHOOSE m \in Fails : \A f \in Fails : m <= f
SameFailure ==
  (Terminated /\ Fails \cap Idx /= {}) =>
     /\ failed /= {} /\ Limit = MinFails
     /\ 1..(MinFails - 1) \subseteq done

\* One slot with lowest-index dispatch runs exactly today's order: the
\* started set is always a prefix of the plan, so each start is the next
\* plan index.
SerialTrace == (Slots = 1 /\ Policy = "lowest") =>
                 started = 1..Cardinality(started)

NoStuckState == (~ENABLED Next) => Terminated

\* Static sufficiency: every earlier conflicting action is a prerequisite,
\* directly or transitively.  Zero-arity, so TLC evaluates it once.
Anc[i \in Idx] == Prereq(i) \cup UNION {Anc[j] : j \in Prereq(i)}
Sufficient == \A i \in Idx : \A j \in 1..(i-1) : Conflict(j, i) => j \in Anc[i]
=============================================================================
