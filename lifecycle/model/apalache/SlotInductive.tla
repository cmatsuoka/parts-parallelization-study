---- MODULE SlotInductive ----
(***************************************************************************)
(* An Apalache-checkable transcription of SlotCore.tla for two concrete    *)
(* plans, with and without a failed action.                                *)
(*                                                                         *)
(* Apalache does not support recursive operators, so the recursive Fold    *)
(* and Anc are replaced by the equivalent non-recursive definitions        *)
(* (AFold, and the closure-form Sufficient, checked against the original  *)
(* Sufficient by TLC).  TranscriptionCheck.tla checks with TLC that AFold  *)
(* agrees with Fold on every reachable state of the hand plans.             *)
(*                                                                         *)
(* Plan = "base" is a six-action plan: two independent BUILD actions, two  *)
(* serialised STAGE actions, two serialised PRIME actions.  Plan =         *)
(* "overlay" adds overlay actions and an overlay-viewer BUILD, and an      *)
(* eight-action plan.  FailAt is the plan index whose action fails (0:     *)
(* none); after it fails, only actions before it can still start, as in   *)
(* SlotCore's drain policy.                                                *)
(*                                                                         *)
(* Planner = TRUE uses sequencer-only edges and drops the Sufficient      *)
(* guard, as a negative control showing that the invariant is not         *)
(* vacuous.                                                                *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
  \* @type: Bool;
  Planner,  \* TRUE: sequencer-only edges (negative control)
  \* @type: Str;
  Plan,     \* "base" or "overlay"
  \* @type: Int;
  FailAt    \* 0: no failure; otherwise the plan index that fails

ASSUME Plan \in {"base", "overlay"}

N == IF Plan = "base" THEN 6 ELSE 8
Res == {"install:a", "install:b", "stage", "prime", "overlay", "src:a"}

\* @type: Seq(Set(Str));
RD == CASE Plan = "base" ->
        << {"install:a", "stage"},
           {"install:b", "stage"},
           {"install:a", "install:b", "stage"},
           {"install:a", "install:b", "stage"},
           {"stage", "prime"},
           {"stage", "prime"} >>
      [] Plan = "overlay" ->
        << {"install:a", "stage"},                         \* BUILD a
           {"overlay", "src:a"},                           \* OVERLAY a
           {"install:b", "stage"},                         \* BUILD b
           {"install:a", "stage", "overlay"},               \* BUILD a, viewer
           {"install:a", "install:b", "stage", "overlay"},  \* STAGE
           {"install:a", "install:b", "stage"},             \* STAGE
           {"stage", "prime"},                             \* PRIME
           {"stage", "prime"} >>                           \* PRIME
      [] OTHER -> <<>>

\* @type: Seq(Set(Str));
WR == CASE Plan = "base" ->
        << {"install:a"}, {"install:b"}, {"stage"}, {"stage"},
           {"prime"}, {"prime"} >>
      [] Plan = "overlay" ->
        << {"install:a"}, {"overlay"}, {"install:b"},
           {"install:a", "overlay"}, {"stage"}, {"stage"},
           {"prime"}, {"prime"} >>
      [] OTHER -> <<>>

\* @type: Seq(Set(Int));
\* Conflict-edge prerequisites: every earlier conflicting action.
PRc == CASE Plan = "base" ->
         << {}, {}, {1, 2}, {1, 2, 3}, {3, 4}, {3, 4, 5} >>
       [] Plan = "overlay" ->
         << {}, {}, {}, {1, 2}, {1, 2, 3, 4}, {1, 2, 3, 4, 5},
            {5, 6}, {5, 6, 7} >>
       [] OTHER -> <<>>

\* @type: Seq(Set(Int));
\* Sequencer-only prerequisites: the step lattice and `after` edges.
PRp == CASE Plan = "base" ->
         << {}, {}, {1}, {2}, {3}, {4} >>
       [] Plan = "overlay" ->
         << {}, {}, {}, {}, {1, 3}, {1, 3}, {5, 6}, {5, 6} >>
       [] OTHER -> <<>>

Reads(i) == RD[i]
Writes(i) == WR[i]
Prereq(i) == IF Planner THEN PRp[i] ELSE PRc[i]
Slots == 3
Policy == "any"
Fails == IF FailAt = 0 THEN {} ELSE {FailAt}

Idx == 1..N

Conflict(i, j) ==
  \/ Writes(i) \cap (Reads(j) \cup Writes(j)) /= {}
  \/ Reads(i) \cap Writes(j) /= {}

\* @type: Str -> Int;
NoRF == [x \in Res |-> 0]
\* @type: Set(Int) => Int;
Max(S) == CHOOSE m \in S : \A k \in S : k <= m
\* @type: (Set(Int), Str) => Int;
LastWriter(S, x) == Max((S \cap {j \in Idx : x \in Writes(j)}) \cup {0})
\* @type: Set(Int) => <<Str -> Int, Int -> (Str -> Int)>>;
AFold(S) ==
  << [x \in Res |-> LastWriter(S, x)],
     [i \in Idx |-> IF i \in S
                    THEN [x \in Res |-> IF x \in Reads(i)
                                           THEN LastWriter(S \cap {j \in Idx : j < i}, x)
                                           ELSE 0]
                    ELSE NoRF] >>

VARIABLES
  \* @type: Str -> Int;
  val,
  \* @type: Int -> (Str -> Int);
  rf,
  \* @type: Int -> (Str -> Int);
  snap,
  \* @type: Set(Int);
  running,
  \* @type: Set(Int);
  done,
  \* @type: Set(Int);
  failed,
  \* @type: Set(Int);
  started
vars == <<val, rf, snap, running, done, failed, started>>

\* After a failure, drain only actions that the serial run would also run.
Limit == IF failed = {} THEN N + 1
         ELSE CHOOSE m \in failed : \A f \in failed : m <= f
Ready == { i \in Idx : i \notin started /\ i < Limit /\ Prereq(i) \subseteq done }

TypeOK == /\ running \subseteq Idx /\ started \subseteq Idx
          /\ done \subseteq Idx /\ failed \subseteq Idx

Init == /\ val = [r \in Res |-> 0]
        /\ rf = [i \in Idx |-> NoRF]
        /\ snap = [i \in Idx |-> NoRF]
        /\ running = {} /\ done = {} /\ failed = {}
        /\ started = {}

Start(i) ==
  /\ i \in Ready
  /\ Cardinality(running) < Slots
  /\ Policy = "lowest" => \A j \in Ready : i <= j
  /\ snap' = [snap EXCEPT ![i] = [x \in Res |-> IF x \in Reads(i) THEN val[x] ELSE 0]]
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
  /\ snap' = [snap EXCEPT ![i] = NoRF]
  /\ UNCHANGED started

Terminated == running = {} /\ Ready = {}

Next == \E i \in Idx : Start(i) \/ Finish(i)

Spec == Init /\ [][Next]_vars

QuiescentConverges == running = {} => <<val, rf>> = AFold(done)

\* Used to show that a failure is reachable: this invariant must be
\* violated when FailAt is set.
NoFailure == failed = {}

\* @type: Int => Set(Int);
AncN(i) ==
  LET S0 == Prereq(i)
      S1 == S0 \cup UNION {Prereq(j) : j \in S0}
      S2 == S1 \cup UNION {Prereq(j) : j \in S1}
      S3 == S2 \cup UNION {Prereq(j) : j \in S2}
      S4 == S3 \cup UNION {Prereq(j) : j \in S3}
      S5 == S4 \cup UNION {Prereq(j) : j \in S4}
  IN S5
Sufficient == \A i \in Idx : \A j \in {jj \in Idx : jj < i} : Conflict(j, i) => j \in AncN(i)

\* The inductive invariant: closed under Next, and it implies
\* QuiescentConverges.  The last conjunct is the key one; the earlier
\* conjuncts are the auxiliary facts its preservation needs.
AJ == /\ TypeOK
      /\ started = running \cup done \cup failed
      /\ running \cap done = {}
      /\ running \cap failed = {}
      /\ \A i \in running : Prereq(i) \subseteq done
      /\ \A i \in done : Prereq(i) \subseteq done
      /\ \A i \in Idx : \A x \in Res \ Reads(i) : snap[i][x] = 0
      /\ \A i \in running : \A x \in Reads(i) : snap[i][x] = val[x]
      /\ (Planner \/ Sufficient) => <<val, rf>> = AFold(done)
\* An assignment-shaped initial predicate for the inductive check:
\* Apalache requires INIT to assign every variable, so enumerate the
\* possible values and constrain them with AJ.
AJInit == /\ val \in [Res -> 0..N]
          /\ rf \in [Idx -> [Res -> 0..N]]
          /\ snap \in [Idx -> [Res -> 0..N]]
          /\ running \in SUBSET Idx
          /\ done \in SUBSET Idx
          /\ failed \in SUBSET Idx
          /\ started \in SUBSET Idx
          /\ AJ
====
