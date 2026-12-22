---- MODULE TranscriptionCheck ----
(***************************************************************************)
(* Checks, with TLC, that the non-recursive transcription used for the     *)
(* Apalache inductive check (SlotInductive.tla) agrees with SlotCore's     *)
(* recursive Fold and Anc on every reachable state of the hand plan.       *)
(***************************************************************************)
EXTENDS SlotExecutor

ZeroRF == [x \in Res |-> 0]
Max(S) == CHOOSE m \in S : \A k \in S : k <= m
LastWriter(S, x) == Max((S \cap {j \in Idx : x \in Writes(j)}) \cup {0})
AFold(S) ==
  << [x \in Res |-> LastWriter(S, x)],
     [i \in Idx |-> IF i \in S
                    THEN [x \in Res |-> IF x \in Reads(i)
                                           THEN LastWriter(S \cap {j \in Idx : j < i}, x)
                                           ELSE 0]
                    ELSE ZeroRF] >>
AncN(i) ==
  LET S0 == Prereq(i)
      S1 == S0 \cup UNION {Prereq(j) : j \in S0}
      S2 == S1 \cup UNION {Prereq(j) : j \in S1}
      S3 == S2 \cup UNION {Prereq(j) : j \in S2}
      S4 == S3 \cup UNION {Prereq(j) : j \in S3}
      S5 == S4 \cup UNION {Prereq(j) : j \in S4}
  IN S5

Inv == /\ AFold(done)[1] = Fold(done, N)[1]
       /\ \A i \in done : \A x \in Reads(i) : AFold(done)[2][i][x] = Fold(done, N)[2][i][x]
       /\ \A i \in Idx : AncN(i) = Anc[i]
====
