<!--
HOW TO FILL THIS IN — delete this comment from the delivered report.

Use this template for health checks, index audits, security audits and
performance reviews built from the diagnostic scripts. Keep every heading, in
this order, even when a section is empty (write "None." under it): a reader who
compares two audits looks for the same headings in the same place.

SEVERITY — rate the impact on THIS system, not the category of the finding.
  Critical  Exposure, data-loss or outage risk that exists right now.
            Examples: account with no password reachable from any host; a
            table with personal data readable by every role; a failed
            replica; a disk or transaction-ID limit about to be reached.
  High      A problem that is costing something measurable now or will soon.
            Examples: a large, frequently read table with no usable index
            (with the scan counts to show it); superuser or ALL PRIVILEGES
            held by accounts that do not need it; an invalid index.
  Medium    Inefficiency or weakened posture with bounded impact.
            Examples: stale statistics; duplicate index on a write-heavy
            table; definer-rights routine owned by a superuser.
  Low       Hygiene with little present cost.
            Examples: duplicate index on a small table; an unused-index
            candidate that still needs a full business cycle of evidence.
  Info      Observations and configuration outside the skill's scope, for
            the owner to consider. No action is proposed.

RULES
- Sort findings by severity, then by how cheap the fix is.
- Evidence is the script output itself: name the script and the `section`,
  and quote the rows. A finding without quoted evidence is an opinion.
- Heuristic sections (unused, duplicate and overlapping indexes, view
  candidates) cannot go above Medium on their own. Say what would confirm
  them instead of raising the severity.
- Usage counters restart with the server. State the statistics window, and
  never recommend dropping an index on a window shorter than a full
  business cycle.
- An empty section goes under "Coverage Limits" unless you verified that its
  source was active (extension installed, statistics enabled, role able to
  see the metadata). Empty is not the same as healthy.
- Every L2+ change is a proposal: fill in Approval, Rollback and Verification.
  Nothing in this report has been executed unless it says so explicitly.
- Do not propose configuration changes; list them as Info for the owner.

LENGTH — the reader is deciding what to do, not auditing the audit.
- A finding with a proposed change gets the full block.
- A finding with no proposed change (most Low and Info ones) gets the short
  block: Severity, Evidence, Impact, and "Next" (what would confirm it or who
  should look at it). Leave out fields that do not apply instead of writing
  "not applicable".
- Findings of the same kind on several objects share one block: list every ID
  in its heading and every object in the evidence.
- If more than about ten findings are Low or Info, keep them in the findings
  table and give the short block only to those that need an explanation.

FINDING IDS — stable across audits, so that two reports can be compared:
  <AREA>-<KIND>:<object>
  AREA is one of HEALTH, IDX, SEC, PERF. KIND is a short fixed word for the
  type of finding (DUPLICATE, UNUSED, INVALID, FULLSCAN, STALE-STATS, BLOAT,
  SUPERUSER, NO-PASSWORD, PUBLIC-ACCESS, DEFINER, ...). The object is the fully
  qualified name. Example: IDX-DUPLICATE:public.orders.idx_orders_date_dup
  Reuse the ID of the previous audit when the finding is the same.
  In the findings table write one row per ID, each ID in full: a grouped or
  abbreviated ID (braces, "and", wildcards) cannot be matched against the
  next audit. Grouping is for the detail blocks only.
-->

# Database Audit Report — [database] ([engine] [version])

| | |
|---|---|
| **Audit type** | [health check / index audit / security audit / performance review — one or several] |
| **Date** | [YYYY-MM-DD] |
| **Environment** | [production / staging / replica / local — and how it was verified] |
| **Connected as** | [role, and what that role is able to do] |
| **Statistics window** | [since when the usage counters have been accumulating, and how long that is] |
| **Scripts run** | [script names, and the version or commit of the skill] |
| **Previous audit** | [date, or "none"] |

Nothing in this report has been executed. Every statement in it is a proposal that needs the approval named next to it.

## Summary

[Three to six sentences: the overall state, what matters most, and the first thing to do. Written for someone who will read nothing else.]

| Severity | Findings |
|----------|----------|
| Critical | [n] |
| High | [n] |
| Medium | [n] |
| Low | [n] |
| Info | [n] |

## Findings

| ID | Severity | Finding | Object | Fix risk level |
|----|----------|---------|--------|----------------|
| [ID] | [severity] | [one line] | [object] | [L1–L4, or "none proposed"] |

### [ID] — [title]

- **Severity:** [level] — [why this level on this system]
- **Evidence:** `[script]` → `[section]`
  ```
  [the rows, as the script printed them]
  ```
- **Impact:** [what this costs or risks, in terms the owner cares about]
- **Confidence:** [confirmed / likely / needs confirmation] — [what would confirm it]
- **Recommendation:** [what to do]
- **Risk level of the change:** [L1–L4] — **Approval:** [who has to approve before anything runs; for L3–L4 also the backup confirmation]
- **Change:**
  ```sql
  [exact SQL, or "none — advisory"]
  ```
- **Rollback:**
  ```sql
  [exact SQL to undo it, the condition that triggers it, or "NOT CLEANLY REVERSIBLE — ..."]
  ```
- **Verification:** [the query or measurement that shows the change worked]

[Repeat for every finding that proposes a change, in the order of the table.]

### [ID] — [title]

- **Severity:** [level] — [why]
- **Evidence:** `[script]` → `[section]`
  ```
  [the rows]
  ```
- **Impact:** [what this costs or risks]
- **Next:** [what would confirm it, or who should look at it — no change is proposed]

[Short block, for findings with no proposed change.]

## Checked and Found Healthy

[What was examined, had data, and showed no problem — with the section it comes from. Only list areas whose source was verified active.]

## Coverage Limits

[What this audit could not see, and why: sections that returned no rows, extensions or statistics that are off, metadata the role cannot read, a statistics window that is too short, engine features not covered. For each one, what the owner would need to enable for the next audit.]

## Changes Since Previous Audit

| ID | Status | Note |
|----|--------|------|
| [ID] | [new / resolved / persisting / worse] | [what changed] |

[If there is no previous audit, write "First audit — this report is the baseline."]

## Recommended Next Steps

1. [The ordered list of actions, each with its finding ID and risk level. Start with what is cheap and safe.]

## Appendix: Raw Output

[Where the full script output is stored, or the output itself when the report must be self-contained.]
