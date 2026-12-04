# ADR-0007: The run report is a public contract, "cannot judge" is exit 1 with a reason, and reports go to a separate results store

- **Status:** Proposed
- **Date:** 2026-12-04
- **Author:** Ilyas
- **Reviewer:** *(pending)*
- **Implemented in:** `internal/report`, `internal/restorer/preflight.go`, `cmd/kenshoo/results.go` and `cmd/kenshoo/history.go` of `kenshoo` (release v0.2.0); `deployments/helm` of `kenshoo` (values, a second Secret, an egress rule, `test.sh`)

## 1. Context

Until v0.1.1 the only result of a run was a few log lines and an exit code. That blocks everything that comes after: metrics, alerts, a history, a GUI and agents all need one structured result, and they need to rely on it. v0.2 adds that result and with it three decisions that are hard to undo once other programs read them:

1. **What the report is, and what it may contain.** Once a script, a dashboard or an agent parses it, its shape is a promise.
2. **What an environment problem looks like.** After ADR-0005 more dumps fail for reasons that are not the backup's fault: a dump written by a newer `pg_dump` than the throwaway server, an extension the server image lacks (`postgis`), an extension that needs superuser. All of them were exit 5, "the backup is bad". That is a false alarm, and a verifier that cries wolf gets muted.
3. **Where reports are kept, and with whose credentials.** One run says nothing about trends, so reports have to be stored. The place they are stored must not weaken the isolation ADR-0005 built.

**Scope.** This ADR covers the report, the exit-code meaning and the results store. It does not cover metrics, alerts or a GUI (v0.3), and it does not make a report tamper-proof (see section 5).

## 2. Decision drivers

- **A verifier that cries wolf gets muted.** "Could not judge" and "the backup is bad" must never share an alarm.
- **Never leak backup data.** A report is meant to be stored and shared, so it can never carry a row, a query, an error message or a DSN.
- **Stable for readers.** A program written against v0.2 should keep working when kenshoo adds a field.
- **Least privilege.** The backup credentials stay read-only on the backups. Whatever can write reports must not be able to touch the backups, and the other way round.
- **Losing a report must never change what a run found.**
- **No new infrastructure.** A bucket kenshoo can already talk to is enough.
- **Every guarantee is proven able to fail**: tests shown to catch a deliberate regression.

## 3. Options considered

**A. How "cannot judge" is told apart from "the backup is bad"**

| Option | Pros | Cons |
|---|---|---|
| **A1. Keep exit 5 for everything** | Nothing to change | The false alarm stays |
| **A2. Parse `pg_restore`'s error text** | Catches every failure kind | Fragile, and the text can quote rows |
| **A3. New exit codes per cause** | Alerting by exit code alone | Exit codes become a growing public list, and every reader must learn each one |
| **A4. Ask the archive before restoring, exit 1, name the cause in a `reason` field** | Reads only the table of contents, no data. One exit code keeps its meaning | A reader that wants the cause must read the report |

**B. What the report is**

| Option | Pros | Cons |
|---|---|---|
| **B1. Log lines only** | Nothing to maintain | Nobody can build on it |
| **B2. A JSON document with an explicit version and a closed list of fields** | One shape for people, dashboards and agents. Can be validated | A promise to keep |
| **B3. A free-form JSON log event** | Easy to add things | No contract, and every added thing is a possible leak |

**C. Where reports are kept**

| Option | Pros | Cons |
|---|---|---|
| **C1. Next to the backups, same credentials** | Nothing new to configure | A writer of reports can overwrite backups. A leaked report credential becomes a backup credential |
| **C2. A database or a metrics system** | Queries and trends | New infrastructure, far beyond v0.2 |
| **C3. Local file only (`--report`)** | Already done | Lost with the Pod |
| **C4. A separate bucket or prefix with its own credentials, opt-in** | Least privilege. Works with any S3-compatible store | A second Secret and a second network rule to manage |

## 4. Decision

**A4, B2 and C4.**

**Environment problems are exit 1 with a `reason`.**
- Before restoring, kenshoo runs `pg_restore --list`, which reads the archive's table of contents and no table data. It parses only the two version header lines and the `EXTENSION` lines and discards every other line unread.
- Order: the dump's `pg_dump` major newer than the server's gives `dump_newer_than_server`. An extension the server does not offer gives `extension_unavailable`. One that needs superuser and is not trusted gives `extension_needs_superuser`. These three are exit **1**, never 5.
- An archive whose table of contents cannot be read at all is `unreadable_archive` and stays exit **5**: that one is the backup's fault.
- No new exit codes. If `pg_restore` still fails after a clean check, it is exit 5, now with more confidence that the backup is the problem.
- Other reasons: `timeout`, `interrupted` (exit 1), `usage` (exit 2), `not_implemented` (exit 3). A run that failed for another cause, such as a wrong password, is exit 1 with no `reason`.

**The report is a versioned public contract (`internal/report`).**
- Fields: `schema_version`, `kenshoo_version`, `state`, `reason` (only when there is one), `exit_code`, `started_at`, `finished_at`, `backup` (`name`, `size_bytes`, `last_modified`, `age_seconds`), `server` (`major`), `steps` (`name`, `duration_ms`) and `checks` (`name`, `status`, `value`, `expect`, `duration_ms`).
- **Allowed content is closed**: names, sizes, times and counts. Never a row, a query, error text or a DSN. The report package is a leaf that imports nothing from kenshoo, so the rule lives in one place.
- **Compatibility rules.** `schema_version` stays 1 while fields are only added. Removing or renaming a field raises it. Readers must ignore a field, a `reason` or a check `status` they do not know. Parts that are not known are left out, never written as empty or zero. Times are UTC with exactly three fractional digits.
- `kenshoo doctor` and `kenshoo history` print their own documents, told apart by a `kind` field, with their own `schema_version`.
- Every run that has a report produces one, even a run that ends early (a timeout, a missing admin DSN).

**Reports go to an opt-in results store (`results.storage`).**
- **A different bucket or prefix.** Configuration is refused when the results location is the backup location or inside it (same bucket and endpoint, one prefix containing the other, in either direction). `suffix` is refused too: reports are not filtered.
- **Its own credentials.** The environment variables are `KENSHOO_RESULTS_ACCESS_KEY_ID` and `KENSHOO_RESULTS_SECRET_ACCESS_KEY`, never `AWS_*`, so the results client cannot pick up the backup credentials. In the chart they come from a second Secret, and the chart refuses to render when it is the same Secret as the backups', when `config.results` has no Secret, or when a Secret has no results block.
- **A results block without credentials is a configuration error**: the run stops with exit 2 before any work. Silently dropping every report would be worse than a loud failure.
- **A write failure is only a warning.** It never changes the verdict or the exit code. The write uses a fresh context with a 20-second limit, so a run that timed out or was interrupted still records itself, and a hung store cannot hang the run.
- **Keys.** `<prefix><start time in UTC, milliseconds>-<8 random hex>.json`. The start time makes keys sort in the order runs began. The random suffix means two runs in the same millisecond cannot overwrite each other: overwriting a report would silently destroy history.
- **Network.** With the NetworkPolicy on, `config.results` needs `networkPolicy.resultsStore`, which adds a third egress rule. Without it every write would time out into a warning, so the chart makes you say where the store is. The credentials exist only in the kenshoo container, not in the PostgreSQL sidecar, so restored SQL cannot read them.
- **Reading.** `kenshoo history [--last N] [--format json]` lists the newest reports, newest first. It skips objects that are not reports and never downloads one larger than any report can be.

**Evidence.** The classification and the report model came with tests, each checked against the deliberate regressions listed for its block (for example an inverted version comparison, environment reasons returning exit 5, a DSN inside a report). The results store and `history`: 42 deliberate regressions, all caught, among them a report written under the backup prefix, a write error changing the exit code, a timestamp-only key and `history` returning the oldest first. The chart: 17 new assertions and 20 deliberate regressions, all caught.

## 5. Consequences

- **Positive.** An environment problem no longer looks like a bad backup, and a program can tell the two apart without parsing logs. A report can be stored and shared without carrying backup data. Leaking the report credentials does not expose a backup, and leaking the backup credentials does not let anyone forge history.
- **Exit 1 is broad.** It means "could not judge" for kenshoo's own failures too. A program that needs the cause must read the `reason`, and some causes (a wrong password) have none.
- **A persistent environment problem is a quiet one.** A job that is exit 1 every night with `extension_unavailable` is not an alarm on exit 5. Alerting has to treat repeated exit 1 as a problem of its own, which is left to v0.3.
- **The report is a promise.** A new required field or a renamed one costs a `schema_version` bump and every reader's attention. Fields are added only when something reads them.
- **`history` needs read access to the results store.** Write-only credentials are enough for a run, and `kenshoo doctor` treats a store it cannot list as a warning, not a failure. But `history` cannot work without listing and reading. Anyone who wants write-only runs and a separate reader needs a second credential, which is not built.
- **A report can be forged by whoever can write to the results store.** Reports are not signed. Nothing yet stops someone with write access from storing a report that says `verified`. The credentials are the protection.
- **A report still names things.** It holds the backup's file name and size and the check names, never rows. Treat the results store as internal, not public.
- **No retention.** Reports accumulate. A bucket lifecycle rule is the intended answer, and kenshoo does not delete anything.
- **Two Secrets, two network rules.** Setup has one more thing to configure. The chart's refusals turn the common mistakes into render-time errors.
- **The extension check cannot see versions.** The archive does not record extension versions, so an extension that is present but older than the one the backup used is not detected.

## 6. Follow-up decisions

1. Alert on the **time since the last verified restore** and on repeated exit 1 with the same `reason`, built on the report (v0.3).
2. A lifecycle rule for old reports, documented for S3-compatible stores.
3. An optional separate read credential for `history`, so runs can use write-only credentials.
4. Signed reports, if anyone other than kenshoo is to trust what is in the store.
5. The first `schema_version` 2: decide when a field really has to be removed or renamed, and how long both are written.
6. Revisit separate exit codes for causes only if alerting by exit code turns out not to be enough.

## 7. Review notes

*(To be filled in after review: questions raised, changes made, final status.)*
