# Disaster Recovery

This document describes how to recover the homelab from a variety of failure
scenarios, how the Terraform + helmfile bootstrap flows work together, and how
to validate that your backups are actually restorable.

---

## Table of Contents

- [Recovery Scenarios](#recovery-scenarios)
  - [Full Cluster Loss (from scratch)](#full-cluster-loss-from-scratch)
  - [Node Rebuild (same Proxmox host, VM lost)](#node-rebuild-same-proxmox-host-vm-lost)
  - [PVC Data Loss (app data corrupted or deleted)](#pvc-data-loss-app-data-corrupted-or-deleted)
- [Understanding the Bootstrap Flow](#understanding-the-bootstrap-flow)
  - [Terraform Layer](#terraform-layer)
  - [Helmfile (CRD + Flux bootstrap) Layer](#helmfile-crd--flux-bootstrap-layer)
  - [Flux GitOps Layer](#flux-gitops-layer)
- [Backups](#backups)
- [Backup Validation & Restore Testing](#backup-validation--restore-testing)
  - [Manual Restore Test Procedure](#manual-restore-test-procedure)
  - [Automated Validation](#automated-validation)
- [Critical Secrets & Their Locations](#critical-secrets--their-locations)

---

## Recovery Scenarios

### Full Cluster Loss (from scratch)

A complete loss means the Proxmox VM is gone, the k3s control-plane data is
gone, and all PVC contents need to be restored from the Restic repositories
on the NAS's restic rest-server. This is the most invasive recovery path.

#### Prerequisites

On your workstation (or any machine with network access to Proxmox and the
cluster):

- The checked-out [homeops](https://github.com/Jaeensson/homeops) repository
  at the commit you want to restore
- All tools listed in the [README](./README.md#required-local-software):
  `terraform`, `just`, `kubectl`, `helmfile`, `yq`, `flux`, `direnv`
- `.envrc.local` with the following secrets populated (see README):
  - `GITHUB_APP_PRIVATE_KEY` / `GITHUB_APP_ID`, `GITHUB_APP_INSTALLATION_ID`
  - `INFISICAL_UNIVERSAL_AUTH_CLIENT_ID`,
    `INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET` — External Secrets uses these
    to pull secrets from Infisical
  - `INFISICAL_PROJECT_ID`, `INFISICAL_API_URL`
  - `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` — the Cloudflare R2 token
    for Terraform's S3 backend, loaded from Infisical `/_project` by `.envrc`
- The Proxmox inputs in Infisical `/_project`, loaded by `.envrc` (Terraform
  reads `TF_VAR_*` environment variables as its input variables):
  - `TF_VAR_proxmox_endpoint` — the API URL, e.g. `https://<host>:8006/`
  - `TF_VAR_proxmox_token` — an API token (`user@realm!tokenid=uuid`) with
    sufficient privileges to create VMs
  - `TF_VAR_proxmox_node` — the Proxmox node name
- An SSH key in your agent that Proxmox's `root` accepts (the provider uses SSH
  for some operations)
- SSH key that matches the public key in the Terraform cloud-init user-data
  (the agent-forwarded key or the one pointed at by `~/.ssh/id_ed25519`)

> **Note**: The restic rest-server (192.168.1.113:8000), the NFS NAS
> (nas.local) and the Cloudflare R2 bucket holding Terraform state are
> external infrastructure. If those are also lost you need to restore
> them from their own backups before proceeding (see
> [Backup target](#backup-target-restic-rest-server)).

#### Step-by-step recovery

1. **Source environment variables**

   ```bash
   cd ~/homeops
   direnv allow
   ```

   Verify that `KUBECONFIG`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`,
   the three `TF_VAR_proxmox_*` variables and the Infisical variables are all
   set.

2. **Provision + bootstrap — `just deploy`**

   ```bash
   just terraform init          # only needed if providers aren't cached yet
   just deploy
   ```

   `just deploy` chains two phases together (defined in the root
   [justfile](./.justfile)):

   1. **Provision the VM and k3s** (`terraform apply`):
      - Creates the Proxmox VM from the Ubuntu cloud image
      - Cloud-init installs and starts k3s
      - Waits for k3s to become healthy
      - Fetches `./kubeconfig.yaml`

   2. **Bootstrap the cluster** (`bootstrap::default` — a four-step
      sequence):
      - `just bootstrap namespaces` — creates all app namespaces
      - `just bootstrap secrets` — injects Infisical and Flux credentials
      - `just bootstrap crds` — installs CRDs (cert-manager,
        external-secrets, envoy-gateway, metallb, volsync, etc.) via
        helmfile
      - `just bootstrap apps` — installs Flux operator + Flux instance
        via helmfile

   You can watch Flux reconcile:

   ```bash
   kubectl get kustomizations -A -w
   ```

   Flux will install every app defined in `kubernetes/apps/`. This includes
   cert-manager, external-secrets, ingress gateways, and all your
   workloads. Because PVCs reference VolSync `ReplicationDestination`
   objects via `dataSourceRef`, the pods will likely remain **pending**
   until PVC data is restored — this is expected.

3. **PVC data restores automatically from VolSync/Restic**

   The VolSync component template
([`kubernetes/components/volsync/`](./kubernetes/components/volsync/))
   is designed to restore data automatically on first reconciliation:

   - The `ReplicationDestination` is created with
     `spec.trigger.manual: restore-once`, which tells VolSync to restore
     the latest Restic snapshot immediately.
   - The restore runs into a temporary PVC, which VolSync snapshots
     (`copyMethod: Snapshot`). The temporary PVC is kept
     (`cleanupTempPVC: false`) because the Longhorn snapshot lives inside it.
   - The `PersistentVolumeClaim` references the `ReplicationDestination`
     via `dataSourceRef` (VolSync's volume populator), so it stays
     `Pending` until that snapshot exists and is then created from it. The
     app can therefore never start on an empty volume. An app with no
     backup yet gets an empty volume.
   - The PVC carries `kustomize.toolkit.fluxcd.io/ssa: IfNotPresent`: Flux
     creates it once and never updates it afterwards (`dataSourceRef` is
     immutable). Resizing an existing PVC is a manual `kubectl patch`.

   Once External Secrets has created the `*-volsync-restic` secret (the
   Restic repo credentials pulled from Infisical), Flux will reconcile
   the VolSync resources, and the restore begins without any manual
   intervention.

   You can watch the restore progress:

   ```bash
   kubectl get replicationdestination -A -w
   ```

   After a `ReplicationDestination` shows a `latestImage` in its status,
   the associated PVC will be populated and the pod will bind and start.

   > **Tip**: Apps with `dependsOn` in their Flux Kustomization (e.g.
   > `vaultwarden` depends on `vaultwarden-database`) may remain unhealthy
   > until their database PVC is restored first. Check the dependency
   > chain in each app's `ks.yaml`.

   > **Note**: The `manual: restore-once` trigger is consumed after the
   > first restore completes. To restore again later, see
   > [PVC Data Loss](#pvc-data-loss-app-data-corrupted-or-deleted).

4. **Verify application health**

   ```bash
   just kube status
   kubectl get pods -A
   ```

   Check that:
   - All `Kustomization` resources report `Ready: True`
   - All pods are `Running` or `Completed`
   - External secrets are synced (`kubectl get es -A`)
   - Certificates are issued (`kubectl get certificates -A`)

5. **Verify VolSync backup schedule resumed**

   ```bash
   kubectl get replicationsource -A
   ```

   Each `ReplicationSource` should show a next-sync time. Each app's daily
   backup runs at its own `VOLSYNC_SCHEDULE` (set in its `ks.yaml`).

---

### Node Rebuild (same Proxmox host, VM lost)

If the VM is corrupted or the disk is lost but the Proxmox host and external
storage (rest-server, S3, NFS NAS) are intact:

1. Destroy the old VM in Proxmox (or use `just terraform destroy` if the
   state is still accessible).
2. Follow the steps from [Full Cluster Loss](#full-cluster-loss-from-scratch).
   This is now a single `just deploy` to recreate the VM, bootstrap the
   cluster, and automatically restore PVC data from Restic snapshots.

Since the Restic repositories on the rest-server still have all snapshots,
PVC data will be restored from the existing backups. The Terraform state is
stored in Cloudflare R2, so it survives the VM loss (and the NAS).

---

### PVC Data Loss (app data corrupted or deleted)

If a single application loses its data but the cluster is otherwise healthy:

1. Suspend the app's Flux Kustomization, so Flux does not revert the
   restore trigger or recreate the PVC too early:

   ```bash
   flux suspend kustomization -n <namespace> <app>
   ```

2. Scale the affected deployment/statefulset to 0 replicas (to release the
   PVC).
3. Trigger a fresh restore into a new snapshot and wait for it to finish
   (`.status.lastManualSync` equals the new value):

   ```bash
   kubectl patch replicationdestination -n <namespace> <app>-dst --type merge \
     -p "{\"spec\":{\"trigger\":{\"manual\":\"restore-$(date +%s)\"}}}"
   kubectl get replicationdestination -n <namespace> <app>-dst -w
   ```

4. Delete the PVC:

   ```bash
   kubectl delete pvc -n <namespace> <app>
   ```

5. Resume the Kustomization. Flux recreates the PVC, which is populated from
   the snapshot the restore just made, and puts the trigger back to
   `restore-once` (which runs one more, harmless, restore):

   ```bash
   flux resume kustomization -n <namespace> <app>
   ```

6. Scale the deployment back up (or `flux reconcile helmrelease`).

You can also use `kubectl cp` or a debug pod to inspect the Restic
repository directly if you only need a single file.

---

## Understanding the Bootstrap Flow

The bootstrap process has three distinct layers that work together to turn a
bare Proxmox VM into a fully running GitOps cluster.

### Terraform Layer

**Entry point**: `just terraform apply`

```
terraform/
├── main.tf              # Calls the k3s_node module
├── providers.tf         # Proxmox provider + S3 backend config
├── variables.tf         # Proxmox endpoint, token, node name
└── modules/k3s_node/
    ├── proxmox.tf       # VM resources, cloud-init user-data, kubeconfig fetch
    ├── providers.tf     # Module-level providers
    ├── variables.tf     # VM specs (CPU, RAM, disk, IP, network)
    └── user-data.yaml.tftpl  # Cloud-init that installs k3s
```

What happens:

1. Terraform downloads the Ubuntu cloud image to Proxmox's storage.
2. It creates a VM with the specified CPU, RAM, and two disks (system +
   storage).
3. Cloud-inits configures networking, mounts the second disk at
   `/var/lib/rancher/k3s/storage`, and installs k3s with:
   - `--tls-san <ip>` for API access via the VM IP
   - `--disable=traefik --disable=servicelb` (ingress and LB are handled by
     Envoy Gateway and MetalLB respectively)
4. After the VM boots, a null_resource waits for k3s to become active, then
   fetches `kubeconfig.yaml` via SSH and writes it to the project root.

**State**: Stored in the Cloudflare R2 bucket `homeops-terraform` (EU
jurisdiction), key `terraform-provision.tfstate`, so every machine shares one
state. The state cannot live in the cluster: this configuration creates the
cluster's VM. `use_lockfile = true` makes Terraform hold a
`terraform-provision.tfstate.tflock` object while it writes, so two machines
can't apply at once; if a crashed run leaves the lock behind, clear it with
`terraform -chdir=terraform force-unlock <ID>`. The backend configuration is
hard-coded in `providers.tf`; credentials are the R2 token in
`AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY`. If R2 is unreachable, Terraform
cannot plan or apply. `terraform state pull > backup.tfstate` makes a local
copy (it contains secrets: keep it out of Git).

### Helmfile (CRD + Flux bootstrap) Layer

**Entry point**: `just bootstrap` (or `crds` then `apps`)

```
kubernetes/bootstrap/
├── helmfile.crds.yaml    # CRD-only chart releases
├── helmfile.apps.yaml    # Flux operator + Flux instance releases
├── values.yaml.gotmpl    # Values template for Flux instance HelmRelease
└── secrets.yaml.tpl      # Bootstrap secrets (envsubst template)
```

This layer is split into two phases because CRDs must exist in the cluster
_before_ GitOps reconciles resources that use them.

#### Phase 1 — CRDs (`just bootstrap crds`)

Helmfile renders `helmfile.crds.yaml`, then `yq` filters the output to
extract only `CustomResourceDefinition` objects and applies them with
`--server-side --field-manager bootstrap`.

Charts installed (CRDs only, no actual controllers yet):

| Chart | CRDs |
|---|---|
| cert-manager | Certificate, Issuer, ClusterIssuer |
| external-secrets | ExternalSecret, SecretStore, ClusterSecretStore |
| envoy-gateway | GatewayClass, Gateway, HTTPRoute, etc. |
| metallb | IPAddressPool, L2Advertisement |
| snapshot-controller | VolumeSnapshot, VolumeSnapshotClass, etc. |
| volsync | ReplicationSource, ReplicationDestination |
| grafana-operator | Grafana, GrafanaDashboard, etc. |

#### Phase 2 — Flux bootstrap (`just bootstrap apps`)

Helmfile syncs two releases in order:

1. **flux-operator** — Installs the Flux operator (manages Flux
   installations declaratively via `FluxInstance` CRDs).
2. **flux-instance** — Creates a `FluxInstance` resource that configures
   Flux to sync from the GitHub repository.

The `values.yaml.gotmpl` reads each app's `helmrelease.yaml` from disk and
uses it to dynamically template the Flux instance configuration.

### Flux GitOps Layer

**Entry point**: Flux syncs `kubernetes/flux/ks.yaml`

```
kubernetes/flux/ks.yaml  # Root Kustomization
  └── kubernetes/apps/   # All application namespaces
       ├── <namespace>/
       │   ├── kustomization.yaml
       │   ├── namespace.yaml
       │   ├── <app>/
       │   │   └── ks.yaml        # App-level Flux Kustomization
       │   │       └── app/
       │   │           ├── kustomization.yaml
       │   │           ├── ocirepository.yaml
       │   │           ├── helmrelease.yaml
       │   │           ├── httproute.yaml     (optional)
       │   │           └── externalsecret.yaml (optional)
       │   └── ...
       └── ...
```

The root Kustomization (`kubernetes/flux/ks.yaml`) points at
`./kubernetes/apps` and has a **patch** that injects standard Helm release
defaults (CRD handling, retry strategies) into every child Kustomization.

Each app `ks.yaml` references a local path and may declare `dependsOn` to
control ordering. Flux automatically builds and applies each Kustomization
according to its dependency graph.

**Key point**: Once Flux is bootstrapped, the bootstrap layer is no longer
needed for day-to-day operations — Flux handles all reconciliation. The
bootstrap layer only runs again on full recovery or if you need to wipe and
re-bootstrap the cluster.

---

## Backups

Two complementary backup mechanisms protect application data:

| Layer | Tool | What it backs up | Recovery granularity |
|---|---|---|---|
| PVC-level | VolSync + Restic | Whole persistent volumes (files + databases on disk) | Latest snapshot; whole PVC at a time |
| Database-level | [dbackup](https://github.com/skyfay/dbackup) | Logical dumps of PostgreSQL databases | Point-in-time; individual databases |

### VolSync (PVC snapshots)

All application PVC data is backed up to a
[restic rest-server](https://github.com/restic/rest-server) on the NAS
using [VolSync](https://volsync.readthedocs.io/) with the Restic mover.

#### Architecture

```
┌──────────────────────────────────────────────────────┐
│  Kubernetes Cluster                                  │
│                                                      │
│  ┌─────────────────────┐     ┌────────────────────┐  │
│  │ ReplicationSource   │────▶│ Secret (Restic     │  │
│  │ (daily cron)        │     │  repo credentials) │  │
│  └──────────┬──────────┘     └────────────────────┘  │
│             │                         ▲              │
│             │ restic backup           │              │
│             ▼                         │              │
│  ┌─────────────────────┐     ┌────────┴───────┐      │
│  │ ReplicationDest.    │     │ ExternalSecret │      │
│  │ (manual restore)    │     │ (Infisical)    │      │
│  └─────────────────────┘     └────────────────┘      │
└──────────────────────┬───────────────────────────────┘
                       │
                       ▼
              ┌─────────────────────┐
              │  restic rest-server │
              │  192.168.1.113:8000 │
              │  /volsync/<app>     │
              └─────────────────────┘
```

Each app that includes the `volsync` component gets a daily Restic snapshot
of its PVC. The backup schedule and retention are defined in
[kubernetes/components/volsync/replicationsource.yaml](./kubernetes/components/volsync/replicationsource.yaml):

- Schedule: `VOLSYNC_SCHEDULE` per app (daily, spread over 00:00–04:00)
- Retention: 7 daily, 4 weekly, 3 monthly
- Prune interval: 7 days

#### Backup target (restic rest-server)

The repositories live on a [restic rest-server](https://github.com/restic/rest-server)
container on the Synology NAS (DS220j, `ssh nas`, 192.168.1.113). It
replaced the RustFS S3 server on port 9000, which silently dropped and
corrupted objects (December 2026). RustFS was removed from the NAS on
2026-12-21, together with its data (the old VolSync repositories, older
dbackup dumps and the pre-R2 Terraform state), so no backup history from
before that date exists. rest-server stores each repository as plain files under
`/volume1/docker/rest-server/data/volsync/<app>`. The volume is ext4, so
there are no NAS snapshots: back that directory up separately (e.g. Hyper
Backup to a USB disk or the cloud).

`/volume1/docker/rest-server/compose.yaml` on the NAS:

```yaml
services:
  rest-server:
    image: restic/rest-server:0.15.0
    container_name: rest-server
    # Run as the NAS user rasmus (1026:100) so the repositories and .htpasswd
    # can be managed without root.
    user: "1026:100"
    read_only: true
    security_opt:
      - "no-new-privileges:true"
    ports:
      - "8000:8000"
    environment:
      # --private-repos: user "volsync" may only use /volsync/...
      OPTIONS: "--private-repos --prometheus --prometheus-no-auth"
    volumes:
      - ./data:/data
    mem_limit: 256m
    restart: unless-stopped
```

Start or update it (Docker on the NAS needs root):

```bash
ssh -t nas 'cd /volume1/docker/rest-server && sudo /usr/local/bin/docker compose up -d'
```

The `volsync` user is in `data/.htpasswd` (bcrypt) and its password in
`/volume1/docker/rest-server/volsync.password` (mode 600). To rotate it,
write a new `.htpasswd` with `htpasswd -niB volsync` and update Infisical.

| Infisical key | Value |
|---|---|
| `/volsync/RESTIC_REST_REPOSITORY` | `rest:http://192.168.1.113:8000/volsync` |
| `/volsync/RESTIC_REST_USERNAME` | `volsync` |
| `/volsync/RESTIC_REST_PASSWORD` | contents of `volsync.password` on the NAS |
| `/volsync/RESTIC_PASSWORD` | restic encryption password (unchanged) |

Append-only mode (`--append-only`) is not used: VolSync's retention and
prune need to delete snapshots.

#### Pausing backups

Set `VOLSYNC_PAUSED: "true"` in an app's `ks.yaml` `postBuild.substitute`
to stop its ReplicationSource. Do this whenever the backup target is broken:
a failing mover Job retries 8 times and is then recreated straight away,
regardless of the schedule, so a broken target otherwise gets hit every
15–20 minutes by every app.

#### Databases

By default the mover backs up the live volume (`copyMethod: Direct`). The
database volumes (immich-database, vaultwarden-database,
home-assistant-database) set `VOLSYNC_COPYMETHOD: Snapshot` instead: VolSync
takes a Longhorn snapshot, clones it, and restic reads the clone. That makes
each backup a point-in-time, crash-consistent copy that the database can
recover from, instead of files that changed while being read.

This needs the `longhorn` VolumeSnapshotClass to use `parameters.type: snap`
(an in-cluster Longhorn snapshot). The default type, `backup`, uploads to a
Longhorn backup target, which this cluster does not have, so those snapshots
never become ready. The restore path relies on the same class.

The mover sets `fsGroup` with `fsGroupChangePolicy: OnRootMismatch`. kubelet
then skips the volume only if its root is group-owned by the mover's fsGroup
with group `rwx` and setgid (e.g. `2770`). Otherwise it chmods the whole volume.
immich-database's root must therefore be `2770` (PGDATA `19/` stays `700`),
or the walk leaves PGDATA at `2770` and Postgres refuses to start.

#### Alerts

The VolSync chart's ServiceMonitor is scraped by Prometheus, and
[`volsync/alerts/prometheusrule.yaml`](./kubernetes/apps/volsync-system/volsync/alerts/prometheusrule.yaml)
alerts when a source is out of sync, a mover has failed pods, a mover has
been running for more than 3 hours, or the controller is down.

### dbackup (logical database dumps)

[dbackup](https://github.com/skyfay/dbackup) is a web UI that manages
scheduled logical backups of all PostgreSQL databases running inside the
cluster. It connects to each database over the network, performs `pg_dump`,
and stores the resulting dumps on its own PVC (`/data`), which in turn is
backed up daily by VolSync to the same rest-server used by all other
VolSync Restic repositories. This
gives two layers of protection for database contents:

1. **dbackup's own export schedule** — logical `pg_dump` files on its PVC
2. **VolSync** — Restic snapshots of the entire dbackup PVC on the NAS

The set of databases and their connection details are configured through
[dbackup's web UI](https://dbackup.egenintres.se), not in Git. This
configuration lives inside the dbackup PVC, so on a full cluster restore the
UI will reflect the last-backed-up configuration once the dbackup PVC is
restored via VolSync.

#### Restoring a single database via dbackup

If you only need to restore one database (rather than a whole PVC), use the
dbackup web UI or its [`/api/restore` endpoint](https://github.com/skyfay/dbackup)
to trigger a restore from a specific dump file.

### Backed-up apps (VolSync)

| App | PVC Capacity | RunAsUser |
|---|---|---|
| vaultwarden | 5Gi | 1000 |
| vaultwarden-database | 10Gi | 999 |
| seerr | 5Gi | 1000 |
| prowlarr | 5Gi | 1000 |
| jellyfin | *varies* | 1000 |
| sabnzbd | *varies* | 1000 |
| immich-database | 10Gi | 999 |
| radarr | *varies* | 1000 |
| chaptarr | 5Gi | 1000 |
| audiobookshelf | 10Gi | 1000 |
| sonarr | *varies* | 1000 |
| dbackup | 5Gi | 1001 |
| home-assistant-database | *varies* | 999 |
| mealie | *varies* | 1000 |
| authentik | *varies* | 1000 |

### What is **not** backed up by VolSync

- **Media and downloads** (NFS volumes from the NAS at nas.local).
  These are `PersistentVolume` resources backed by NFS shares on the
  Synology NAS. They have their own backup strategy outside of this repo.
- **The backup target itself** — the rest-server data (all Restic
  repositories). Ensure the NAS volume holding it is backed up
  independently. Terraform state is in Cloudflare R2, off the NAS.
- **Flux / Kubernetes state** — etcd snapshots could be added, but the
  current strategy is to treat the cluster as ephemeral and rely on the
  Git repository as the source of truth for all Kubernetes resources.

---

## Backup Validation & Restore Testing

> Restore testing is the only way to know your backups actually work. A
> snapshot that cannot be restored is not a backup — it's a false sense of
> security.

### Manual Restore Test Procedure

This procedure validates that a single app's Restic snapshot can be
restored to a new PVC without affecting the running application.

```bash
# 1. Create a test namespace
kubectl create namespace restore-test

# 2. Copy the VolSync ExternalSecret and ReplicationDestination for the app
#    into the test namespace (adjust APP and values as needed)
cat <<'EOF' | kubectl apply -f -
apiVersion: volsync.backube/v1alpha1
kind: ReplicationDestination
metadata:
  name: test-<app>-dst
  namespace: restore-test
spec:
  trigger:
    manual: restore-once
  restic:
    repository: <app>-volsync-restic
    destinationPVC: test-<app>
    cleanupCachePVC: true
    cleanupTempPVC: true
    copyMethod: Direct
    accessModes:
      - ReadWriteOnce
    capacity: <VOLSYNC_CAPACITY>
    moverSecurityContext:
      runAsUser: <VOLSYNC_RUNASUSER>
EOF

# 3. Copy the ExternalSecret for the Restic repo into the test namespace
#    (or create a static Secret with the same keys if you have the values)
#    See kubernetes/components/volsync/externalsecret.yaml

# 4. Wait for the restore to complete
kubectl get replicationdestination -n restore-test test-<app>-dst -w

# 5. Create a pod to inspect the restored data
kubectl run -n restore-test inspect --image=ubuntu --rm -it --restart=Never \
  -- bash -c "apt update && apt install -y tree && ls -la /data && tree /data"
#    (mount the PVC at /data by adding a volume to the pod spec, or use
#     a debug sidecar)

# 6. Clean up
kubectl delete namespace restore-test
```

### Automated Validation

Consider adding a Woodpecker pipeline step that periodically runs a restore
test for a subset of apps:

- Provision a temporary PVC from the latest Restic snapshot
- Verify that key files or database dumps exist inside the restored volume
- Report success/failure
- Tear down the test resources

A simple script for this could live in `.woodpecker/validate-restores.yml`.

### Checking snapshot health via CLI

You can also list and verify Restic snapshots directly from a one-shot pod:

```bash
kubectl run -n default restic-check --image=restic/restic --rm -it --restart=Never \
  --env=RESTIC_REPOSITORY="rest:http://192.168.1.113:8000/volsync/<app>" \
  --env=RESTIC_PASSWORD="<password>" \
  --env=RESTIC_REST_USERNAME="volsync" \
  --env=RESTIC_REST_PASSWORD="<rest-server password>" \
  -- snapshots
```

Replace `<app>` and the passwords with the actual values
from Infisical.

---

## Critical Secrets & Their Locations

| Secret | Where it's stored | Used by |
|---|---|---|
| Proxmox endpoint, API token and node (`TF_VAR_proxmox_*`) | Infisical `/_project`, loaded by `.envrc` | Terraform |
| Infisical credentials | `.envrc.local` → bootstrap Secret `infisical-credentials` → ExternalSecrets | All apps |
| Flux GitHub app key | `.envrc.local` → bootstrap Secret `flux-system` | Flux authentication |
| R2 access keys (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`) | Infisical `/_project`, loaded by `.envrc` | Terraform backend (Cloudflare R2) |
| rest-server URL and credentials | Infisical `/volsync/RESTIC_REST_*` | VolSync Restic repos |
| Restic repo password | Infisical `/volsync/RESTIC_PASSWORD` | VolSync |
| Application secrets (DB passwords, API keys, etc.) | Infisical project `homelab` → ExternalSecrets | Individual apps |

> **Important**: The `.envrc.local` file is the bootstrap seed for all
> secrets. If it is lost, you cannot bootstrap a new cluster without
> recreating its contents from the Infisical dashboard and the GitHub App
> settings page. Keep a secure offline copy of `.envrc.local` (e.g. in a
> password manager or offline vault).

---

## Summary of Key Commands

| Action | Command |
|---|---|
| Provision + bootstrap (full) | `just deploy` |
| Provision VM + k3s only | `just terraform apply` |
| Bootstrap cluster only (after VM is up) | `just bootstrap` |
| Bootstrap individual phases | `just bootstrap namespaces` / `secrets` / `crds` / `apps` |
| Check cluster status | `just kube status` |
| Re-trigger VolSync restore | See [PVC Data Loss](#pvc-data-loss-app-data-corrupted-or-deleted) |
| List Restic snapshots | One-shot pod with `restic snapshots` |
| Run pre-commit validation | `just test` |
