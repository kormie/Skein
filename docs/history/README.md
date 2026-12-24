# History

These are old working documents. They are kept so that anyone can see how Skein was
built, what went wrong, and how it was found. Do not use them to learn the language:
each one describes the code on the day it was written. For the language as it is now,
read [the specification](../SKEIN_SPEC.md).

Paths and line numbers in these files are also from their day. The first principles
document that the audits measure against is now
[docs/design/first-principles.md](../design/first-principles.md).

## Who built Skein

Skein was built mostly by coding agents, under David's direction. David set the goals,
made the decisions and merged the work. The agents wrote most of the code, the tests and
the documents, including the audits here. Up to 10 July 2026 the repository had 561
commits:

| Author | Commits |
|---|---|
| Two coding agents | 368 (331 and 37) |
| David | 190, of which 134 are merge commits and 41 are squashed pull requests |
| The benchmark bot | 3 |

You can count them yourself with `git shortlog -sn`. David appears there under two names.

So agents wrote the code and agents audited it. The later audits try to make up for that:
the June one marks the findings that were confirmed in the source, and the July one says
that every claim was checked against the code or by running a program.

## The documents

| Written | Document | What it is |
|---|---|---|
| 11 February 2026 | [Audit against the first principles](AUDIT_FIRST_PRINCIPLES.md) | Grades the four-day-old compiler against its own design, one principle at a time |
| 9 June 2026 | [Codebase audit](AUDIT_2026-06-09.md) | A review of all four apps for bugs and risks, with a log of what was done about each finding |
| 15 June 2026 | [Capability-bound implementations](capability-bound-implementations.md) | A design for replacing effects in tests. It was dropped the same day |
| 2 July 2026 | [Sanity check after the type checker work](2026-07-post-wave-b-sanity-check.md) | Tries to break the new type checker, then checks whether the plan still matched the code |
| July 2026 | [The old roadmap](roadmap-2026-07.md) | The plan for a version 1.0 that did not happen, with a log of the work that was finished. The [roadmap today](../ROADMAP.md) is one page |

## What you can learn from them

- **A language can look finished before it is.** In February the pipeline ran from source
  to bytecode and more than a thousand tests passed. The type checker still gave up on
  most real expressions, and the specification's own examples did not compile. The tests
  covered what was built, not what was promised. The examples in section 8 of the
  specification are now compiled by the test suite.
- **Compile-time checks are not enough on their own.** The same audit found effects that
  the compiler guarded and the runtime let through.
- **The BEAM does not stop you from making the usual BEAM mistakes.** The June audit found
  atoms made from outside input, tables created in a race, processes that started themselves
  without a supervisor, and a log that grew for ever.
- **Ask what the compiler accepts, not what it rejects.** In July the audit wrote small
  programs that should fail and looked for ones that compiled. It found four kinds,
  among them a bare `Ok` used as a value, and values inside `"${...}"` that crashed when
  the program ran.
- **Plans go out of date faster than code.** The July audit's largest correction was to
  the plan, which still listed finished work as open.
- **A design that is replaced is still worth reading.** The dropped design says why a test
  double for an effect should be part of the capability. The
  [design that replaced it](../design/scenario-capability-environments.md) keeps that
  idea and explains what was wrong with the rest.
