# AO on Podman

Run the Red Hat Automation Orchestrator (AO) control plane on any RHEL 10 host
with rootless Podman and Quadlet units — no Kubernetes or OpenShift required.
This is an **unsupported lab**, in the same spirit as the containerized AAP
installer: one Ansible playbook, repeatable, idempotent.

The AO container images are the same ones the operator deploys on OpenShift,
pinned by digest. Nothing is rebuilt or modified for Podman.

> This is **not** the supported product path. AO remains supported only through
> its operator on OpenShift (and the planned non-OpenShift Kubernetes feature).
> See the AO-on-RHEL RFE for the supported request.

## Supported environment (this lab)

| Component | Scope |
| --- | --- |
| OS | RHEL 10 (x86_64). RHEL 9 *should* work but is untested here |
| Podman | >= 5.4, rootless, systemd user units (Quadlet) |
| SELinux | enforcing (the playbook verifies this) |
| Host | 4 vCPU / 16 GB minimum (8 vCPU / 32 GB recommended), >= 60 GB disk |
| Layout | single host; PostgreSQL runs as a container on the same host |
| Out of scope | multi-node, external PostgreSQL, upgrades/backup/restore, execution plane |

## Prerequisites — supplied by you, whatever your environment

1. A RHEL 10 host with SSH access and a sudo-capable user (the playbook
   expects `ansible` with passwordless sudo; see `examples/cloud-init/`).
2. DNS or an IP for the AO UI/API (`ao_hostname`). It must resolve from where
   you will browse.
3. Ports: 22 (SSH) and 443 (AO UI/API) reachable from your admin machine.
   Nothing else needs to be exposed — all inter-component traffic stays on
   the host.
4. Outbound HTTPS to `registry.redhat.io` (or a mirror/disconnected bundle)
   plus credentials. `pull-secret.txt` from cloud.redhat.com works — pass its
   path as `ao_pull_secret`.
5. Ansible >= 2.15 on the control machine (your laptop is fine), plus the
   `ansible.posix` collection: `ansible-galaxy collection install -r ansible/requirements.yml`.

Everything AO-specific lives in `ansible/`. The `examples/` directory contains
environment-specific helpers (currently a GCP provisioning script) that are
**not** part of, or required by, the installer.

## Quick start

```bash
cp ansible/inventory.ini.example ansible/inventory.ini
cp ansible/group_vars/all.yml.example ansible/group_vars/all.yml
ansible-galaxy collection install -r ansible/requirements.yml
$EDITOR ansible/inventory.ini ansible/group_vars/all.yml   # set ansible_host, ao_hostname, ao_pull_secret
ansible-playbook -i ansible/inventory.ini ansible/install.yml
```

After the run, the playbook prints the UI URL (`https://<ao_hostname>`), the
initial admin password location on the host, and a CA cert to trust.

### TLS

`ao_tls_mode: installer` (default) issues a private CA and a cert for
`ao_hostname` on the host. Trust it by copying `~/ao/pki/ca.crt` from the host
onto your machine and installing it in your browser/OS trust store — or use
`curl --cacert`. `ao_tls_mode: provided` uses your own cert/key instead.

### Pod layout

By default everything (PG, Redis, Temporal, backend, workers, UI) runs in a
single Podman **pod** (`ao.pod`) so the components share localhost. The three
components that historically all bound `:9090` are separated via config we
control: Temporal's metrics listen address is rendered into `server-config.yaml`
(`9091`), and the app workers' metrics port honors `APP_METRICS_WORKER_PORT`
(`9092`/`9093` — verified in the backend image). Set `ao_pod_enabled: false`
for a fallback layout on an `ao` podman network with `*.ao.svc` aliases;
everything else stays identical.

## What the playbook does (operator reconcile order)

1. Preflight (fails before any change): OS, Podman >= 5.4, CPUs/memory,
   subuid/subgid, port 443 free, SELinux enforcing, SSH connectivity.
2. Host prep: `podman`, linger for the service user, directories under `~/ao/`,
   and `net.ipv4.ip_unprivileged_port_start=80` so rootless pasta can publish
   443 (the only host network setting we change).
3. Internal PKI: CA + per-service certs (`backend.ao.svc`, `worker.ao.svc`,
   `background-worker.ao.svc`, `temporal.ao.svc`, public cert for `ao_hostname`).
4. Secrets (podman secrets, never in unit files or argv): JWT primary/backup
   keys, secret-encryption-key, Redis password, DB passwords, initial admin
   password (generated; printed at the end).
5. PostgreSQL 15 container; creates `temporal` and `temporal_visibility`
   databases owned by the app role and installs `pgcrypto`.
6. Temporal schema setup/upgrade (`temporal-sql-tool`).
7. Temporal server starts; namespace `default` registered (mTLS).
8. Backend DB migration (`alembic upgrade head`) + `run-seed`; builtin
   workflows seeded (`run-seed --only builtin_workflows --strict`).
9. Redis, Temporal, backend, worker, background-worker, UI start via Quadlets.
10. Verify: nginx `/health`, authenticated API path through the proxy, and
    readiness of every systemd unit.

Re-running with unchanged inputs changes nothing and restarts nothing.

## Implementation notes (learned at converge time)

- Podman images are all rhel9 builds; they run fine on RHEL 10.
- `secret-encryption-key` must be **exactly 64 hex chars** (32 bytes) — the
  backend rejects anything else at startup.
- JWT keys must be **EC P-256** (`openssl ecparam -name prime256v1 -genkey`);
  the backend requires ES256. RSA keys pass file checks and fail at first login.
- Secret files must not carry trailing newlines — podman secrets preserve
  them, and `%0A` leaks into DB URLs.
- Quadlet `Entrypoint=` must be a **single path** (a wrapper script with a
  shebang). Multiple words shift everything right by one argument.
- In pod mode, `AddHost=` is only legal on the `.pod` unit (it owns the shared
  hosts file); `.container` files in the pod must not declare it.
- Temporal's metrics listener is moved off 9090 via `server-config.yaml`;
  workers honor `APP_METRICS_WORKER_PORT` (default 9090) — all three are set to
  9091/9092/9093 to coexist in one pod.
- Publish 443 rootless requires `net.ipv4.ip_unprivileged_port_start=80`
  (set by the playbook); the UI listens on 8443 inside the pod and the pod
  publishes 443→8443.
- The builtin-workflow seed one-shot needs `APP_S2S_TLS_*` env and TLS secret
  mounts — Temporal's frontend requires mTLS.
- rhel9 postgres first-run initdb overwrites nothing; the `pgcrypto` extension
  must be created by the **application role** (it runs COMMENT ON EXTENSION).

## Examples

`examples/gcp/provision-ao-vm.sh` — reference script used to build the
lab's RHEL 10 VM in GCP (`tmm-instruqt-11-26-2021`). It is an **example** for
that one lab; the installer itself works against any reachable RHEL 10 host.
Adapt freely; nothing in `ansible/` reads it.
