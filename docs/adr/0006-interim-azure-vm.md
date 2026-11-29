# ADR-0006: An interim Azure VM while Oracle Cloud has no capacity

- **Status:** Proposed
- **Date:** 2026-11-29
- **Author:** Ilyas
- **Reviewer:** *(pending)*
- **Implemented in:** nothing in this repository yet. The VM was created by hand, which is why the follow-ups in section 6 exist.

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

- One VM `kenshoo-k3s` in resource group `kenshoo-rg`, region Sweden Central (the nearer regions tried were not available to this subscription), size `Standard_B2als_v2` (2 vCPU, 4 GB), with a nightly auto-shutdown.
- The size is x86-64. The images are multi-arch (amd64 and arm64), so the same signed image runs on it.
- k3s is installed by hand. The Kubernetes API port is not exposed. The network security group has a single inbound rule, SSH, restricted to the owner's address.
- Nothing from this repository is deployed on it yet. The local k3d cluster stays the development cluster.
- It breaks "everything as code" knowingly. Section 6 says what ends the exception.

## 5. Consequences

- **Positive.** A real cloud node now, at a cost bounded by the student credit and the shutdown.
- **Not reproducible.** The VM exists only because someone made it by hand. If it is lost, it is rebuilt from memory, which is exactly what the platform tries to avoid.
- **The SSH rule's name is misleading.** It is called `default-allow-ssh` but its source is a single address. It must be updated when that address changes, and it must never be opened to the internet.
- **Different architecture.** OCI is ARM; this VM is x86-64. Multi-arch images reduce the risk, but a problem specific to ARM would not show up here.
- **Little memory.** 4 GB is tight for Argo CD, Kyverno and Prometheus together. The local cluster already runs a trimmed Prometheus, so expect the same.
- **It is off overnight.** The VM shuts down at night while the chart's default schedule is 03:17 UTC, so a scheduled kenshoo run there would be missed unless the schedule or the shutdown time changes.
- **Finite credit.** The student credit runs out; the VM must not be forgotten.

## 6. Exit criteria and follow-ups

1. Codify the VM (Terraform `azurerm` or a script in this repository) so it can be rebuilt.
2. Add `clusters/azure/`, bootstrap Argo CD on the VM and deploy the kenshoo Application with a schedule inside the VM's uptime.
3. Keep trying OCI. When the OCI instance exists, decide whether Azure stays as a second environment or is deleted.
4. Replace "SSH from one address" with a private access method.
5. Record, from the VM itself, the architecture (`uname -m`), the OS and the k3s version.

## 7. Review notes

*(To be filled in after review: questions raised, changes made, final status.)*
