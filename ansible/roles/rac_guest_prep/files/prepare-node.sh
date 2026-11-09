#!/usr/bin/env bash
# Run as root on EVERY RAC node after the first boot (cloud-init finished).
#   sudo GRID_PW='...' ORACLE_PW='...' [EXPECTED_ASM_DISKS=7] ./prepare-node.sh
#   (Extended RAC: EXPECTED_ASM_DISKS=9)
#   SELINUX_MODE=permissive (default) | enforcing   - see the SELinux section below
# The oracle-database-preinstall-19c RPM (installed by cloud-init) already
# created the oracle user, the oinstall/dba/... groups, sysctl and limits.
set -euo pipefail

: "${GRID_PW:?set GRID_PW}"
: "${ORACLE_PW:?set ORACLE_PW}"

# --- Groups and grid user (role separation) ---
for g in asmadmin:54327 asmdba:54328 asmoper:54329; do
  getent group "${g%%:*}" >/dev/null || groupadd -g "${g##*:}" "${g%%:*}"
done
id grid &>/dev/null || useradd -u 54331 -g oinstall -G asmadmin,asmdba,asmoper,dba,racdba grid
usermod -a -G asmdba oracle
echo "grid:${GRID_PW}"     | chpasswd
echo "oracle:${ORACLE_PW}" | chpasswd

# Same limits the preinstall RPM gives oracle
sed 's/^oracle/grid/' /etc/security/limits.d/oracle-database-preinstall-19c.conf \
  > /etc/security/limits.d/grid.conf

# --- Directory layout on node-local /u01 ---
mkdir -p /u01/app/19.0.0/grid /u01/app/grid /u01/app/oraInventory \
         /u01/app/oracle/product/19.0.0/dbhome_1
# Only the software tree: leave other /u01 content (e.g. /u01/stage, which cloud-user
# must still be able to copy into) with its own owner.
chown grid:oinstall /u01
chown -R grid:oinstall /u01/app
chown -R oracle:oinstall /u01/app/oracle
chmod -R 775 /u01/app

# --- Swap (RHEL guest images ship without any) ---
# Oracle: RAM <= 2 GB -> 1.5x RAM; 2-16 GB -> = RAM; > 16 GB -> 16 GB (cluvfy PRVF-7573)
ram_mb=$(( $(awk '/^MemTotal/ {print $2}' /proc/meminfo) / 1024 ))
if   (( ram_mb <= 2048 ));  then need_mb=$(( ram_mb * 3 / 2 ))
elif (( ram_mb <= 16384 )); then need_mb=$ram_mb
else                             need_mb=16384; fi
have_mb=$(( $(awk '/^SwapTotal/ {print $2}' /proc/meminfo) / 1024 ))
if (( have_mb < need_mb )); then
  if [[ ! -e /swapfile ]]; then
    echo "Creating ${need_mb} MB /swapfile (have ${have_mb} MB swap)"
    dd if=/dev/zero of=/swapfile bs=1M count="$need_mb" status=none   # not fallocate: swap needs real blocks
  fi
  chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap defaults 0 0' >> /etc/fstab
fi

# --- SELinux ---
# The unpatched 19.3 base ships no SELinux policy for EL8. In enforcing mode, systemd's
# init.ohasd (domain init_t) is denied its own control files (/etc/oracle/scls_scr/...,
# /var/tmp/.oracle/npohasd) and root.sh fails with CLSRSC-214 "Failed to start the
# resource 'ohasd'". Permissive still logs violations but doesn't block. Keep
# SELINUX_MODE=enforcing only if you install with a recent 19c RU and have verified it.
if [[ "${SELINUX_MODE:-permissive}" == permissive ]]; then
  setenforce 0 2>/dev/null || true
  sed -i 's/^SELINUX=enforcing/SELINUX=permissive/' /etc/selinux/config
fi

# --- Oracle environment for grid and oracle (login shells: sudo -iu grid|oracle) ---
# Without it, srvctl/sqlplus/crsctl are "command not found" or complain that
# ORACLE_HOME isn't set. SIDs follow the node number: racnode1 -> +ASM1 / orcl1.
node_no=$(hostname -s | grep -o '[0-9]*$')
write_profile() {  # write_profile <user> <oracle_base> <oracle_home> <sid>
  local f="/home/$1/.bash_profile"
  sed -i '/^# >>> oracle-rac kit/,/^# <<< oracle-rac kit/d' "$f"
  cat >> "$f" <<PROFILE
# >>> oracle-rac kit
export ORACLE_BASE=$2
export ORACLE_HOME=$3
export ORACLE_SID=$4
export PATH=\$ORACLE_HOME/bin:\$PATH
export CV_ASSUME_DISTID=OEL7.8   # needed by the unpatched 19.3 tools on RHEL 8
# <<< oracle-rac kit
PROFILE
  chown "$1":oinstall "$f"
}
write_profile grid   /u01/app/grid   /u01/app/19.0.0/grid                      "+ASM${node_no}"
write_profile oracle /u01/app/oracle /u01/app/oracle/product/19.0.0/dbhome_1   "orcl${node_no}"

# --- Interconnect names (not in DNS) ---
grep -q racnode1-priv /etc/hosts || cat >>/etc/hosts <<'EOF'
192.168.100.11 racnode1-priv
192.168.100.12 racnode2-priv
EOF

# --- Clusterware best practice settings ---
# Disable transparent hugepages (Oracle recommendation)
grubby --update-kernel=ALL --args="transparent_hugepage=never"
# NOZEROCONF avoids the 169.254/16 route clashing with HAIP
grep -q NOZEROCONF /etc/sysconfig/network || echo "NOZEROCONF=yes" >> /etc/sysconfig/network
# With chrony running, Clusterware's CTSS stays in observer mode (expected).
# Point /etc/chrony.conf at your NTP servers; both nodes must use the same source.
systemctl enable --now chronyd
chronyc tracking

# --- ASM disks ---
udevadm control --reload-rules
udevadm trigger --type=devices --action=change
sleep 2
echo "ASM disks visible on $(hostname):"
ls -l /dev/asm/
expected=${EXPECTED_ASM_DISKS:-7}
found=$(ls /dev/asm/ | wc -l)
[[ "$found" -eq "$expected" ]] || { echo "ERROR: expected $expected ASM disks, found $found"; exit 1; }

echo "Done. Reboot once to apply transparent_hugepage=never."
