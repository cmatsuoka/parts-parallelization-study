# A brief introduction to TLA+

This is a primer for readers who need to read, review or write the formal definition of
the craft-parts lifecycle. It is not a complete language reference — the
[TLA+ book](https://lamport.azurewebsites.net/tla/tla.html) and the
[tools documentation](https://github.com/tlaplus/tlaplus) are the authority. The goal
here is to be able to follow the argument in
[formalization.md](formalization.md).

A checked minimal example accompanies this document:
[model/LifecycleMini.tla](model/LifecycleMini.tla), with instructions in
[model/README.md](model/README.md).

---

## 1. What TLA+ is

TLA+ is a **specification language for concurrent and distributed systems**, designed by
Leslie Lamport. It is *not* a programming language: you do not implement it, you
*specify* properties with it.

Three ideas make it fit this project:

1. **It is declarative.** You describe the *states* a system can be in and the *actions*
   that move it between them. You never describe a control flow. A parallel
   implementation and a serial implementation of the same lifecycle are then *the same
   transition system*; they differ only in which behaviours you allow. This is exactly
   the distinction the proof needs.
2. **It has native temporal logic.** Beyond ordinary predicates you can say things like
   "always, if the executor is running then eventually every part is primed" (`[]`,
   `<>`, `~>`), and express fairness (`WF_`, `SF_`).
3. **It is mechanisable.** TLC enumerates the reachable states and checks invariants,
   liveness properties, and refinement relations against them.

---

## 2. Anatomy of a specification

A TLA+ module looks like this (this is the checked example, abridged):

```tla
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

RECURSIVE ApplyPlan(_, _)
ApplyPlan(plan, tree) ==
  IF Len(plan) = 0
  THEN tree
  ELSE ApplyPlan(Tail(plan), StageEffect(tree, Head(plan)))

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
=======================================================================
```

The pieces:

| Piece | Meaning |
|---|---|
| `VARIABLES` | The state variables. A *state* is a function from these to values. |
| `Init` | The initial state predicate. |
| An *action* | A predicate over `state` and `state'`. Primed variables (`x'`) denote the next state. `UNCHANGED` asserts a variable does not change. |
| `Next` | The disjunction of all actions — the transition relation. |
| `Spec` | The specification: `Init` holds, and `Next` holds at every step, allowing stuttering. `[Next]_vars` is `Next \/ UNCHANGED vars`. |
| `vars` | The tuple of all variables; used by `[Next]_vars` and by `UNCHANGED vars`. |
| `RECURSIVE` | Declares an operator before its own definition, for recursive operators such as `ApplyPlan`. |

Note that `Next` above is *not* "serial" or "parallel" — it simply says "some action may
fire". The serial implementation and the parallel implementation correspond to different
*restrictions* of the behaviours of this same transition system. That is the point.

### Useful operators

| Operator | Meaning |
|---|---|
| `/\`, `\/`, `~`, `=>` | conjunction, disjunction, negation, implication |
| `=`, `#`, `<`, `\in`, `\subseteq` | equality, inequality, comparison, membership |
| `x'`, `x''` | next, next-next value of a variable |
| `[f EXCEPT ![k] = v]` | function update |
| `{x \in S : P}` | set filter |
| `\E x \in S : P`, `\A x \in S : P` | exists / for all |
| `CHOOSE x \in S : P` | pick an arbitrary witness |
| `LET x == e IN b` | local binding |
| `ENABLED A` | "action `A` is currently possible" |
| `WF_v(A)`, `SF_v(A)` | weak / strong fairness of `A` over `v` |
| `[]P`, `<>P`, `P ~> Q` | always, eventually, leads-to |
| `INSTANCE`, `LOCAL` | module reuse, module scoping |

### PlusCal

PlusCal is a structured, imperative-looking algorithm language that lives inside TLA+
comments and is *translated* into TLA+ by the `pcal` translator (part of the TLA+
Toolbox). It is convenient for writing the parallel executor's algorithm, because it
gives labelled processes, `with`, `await` and `either`/`or` without hand-rolling the
`UNCHANGED` bookkeeping. The generated TLA+ is what TLC checks.

```tala
process (Part \in Parts)
variables pc = "start";
{
start:
  await Ready(self);
  Build(self);
  pc := "stage";
stage:
  Stage(self);
  pc := "done";
}
```

---

## 3. What TLC does

TLC is the model checker. Given a `.tla` module and a `.cfg` configuration file, it
**enumerates the reachable states** and checks the requested properties.

A `.cfg` looks like:

```
SPECIFICATION Spec

CONSTANTS
  P1 = P1
  P2 = P2
  Shared = FALSE

INVARIANT Converges
```

TLC checks three kinds of thing.

### 3.1 Invariants (safety)

A state predicate that must hold in *every* reachable state. TLC explores the state
space and reports the shortest counterexample trace it finds. This is how you find the
races: an invariant like "every parallel execution ends in the canonical result" fails
on a trace showing exactly which two actions interleaved badly.

From the checked example, with the two parts staging to **disjoint** paths:

```
Model checking completed. No error has been found.
15 states generated, 9 distinct states found, 0 states left on queue.
```

With the two parts staging to the **same** path — the collision case:

```
Error: Invariant Converges is violated.
Error: The behavior up to this point is:
State 4: <Stage ...>
/\ tree = {<<"shared", P2>>}
/\ staged = {P2}
State 5: <Stage ...>
/\ tree = {<<"shared", P1>>}
/\ staged = {P1, P2}
```

The trace *is* the race: `P2` staged first, `P1` staged over it, and the final tree
depends on the order. That is the artefact the whole exercise exists to be able to
produce.

### 3.2 Properties (liveness / behaviour)

Temporal formulas such as `<>AllPrimed` or `WF_vars(Next)`. TLC checks these by
searching for a behaviour that violates them.

### 3.3 Refinement checking — and a caveat

TLC can check that one specification *refines* another. You give it a concrete
specification and an abstract one:

```
SPECIFICATION Spec_Parallel     \* the concrete (parallel) specification
PROPERTY    Spec_Serial         \* the abstract (serial) specification
VIEW        ViewOp              \* optional: how to project a concrete state
```

TLC then checks that **every behaviour of the concrete specification, mapped through
`VIEW`, is a behaviour of the abstract specification**.

> **A caveat that matters here.** This is *behaviour inclusion*, and "same final
> result" is not behaviour inclusion. Both of the obvious formulations were tried on
> the checked example and both misbehave:
>
> - **Without a `VIEW`**, the naive `Spec_Parallel => Spec_Serial` fails
>   immediately. The parallel execution genuinely visits intermediate states the serial
>   one never visits — after `Build(P2)` the state is `built = {P2}`, which the plan
>   order `Build(P1), Stage(P1), Build(P2), Stage(P2)` never produces. That is not a
>   defect in the model; it is the truth about the two behaviours.
> - **With a `VIEW`**, the projection collapses TLC's state exploration. The same
>   configuration reported a spurious `Deadlock reached`, and a deliberately wrong
>   `Canonical` still produced `No error has been found` — a *vacuous* pass.
>
> The formulation that works is the **terminal-state invariant**: compute the serial
> result as a *pure fold over the plan* (`ApplyPlan` / `Canonical` in the example), and
> check that every parallel execution ends there. This is what
> [formalization.md §3.4](formalization.md#34-the-tla-encoding) specifies.
>
> The general lesson: a transition system has no notion of "serial" or "parallel". A
> spec that allows any enabled action to fire admits *all* interleavings; the serial
> implementation is the subset of behaviours that follow the plan order. So "is the
> parallel version correct?" is not "are these two transition systems equal?" but
> "does every interleaving end in the same observation as the plan order?"

---

## 4. Other tools in the family

| Tool | What it adds | When you need it |
|---|---|---|
| **Apalache** | SMT-based symbolic model checker. Works on *bounded* traces with type inference, and can check *inductive invariants* — properties TLC cannot establish, because TLC only explores reachable states. | When the state space is too large for TLC, or when the property is inductive rather than reachable. |
| **TLAPS** | A deductive proof assistant. Proves TLA+ theorems with SMT solvers and interactive proofs. | When a theorem must hold for *all* sizes, not just those TLC can enumerate. Heavy setup. |
| **TLA+ Toolbox** | IDE: syntax highlighting, the PlusCal translator, the model checker and the proof manager front-ends. | Day-to-day work. |

---

## 5. How the constructs map onto the lifecycle

| Lifecycle concept | TLA+ construct |
|---|---|
| A part | A value in a constant set `Parts` |
| A step (`PULL`…`PRIME`) | A value in a constant set `Steps`, ordered by a constant relation |
| The plan | A constant sequence of `<<part, step>>` (as `Plan` in the example) |
| The planner's decision for a `(part, step)` | A variable `plan \in [Parts -> [Steps -> ActionType]]` |
| The state of a `(part, step)` | A variable `state \in [Parts -> [Steps -> Status]]` |
| The logical clock (the planner's `serial`) | A variable `serial \in [Parts -> [Steps -> Nat]]` |
| The shared stage tree | A variable `stageTree` — a set of `<<path, entry>>` pairs |
| The shared prime tree | A variable `primeTree` |
| Project variables | A variable `vars \in [Str -> Str]` |
| The overlay layer stack | A variable `layerStack`, plus a constant `ordered` relation |
| A step's execution | An action `Step_pull(p)`, `Step_build(p)`, … |
| "This action may run now" | The action's *guard* |
| "Run this action now" | The action's *effect* (the primed variables) |
| The serial result | A pure fold over the plan: `Canonical` |
| "Every parallel run ends in the serial result" | The invariant `done => obs = Canonical` |
| "The lifecycle terminates" | A temporal property, checked with TLC |

---

## 6. Practical guidance

**Keep the model small.** TLC enumerates states; the state space grows with the product
of the variables. A useful first model has **2–3 parts and 2–3 steps**, with the shared
resources abstracted to a handful of paths. Coverage of the *rules* matters; coverage of
all *states* does not.

**Abstract the filesystem.** Model the stage tree as a set of `<<path, entry>>` pairs,
not as a filesystem. The entry should carry what the lifecycle actually manipulates
(content digest, mode, symlink target, xattrs) and *not* carry what it does not
(inode numbers, hardlink grouping, mtimes). See
[formalization.md §2](formalization.md#2-defining-the-same-result).

**Compute the expected result as a pure fold.** The canonical result should be
`ApplyPlan(Plan, initial)` — a fold over the plan, with no concurrency in it. That
makes the property a single invariant and keeps the serial semantics in one place,
independent of the parallel model.

**Write the counterexample first.** A model that only ever passes proves less than one
that first demonstrates the race it is meant to rule out. Encode the *current*
behaviour — including the destructive `unlink` + `link` in `migrate_files()` — and let
TLC find the interleaving. Then encode the restructured behaviour and check that the
counterexample disappears.

**Write the abstract and concrete specs explicitly.** Do not try to express "serial" and
"parallel" as a flag inside one spec.

**Use symmetry where it helps.** Parts are interchangeable except for their
dependencies, so TLC's `SYMMETRY` can collapse many equivalent states. It is a
productivity tool, not a correctness tool — do not let it hide a real ordering
distinction.

**Do not model the kernel.** Overlayfs mount semantics, `chroot`, apt and dpkg are
external systems. TLA+ can state their *contracts* ("the mount is exclusive", "the
layer stack is ordered"), and those contracts are then validated by differential testing
against the real implementation rather than by the model. Attempting to model overlayfs
inside TLA+ would produce a model of a system that does not exist.
