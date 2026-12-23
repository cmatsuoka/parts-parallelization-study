# Agent rules for this repository

## What this project is

This repository holds the study notes and prototypes for making
craft-parts execute lifecycle actions in parallel without changing the
result of a build. It contains the design notes, TLA+ models and their
checks, a process-pool slot executor prototype, and the differential,
footprint-audit and conformance harnesses that compare parallel runs
against serial ones.

## Rigor and correctness

Correctness comes before convenience. Changes to executors, models,
harnesses or their conclusions must be backed by evidence: a check that can
fail (with a negative control where possible), a measured result, or a proof
step. Do not claim a behavior is verified without stating the exact scope
and limits of what was checked, and keep the notes honest about the
remaining model-to-reality gap.

## Git

- Keep the subject line short, lowercase and imperative, with no trailing
  period and no `feat:`-style prefix.
- Leave a blank line after the subject, then write the body.
- Always wrap commit message bodies at 72 characters.
- The body explains **what changed and why**, not a line-by-line account of
  how. Say which behavior, files or documents are affected and what the change
  establishes. Mention measured results or verification commands when the
  commit records them.
- Use plain prose in the present tense ("add", "mark", "record"), one or more
  paragraphs separated by blank lines. Reference plan phases or sections by
  name when relevant.
- Put trailers such as `Signed-off-by:` at the end, after a blank line.
