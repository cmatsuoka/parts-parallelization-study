--------------------------- MODULE TemporalBridge ---------------------------
(***************************************************************************)
(* A concrete temporal-induction bridge for the hand-written overlay plan.  *)
(*                                                                         *)
(* SlotCoreProof.tla proves a related temporal consequence for arbitrary    *)
(* plans over a SlotCore transcription.  This module checks the concrete  *)
(* overlay plan's finite state graph, naming the induction ingredients    *)
(* for review.  No transition-system refinement has been proved.           *)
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
