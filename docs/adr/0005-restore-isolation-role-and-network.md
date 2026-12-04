# ADR-0005: Isolate the restore of untrusted backups with a one-off database role and a NetworkPolicy

- **Status:** Proposed
- **Date:** 2026-11-29
- **Author:** Ilyas
- **Reviewer:** *(pending)*
- **Implemented in:** `internal/pgdb/` and `README.md` of `kenshoo` (hardening step 8a); `deployments/helm/templates/networkpolicy.yaml`, its helper, values and `test.sh` in `kenshoo` (step 8b); `clusters/local/kenshoo.yaml` of this repository (pull request #20)

## 1. Context

kenshoo restores the newest backup from object storage into a throwaway PostgreSQL, runs SQL checks, and reports a verdict. In the chart this happens in one CronJob Pod: the `kenshoo` container plus a `postgres` sidecar (an init container with `restartPolicy: Always`) listening on `127.0.0.1` with `trust` authentication. Until v0.1.0 kenshoo connected to it as `postgres`, a superuser.

**A backup is code, not data.** `pg_restore` replays SQL as whichever role connects. As a superuser that SQL can run shell commands (`COPY ... PROGRAM`), read and write files, and install functions in untrusted languages. Anyone who can write to the bucket (leaked credentials, a loose bucket policy, a compromised backup job) can therefore plant a dump that executes code inside the verification Pod. The sidecar shares the Pod's network namespace, so that code also has the Pod's network: before this ADR a probe from a Pod with the same labels reached the object store, the Kubernetes API, Kyverno in another namespace, and the internet (all four `OPEN`).

**Scope.** This ADR limits what a hostile dump can *do* to the cluster. It does not stop a hostile dump from *fooling the checks*: whoever authors the backup can make any data look healthy. It also does not cover escapes from the container runtime or kernel.

## 2. Decision drivers

- **Contain the blast radius** of a malicious or corrupted dump, assuming the bucket is not fully trusted.
- **Two independent layers**, so bypassing one does not give everything: identity inside the database, and the network around the Pod.
- **Works beyond the chart.** kenshoo also runs against a shared throwaway server, where a superuser restore is worse than in a disposable sidecar.
- **No new infrastructure** and a small memory footprint (the local node has about 3.8 GiB).
- **Keep the exit-code contract.** Exit 5 means "the backup is bad"; avoid creating new false alarms where possible.
- **Every protection is proven able to fail**: tests that were shown to catch a deliberate regression, and a live test.

## 3. Options considered

**Database identity**

| Option | Pros | Cons |
|---|---|---|
| **A. Keep restoring as the admin role** (the sidecar is disposable anyway) | Nothing to change | A hostile dump gets code execution in a Pod that has network access |
| **B. `pg_restore --role` or `SET ROLE`** | One flag | Not a boundary: the dump can run `RESET ROLE`, and the session user is still the superuser |
| **C. A one-off `LOGIN` role per run, `NOSUPERUSER`, owning only the throwaway database** | The session user itself is weak. Works with any server. Dropped after every run | The admin needs `CREATEROLE`. Dumps that need superuser fail |
| **D. One fixed weak role created when the sidecar starts** | Admin needs no `CREATEROLE` | Setup lives outside kenshoo. The role persists between runs on a shared server |
| **E. A sandboxed runtime per run (gVisor, Kata, a separate node)** | Strongest isolation | Far too heavy for a 3.8 GiB local node, and a large new dependency |

**Network**

| Option | Pros | Cons |
|---|---|---|
| **F. No network policy** | Nothing to maintain | See the context: everything is reachable |
| **G. Kubernetes NetworkPolicy: deny-all ingress, egress to DNS and the object store only** | Built in, no new components, testable in CI and live | Cannot match hostnames (CIDRs only). Needs a CNI that enforces it |
| **H. Cilium FQDN policies** | Can allow a hostname | Needs the Cilium CNI, which k3s does not use by default |
| **I. An egress proxy or service mesh** | Rich control | A lot of moving parts for a CronJob |

## 4. Decision

**Option C for identity and option G for the network.**

**One-off role (kenshoo `internal/pgdb`).**
- `Provision` creates `kenshoo_verify_<hex>` as `LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS` with a random hex password (hex only, so it can sit in a SQL literal without escaping), creates the database `OWNER` that role, and revokes all access to it from `PUBLIC`.
- The role and the database share one name, so `Drop` needs no extra state.
- The DSN carries the role's credentials, so `pg_restore` and every check run as that role with no other code changing.
- `Drop` removes the database first, then the role (a role that owns a database cannot be dropped). If any `Provision` step fails, `Drop` runs, so a half-created role is not leaked.
- The admin DSN must now be a superuser, or have `CREATEDB` and `CREATEROLE`.

**NetworkPolicy (the chart).**
- On by default (`networkPolicy.enabled: true`). Ingress is denied entirely. Egress is allowed only to CoreDNS (`k8s-app=kube-dns` in `kube-system`, port 53 over UDP and TCP) and to the object store.
- The object store is `networkPolicy.objectStore.to` and `.ports`, required while the policy is enabled: rendering fails with a clear message otherwise. In the local cluster it is the Garage pods (`app=garage` in `kenshoo-demo`, port 3900), declared in `clusters/local/kenshoo.yaml`.
- The policy selects Pods by `app.kubernetes.io/name` and `app.kubernetes.io/instance` only, so a chart version bump cannot unselect them. A chart test checks these labels appear on the CronJob's pod template, because a policy that selects nothing fails silently.
- Policies match Pod IPs and container ports after the Service's NAT, so the rule names the object store's Pods and container port, not the Service.

**Evidence.** Role: 6 new tests, and 5 deliberate regressions (superuser role, `DROP ROLE` removed, checks keeping the admin DSN, a password that is not hex-safe, `PUBLIC` access not revoked) were each caught. Chart: 11 new `test.sh` checks, and 8 deliberate regressions (ingress not isolated, selector drift, TCP DNS removed, an allow-all rule, missing object store accepted, policy off by default, wrong DNS selector, object store hard-coded to `0.0.0.0/0`) were each caught. Live: from a Pod with the Job's labels, the object store stayed reachable under the policy while the API server, Kyverno and the internet were closed, and all four were open again after the policy was removed. A real Job then completed with the verdict `verified` under the policy.

## 5. Consequences

- **Positive.** A hostile dump can no longer run programs or read files on the server, and what is left of it cannot reach the cluster or the internet. Each layer is covered by tests that have been shown to fail.
- **Dumps that need superuser exit 5.** The common cases are extensions that are not marked trusted, such as `postgis`. Trusted ones (`pgcrypto`, `uuid-ossp`, `citext`, `pg_trgm`, `hstore`) work for the database owner from PostgreSQL 13. This is a false alarm of the same kind as a `pg_dump` newer than the server: "kenshoo cannot restore this" is reported as "the backup is bad", and kenshoo deliberately does not expose raw `pg_restore` errors that could tell them apart.
- **Admin requirement is higher.** `CREATEDB` is no longer enough. The chart uses a superuser and is what the tests cover. A non-superuser admin with `CREATEROLE` is untested and may also need membership in the new role to create a database it owns; it would fail cleanly at `Provision`.
- **Password in server logs.** `CREATE ROLE ... PASSWORD` can appear in server logs under `log_statement=ddl`. The role lives for minutes and the chart's server uses `trust`, so this is accepted.
- **Leaks on a hard kill.** In the chart the sidecar dies with the Pod, so nothing leaks. On a shared server a killed run leaves a `kenshoo_verify_*` role and database behind.
- **`PUBLIC` can still connect to other databases** on the server and read catalogs. The role owns only its own database.
- **Enforcement depends on the CNI.** k3s enforced the policy in the local cluster, shown by a probe before and after. A CNI that ignores NetworkPolicy ignores it silently.
- **No hostnames.** On OCI the object store is an HTTPS hostname, so the policy needs `ipBlock` CIDRs, and those ranges change.
- **DNS stays open.** Allowing CoreDNS leaves a low-bandwidth channel (queries leaving through the cluster resolver) that this policy does not close.
- **The chart reaches the cluster on merge.** The Application tracks `main`, so a chart change deploys on the next sync. The platform values pull request (#20) was merged first, so Argo CD could render the new required value. The role takes effect only when an image containing it is released (v0.1.1); the policy took effect when the chart merged.

## 6. Follow-up decisions

1. A per-check `statement_timeout`, so a hostile or accidental heavy query cannot run until the job deadline.
2. A sweep of stale `kenshoo_verify_*` roles and databases for shared servers.
3. An opt-in setting to restore as a more privileged role, decided only when a real dump needs it.
4. Egress control for OCI: `ipBlock` maintenance, or Cilium FQDN policies if the CNI changes.
5. Classify "kenshoo cannot restore this" separately from "the backup is bad" without exposing raw `pg_restore` output. *Done in kenshoo v0.2.0, see [ADR-0007](0007-report-contract-and-results-store.md).*
6. Test and document a non-superuser admin role on several PostgreSQL versions.
7. Alert when a Job fails (kube-state-metrics), so a blocked or failing run is noticed.

## 7. Review notes

*(To be filled in after review: questions raised, changes made, final status.)*
