---- MODULE PlannerProof ----
(***************************************************************************)
(* A sufficient local condition for a sparse prerequisite graph.           *)
(* This condition is not yet proved of the Python prerequisite tracker.    *)
(***************************************************************************)
EXTENDS TranscriptionProof

SparseConflictEdges ==
  \A i \in Idx : \A j \in Idx :
    j < i /\ Conflict(j, i) =>
      j \in Prereq(i) \/
        \E k \in Prereq(i) : j < k /\ Conflict(j, k)

(* Candidate edges emitted by the last-writer / readers-since-write
   tracker for a single resource, stated in plan-index form. *)
TrackerEdges ==
  \A i \in Idx : \A x \in Res :
    LET earlier == (1..(i-1)) \cap Idx IN
    /\ (x \in Reads(i) \cup Writes(i) =>
         LET w == LastWriter(earlier, x) IN w /= 0 => w \in Prereq(i))
    /\ (x \in Writes(i) =>
         \A j \in earlier :
           x \in Reads(j) /\ x \notin Writes(j) /\
             ~\E k \in earlier : j < k /\ x \in Writes(k)
             => j \in Prereq(i))

THEOREM TrackerEdgesAreSparse ==
  ASSUME TrackerEdges
  PROVE SparseConflictEdges
  <1>1. ASSUME NEW i \in Idx, NEW j \in Idx, j < i, Conflict(j, i)
    PROVE j \in Prereq(i) \/
      \E k \in Prereq(i) : j < k /\ Conflict(j, k)
    <2> DEFINE Earlier == (1..(i-1)) \cap Idx
    <2>1. Earlier \in SUBSET Idx /\ j \in Earlier
      BY <1>1, IdxPos, Z3 DEF Earlier
    <2>2. PICK x \in Res :
      (x \in Writes(j) /\ x \in Reads(i) \cup Writes(i)) \/
      (x \in Reads(j) /\ x \in Writes(i))
      BY <1>1, PlanRes DEF Conflict
    <2>3. CASE x \in Writes(j)
      <3>1. x \in Reads(i) \cup Writes(i)
        BY <2>2, <2>3
      <3>2. j <= LastWriter(Earlier, x)
        BY <2>1, <2>2, <2>3, LWMembership DEF Writers
      <3>3. LastWriter(Earlier, x) \in Earlier /\ x \in Writes(LastWriter(Earlier, x))
        BY <2>1, <2>2, <2>3, <3>2, LWMembership, IdxPos, Z3 DEF Writers
      <3>4. LastWriter(Earlier, x) \in Prereq(i)
        BY <1>1, <2>2, <3>1, <3>3 DEF TrackerEdges, Earlier
      <3>5. CASE LastWriter(Earlier, x) = j
        BY <3>4, <3>5
      <3>6. CASE LastWriter(Earlier, x) /= j
        <4>1. j < LastWriter(Earlier, x) /\ Conflict(j, LastWriter(Earlier, x))
          BY <1>1, <2>2, <2>3, <3>2, <3>3, <3>6, IdxPos, Z3 DEF Conflict
        <4>2. QED BY <3>4, <4>1
      <3>7. QED BY <3>5, <3>6
    <2>4. CASE x \notin Writes(j)
      <3>1. x \in Reads(j) /\ x \in Writes(i)
        BY <2>2, <2>4
      <3>2. CASE \E k \in Earlier : j < k /\ x \in Writes(k)
        <4>1. PICK k \in Earlier : j < k /\ x \in Writes(k) BY <3>2
        <4>2. k <= LastWriter(Earlier, x)
          BY <2>1, <2>2, <4>1, LWMembership DEF Writers
        <4>3. LastWriter(Earlier, x) \in Earlier /\ x \in Writes(LastWriter(Earlier, x))
          BY <2>1, <2>2, <4>1, <4>2, LWMembership, IdxPos, Z3 DEF Writers
        <4>4. LastWriter(Earlier, x) \in Prereq(i)
          BY <1>1, <2>2, <3>1, <4>3 DEF TrackerEdges, Earlier
        <4>5. j < LastWriter(Earlier, x) /\ Conflict(j, LastWriter(Earlier, x))
          BY <1>1, <2>2, <3>1, <4>1, <4>2, <4>3, IdxPos, Z3 DEF Conflict
        <4>6. QED BY <4>4, <4>5
      <3>3. CASE ~\E k \in Earlier : j < k /\ x \in Writes(k)
        <4>1. j \in Prereq(i)
          BY <1>1, <2>1, <2>2, <2>4, <3>1, <3>3 DEF TrackerEdges, Earlier
        <4>2. QED BY <4>1
      <3>4. QED BY <3>2, <3>3
    <2>5. QED BY <2>3, <2>4
  <1>2. QED BY <1>1 DEF SparseConflictEdges

THEOREM SparseEdgesSufficient ==
  ASSUME SparseConflictEdges
  PROVE Sufficient
  <1> DEFINE P(n) == n \in Idx =>
    \A j \in Idx : j < n /\ Conflict(j, n) =>
      \A T \in SUBSET Idx : DownClosed(T) /\ n \in T => j \in T
  <1>1. ASSUME NEW n \in Nat, \A k \in 0..(n-1) : P(k)
    PROVE P(n)
    <2>1. ASSUME n \in Idx, NEW j \in Idx, j < n, Conflict(j, n),
                 NEW T \in SUBSET Idx, DownClosed(T), n \in T
      PROVE j \in T
      <3>1. Prereq(n) \subseteq T /\ Prereq(n) \subseteq 1..(n-1)
        BY <2>1, PrereqBackward DEF DownClosed, Idx
      <3>2. j \in Prereq(n) \/
            \E k \in Prereq(n) : j < k /\ Conflict(j, k)
        BY <2>1 DEF SparseConflictEdges
      <3>3. CASE j \in Prereq(n)
        BY <3>3, <3>1
      <3>4. CASE \E k \in Prereq(n) : j < k /\ Conflict(j, k)
        <4>1. PICK k \in Prereq(n) : j < k /\ Conflict(j, k)
          BY <3>4
        <4>2. k \in 0..(n-1) /\ k \in Idx /\ k \in T
          BY <4>1, <3>1, <2>1, NNat, Z3 DEF Idx
        <4>3. QED BY <1>1, <2>1, <4>1, <4>2 DEF P
      <3>5. QED BY <3>2, <3>3, <3>4
    <2>2. QED BY <2>1 DEF P
  <1> HIDE DEF P
  <1>2. \A n \in Nat : P(n)
    BY ONLY <1>1, GeneralNatInduction, Isa
  <1> USE DEF P
  <1>3. QED BY <1>2, NNat DEF P, Sufficient, Idx

THEOREM TrackerEdgesSufficient ==
  ASSUME TrackerEdges
  PROVE Sufficient
  BY TrackerEdgesAreSparse, SparseEdgesSufficient

THEOREM TrackerSafety ==
  ASSUME TrackerEdges
  PROVE Spec => []QConv
  <1>1. Sufficient BY TrackerEdgesSufficient
  <1>2. QED BY <1>1, Main

THEOREM TrackerFailureSafety ==
  ASSUME TrackerEdges
  PROVE Spec => [](SameFailure /\ Converges)
  <1>1. Sufficient BY TrackerEdgesSufficient
  <1>2. QED BY <1>1, FailureMain
====
