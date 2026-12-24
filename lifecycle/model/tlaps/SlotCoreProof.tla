---- MODULE SlotCoreProof ----
(***************************************************************************)
(* A TLAPS proof of the general theorem of parallelization.md §8.7.2 over  *)
(* SlotCore, in the failure-free case.                                     *)
(*                                                                         *)
(* tlapm rejects RECURSIVE operator definitions, so the serial baseline is *)
(* the non-recursive last-writer form of the fold (AFold, as in             *)
(* apalache/SlotInductive.tla) instead of SlotCore's recursive Fold, and    *)
(* Sufficient is restated as a property of prerequisite-closed sets.  The   *)
(* equivalences with the recursive originals are TLC-checkable per plan    *)
(* (apalache/TranscriptionCheck.tla does this for Fold and Anc).            *)
(*                                                                         *)
(* What is proved: for any plan whose prerequisites are sufficient (every  *)
(* earlier conflicting action is a prerequisite, transitively) and any     *)
(* number of slots and policy, every reachable state satisfies AJ, and     *)
(* every quiescent reachable state equals the serial result over the        *)
(* completed actions.  This is safety, not termination.                     *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, NaturalsInduction, TLAPS

CONSTANTS
  N,          \* number of actions in the plan
  Res,        \* the shared and per-part resources
  Reads(_),   \* Reads(i): resources action i reads
  Writes(_),  \* Writes(i): resources action i writes
  Prereq(_)   \* Prereq(i): plan indices that must complete before i starts

ASSUME NNat == N \in Nat

Idx == 1..N

ASSUME PlanRes == \A k \in Idx : Reads(k) \subseteq Res /\ Writes(k) \subseteq Res

Writers(x) == {j \in Idx : x \in Writes(j)}

LEMMA IdxSubset == Idx \subseteq 0..N
  BY NNat DEF Idx

LEMMA IdxPos == \A k \in Idx : k \in Nat /\ 1 <= k
  BY NNat DEF Idx

Conflict(i, j) ==
  \/ Writes(i) \cap (Reads(j) \cup Writes(j)) /= {}
  \/ Reads(i) \cap Writes(j) /= {}

(***************************************************************************)
(* Max of a set of naturals, and the fact that a nonempty subset of 0..N  *)
(* has one.                                                               *)
(***************************************************************************)
Max(S) == CHOOSE m : m \in S /\ \A k \in S : k <= m

LEMMA MaxExists ==
  ASSUME NEW S \in SUBSET (0..N), S /= {}
  PROVE  \E m \in S : \A k \in S : k <= m
  <1> DEFINE P(n) == \A T \in SUBSET (0..n) : T /= {} => \E m \in T : \A k \in T : k <= m
  <1>1. P(0)
    BY DEF P
  <1>2. \A n \in Nat : P(n) => P(n+1)
    <2>1. ASSUME NEW n \in Nat, P(n)
      PROVE  P(n+1)
      <3>1. ASSUME NEW T \in SUBSET (0..(n+1)), T /= {}
        PROVE  \E m \in T : \A k \in T : k <= m
        <4>1. ASSUME n+1 \in T
          PROVE  \E m \in T : \A k \in T : k <= m
          <5>1. \A k \in T : k <= n+1
            BY <3>1
          <5>2. QED
            BY <4>1, <5>1
        <4>2. ASSUME n+1 \notin T
          PROVE  \E m \in T : \A k \in T : k <= m
          <5>1. T \in SUBSET (0..n)
            BY <3>1, <4>2
          <5>2. QED
            BY <5>1, <3>1, <2>1 DEF P
        <4>3. QED
          BY <4>1, <4>2
      <3>2. QED
        BY <3>1 DEF P
    <2>2. QED
      BY <2>1
  <1>3. \A n \in Nat : P(n)
    BY <1>1, <1>2, NatInduction
  <1>4. QED
    BY <1>3, NNat

LEMMA MaxProperties ==
  ASSUME NEW S \in SUBSET (0..N), S /= {}
  PROVE  /\ Max(S) \in S
         /\ \A k \in S : k <= Max(S)
  <1>1. \E m \in S : \A k \in S : k <= m
    BY MaxExists
  <1>2. QED
    BY <1>1 DEF Max

LastWriter(S, x) == Max((S \cap Writers(x)) \cup {0})

LEMMA LWRange ==
  ASSUME NEW S \in SUBSET Idx, NEW x \in Res
  PROVE  LastWriter(S, x) \in 0..N
  <1>1. (S \cap Writers(x)) \cup {0} \subseteq 0..N
    <2>1. S \subseteq 0..N
      BY IdxSubset
    <2>2. Writers(x) \subseteq 0..N
      BY IdxSubset DEF Writers
    <2>3. 0 \in 0..N
      BY NNat
    <2>4. QED
      BY <2>1, <2>2, <2>3
  <1>2. (S \cap Writers(x)) \cup {0} /= {}
    BY <1>1
  <1>3. QED
    BY <1>1, <1>2, MaxProperties DEF LastWriter

LEMMA LWMembership ==
  ASSUME NEW S \in SUBSET Idx, NEW x \in Res
  PROVE  /\ LastWriter(S, x) = 0 \/ LastWriter(S, x) \in S \cap Writers(x)
         /\ \A j \in S \cap Writers(x) : j <= LastWriter(S, x)
  <1>1. (S \cap Writers(x)) \cup {0} \subseteq 0..N
    <2>1. S \subseteq 0..N
      BY IdxSubset
    <2>2. Writers(x) \subseteq 0..N
      BY IdxSubset DEF Writers
    <2>3. 0 \in 0..N
      BY NNat
    <2>4. QED
      BY <2>1, <2>2, <2>3
  <1>2. (S \cap Writers(x)) \cup {0} /= {}
    BY <1>1
  <1>3. QED
    BY <1>1, <1>2, MaxProperties DEF LastWriter

LEMMA LWEmpty ==
  ASSUME NEW x \in Res
  PROVE  LastWriter({}, x) = 0
  <1>1. ({} \cap Writers(x)) \cup {0} = {0}
    BY DEF Writers
  <1>2. QED
    BY <1>1, NNat, MaxProperties DEF LastWriter

LEMMA ConflictSymmetric ==
  \A i, j \in Idx : Conflict(i, j) <=> Conflict(j, i)
  BY DEF Conflict

DownClosed(T) == \A i \in T : Prereq(i) \subseteq T

DirectConflictPrereqs ==
  \A i \in Idx : \A j \in Idx : j < i /\ Conflict(j, i) => j \in Prereq(i)

(***************************************************************************)
(* The sufficiency hypothesis, in non-recursive form: every set closed    *)
(* under prerequisites that contains i also contains each earlier         *)
(* action that conflicts with i -- i.e. each such action is in the        *)
(* transitive prerequisite closure of i.                                   *)
(***************************************************************************)
Sufficient ==
  \A T \in SUBSET Idx :
    DownClosed(T) =>
      \A i \in T : \A j \in Idx : j < i /\ Conflict(j, i) => j \in T

LEMMA DirectConflictPrereqsSufficient ==
  ASSUME DirectConflictPrereqs
  PROVE Sufficient
  <1>1. \A T \in SUBSET Idx :
          DownClosed(T) =>
            \A i \in T : \A j \in Idx : j < i /\ Conflict(j, i) => j \in T
    <2>1. ASSUME NEW T \in SUBSET Idx, DownClosed(T),
                 NEW i \in T, NEW j \in Idx, j < i, Conflict(j, i)
      PROVE j \in T
      <3>1. j \in Prereq(i)
        BY <2>1 DEF DirectConflictPrereqs
      <3>2. QED
        BY <2>1, <3>1 DEF DownClosed
    <2>2. QED
      BY <2>1
  <1>2. QED
    BY <1>1 DEF Sufficient

LEMMA SufficientElim ==
  ASSUME NEW S0 \in SUBSET Idx, DownClosed(S0), Sufficient,
         NEW i0 \in S0, NEW j0 \in Idx, j0 < i0, Conflict(j0, i0)
  PROVE  j0 \in S0
  BY Sufficient DEF Sufficient

LEMMA LaterConflictImpossible ==
  ASSUME NEW S \in SUBSET Idx, DownClosed(S), Sufficient,
         NEW i \in Idx, NEW j \in S, i \notin S, i < j, Conflict(i, j)
  PROVE  FALSE
  <1>1. Conflict(j, i)
    BY ConflictSymmetric
  <1>2. \A a \in S : \A b \in Idx : b < a /\ Conflict(b, a) => b \in S
    BY Sufficient DEF Sufficient
  <1>3. QED
    BY <1>1, <1>2

(***************************************************************************)
(* Last-writer facts: restricting a set to indices before i does not     *)
(* change the last writer if no writer in the set is >= i; adding i       *)
(* makes it the last writer of everything it writes; and adding i does   *)
(* not change the last writer before another done action j.               *)
(***************************************************************************)
LEMMA LWStable ==
  ASSUME NEW S \in SUBSET Idx, NEW i \in Idx, NEW x \in Res,
         \A j \in S : x \in Writes(j) => j < i
  PROVE  LastWriter(S \cap {j \in Idx : j < i}, x) = LastWriter(S, x)
  <1>1. S \cap {j \in Idx : j < i} \cap Writers(x) = S \cap Writers(x)
    <2>1. S \cap {j \in Idx : j < i} \cap Writers(x)
            \subseteq S \cap Writers(x)
      OBVIOUS
    <2>2. S \cap Writers(x)
            \subseteq S \cap {j \in Idx : j < i} \cap Writers(x)
      BY DEF Writers
    <2>3. QED
      BY <2>1, <2>2
  <1>2. QED
    BY <1>1 DEF LastWriter

LEMMA CutEq ==
  ASSUME NEW S \in SUBSET Idx, NEW i \in Idx
  PROVE  (S \cup {i}) \cap {k \in Idx : k < i} = S \cap {k \in Idx : k < i}
  <1>1. i \notin {k \in Idx : k < i}
    BY Z3
  <1>2. QED
    BY <1>1

LEMMA LWFinish ==
  ASSUME NEW S \in SUBSET Idx, NEW i \in Idx, NEW x \in Res,
         DownClosed(S), Sufficient, Prereq(i) \subseteq S, i \notin S
  PROVE  LastWriter(S \cup {i}, x) = IF x \in Writes(i) THEN i ELSE LastWriter(S, x)
  <1>1. S \cup {i} \subseteq Idx
    OBVIOUS
  <1>2. ASSUME x \in Writes(i) PROVE LastWriter(S \cup {i}, x) = i
    <2>1. i \in (S \cup {i}) \cap Writers(x)
      BY <1>2 DEF Writers
    <2>2. i <= LastWriter(S \cup {i}, x)
      BY <1>1, <2>1, LWMembership
    <2>3. LastWriter(S \cup {i}, x) <= i
      <3>1. ASSUME LastWriter(S \cup {i}, x) > i PROVE FALSE
        <4>1. LastWriter(S \cup {i}, x) \in S
          BY <1>1, LWMembership, <3>1, NNat DEF Idx
        <4>2. LastWriter(S \cup {i}, x) \in Writers(x)
          BY <1>1, <4>1, LWMembership, IdxPos, Z3
        <4>3. Conflict(i, LastWriter(S \cup {i}, x))
          <5>1. x \in Writes(i) \cap Writes(LastWriter(S \cup {i}, x))
            BY <1>2, <4>2 DEF Writers
          <5>2. Writes(i) \cap (Reads(LastWriter(S \cup {i}, x))
                                 \cup Writes(LastWriter(S \cup {i}, x))) /= {}
            BY <5>1
          <5>3. QED
            BY <5>2 DEF Conflict
        <4>4. QED
          BY <4>1, <4>3, <3>1, LaterConflictImpossible
      <3>2. QED
        BY <2>2, <3>1
    <2>4a. LastWriter(S \cup {i}, x) \in Nat
      BY <1>1, NNat, LWRange
    <2>4b. i \in Nat
      BY IdxPos
    <2>4. QED
      BY <2>2, <2>3, <2>4a, <2>4b, Z3
  <1>3. ASSUME x \notin Writes(i) PROVE LastWriter(S \cup {i}, x) = LastWriter(S, x)
    <2>1. (S \cup {i}) \cap Writers(x) = S \cap Writers(x)
      BY <1>3 DEF Writers
    <2>2. QED
      BY <2>1 DEF LastWriter
  <1>4. QED
    BY <1>2, <1>3

LEMMA LWOther ==
  ASSUME NEW S \in SUBSET Idx, NEW i \in Idx, NEW j \in S, NEW x \in Reads(j),
         DownClosed(S), Sufficient, i \notin S
  PROVE  LastWriter((S \cup {i}) \cap {k \in Idx : k < j}, x)
           = LastWriter(S \cap {k \in Idx : k < j}, x)
  <1>1. ASSUME j < i
        PROVE  LastWriter((S \cup {i}) \cap {k \in Idx : k < j}, x)
                 = LastWriter(S \cap {k \in Idx : k < j}, x)
    <2>0. i \notin {k \in Idx : k < j}
      BY <1>1, IdxPos, Z3
    <2>1. (S \cup {i}) \cap {k \in Idx : k < j}
            = S \cap {k \in Idx : k < j}
      BY <2>0
    <2>2. QED
      BY <2>1
  <1>2. ASSUME i < j
        PROVE  LastWriter((S \cup {i}) \cap {k \in Idx : k < j}, x)
                 = LastWriter(S \cap {k \in Idx : k < j}, x)
    <2>1. x \notin Writes(i)
      <3>1. ASSUME x \in Writes(i) PROVE FALSE
        <4>1. Conflict(i, j)
          BY <3>1 DEF Conflict
        <4>2. QED
          BY <4>1, <1>2, LaterConflictImpossible
      <3>2. QED
        BY <3>1
    <2>2. (S \cup {i}) \cap {k \in Idx : k < j} \cap Writers(x)
            = S \cap {k \in Idx : k < j} \cap Writers(x)
      BY <2>1 DEF Writers
    <2>3. QED
      BY <2>2 DEF LastWriter
  <1>3. QED
    BY <1>1, <1>2

(***************************************************************************)
(* The non-recursive serial fold: val is the last writer of each          *)
(* resource, and rf[i] records, for each resource i reads, its last        *)
(* writer before i.                                                        *)
(***************************************************************************)
NoRF == [x \in Res |-> 0]
AFold(S) ==
  << [x \in Res |-> LastWriter(S, x)],
     [i \in Idx |->
        IF i \in S
        THEN [x \in Res |-> IF x \in Reads(i)
                            THEN LastWriter(S \cap {j \in Idx : j < i}, x)
                            ELSE 0]
        ELSE NoRF] >>

(***************************************************************************)
(* The slot executor, as in SlotCore.tla, without failures.               *)
(***************************************************************************)
VARIABLES val, rf, snap, running, done, started
vars == <<val, rf, snap, running, done, started>>

TypeOK == /\ val \in [Res -> 0..N]
          /\ rf \in [Idx -> [Res -> 0..N]]
          /\ snap \in [Idx -> [Res -> 0..N]]
          /\ running \subseteq Idx
          /\ done \subseteq Idx
          /\ started \subseteq Idx

Ready == {i \in Idx : i \notin started /\ Prereq(i) \subseteq done}

Init == /\ val = NoRF
        /\ rf = [i \in Idx |-> NoRF]
        /\ snap = [i \in Idx |-> NoRF]
        /\ running = {}
        /\ done = {}
        /\ started = {}

Start(i) ==
  /\ i \in Ready
  /\ snap' = [snap EXCEPT ![i] = [x \in Res |-> IF x \in Reads(i) THEN val[x] ELSE 0]]
  /\ running' = running \cup {i}
  /\ started' = started \cup {i}
  /\ UNCHANGED <<val, rf, done>>

Finish(i) ==
  /\ i \in running
  /\ running' = running \ {i}
  /\ val' = [r \in Res |-> IF r \in Writes(i) THEN i ELSE val[r]]
  /\ rf' = [rf EXCEPT ![i] = snap[i]]
  /\ done' = done \cup {i}
  /\ snap' = [snap EXCEPT ![i] = NoRF]
  /\ UNCHANGED started

Next == \E i \in Idx : Start(i) \/ Finish(i)
Spec == Init /\ [][Next]_vars

QConv == running = {} => <<val, rf>> = AFold(done)

AJ1 == TypeOK
AJ2 == started = running \cup done
AJ3 == running \cap done = {}
AJ4 == DownClosed(done)
AJ5 == \A i \in running : Prereq(i) \subseteq done
AJ6 == \A i \in running : \A x \in Reads(i) : snap[i][x] = val[x]
AJ7 == \A i \in Idx : \A x \in Res \ Reads(i) : snap[i][x] = 0
AJ8 == <<val, rf>> = AFold(done)
AJ == AJ1 /\ AJ2 /\ AJ3 /\ AJ4 /\ AJ5 /\ AJ6 /\ AJ7 /\ AJ8

LEMMA NoRFType ==
  NoRF \in [Res -> 0..N]
  <1>1. DOMAIN NoRF = Res
    BY DEF NoRF
  <1>2. \A x \in Res : NoRF[x] \in 0..N
    BY NNat DEF NoRF
  <1>3. QED
    BY <1>1, <1>2 DEF NoRF

LEMMA IndexedNoRFType ==
  [i \in Idx |-> NoRF] \in [Idx -> [Res -> 0..N]]
  BY NoRFType DEF Idx

(***************************************************************************)
(* Conflicting actions cannot run concurrently: the later one could not   *)
(* have started while the earlier one was still running.                  *)
(***************************************************************************)
LEMMA ClosedAdd ==
  ASSUME NEW S \in SUBSET Idx, DownClosed(S), NEW j \in Idx, Prereq(j) \subseteq S
  PROVE  DownClosed(S \cup {j})
  BY DEF DownClosed

LEMMA NoConflictRunning ==
  ASSUME NEW S \in SUBSET Idx, DownClosed(S), Sufficient,
         NEW R \in SUBSET Idx, R \cap S = {},
         \A j \in R : Prereq(j) \subseteq S,
         NEW i \in R, NEW j \in R, i /= j, Conflict(i, j)
  PROVE  FALSE
  <1>1. i \in Idx /\ j \in Idx
    BY Z3
  <1>2. CASE i < j
    <2>0. Prereq(j) \subseteq S
      BY Z3
    <2>1. DownClosed(S \cup {j})
      BY <2>0, ClosedAdd, Isa
    <2>2. i \in S \cup {j}
      BY <1>1, <2>1, <1>2, SufficientElim
    <2>3. QED
      BY <2>2, Z3
  <1>3. CASE j < i
    <2>0. Prereq(i) \subseteq S
      BY Z3
    <2>1. DownClosed(S \cup {i})
      BY <2>0, ClosedAdd, Isa
    <2>2. Conflict(j, i)
      BY ConflictSymmetric
    <2>3. j \in S \cup {i}
      BY <1>1, <2>1, <1>3, <2>2, SufficientElim
    <2>4. QED
      BY <2>3, Z3
  <1>4. QED
    BY <1>1, IdxPos, <1>2, <1>3, Z3

(***************************************************************************)
(* Preservation of the main conjunct when a running action finishes.      *)
(***************************************************************************)
LEMMA FinishMain ==
  ASSUME NEW i \in Idx,
         done \in SUBSET Idx, DownClosed(done), Sufficient,
         Prereq(i) \subseteq done, i \notin done,
         val \in [Res -> 0..N], rf \in [Idx -> [Res -> 0..N]],
         snap \in [Idx -> [Res -> 0..N]],
         <<val, rf>> = AFold(done),
         \A x \in Reads(i) : snap[i][x] = val[x],
         \A x \in Res \ Reads(i) : snap[i][x] = 0
  PROVE  << [q \in Res |-> IF q \in Writes(i) THEN i ELSE val[q]],
            [rf EXCEPT ![i] = snap[i]] >> = AFold(done \cup {i})
  <1>1. \A x \in Res : val[x] = LastWriter(done, x)
    BY DEF AFold
  <1>2. \A x \in Res : LastWriter(done \cup {i}, x)
                         = IF x \in Writes(i) THEN i ELSE val[x]
    BY <1>1, LWFinish
  <1>3. \A x \in Reads(i)
          : LastWriter((done \cup {i}) \cap {k \in Idx : k < i}, x) = val[x]
    <2>1. \A k \in done : \A x \in Reads(i) : x \in Writes(k) => k < i
      <3>1. ASSUME NEW k \in done, NEW x \in Reads(i) \cap Writes(k)
            PROVE  k < i
        <4>1. x \in Reads(i) \cap Writes(k)
          BY Z3
        <4>2. Reads(i) \cap Writes(k) /= {}
          BY <4>1
        <4>3. Conflict(i, k)
          BY <4>2 DEF Conflict
        <4>4. ASSUME i < k PROVE FALSE
          BY <4>3, <4>4, LaterConflictImpossible
        <4>5. QED
          BY <4>4, IdxPos, Z3
      <3>2. QED
        BY <3>1
    <2>2. \A x \in Reads(i)
            : LastWriter(done \cap {k \in Idx : k < i}, x) = LastWriter(done, x)
      <3>1. ASSUME NEW x \in Reads(i)
            PROVE  LastWriter(done \cap {k \in Idx : k < i}, x) = LastWriter(done, x)
        BY <2>1, LWStable, PlanRes
      <3>2. QED
        BY <3>1
    <2>3. \A x \in Reads(i)
            : LastWriter((done \cup {i}) \cap {k \in Idx : k < i}, x) = val[x]
      <3>1. ASSUME NEW x \in Reads(i)
            PROVE  LastWriter((done \cup {i}) \cap {k \in Idx : k < i}, x) = val[x]
        <4>1. (done \cup {i}) \cap {k \in Idx : k < i} = done \cap {k \in Idx : k < i}
          BY CutEq
        <4>2. LastWriter(done \cap {k \in Idx : k < i}, x) = LastWriter(done, x)
          BY <2>2
        <4>3. val[x] = LastWriter(done, x)
          BY <1>1, PlanRes
        <4>4. QED
          BY <4>1, <4>2, <4>3
      <3>2. QED
        BY <3>1
    <2>4. QED
      BY <2>3, Z3
  <1>4. \A j \in done : \A x \in Reads(j)
          : LastWriter((done \cup {i}) \cap {k \in Idx : k < j}, x)
              = LastWriter(done \cap {k \in Idx : k < j}, x)
    BY LWOther
  <1>5. \A j \in Idx : [rf EXCEPT ![i] = snap[i]][j] = AFold(done \cup {i})[2][j]
    <2>1. ASSUME NEW j \in Idx
          PROVE  [rf EXCEPT ![i] = snap[i]][j] = AFold(done \cup {i})[2][j]
      <3>1. CASE j = i
        <4>1. AFold(done \cup {i})[2][i]
                = [x \in Res |-> IF x \in Reads(i)
                    THEN LastWriter((done \cup {i}) \cap {k \in Idx : k < i}, x)
                    ELSE 0]
          BY <3>1 DEF AFold
        <4>2. [rf EXCEPT ![i] = snap[i]][i] = snap[i]
          OBVIOUS
        <4>3. [x \in Res |-> IF x \in Reads(i)
                    THEN LastWriter((done \cup {i}) \cap {k \in Idx : k < i}, x)
                    ELSE 0] = snap[i]
          <5>1. \A x \in Res
                  : (IF x \in Reads(i)
                     THEN LastWriter((done \cup {i}) \cap {k \in Idx : k < i}, x)
                     ELSE 0) = snap[i][x]
            BY <1>3
          <5>2. QED
            BY <5>1, Z3T(60)
        <4>4. [rf EXCEPT ![i] = snap[i]][j] = snap[i]
          BY <3>1, <4>2, Z3
        <4>5. AFold(done \cup {i})[2][j] = snap[i]
          BY <3>1, <4>1, <4>3, Z3
        <4>6. QED
          BY <4>4, <4>5
      <3>2. CASE j /= i
        <4>1. CASE j \in done
          <5>0. [rf EXCEPT ![i] = snap[i]][j] = rf[j]
            BY <4>1, Z3
          <5>1. rf[j] = [x \in Res |-> IF x \in Reads(j)
                          THEN LastWriter(done \cap {k \in Idx : k < j}, x) ELSE 0]
            BY <4>1 DEF AFold
          <5>2. AFold(done \cup {i})[2][j]
                  = [x \in Res |-> IF x \in Reads(j)
                      THEN LastWriter((done \cup {i}) \cap {k \in Idx : k < j}, x)
                      ELSE 0]
            BY <4>1 DEF AFold
          <5>3. \A x \in Res
                  : [x \in Res |-> IF x \in Reads(j)
                       THEN LastWriter((done \cup {i}) \cap {k \in Idx : k < j}, x)
                       ELSE 0][x]
                    = [x \in Res |-> IF x \in Reads(j)
                       THEN LastWriter(done \cap {k \in Idx : k < j}, x)
                       ELSE 0][x]
            <6>1. ASSUME NEW x \in Res
                  PROVE  (IF x \in Reads(j)
                          THEN LastWriter((done \cup {i}) \cap {k \in Idx : k < j}, x)
                          ELSE 0)
                           = (IF x \in Reads(j)
                              THEN LastWriter(done \cap {k \in Idx : k < j}, x)
                              ELSE 0)
              <7>1. CASE x \in Reads(j)
                BY <1>4, <4>1, <7>1
              <7>2. CASE x \notin Reads(j)
                BY <7>2
              <7>3. QED
                BY <7>1, <7>2
            <6>2. QED
              BY <6>1
          <5>4. DOMAIN [x \in Res |-> IF x \in Reads(j)
                       THEN LastWriter((done \cup {i}) \cap {k \in Idx : k < j}, x)
                       ELSE 0] = Res
            OBVIOUS
          <5>5. DOMAIN [x \in Res |-> IF x \in Reads(j)
                       THEN LastWriter(done \cap {k \in Idx : k < j}, x)
                       ELSE 0] = Res
            OBVIOUS
          <5>6. QED
            BY <5>0, <5>1, <5>2, <5>3, <5>4, <5>5, Z3
        <4>2. CASE j \notin done
          <5>1. rf[j] = NoRF
            BY <4>2 DEF AFold
          <5>2. AFold(done \cup {i})[2][j] = NoRF
            BY <4>2, <3>2 DEF AFold
          <5>3. QED
            BY <5>1, <5>2, <3>2
        <4>3. QED
          BY <4>1, <4>2
      <3>3. QED
        BY <3>1, <3>2
    <2>2. QED
      BY <2>1, Z3
  <1>5a. DOMAIN [rf EXCEPT ![i] = snap[i]] = Idx
    BY Z3
  <1>5b. DOMAIN AFold(done \cup {i})[2] = Idx
    BY DEF AFold
  <1>6. [q \in Res |-> IF q \in Writes(i) THEN i ELSE val[q]]
          = [x \in Res |-> LastWriter(done \cup {i}, x)]
    BY <1>2, Z3
  <1>7. [rf EXCEPT ![i] = snap[i]] = AFold(done \cup {i})[2]
    BY <1>5, <1>5a, <1>5b, IsaWithSetExtensionality DEF AFold
  <1>8. QED
    BY <1>6, <1>7, Z3 DEF AFold

(***************************************************************************)
(* Main theorem.                                                          *)
(***************************************************************************)
LEMMA InitAJ ==
  ASSUME Init
  PROVE AJ
  <1>1. TypeOK
    <2>1. val \in [Res -> 0..N]
      BY NoRFType DEF Init
    <2>2. rf \in [Idx -> [Res -> 0..N]]
      BY IndexedNoRFType DEF Init
    <2>3. snap \in [Idx -> [Res -> 0..N]]
      BY IndexedNoRFType DEF Init
    <2>4. running \subseteq Idx
      BY DEF Init
    <2>5. done \subseteq Idx
      BY DEF Init
    <2>6. started \subseteq Idx
      BY DEF Init
    <2>7. QED
      BY <2>1, <2>2, <2>3, <2>4, <2>5, <2>6 DEF TypeOK
  <1>2. started = running \cup done
    BY DEF Init
  <1>3. running \cap done = {}
    BY DEF Init
  <1>4. DownClosed(done)
    BY DEF Init, DownClosed
  <1>5. \A i \in running : Prereq(i) \subseteq done
    BY DEF Init
  <1>6. \A i \in running : \A x \in Reads(i) : snap[i][x] = val[x]
    BY DEF Init, NoRF
  <1>7. \A i \in Idx : \A x \in Res \ Reads(i) : snap[i][x] = 0
    <2>1. \A i \in Idx : \A x \in Res \ Reads(i) : NoRF[x] = 0
      BY DEF NoRF
    <2>2. QED
      BY <2>1 DEF Init
  <1>8. <<val, rf>> = AFold(done)
    <2>1. \A x \in Res : LastWriter({}, x) = 0
      BY LWEmpty
    <2>2. [x \in Res |-> LastWriter({}, x)] = NoRF
      BY <2>1 DEF NoRF
    <2>3. AFold({}) = <<NoRF, [i \in Idx |-> NoRF]>>
      BY <2>1, <2>2 DEF AFold, NoRF, IsaWithSetExtensionality
    <2>4. QED
      BY <2>3 DEF Init
  <1>9. QED
    BY <1>1, <1>2, <1>3, <1>4, <1>5, <1>6, <1>7, <1>8
       DEF AJ, AJ1, AJ2, AJ3, AJ4, AJ5, AJ6, AJ7, AJ8

(***************************************************************************)
(* Invariant preservation.  Sufficient is needed only by Finish: the      *)
(* snapshot conjuncts rely on conflict-freedom (NoConflictRunning) and    *)
(* AJ8 relies on FinishMain; Start preserves AJ unconditionally.          *)
(*                                                                         *)
(* Proved here: StartPreserves, FinishPreserves and their assembly        *)
(* NextPreserves.  Still omitted: Main <1>4, the temporal assembly of      *)
(* initialization, preservation and consequence into Spec => []QConv.      *)
(***************************************************************************)
LEMMA StartPreserves ==
  ASSUME AJ, NEW i \in Idx, Start(i)
  PROVE AJ'
  <1>1. TypeOK'
    <2>1. val' = val /\ rf' = rf /\ done' = done
      BY DEF Start
    <2>2. running' \subseteq Idx /\ started' \subseteq Idx
      BY DEF Start, AJ, AJ1, TypeOK
    <2>3. snap' \in [Idx -> [Res -> 0..N]]
      BY NNat DEF Start, AJ, AJ1, TypeOK
    <2>4. QED
      BY <2>1, <2>2, <2>3 DEF TypeOK, AJ, AJ1
  <1>2. started' = running' \cup done'
    BY DEF Start, AJ, AJ2
  <1>3. running' \cap done' = {}
    BY DEF Start, Ready, AJ, AJ2, AJ3
  <1>4. DownClosed(done')
    BY DEF Start, AJ, AJ4
  <1>5. \A j \in running' : Prereq(j) \subseteq done'
    BY DEF Start, Ready, AJ, AJ5
  <1>6. \A j \in running' : \A x \in Reads(j) : snap'[j][x] = val'[x]
    <2>1. i \notin running
      BY DEF Start, Ready, AJ, AJ2
    <2>2. \A x \in Reads(i) : snap'[i][x] = val'[x]
      BY PlanRes DEF Start, AJ, AJ1, TypeOK
    <2>3. \A j \in running : \A x \in Reads(j) : snap'[j][x] = val'[x]
      BY <2>1 DEF Start, AJ, AJ1, AJ6, TypeOK
    <2>4. QED
      BY <2>2, <2>3 DEF Start
  <1>7. \A j \in Idx : \A x \in Res \ Reads(j) : snap'[j][x] = 0
    <2>1. \A x \in Res \ Reads(i) : snap'[i][x] = 0
      BY DEF Start, AJ, AJ1, TypeOK
    <2>2. \A j \in Idx \ {i} : \A x \in Res \ Reads(j) : snap'[j][x] = 0
      BY DEF Start, AJ, AJ1, AJ7, TypeOK
    <2>3. QED
      BY <2>1, <2>2
  <1>8. <<val', rf'>> = AFold(done')
    BY DEF Start, AJ, AJ8
  <1>9. QED
    BY <1>1, <1>2, <1>3, <1>4, <1>5, <1>6, <1>7, <1>8
       DEF AJ, AJ1, AJ2, AJ3, AJ4, AJ5, AJ6, AJ7, AJ8

LEMMA FinishPreserves ==
  ASSUME Sufficient, AJ, NEW i \in Idx, Finish(i)
  PROVE AJ'
  <1>1. TypeOK'
    BY NoRFType, IdxSubset DEF Finish, AJ, AJ1, TypeOK
  <1>2. started' = running' \cup done'
    BY DEF Finish, AJ, AJ2
  <1>3. running' \cap done' = {}
    BY DEF Finish, AJ, AJ3
  <1>4. DownClosed(done')
    BY ClosedAdd DEF Finish, AJ, AJ1, AJ4, AJ5, TypeOK
  <1>5. \A j \in running' : Prereq(j) \subseteq done'
    BY DEF Finish, AJ, AJ5
  <1>6. \A j \in running' : \A x \in Reads(j) : snap'[j][x] = val'[x]
    <2>1. ASSUME NEW j \in running', NEW x \in Reads(j)
          PROVE  snap'[j][x] = val'[x]
      <3>1. j /= i
        BY DEF Finish
      <3>2. ASSUME x \in Writes(i) PROVE FALSE
        <4>1. Conflict(i, j)
          BY <2>1, <3>2 DEF Conflict
        <4>2. j \in running
          BY <3>1 DEF Finish
        <4>3. QED
          BY <4>1, <4>2, <3>1, NoConflictRunning
             DEF Finish, AJ, AJ1, AJ3, AJ4, AJ5, TypeOK
      <3>3. snap'[j][x] = snap[j][x]
        BY <3>1 DEF Finish, AJ, AJ1, TypeOK
      <3>4. snap[j][x] = val[x]
        BY <2>1, <3>1 DEF Finish, AJ, AJ6
      <3>5. val'[x] = val[x]
        BY <3>2, PlanRes DEF Finish, AJ, AJ1, TypeOK
      <3>6. QED
        BY <3>3, <3>4, <3>5
    <2>2. QED
      BY <2>1
  <1>7. \A j \in Idx : \A x \in Res \ Reads(j) : snap'[j][x] = 0
    <2>1. \A x \in Res \ Reads(i) : snap'[i][x] = 0
      BY DEF Finish, NoRF, AJ, AJ1, TypeOK
    <2>2. \A j \in Idx \ {i} : \A x \in Res \ Reads(j) : snap'[j][x] = 0
      BY DEF Finish, AJ, AJ1, AJ7, TypeOK
    <2>3. QED
      BY <2>1, <2>2
  <1>8. <<val', rf'>> = AFold(done')
    BY FinishMain
       DEF Finish, AJ, AJ1, AJ3, AJ4, AJ5, AJ6, AJ7, AJ8, TypeOK
  <1>9. QED
    BY <1>1, <1>2, <1>3, <1>4, <1>5, <1>6, <1>7, <1>8
       DEF AJ, AJ1, AJ2, AJ3, AJ4, AJ5, AJ6, AJ7, AJ8

LEMMA NextPreserves ==
  ASSUME Sufficient, AJ, [Next]_vars
  PROVE AJ'
  <1>1. ASSUME \E i \in Idx : Start(i) PROVE AJ'
    BY <1>1, StartPreserves
  <1>2. ASSUME \E i \in Idx : Finish(i) PROVE AJ'
    BY <1>2, FinishPreserves
  <1>3. vars' = vars => AJ'
    BY DEF vars, AJ, AJ1, AJ2, AJ3, AJ4, AJ5, AJ6, AJ7, AJ8, TypeOK
  <1>4. QED
    BY <1>1, <1>2, <1>3 DEF Next

THEOREM Main == Sufficient => (Spec => []QConv)
  <1>1. Init => AJ
    BY InitAJ
  <1>2. Sufficient => (AJ /\ [Next]_vars => AJ')
    BY NextPreserves
  <1>3. AJ => QConv
    BY DEF AJ, AJ8, QConv
  <1>4. QED
    PROOF OMITTED
=============================================================================
