---------------------------- MODULE LifecycleMini ---------------------------
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS P1, P2
CONSTANT Shared

pathOf(p) == IF Shared THEN "shared" ELSE p

Plan == << [part |-> P1, step |-> "build"],
           [part |-> P1, step |-> "stage"],
           [part |-> P2, step |-> "build"],
           [part |-> P2, step |-> "stage"] >>

StageEffect(tree, e) ==
  {x \in tree : x[1] # pathOf(e.part)} \cup {<<pathOf(e.part), e.part>>}

Effect(tree, e) == IF e.step = "stage" THEN StageEffect(tree, e) ELSE tree

RECURSIVE ApplyPlan(_, _)
ApplyPlan(plan, tree) ==
  IF Len(plan) = 0
  THEN tree
  ELSE ApplyPlan(Tail(plan), Effect(tree, Head(plan)))

Canonical == ApplyPlan(Plan, {})

VARIABLES built, staged, tree, done

vars == << built, staged, tree, done >>

Init ==
  /\ built = {}
  /\ staged = {}
  /\ tree = {}
  /\ done = FALSE

Build(p) ==
  /\ p \notin built
  /\ built' = built \cup {p}
  /\ UNCHANGED << staged, tree, done >>

Stage(p) ==
  /\ p \in built
  /\ p \notin staged
  /\ staged' = staged \cup {p}
  /\ tree' = StageEffect(tree, [part |-> p, step |-> "stage"])
  /\ done' = (staged' = {P1, P2})
  /\ UNCHANGED built

Next ==  \/ \E p \in {P1, P2} : Build(p)
        \/ \E p \in {P1, P2} : Stage(p)
        \/ /\ done
           /\ UNCHANGED vars

Spec == Init /\ [][Next]_vars

Converges == done => tree = Canonical
======================================================================
