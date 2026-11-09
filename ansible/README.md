# Ansible: Oracle Extended RAC on OpenShift Virtualization (AWS)

Automates [Part 9 of the kit's README](../README.md#9-oracle-extended-rac-stretch-cluster-across-sites)
end to end. Start from a fresh OpenShift IPI cluster on AWS that spans three
availability zones; the playbook adds everything else:

| Phase | Playbook | What it does |
|---|---|---|
| 1. Platform | `playbooks/platform.yml` | Bare-metal MachineSets for the RAC workers (site A and site B), one ODF worker per zone, ODF and OpenShift Virtualization operators, StorageCluster, VM storage class, HyperConverged, RHEL 8 boot source, per-zone Ceph pools (`rac-site-a/b/quorum`), namespace, OVN layer-2 overlays, RAC DNS, 9 shared ASM disks, and the two VMs |
| 2. Oracle | `playbooks/oracle.yml` | Guest preparation, cross-site disk test, software staging, SSH user equivalence, Grid Infrastructure (site + quorum failure groups), DB software, site-mirrored `+DATA`/`+RECO` with preferred reads, RAC database `orcl`/`pdb1`, `app` service with failover (TAF), validation |

`site.yml` runs both. Expect about 1–1.5 hours for phase 1 (metal instances alone take
10–20 minutes) and 1.5–2 hours for phase 2 (DBCA takes 20–40 minutes).

> **Costs:** phase 1 starts 4 × `m5.metal` (about $4–5/hour each) and 3 × `m6i.4xlarge`.
> Check your EC2 vCPU quota first; preflight prints an estimate.
> **Support:** the per-zone ODF pools are size 1 and use a custom `crushRoot`, which
> isn't a Red Hat-supported ODF layout. This is for labs and learning the procedure.

## Requirements

On the control node (your workstation):

- `ansible-core` 2.16 or later, plus the collections: `ansible-galaxy collection install -r requirements.yml`
- The `kubernetes` Python library for the Python that runs Ansible: `python3 -m pip install kubernetes`
- `virtctl`, ideally matching the cluster version (web console: **?** → **Command Line Tools**)
- `oc login` as cluster-admin. The playbooks use `$KUBECONFIG` (or `~/.kube/config`).
- An SSH key pair (default `~/.ssh/id_rsa`); the public key goes into the VMs.
- The Oracle 19.3 zips `LINUX.X64_193000_grid_home.zip` and `LINUX.X64_193000_db_home.zip`
  (oracle.com, free account), on disk or at an HTTP(S)/S3 presigned URL.
- A Red Hat activation key and organization ID for the RHEL 8 guests.

The cluster: OpenShift 4.14+ on AWS, IPI, with a worker MachineSet in each of three zones
(the default multi-AZ install). Nothing else needs to be installed.

## Configure

1. Settings: `inventory/group_vars/all/main.yml`. Defaults work for a standard 3-zone
   install; the ones you're most likely to change are the metal instance types and
   count (`rac_metal_*`), `odf_node_mode`, and the Oracle zip locations.
2. Secrets:
   ```bash
   cp inventory/group_vars/all/vault.yml.example inventory/group_vars/all/vault.yml
   vi inventory/group_vars/all/vault.yml           # activation key, org ID, passwords
   ansible-vault encrypt inventory/group_vars/all/vault.yml
   ```

**PoC on a budget:** `rac_metal_instance_type_site_a/b: m5zn.metal` (48 vCPU) and
`rac_metal_replicas_per_site: 1`. The VMs then get `evictionStrategy: None`, since there's
no second worker in the site to live-migrate to.

## Run

```bash
cd ansible
ansible-playbook site.yml --ask-vault-pass
```

One phase, or one step, at a time (preflight always runs):

```bash
ansible-playbook playbooks/platform.yml --ask-vault-pass
ansible-playbook playbooks/platform.yml --ask-vault-pass --tags odf,cnv
ansible-playbook playbooks/oracle.yml   --ask-vault-pass --tags grid
```

Tags: platform `machinesets`, `operators`, `odf`, `cnv`, `ceph`, `rac_platform`;
oracle `guest_prep`, `stage`, `ssh_equivalence`, `grid`, `db`, `validate`.

Set `oracle_install: false` to stop after the VMs are up and install Oracle by hand
(README 9.8).

### Re-running

Every step checks whether it's already done, so after a failure you fix the cause and run
the same command again. The checks:

| Step | Considered done when |
|---|---|
| prepare-node.sh | `/etc/oracle-rac-kit.prepared` exists |
| Cross-site disk test | Skipped once ASM headers or Clusterware exist (it would corrupt a disk group) |
| scp wrapper | `/usr/bin/scp.orig` is the real binary (repaired if it was overwritten) |
| Grid software | The Grid home is in the central inventory |
| Grid root scripts | `crsctl check crs` reports CRS online on that node |
| Config tools | `/u01/app/grid/.oracle-rac-kit.configtools` exists (written after the health checks pass) |
| DB software / root.sh | Inventory entry / `dbhome_1/.oracle-rac-kit.root` |
| Disk groups / database | `ora.DATA.dg` resource / `srvctl config database -d orcl` |
| `app` service | `srvctl config service -db orcl -service app` (also added to databases created before it existed) |

Changing the cloud-init settings (SSH key, activation key) after the VMs exist has no
effect: cloud-init only runs on first boot. Delete the VMs (`oc delete vm racnode1
racnode2 -n oracle-xrac`, which also deletes their root and `/u01` disks) and re-run.

## After the run

Log in to a VM from your workstation, then switch to the user that owns the tool. As
`cloud-user`, `srvctl`, `sqlplus` and `crsctl` are `command not found`; the `grid` and
`oracle` login profiles set `ORACLE_HOME`, `PATH` and `ORACLE_SID` (`+ASM1`/`orcl1` on
racnode1, `+ASM2`/`orcl2` on racnode2).

```bash
virtctl ssh --local-ssh -n oracle-xrac cloud-user@vm/racnode1

sudo -iu oracle                                   # database
srvctl status database -d orcl -v
srvctl status service -db orcl -service app
sqlplus system/<pw>@//rac-scan.rac.example.com:1521/app
exit

sudo -iu grid                                     # Clusterware and ASM
crsctl stat res -t
crsctl query css votedisk                         # 3 voting files: SITEA, SITEB, QUORUM
sqlplus / as sysasm                               # e.g. select failgroup, path, mode_status from v$asm_disk order by 1;
exit
```

Root-only commands use the full path: `sudo /u01/app/19.0.0/grid/bin/crsctl stop crs`.
For the site failure tests, see [README 9.9](../README.md#99-test-site-failures).

## How the guests are reached

Ansible connects as `cloud-user` over SSH tunnelled through the API server:
`ProxyCommand=virtctl port-forward --stdio=true vmi/<vm>.oracle-xrac 22` (see
`inventory/hosts.yml`). The RAC networks are in-cluster overlays, so there's no other
route from your workstation.

ansible-core 2.17+ needs Python 3.8 or later on targets, and RHEL 8 only has 3.6
(`platform-python`). cloud-init installs `python3.11`, and the guest play installs it with
a raw command if it's missing (for VMs created before this playbook existed).

## What it encodes from the manual procedure

- The scp `-T` wrapper is safe to repeat. Applying the manual two-liner twice overwrites
  `scp.orig` with the wrapper, which then calls itself until the node runs out of processes.
- Root scripts run on racnode1 first, and on racnode2 only after racnode1 has finished.
  A failure on racnode1 stops the play.
- `gridSetup.sh` exit code 6 (success with warnings: the 19.3 verifier's `ntpd`
  checks, cvuqdisk signatures on blank disks) counts as success. `runInstaller` runs with
  `-ignorePrereqFailure` because it treats the `ntpd` checks as fatal on RHEL 8.
- `INS-43080` from the config tools is judged by the result: ASM running, SCAN listeners
  up, 3 voting files online.
- The RAC DNS uses this cluster's own CoreDNS image and its DNS service IP as forwarder.
- Applications should connect to the `app` service (`//rac-scan.rac.example.com:1521/app`),
  which runs on both instances with TAF. On the default `pdb1` service, sessions on a lost
  instance just get an error. Losing a node without warning still pauses the survivor for
  about 30 seconds (the CSS `misscount`) before it carries on: see README 9.9 for why, and
  for a test that shows the pause and a session moving to the other instance.

## Cleaning up

The metal MachineSets are the expensive part. To stop the billing but keep everything
else, scale them to 0 (the VMs stop with them):

```bash
oc get machineset -n openshift-machine-api | grep -e rac-metal -e '-odf-'
oc scale machineset <infra-id>-rac-metal-<zone> -n openshift-machine-api --replicas=0
```

To remove the RAC completely:

```bash
oc delete namespace oracle-xrac                       # VMs, their disks, DNS, overlays
oc get pv | grep rac-site- | awk '{print $1}' | xargs oc delete pv   # site classes use reclaimPolicy Retain
oc delete sc rac-site-a rac-site-b rac-site-quorum
oc delete cephblockpool -n openshift-storage rac-site-a rac-site-b rac-site-quorum
oc delete machineset -n openshift-machine-api <infra-id>-rac-metal-<zone-a> <infra-id>-rac-metal-<zone-b>
```

Leave the `-odf-` MachineSets for as long as ODF is installed: they hold its OSDs.
