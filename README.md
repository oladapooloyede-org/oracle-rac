# Oracle RAC 19c on OpenShift Virtualization

Deploy a 2-node Oracle RAC cluster as KubeVirt virtual machines on OpenShift.
Pick **one** installation path, follow it end to end, then continue with the
Oracle installation in [Part 5](#5-install-oracle-grid-infrastructure-and-database-all-paths),
which is the same for every path. To stretch RAC across two sites instead, go
straight to [Part 9: Oracle Extended RAC](#9-oracle-extended-rac-stretch-cluster-across-sites),
which is self-contained.

| Part | What it covers |
|---|---|
| [1. Before you start](#1-before-you-start) | Support/licensing, choosing a path, how the design works |
| [2. Path A: on-premises bare metal](#2-path-a-on-premises-bare-metal) | Physical servers in your datacenter |
| [3. Path B: AWS bare-metal instances](#3-path-b-aws-bare-metal-instances) | OpenShift on AWS with `*.metal` EC2 workers |
| [4. Path C: AWS non-metal instances (lab only)](#4-path-c-aws-non-metal-instances-lab-only) | OpenShift on AWS with regular EC2 workers |
| [5. Install Oracle](#5-install-oracle-grid-infrastructure-and-database-all-paths) | Guest prep, Grid Infrastructure, database (all paths) |
| [6. Test failover](#6-test-failover) | Verify RAC survives VM, node and network failures |
| [7. Day-2 operations](#7-day-2-operations) | Live migration, backup, patching, scaling |
| [8. Troubleshooting](#8-troubleshooting) | Known errors and fixes |
| [9. Oracle Extended RAC](#9-oracle-extended-rac-stretch-cluster-across-sites) | Self-contained: RAC stretched across two sites plus a quorum site |
| [10. Repository layout](#10-repository-layout) | What every file is for |
| [`ansible/`](ansible/README.md) | Automates Part 9 on AWS end to end, from a fresh OpenShift cluster: operators, metal workers, storage, VMs, Oracle |

---

## 1. Before you start

### Support and licensing

- **Oracle support:** Oracle certifies RAC only on specific virtualization
  platforms (for example Oracle Linux KVM / OLVM). As far as I know, OpenShift
  Virtualization is **not** on that list. Oracle may ask you to reproduce issues
  on certified infrastructure. Check the certification matrix on My Oracle Support
  and talk to your Oracle and Red Hat account teams before production use.
- **Guest OS:** the VMs run RHEL 8, which is on Oracle's certified OS list for 19c
  (check MOS for the minimum Release Update). Oracle's preinstall RPM isn't in RHEL's
  repositories, so cloud-init installs Oracle's EL8 build from yum.oracle.com.
- **Licensing:** Oracle treats KVM-based platforms as *soft partitioning*. Plan to
  license every physical core of every worker the RAC VMs *can* run on. This kit
  confines RAC VMs to workers labelled `oracle-rac=true`; keep that set small.

### Choose your installation path

| | **Path A**: On-prem bare metal | **Path B**: AWS metal instances | **Path C**: AWS non-metal instances |
|---|---|---|---|
| Use for | Production, performance testing | Production-like on AWS | Labs, demos, learning the procedure |
| Workers | Physical servers | `m5.metal`, `c5n.metal`, `m5zn.metal`, … | Regular EC2 (e.g. `m5a.4xlarge`) |
| Virtualization | Hardware KVM | Hardware KVM | **Software emulation** (very slow) or nested virt |
| RAC networks | Linux bridges on dedicated NICs (NMState) | OVN-K layer-2 overlays | OVN-K layer-2 overlays |
| Reachable from outside the cluster | Yes, directly on your LAN | No (needs a proxy) | No (needs a proxy) |
| DNS for SCAN | Your corporate DNS | In-cluster CoreDNS (provided) | In-cluster CoreDNS (provided) |
| VM size (per node) | 8 vCPU / 32 GiB | 8 vCPU / 32 GiB | 4 vCPU / 16 GiB |
| Manifests | `manifests/` | `manifests/aws/` | `manifests/aws-nonmetal/` |

### How it works (all paths)

```
   worker 1                      worker 2                      worker 3
 ┌──────────────────┐         ┌──────────────────┐         ┌──────────────────┐
 │ VM racnode1      │         │ VM racnode2      │         │ (spare: live-    │
 │  public  ────────┼─────────┼── public         │         │  migration       │
 │  private ────────┼─────────┼── private        │         │  target)         │
 │  root + /u01     │         │  root + /u01     │         │                  │
 └────────┬─────────┘         └────────┬─────────┘         └──────────────────┘
          └───── 7 shared RWX Block PVCs (ASM): OCR x3, DATA x2, RECO x2 ─────┘
```

| RAC requirement | How it is met |
|---|---|
| Shared disks visible to every node | PVCs with `volumeMode: Block` + `ReadWriteMany`; VM disks set `shareable: true` and `cache: none` |
| Stable ASM device names | Each disk has a virtio `serial:`; a udev rule creates `/dev/asm/ASM_*` |
| Public network with floating VIPs and SCAN | Secondary network with no IPAM; Clusterware moves VIPs with gratuitous ARP |
| Private interconnect | Separate secondary network, jumbo MTU |
| One host failure must not take down both nodes | Required `podAntiAffinity` on `kubernetes.io/hostname` |
| Rolling maintenance without downtime | `evictionStrategy: LiveMigrate` + a **third** eligible worker |

Network addressing used throughout (change it to suit):

| Name | Address |
|---|---|
| racnode1 / racnode2 (public) | 10.10.10.11 / 10.10.10.12 |
| racnode1-vip / racnode2-vip | 10.10.10.21 / 10.10.10.22 |
| rac-scan (3 records) | 10.10.10.31, .32, .33 |
| racnode1-priv / racnode2-priv | 192.168.100.11 / 192.168.100.12 |

> **Do not taint the RAC workers.** A `NoSchedule` taint also blocks OpenShift
> Virtualization's `virt-handler` and the ODF CSI node plugins, so the nodes can't run
> VMs or attach disks. The `nodeSelector` already scopes where Oracle VMs run.

---

## 2. Path A: on-premises bare metal

### A.1 Requirements

- OpenShift 4.14+ with the **OpenShift Virtualization** and **Kubernetes NMState** operators.
- **3+ workers** for RAC (2 running RAC VMs, 1 spare for live migration).
- **2 unused NICs per worker**: one for the RAC public network, one for the interconnect.
  The interconnect switch ports need jumbo frames (MTU 9000).
- Storage with **RWX Block** support: ODF, or a SAN CSI driver (NetApp Trident,
  Portworx, Pure, Dell, IBM, Hitachi…).
- CPU Manager (static policy) on the RAC workers, for `dedicatedCpuPlacement`. Usually
  this comes from a `PerformanceProfile`. For a lab, delete those two lines from the VM.
- A DNS server you can add records to.
- Oracle software: the Grid Infrastructure 19.3 and Database 19.3 zips (free Oracle
  account). Optional, with a My Oracle Support contract: the latest 19c Release Update
  (RU) and OPatch.
- A **Red Hat subscription** for the RHEL 8 guests (an activation key), and a cluster that
  can pull from `registry.redhat.io` (for the RHEL 8 boot image).

### A.2 Label the RAC workers

```bash
oc label node <worker-1> <worker-2> <worker-3> oracle-rac=true
```

### A.3 Create the RAC networks

1. Find the real NIC names on each worker. The kit's `ens2f0`/`ens2f1` are placeholders:
   ```bash
   oc get nns <worker-1> -o jsonpath='{range .status.currentState.interfaces[?(@.type=="ethernet")]}{.name}{"\t"}{.state}{"\n"}{end}'
   ```
   Pick two NICs that exist on **every** RAC worker, are `up`, and aren't already in
   `br-ex` or a bond.
2. Put those names into `manifests/01-nncp-bridges.yaml`, then apply:
   ```bash
   oc apply -f manifests/00-namespace.yaml
   oc apply -f manifests/01-nncp-bridges.yaml
   oc get nncp oracle-rac-bridges -w          # wait for Available
   oc get nnce | grep oracle-rac              # one Available entry per worker
   oc apply -f manifests/02-network-attachments.yaml
   ```

### A.4 Add DNS records

Load `dns/rac.example.com.zone` **and** the reverse zone `dns/10.10.10.in-addr.arpa.zone`
(or equivalent records) into your DNS server. Check:

```bash
dig +short rac-scan.rac.example.com     # must return 3 addresses
dig +short racnode1-vip.rac.example.com
dig +short -x 10.10.10.11               # must return racnode1.rac.example.com.
```

The reverse records aren't optional: the Grid installer resolves each node's IP back to
a name, and aborts with `INS-40954` if that name is wrong.

In `manifests/06-vm-racnode1.yaml`, set `nameservers` to your DNS server (default `10.10.10.53`).

### A.5 Create the shared ASM disks

```bash
# ODF: use the multi-writer storage class (default ODF classes enable exclusive-lock,
# which ping-pongs between two writers and collapses performance)
oc apply -f manifests/03-storageclass-odf-rac.yaml
# SAN: skip 03 and set storageClassName in 04 to your RWX-Block-capable class

oc apply -f manifests/04-shared-asm-pvcs.yaml
oc get pvc -n oracle-rac -l app=oracle-rac        # 7 x Bound, RWX
```

### A.6 Check the RHEL 8 boot image and get a subscription key

The VMs boot from **RHEL 8**, cloned from the boot source that OpenShift
Virtualization imports from `registry.redhat.io` and keeps updated. Check it's ready:

```bash
oc get datasource rhel8 -n openshift-virtualization-os-images \
  -o 'custom-columns=NAME:.metadata.name,READY:.status.conditions[?(@.type=="Ready")].status'   # READY = True
```

If it's missing or not `True`, turn on automatic boot image import and wait a few minutes:

```bash
oc patch hyperconverged kubevirt-hyperconverged -n openshift-cnv --type merge \
  -p '{"spec":{"enableCommonBootImageImport":true}}'
```

The guests also need a **Red Hat subscription** to install packages. Create an
activation key at [console.redhat.com](https://console.redhat.com) → **Inventory** →
**System Configuration** → **Activation Keys**, and note your **organization ID**
(shown on the same page). You'll put both into the VM's cloud-init Secret in the next step.

### A.7 Create the RAC VMs

`manifests/06-vm-racnode1.yaml` holds two objects. Edit both:
- **Secret `racnode1-cloudinit`** (cloud-init): your SSH public key (`ssh_authorized_keys`),
  `activation-key` and `org` under `rh_subscription`.
- **VirtualMachine `racnode1`**: IPs, gateway and DNS (in `networkData`), CPU/memory.

`render-node2.sh` refuses to run while any placeholder is left. cloud-init only runs on
first boot, so a VM created with placeholders can't be fixed later without recreating it.

Then generate node 2 and apply both:

```bash
manifests/render-node2.sh
oc apply -f manifests/06-vm-racnode1.yaml -f manifests/07-vm-racnode2.yaml
```

### A.8 Verify the platform

```bash
oc get vmi -n oracle-rac -o wide          # Running, on two DIFFERENT nodes
virtctl console racnode1 -n oracle-rac    # watch cloud-init finish (Ctrl+] to exit)
ssh cloud-user@10.10.10.11 'ls /dev/disk/by-id/ | grep virtio-ASM_; ip -br a; sudo cloud-init status'
```

You should see 7 `virtio-ASM_*` disks, eth0 = 10.10.10.11, eth1 = 192.168.100.11 (MTU 9000)
and `status: done`. The `/dev/asm/*` names don't exist yet: the udev rule assigns the
disks to the `grid` user, which `prepare-node.sh` creates in Part 5.1.

**Path A values for Part 5:** reach VMs with `ssh cloud-user@10.10.10.11` / `.12`,
response file `guest/gridsetup.rsp`, `TOTAL_MEM_MB=16384`.
→ Continue with [Part 5](#5-install-oracle-grid-infrastructure-and-database-all-paths).

---

## 3. Path B: AWS bare-metal instances

### B.1 Requirements

- OpenShift 4.14+ on AWS with the **OpenShift Virtualization** and **ODF** operators
  (ODF provides the RWX Block storage).
- Quota for **3 bare-metal instances** (e.g. `m5.metal`, about $4–5/hour each). Regular
  instances don't expose KVM; for those, see Path C.
- `oc`, `virtctl` and `jq` on your workstation.
- Oracle software (see A.1).
- A Red Hat subscription for the RHEL 8 guests (activation key; see B.5).

Why the design differs from on-prem: each EC2 node has a single ENA NIC that's
already part of `br-ex`, and the VPC drops traffic from MACs/IPs it didn't assign.
That rules out host bridges and floating VIPs on the VPC. Instead, RAC traffic runs
on **OVN-Kubernetes layer-2 overlays**, virtual switches that span the nodes. Each
VM also gets a pod-network NIC (eth0) for internet access, DNS and `virtctl ssh`.

### B.2 Create the bare-metal workers

```bash
# Clone an existing worker MachineSet as 3 x m5.metal in ONE zone (low interconnect latency)
manifests/aws/make-metal-machineset.sh <existing-worker-machineset> m5.metal 3
oc apply -f manifests/aws/00-machineset-metal.yaml        # starts billing
oc get machines -n openshift-machine-api -w               # 10-20 minutes for metal
```

New machines come up with the `oracle-rac=true` label and **no taint**. Make sure no
other nodes carry the label, and that the metal nodes are untainted:

```bash
oc get nodes -l oracle-rac=true -L node.kubernetes.io/instance-type
oc get nodes -l oracle-rac=true -o custom-columns=NAME:.metadata.name,TAINTS:.spec.taints   # TAINTS = <none>
```

> **Built your metal nodes with an earlier version of this kit?** That version tainted
> them with `oracle-rac=true:NoSchedule`. The taint lives in three places, and you must
> remove it from all three, in this order:
> 1. **MachineSet template**, so future machines are created clean.
> 2. **Each existing Machine**: the machine controller copies `Machine.spec.taints`
>    onto the node and puts back any taint you remove from the node alone.
> 3. **The nodes themselves**: the controller only adds taints, it never removes them.
> ```bash
> MS=<rac-metal-machineset>
> oc patch machineset $MS -n openshift-machine-api --type=json \
>   -p '[{"op":"remove","path":"/spec/template/spec/taints"}]'
> for m in $(oc get machines -n openshift-machine-api -l machine.openshift.io/cluster-api-machineset=$MS -o name); do
>   oc patch $m -n openshift-machine-api --type=json -p '[{"op":"remove","path":"/spec/taints"}]'
> done
> oc adm taint nodes -l oracle-rac=true oracle-rac=true:NoSchedule-
> ```
> If the taint comes back after `oc adm taint … -`, step 2 was skipped.

Wait until OpenShift Virtualization reports the nodes ready for VMs:

```bash
oc get nodes -l oracle-rac=true \
  -o custom-columns=NAME:.metadata.name,KVM:.status.allocatable.devices\\.kubevirt\\.io/kvm,SCHEDULABLE:.metadata.labels.kubevirt\\.io/schedulable
# KVM must be non-zero (typically 1k) and SCHEDULABLE=true
```

### B.3 Create the RAC networks and DNS

```bash
oc apply -f manifests/00-namespace.yaml
oc apply -f manifests/aws/02-network-attachments-ovn-l2.yaml   # rac-public, rac-private overlays
oc apply -f manifests/aws/03-rac-dns.yaml                      # CoreDNS at 172.30.100.53
oc get pods -n oracle-rac -l app=rac-dns                       # 2 x Running
```

No NNCP on AWS. If you applied `01-nncp-bridges.yaml` earlier, remove it with
`oc delete nncp oracle-rac-bridges`.

### B.4 Create the shared ASM disks

```bash
oc apply -f manifests/03-storageclass-odf-rac.yaml   # ODF class without exclusive-lock
oc apply -f manifests/04-shared-asm-pvcs.yaml
oc get pvc -n oracle-rac -l app=oracle-rac           # 7 x Bound, RWX
```

### B.5 Check the RHEL 8 boot image and get a subscription key

The VMs boot from **RHEL 8**, cloned from the boot source that OpenShift
Virtualization imports from `registry.redhat.io` and keeps updated. Check it's ready:

```bash
oc get datasource rhel8 -n openshift-virtualization-os-images \
  -o 'custom-columns=NAME:.metadata.name,READY:.status.conditions[?(@.type=="Ready")].status'   # READY = True
```

If it's missing or not `True`, turn on automatic boot image import and wait a few minutes:

```bash
oc patch hyperconverged kubevirt-hyperconverged -n openshift-cnv --type merge \
  -p '{"spec":{"enableCommonBootImageImport":true}}'
```

The guests also need a **Red Hat subscription** to install packages. Create an
activation key at [console.redhat.com](https://console.redhat.com) → **Inventory** →
**System Configuration** → **Activation Keys**, and note your **organization ID**
(shown on the same page). You'll put both into the VM's cloud-init Secret in the next step.

### B.6 Create the RAC VMs

`manifests/aws/06-vm-racnode1.yaml` holds two objects. Edit both:
- **Secret `racnode1-cloudinit`** (cloud-init): your SSH public key (`ssh_authorized_keys`),
  `activation-key` and `org` under `rh_subscription`.
- **VirtualMachine `racnode1`**: CPU/memory if needed.

`render-node2.sh` refuses to run while any placeholder is left. cloud-init only runs on
first boot, so a VM created with placeholders can't be fixed later without recreating it.

Then:

```bash
manifests/render-node2.sh aws
oc apply -k manifests/aws
```

### B.7 Verify the platform

```bash
oc get vmi -n oracle-rac -o wide                     # Running, on two DIFFERENT metal nodes
virtctl ssh --local-ssh -n oracle-rac cloud-user@vm/racnode1 \
  -c 'ls /dev/disk/by-id/ | grep virtio-ASM_; ip -br a; dig +short rac-scan.rac.example.com; dig +short -x 10.10.10.11; sudo cloud-init status'
```

You should see 7 `virtio-ASM_*` disks; eth0 = 10.0.2.2 (pod network), eth1 = 10.10.10.11,
eth2 = 192.168.100.11; 3 SCAN addresses; `racnode1.rac.example.com.` for the reverse lookup;
and `status: done`. `/dev/asm/*` appears after
`prepare-node.sh` (Part 5.1).

> **Always use `--local-ssh`.** It runs your system `ssh`/`scp` through `virtctl`. Without
> it, `virtctl` uses a built-in SSH client that, in versions older than the cluster's,
> can fail with `unable to authenticate, attempted methods [none publickey]` even when
> the key is correct. Use your `~/.ssh/config` defaults or add `-i <key>`. Get a
> matching `virtctl` from the web console (**?** → **Command Line Tools**).

**Path B values for Part 5:** reach VMs with `virtctl ssh --local-ssh` / `virtctl scp --local-ssh`, response file
`guest/gridsetup-aws.rsp`, `TOTAL_MEM_MB=16384`.
→ Continue with [Part 5](#5-install-oracle-grid-infrastructure-and-database-all-paths).

---

## 4. Path C: AWS non-metal instances (lab only)

### C.1 Requirements and limits

- Everything in B.1 **except** the metal instances: this path uses your existing
  regular workers (3+).
- Regular EC2 instances don't expose KVM (`devices.kubevirt.io/kvm: 0`). Two options:
  - **Software emulation (QEMU TCG):** works on any instance. Expect 10–50x slower
    CPU. The Grid install takes hours, and Clusterware may evict a node under load.
    Enabling it is an *unsupported* OpenShift Virtualization setting. Use it to
    learn the procedure only.
  - **Nested virtualization:** some newer EC2 instance families can expose KVM inside a
    regular instance. Check the current AWS documentation for supported types and how
    to enable it at launch. If the nodes then show a non-zero KVM count, skip C.2.
    Nested virtualization is not supported by Red Hat for production either.
- Workers are shared with ODF and other pods, so VMs are reduced to 4 vCPU / 16 GiB.

### C.2 Enable software emulation

```bash
oc annotate --overwrite -n openshift-cnv hyperconverged kubevirt-hyperconverged \
  kubevirt.kubevirt.io/jsonpatch='[{"op":"add","path":"/spec/configuration/developerConfiguration/useEmulation","value":true}]'

# Verify (prints "true"); virt-handler pods restart automatically
oc get kubevirt -n openshift-cnv kubevirt-kubevirt-hyperconverged \
  -o jsonpath='{.spec.configuration.developerConfiguration.useEmulation}{"\n"}'
```

Emulation is used only where KVM is missing. Metal nodes keep using hardware KVM.

### C.3 Label the RAC workers

```bash
oc label node <worker-1> <worker-2> <worker-3> oracle-rac=true
oc get nodes -l oracle-rac=true \
  -o custom-columns=NAME:.metadata.name,SCHEDULABLE:.metadata.labels.kubevirt\\.io/schedulable
# SCHEDULABLE must be true on all three
```

### C.4 Create the RAC networks and DNS

```bash
oc apply -f manifests/00-namespace.yaml
oc apply -f manifests/aws/02-network-attachments-ovn-l2.yaml
oc apply -f manifests/aws/03-rac-dns.yaml
oc get pods -n oracle-rac -l app=rac-dns             # 2 x Running
```

### C.5 Create the shared ASM disks

```bash
oc apply -f manifests/03-storageclass-odf-rac.yaml
oc apply -f manifests/04-shared-asm-pvcs.yaml
oc get pvc -n oracle-rac -l app=oracle-rac           # 7 x Bound, RWX
```

### C.6 Check the RHEL 8 boot image and get a subscription key

The VMs boot from **RHEL 8**, cloned from the boot source that OpenShift
Virtualization imports from `registry.redhat.io` and keeps updated. Check it's ready:

```bash
oc get datasource rhel8 -n openshift-virtualization-os-images \
  -o 'custom-columns=NAME:.metadata.name,READY:.status.conditions[?(@.type=="Ready")].status'   # READY = True
```

If it's missing or not `True`, turn on automatic boot image import and wait a few minutes:

```bash
oc patch hyperconverged kubevirt-hyperconverged -n openshift-cnv --type merge \
  -p '{"spec":{"enableCommonBootImageImport":true}}'
```

The guests also need a **Red Hat subscription** to install packages. Create an
activation key at [console.redhat.com](https://console.redhat.com) → **Inventory** →
**System Configuration** → **Activation Keys**, and note your **organization ID**
(shown on the same page). You'll put both into the VM's cloud-init Secret in the next step.

### C.7 Create the RAC VMs

The `aws-nonmetal` overlay reuses the Path B VMs and shrinks them to 4 vCPU / 16 GiB.

```bash
# edit manifests/aws/06-vm-racnode1.yaml: SSH key, activation key and org in the Secret (see B.6)
manifests/render-node2.sh aws
oc kustomize manifests/aws-nonmetal | grep -E '^\s+(cores|memory):'   # check sizes
oc apply -k manifests/aws-nonmetal
```

### C.8 Verify the platform

```bash
oc get vmi -n oracle-rac -o wide                     # Running, on two DIFFERENT workers
virtctl ssh --local-ssh -n oracle-rac cloud-user@vm/racnode1 \
  -c 'ls /dev/disk/by-id/ | grep virtio-ASM_; ip -br a; dig +short rac-scan.rac.example.com; dig +short -x 10.10.10.11; sudo cloud-init status'
```

**Path C values for Part 5:** reach VMs with `virtctl ssh --local-ssh` / `virtctl scp --local-ssh`, response file
`guest/gridsetup-aws.rsp`, `TOTAL_MEM_MB=6144`.
→ Continue with [Part 5](#5-install-oracle-grid-infrastructure-and-database-all-paths).

---

## 5. Install Oracle Grid Infrastructure and Database (all paths)

Use the values from the end of your path:

| | Path A | Path B | Path C |
|---|---|---|---|
| Shell on a VM | `ssh cloud-user@10.10.10.11` | `virtctl ssh --local-ssh -n oracle-rac cloud-user@vm/racnode1` | same as B |
| Copy a file in | `scp f cloud-user@10.10.10.11:/tmp/` | `virtctl scp --local-ssh -n oracle-rac <file> cloud-user@vm/racnode1:/tmp/` | same as B |
| Grid response file | `guest/gridsetup.rsp` | `guest/gridsetup-aws.rsp` | `guest/gridsetup-aws.rsp` |
| `TOTAL_MEM_MB` for the DB | 16384 | 16384 | 6144 |

### Before you begin: copy the kit's guest files to both VMs

Parts 5.1–5.5 run these files **inside the VMs**, so copy them to `/tmp` on **both** nodes:

| File | Used in |
|---|---|
| `guest/prepare-node.sh` | 5.1 (both nodes) |
| `guest/gridsetup.rsp` (Path A) or `guest/gridsetup-aws.rsp` (Paths B/C) | 5.3 |
| `guest/db_install.rsp` | 5.4 |
| `guest/create-db.sh` | 5.5 |

1. **On your workstation**, edit your Grid response file first: replace both
   `REPLACE_ME` passwords (`SYSASMPassword`, `monitorPassword`), and the cluster and SCAN
   names if you changed them from the defaults.
2. **Copy** from the kit's root folder (the one containing `README.md`):

   Paths B/C:
   ```bash
   for vm in racnode1 racnode2; do
     for f in guest/prepare-node.sh guest/gridsetup-aws.rsp guest/db_install.rsp guest/create-db.sh; do
       virtctl scp --local-ssh -n oracle-rac "$f" cloud-user@vm/$vm:/tmp/
     done
   done
   ```
   Path A:
   ```bash
   for ip in 10.10.10.11 10.10.10.12; do
     scp guest/prepare-node.sh guest/gridsetup.rsp guest/db_install.rsp guest/create-db.sh cloud-user@$ip:/tmp/
   done
   ```
3. **Make the scripts executable and check** (Paths B/C shown; for Path A, `ssh cloud-user@<ip>` instead):
   ```bash
   for vm in racnode1 racnode2; do
     virtctl ssh --local-ssh -n oracle-rac cloud-user@vm/$vm -c 'chmod +x /tmp/*.sh; ls -l /tmp/*.sh /tmp/*.rsp'
   done
   ```

`/tmp` on RHEL 8 is on disk, so the files survive the reboot in 5.1.

The first connection to each VM asks you to confirm its host key; answer `yes`. With
`--local-ssh`, `virtctl ssh` and `virtctl scp` record the key under **different names**
(`vm/racnode1.oracle-rac` and `racnode1.oracle-rac`), so you're asked once for each,
even if `ssh` to that VM already works.

### 5.0 Stage the Oracle software (racnode1 only)

The installers copy the software to racnode2 themselves, so only racnode1 needs the
zips. Oracle requires you to log in and accept the license, so download them yourself:

**Required** (free Oracle account):

| File | Contents | Where to get it |
|---|---|---|
| `LINUX.X64_193000_grid_home.zip` (eDelivery name `V982068-01.zip`) | Grid Infrastructure 19.3 | [oracle.com 19c downloads](https://www.oracle.com/database/technologies/oracle19c-linux-downloads.html) (choose **ZIP**) or [edelivery.oracle.com](https://edelivery.oracle.com) |
| `LINUX.X64_193000_db_home.zip` (eDelivery name `V982063-01.zip`) | Database 19.3. **Not** `oracle-database-ee-19c-*.rpm`: the RPM installer supports single-instance databases only, not RAC | same |

**Optional** (needs a My Oracle Support contract; recommended for production). The
install works without them on the 19.3 base; see [Optional: apply the latest Release
Update](#optional-apply-the-latest-release-update-mos-contract) at the end of this part.

| File | Contents | Where to get it |
|---|---|---|
| `p6880880_190000_Linux-x86-64.zip` | Latest OPatch | My Oracle Support, patch 6880880 |
| `p<nnnnnnnn>_190000_Linux-x86-64.zip` | Latest **GI** Release Update (contains the DB fixes too; used for both homes) | My Oracle Support, Doc ID 2118136.2 |

The two required zips total about 6 GB. Put them in `/u01/stage` (the root filesystem is only 32G):

```bash
# on racnode1: writable by cloud-user (for scp), readable by grid/oracle
sudo install -d -o cloud-user -g oinstall -m 2775 /u01/stage
```

Copy them in using one of these:

- **From your workstation** (Paths B/C go through the API server; fine for a few GB):
  ```bash
  virtctl scp --local-ssh -n oracle-rac ~/Downloads/LINUX.X64_193000_grid_home.zip cloud-user@vm/racnode1:/u01/stage/
  virtctl scp --local-ssh -n oracle-rac ~/Downloads/LINUX.X64_193000_db_home.zip   cloud-user@vm/racnode1:/u01/stage/
  # Path A: scp the same files to cloud-user@10.10.10.11:/u01/stage/
  ```
- **Directly inside the VM** (fastest): on eDelivery, choose **WGET Options** to download
  a `wget.sh` script, copy it to racnode1, and run it in `/u01/stage`. It asks for your
  Oracle SSO password.
- **Via S3** (AWS): `aws s3 cp` the files to a bucket, create URLs with
  `aws s3 presign s3://<bucket>/<file> --expires-in 3600`, then
  `curl -o /u01/stage/<file> '<url>'` inside the VM.

Check on racnode1 that both zips arrived intact:

```bash
ls -l /u01/stage && for z in /u01/stage/*.zip; do unzip -tq "$z"; done   # "No errors detected"
```

### 5.1 Prepare the guest OS (both nodes, as root)

Log in to each VM in turn (`virtctl ssh --local-ssh -n oracle-rac cloud-user@vm/racnode1`,
then `racnode2`; Path A: `ssh cloud-user@10.10.10.11` / `.12`) and run, with your own
passwords for the `grid` and `oracle` OS users:

```bash
sudo GRID_PW='...' ORACLE_PW='...' /tmp/prepare-node.sh && sudo reboot
```

This creates the `grid` user and ASM groups, the `/u01` layout, a swap file sized by
Oracle's rule (16 GB for these VMs; RHEL images ship with none), interconnect `/etc/hosts`
entries, disables transparent hugepages, sets **SELinux to permissive** (see below), writes
login profiles for `grid` and `oracle` (Oracle home, instance name, `PATH`), and checks that
7 ASM disks exist.

> **SELinux:** the unpatched 19.3 base has no SELinux policy for RHEL 8. In enforcing mode,
> Clusterware's startup service is blocked and `root.sh` fails with `CLSRSC-214`. The
> script therefore sets permissive mode, which logs violations but doesn't block them. If
> you install with a recent 19c Release Update and want enforcing mode, run the script with
> `SELINUX_MODE=enforcing` and verify that `root.sh` completes.

### 5.2 Prove the disks are really shared (before installing anything)

Both nodes must have finished 5.1 (including the reboot). Check on **each** node:

```bash
id grid && ls /dev/asm/          # grid user exists, 7 ASM_* devices
```

If `/dev/asm/` is missing on a node, run 5.1 there first. Then write a marker on racnode1
and read it back on racnode2:

```bash
racnode1$ echo RACTEST | sudo dd of=/dev/asm/ASM_DATA2 bs=512 count=1 oflag=direct conv=sync status=none
racnode2$ sudo dd if=/dev/asm/ASM_DATA2 bs=512 count=1 iflag=direct status=none | head -c 7; echo   # prints RACTEST
racnode1$ sudo dd if=/dev/zero of=/dev/asm/ASM_DATA2 bs=1M count=10 oflag=direct status=none        # wipe
```

`status=none` silences `dd`'s statistics but still shows real errors (such as a missing
device). If racnode2 prints an empty line instead of `RACTEST`, the disk isn't shared:
check that `asm-data2` is `ReadWriteMany` + `Block` and that both VMs list it.

### 5.3 Install Grid Infrastructure (as `grid` on racnode1)

You log in to the VMs as `cloud-user`. Each step below says which user runs it:
- **cloud-user** (your login): commands that start with `sudo` run as root.
- **grid** (Grid Infrastructure owner): switch with `sudo -iu grid`, and `exit` to return.
- **oracle** (Database owner, in 5.4): switch with `sudo -iu oracle`.

`grid` and `oracle` own their software homes, so the unzip and install commands **must**
run as them. As `cloud-user` you get `Permission denied`.

**1. On both nodes, as cloud-user:** the 19.3 tools copy files between nodes with `scp`
and a quoted remote path, and RHEL 8's OpenSSH 8 `scp` rejects that (`protocol error:
filename does not match request`) unless it runs with `-T`. The tools then report
`INS-06006 Passwordless SSH connectivity not set up`. Wrap `scp` and **leave the wrapper in
place** for as long as you run the unpatched 19.3 software: the Grid and DB installers, DBCA,
and later tools such as `addnode.sh` all need it. Remove it only after applying a Release
Update (see [Optional: apply the latest Release Update](#optional-apply-the-latest-release-update-mos-contract)).

```bash
sudo mv /usr/bin/scp /usr/bin/scp.orig
echo '/usr/bin/scp.orig -T "$@"' | sudo tee /usr/bin/scp >/dev/null && sudo chmod 755 /usr/bin/scp
```

**2. On your workstation, set up passwordless SSH between the nodes** ("user
equivalence") for `grid` and `oracle`. The installers need it, and cluvfy fails with
`PRVF-4009` / `PRVG-2019` without it. Oracle's own `sshUserSetup.sh` can't do this
here: it copies keys over SSH password logins, which RHEL cloud images disable.
Run from the kit's root folder:

```bash
guest/setup-ssh-equivalence.sh oracle-rac rac.example.com      # <namespace> <domain>
```

It ends by testing every node-to-node login for both users (`… ok`). It's safe to re-run.

**3. On racnode1, switch to grid and unpack the software:**

```bash
sudo -iu grid                                              # now you are grid

export GRID_HOME=/u01/app/19.0.0/grid
export PATH=$GRID_HOME/bin:$PATH
export CV_ASSUME_DISTID=OEL7.8                             # lets the 19.3 base installer run on EL8 (RHEL 8)

# Unpack the software into the Grid home (-d names the target, so it can't land elsewhere)
unzip -q /u01/stage/LINUX.X64_193000_grid_home.zip -d $GRID_HOME

exit                                                       # back to cloud-user
```

**4. As cloud-user, install `cvuqdisk` on both nodes.** It's an Oracle RPM inside the
Grid home that cluvfy and ASM need (`PRVG-11550` if missing). On racnode1:

```bash
sudo CVUQDISK_GRP=oinstall rpm -Uvh /u01/app/19.0.0/grid/cv/rpm/cvuqdisk-1.0.10-1.rpm
```

On racnode2, which doesn't have the Grid home yet, fetch it from racnode1 first:

```bash
sudo -u grid scp racnode1:/u01/app/19.0.0/grid/cv/rpm/cvuqdisk-1.0.10-1.rpm /tmp/
sudo CVUQDISK_GRP=oinstall rpm -Uvh /tmp/cvuqdisk-1.0.10-1.rpm
```

**5. On racnode1, as grid, run the pre-checks and install:**

```bash
sudo -iu grid
export GRID_HOME=/u01/app/19.0.0/grid PATH=/u01/app/19.0.0/grid/bin:$PATH CV_ASSUME_DISTID=OEL7.8

# Pre-checks, limited to the interfaces RAC uses. Expect "Pre-check for cluster services
# setup was successful" (an INFORMATION line about the RPM database is normal).
#   Paths B/C (eth0 = pod network, not used by RAC):
$GRID_HOME/runcluvfy.sh stage -pre crsinst -n racnode1,racnode2 \
  -networks "eth1:10.10.10.0:PUBLIC/eth2:192.168.100.0:cluster_interconnect" -verbose
#   Path A:
# $GRID_HOME/runcluvfy.sh stage -pre crsinst -n racnode1,racnode2 \
#   -networks "eth0:10.10.10.0:PUBLIC/eth1:192.168.100.0:cluster_interconnect" -verbose

# Install. If it stops only on prerequisite checks that cluvfy reported as ignorable
# (common on the unpatched 19.3 base), rerun with -ignorePrereqFailure added.
$GRID_HOME/gridSetup.sh -silent -responseFile /tmp/<your gridsetup rsp>

exit                                                       # back to cloud-user
```

**6. As cloud-user, run the root scripts**, first on racnode1 and **only when they
finish**, on racnode2:

```bash
sudo /u01/app/oraInventory/orainstRoot.sh
sudo /u01/app/19.0.0/grid/root.sh
```

**7. On racnode1, as grid, finish the configuration and check:**

```bash
sudo -iu grid
# CV_ASSUME_DISTID is needed here too: without it the 19.3 verification framework can't
# identify RHEL 8 and the config tools crash with INS-08102 / NullPointerException
export GRID_HOME=/u01/app/19.0.0/grid PATH=/u01/app/19.0.0/grid/bin:$PATH CV_ASSUME_DISTID=OEL7.8
$GRID_HOME/gridSetup.sh -executeConfigTools -silent -responseFile /tmp/<your gridsetup rsp>
crsctl stat res -t          # all resources ONLINE
olsnodes -n -i -s           # both nodes Active, VIPs shown
crsctl check ctss           # "Observer mode" = chrony keeps time, as intended
exit
```

On the unpatched 19.3 base this usually ends with `[WARNING] [INS-43080] Some of the
configuration assistants failed`. That's expected **if** the only failure is the final
`cvu` check on Clock Synchronization (`PRVG-1019` / `PRVG-1024` / `PRVF-7590`, looking for
`ntpd`): the 19.3 CVU doesn't recognise RHEL 8's `chronyd`. Confirm in the session log that
`netca` ("Oracle Net Services configuration successful") and `asmca` ("Post configuration
completed successfully") succeeded, and that `chronyc tracking` shows a synchronised clock
on both nodes.

### 5.4 Install the Database software (as `oracle` on racnode1)

**1. On racnode1, switch to oracle and install.** Start from `cloud-user`: if you're still
in the `grid` shell from 5.3, type `exit` first. Unpacking or installing as `grid` leaves
the DB home owned by `grid`, and `runInstaller` then refuses to run.

```bash
sudo -iu oracle                                            # now you are oracle
whoami                                                     # must print: oracle

export ORACLE_HOME=/u01/app/oracle/product/19.0.0/dbhome_1
export CV_ASSUME_DISTID=OEL7.8
# (passwordless SSH for oracle was set up in 5.3 step 2)

unzip -q /u01/stage/LINUX.X64_193000_db_home.zip -d $ORACLE_HOME
$ORACLE_HOME/runInstaller -silent -responseFile /tmp/db_install.rsp

exit                                                       # back to cloud-user
```

On the unpatched 19.3 base this **is expected to stop** with `[FATAL] [INS-13013] Target
environment does not meet some mandatory requirements`. The database installer treats the
19.3 verifier's `ntpd` checks as critical, and RHEL 8 uses `chronyd`. Check that the failed
list contains **only** time-synchronization checks (Clock Synchronization, Network Time
Protocol, `/etc/ntp.conf`, `/var/run/ntpd.pid`, Daemon `ntpd`):

```bash
grep -B30 "End of failed Tasks List" /u01/app/oraInventory/logs/InstallActions*/installActions*.log | grep -A2 -E "^INFO.*: [A-Z'/]" | grep -v -E "Severity|OverallStatus"
```

If that's all, and `chronyc tracking` is synchronised on both nodes with `crsctl check ctss`
in Observer mode, rerun with the failures ignored:

```bash
$ORACLE_HOME/runInstaller -silent -ignorePrereqFailure -responseFile /tmp/db_install.rsp
exit                                                       # back to cloud-user
```

It ends with `Successfully Setup Software with warning(s)` and the root script to run.

**2. As cloud-user, on both nodes** (racnode1 first), run the DB root script. Keep the
`scp` wrapper from 5.3: DBCA in 5.5 needs it.

```bash
sudo /u01/app/oracle/product/19.0.0/dbhome_1/root.sh
```

### 5.5 Create the ASM disk groups and the RAC database (racnode1, as root)

DBCA takes 20–40 minutes, longer than an SSH session may stay up, so run it in the
background and follow the log (`TOTAL_MEM_MB`: 16384 for 32 GiB VMs, about half of RAM):

```bash
sudo SYS_PW='...' TOTAL_MEM_MB=16384 nohup /tmp/create-db.sh > /tmp/create-db.log 2>&1 &
tail -f /tmp/create-db.log          # Ctrl+C stops following, not the job
```

The script is safe to re-run: it skips disk groups that already exist.

This creates `+DATA` and `+RECO` (EXTERNAL redundancy, since storage already
replicates), then a RAC container database `orcl` with PDB `pdb1`.

### 5.6 Validate

Run these as `oracle` (from `cloud-user`: `sudo -iu oracle`). `prepare-node.sh` gives
`oracle` and `grid` login profiles with `ORACLE_HOME`, `ORACLE_SID` (`orcl1`/`+ASM1` on
racnode1, `orcl2`/`+ASM2` on racnode2) and `PATH`, so `srvctl`, `sqlplus` and `crsctl` work
directly. As `cloud-user` they're `command not found`.

```bash
sudo -iu oracle
srvctl status database -d orcl -v     # orcl1 on racnode1 and orcl2 on racnode2: Open
srvctl status scan_listener
sqlplus system/<pw>@//rac-scan.rac.example.com:1521/pdb1 <<< \
  "select inst_id, instance_name, host_name from gv\$instance;"     # 2 rows
```

### Optional: apply the latest Release Update (MOS contract)

The 19.3 base is from 2019. For production, install with the latest 19c Release
Update applied, which fixes many bugs and EL8 issues. You need the two optional zips
from 5.0 copied to `/u01/stage` on racnode1. The differences from the steps above:

1. **Stage:** unpack the RU. `-applyRU` takes the **directory**, not the zip:
   ```bash
   cd /u01/stage && unzip -q p<nnnnnnnn>_190000_Linux-x86-64.zip    # creates /u01/stage/<nnnnnnnn>/
   ```
2. **5.3 and 5.4:** right after unzipping each 19.3 home, replace its OPatch with the
   latest (as grid with `$GRID_HOME`, and as oracle with `$ORACLE_HOME`):
   ```bash
   rm -rf $GRID_HOME/OPatch && unzip -q /u01/stage/p6880880_190000_Linux-x86-64.zip -d $GRID_HOME
   ```
3. **5.3 and 5.4:** add `-applyRU /u01/stage/<nnnnnnnn>` to `gridSetup.sh` and to
   `runInstaller` (the same GI RU directory for both homes). With the RU applied, the
   `scp` wrapper and `-ignorePrereqFailure` are usually unnecessary.

Once both homes are on a Release Update, you can remove the `scp` wrapper on both nodes:
`sudo mv /usr/bin/scp.orig /usr/bin/scp`. Test with an Oracle tool that copies between
nodes (for example `cluvfy comp nodecon`) before relying on it.

For a cluster that's already installed, apply RUs later with `opatchauto` (rolling, one
node at a time); see the RU's README.

---

## 6. Test failover

Watch `crsctl stat res -t` and the alert logs while you run each test.

| Test | Command | Expected result |
|---|---|---|
| Hard VM failure | `virtctl stop racnode2 -n oracle-rac --force --grace-period 0` | `racnode2-vip` moves to racnode1; racnode2 rejoins after `virtctl start` |
| Live migration | `virtctl migrate racnode1 -n oracle-rac` | Instance stays up; no CSS eviction in `ocssd.trc` |
| Worker drain | `oc adm drain <worker> --ignore-daemonsets --delete-emptydir-data` | VM moves to the spare worker |
| Interconnect loss | inside racnode2: `sudo ip link set <private nic> down` | One node evicted after ~30s; the other survives |

On Path C, expect live migration and failover to be slow; evictions under emulation are not a real signal.

---

## 7. Day-2 operations

- **Live migration with a busy SGA:** if migrations don't converge, set
  `liveMigrationConfig.allowAutoConverge: true` in the `HyperConverged` CR and use a
  dedicated migration network. If CSS still evicts nodes, set `evictionStrategy: None`
  and do maintenance through Clusterware (`crsctl stop crs`, stop the VM, then drain).
- **Backups:** use **RMAN**. CSI snapshots of the shared ASM PVCs are taken one
  volume at a time, so they aren't consistent with each other across a disk group.
  OADP is fine for the root and `/u01` disks.
- **OpenShift upgrades:** workers drain one at a time; anti-affinity plus the spare
  worker keep both instances up.
- **Oracle patching:** rolling, inside the guests (`opatchauto`).
- **Adding a node:** render a `racnode3` VM with new IPs/MACs. It attaches the same
  shared PVCs. Add DNS/VIP records and a fourth worker, then run
  `gridSetup.sh -silent -addNodes` and `addnode.sh` for the DB home.
- **Dedicating workers with a taint (optional):** if you must keep other workloads
  off the RAC workers, the platform components need tolerations too. Add the toleration
  to the VMs, to OpenShift Virtualization
  (`oc patch hco kubevirt-hyperconverged -n openshift-cnv --type=merge -p '{"spec":{"workloads":{"nodePlacement":{"tolerations":[{"key":"oracle-rac","operator":"Equal","value":"true","effect":"NoSchedule"}]}}}}'`),
  and to the ODF CSI node plugins (see the ODF docs for your version). Then confirm
  that `virt-handler` and `*-nodeplugin` pods run on those nodes.
- **Fencing:** Clusterware fences through voting files and does not need SCSI-3
  persistent reservations.
- **Clients outside the cluster (Paths B/C):** run Oracle Connection Manager (CMAN) in a VM or pod
  attached to `rac-public`, and expose it with a `LoadBalancer` Service.
- **23ai / 26ai:** the same VM, network and storage layout works. Use the matching
  preinstall RPM and response files.

---

## 8. Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| NNCP: `Ethernet interface ens2f1 does not exists` | NIC names in `01-nncp-bridges.yaml` are placeholders, or you're on AWS | Path A: use real names (A.3). AWS: delete the NNCP and follow Path B or C |
| Node shows `devices.kubevirt.io/kvm: 0` | Non-metal EC2 instance | Use metal instances (Path B) or emulation (Path C) |
| VM pod Pending: `N node(s) had untolerated taint(s), M node(s) didn't match Pod's node affinity/selector` | RAC nodes still carry the `oracle-rac` taint from an earlier kit version | Remove it from the MachineSet, the Machines and the nodes (see the note in B.2) |
| Taint returns seconds after `oc adm taint nodes … oracle-rac=true:NoSchedule-` | `Machine.spec.taints` still set; the machine controller re-applies it | Patch each Machine (step 2 of the B.2 note), then untaint the nodes again |
| KVM empty and `kubevirt.io/schedulable` missing on RAC nodes | Nodes tainted; `virt-handler` can't run there | Same as above |
| PVCs attach on other nodes but not on RAC nodes | Taint keeps ODF `*-nodeplugin` pods off | Same as above |
| VM stuck `Provisioning`, `racnodeX-root` DataVolume has no phase | The `rhel8` boot source isn't ready (clone source missing) | Check `oc get datasource rhel8 -n openshift-virtualization-os-images`; turn on `enableCommonBootImageImport` (A.6) |
| `render-node2.sh`: `set rh_subscription activation-key and org` | Placeholders still in the Secret in `06-vm-racnode1.yaml` | Fill in your activation key and organization ID |
| cloud-init `status: error`; `dnf` says `This system is not registered` | Wrong activation key or org ID | In the VM: `sudo subscription-manager status` and `sudo tail -50 /var/log/cloud-init-output.log`. Fix the Secret, then recreate the VMs |
| Preinstall RPM fails: `nothing provides …` | RHEL BaseOS/AppStream repos not enabled | `sudo subscription-manager repos --list-enabled` must show `rhel-8-for-x86_64-baseos-rpms` and `…-appstream-rpms` |
| `virtctl scp --local-ssh`: `Host key verification failed` although `virtctl ssh` works | `scp` checks the key under `<vm>.<ns>`, not `vm/<vm>.<ns>`, and hasn't been confirmed yet (or is stale) | Run the `scp` interactively once and answer `yes`; if it's stale, remove it (row above) |
| `virtctl ssh` fails (`Permission denied (publickey)`) although the VM is Running | VM created with the placeholder key `REPLACE_WITH_YOUR_KEY`; cloud-init sets keys only on first boot | Put your key in `06-vm-racnode1.yaml`, re-render, then `oc delete vm racnode1 racnode2 -n oracle-rac` and re-apply (fresh VMs only: deleting a VM also deletes its root and `/u01` disks) |
| `ssh cloud-user@10.10.10.11` times out from your workstation (Paths B/C) | 10.10.10.0/24 exists only on the in-cluster overlay | Use `virtctl ssh --local-ssh -n oracle-rac cloud-user@vm/racnode1`; reach 10.10.10.x only from inside the VMs |
| `virtctl ssh`: `knownhosts: key mismatch`, or with `--local-ssh`: `Host key verification failed` | VM recreated (or the cluster replaced) with new host keys under the same name `vm/<vm>.<namespace>`. The built-in client stores keys in `~/.ssh/kubevirt_known_hosts`; `--local-ssh` uses `~/.ssh/known_hosts` | Remove the stale entries under both names (`ssh` uses `vm/<vm>.<ns>`, `scp` uses `<vm>.<ns>`): `for f in ~/.ssh/known_hosts ~/.ssh/kubevirt_known_hosts; do for h in vm/racnode1.oracle-rac vm/racnode2.oracle-rac racnode1.oracle-rac racnode2.oracle-rac; do ssh-keygen -R $h -f $f; done; done`, then reconnect and accept the new key |
| `Permission denied (publickey)` with the right key; verbose SSH (`-t -v`) never shows `Server accepts key` | VM received no cloud-init user data, so no key, subscription or packages | `oc get vmi racnode1 -n oracle-rac -o json \| jq '.spec.volumes[] \| select(.name=="cloudinit") \| .cloudInitNoCloud \| keys'` must list `secretRef`. If it lists only `networkData`, apply the current manifests and recreate the VMs |
| `virtctl ssh`: `unable to authenticate, attempted methods [none publickey]` with the correct key | Built-in SSH client of an older `virtctl` (e.g. 1.4 against KubeVirt 1.7) | Add `--local-ssh` (uses your system `ssh`), or install the `virtctl` matching the cluster |
| `/dev/asm/` doesn't exist in the VM | Normal until `prepare-node.sh` creates the `grid` user and re-triggers udev | Check the disks are attached: `ls /dev/disk/by-id/ \| grep virtio-ASM_` (expect 7), then run Part 5.1 |
| VM `ErrorUnschedulable` | Fewer than 2 labelled schedulable workers, CPU Manager missing (`dedicatedCpuPlacement`), or not enough memory | `oc describe vmi`, then fix the label/capacity, or remove dedicated CPU for labs |
| `ClaimMisbound` warnings on `prime-*` PVCs | Normal, short-lived CDI import noise | Ignore if the DataVolume reaches `Succeeded` |
| `dig rac-scan…` fails in the VM (AWS) | VM not using 172.30.100.53 | `cat /etc/resolv.conf`; rerun the `nmcli` runcmd line from the VM manifest |
| cluvfy multicast check fails (AWS) | Overlay not forwarding multicast (it passed on OpenShift 4.21 / OVN layer-2 overlays in testing) | `oc annotate ns oracle-rac k8s.ovn.org/multicast-enabled=true` and recheck |
| cluvfy Node Connectivity FAILED: `PRVG-1172` IP `10.0.2.2` on multiple interfaces, `PRVG-11067` (AWS) | Pod-network masquerade NIC (eth0), same address on every VM | Run cluvfy with `-networks "eth1:10.10.10.0:PUBLIC/eth2:192.168.100.0:cluster_interconnect"` (5.3 step 5). The installer already skips eth0 (*do not use* in `gridsetup-aws.rsp`) |
| cluvfy: `PRVF-4009` user equivalence not set, `PRVG-2019`, `PRKC-1191` | No passwordless SSH between nodes; `sshUserSetup.sh` fails because RHEL images disable SSH password logins | Run `guest/setup-ssh-equivalence.sh <namespace> <domain>` from your workstation (5.3 step 2) |
| cluvfy: `PRVF-7573` sufficient swap size is not available | RHEL guest image has no swap | Current `prepare-node.sh` creates `/swapfile`. For VMs prepared with an older copy: `sed -n '/^# --- Swap/,/^fi$/p' guest/prepare-node.sh \| virtctl ssh --local-ssh -n oracle-rac cloud-user@vm/<vm> -c 'sudo bash -s'` |
| cluvfy: `PRVG-11550` package `cvuqdisk` is missing | Oracle RPM not installed yet | 5.3 step 4 |
| `zsh: no matches found: …/p*_190000_Linux-x86-64.zip` | An old copy loop with an unquoted wildcard; the patch zips are optional and not downloaded | Copy the two required zips by name (5.0) |
| `sudo: /u01/app/oraInventory/orainstRoot.sh: command not found` | `gridSetup.sh` didn't finish, so it never created the root scripts (on racnode2 they appear only after the software is copied there) | Find the reason: `sudo grep -E 'SEVERE\|INS-' /u01/app/oraInventory/logs/GridSetupActions*/gridSetupActions*.log`, fix it, rerun `gridSetup.sh` |
| gridSetup: `[FATAL] [INS-40954] Local node racnode1.us-east-2.compute.internal did not resolve to an IP address` | No reverse DNS for the node IPs, so lookups fall through to the AWS resolver, which invents `ip-10-10-10-11.us-east-2.compute.internal` | Use the current `03-rac-dns.yaml` (it has reverse zones): `oc apply -f manifests/aws/03-rac-dns.yaml && oc rollout restart deploy/rac-dns -n oracle-rac`. Check in the VM: `dig +short -x 10.10.10.11` returns `racnode1.rac.example.com.` (Path A: load `dns/10.10.10.in-addr.arpa.zone`) |
| `root.sh`: `CLSRSC-214: Failed to start the resource 'ohasd'`; journal shows `init.ohasd: … ohasdrun: Permission denied` (as root) | SELinux enforcing: no policy for the unpatched 19.3 base, so `init_t` is denied Clusterware's control files. Confirm with `sudo grep denied /var/log/audit/audit.log \| grep init.ohasd` | On **both** nodes: `sudo setenforce 0 && sudo sed -i 's/^SELINUX=enforcing/SELINUX=permissive/' /etc/selinux/config`, then rerun `sudo /u01/app/19.0.0/grid/root.sh`. It resumes from the failed step |
| `root.sh` rerun prints `CRS-10405: Credential domain already exists` / `CRS-4000: Command Add failed` | A step the first attempt already completed is repeated | Harmless if the run ends with `CLSRSC-325: Configure Oracle Grid Infrastructure for a Cluster ... succeeded` |
| `-executeConfigTools`: `[INS-08102] Unexpected error … transitioning from state 'CRSConfigTools'`, `java.lang.NullPointerException`; stack shows `StorageUtil.<clinit>` | `CV_ASSUME_DISTID` not set in that shell, so the 19.3 verification framework can't identify RHEL 8 | `export CV_ASSUME_DISTID=OEL7.8` and rerun the same command (no assistant ran, so it's safe) |
| `-executeConfigTools`: `[INS-43080] Some of the configuration assistants failed` | Usually only the final `cvu` check, failing Clock Synchronization because the 19.3 CVU looks for `ntpd`, not RHEL 8's `chronyd` | Harmless if `netca` and `asmca` succeeded (see the session log), `chronyc tracking` is synchronised on both nodes, and `crsctl check ctss` says Observer mode |
| `create-db.sh` / DBCA: `[INS-06005] Unable to get SSH connectivity details … NullPointerException` and `[INS-08109] … Could not initialize class oracle.ops.verification.framework.storage.StorageUtil` | DBCA ran without `CV_ASSUME_DISTID` (older `create-db.sh` used `sudo -iu`, whose login shell drops it) | Copy the current `guest/create-db.sh` to racnode1 and rerun. It passes the variable and skips existing disk groups |
| `srvctl` / `sqlplus` / `crsctl`: `command not found` | Run as `cloud-user`, or as `grid`/`oracle` without the kit's login profile | `sudo -iu oracle` (or `sudo -iu grid`). For VMs prepared with an older `prepare-node.sh`, apply the profile section: `sed -n '/^# --- Oracle environment/,/^write_profile oracle/p' guest/prepare-node.sh \| virtctl ssh --local-ssh -n oracle-rac cloud-user@vm/<vm> -c 'sudo bash -s'` |
| `srvctl`: `ORACLE_HOME environment variable is not set` | `srvctl` run through `sudo` without the Oracle environment | Run it as `sudo -u oracle -H env ORACLE_HOME=/u01/app/oracle/product/19.0.0/dbhome_1 …/bin/srvctl …` (or from a `sudo -iu oracle` shell with `ORACLE_HOME` exported) |
| `runInstaller`: `[FATAL] [INS-13013] Target environment does not meet some mandatory requirements` | Expected on the 19.3 base if the failed list has only Clock Synchronization / NTP / `ntpd` checks: the database installer treats them as critical, and RHEL 8 uses `chronyd` | Check the list (5.4), confirm chrony is synced, rerun with `-ignorePrereqFailure`. If anything else is listed, fix that first |
| `runInstaller`: `ERROR: Unable to run the setup script as user (grid). Run the setup script from a location where the Oracle Database software image is owned by user (grid).` | The DB zip was unpacked and `runInstaller` started as `grid` (still in the 5.3 shell). `grid` can write to the DB home through the `oinstall` group, so the unzip doesn't fail | As `cloud-user`: `sudo chown -R oracle:oinstall /u01/app/oracle/product/19.0.0/dbhome_1`, then rerun as `oracle` (`sudo -iu oracle`, `whoami`) |
| `crsctl stat res -t` shows a third `ora.asm` / `ora.OCR.dg` entry `OFFLINE` | Flex ASM's default cardinality is 3, and the cluster has 2 nodes | Normal |
| `unzip` / installer: `Permission denied` in the Grid or DB home | Running as `cloud-user`; the homes belong to `grid` / `oracle` | Switch first: `sudo -iu grid` (5.3) or `sudo -iu oracle` (5.4) |
| `INS-06006 Passwordless SSH connectivity not set up between … [racnode2]` (installer or DBCA), although `ssh racnode2` works | RHEL 8's OpenSSH 8 `scp` rejects the quoted remote paths the 19.3 tools use (`protocol error: filename does not match request`). Typical after removing the `scp` wrapper too early | Put the wrapper back on **both** nodes (5.3 step 1) and keep it while running unpatched 19.3. Test as oracle: `scp "racnode2:'/etc/hostname'" /tmp/x` must succeed |
| `root.sh` prints `ACFS-9459` / ADVM not supported | 19.3 base doesn't recognise the RHEL 8.10 kernel for ACFS | Warning only; this kit doesn't use ACFS. Applying the RU removes it |
| Node evictions during live migration | Migration pause exceeds CSS timeouts | See live migration notes in Part 7 |

---

## 9. Oracle Extended RAC (stretch cluster across sites)

This part stands on its own. It deploys a **2-node Extended (stretch) RAC**: racnode1
at site A, racnode2 at site B, every database extent mirrored by ASM across the two
sites, and a third voting file at a quorum site C. The database stays open if **any
one site** is lost. It uses its own namespace (`oracle-xrac`), manifests
(`manifests/extended/`) and guest scripts, so it can run next to a single-site RAC
from Parts 2–5.

The support and licensing notes in [Part 1](#1-before-you-start) apply here too.
Spreading RAC over two sites doesn't change Oracle's certification position. It
does put more workers in licensing scope: every worker in both sites that can run
a RAC VM.

### 9.1 How it differs from single-site RAC

```
        Site A (zone a)                     Site B (zone b)                 Site C (zone c)
 ┌───────────────────────────┐      ┌───────────────────────────┐      ┌─────────────────┐
 │ worker-a1      worker-a2  │      │ worker-b1      worker-b2  │      │ quorum storage  │
 │ [racnode1]    (migration) │      │ [racnode2]    (migration) │      │  ASM_OCR_Q      │
 │                           │      │                           │      │ (3rd voting     │
 │ site-A storage:           │      │ site-B storage:           │      │  file only)     │
 │  OCR_A DATA_A1/A2 RECO_A1 │      │  OCR_B DATA_B1/B2 RECO_B1 │      └─────────────────┘
 └─────────────┬─────────────┘      └─────────────┬─────────────┘
               └──── public + interconnect: ONE L2 segment across sites ────┘
     Every disk is attached to BOTH VMs. ASM NORMAL redundancy writes each extent
     to failure group SITEA and to failure group SITEB.
```

| | Single-site RAC (Parts 2–5) | Extended RAC (this part) |
|---|---|---|
| VM placement | Any labelled worker, never together | racnode1 pinned to site A, racnode2 to site B (`topology.kubernetes.io/zone`) |
| Storage | One pool/array, EXTERNAL redundancy | One storage class **per site**; ASM NORMAL redundancy mirrors across sites |
| Voting files | 3 disks in one array | One per site A, B, plus a **quorum failure group** at site C |
| ASM reads | Any copy | **Preferred reads**: each node reads its local site's copy |
| Live migration | To any spare labelled worker | Only inside the VM's own site, so each site needs a spare worker |
| Disk groups | `+OCR`, `+DATA`, `+RECO` (7 disks) | Same names, 9 disks: `ASM_OCR_A/B/Q`, `ASM_DATA_A1/A2/B1/B2`, `ASM_RECO_A1/B1` |

What happens when something fails:

| Failure | Voting files left | Result |
|---|---|---|
| Site A (compute + storage) | B + quorum = 2 of 3 | racnode2 keeps running on the SITEB copy |
| Site B (compute + storage) | A + quorum = 2 of 3 | racnode1 keeps running on the SITEA copy |
| Site C (quorum) | A + B = 2 of 3 | No impact |
| Link between sites A and B cut | All 3 still reachable | Clusterware evicts one node; the other carries on |
| One site's storage only | 2 of 3 | Both instances stay up and read the surviving copy; ASM resyncs when it returns |

### 9.2 Requirements

- **Three sites**, each its own failure domain:
  - **AWS:** three availability zones in one region (this kit uses us-east-2a = site A,
    us-east-2b = site B, us-east-2c = site C).
  - **On-prem:** two data centres within Oracle's extended-cluster distance guidelines
    (round-trip interconnect latency well under 1 ms is a good target), plus a small
    third location for quorum.
- **One OpenShift cluster spanning all three sites**, with control-plane nodes spread
  across them so OpenShift itself survives a site loss. AWS multi-AZ installs already
  look like this. For on-prem stretched clusters, check Red Hat's latency requirements
  for etcd.
- **KVM-capable workers, 2 per data site** (4 total), labelled `oracle-rac=true`:
  1 runs the RAC VM, 1 is the in-site live-migration target. With only 1 per site,
  set `evictionStrategy: None` (see 9.7). Site C needs no RAC workers.
- **Storage per site** that supports RWX Block, is reachable from the workers in
  **both** data sites, and is **not** replicated between sites by the array (ASM does
  the mirroring). Site C only needs a small volume (5 GiB).
- OpenShift Virtualization and the OVN layer-2 overlays (no extra operators). The
  overlays tunnel over the cluster network, so public and interconnect are one L2
  segment across sites with no stretched VLANs.
- Oracle software as in [5.0](#50-stage-the-oracle-software-racnode1-only).
- A Red Hat subscription for the RHEL 8 guests (activation key and organization ID).

### 9.3 Prepare the workers in both sites

**AWS** (bare-metal instances; see Path B for why metal is needed):

Find your MachineSet names first. They start with the cluster's infrastructure ID (for
example `ocp-54cnv-rac-metal-us-east-2a` and `ocp-54cnv-worker-us-east-2b`):

```bash
oc get machinesets -n openshift-machine-api \
  -o custom-columns=NAME:.metadata.name,REPLICAS:.spec.replicas,TYPE:.spec.template.spec.providerSpec.value.instanceType,ZONE:.spec.template.spec.providerSpec.value.placement.availabilityZone
```

Site A needs 2 metal workers. If your zone-a metal MachineSet has more and you want to
scale it down, note two things:
- **A scale-down deletes a random machine.** Mark one that isn't running a RAC VM (check with
  `oc get vmi -A -o wide`), so no RAC instance has to be moved:
  `oc annotate machine <machine> -n openshift-machine-api machine.openshift.io/delete-machine=true`
- **If a single-site RAC (Parts 2–5) is also running in zone a, keep its spare worker.** Its two
  VMs need a third node for live migration and drains, so leave site A at 3 in that case. The
  Extended RAC VMs only avoid each other, so they can share nodes with the single-site VMs.

```bash
# Site A: an existing metal MachineSet in zone a, 2 replicas (see the notes above)
oc scale machineset <rac-metal-machineset-zone-a> -n openshift-machine-api --replicas=2

# Site B: a new metal MachineSet cloned from the zone-b worker MachineSet (starts billing).
# PoC on a budget or a tight vCPU quota: 1 x m5zn.metal (48 vCPU / 192 GiB, the smallest and
# cheapest x86 metal type in us-east-2) and evictionStrategy None (9.7 step 4).
manifests/aws/make-metal-machineset.sh <worker-machineset-zone-b> m5.metal 2 00-machineset-metal-site-b.yaml
#   PoC: ... <worker-machineset-zone-b> m5zn.metal 1 00-machineset-metal-site-b.yaml
oc apply -f manifests/aws/00-machineset-metal-site-b.yaml
oc get machines -n openshift-machine-api -w              # 10-20 minutes for metal
```

AWS sets `topology.kubernetes.io/zone` on every node automatically.

**Check your EC2 vCPU quota first.** Standard instance families share one per-region limit
(for example 528 vCPUs). Each `m5.metal` uses 96 and each `m5zn.metal` 48, plus your masters
and workers. A machine over the limit goes to `Failed` with `You have requested more vCPU
capacity than your current vCPU limit`. Machines in `Deleting` still count until AWS finishes
terminating them, which takes several minutes for metal. Failed machines aren't retried:
after freeing capacity, `oc delete machine <failed-machine> -n openshift-machine-api` and
the MachineSet creates a new one. To raise the limit, use AWS Service Quotas ("Running
On-Demand Standard (A, C, D, H, I, M, R, T, Z) instances").

**On-prem:** label the workers with their site; the VMs select on this label:

```bash
oc label node <a1> <a2> oracle-rac=true topology.kubernetes.io/zone=site-a
oc label node <b1> <b2> oracle-rac=true topology.kubernetes.io/zone=site-b
```

Then, in `manifests/extended/06-vm-racnode1.yaml`, change the `# rac-site-zone`
value to `site-a`, and use `SITE_B_ZONE=site-b` when rendering in 9.7.

**Verify** (both): 2 workers per data site, KVM non-zero, SCHEDULABLE true:

```bash
oc get nodes -l oracle-rac=true -o 'custom-columns=NAME:.metadata.name,ZONE:.metadata.labels.topology\.kubernetes\.io/zone,KVM:.status.allocatable.devices\.kubevirt\.io/kvm,SCHEDULABLE:.metadata.labels.kubevirt\.io/schedulable,TAINTS:.spec.taints'
```

Don't taint these nodes (see the note in Part 1).

### 9.4 Create per-site storage

You need three storage classes, `rac-site-a`, `rac-site-b` and `rac-site-quorum`,
each backed by storage that physically lives in that site.

**On-prem (production):** create the three classes with your array vendor's CSI
driver, one array (or array pool) per site. Each class must provide `volumeMode: Block`
with `ReadWriteMany`, be reachable from all RAC workers in both sites (cross-site
FC/iSCSI), and have array-level replication between the sites turned off.

**AWS with ODF (lab only):** pin one Ceph pool to the storage in each zone.

1. Enable the Ceph toolbox and inspect the CRUSH tree:
   ```bash
   oc patch storagecluster ocs-storagecluster -n openshift-storage --type merge -p '{"spec":{"enableCephTools":true}}'
   oc rsh -n openshift-storage deploy/rook-ceph-tools ceph osd tree
   ```
   You should see one bucket per zone, each containing at least one OSD.
2. In `manifests/extended/01-ceph-site-pools-aws.yaml`, set each pool's `crushRoot` to
   the bucket for that zone, then apply:
   ```bash
   oc apply -f manifests/extended/01-ceph-site-pools-aws.yaml
   oc get cephblockpool -n openshift-storage rac-site-a rac-site-b rac-site-quorum   # PHASE Ready
   ```
3. Prove each pool lands in its own zone:
   ```bash
   oc rsh -n openshift-storage deploy/rook-ceph-tools sh -c \
     'for p in rac-site-a rac-site-b rac-site-quorum; do echo "$p -> $(ceph osd map $p probe | sed -E "s/.*acting \(\[([0-9,]+)\].*/osd.\1/")"; done; ceph osd tree'
   ```
   Each pool's OSD must sit under the matching zone bucket in the tree.

The default ODF install on AWS has **one OSD per zone**, so these pools are size 1.
ASM's cross-site mirror is then the only redundancy, and restarting a zone's OSD
takes that site's disks offline until it returns; ASM resyncs them afterwards.
Custom `crushRoot` pools aren't a Red Hat-supported ODF configuration. If a pool
stays in `Failure` with a message about size 1, run
`ceph config set global mon_allow_pool_size_one true` in the toolbox.

### 9.5 Namespace, networks, DNS and shared disks

```bash
oc apply -f manifests/extended/00-namespace.yaml
```

`oc apply -k manifests/extended` (in 9.7) creates the remaining objects in
`oracle-xrac`:

| Object | Details |
|---|---|
| `rac-public`, `rac-private` | OVN layer-2 overlays, MTU 8900, one segment across all zones |
| `rac-dns` | CoreDNS at ClusterIP `172.30.100.54`: `racnode1/2`, `racnode1/2-vip`, `rac-scan` (3 IPs), `-priv` names, plus the reverse zones the installer needs; same addresses as Part 1 |
| 9 PVCs | `asm-ocr-a/b/q`, `asm-data-a1/a2/b1/b2`, `asm-reco-a1/b1`, each on its site's storage class |

To make the RAC public network reachable on your on-prem LAN instead of the overlay,
replace `rac-public` with a Linux-bridge NAD on a VLAN stretched across both sites
(see Path A, A.3).

### 9.6 Boot image and subscription key

The VMs boot from **RHEL 8**, cloned from the boot source that OpenShift
Virtualization imports from `registry.redhat.io` and keeps updated. Check it's ready:

```bash
oc get datasource rhel8 -n openshift-virtualization-os-images \
  -o 'custom-columns=NAME:.metadata.name,READY:.status.conditions[?(@.type=="Ready")].status'   # READY = True
```

If it's missing or not `True`, turn on automatic boot image import and wait a few minutes:

```bash
oc patch hyperconverged kubevirt-hyperconverged -n openshift-cnv --type merge \
  -p '{"spec":{"enableCommonBootImageImport":true}}'
```

The guests also need a **Red Hat subscription** to install packages. Create an
activation key at [console.redhat.com](https://console.redhat.com) → **Inventory** →
**System Configuration** → **Activation Keys**, and note your **organization ID**
(shown on the same page). You'll put both into the VM's cloud-init Secret in the next step.

### 9.7 Create the RAC VMs

1. Edit `manifests/extended/06-vm-racnode1.yaml`:
   - In the **Secret** `racnode1-cloudinit`: your SSH public key (`ssh_authorized_keys`),
     and `activation-key` and `org` under `rh_subscription`.
   - In the **VM**: the site A zone (`# rac-site-zone`, default `us-east-2a`).

   `render-node2.sh` refuses to run while placeholders remain.
2. Render racnode2 for site B and apply everything:
   ```bash
   SITE_B_ZONE=us-east-2b manifests/render-node2.sh extended     # on-prem: SITE_B_ZONE=site-b
   oc apply -k manifests/extended
   oc get pvc -n oracle-xrac                                   # 9 x Bound
   oc get vmi -n oracle-xrac -o wide                           # Running
   ```
3. Check each VM is in its own site:
   ```bash
   for vm in racnode1 racnode2; do
     n=$(oc get vmi $vm -n oracle-xrac -o jsonpath='{.status.nodeName}')
     echo "$vm -> $n ($(oc get node $n -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}'))"
   done
   ```
4. Only 1 RAC worker per site? Disable live migration, since there's no in-site target:
   ```bash
   oc patch vm racnode1 racnode2 -n oracle-xrac --type merge -p '{"spec":{"template":{"spec":{"evictionStrategy":"None"}}}}'
   ```
5. Check inside both VMs:
   ```bash
   virtctl ssh --local-ssh -n oracle-xrac cloud-user@vm/racnode1 \
     -c 'ls /dev/disk/by-id/ | grep -c virtio-ASM_; ip -br a; dig +short rac-scan.rac.example.com; sudo cloud-init status'
   ```
   Expect `9`, eth1 = 10.10.10.11, eth2 = 192.168.100.11, 3 SCAN addresses and `status: done`.
   On racnode2, expect .12 addresses.

### 9.8 Install Oracle

All `virtctl` commands use `-n oracle-xrac`. Copy these files to `/tmp` on **both** VMs:

```bash
for vm in racnode1 racnode2; do
  for f in guest/prepare-node.sh guest/gridsetup-extended.rsp guest/db_install.rsp \
           guest/create-diskgroups-extended.sh guest/create-db.sh; do
    virtctl scp --local-ssh -n oracle-xrac "$f" cloud-user@vm/$vm:/tmp/
  done
  virtctl ssh --local-ssh -n oracle-xrac cloud-user@vm/$vm -c 'chmod +x /tmp/*.sh'
done
```

Edit `/tmp/gridsetup-extended.rsp` on racnode1 and replace the `REPLACE_ME` passwords.

1. **Prepare both nodes** (as root on each):
   ```bash
   sudo GRID_PW='...' ORACLE_PW='...' EXPECTED_ASM_DISKS=9 /tmp/prepare-node.sh && sudo reboot
   ```
2. **Prove cross-site sharing.** Each node writes to the *other* site's disk. Both nodes
   must have finished step 1 (`ls /dev/asm/` shows 9 devices on each).
   ```bash
   racnode1$ echo FROM-A | sudo dd of=/dev/asm/ASM_DATA_B2 bs=512 count=1 oflag=direct conv=sync status=none
   racnode2$ sudo dd if=/dev/asm/ASM_DATA_B2 bs=512 count=1 iflag=direct status=none | head -c 6; echo   # FROM-A
   racnode2$ echo FROM-B | sudo dd of=/dev/asm/ASM_DATA_A2 bs=512 count=1 oflag=direct conv=sync status=none
   racnode1$ sudo dd if=/dev/asm/ASM_DATA_A2 bs=512 count=1 iflag=direct status=none | head -c 6; echo   # FROM-B
   racnode1$ for d in ASM_DATA_A2 ASM_DATA_B2; do sudo dd if=/dev/zero of=/dev/asm/$d bs=1M count=10 oflag=direct status=none; done
   ```
3. **Stage the software** on racnode1 in `/u01/stage`, as in
   [5.0](#50-stage-the-oracle-software-racnode1-only), using `-n oracle-xrac` with `virtctl scp`.
   Then wrap `scp` on **both** nodes and leave it in place while you run the unpatched
   19.3 software (installers and DBCA need it on RHEL 8; see 5.3 step 1):
   ```bash
   sudo mv /usr/bin/scp /usr/bin/scp.orig
   echo '/usr/bin/scp.orig -T "$@"' | sudo tee /usr/bin/scp >/dev/null && sudo chmod 755 /usr/bin/scp
   ```
4. **Install Grid Infrastructure.** On racnode1, switch from `cloud-user` to `grid`
   (`sudo -iu grid`; the unzip and installer must run as grid, see 5.3):
   ```bash
   sudo -iu grid
   export GRID_HOME=/u01/app/19.0.0/grid PATH=/u01/app/19.0.0/grid/bin:$PATH CV_ASSUME_DISTID=OEL7.8
   unzip -q /u01/stage/LINUX.X64_193000_grid_home.zip -d $GRID_HOME

   # The rsp uses quorumFailureGroupNames; confirm your release's template has it
   grep quorumFailureGroupNames $GRID_HOME/install/response/gridsetup.rsp

   exit
   ```
   Then, as in 5.3 steps 2 and 4: on your **workstation** run
   `guest/setup-ssh-equivalence.sh oracle-xrac rac.example.com`, and as `cloud-user`
   install `cvuqdisk` on both nodes. Then on racnode1:
   ```bash
   sudo -iu grid
   export GRID_HOME=/u01/app/19.0.0/grid PATH=/u01/app/19.0.0/grid/bin:$PATH CV_ASSUME_DISTID=OEL7.8
   $GRID_HOME/runcluvfy.sh stage -pre crsinst -n racnode1,racnode2 \
     -networks "eth1:10.10.10.0:PUBLIC/eth2:192.168.100.0:cluster_interconnect" -verbose
   $GRID_HOME/gridSetup.sh -silent -responseFile /tmp/gridsetup-extended.rsp    # -ignorePrereqFailure if needed (see 5.3)
   exit
   ```
   As `cloud-user`, run the root scripts on racnode1 first, then on racnode2:
   ```bash
   sudo /u01/app/oraInventory/orainstRoot.sh
   sudo /u01/app/19.0.0/grid/root.sh
   ```
   Then on racnode1:
   ```bash
   sudo -iu grid
   export GRID_HOME=/u01/app/19.0.0/grid PATH=/u01/app/19.0.0/grid/bin:$PATH CV_ASSUME_DISTID=OEL7.8
   $GRID_HOME/gridSetup.sh -executeConfigTools -silent -responseFile /tmp/gridsetup-extended.rsp   # INS-43080 from cvu/NTP only is expected (see 5.3 step 7)
   crsctl query css votedisk    # 3 voting disks: ASM_OCR_A [OCR], ASM_OCR_B [OCR], ASM_OCR_Q [OCR]
   crsctl stat res -t
   exit
   ```
5. **Install the Database software.** On racnode1, as `oracle` (from `cloud-user`; `exit`
   the grid shell first):
   ```bash
   sudo -iu oracle
   whoami                       # must print: oracle
   export ORACLE_HOME=/u01/app/oracle/product/19.0.0/dbhome_1 CV_ASSUME_DISTID=OEL7.8
   unzip -q /u01/stage/LINUX.X64_193000_db_home.zip -d $ORACLE_HOME
   $ORACLE_HOME/runInstaller -silent -responseFile /tmp/db_install.rsp
   # Expected to stop with INS-13013 on NTP/ntpd checks only: verify as in 5.4, then rerun with -ignorePrereqFailure
   exit
   ```
   As `cloud-user` on both nodes (racnode1 first), run the DB root script (keep the `scp`
   wrapper; DBCA needs it):
   ```bash
   sudo /u01/app/oracle/product/19.0.0/dbhome_1/root.sh
   ```
   With a MOS contract, apply the latest RU as described in
   [Optional: apply the latest Release Update](#optional-apply-the-latest-release-update-mos-contract).
6. **Create the site-mirrored disk groups** (as root on racnode1):
   ```bash
   sudo /tmp/create-diskgroups-extended.sh
   ```
   This creates `+DATA` (SITEA: A1, A2 / SITEB: B1, B2) and `+RECO` (SITEA: A1 / SITEB: B1)
   with NORMAL redundancy and mounts them on both nodes. It also sets
   `asm_preferred_read_failure_groups` (racnode1 → SITEA, racnode2 → SITEB) and
   `failgroup_repair_time=24h`, so a site can be down for up to a day before ASM drops
   its disks. It finishes by listing every disk with its failure group and
   preferred-read flag.
7. **Create the RAC database** (as root on racnode1). +RECO is mirrored, so it has about 100 GB usable:
   ```bash
   sudo SYS_PW='...' TOTAL_MEM_MB=16384 CREATE_DISKGROUPS=no RECO_SIZE_MB=90000 /tmp/create-db.sh
   ```
8. **Create an application service with failover** (as `oracle` on racnode1). Connect
   applications to this service, not to `pdb1` directly. The default `pdb1` service has no
   failover, so sessions on a lost instance just get an error. `app` runs on both
   instances, and with Transparent Application Failover (TAF), OCI clients such as
   SQL*Plus reconnect to the surviving instance by themselves. A `SELECT` that was running
   continues where it stopped; an open transaction is rolled back and must be retried.
   ```bash
   sudo -iu oracle
   srvctl add service -db orcl -service app -pdb pdb1 -preferred orcl1,orcl2 \
     -failovertype SELECT -failovermethod BASIC -failoverretry 30 -failoverdelay 5 \
     -notification TRUE -clbgoal SHORT -rlbgoal SERVICE_TIME
   srvctl start service -db orcl -service app
   srvctl status service -db orcl -service app      # running on instance(s) orcl1,orcl2
   exit
   ```
   For Java or .NET applications that need in-flight transactions replayed too, use
   Application Continuity instead (`-failovertype TRANSACTION -commit_outcome TRUE`, or
   `AUTO` for Transparent Application Continuity) with the replay-capable driver.
9. **Validate** (as `oracle` on racnode1; as `cloud-user`, `srvctl` and `sqlplus` are
   `command not found`):
   ```bash
   sudo -iu oracle
   srvctl status database -d orcl -v
   srvctl status service -db orcl -service app      # running on instance(s) orcl1,orcl2
   sqlplus system/<pw>@//rac-scan.rac.example.com:1521/app <<< \
     "select inst_id, instance_name, host_name from gv\$instance;"     # 2 rows, one per site
   exit
   ```

### 9.9 Test site failures

The `ALTER DISKGROUP` and `select` statements run in an ASM SQL*Plus session as `grid` on
racnode1. The `grid` login profile already sets `ORACLE_SID` to the local ASM instance
(`+ASM1` on racnode1):

```bash
virtctl ssh --local-ssh -n oracle-xrac cloud-user@vm/racnode1     # from your workstation
sudo -iu grid
sqlplus / as sysasm
```

Check the disks before and after each test (all 9 `ONLINE` to start: 4 SITEA, 4 SITEB,
1 QUORUM):

```sql
select failgroup, path, mode_status from v$asm_disk order by 1;
```

`exit` leaves SQL*Plus. Back in the `grid` shell, `crsctl stat res -t` and
`crsctl query css votedisk` show resources and voting files. `virtctl` commands run on your
workstation, and the `ip link` commands as `cloud-user` inside the VM named in the table.
While testing, keep the database alert log open in a second session:
`sudo tail -f /u01/app/oracle/diag/rdbms/orcl/orcl1/trace/alert_orcl1.log`.

| Test | How | Expected |
|---|---|---|
| Site B compute loss | `virtctl stop racnode2 -n oracle-xrac --force --grace-period 0` | racnode1's instance stays open, but work that needs cluster-wide locks **pauses for about 30 seconds** until racnode2 is evicted (see below). `orcl1` then recovers racnode2's redo in under a second, and `racnode2-vip` and its SCAN VIP move to racnode1. Sessions that were on `orcl2` fail over to `orcl1` if they use the `app` service, and get an error if they use `pdb1`. racnode2 restarts on its own (the VM keeps `runStrategy: Always`) and rejoins after 2–3 minutes |
| Site B storage loss (simulated in ASM) | `ALTER DISKGROUP DATA OFFLINE DISKS IN FAILGROUP SITEB;` then the same for `RECO` and `OCR` | Both instances stay open; SITEB disks show `OFFLINE`; `crsctl query css votedisk` shows 2 |
| Site B storage returns | `ALTER DISKGROUP DATA ONLINE DISKS IN FAILGROUP SITEB;` (and RECO, OCR) | Fast mirror resync copies only the changed extents (watch `v$asm_operation`); 3 voting disks again |
| Whole site B lost | Both tests above together | racnode1 runs on SITEA + quorum |
| Quorum site lost | `ALTER DISKGROUP OCR OFFLINE DISKS IN FAILGROUP QUORUM;` | No impact; 2 voting files left. Bring it back with `ONLINE DISKS IN FAILGROUP QUORUM` |
| Inter-site interconnect cut | inside racnode2: `sudo ip link set eth2 down` | One node is evicted after ~30s, the other survives; restore with `ip link set eth2 up` and restart CRS on the evicted node |

To test a *real* storage outage, take that site's array (or, in the ODF lab, that zone's
OSD) offline during a maintenance window. ASM reacts the same way as in the simulation.

**Why a node loss causes a pause.** A hard kill gives no warning, so Clusterware can't tell
a dead node from a slow one until racnode2 has missed network heartbeats for
`misscount` seconds (30 by default; `crsctl get css misscount`). Until then, the surviving
instance holds back any work that needs cluster-wide locks, so queries and new connections
seem to hang. racnode1's Clusterware alert log
(`/u01/app/grid/diag/crs/racnode1/crs/trace/alert.log`) shows the countdown:
`CRS-1612` (50%), `CRS-1611` (75%), `CRS-1610` (90%), then `CRS-1632 Node racnode2 is being
removed`. Right after that, `orcl1`'s alert log shows `Reconfiguration started`, `Beginning
instance recovery of 1 threads` and `Completed instance recovery`, and the instance never
leaves `OPEN`. A planned stop with `sudo /u01/app/19.0.0/grid/bin/crsctl stop crs` on the
node tells the cluster first, so there's no pause. Don't lower `misscount` to shorten the window:
short network hiccups between the sites would then evict healthy nodes.

**Watching it happen.** Open two SSH sessions on racnode1 and start this loop in each. It
keeps one database session open and prints the time and the instance once a second:

```bash
sudo -iu oracle
( while true; do
    echo "select to_char(systimestamp,'HH24:MI:SS') at, sys_context('userenv','instance_name') inst from dual;"
    sleep 1
  done ) | sqlplus -S system/<pw>@//rac-scan.rac.example.com:1521/app
```

The SCAN spreads connections across the instances, so restart a loop until one shows
`orcl1` and the other `orcl2`. Then, from your workstation, run
`virtctl stop racnode2 -n oracle-xrac --force --grace-period 0`. Expected:

- **Loop on `orcl1`:** stops printing for about 30 seconds, then continues on `orcl1`.
- **Loop on `orcl2`:** stops for about 30 seconds plus the reconnect, then continues on
  **`orcl1`** with no error. That's TAF moving the session.

With `/pdb1` instead of `/app` in the loop, the `orcl2` loop ends with `ORA-03113: end-of-file
on communication channel` instead. To confirm sessions failed over, as `system` on racnode1:

```sql
select inst_id, username, failover_type, failover_method, failed_over
  from gv$session where username = 'SYSTEM';     -- FAILED_OVER = YES on the moved session
```

### 9.10 Operating an Extended RAC

- **Maintenance and OpenShift upgrades:** a drained worker's RAC VM live-migrates to the
  spare worker **in the same site**. Without a spare (1 worker per site), stop CRS on that
  node (as `cloud-user`: `sudo /u01/app/19.0.0/grid/bin/crsctl stop crs`), stop the VM,
  drain, then start it again.
- **Latency:** check the interconnect between sites with
  `ping -M do -s 8872 -c 20 racnode2-priv` (racnode1 → racnode2). On AWS, sub-millisecond
  RTT between AZs is typical. Higher latency slows every commit and cache transfer.
- **After a site outage:** when the storage returns, ASM resyncs it automatically if the
  outage was shorter than `failgroup_repair_time` (24h). If it was longer, ASM has
  dropped those disks; add them back with
  `ALTER DISKGROUP DATA ADD FAILGROUP SITEB DISK '/dev/asm/ASM_DATA_B1','/dev/asm/ASM_DATA_B2';`
  and the equivalent for RECO.
- **Storage in production:** use site-local arrays (9.4 on-prem). The ODF single-OSD
  pools are for learning the procedure only.
- **Backups and DR:** Extended RAC protects against losing a site within metro distance.
  Keep RMAN backups. For regional disasters, add Data Guard to a remote site.
- **Native "Extended Cluster" mode:** Grid Infrastructure 12.2+ also has a site-aware
  mode (`oracle.install.crs.config.configureAsExtendedCluster=true`, `…sites=`, and node
  entries of the form `node:vip:HUB:site`). This kit uses the classic layout (a standard
  cluster with per-site failure groups, a quorum failure group and preferred reads),
  because it works with the same silent install as the rest of the kit. To use native
  mode, start from `$GRID_HOME/install/response/gridsetup.rsp` for your release.

### 9.11 Troubleshooting Extended RAC

| Symptom | Cause | Fix |
|---|---|---|
| VM Pending: `didn't match Pod's node affinity/selector` | No schedulable `oracle-rac=true` worker in that VM's zone | Check the 9.3 verification output; on-prem, check the `topology.kubernetes.io/zone` labels |
| After force-stopping one VM, the database on the other seems down: queries hang, connections fail or drop | The first ~30 seconds are expected: the cluster waits `misscount` before evicting a node that died without warning. Dropped sessions were on the lost instance and connected without a failover service | Check the instance never left `OPEN` (`select instance_name, status, startup_time from gv$instance;`) and look for `CRS-1632` in the Clusterware alert log. Connect applications to the `app` service (9.8 step 8). See "Why a node loss causes a pause" in 9.9 |
| `srvctl status service -db orcl -service app`: `PRCR-1001 ... does not exist` | Database created before the kit added the service | Create it as in 9.8 step 8 |
| Both VMs try to run in the same zone | racnode2 rendered without `SITE_B_ZONE` | `grep rac-site-zone manifests/extended/07-vm-racnode2.yaml`, re-render, re-apply |
| Metal machine `Failed`: `You have requested more vCPU capacity than your current vCPU limit of N` | EC2 per-region vCPU quota for standard instances (machines still `Deleting` count too) | Wait for deletions to finish or use a smaller metal type (`m5zn.metal`, 48 vCPU), then delete the failed machine so it's recreated. See 9.3 |
| PVCs on `rac-site-*` stay Pending | Pool missing, wrong `crushRoot`, or pool in `Failure` | `oc describe pvc …`; `oc get cephblockpool -n openshift-storage`; in the toolbox: `ceph osd pool ls detail` |
| A site's disks keep going OFFLINE in ASM | Size-1 ODF pool: that zone's OSD restarted | Expected in the lab; ASM resyncs when the OSD is back. In production use site-local arrays |
| `gridSetup.sh` rejects `quorumFailureGroupNames` | Parameter name differs in your release | Use the parameter names from `$GRID_HOME/install/response/gridsetup.rsp` |
| `crsctl query css votedisk` shows only 2 | Quorum disk missing or offline | `select path, failgroup, failgroup_type, mode_status from v$asm_disk where failgroup='QUORUM';` |
| Reads cross sites (slow) | Preferred reads not set | In ASM: `select inst_id, value from gv$parameter where name='asm_preferred_read_failure_groups';` and rerun the `ALTER SYSTEM` lines from `create-diskgroups-extended.sh` |
| `prepare-node.sh`: `expected 7 ASM disks, found 9` | Script run without the Extended setting | Rerun with `EXPECTED_ASM_DISKS=9` |

---

## 10. Repository layout

```
manifests/
  00-namespace.yaml                  namespace (all paths)
  01-nncp-bridges.yaml               host Linux bridges via NMState (Path A)
  02-network-attachments.yaml        Multus bridge networks (Path A)
  03-storageclass-odf-rac.yaml       ODF RBD class for multi-writer ASM disks (all paths using ODF)
  04-shared-asm-pvcs.yaml            7 shared RWX Block PVCs (all paths)
  06-vm-racnode1.yaml                cloud-init Secret + RAC VM, boots RHEL 8 (Path A)
  07-vm-racnode2.yaml                generated: render-node2.sh
  render-node2.sh                    renders node 2 from node 1 (`render-node2.sh`, `… aws`, or `SITE_B_ZONE=… … extended`)
  aws/
    make-metal-machineset.sh         generates 00-machineset-metal.yaml: labelled, untainted (Path B)
    02-network-attachments-ovn-l2.yaml  OVN layer-2 overlays (Paths B, C)
    03-rac-dns.yaml                  CoreDNS serving the RAC zone (Paths B, C)
    06-vm-racnode1.yaml              cloud-init Secret + RAC VM, AWS variant (Paths B, C)
    07-vm-racnode2.yaml              generated: render-node2.sh aws
    kustomization.yaml               oc apply -k manifests/aws (Path B)
  aws-nonmetal/
    kustomization.yaml               Path B VMs resized to 4 vCPU / 16 GiB (Path C)
  extended/                          Extended RAC (Part 9), namespace oracle-xrac
    00-namespace.yaml                namespace
    01-ceph-site-pools-aws.yaml      per-zone Ceph pools + rac-site-a/b/quorum storage classes (AWS/ODF lab)
    02-network-attachments-ovn-l2.yaml  public/interconnect overlays spanning all zones
    03-rac-dns.yaml                  CoreDNS at 172.30.100.54
    04-shared-asm-pvcs.yaml          9 shared disks, each on its site's storage class
    06-vm-racnode1.yaml              cloud-init Secret + RAC VM pinned to site A
    07-vm-racnode2.yaml              generated: SITE_B_ZONE=... render-node2.sh extended
    kustomization.yaml               oc apply -k manifests/extended
guest/
  prepare-node.sh                    users, groups, /u01, udev check (all paths)
  gridsetup.rsp                      Grid 19c response file (Path A)
  gridsetup-aws.rsp                  Grid 19c response file, eth1/eth2 layout (Paths B, C)
  gridsetup-extended.rsp             Grid 19c response file: +OCR with SITEA/SITEB/QUORUM failure groups (Part 9)
  create-diskgroups-extended.sh      site-mirrored +DATA/+RECO, preferred reads, repair times (Part 9)
  db_install.rsp                     DB 19c software-only response file (all paths)
  create-db.sh                       +DATA/+RECO and RAC CDB via dbca (all paths)
ansible/                             Extended RAC on AWS, automated end to end (see ansible/README.md)
  site.yml                           playbooks/platform.yml + playbooks/oracle.yml
dns/
  rac.example.com.zone               forward DNS records for Path A
  10.10.10.in-addr.arpa.zone         reverse DNS records for Path A (required by the installer)
```
