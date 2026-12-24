---- MODULE ProgressProof ----
(***************************************************************************)
(* Finite rank and absence of stuck nonterminal states; no liveness claim. *)
(***************************************************************************)
EXTENDS SlotCoreProof, FiniteSetTheorems

Rank == 2 * Cardinality(Idx \ started) + Cardinality(running)

LEMMA RankType ==
  ASSUME AJ
  PROVE Rank \in Nat
  <1>1. IsFiniteSet(Idx) BY NNat, FS_Interval DEF Idx
  <1>2. IsFiniteSet(Idx \ started) /\ IsFiniteSet(running)
    BY <1>1, FS_Subset DEF AJ, AJ1, TypeOK
  <1>3. Cardinality(Idx \ started) \in Nat /\ Cardinality(running) \in Nat
    BY <1>2, FS_CardinalityType
  <1>4. QED BY <1>3, Z3 DEF Rank

LEMMA NextDecreases ==
  ASSUME AJ, Next
  PROVE Rank' < Rank
  <1>1. IsFiniteSet(Idx) BY NNat, FS_Interval DEF Idx
  <1>2. IsFiniteSet(Idx \ started) /\ IsFiniteSet(running)
    BY <1>1, FS_Subset DEF AJ, AJ1, TypeOK
  <1>3. Cardinality(Idx \ started) \in Nat /\ Cardinality(running) \in Nat
    BY <1>2, FS_CardinalityType
  <1>4. PICK i \in Idx : Start(i) \/ Finish(i) BY DEF Next
  <1>5. CASE Start(i)
    <2>1a. i \notin started BY <1>5 DEF Start, Ready
    <2>1b. running \subseteq started BY DEF AJ, AJ2
    <2>1. i \notin started /\ i \notin running BY <2>1a, <2>1b
    <2>2. Idx \ started' = (Idx \ started) \ {i}
      BY <1>5 DEF Start
    <2>3. Cardinality(Idx \ started') = Cardinality(Idx \ started) - 1
      BY <1>4, <1>2, <2>1, <2>2, FS_RemoveElement
    <2>4. Cardinality(running') = Cardinality(running) + 1
      BY <1>5, <1>2, <2>1, FS_AddElement DEF Start
    <2>5. Cardinality(Idx \ started) > 0
      BY <1>4, <1>2, <2>1, FS_EmptySet, <1>3, Z3
    <2>6. QED BY <2>3, <2>4, <2>5, <1>3, Z3 DEF Rank
  <1>6. CASE Finish(i)
    <2>1. i \in running BY <1>6 DEF Finish
    <2>2. Cardinality(running') = Cardinality(running) - 1
      BY <1>6, <1>2, <2>1, FS_RemoveElement DEF Finish
    <2>3. Cardinality(running) > 0
      BY <1>2, <2>1, <1>3, FS_EmptySet, Z3
    <2>4. QED BY <1>6, <2>2, <2>3, <1>3, Z3 DEF Rank, Finish
  <1>7. QED BY <1>4, <1>5, <1>6

LEMMA NextChanges ==
  ASSUME AJ, Next
  PROVE vars' /= vars
  BY NextDecreases DEF Rank, vars

LEMMA NextAlwaysChanges ==
  ASSUME Next
  PROVE vars' /= vars
  <1>1. PICK i \in Idx : Start(i) \/ Finish(i) BY DEF Next
  <1>2. CASE Start(i)
    <2>1. i \notin started /\ i \in started' BY <1>2 DEF Start, Ready
    <2>2. QED BY <2>1 DEF vars
  <1>3. CASE Finish(i)
    <2>1. i \in running /\ i \notin running' BY <1>3 DEF Finish
    <2>2. QED BY <2>1 DEF vars
  <1>4. QED BY <1>1, <1>2, <1>3

THEOREM NoStuck ==
  ASSUME AJ
  PROVE ~ENABLED Next => Terminated
  <1>1. ASSUME ~Terminated PROVE ENABLED Next
    <2>1. CASE running /= {}
      <3>1. PICK i \in running : TRUE BY <2>1
      <3>2. i \in Idx BY <3>1 DEF AJ, AJ1, TypeOK
      <3>3. QED BY <3>1, <3>2, AutoUSE, ExpandENABLED, Zenon DEF Next
    <2>2. CASE running = {}
      <3>1. Ready /= {} BY <1>1, <2>2 DEF Terminated
      <3>2. PICK i \in Ready : TRUE BY <3>1
      <3>3. i \in Idx BY <3>2 DEF Ready
      <3>4. QED BY <3>2, <3>3, AutoUSE, ExpandENABLED, Zenon DEF Next
    <2>3. QED BY <2>1, <2>2
  <1>2. QED BY <1>1

LEMMA RankStep ==
  ASSUME AJ, [Next]_vars
  PROVE Rank' <= Rank
  <1>1. CASE Next
    BY <1>1, NextDecreases, RankType, Z3
  <1>2. CASE UNCHANGED vars
    BY <1>2, RankType, Z3 DEF vars, Rank
  <1>3. QED BY <1>1, <1>2

THEOREM ProgressSafety ==
  ASSUME Sufficient
  PROVE Spec => [](~ENABLED Next => Terminated)
  <1>1. Init => AJ BY InitAJ
  <1>2. AJ /\ [Next]_vars => AJ' BY NextPreserves
  <1>3. AJ => (~ENABLED Next => Terminated) BY NoStuck
  <1>4. QED BY <1>1, <1>2, <1>3, PTL DEF Spec

====
