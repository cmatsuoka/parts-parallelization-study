---- MODULE TranscriptionProof ----
(***************************************************************************)
(* Bridges for the serial and prerequisite transcriptions.                 *)
(***************************************************************************)
EXTENDS SlotCoreProof

(* State the recursive Anc equations without a recursive operator, which   *)
(* tlapm cannot process.  A is the complete index-to-ancestor function.   *)
AncEquations(A) ==
  /\ A \in [Idx -> SUBSET Idx]
  /\ \A i \in Idx : A[i] = Prereq(i) \cup UNION {A[j] : j \in Prereq(i)}

AncSufficient(A) ==
  \A i \in Idx : \A j \in Idx : j < i /\ Conflict(j, i) => j \in A[i]

LEMMA AncBackward ==
  ASSUME NEW A, AncEquations(A)
  PROVE \A i \in Idx : A[i] \subseteq 1..(i-1)
  <1> DEFINE P(n) == n \in Idx => A[n] \subseteq 1..(n-1)
  <1>1. ASSUME NEW n \in Nat, \A k \in 0..(n-1) : P(k)
    PROVE P(n)
    <2>1. ASSUME n \in Idx
      PROVE A[n] \subseteq 1..(n-1)
      <3>1. Prereq(n) \subseteq 1..(n-1)
        BY <2>1, PrereqBackward DEF Idx
      <3>2. \A j \in Prereq(n) : A[j] \subseteq 1..(n-1)
        <4>1. ASSUME NEW j \in Prereq(n) PROVE A[j] \subseteq 1..(n-1)
          <5>1. j \in 0..(n-1) /\ j \in Idx
            BY <3>1, <1>1, <2>1, NNat, Z3 DEF Idx
          <5>2. A[j] \subseteq 1..(j-1)
            BY <5>1, <1>1 DEF P
          <5>3. QED
            BY <5>1, <5>2, NNat, Z3 DEF Idx
        <4>2. QED BY <4>1
      <3>3. QED
        BY <2>1, <3>1, <3>2 DEF AncEquations
    <2>2. QED BY <2>1 DEF P
  <1> HIDE DEF P
  <1>2. \A n \in Nat : P(n)
    BY ONLY <1>1, GeneralNatInduction, Isa
  <1> USE DEF P
  <1>3. QED BY <1>2, NNat DEF P, Idx

LEMMA AncTransitive ==
  ASSUME NEW A, AncEquations(A)
  PROVE \A i \in Idx : \A j \in A[i] : A[j] \subseteq A[i]
  <1> DEFINE P(n) == n \in Idx => \A j \in A[n] : A[j] \subseteq A[n]
  <1>1. ASSUME NEW n \in Nat, \A k \in 0..(n-1) : P(k)
    PROVE P(n)
    <2>1. ASSUME n \in Idx, NEW j \in A[n]
      PROVE A[j] \subseteq A[n]
      <3>1. j \in Prereq(n) \/ \E k \in Prereq(n) : j \in A[k]
        BY <2>1 DEF AncEquations
      <3>2. CASE j \in Prereq(n)
        BY <3>2, <2>1 DEF AncEquations
      <3>3. CASE \E k \in Prereq(n) : j \in A[k]
        <4>1. PICK k \in Prereq(n) : j \in A[k]
          BY <3>3
        <4>2. k \in 0..(n-1) /\ k \in Idx
          BY <4>1, <2>1, <1>1, PrereqBackward, NNat, Z3 DEF Idx
        <4>3. A[j] \subseteq A[k]
          BY <4>1, <4>2, <1>1 DEF P
        <4>4. A[k] \subseteq A[n]
          BY <4>1, <2>1 DEF AncEquations
        <4>5. QED BY <4>3, <4>4
      <3>4. QED BY <3>1, <3>2, <3>3
    <2>2. QED BY <2>1 DEF P
  <1> HIDE DEF P
  <1>2. \A n \in Nat : P(n)
    BY ONLY <1>1, GeneralNatInduction, Isa
  <1> USE DEF P
  <1>3. QED BY <1>2, NNat DEF P, Idx

LEMMA AncClosed ==
  ASSUME NEW A, AncEquations(A), NEW i \in Idx
  PROVE DownClosed(A[i] \cup {i})
  <1>1. \A j \in A[i] \cup {i} : Prereq(j) \subseteq A[i] \cup {i}
    <2>1. ASSUME NEW j \in A[i] \cup {i} PROVE Prereq(j) \subseteq A[i] \cup {i}
      <3>1. CASE j = i
        BY <3>1 DEF AncEquations
      <3>2. CASE j /= i
        <4>1. j \in A[i]
          BY <2>1, <3>2
        <4>2. j \in Idx
          BY <4>1 DEF AncEquations
        <4>3. A[j] \subseteq A[i]
          BY <4>1, AncTransitive
        <4>4. Prereq(j) \subseteq A[i]
          BY <4>2, <4>3 DEF AncEquations
        <4>5. QED BY <4>4
      <3>3. QED BY <3>1, <3>2
    <2>2. QED BY <2>1
  <1>2. QED BY <1>1 DEF DownClosed

LEMMA AncContained ==
  ASSUME NEW A, AncEquations(A), NEW T \in SUBSET Idx, DownClosed(T)
  PROVE \A i \in T : A[i] \subseteq T
  <1> DEFINE P(n) == n \in T => A[n] \subseteq T
  <1>1. ASSUME NEW n \in Nat, \A k \in 0..(n-1) : P(k)
    PROVE P(n)
    <2>1. ASSUME n \in T
      PROVE A[n] \subseteq T
      <3>1. n \in Idx
        BY <2>1
      <3>2. Prereq(n) \subseteq T /\ Prereq(n) \subseteq 1..(n-1)
        BY <2>1, <3>1, PrereqBackward DEF DownClosed, Idx
      <3>3. \A j \in Prereq(n) : A[j] \subseteq T
        <4>1. ASSUME NEW j \in Prereq(n) PROVE A[j] \subseteq T
          <5>1. j \in 0..(n-1) /\ j \in T
            BY <4>1, <3>2, Z3
          <5>2. QED BY <5>1, <1>1 DEF P
        <4>2. QED BY <4>1
      <3>4. QED BY <3>1, <3>2, <3>3 DEF AncEquations
    <2>2. QED BY <2>1 DEF P
  <1> HIDE DEF P
  <1>2. \A n \in Nat : P(n)
    BY ONLY <1>1, GeneralNatInduction, Isa
  <1> USE DEF P
  <1>3. QED BY <1>2, NNat DEF P, Idx

THEOREM AncSufficiencyEquivalence ==
  ASSUME NEW A, AncEquations(A)
  PROVE AncSufficient(A) <=> Sufficient
  <1>1. ASSUME AncSufficient(A) PROVE Sufficient
    <2>1. ASSUME NEW T \in SUBSET Idx, DownClosed(T), NEW i \in T,
                 NEW j \in Idx, j < i, Conflict(j, i)
      PROVE j \in T
      <3>1. j \in A[i]
        BY <1>1, <2>1 DEF AncSufficient
      <3>2. A[i] \subseteq T
        BY <2>1, AncContained
      <3>3. QED BY <3>1, <3>2
    <2>2. QED BY <2>1 DEF Sufficient
  <1>2. ASSUME Sufficient PROVE AncSufficient(A)
    <2>1. ASSUME NEW i \in Idx, NEW j \in Idx, j < i, Conflict(j, i)
      PROVE j \in A[i]
      <3>1. A[i] \cup {i} \in SUBSET Idx
        BY <2>1 DEF AncEquations
      <3>2. DownClosed(A[i] \cup {i})
        BY <2>1, AncClosed
      <3>3. j \in A[i] \cup {i}
        BY <1>2, <2>1, <3>1, <3>2 DEF Sufficient
      <3>4. QED BY <2>1, <3>3, IdxPos, Z3
    <2>2. QED BY <2>1 DEF AncSufficient
  <1>3. QED BY <1>1, <1>2

THEOREM AncestorSafety ==
  ASSUME NEW A, AncEquations(A), AncSufficient(A)
  PROVE Spec => []QConv
  <1>1. Sufficient BY AncSufficiencyEquivalence
  <1>2. QED BY <1>1, Main

THEOREM AncestorFailureSafety ==
  ASSUME NEW A, AncEquations(A), AncSufficient(A)
  PROVE Spec => [](SameFailure /\ Converges)
  <1>1. Sufficient BY AncSufficiencyEquivalence
  <1>2. QED BY <1>1, FailureMain

(* Appending an index larger than every member of S updates precisely its
   written resources.  No conflict or prerequisite assumption is needed. *)
LEMMA LWAppend ==
  ASSUME NEW S \in SUBSET Idx, NEW k \in Idx,
         \A j \in S : j < k, NEW x \in Res
  PROVE LastWriter(S \cup {k}, x) =
        IF x \in Writes(k) THEN k ELSE LastWriter(S, x)
  <1>1. S \cup {k} \in SUBSET Idx BY DEF Idx
  <1>2. CASE x \in Writes(k)
    <2>1. k \in (S \cup {k}) \cap Writers(x)
      BY <1>2 DEF Writers
    <2>2. k <= LastWriter(S \cup {k}, x)
      BY <1>1, <2>1, LWMembership
    <2>3. LastWriter(S \cup {k}, x) = 0 \/
          LastWriter(S \cup {k}, x) \in (S \cup {k}) \cap Writers(x)
      BY <1>1, LWMembership
    <2>4. LastWriter(S \cup {k}, x) <= k
      BY <1>2, <2>3, IdxPos, Z3
    <2>5. LastWriter(S \cup {k}, x) \in Nat /\ k \in Nat
      BY <1>1, LWRange, IdxPos, Z3
    <2>6. QED BY <1>2, <2>2, <2>4, <2>5, Z3
  <1>3. CASE x \notin Writes(k)
    <2>1. (S \cup {k}) \cap Writers(x) = S \cap Writers(x)
      BY <1>3 DEF Writers
    <2>2. QED BY <1>3, <2>1 DEF LastWriter
  <1>4. QED BY <1>2, <1>3
====
