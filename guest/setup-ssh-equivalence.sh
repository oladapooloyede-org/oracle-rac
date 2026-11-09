#!/usr/bin/env bash
# Run on your WORKSTATION (not in a VM), from the kit's root folder:
#   guest/setup-ssh-equivalence.sh [namespace] [domain]
#   e.g. guest/setup-ssh-equivalence.sh oracle-rac rac.example.com
#        guest/setup-ssh-equivalence.sh oracle-xrac rac.example.com   (Extended RAC)
#
# Sets up passwordless SSH ("user equivalence") between racnode1 and racnode2 for the
# grid and oracle users, which the Oracle installers require.
#
# Replaces sshUserSetup.sh, which needs SSH password logins to copy keys between
# nodes. RHEL cloud images disable those (PasswordAuthentication no), so it fails
# with PRVF-4009 / PRVG-2019. This script moves the public keys through virtctl and
# cloud-user's sudo instead. Safe to re-run.
set -euo pipefail

NS=${1:-oracle-rac}
DOMAIN=${2:-rac.example.com}
NODES=(racnode1 racnode2)
USERS=(grid oracle)

vssh() {  # vssh <vm> <command>   (stdin is passed through)
  virtctl ssh --local-ssh -n "$NS" -t "-o LogLevel=ERROR" "cloud-user@vm/$1" -c "$2" \
    2> >(grep -v -e 'client virtctl' -e 'Version:' >&2)
}

for u in "${USERS[@]}"; do
  echo "== $u"
  # 1. a key pair for the user on every node
  for n in "${NODES[@]}"; do
    vssh "$n" "sudo -u $u bash -c 'mkdir -p ~/.ssh && chmod 700 ~/.ssh && { [ -f ~/.ssh/id_rsa ] || ssh-keygen -q -t rsa -b 3072 -N \"\" -f ~/.ssh/id_rsa; }'" </dev/null
  done

  # 2. collect all public keys
  keys=""
  for n in "${NODES[@]}"; do
    keys+="$(vssh "$n" "sudo -u $u cat ~$u/.ssh/id_rsa.pub" </dev/null)"$'\n'
  done

  # 3. authorize every key on every node, and trust every node's host keys
  #    (by name and by IP, so ssh never prints a first-contact warning that
  #    could confuse the installer's checks)
  hosts="${NODES[*]}"
  for n in "${NODES[@]}"; do hosts+=" $n.$DOMAIN"; done
  for n in "${NODES[@]}"; do
    printf '%s' "$keys" | vssh "$n" "sudo -u $u bash -c 'cat >> ~/.ssh/authorized_keys && sort -u -o ~/.ssh/authorized_keys ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys && ssh-keyscan -T 5 $hosts \$(getent ahostsv4 $hosts | cut -d\" \" -f1 | sort -u) 2>/dev/null >> ~/.ssh/known_hosts && sort -u -o ~/.ssh/known_hosts ~/.ssh/known_hosts'"
  done

  # 4. prove it: every node reaches every node by short and full name, without a password
  for n in "${NODES[@]}"; do
    for h in $hosts; do
      out=$(vssh "$n" "sudo -u $u ssh -o BatchMode=yes -o ConnectTimeout=5 $h hostname" </dev/null 2>&1) \
        && echo "  $u@$n -> $h: ok ($out)" \
        || { echo "  $u@$n -> $h: FAILED: $out" >&2; exit 1; }
    done
  done
done
echo "User equivalence is set up for: ${USERS[*]}"
