---- MODULE SlotCoreProof ----
(***************************************************************************)
(* A TLAPS proof of the general theorem of parallelization.md §8.7.2 over  *)
(* SlotCore, including the drain failure semantics of §8.6.               *)
(*                                                                         *)
(* tlapm rejects RECURSIVE operator definitions, so the serial baseline is *)
(* the non-recursive last-writer form of the fold (AFold, as in             *)
(* apalache/SlotInductive.tla) instead of SlotCore's recursive Fold, and    *)
(* Sufficient is restated as a property of prerequisite-closed sets.  The   *)
(* equivalences with the recursive originals are TLC-checkable per plan    *)
(* (apalache/TranscriptionCheck.tla does this for Fold and Anc).            *)
(*                                                                         *)
(* What is proved: for any plan whose prerequisites point backwards, whose  *)
(* failing indices lie in the plan (`Fails ⊆ 1..N`), whose declared        *)
(* footprints stay within Res and are sufficient (every earlier            *)
(* conflicting action is a prerequisite, transitively) and any number of   *)
(* slots and policy, every reachable state satisfies AJ, every quiescent   *)
(* reachable state equals the serial result over the completed actions,   *)
(* and every terminated state obeys SameFailure and Converges.  Failed     *)
(* actions write nothing, as in SlotCore; partial writes on failure (M1)   *)
(* are not modelled here.  This is safety, not termination.                *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, NaturalsInduction, TLAPS

CONSTANTS
  N,          \* number of actions in the plan
  Res,        \* the shared and per-part resources
  Reads(_),   \* Reads(i): resources action i reads
  Writes(_),  \* Writes(i): resources action i writes
  Prereq(_),  \* Prereq(i): plan indices that must complete before i starts
  Fails       \* plan indices whose actions fail

ASSUME NNat == N \in Nat

ASSUME FailsSubset == Fails \subseteq 1..N

ASSUME PrereqBackward == \A i \in 1..N : Prereq(i) \subseteq 1..(i-1)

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

Min(S) == CHOOSE m : m \in S /\ \A k \in S : m <= k

LEMMA MinExists ==
  ASSUME NEW S \in SUBSET (0..N), S /= {}
  PROVE  \E m \in S : \A k \in S : m <= k
  <1> DEFINE P(n) == \A T \in SUBSET (0..n) : T /= {} => \E m \in T : \A k \in T : m <= k
  <1>1. P(0)
    BY DEF P
  <1>2. \A n \in Nat : P(n) => P(n+1)
    <2>1. ASSUME NEW n \in Nat, P(n)
      PROVE  P(n+1)
      <3>1. ASSUME NEW T \in SUBSET (0..(n+1)), T /= {}
        PROVE  \E m \in T : \A k \in T : m <= k
        <4>1. CASE n+1 \notin T
          <5>1. T \in SUBSET (0..n)
            BY <3>1, <4>1
          <5>2. QED
            BY <5>1, <3>1, <2>1 DEF P
        <4>2. CASE n+1 \in T
          <5>1. CASE T \ {n+1} = {}
            <6>1. T = {n+1}
              BY <4>2, <5>1
            <6>2. QED
              BY <4>2, <6>1
          <5>2. CASE T \ {n+1} /= {}
            <6>1. T \ {n+1} \in SUBSET (0..n)
              BY <3>1, <4>2
            <6>2. \E m \in T \ {n+1} : \A k \in T \ {n+1} : m <= k
              BY <6>1, <5>2, <2>1 DEF P
            <6>3. ASSUME NEW m \in T \ {n+1},
                         \A k \in T \ {n+1} : m <= k
                  PROVE  \E m \in T : \A k \in T : m <= k
              <7>1. \A k \in T : m <= k
                <8>1. ASSUME NEW k \in T
                      PROVE  m <= k
                  <9>1. CASE k = n+1
                    <10>1. m \in 0..n
                      BY <6>3, <3>1, Z3
                    <10>2. QED
                      BY <9>1, <10>1, Z3
                  <9>2. CASE k /= n+1
                    <10>1. k \in T \ {n+1}
                      BY <8>1, <9>2
                    <10>2. QED
                      BY <10>1, <6>3
                  <9>3. QED
                    BY <9>1, <9>2
                <8>2. QED
                  BY <8>1
              <7>2. QED
                BY <6>3, <7>1
            <6>4. QED
              BY <6>2, <6>3
          <5>3. QED
            BY <5>1, <5>2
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

LEMMA MinProperties ==
  ASSUME NEW S \in SUBSET (0..N), S /= {}
  PROVE  /\ Min(S) \in S
         /\ \A k \in S : Min(S) <= k
  <1>1. \E m \in S : \A k \in S : m <= k
    BY MinExists
  <1>2. QED
    BY <1>1 DEF Min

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
(* The slot executor, as in SlotCore.tla, with the drain policy: after a  *)
(* failure only actions below the lowest failed index may start.  A failed *)
(* action writes nothing.                                                  *)
(***************************************************************************)
VARIABLES val, rf, snap, running, done, failed, started
vars == <<val, rf, snap, running, done, failed, started>>

MinFails == Min(Fails)
Limit == IF failed = {} THEN N + 1 ELSE Min(failed)

TypeOK == /\ val \in [Res -> 0..N]
          /\ rf \in [Idx -> [Res -> 0..N]]
          /\ snap \in [Idx -> [Res -> 0..N]]
          /\ running \subseteq Idx
          /\ done \subseteq Idx
          /\ failed \subseteq Idx
          /\ started \subseteq Idx

Ready == {i \in Idx : i \notin started /\ i < Limit /\ Prereq(i) \subseteq done}

Init == /\ val = NoRF
        /\ rf = [i \in Idx |-> NoRF]
        /\ snap = [i \in Idx |-> NoRF]
        /\ running = {}
        /\ done = {}
        /\ failed = {}
        /\ started = {}

Start(i) ==
  /\ i \in Ready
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

Next == \E i \in Idx : Start(i) \/ Finish(i)
Spec == Init /\ [][Next]_vars

Terminated == running = {} /\ Ready = {}

QConv == running = {} => <<val, rf>> = AFold(done)

SameFailure ==
  (Terminated /\ Fails \cap Idx /= {}) =>
     /\ failed /= {}
     /\ Limit = MinFails
     /\ 1..(MinFails - 1) \subseteq done

Converges ==
  (Terminated /\ failed = {}) =>
     (done = Idx /\ <<val, rf>> = AFold(Idx))

AJ1 == TypeOK
AJ2 == started = running \cup done \cup failed
AJ3 == running \cap done = {}
AJ4 == DownClosed(done)
AJ5 == \A i \in running : Prereq(i) \subseteq done
AJ6 == \A i \in running : \A x \in Reads(i) : snap[i][x] = val[x]
AJ7 == \A i \in Idx : \A x \in Res \ Reads(i) : snap[i][x] = 0
AJ8 == <<val, rf>> = AFold(done)
AJ9 == running \cap failed = {}
AJ10 == done \cap failed = {}
AJ11 == failed \subseteq Fails
AJ12 == done \cap Fails = {}
AJ == AJ1 /\ AJ2 /\ AJ3 /\ AJ4 /\ AJ5 /\ AJ6 /\ AJ7 /\ AJ8 /\ AJ9 /\ AJ10
      /\ AJ11 /\ AJ12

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
(* Failure semantics.  The drain policy stops at the lowest failing index, *)
(* and a terminated run reports that failure and keeps everything the     *)
(* serial run completed before it.  A terminated failure-free run has     *)
(* completed every action.                                                 *)
(***************************************************************************)
LEMMA LimitEmpty ==
  ASSUME failed = {}
  PROVE Limit = N + 1
  BY DEF Limit

LEMMA LimitMembership ==
  ASSUME AJ, failed /= {}
  PROVE  /\ Limit \in failed
         /\ \A k \in failed : Limit <= k
  <1>1. failed \in SUBSET (0..N)
    BY IdxSubset DEF AJ, AJ1, TypeOK
  <1>2. QED
    BY <1>1, MinProperties DEF Limit

LEMMA LimitNat ==
  ASSUME AJ
  PROVE Limit \in Nat
  <1>1. CASE failed = {}
    <2>1. Limit = N + 1
      BY <1>1, LimitEmpty
    <2>2. QED
      BY <2>1, NNat, Z3
  <1>2. CASE failed /= {}
    <2>1. Limit \in failed
      BY <1>2, LimitMembership
    <2>2. failed \subseteq Idx
      BY DEF AJ, AJ1, TypeOK
    <2>3. QED
      BY <2>1, <2>2, IdxSubset, NNat, Z3 DEF Idx
  <1>3. QED
    BY <1>1, <1>2

LEMMA LimitGeMinFails ==
  ASSUME AJ, Fails /= {}
  PROVE MinFails <= Limit
  <1>1. Fails \in SUBSET (0..N) /\ Fails /= {}
    BY FailsSubset, IdxSubset, NNat DEF Idx
  <1>2. MinFails \in Fails /\ \A k \in Fails : MinFails <= k
    BY <1>1, MinProperties DEF MinFails
  <1>3. CASE failed = {}
    <2>1. Limit = N + 1
      BY <1>3, LimitEmpty
    <2>2. MinFails \in 0..N
      BY <1>2, <1>1
    <2>3. QED
      BY <2>1, <2>2, NNat, Z3
  <1>4. CASE failed /= {}
    <2>1. Limit \in failed
      BY <1>4, LimitMembership
    <2>2. failed \subseteq Fails
      BY DEF AJ, AJ1, AJ11, TypeOK
    <2>3. Limit \in Fails
      BY <2>1, <2>2
    <2>4. QED
      BY <1>2, <2>3
  <1>5. QED
    BY <1>3, <1>4

LEMMA NoFailureComplete ==
  ASSUME AJ, PrereqBackward, Terminated, failed = {}
  PROVE done = Idx
  <1> DEFINE m == Min(Idx \ done)
  <1>1. ASSUME done /= Idx PROVE FALSE
    <2>1. done \subseteq Idx
      BY DEF AJ, AJ1, TypeOK
    <2>2. Idx \ done /= {}
      BY <1>1, <2>1
    <2>3. Idx \ done \in SUBSET (0..N)
      BY IdxSubset
    <2>4. m \in Idx \ done /\ \A k \in Idx \ done : m <= k
      BY <2>2, <2>3, MinProperties DEF m
    <2>5. m \in Idx /\ m \notin done
      BY <2>4
    <2>6. running = {}
      BY DEF Terminated
    <2>7. m \notin started
      BY <2>5, <2>6 DEF AJ, AJ1, AJ2, TypeOK
    <2>8. Prereq(m) \subseteq done
      <3>1. ASSUME NEW p \in Prereq(m) PROVE p \in done
        <4>1. p \in 1..(m-1)
          BY <2>5, PrereqBackward DEF Idx
        <4>2. p \in Idx
          BY <4>1, <2>5, IdxSubset, NNat DEF Idx
        <4>3. ASSUME p \notin done PROVE FALSE
          <5>1. p \in Idx \ done
            BY <4>2, <4>3
          <5>2. m <= p
            BY <2>4, <5>1
          <5>3. QED
            BY <2>5, IdxSubset, <4>1, <5>2, Z3 DEF Idx
        <4>4. QED
          BY <4>3
      <3>2. QED
        BY <3>1
    <2>9. m < Limit
      <3>1. Limit = N + 1
        BY LimitEmpty
      <3>2. m \in 0..N
        BY <2>5, IdxSubset
      <3>3. m <= N
        BY <3>2, NNat, Z3
      <3>4. QED
        BY <3>1, <3>2, <3>3, NNat, Z3
    <2>10. m \in Ready
      BY <2>5, <2>7, <2>8, <2>9 DEF Ready
    <2>11. QED
      BY <2>10 DEF Terminated
  <1>2. QED
    BY <1>1

LEMMA TerminatedFailureNonempty ==
  ASSUME AJ, PrereqBackward, Fails /= {}, Terminated
  PROVE failed /= {}
  <1>1. ASSUME failed = {} PROVE FALSE
    <2>1. done = Idx
      BY <1>1, NoFailureComplete
    <2>2. Fails \cap Idx /= {}
      BY FailsSubset DEF Idx
    <2>3. done \cap Fails /= {}
      BY <2>1, <2>2 DEF Idx
    <2>4. done \cap Fails = {}
      BY DEF AJ, AJ1, AJ12, TypeOK
    <2>5. QED
      BY <2>3, <2>4
  <1>2. QED
    BY <1>1

LEMMA TerminatedFailurePrefix ==
  ASSUME AJ, PrereqBackward, Fails /= {}, Terminated
  PROVE 1..(MinFails - 1) \subseteq done
  <1> DEFINE D == {j \in 1..(MinFails - 1) : j \notin done}
  <1> DEFINE m == Min(D)
  <1>1. Fails \in SUBSET (0..N) /\ Fails /= {}
    BY FailsSubset, IdxSubset, NNat DEF Idx
  <1>2. MinFails \in Fails /\ \A k \in Fails : MinFails <= k
    BY <1>1, MinProperties DEF MinFails
  <1>3. MinFails \in Idx
    BY <1>2, FailsSubset DEF Idx
  <1>4. ASSUME D /= {} PROVE FALSE
    <2>1. D \subseteq 0..N
      BY <1>3, IdxSubset, NNat DEF D
    <2>2. m \in D /\ \A k \in D : m <= k
      BY <2>1, <1>4, MinProperties DEF m
    <2>3. m \in 1..(MinFails - 1) /\ m \notin done
      BY <2>2 DEF D
    <2>4. m < MinFails
      BY <2>3, <1>3, NNat DEF Idx
    <2>5. m \in Idx
      BY <2>3, <1>3, IdxSubset, NNat DEF Idx
    <2>6. m \notin failed
      <3>1. failed \subseteq Fails
        BY DEF AJ, AJ1, AJ11, TypeOK
      <3>2. ASSUME m \in failed PROVE FALSE
        <4>1. m \in Fails
          BY <3>1, <3>2
        <4>2. MinFails <= m
          BY <1>2, <4>1
        <4>3. QED
          BY <2>3, <2>4, <4>2, <1>2, FailsSubset, Z3 DEF Idx
      <3>3. QED
        BY <3>2
    <2>7. m \notin running
      BY DEF Terminated
    <2>8. m \notin started
      BY <2>3, <2>6, <2>7 DEF AJ, AJ1, AJ2, TypeOK
    <2>9. Prereq(m) \subseteq done
      <3>1. ASSUME NEW p \in Prereq(m) PROVE p \in done
        <4>1. p \in 1..(m-1)
          BY <2>5, PrereqBackward DEF Idx
        <4>2. p \in 1..(MinFails - 1)
          BY <4>1, <2>4, <2>5, <1>3, NNat, Z3 DEF Idx
        <4>3. ASSUME p \notin done PROVE FALSE
          <5>1. p \in D
            BY <4>2, <4>3 DEF D
          <5>2. m <= p
            BY <2>2, <5>1
          <5>3. QED
            BY <2>3, <4>1, <5>2, Z3 DEF Idx
        <4>4. QED
          BY <4>3
      <3>2. QED
        BY <3>1
    <2>10. m < Limit
      <3>1. MinFails <= Limit
        BY LimitGeMinFails
      <3>2. QED
        BY <1>2, <1>3, <2>4, <2>5, <3>1,
           LimitNat, NNat, IdxSubset, Z3 DEF Idx
    <2>11. m \in Ready
      BY <2>5, <2>8, <2>9, <2>10 DEF Ready
    <2>12. QED
      BY <2>11 DEF Terminated
  <1>5. QED
    BY <1>4 DEF D

LEMMA TerminatedFailureLimit ==
  ASSUME AJ, PrereqBackward, Fails /= {}, Terminated
  PROVE Limit = MinFails
  <1>1. failed /= {}
    BY TerminatedFailureNonempty
  <1>2. Limit \in failed /\ \A k \in failed : Limit <= k
    BY <1>1, LimitMembership
  <1>3. failed \subseteq Fails
    BY DEF AJ, AJ1, AJ11, TypeOK
  <1>4. MinFails \in Fails /\ \A k \in Fails : MinFails <= k
    <2>1. Fails \in SUBSET (0..N) /\ Fails /= {}
      BY FailsSubset, IdxSubset, NNat DEF Idx
    <2>2. QED
      BY <2>1, MinProperties DEF MinFails
  <1>5. MinFails <= Limit
    BY <1>2, <1>3, <1>4, Z3
  <1>6. ASSUME Limit /= MinFails PROVE FALSE
    <2>1. MinFails < Limit
      BY <1>5, <1>6, Z3
    <2>2. MinFails \notin failed
      <3>1. ASSUME MinFails \in failed PROVE FALSE
        <4>1. Limit <= MinFails
          BY <1>2, <3>1
        <4>2. QED
          BY <1>2, <1>3, <1>4, <2>1, <4>1,
             LimitNat, FailsSubset, Z3 DEF Idx
      <3>2. QED
        BY <3>1
    <2>3. MinFails \in Idx
      BY <1>4, FailsSubset DEF Idx
    <2>4. MinFails \notin done
      <3>1. done \cap Fails = {}
        BY DEF AJ, AJ1, AJ12, TypeOK
      <3>2. QED
        BY <3>1, <1>4
    <2>5. running = {}
      BY DEF Terminated
    <2>6. MinFails \notin started
      BY <2>3, <2>4, <2>5, <2>2 DEF AJ, AJ1, AJ2, TypeOK
    <2>7. Prereq(MinFails) \subseteq done
      <3>1. 1..(MinFails - 1) \subseteq done
        BY TerminatedFailurePrefix
      <3>2. ASSUME NEW p \in Prereq(MinFails) PROVE p \in done
        <4>1. p \in 1..(MinFails - 1)
          BY <2>3, PrereqBackward DEF Idx
        <4>2. QED
          BY <3>1, <4>1
      <3>3. QED
        BY <3>2
    <2>8. MinFails \in Ready
      BY <2>3, <2>6, <2>7, <2>1 DEF Ready
    <2>9. QED
      BY <2>8 DEF Terminated
  <1>7. QED
    BY <1>5, <1>6, Z3

LEMMA FailureConsequence ==
  ASSUME AJ, PrereqBackward
  PROVE SameFailure /\ Converges
  <1>1. ASSUME Terminated /\ Fails \cap Idx /= {}
        PROVE failed /= {} /\ Limit = MinFails
              /\ 1..(MinFails - 1) \subseteq done
    <2>1. Fails /= {}
      BY FailsSubset, <1>1, Z3
    <2>2. failed /= {}
      BY <1>1, <2>1, TerminatedFailureNonempty
    <2>3. Limit = MinFails
      BY <1>1, <2>1, TerminatedFailureLimit
    <2>4. 1..(MinFails - 1) \subseteq done
      BY <1>1, <2>1, TerminatedFailurePrefix
    <2>5. QED
      BY <2>2, <2>3, <2>4
  <1>2. SameFailure
    BY <1>1 DEF SameFailure
  <1>3. ASSUME Terminated /\ failed = {}
        PROVE done = Idx /\ <<val, rf>> = AFold(Idx)
    <2>1. done = Idx
      BY <1>3, NoFailureComplete
    <2>2. <<val, rf>> = AFold(done)
      BY DEF AJ, AJ8
    <2>3. QED
      BY <2>1, <2>2
  <1>4. Converges
    BY <1>3 DEF Converges
  <1>5. QED
    BY <1>2, <1>4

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
    <2>6. failed \subseteq Idx
      BY DEF Init
    <2>7. started \subseteq Idx
      BY DEF Init
    <2>8. QED
      BY <2>1, <2>2, <2>3, <2>4, <2>5, <2>6, <2>7 DEF TypeOK
  <1>2. started = running \cup done \cup failed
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
  <1>9. running \cap failed = {}
    BY DEF Init
  <1>10. done \cap failed = {}
    BY DEF Init
  <1>11. failed \subseteq Fails
    BY DEF Init
  <1>12. done \cap Fails = {}
    BY DEF Init
  <1>13. QED
    BY <1>1, <1>2, <1>3, <1>4, <1>5, <1>6, <1>7, <1>8,
       <1>9, <1>10, <1>11, <1>12
       DEF AJ, AJ1, AJ2, AJ3, AJ4, AJ5, AJ6, AJ7, AJ8, AJ9, AJ10, AJ11, AJ12

(***************************************************************************)
(* Invariant preservation.  Sufficient is needed only by Finish: the      *)
(* snapshot conjuncts rely on conflict-freedom (NoConflictRunning) and    *)
(* AJ8 relies on FinishMain; Start preserves AJ unconditionally.          *)
(*                                                                         *)
(* Proved here: StartPreserves, FinishPreserves and their assembly        *)
(* NextPreserves.                                                          *)
(***************************************************************************)
LEMMA StartPreserves ==
  ASSUME AJ, NEW i \in Idx, Start(i)
  PROVE AJ'
  <1>1. TypeOK'
    <2>1. val' = val /\ rf' = rf /\ done' = done /\ failed' = failed
      BY DEF Start
    <2>2. running' \subseteq Idx /\ started' \subseteq Idx /\ failed' \subseteq Idx
      BY DEF Start, AJ, AJ1, TypeOK
    <2>3. snap' \in [Idx -> [Res -> 0..N]]
      BY NNat DEF Start, AJ, AJ1, TypeOK
    <2>4. QED
      BY <2>1, <2>2, <2>3 DEF TypeOK, AJ, AJ1
  <1>2. started' = running' \cup done' \cup failed'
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
  <1>9. running' \cap failed' = {}
    BY DEF Start, Ready, AJ, AJ2, AJ9
  <1>10. done' \cap failed' = {}
    BY DEF Start, AJ, AJ10
  <1>11. failed' \subseteq Fails
    BY DEF Start, AJ, AJ11
  <1>12. done' \cap Fails = {}
    BY DEF Start, AJ, AJ12
  <1>13. QED
    BY <1>1, <1>2, <1>3, <1>4, <1>5, <1>6, <1>7, <1>8,
       <1>9, <1>10, <1>11, <1>12
       DEF AJ, AJ1, AJ2, AJ3, AJ4, AJ5, AJ6, AJ7, AJ8, AJ9, AJ10, AJ11, AJ12

LEMMA FinishPreserves ==
  ASSUME Sufficient, AJ, NEW i \in Idx, Finish(i)
  PROVE AJ'
  <1>1. CASE i \in Fails
    <2>1. TypeOK'
      BY <1>1, NoRFType, IdxSubset DEF Finish, AJ, AJ1, TypeOK
    <2>2. started' = running' \cup done' \cup failed'
      BY <1>1 DEF Finish, AJ, AJ2
    <2>3. running' \cap done' = {}
      BY <1>1 DEF Finish, AJ, AJ3
    <2>4. DownClosed(done')
      BY <1>1 DEF Finish, AJ, AJ4
    <2>5. \A j \in running' : Prereq(j) \subseteq done'
      BY <1>1 DEF Finish, AJ, AJ5
    <2>6. \A j \in running' : \A x \in Reads(j) : snap'[j][x] = val'[x]
      BY <1>1 DEF Finish, AJ, AJ1, AJ6, TypeOK
    <2>7. \A j \in Idx : \A x \in Res \ Reads(j) : snap'[j][x] = 0
      <3>1. \A x \in Res \ Reads(i) : snap'[i][x] = 0
        BY <1>1 DEF Finish, NoRF, AJ, AJ1, TypeOK
      <3>2. \A j \in Idx \ {i} : \A x \in Res \ Reads(j) : snap'[j][x] = 0
        BY <1>1 DEF Finish, AJ, AJ1, AJ7, TypeOK
      <3>3. QED
        BY <3>1, <3>2
    <2>8. <<val', rf'>> = AFold(done')
      BY <1>1 DEF Finish, AJ, AJ8
    <2>9. running' \cap failed' = {}
      BY <1>1 DEF Finish, AJ, AJ9
    <2>10. done' \cap failed' = {}
      BY <1>1 DEF Finish, AJ, AJ3, AJ10
    <2>11. failed' \subseteq Fails
      BY <1>1 DEF Finish, AJ, AJ11
    <2>12. done' \cap Fails = {}
      BY <1>1 DEF Finish, AJ, AJ12
    <2>13. QED
      BY <2>1, <2>2, <2>3, <2>4, <2>5, <2>6, <2>7, <2>8,
         <2>9, <2>10, <2>11, <2>12
         DEF AJ, AJ1, AJ2, AJ3, AJ4, AJ5, AJ6, AJ7, AJ8,
             AJ9, AJ10, AJ11, AJ12
  <1>2. CASE i \notin Fails
    <2>1. TypeOK'
      BY <1>2, NoRFType, IdxSubset DEF Finish, AJ, AJ1, TypeOK
    <2>2. started' = running' \cup done' \cup failed'
      BY <1>2 DEF Finish, AJ, AJ2
    <2>3. running' \cap done' = {}
      BY <1>2 DEF Finish, AJ, AJ3
    <2>4. DownClosed(done')
      BY <1>2, ClosedAdd DEF Finish, AJ, AJ1, AJ4, AJ5, TypeOK
    <2>5. \A j \in running' : Prereq(j) \subseteq done'
      BY <1>2 DEF Finish, AJ, AJ5
    <2>6. \A j \in running' : \A x \in Reads(j) : snap'[j][x] = val'[x]
      <3>1. ASSUME NEW j \in running', NEW x \in Reads(j)
            PROVE  snap'[j][x] = val'[x]
        <4>1. j /= i
          BY <1>2 DEF Finish
        <4>2. ASSUME x \in Writes(i) PROVE FALSE
          <5>1. Conflict(i, j)
            BY <3>1, <4>2 DEF Conflict
          <5>2. j \in running
            BY <1>2, <4>1 DEF Finish
          <5>3. QED
            BY <5>1, <5>2, <4>1, NoConflictRunning
               DEF Finish, AJ, AJ1, AJ3, AJ4, AJ5, TypeOK
        <4>3. snap'[j][x] = snap[j][x]
          BY <1>2, <4>1 DEF Finish, AJ, AJ1, TypeOK
        <4>4. snap[j][x] = val[x]
          BY <1>2, <3>1, <4>1 DEF Finish, AJ, AJ6
        <4>5. val'[x] = val[x]
          BY <1>2, <4>2, PlanRes DEF Finish, AJ, AJ1, TypeOK
        <4>6. QED
          BY <4>3, <4>4, <4>5
      <3>2. QED
        BY <3>1
    <2>7. \A j \in Idx : \A x \in Res \ Reads(j) : snap'[j][x] = 0
      <3>1. \A x \in Res \ Reads(i) : snap'[i][x] = 0
        BY <1>2 DEF Finish, NoRF, AJ, AJ1, TypeOK
      <3>2. \A j \in Idx \ {i} : \A x \in Res \ Reads(j) : snap'[j][x] = 0
        BY <1>2 DEF Finish, AJ, AJ1, AJ7, TypeOK
      <3>3. QED
        BY <3>1, <3>2
    <2>8. <<val', rf'>> = AFold(done')
      BY <1>2, FinishMain
         DEF Finish, AJ, AJ1, AJ3, AJ4, AJ5, AJ6, AJ7, AJ8, TypeOK
    <2>9. running' \cap failed' = {}
      BY <1>2 DEF Finish, AJ, AJ9
    <2>10. done' \cap failed' = {}
      BY <1>2 DEF Finish, AJ, AJ9, AJ10
    <2>11. failed' \subseteq Fails
      BY <1>2 DEF Finish, AJ, AJ11
    <2>12. done' \cap Fails = {}
      BY <1>2 DEF Finish, AJ, AJ12
    <2>13. QED
      BY <2>1, <2>2, <2>3, <2>4, <2>5, <2>6, <2>7, <2>8,
         <2>9, <2>10, <2>11, <2>12
         DEF AJ, AJ1, AJ2, AJ3, AJ4, AJ5, AJ6, AJ7, AJ8,
             AJ9, AJ10, AJ11, AJ12
  <1>3. QED
    BY <1>1, <1>2

LEMMA NextPreserves ==
  ASSUME Sufficient, AJ, [Next]_vars
  PROVE AJ'
  <1>1. ASSUME \E i \in Idx : Start(i) PROVE AJ'
    BY <1>1, StartPreserves
  <1>2. ASSUME \E i \in Idx : Finish(i) PROVE AJ'
    BY <1>2, FinishPreserves
  <1>3. vars' = vars => AJ'
    BY DEF vars, AJ, AJ1, AJ2, AJ3, AJ4, AJ5, AJ6, AJ7, AJ8,
            AJ9, AJ10, AJ11, AJ12, TypeOK
  <1>4. QED
    BY <1>1, <1>2, <1>3 DEF Next

(***************************************************************************)
(* The general theorem: Sufficient implies Spec => []QConv, over the same *)
(* transition system including failed actions under the drain policy.      *)
(* Step <1>4 combines initialization, preservation and consequence with   *)
(* the PTL temporal induction backend.                                     *)
(***************************************************************************)
THEOREM Main ==
  ASSUME Sufficient
  PROVE Spec => []QConv
  <1>1. Init => AJ
    BY InitAJ
  <1>2. AJ /\ [Next]_vars => AJ'
    BY NextPreserves
  <1>3. AJ => QConv
    BY DEF AJ, AJ8, QConv
  <1>4. QED
    BY <1>1, <1>2, <1>3, PTL DEF Spec, QConv

(***************************************************************************)
(* The failure contract: every terminated run reports the serial first    *)
(* failure under the drain policy, and a terminated failure-free run has  *)
(* completed every action and equals the serial fold over the whole plan. *)
(***************************************************************************)
THEOREM FailureMain ==
  ASSUME Sufficient
  PROVE Spec => [](SameFailure /\ Converges)
  <1>1. Init => AJ
    BY InitAJ
  <1>2. AJ /\ [Next]_vars => AJ'
    BY NextPreserves
  <1>3. AJ => SameFailure /\ Converges
    <2>1. ASSUME AJ PROVE SameFailure /\ Converges
      BY <2>1, PrereqBackward, FailureConsequence
    <2>2. QED
      BY <2>1
  <1>4. QED
    BY <1>1, <1>2, <1>3, PTL DEF Spec, SameFailure, Converges
=============================================================================
