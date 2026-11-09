#!/usr/bin/env bash
# Run on racnode1 AFTER Grid and DB software are installed.
#   SYS_PW='...' [TOTAL_MEM_MB=16384] [CREATE_DISKGROUPS=yes] ./create-db.sh   (use 6144 on 16Gi VMs)
#   Extended RAC: run create-diskgroups-extended.sh first, then CREATE_DISKGROUPS=no RECO_SIZE_MB=90000
#   (mirrored +RECO has ~100 GB usable; the default 150000 fits the 200 GB EXTERNAL +RECO)
set -euo pipefail
: "${SYS_PW:?set SYS_PW}"
TOTAL_MEM_MB=${TOTAL_MEM_MB:-16384}
CREATE_DISKGROUPS=${CREATE_DISKGROUPS:-yes}
RECO_SIZE_MB=${RECO_SIZE_MB:-150000}

GRID_HOME=/u01/app/19.0.0/grid
DB_HOME=/u01/app/oracle/product/19.0.0/dbhome_1

# Run Oracle tools as grid/oracle with an explicit environment. CV_ASSUME_DISTID is
# required on RHEL 8 with the 19.3 base: without it, dbca/asmca crash with
# "Could not initialize class oracle.ops.verification.framework.storage.StorageUtil"
# (and an INS-06005 SSH NullPointerException). A login shell (sudo -i) would drop it.
as_grid()   { sudo -u grid   -H env CV_ASSUME_DISTID=OEL7.8 ORACLE_HOME="$GRID_HOME" "$@"; }
as_oracle() { sudo -u oracle -H env CV_ASSUME_DISTID=OEL7.8 ORACLE_HOME="$DB_HOME"  "$@"; }
# crsctl exits 0 even for a missing resource (CRS-2613), so check its output instead
dg_exists() { "$GRID_HOME/bin/crsctl" stat res "ora.$1.dg" 2>/dev/null | grep -q "^NAME=ora.$1.dg"; }

# 1. DATA and RECO disk groups (as grid). EXTERNAL redundancy: the storage
#    layer (Ceph 3x replication or SAN RAID) already protects the data.
#    Skips any disk group that already exists, so the script can be re-run.
if [[ "$CREATE_DISKGROUPS" == yes ]]; then
  for dg in DATA RECO; do
    if dg_exists "$dg"; then echo "Disk group +$dg already exists, skipping"; continue; fi
    as_grid "$GRID_HOME/bin/asmca" -silent -createDiskGroup \
      -diskGroupName "$dg" -diskList "/dev/asm/ASM_${dg}1,/dev/asm/ASM_${dg}2" \
      -redundancy EXTERNAL -au_size 4 \
      -compatible.asm 19.0.0.0.0 -compatible.rdbms 19.0.0.0.0
  done
fi

# 2. RAC CDB with one PDB (as oracle). Takes 20-40 minutes.
as_oracle "$DB_HOME/bin/dbca" -silent -createDatabase \
  -templateName General_Purpose.dbc \
  -gdbName orcl -sid orcl \
  -databaseConfigType RAC -nodelist racnode1,racnode2 \
  -createAsContainerDatabase true -numberOfPDBs 1 -pdbName pdb1 \
  -sysPassword "$SYS_PW" -systemPassword "$SYS_PW" -pdbAdminPassword "$SYS_PW" \
  -storageType ASM -datafileDestination +DATA \
  -recoveryAreaDestination +RECO -recoveryAreaSize "$RECO_SIZE_MB" \
  -enableArchive true -useOMF true \
  -characterSet AL32UTF8 -nationalCharacterSet AL16UTF16 \
  -totalMemory "$TOTAL_MEM_MB" -redoLogFileSize 1024 \
  -emConfiguration NONE

as_oracle "$DB_HOME/bin/srvctl" status database -d orcl -v
