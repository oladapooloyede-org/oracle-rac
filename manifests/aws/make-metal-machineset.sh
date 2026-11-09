#!/usr/bin/env bash
# Writes 00-machineset-metal.yaml: a bare-metal MachineSet for the RAC workers,
# cloned from one of the cluster's existing worker MachineSets.
#   ./make-metal-machineset.sh [source-machineset] [instance-type] [replicas] [output-file]
# Review the output, then: oc apply -f 00-machineset-metal.yaml   (starts billing!)
#
# The machines get the oracle-rac=true label and NO taint. A NoSchedule taint
# would also block virt-handler and the ODF CSI node plugins, leaving the
# nodes unable to run VMs or attach disks. The label + VM nodeSelector is
# enough to confine the RAC VMs (and Oracle licensing) to these nodes.
set -euo pipefail
cd "$(dirname "$0")"

SRC=${1:-$(oc get machineset -n openshift-machine-api -o jsonpath='{.items[0].metadata.name}')}
TYPE=${2:-m5.metal}
REPLICAS=${3:-3}
OUT=${4:-00-machineset-metal.yaml}
NAME="${SRC%-worker-*}-rac-metal-${SRC#*-worker-}"

oc get machineset "$SRC" -n openshift-machine-api -o json | jq \
  --arg name "$NAME" --arg type "$TYPE" --argjson replicas "$REPLICAS" '
  del(.status, .metadata.uid, .metadata.resourceVersion, .metadata.generation,
      .metadata.creationTimestamp, .metadata.annotations, .metadata.managedFields)
  | .metadata.name = $name
  | .spec.replicas = $replicas
  | .spec.selector.matchLabels["machine.openshift.io/cluster-api-machineset"] = $name
  | .spec.template.metadata.labels["machine.openshift.io/cluster-api-machineset"] = $name
  | .spec.template.spec.providerSpec.value.instanceType = $type
  | .spec.template.spec.metadata.labels = {"oracle-rac": "true"}
  | del(.spec.template.spec.taints)
  ' > "$OUT"   # JSON; oc reads it like YAML

echo "wrote $OUT ($NAME, $REPLICAS x $TYPE)"
