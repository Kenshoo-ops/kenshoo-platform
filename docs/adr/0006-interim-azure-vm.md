# ADR-0006: An interim Azure VM while Oracle Cloud has no capacity

- **Status:** Proposed
- **Date:** 2026-11-29
- **Amended:** 2026-12-01 (real VM size, k3s, OS, architecture and shutdown facts recorded, then the first kenshoo run; status unchanged)
- **Author:** Ilyas
- **Reviewer:** *(pending)*
- **Implemented in:** partly: `clusters/azure/garage.yaml`. The VM itself was created by hand, which is why the follow-ups in section 6 exist.

## 1. Context

ADR-0002 plans the Oracle Cloud (OCI) infrastructure in two phases. The network is applied, but the compute instance (an Always Free ARM shape in `af-casablanca-1`) cannot be created: attempts, including rotating fault domains and trying smaller shapes, keep returning "Out of host capacity", and running the retry loop while using the console hit the tenancy's rate limit (HTTP 429).

Everything meanwhile runs on a local k3d cluster. That is enough to develop, but nothing runs in the cloud, so nothing shows the platform working off a laptop. An Azure for Students subscription is available.

## 2. Decision drivers

- A real remote cluster to deploy to, soon.
- A bounded cost.
- No weaker security posture: no public Kubernetes API and no public services.
- OCI stays the target. This must not become the permanent design by accident.
- Be honest about the principle "if it is not in git, it does not exist".

## 3. Options considered

| Option | Pros | Cons |
|---|---|---|
| **A. Keep retrying OCI** | Free, it is the plan | Outside our control: it may take days or never succeed |
| **B. Move the OCI account to pay-as-you-go** | May improve the odds of getting capacity | Moves the project from free to paid, with no guarantee |
| **C. A small Azure VM** | Available now, bounded cost, real cloud | A second provider, created outside git, a different CPU architecture |
| **D. Stay local only** | Nothing to manage | No cloud node at all |

## 4. Decision

**Option C, as an interim measure, with strict limits.**

- One VM `kenshoo-k3s` in resource group `kenshoo-rg`, region Sweden Central (the nearer regions tried were not available to this subscription), size `Standard_B2ls_v2` (Intel, 2 vCPU, 4 GiB), with a nightly auto-shutdown at 22:00 UTC. The first choice, `Standard_B2als_v2`, failed with `AllocationFailed` (no capacity in Sweden Central), so the VM was resized to `Standard_B2ls_v2`, which allocated. If that fails too, the fallback is `Standard_B2s_v2` (Intel, 8 GiB).
- The size is x86-64. The images are multi-arch (amd64 and arm64), so the same signed image runs on it.
- k3s is installed by hand (v1.35.10, node Ready; coredns, local-path-provisioner and metrics-server run, Traefik does not). The Kubernetes API port is not exposed. The network security group has a single inbound rule, SSH, restricted to the owner's address.
- Argo CD and Kyverno are not on it. Garage is deployed from `clusters/azure/garage.yaml` and the kenshoo chart (v0.1.1) from `helm template`, both applied by hand with `kubectl`. The local k3d cluster stays the development cluster.
- It breaks "everything as code" knowingly. Section 6 says what ends the exception.

## 5. Consequences

- **Positive.** A real cloud node now, at a cost bounded by the student credit and the shutdown.
- **Proven on it (2026-12-01).** A manual Job from the chart returned exit 0 (verified) against a fresh demo dump, with at least 2805 MiB available throughout, and a deliberately truncated dump returned exit 5. Not proven: Argo CD or Kyverno on the VM, and a dump larger than 8.6 KB.
- **Not reproducible.** The VM exists only because someone made it by hand. If it is lost, it is rebuilt from memory, which is exactly what the platform tries to avoid.
- **The SSH rule's name is misleading.** It is called `default-allow-ssh` but its source is a single address. It must be updated when that address changes, and it must never be opened to the internet.
- **Different architecture.** OCI is ARM; this VM is x86-64. Multi-arch images reduce the risk, but a problem specific to ARM would not show up here.
- **Little memory.** 4 GB is tight for Argo CD, Kyverno and Prometheus together. The local cluster already runs a trimmed Prometheus, so expect the same. Measured on the VM with k3s alone: 895 MiB used and 2.9 GiB available. Swap is configured but unused, and it is a slow safety net, not extra room. The local stack used about 2 GiB, so the full stack could fit but tightly: install one piece at a time, run `free -h` after each, and treat Prometheus as optional and last.
- **It is off overnight.** The VM shuts down at night while the chart's default schedule is 03:17 UTC, so a scheduled kenshoo run there would be missed unless the schedule or the shutdown time changes.
- **Shutdown deallocates.** Auto-shutdown (22:00 UTC, no warning notification) releases the capacity, so a later start can fail with `AllocationFailed` again, as `Standard_B2als_v2` did. The fallback is to resize and start again. Stop the VM with `az vm deallocate`: stopping from inside the OS keeps compute billing.
- **Finite credit.** The student credit runs out; the VM must not be forgotten.

## 6. Exit criteria and follow-ups

1. Codify the VM (Terraform `azurerm` or a script in this repository) so it can be rebuilt.
2. Add `clusters/azure/` (started: `garage.yaml`), bootstrap Argo CD on the VM and deploy the kenshoo Application with a schedule inside the VM's uptime.
3. Keep trying OCI. When the OCI instance exists, decide whether Azure stays as a second environment or is deleted.
4. Replace "SSH from one address" with a private access method.
5. Record, from the VM itself, the architecture (`uname -m`), the OS and the k3s version. Done on 2026-12-01, from the VM itself: `x86_64`, Ubuntu 24.04.5 LTS, k3s v1.35.10.

## 7. Review notes

*(To be filled in after review: questions raised, changes made, final status.)*
