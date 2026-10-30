# A declarative language for the craft-parts lifecycle

This directory documents a proposal to express the **lifecycle rules** of
`canonical/craft-parts` as a declarative artifact, separate from the code that
executes them, so that the rules can be adjusted without rewriting code — and so
that the adjustment can be *checked* rather than merely hoped for.

The subject of the work is described in
[`starcraft-notes/lifecycle/`](../../lifecycle/README.md). The TLA+ formal definition
of the lifecycle is there, together with a checked model of the implementation as
it stands.

---

## The idea in one diagram

```
  lifecycle.dsl  ──lower──►  lifecycle.bc  ──interpret──►  runtime executes
  (the rules)                 (validated artifact)          (scheduler + effects)
        │
        └──generate──►  lifecycle.tla  ──TLC──►  proof  (a CI gate)
```

One source of truth. The DSL is it. The TLA+ model and the bytecode are both
*derived*, so the proof applies to exactly the artefact that ships.

---

## Why not just use TLA+ as the runtime specification?

Because TLA+ is a **proof** language, not an **execution** language. It has no side
effects, so every action would have to become a primitive the interpreter provides;
its state would have to *be* the filesystem and the package manager, which is
precisely the abstraction the model deliberately avoids; and its `Next` relation
says "any enabled action may fire", which is an exploration rule rather than a run
policy. See
[`lifecycle/tla-plus.md` §3.3](../../lifecycle/tla-plus.md#33-refinement-checking--and-a-caveat)
for what happens when you try.

The TLA+ model is therefore *offline*: it is checked in CI, never in the production
path.

---

## What is declarative, and what is not

This is the load-bearing distinction. The DSL declares the **rules**; the code
implements the **effects**.

| Declarative — the DSL | Not declarative — stays in Python |
|---|---|
| The step order and the `previous_steps()` chain | What `PULL` actually fetches |
| The `after` → `dependency_prerequisite_step()` lifting | The plugin build logic |
| Per-action resource read/write sets | `organize_files`, `migrate_files` |
| Parallel-safety classification per resource | overlayfs mount semantics |
| The guard vocabulary and its cascade | apt/dpkg behaviour |
| The dependency and conflict relations | User scriptlets (`override-*`) |

The right-hand column is *implementation*, not rules, and it never should be
declarative. Making it so would turn craft-parts into a workflow engine.

Note that this **extends an existing pattern** rather than inventing one: `parts.yaml`
is already a declarative specification of *what* to build, with a plugin-driven effect
model. The proposal moves the hardcoded *lifecycle* rules into the same kind of
artefact.

---

## The central constraint: the DSL is not a programming language

The DSL must have a **closed, finite vocabulary** of guards and effects, each with a
known meaning. If it can express arbitrary logic then:

- it cannot be modelled in TLA+,
- the compile-time guarantees are lost, and
- craft-parts acquires a second implementation of itself.

This is what keeps the "adjust the rules without rewriting code" promise *safe*:
every adjustment is checked against a closed set of possibilities.

---

## Documents

| Document | Contents |
|---|---|
| [dsl-design.md](dsl-design.md) | The DSL: scope, vocabulary, source syntax, bytecode format, the two interpreters, the parallelism level. |
| [validation.md](validation.md) | How the DSL is validated: compile-time checks, model checking, differential testing, the specification gap, and the evidence ladder. |
| [plan.md](plan.md) | The implementation plan, phase by phase, with exit criteria. |

---

## Status

| Item | Status |
|---|---|
| Investigation of the implemented lifecycle | Done — [`lifecycle/lifecycle.md`](../../lifecycle/lifecycle.md) |
| TLA+ definition of the lifecycle | Done — [`lifecycle/formalization.md`](../../lifecycle/formalization.md) |
| TLA+ model of the **current** implementation, conformance-tested | Done — [`lifecycle/model/`](../../lifecycle/model/README.md) |
| DSL source syntax and vocabulary | Designed — [dsl-design.md](dsl-design.md) |
| DSL → bytecode compiler | Not started |
| DSL → TLA+ generator | Not started |
| Bytecode runtime (guard evaluator + scheduler) | Not started |
| Differential testing harness for serial vs parallel | Not started |

The most recent completed step is the **conformance-tested TLA+ model of the current
implementation**, which is the discovery artefact the DSL vocabulary is derived
from.
