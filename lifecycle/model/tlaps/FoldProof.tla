---- MODULE FoldProof ----
(***************************************************************************)
(* Relate SlotCore's partial-map serial fold to the total-map AFold.       *)
(***************************************************************************)
EXTENDS TranscriptionProof

EmptyRF == [x \in {} |-> 0]
SerialInit == <<[x \in Res |-> 0], [i \in Idx |-> EmptyRF]>>
SerialApply(v, i) ==
  <<[x \in Res |-> IF x \in Writes(i) THEN i ELSE v[1][x]],
    [v[2] EXCEPT ![i] = [x \in Reads(i) |-> v[1][x]]]>>

PartialFold(S) ==
  <<AFold(S)[1],
    [i \in Idx |-> IF i \in S
       THEN [x \in Reads(i) |-> AFold(S)[2][i][x]] ELSE EmptyRF]>>

Prefix(S, k) == S \cap (1..k)

FoldEquations(F, S) ==
  /\ DOMAIN F = 0..N
  /\ F[0] = SerialInit
  /\ \A k \in 1..N :
       F[k] = IF k \in S THEN SerialApply(F[k-1], k) ELSE F[k-1]

LEMMA PartialEmpty == PartialFold({}) = SerialInit
  <1>1. \A x \in Res : LastWriter({}, x) = 0 BY LWEmpty
  <1>2. [x \in Res |-> LastWriter({}, x)] = [x \in Res |-> 0]
    BY <1>1, IsaWithSetExtensionality
  <1>3. QED BY <1>2 DEF PartialFold, AFold, SerialInit, EmptyRF

LEMMA PrefixStep ==
  ASSUME NEW S \in SUBSET Idx, NEW k \in Idx
  PROVE /\ Prefix(S, k-1) \in SUBSET Idx
        /\ \A j \in Prefix(S, k-1) : j < k
        /\ Prefix(S, k) = IF k \in S THEN Prefix(S, k-1) \cup {k}
                          ELSE Prefix(S, k-1)
  BY IdxPos, NNat, Z3 DEF Prefix, Idx

LEMMA PartialAppend ==
  ASSUME NEW S \in SUBSET Idx, NEW k \in Idx, \A j \in S : j < k
  PROVE PartialFold(S \cup {k}) = SerialApply(PartialFold(S), k)
  <1>1. \A x \in Res : LastWriter(S \cup {k}, x) =
        IF x \in Writes(k) THEN k ELSE LastWriter(S, x)
    BY LWAppend
  <1>2. [x \in Res |-> LastWriter(S \cup {k}, x)] =
        [x \in Res |-> IF x \in Writes(k) THEN k ELSE LastWriter(S, x)]
    BY <1>1, IsaWithSetExtensionality
  <1>3. \A i \in Idx :
        IF i = k THEN
          (S \cup {k}) \cap {j \in Idx : j < i} = S
        ELSE IF i \in S THEN
          (S \cup {k}) \cap {j \in Idx : j < i} = S \cap {j \in Idx : j < i}
        ELSE TRUE
    BY IdxPos, Z3
  <1>4. \A x \in Reads(k) :
        AFold(S \cup {k})[2][k][x] = AFold(S)[1][x]
    BY <1>3, PlanRes DEF AFold
  <1>5. [x \in Reads(k) |-> AFold(S \cup {k})[2][k][x]] =
        [x \in Reads(k) |-> AFold(S)[1][x]]
    BY <1>4, IsaWithSetExtensionality
  <1>6. \A i \in Idx \ {k} :
        (IF i \in S \cup {k}
         THEN [x \in Reads(i) |-> AFold(S \cup {k})[2][i][x]] ELSE EmptyRF) =
        (IF i \in S
         THEN [x \in Reads(i) |-> AFold(S)[2][i][x]] ELSE EmptyRF)
    <2>1. ASSUME NEW i \in Idx \ {k}
      PROVE (IF i \in S \cup {k}
         THEN [x \in Reads(i) |-> AFold(S \cup {k})[2][i][x]] ELSE EmptyRF) =
        (IF i \in S
         THEN [x \in Reads(i) |-> AFold(S)[2][i][x]] ELSE EmptyRF)
      <3>1. \A x \in Reads(i) : AFold(S \cup {k})[2][i][x] = AFold(S)[2][i][x]
        BY <2>1, <1>3, PlanRes DEF AFold
      <3>2. QED BY <2>1, <3>1, IsaWithSetExtensionality
    <2>2. QED BY <2>1
  <1>7. \A i \in Idx : PartialFold(S \cup {k})[2][i] =
        [PartialFold(S)[2] EXCEPT ![k] = [x \in Reads(k) |-> PartialFold(S)[1][x]]][i]
    <2>1. ASSUME NEW i \in Idx
      PROVE PartialFold(S \cup {k})[2][i] =
        [PartialFold(S)[2] EXCEPT ![k] = [x \in Reads(k) |-> PartialFold(S)[1][x]]][i]
      <3>1. CASE i = k
        BY <3>1, <1>5 DEF PartialFold
      <3>2. CASE i /= k
        BY <3>2, <2>1, <1>6 DEF PartialFold
      <3>3. QED BY <3>1, <3>2
    <2>2. QED BY <2>1
  <1>8a. DOMAIN PartialFold(S \cup {k})[2] = Idx
    BY DEF PartialFold
  <1>8b. DOMAIN [PartialFold(S)[2] EXCEPT ![k] = [x \in Reads(k) |-> PartialFold(S)[1][x]]] = Idx
    BY DEF PartialFold
  <1>8c. PartialFold(S \cup {k})[2] \in [Idx -> UNION { {EmptyRF} \cup {[x \in Reads(i) |-> AFold(S \cup {k})[2][i][x]]} : i \in Idx}]
    BY DEF PartialFold
  <1>8d. [PartialFold(S)[2] EXCEPT ![k] = [x \in Reads(k) |-> PartialFold(S)[1][x]]] \in
          [Idx -> UNION { {EmptyRF} \cup {[x \in Reads(i) |-> AFold(S)[2][i][x]], [x \in Reads(k) |-> PartialFold(S)[1][x]]} : i \in Idx}]
    BY DEF PartialFold
  <1>8. PartialFold(S \cup {k})[2] =
        [PartialFold(S)[2] EXCEPT ![k] = [x \in Reads(k) |-> PartialFold(S)[1][x]]]
    BY <1>7, <1>8a, <1>8b, <1>8c, <1>8d, IsaWithSetExtensionality
  <1>9. PartialFold(S \cup {k})[1] =
        [x \in Res |-> IF x \in Writes(k) THEN k ELSE PartialFold(S)[1][x]]
    BY <1>2 DEF PartialFold, AFold
  <1>10. QED BY <1>8, <1>9, Isa DEF SerialApply, PartialFold

THEOREM FoldExists ==
  ASSUME NEW S \in SUBSET Idx
  PROVE \E F : FoldEquations(F, S)
  <1> DEFINE F == [k \in 0..N |-> PartialFold(Prefix(S, k))]
  <1>1. DOMAIN F = 0..N BY DEF F
  <1>2. F[0] = SerialInit BY NNat, PartialEmpty DEF F, Prefix
  <1>3. \A k \in 1..N : F[k] = IF k \in S THEN SerialApply(F[k-1], k) ELSE F[k-1]
    <2>1. ASSUME NEW k \in 1..N
      PROVE F[k] = IF k \in S THEN SerialApply(F[k-1], k) ELSE F[k-1]
      <3>1. k \in Idx /\ k-1 \in 0..N BY <2>1, NNat, Z3 DEF Idx
      <3>2. Prefix(S, k-1) \in SUBSET Idx /\ (\A j \in Prefix(S, k-1) : j < k) /\
             Prefix(S, k) = IF k \in S THEN Prefix(S, k-1) \cup {k} ELSE Prefix(S, k-1)
        BY <3>1, PrefixStep
      <3>3. PartialFold(Prefix(S, k-1) \cup {k}) = SerialApply(PartialFold(Prefix(S, k-1)), k)
        BY <3>1, <3>2, PartialAppend
      <3>4. F[k] = PartialFold(Prefix(S, k)) /\ F[k-1] = PartialFold(Prefix(S, k-1))
        BY <2>1, <3>1 DEF F
      <3>5. QED BY <3>2, <3>3, <3>4
    <2>2. QED BY <2>1
  <1>4. QED BY <1>1, <1>2, <1>3 DEF FoldEquations

THEOREM FoldTranscription ==
  ASSUME NEW S \in SUBSET Idx, NEW F, FoldEquations(F, S)
  PROVE F[N] = PartialFold(S)
  <1> DEFINE P(k) == k \in 0..N => F[k] = PartialFold(Prefix(S, k))
  <1>1. P(0)
    BY PartialEmpty DEF P, FoldEquations, Prefix
  <1>2. ASSUME NEW k \in Nat, P(k) PROVE P(k+1)
    <2>1. ASSUME k+1 \in 0..N PROVE F[k+1] = PartialFold(Prefix(S, k+1))
      <3>1. k \in 0..N /\ k+1 \in Idx
        BY <2>1, NNat, Z3 DEF Idx
      <3>2. Prefix(S, k) \in SUBSET Idx /\
            \A j \in Prefix(S, k) : j < k+1
        BY <3>1, PrefixStep, Z3
      <3>3. PartialFold(Prefix(S, k) \cup {k+1}) =
            SerialApply(PartialFold(Prefix(S, k)), k+1)
        BY <3>1, <3>2, PartialAppend
      <3>4. F[k] = PartialFold(Prefix(S, k)) BY <1>2, <3>1 DEF P
      <3>5. Prefix(S, k+1) = IF k+1 \in S THEN Prefix(S, k) \cup {k+1}
                               ELSE Prefix(S, k)
        BY <3>1, PrefixStep, Z3
      <3>6. F[k+1] = IF k+1 \in S THEN SerialApply(F[k], k+1) ELSE F[k]
        BY <3>1, Z3 DEF FoldEquations, Idx
      <3>7. QED BY <3>3, <3>4, <3>5, <3>6
    <2>2. QED BY <2>1 DEF P
  <1>3. \A k \in Nat : P(k) BY <1>1, <1>2, NatInduction
  <1>4. Prefix(S, N) = S BY NNat DEF Prefix, Idx
  <1>5. QED BY <1>3, <1>4, NNat DEF P

ProjectedState ==
  <<val, [i \in Idx |-> IF i \in done
           THEN [x \in Reads(i) |-> rf[i][x]] ELSE EmptyRF]>>

THEOREM SerialFoldSafety ==
  ASSUME Sufficient, NEW F, FoldEquations(F, Idx)
  PROVE Spec => [](Terminated /\ failed = {} => ProjectedState = F[N])
  <1>1. Init => AJ BY InitAJ
  <1>2. AJ /\ [Next]_vars => AJ' BY NextPreserves
  <1>3. ASSUME AJ, Terminated, failed = {}
    PROVE ProjectedState = F[N]
    <2>1. done = Idx /\ <<val, rf>> = AFold(Idx)
      BY <1>3, FailureConsequence, PrereqBackward DEF Converges
    <2>2. ProjectedState = PartialFold(Idx)
      BY <2>1 DEF ProjectedState, PartialFold
    <2>3. F[N] = PartialFold(Idx)
      BY FoldTranscription
    <2>4. QED BY <2>2, <2>3
  <1>4. AJ => (Terminated /\ failed = {} => ProjectedState = F[N])
    BY <1>3
  <1>5. QED BY <1>1, <1>2, <1>4, PTL DEF Spec, ProjectedState
====
