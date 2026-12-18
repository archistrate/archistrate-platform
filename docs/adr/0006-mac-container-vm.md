# 0006. Keep Docker Desktop as the Mac mini's container VM

* **Status:** Accepted
* **Date:** 2026-12-13
* **Roadmap step:** 0.6a

## Context
The remote kind cluster runs on an Apple Silicon Mac mini (M4 Pro, 14 cores, 64 GiB). On macOS, Docker always runs
in a Linux VM, so the kind nodes share that VM's kernel, not the Mac's. The candidates:

* **Docker Desktop:** the current VM. Every tier has run on it since 2026-11-15, and it is kind's primary macOS
  target. It is free for personal use and small businesses.
* **OrbStack:** faster startup and lower idle memory, but it needs a paid licence for commercial use and we have
  no kind history on it.
* **Colima (Lima):** free and scriptable, but its sysctls and sizing are set through its own provisioning, and it
  is untested here.

Measured on 2026-12-13 (Docker Desktop 29.0.1, VM kernel 6.12, containerd image store), with all 17 ApplicationSets
and a RAG agent running:

* **CPU:** 14 vCPUs, about 2 cores in use at steady state.
* **Memory:** a 32 GiB limit. Nodes use about 23 GiB in total, 9 GiB is available, and 30 MiB of the 1 GiB swap is
  used.
* **Disk:** 57 GiB used of a sparse 1 TB disk.
* **Kernel sysctls:** `vm.max_map_count=262144`, `fs.inotify.max_user_instances=8192` and
  `fs.inotify.max_user_watches=1048576`. All are at or above what kind and OpenSearch need.
* **Images:** every pulled image is arm64, and gVisor actors (systrap platform) run and checkpoint.

## Decision
* Keep **Docker Desktop**.
* Raise its memory limit from 32 to **40 GiB**. That leaves 24 GiB for macOS and gives the cluster room for the
  Phase 3+ tiers and the Phase 7 sandboxes. Keep 14 vCPUs and 1 GiB swap. Apply the change before the 0.6b rebuild
  (changing the limit restarts the VM and every kind node). **Applied 2026-12-13 (Step 0.6b):** `MemoryMiB: 40960`
  in `~/Library/Group Containers/group.com.docker/settings-store.json` (backup `*.pre-0.6b.bak`), then
  `docker desktop restart`. `docker info` reports 14 CPUs and 39.1 GiB.
* The host kernel prerequisites live in the VM. `kind/scripts/lib-host-prereqs.sh` checks them there through a
  privileged container and raises any that are too low. Raised values do not survive a VM restart, so a future
  minimum above Docker Desktop's defaults must also be persisted in the VM's own configuration.

## Consequences
* There is nothing new to install, and the existing bootstrap path stays proven.
* The Docker Desktop licence terms must be rechecked if Archistrate outgrows the small-business exemption. OrbStack
  and Colima stay drop-in alternatives because the kind scripts only need a Docker endpoint.
* Docker Desktop's resource settings are UI- or settings-file-driven, not scripted. Record them here when they
  change.

## References
* [kind/scripts/lib-host-prereqs.sh](../../kind/scripts/lib-host-prereqs.sh),
  [infrastructure/ADDING-A-PRODUCT.md](../../infrastructure/ADDING-A-PRODUCT.md) "Host kernel prerequisites (kind)".
* [Roadmap Step 0.6](../roadmap/PLAN.md) and [handoffs/0.6a.md](../roadmap/handoffs/0.6a.md).
