#!/usr/bin/env bash
# Extended RAC only. Run as root on racnode1 AFTER Grid Infrastructure is installed
# and BEFORE create-db.sh (which you then run with CREATE_DISKGROUPS=no).
#   sudo ./create-diskgroups-extended.sh
#
# Creates +DATA and +RECO with NORMAL redundancy and one failure group per site,
# mounts them on both nodes, sets ASM preferred reads so each node reads from its
# own site, and gives a whole site 24h to come back before ASM drops its disks.
set -euo pipefail

GRID_HOME=/u01/app/19.0.0/grid
SITEA_NODE=${SITEA_NODE:-racnode1}
SITEB_NODE=${SITEB_NODE:-racnode2}

ASM_SID=$(pgrep -a -f 'asm_pmon_\+ASM' | sed -E 's/.*asm_pmon_//' | head -1)
[[ -n "$ASM_SID" ]] || { echo "ERROR: no local ASM instance running" >&2; exit 1; }

asmsql() {
  sudo -u grid -H env ORACLE_HOME="$GRID_HOME" ORACLE_SID="$ASM_SID" \
    "$GRID_HOME/bin/sqlplus" -S -L / as sysasm
}

# Safe to rerun: skip disk groups that already exist
existing=$(asmsql <<'SQL' | tr -s '[:space:]' ' '
set heading off feedback off pagesize 0
select name from v$asm_diskgroup;
SQL
)
has_dg() { [[ " $existing " == *" $1 "* ]]; }

{
  echo "whenever sqlerror exit failure"
  echo "set echo on"
  has_dg DATA || cat <<'SQL'
CREATE DISKGROUP DATA NORMAL REDUNDANCY
  FAILGROUP SITEA DISK '/dev/asm/ASM_DATA_A1', '/dev/asm/ASM_DATA_A2'
  FAILGROUP SITEB DISK '/dev/asm/ASM_DATA_B1', '/dev/asm/ASM_DATA_B2'
  ATTRIBUTE 'au_size'='4M', 'compatible.asm'='19.0.0.0.0', 'compatible.rdbms'='19.0.0.0.0';
SQL
  has_dg RECO || cat <<'SQL'
CREATE DISKGROUP RECO NORMAL REDUNDANCY
  FAILGROUP SITEA DISK '/dev/asm/ASM_RECO_A1'
  FAILGROUP SITEB DISK '/dev/asm/ASM_RECO_B1'
  ATTRIBUTE 'au_size'='4M', 'compatible.asm'='19.0.0.0.0', 'compatible.rdbms'='19.0.0.0.0';
SQL
  cat <<'SQL'
-- Repair timers are ALTER-only (ORA-15237 if passed to CREATE DISKGROUP).
ALTER DISKGROUP DATA SET ATTRIBUTE 'disk_repair_time'='24h';
ALTER DISKGROUP DATA SET ATTRIBUTE 'failgroup_repair_time'='24h';
ALTER DISKGROUP RECO SET ATTRIBUTE 'disk_repair_time'='24h';
ALTER DISKGROUP RECO SET ATTRIBUTE 'failgroup_repair_time'='24h';
-- +OCR was created by the installer with compatible.rdbms=10.1; failgroup_repair_time
-- needs >= 11.1 (ORA-15283). Raising it is one-way, which is fine on a 19c-only cluster.
ALTER DISKGROUP OCR SET ATTRIBUTE 'compatible.rdbms'='19.0.0.0.0';
ALTER DISKGROUP OCR SET ATTRIBUTE 'failgroup_repair_time'='24h';
SQL
} | asmsql

# CREATE DISKGROUP mounts only on the local node
for dg in DATA RECO; do
  if sudo -u grid -H env ORACLE_HOME="$GRID_HOME" "$GRID_HOME/bin/srvctl" status diskgroup -diskgroup "$dg" \
       | grep -q "running on nodes:.*\b$SITEB_NODE\b"; then
    echo "$dg already mounted on $SITEB_NODE"
  else
    sudo -u grid -H env ORACLE_HOME="$GRID_HOME" "$GRID_HOME/bin/srvctl" start diskgroup -diskgroup "$dg" -node "$SITEB_NODE"
  fi
done

# Preferred reads: each ASM instance reads from the failure group in its own site
inst_on() {  # ASM instance name running on host $1
  asmsql <<SQL | tr -d '[:space:]'
set heading off feedback off pagesize 0
select instance_name from gv\$instance where host_name like '$1%';
SQL
}
ASM_A=$(inst_on "$SITEA_NODE"); ASM_B=$(inst_on "$SITEB_NODE")
[[ -n "$ASM_A" && -n "$ASM_B" ]] || { echo "ERROR: could not map ASM instances to nodes" >&2; exit 1; }

asmsql <<SQL
whenever sqlerror exit failure
ALTER SYSTEM SET asm_preferred_read_failure_groups='DATA.SITEA','RECO.SITEA','OCR.SITEA' SCOPE=BOTH SID='$ASM_A';
ALTER SYSTEM SET asm_preferred_read_failure_groups='DATA.SITEB','RECO.SITEB','OCR.SITEB' SCOPE=BOTH SID='$ASM_B';
set linesize 160 pagesize 100
col diskgroup format a8
col failgroup format a8
col path format a24
select g.name diskgroup, d.failgroup, d.failgroup_type, d.path, d.mode_status, d.preferred_read
  from v\$asm_disk d join v\$asm_diskgroup g on d.group_number = g.group_number
 order by 1, 2, 4;
SQL

echo "Done: +DATA and +RECO mirrored across SITEA/SITEB; preferred reads set ($ASM_A -> SITEA, $ASM_B -> SITEB)."
