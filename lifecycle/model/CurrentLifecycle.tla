------------------------- MODULE CurrentLifecycle -------------------------
(***************************************************************************)
(* A model of the craft-parts *planner* (Sequencer) and the serial         *)
(* executor's lifecycle state transitions.  External step implementations  *)
(* are declared filesystem transformations, not TLA+ programs.             *)
(*                                                                         *)
(* This is the "discovery" model: it is written to mirror the structure of *)
(* the Python implementation, so that the rules can be read off it and     *)
(* expressed in the lifecycle DSL.  It is checked against the real         *)
(* sequencer by the conformance harness (see README.md).                   *)
(*                                                                         *)
(* SCOPE AND DEVIATIONS -- read these before trusting the model.           *)
(*                                                                         *)
(*  * Planner conformance excludes OVERLAY.  The executor accepts OVERLAY  *)
(*    actions, but represents a layer's visible result as OverlayOutput.   *)
(*    It does not model overlayfs mounts, whiteouts, layer hashes, or the  *)
(*    overlay->stage/prime migrations.                                     *)
(*                                                                         *)
(*  * The dirty-report cache of the StateManager is NOT modelled           *)
(*    (check_if_dirty is treated as pure).  See README.md for the          *)
(*    analysis of why this is believed to be immaterial.                   *)
(*                                                                         *)
(*  * The *inputs* to the dirty/outdated decisions are abstracted to       *)
(*    booleans (PropsChanged, SourceModified).  The *decision structure*   *)
(*    -- the order of the tests and which outcome wins -- is exact.        *)
(*                                                                         *)
(*  * The expansion of dependencies iterates a Python set, so its order    *)
(*    is not deterministic (Part uses identity hashing).  The model        *)
(*    expands in PartOrder; conformance therefore compares action          *)
(*    *sets*, not sequences.                                               *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS
  Parts,
  StepSeq,
  PartOrder,
  Deps,
  InitInfo,
  InitNextSerial,
  PropsChanged,
  SourceModified,
  SourceOutput,
  OverlayOutput,
  BuildOutput,
  StageSelection,
  PrimeSelection,
  TargetStep,
  RerunTarget

\* The values of the constants above are supplied by the configuration file,
\* which substitutes the scenario operators defined at the end of this module
\* (Parts <- PartsValue, and so on).  The harness rewrites that scenario
\* block to generate a new case.

\* ============================ Types =====================================

Steps == {"PULL", "BUILD", "STAGE", "PRIME"}

ActionType == {"RUN", "RERUN", "SKIP", "UPDATE"}

Action == [part : Parts, step : Steps, atype : ActionType]

StepInfo == [ran : BOOLEAN, serial : Nat, updated : BOOLEAN]

NoInfo == [ran |-> FALSE, serial |-> 0, updated |-> FALSE]

PState == [info : [Parts -> [Steps -> StepInfo]],
           actions : Seq(Action),
           nextSerial : Nat]

Content == UNION {
  SourceOutput[p] \cup OverlayOutput[p] \cup BuildOutput[p] : p \in Parts
}

\* ======================= Step relations =================================

Idx(s) == CHOOSE i \in 1..Len(StepSeq) : StepSeq[i] = s

PrevSteps(s) == IF Idx(s) = 1 THEN <<>> ELSE SubSeq(StepSeq, 1, Idx(s) - 1)

NextSteps(s) == IF Idx(s) = Len(StepSeq) THEN <<>> ELSE SubSeq(StepSeq, Idx(s) + 1, Len(StepSeq))

StepsUpTo(t) == SubSeq(StepSeq, 1, Idx(t))

StepsFrom(s) == {t \in Steps : Idx(t) >= Idx(s)}

LastPrev(s) == IF PrevSteps(s) = <<>> THEN "NONE" ELSE PrevSteps(s)[Len(PrevSteps(s))]

\* ======================= Dependency rules ===============================
\* dependency_prerequisite_step(), for the non-overlay lifecycle.

PrereqStep(s) ==
  IF s = "PULL" THEN "NONE"
  ELSE IF s = "BUILD" THEN "STAGE"
  ELSE IF s = "STAGE" THEN "STAGE"
  ELSE "PRIME"

RECURSIVE TransDepsOf(_, _)
TransDepsOf(p, acc) ==
  IF acc = {} THEN acc
  ELSE LET direct == {q \in Parts : \E r \in acc : q \in Deps[r]} \ acc IN
       IF direct = {} THEN acc ELSE TransDepsOf(p, acc \cup direct)

TransDeps(p) == TransDepsOf(p, Deps[p]) \ {p}

RECURSIVE FilterSeq(_, _)
FilterSeq(S, keep) ==
  IF S = <<>> THEN <<>>
  ELSE IF Head(S) \in keep THEN <<Head(S)>> \o FilterSeq(Tail(S), keep)
       ELSE FilterSeq(Tail(S), keep)

OrderedDeps(p) == FilterSeq(PartOrder, Deps[p])

\* ======================= State accessors ================================

HasRun(p, s, st) == st.info[p][s].ran

Serial(p, s, st) == st.info[p][s].serial

IsUpdated(p, s, st) == st.info[p][s].updated

\* ======================= Dirty / outdated ===============================

IsOutdated(p, s, st) ==
  IF IsUpdated(p, s, st) THEN "NO"
  ELSE IF ~HasRun(p, s, st) THEN "NO"
  ELSE IF s = "PULL" THEN
         IF SourceModified[p] THEN "SOURCE" ELSE "NO"
       ELSE IF s = "BUILD" THEN
         IF Serial(p, "PULL", st) > Serial(p, "BUILD", st) THEN "PREV" ELSE "NO"
       ELSE IF \E i \in 1..Len(PrevSteps(s)) :
              Serial(p, PrevSteps(s)[i], st) > Serial(p, s, st)
         THEN "PREV" ELSE "NO"

RECURSIVE ShouldRun(_, _, _), IsDirty(_, _, _)

ShouldRun(p, s, st) ==
  IF ~HasRun(p, s, st)
       \/ IsOutdated(p, s, st) # "NO"
       \/ IsDirty(p, s, st) # "NO"
  THEN TRUE
  ELSE IF LastPrev(s) = "NONE" THEN FALSE
       ELSE ShouldRun(p, LastPrev(s), st)

IsDirty(p, s, st) ==
  IF ~HasRun(p, s, st) THEN "NO"
  ELSE IF PropsChanged[p][s] THEN "PROPS"
  ELSE IF \E d \in TransDeps(p) :
          LET ps == PrereqStep(s) IN
          ps # "NONE"
            /\ (Serial(d, ps, st) > Serial(p, s, st) \/ ShouldRun(d, ps, st))
       THEN "DEPS"
       ELSE "NO"

\* ======================= Planner leaves =================================

AddAction(p, s, atype, st) ==
  [st EXCEPT !.actions = Append(@, [part |-> p, step |-> s, atype |-> atype])]

SetState(p, s, st) ==
  LET newinfo == [st.info EXCEPT ![p][s] =
                     [ran |-> TRUE, serial |-> st.nextSerial, updated |-> FALSE]] IN
  [st EXCEPT !.info = newinfo, !.nextSerial = st.nextSerial + 1]

UpdateTimestamp(p, s, st) ==
  LET newinfo == [st.info EXCEPT ![p][s] =
                     [st.info[p][s] EXCEPT !.serial = st.nextSerial]] IN
  [st EXCEPT !.info = newinfo, !.nextSerial = st.nextSerial + 1]

CleanPart(p, s, st) ==
  LET newinfo == [r \in Parts |->
                    IF r = p THEN [q \in Steps |->
                                    IF q \in StepsFrom(s) THEN NoInfo ELSE st.info[r][q]]
                    ELSE st.info[r]] IN
  [st EXCEPT !.info = newinfo]

SkipStep(p, s, st) == AddAction(p, s, "SKIP", st)

UpdateStep(p, s, st) ==
  LET st1 == AddAction(p, s, "UPDATE", st) IN
  LET st2 == UpdateTimestamp(p, s, st1) IN
  LET newinfo == [st2.info EXCEPT ![p][s].updated = TRUE] IN
  [st2 EXCEPT !.info = newinfo]

\* ======================= Planner ========================================
\* Mirrors craft_parts/sequencer.py.

RECURSIVE PlanAll(_, _, _), PlanAllSteps(_, _, _, _), PlanAllParts(_, _, _, _)
RECURSIVE PlanStep(_, _, _, _), RunStep(_, _, _, _), RerunStep(_, _, _)
RECURSIVE ProcessDeps(_, _, _), ProcessDepsList(_, _, _, _)

PlanAll(target, parts, st) == PlanAllSteps(StepsUpTo(target), parts, target, st)

PlanAllSteps(steps, parts, target, st) ==
  IF steps = <<>> THEN st
  ELSE LET st1 == PlanAllParts(parts, target, steps[1], st) IN
       PlanAllSteps(Tail(steps), parts, target, st1)

PlanAllParts(parts, target, s, st) ==
  IF parts = <<>> THEN st
  ELSE LET st1 == PlanStep(s, target, Head(parts), st) IN
       PlanAllParts(Tail(parts), target, s, st1)

PlanStep(s, target, p, st) ==
  IF ~HasRun(p, s, st)
  THEN RunStep(p, s, st, "RUN")
  ELSE IF s = target /\ RerunTarget
  THEN RerunStep(p, s, st)
  ELSE IF IsDirty(p, s, st) # "NO"
  THEN RerunStep(p, s, st)
  ELSE IF IsOutdated(p, s, st) # "NO"
  THEN UpdateStep(p, s, st)
  ELSE SkipStep(p, s, st)

RerunStep(p, s, st) ==
  LET st1 == CleanPart(p, s, st) IN
  RunStep(p, s, st1, "RERUN")

RunStep(p, s, st, atype) ==
  LET st1 == ProcessDeps(p, s, st) IN
  LET st2 == AddAction(p, s, atype, st1) IN
  SetState(p, s, st2)

ProcessDeps(p, s, st) == ProcessDepsList(OrderedDeps(p), p, s, st)

ProcessDepsList(deps, p, s, st) ==
  IF deps = <<>> THEN st
  ELSE LET d == Head(deps) IN
       LET ps == PrereqStep(s) IN
       LET st1 == IF ps = "NONE" \/ ~ShouldRun(d, ps, st)
                  THEN st
                  ELSE PlanAll(ps, <<d>>, st) IN
       ProcessDepsList(Tail(deps), p, s, st1)

\* ======================= Executor =======================================
\* The action list is executed serially.  Source, plugin, scriptlet, package,
\* callback, and mount effects are supplied as declared per-part outputs.  This
\* makes their observable filesystem contract explicit without modelling Bash
\* or external services.

PathsOf(S) == {x[1] : x \in S}

Replace(tree, additions) ==
  {x \in tree : x[1] \notin PathsOf(additions)} \cup additions

DoesRun(a) == a.atype # "SKIP"

WritesState(a) == a.atype = "RUN" \/ a.atype = "RERUN"

PullEffect(src, a) ==
  IF DoesRun(a) THEN [src EXCEPT ![a.part] = SourceOutput[a.part]] ELSE src

OverlayEffect(overlay, a) ==
  IF DoesRun(a) THEN Replace(overlay, OverlayOutput[a.part]) ELSE overlay

BuildEffect(install, a) ==
  IF DoesRun(a) THEN [install EXCEPT ![a.part] = BuildOutput[a.part]] ELSE install

StageEffect(tree, install, a) ==
  IF DoesRun(a) THEN Replace(tree, install[a.part] \cap StageSelection[a.part]) ELSE tree

PrimeEffect(tree, prime, a) ==
  IF DoesRun(a) THEN Replace(prime, tree \cap PrimeSelection[a.part]) ELSE prime

RECURSIVE ExecActions(_, _, _, _, _, _)
ExecActions(acts, src, overlay, install, stage, prime) ==
  IF acts = <<>> THEN <<src, overlay, install, stage, prime>>
  ELSE LET a == Head(acts) IN
       IF a.step = "PULL"
       THEN ExecActions(Tail(acts), PullEffect(src, a), overlay, install, stage, prime)
       ELSE IF a.step = "OVERLAY"
       THEN ExecActions(Tail(acts), src, OverlayEffect(overlay, a), install, stage, prime)
       ELSE IF a.step = "BUILD"
       THEN ExecActions(Tail(acts), src, overlay, BuildEffect(install, a), stage, prime)
       ELSE IF a.step = "STAGE"
       THEN ExecActions(Tail(acts), src, overlay, install, StageEffect(stage, install, a), prime)
       ELSE IF a.step = "PRIME"
       THEN ExecActions(Tail(acts), src, overlay, install, stage, PrimeEffect(stage, prime, a))
       ELSE ExecActions(Tail(acts), src, overlay, install, stage, prime)

\* ======================= The model ======================================

InitState == [info |-> InitInfo, actions |-> <<>>, nextSerial |-> InitNextSerial]

Planned == PlanAll(TargetStep, PartOrder, InitState)

PlannedActions == Planned.actions

Result == ExecActions(
  PlannedActions, [p \in Parts |-> {}], {}, [p \in Parts |-> {}], {}, {}
)

VARIABLES phase, planState, fullPlan, sourceTrees, overlayTree, installTrees, stageTree, primeTree, completed

vars == << phase, planState, fullPlan, sourceTrees, overlayTree, installTrees, stageTree, primeTree, completed >>

Init ==
  /\ phase = "plan"
  /\ planState = InitState
  /\ fullPlan = <<>>
   /\ sourceTrees = [p \in Parts |-> {}]
   /\ overlayTree = {}
   /\ installTrees = [p \in Parts |-> {}]
   /\ stageTree = {}
   /\ primeTree = {}
   /\ completed = <<>>

PlanNext ==
  /\ phase = "plan"
  /\ planState' = Planned
  /\ fullPlan' = Planned.actions
  /\ phase' = "printed"
   /\ UNCHANGED << sourceTrees, overlayTree, installTrees, stageTree, primeTree, completed >>

PrintNext ==
  /\ phase = "printed"
  /\ PrintT(<<"PLAN=", PlannedActions>>)
   /\ PrintT(<<"RESULT=", Result>>)
  /\ phase' = "execute"
   /\ UNCHANGED << planState, fullPlan, sourceTrees, overlayTree, installTrees, stageTree, primeTree, completed >>

ExecNext ==
  /\ phase = "execute"
  /\ planState.actions # <<>>
  /\ LET a == Head(planState.actions) IN (
      /\ planState' = [planState EXCEPT !.actions = Tail(@)]
      /\ sourceTrees' = IF a.step = "PULL" THEN PullEffect(sourceTrees, a) ELSE sourceTrees
      /\ overlayTree' = IF a.step = "OVERLAY" THEN OverlayEffect(overlayTree, a) ELSE overlayTree
      /\ installTrees' = IF a.step = "BUILD" THEN BuildEffect(installTrees, a) ELSE installTrees
      /\ stageTree' = IF a.step = "STAGE" THEN StageEffect(stageTree, installTrees, a) ELSE stageTree
      /\ primeTree' = IF a.step = "PRIME" THEN PrimeEffect(stageTree, primeTree, a) ELSE primeTree
      /\ completed' = Append(completed, [action |-> a, state_written |-> WritesState(a)])
      /\ UNCHANGED fullPlan )
  /\ phase' = "execute"

DoneNext ==
  /\ phase = "execute"
  /\ planState.actions = <<>>
  /\ PrintT(<<"EXEC_STAGE=", stageTree>>)
  /\ PrintT(<<"EXEC_PRIME=", primeTree>>)
  /\ phase' = "done"
   /\ UNCHANGED << planState, fullPlan, sourceTrees, overlayTree, installTrees, stageTree, primeTree, completed >>

FinishNext ==
  /\ phase = "done"
  /\ UNCHANGED vars

Next == PlanNext \/ PrintNext \/ ExecNext \/ DoneNext \/ FinishNext

Spec == Init /\ [][Next]_vars

TypeOK ==
  /\ phase \in {"plan", "printed", "execute", "done"}
  /\ planState.info \in [Parts -> [Steps -> StepInfo]]
  /\ planState.nextSerial \in Nat
  /\ \A i \in 1..Len(fullPlan) :
        fullPlan[i].part \in Parts
        /\ fullPlan[i].step \in Steps
        /\ fullPlan[i].atype \in ActionType
   /\ sourceTrees \in [Parts -> SUBSET Content]
   /\ overlayTree \in SUBSET Content
   /\ installTrees \in [Parts -> SUBSET Content]
   /\ stageTree \in SUBSET Content
   /\ primeTree \in SUBSET Content
   /\ completed \in Seq([action : Action, state_written : BOOLEAN])

ExecutorMatchesFold ==
  phase = "done" =>
    <<sourceTrees, overlayTree, installTrees, stageTree, primeTree>> = Result

SerialMonotonic ==
  \A p \in Parts : \A s \in Steps :
     planState.info[p][s].serial < planState.nextSerial

EveryPartPrimed ==
  \/ phase = "plan"
  \/ TargetStep # "PRIME"
  \/ \A p \in Parts :
     \E i \in 1..Len(fullPlan) :
        fullPlan[i].part = p /\ fullPlan[i].step = "PRIME"

\* ==== BEGIN SCENARIO (harness-generated) ====

PartsValue == {"a", "b"}

StepSeqValue == <<"PULL", "BUILD", "STAGE", "PRIME">>

PartOrderValue == <<"a", "b">>

DepsValue == [p \in PartsValue |-> {}]

InitInfoValue ==
  [p \in PartsValue |-> [s \in Steps |-> NoInfo]]

InitNextSerialValue == 1

PropsChangedValue == [p \in PartsValue |-> [s \in Steps |-> FALSE]]

SourceModifiedValue == [p \in PartsValue |-> FALSE]

SourceOutputValue ==
  [p \in PartsValue |-> {}]

OverlayOutputValue ==
  [p \in PartsValue |-> {}]

BuildOutputValue ==
  [p \in PartsValue |-> {<< "/usr/bin/" \o p, p >> }]

StageSelectionValue ==
  [p \in PartsValue |-> BuildOutputValue[p]]

PrimeSelectionValue ==
  [p \in PartsValue |-> BuildOutputValue[p]]

TargetStepValue == "PRIME"

RerunTargetValue == FALSE

\* ==== END SCENARIO (harness-generated) ====

==========================================================================
