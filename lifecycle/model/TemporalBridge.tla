--------------------------- MODULE TemporalBridge ---------------------------
(***************************************************************************)
(* A concrete temporal-induction bridge for the hand-written overlay plan.  *)
(*                                                                         *)
(* SlotCoreProof.tla proves the temporal consequence for arbitrary plans    *)
(* in TLAPS.  This module checks it independently on the finite state      *)
(* graph of the hand-written overlay plan, naming the induction ingredients  *)
(* for review.                                                              *)
(***************************************************************************)
EXTENDS SlotExecutor

BridgeGood == TypeOK /\ QuiescentConverges

\* These names expose the usual induction ingredients.  InitBridge is checked
\* as an initial-state invariant; StepBridge is checked at every transition.
InitBridge == Init => BridgeGood
StepBridge == BridgeGood /\ [Next]_vars => BridgeGood'

TemporalInvariant == Spec => []BridgeGood
TemporalBridge == Spec => []QuiescentConverges

=============================================================================
