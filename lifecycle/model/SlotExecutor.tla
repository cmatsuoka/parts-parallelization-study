--------------------------- MODULE SlotExecutor ---------------------------
(***************************************************************************)
(* Two hand-transcribed plans for the slot executor of SlotCore.tla.      *)
(*                                                                         *)
(* The plans are the REAL plans of craft-parts @ 0f68656c for the          *)
(* projects given in ../parallelization.md §8.  The footprints are         *)
(* written here in TLA+, independently of the Python table in              *)
(* slot_conformance.py; the harness cross-checks the two.                  *)
(*                                                                         *)
(* Mode "planner" restricts the prerequisites to what the sequencer knows  *)
(* today and is expected to violate QuiescentConverges.                    *)
(***************************************************************************)
EXTENDS Sequences, SlotCore

CONSTANTS
  Overlay,    \* TRUE: overlay-enabled scenario; FALSE: overlay disabled
  Mode        \* "footprint": prerequisites include resource conflicts
              \* "planner":   only the dependencies the sequencer knows today

ASSUME Mode \in {"footprint", "planner"}

A(p, s, t) == [part |-> p, step |-> s, type |-> t]

(* craft-parts plan for: a: nil; b: nil, after [a]; c: nil.  Target PRIME. *)
PlanNoOverlay == <<
  A("a","PULL","RUN"), A("b","PULL","RUN"), A("c","PULL","RUN"),
  A("a","BUILD","RUN"),
  A("a","PULL","SKIP"), A("a","BUILD","SKIP"), A("a","STAGE","RUN"),
  A("b","BUILD","RUN"), A("c","BUILD","RUN"),
  A("a","STAGE","SKIP"), A("b","STAGE","RUN"), A("c","STAGE","RUN"),
  A("a","PRIME","RUN"), A("b","PRIME","RUN"), A("c","PRIME","RUN") >>

(* Same, overlay enabled: a: overlay-packages; b: nil; c: after [a].      *)
PlanOverlay == <<
  A("a","PULL","RUN"), A("b","PULL","RUN"), A("c","PULL","RUN"),
  A("a","OVERLAY","RUN"), A("b","OVERLAY","RUN"), A("c","OVERLAY","RUN"),
  A("a","BUILD","RUN"), A("b","BUILD","RUN"),
  A("a","PULL","SKIP"), A("a","OVERLAY","SKIP"), A("a","BUILD","SKIP"),
  A("a","STAGE","RUN"),
  A("c","BUILD","RUN"),
  A("a","STAGE","SKIP"), A("b","STAGE","RUN"), A("c","STAGE","RUN"),
  A("a","PRIME","RUN"), A("b","PRIME","RUN"), A("c","PRIME","RUN") >>

Plan    == IF Overlay THEN PlanOverlay ELSE PlanNoOverlay
HandN   == Len(Plan)
Parts   == {"a", "b", "c"}
After   == [p \in Parts |-> IF Overlay THEN (IF p = "c" THEN {"a"} ELSE {})
                                       ELSE (IF p = "b" THEN {"a"} ELSE {})]
HasOverlay == IF Overlay THEN {"a"} ELSE {}
\* has_overlay_visibility: overlay parts and their dependants (parts.py:1428)
Viewers == IF Overlay THEN {"a", "c"} ELSE {}

\* Resource names follow craft_parts_prereqs.footprints.  The per-part
\* stage and prime trees are only used by the finer tiers.
Src(p)  == "src:" \o p
Inst(p) == "install:" \o p
HandRes == {Src(p) : p \in Parts} \cup {Inst(p) : p \in Parts}
       \cup {"stage:" \o p : p \in Parts} \cup {"prime:" \o p : p \in Parts}
       \cup {"stage", "prime", "overlay", "project-vars"}

(***************************************************************************)
(* Footprints.  SKIP touches no tree (executor.py:248-255); its project    *)
(* variable write is left out of this model (see parallelization.md §8).  *)
(***************************************************************************)
HandReads(i) ==
  LET a == Plan[i] IN
  IF a.type = "SKIP" THEN {} ELSE
  \* Every step's environment lists the bin dirs of its own install dir and
  \* of the stage dir that exist (environment.py:101-111).  Found by the
  \* footprint audit, prototype/verify/audit.py.
  {Inst(a.part), "stage"} \cup
  CASE a.step = "PULL"    -> {}
    [] a.step = "OVERLAY" -> {"overlay", Src(a.part)}
       \* BUILD reads the shared stage dir via the build environment
       \* (environment.py:101) and, for viewers, mounts the overlay
       \* (part_handler.py:486).
    [] a.step = "BUILD"   -> {Src(a.part), "stage"}
                             \cup (IF a.part \in Viewers THEN {"overlay"} ELSE {})
       \* The collision check reads EVERY part's install dir
       \* (executor.py:257-260, collisions.py:80-101).
    [] a.step = "STAGE"   -> {Inst(p) : p \in Parts} \cup {"stage"}
                             \cup (IF a.part \in HasOverlay THEN {"overlay"} ELSE {})
    [] a.step = "PRIME"   -> {"stage", "prime"}

HandWrites(i) ==
  LET a == Plan[i] IN
  IF a.type = "SKIP" THEN {} ELSE
  CASE a.step = "PULL"    -> {Src(a.part)}
    [] a.step = "OVERLAY" -> {"overlay"}   \* layer stack, exclusive mount
    [] a.step = "BUILD"   -> {Inst(a.part)}
                             \cup (IF a.part \in Viewers THEN {"overlay"} ELSE {})
    [] a.step = "STAGE"   -> {"stage"}
    [] a.step = "PRIME"   -> {"prime"}

StepOrder == <<"PULL", "OVERLAY", "BUILD", "STAGE", "PRIME">>
Rank(s) == CHOOSE k \in 1..5 : StepOrder[k] = s
DepStep(s) == CASE s \in {"BUILD", "STAGE"} -> "STAGE"   \* steps.py:89-114
               [] s = "PRIME"               -> "PRIME"
               [] OTHER                     -> "NONE"

(* What the sequencer knows today: the step lattice of the same part and  *)
(* the `after` edges (sequencer.py:250-264).  The nearest earlier          *)
(* occurrence is enough; the rest follows by transitivity.                *)
PlannerPrereq(i) ==
  { j \in 1..(i-1) :
      \/ /\ Plan[j].part = Plan[i].part
         /\ Rank(Plan[j].step) < Rank(Plan[i].step)
      \/ /\ Plan[j].part \in After[Plan[i].part]
         /\ Plan[j].step = DepStep(Plan[i].step) }

HandConflict(i, j) ==
  \/ HandWrites(i) \cap (HandReads(j) \cup HandWrites(j)) /= {}
  \/ HandReads(i) \cap HandWrites(j) /= {}

OverlayBarrier(i) == "overlay" \in HandReads(i) \cup HandWrites(i)

OverlayBarrierPrereq(i) ==
  { j \in 1..(i-1) : OverlayBarrier(i) \/ OverlayBarrier(j) }

HandPrereq(i) ==
  IF Mode = "planner" THEN PlannerPrereq(i)
  ELSE PlannerPrereq(i)
       \cup { j \in 1..(i-1) : HandConflict(j, i) }
       \cup IF Mode = "footprint" THEN OverlayBarrierPrereq(i) ELSE {}

=============================================================================
