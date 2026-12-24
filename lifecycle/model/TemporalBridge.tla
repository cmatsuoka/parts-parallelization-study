--------------------------- MODULE TemporalBridge ---------------------------
(***************************************************************************)
(* A concrete temporal-induction bridge for the hand-written overlay plan.  *)
(*                                                                         *)
(* SlotCoreProof.tla proves the corresponding state-level obligations for  *)
(* arbitrary plans, but the installed TLAPS temporal backends do not        *)
(* discharge the final abstract lifting rule.  This module makes that      *)
(* lifting obligation explicit and lets TLC check it for one finite plan.   *)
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
