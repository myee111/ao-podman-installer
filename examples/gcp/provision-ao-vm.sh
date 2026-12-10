#!/usr/bin/env bash
# EXAMPLE — GCP provisioning for the demo lab in tmm-instruqt-11-26-2021.
# NOT part of the installer. The playbook in ../../ansible works against any
# RHEL 10 host; use this only if your environment happens to be that GCP project.
#
# Creates ao.lab (10.0.128.13) — an RHEL 10 VM from rhel-10-1-04-15-26 in the
# AO/AAP demo network. Idempotent: checks before creating. Existing systems
# (SNO, Satellite) are not touched.
#
# Needs: gcloud authenticated to the project, and an SSH key — override with
# SSH_KEY=/path/to/key (default ~/.ssh/id_ed25519).
set -euo pipefail
REPO_ROOT=$(git -C "$(dirname "$0")" rev-parse --show-toplevel)
WORK="$REPO_ROOT/.work"
mkdir -p "$WORK"

PROJECT=${PROJECT:-tmm-instruqt-11-26-2021}
REGION=${REGION:-us-central1}
# Zone ladder: us-central1 is regional for the subnet, reserved addresses and
# firewall, so the VM may land in any zone. On ZONE_RESOURCE_POOL_EXHAUSTED,
# advance to the next zone.
ZONES=${ZONES:-"us-central1-b us-central1-c us-central1-a"}
NETWORK=${NETWORK:-ao-pvhp2-network}
SUBNET=${SUBNET:-ao-pvhp2-worker-subnet}
AO_IP=${AO_IP:-10.0.128.13}
AO_IMAGE=${AO_IMAGE:-rhel-10-1-04-15-26}
MAC_IP=${MAC_IP:-$(curl -s https://api.ipify.org)}
SSH_KEY=${SSH_KEY:-$HOME/.ssh/id_ed25519}
INSTANCE=${INSTANCE:-ao}

ls "$SSH_KEY" >/dev/null
PUBKEY=$(cat "$SSH_KEY.pub")

log() { printf '\n== %s\n' "$*"; }

log "1. static internal address $AO_IP (ao-ip)"
if gcloud compute addresses describe ao-ip --region="$REGION" --project="$PROJECT" >/dev/null 2>&1; then
  log "address already exists"
else
  gcloud compute addresses create ao-ip --region="$REGION" --project="$PROJECT" \
    --subnet="$SUBNET" --addresses="$AO_IP" --quiet
fi

log "2. private DNS zone ao-lab (ao.lab)"
if ! gcloud dns managed-zones describe ao-lab --project="$PROJECT" >/dev/null 2>&1; then
  gcloud dns managed-zones create ao-lab --project="$PROJECT" \
    --dns-name="ao.lab." --visibility=private --networks="$NETWORK" \
    --description="AO on Podman lab" --quiet
else
  log "zone already exists"
fi
if gcloud dns record-sets describe ao.lab. --project="$PROJECT" --zone=ao-lab --type=A >/dev/null 2>&1; then
  gcloud dns record-sets update ao.lab. --project="$PROJECT" --zone=ao-lab \
    --type=A --ttl=300 --rrdatas="$AO_IP" --quiet
else
  gcloud dns record-sets create ao.lab. --project="$PROJECT" --zone=ao-lab \
    --type=A --ttl=300 --rrdatas="$AO_IP" --quiet
fi

log "3. firewall ao-vm-allow (22/443 from your IP and the cluster subnet)"
if gcloud compute firewall-rules describe ao-vm-allow --project="$PROJECT" >/dev/null 2>&1; then
  gcloud compute firewall-rules update ao-vm-allow --project="$PROJECT" \
    --source-ranges="$MAC_IP/32,10.0.0.0/16" --allow=tcp:22,tcp:443,icmp --quiet
else
  gcloud compute firewall-rules create ao-vm-allow --project="$PROJECT" \
    --network="$NETWORK" --direction=INGRESS --target-tags=ao-vm \
    --source-ranges="$MAC_IP/32,10.0.0.0/16" --allow=tcp:22,tcp:443,icmp --quiet
fi

cat > $WORK/ao-add-ansible-user.sh <<EOF
#!/bin/bash
if ! id ansible >/dev/null 2>&1; then
  useradd -m -s /bin/bash ansible
fi
echo 'ansible ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/ansible
chmod 0440 /etc/sudoers.d/ansible
mkdir -p /home/ansible/.ssh
grep -qF '$PUBKEY' /home/ansible/.ssh/authorized_keys 2>/dev/null || echo '$PUBKEY' >> /home/ansible/.ssh/authorized_keys
chown -R ansible:ansible /home/ansible/.ssh
chmod 700 /home/ansible/.ssh
chmod 600 /home/ansible/.ssh/authorized_keys
EOF
chmod 0755 $WORK/ao-add-ansible-user.sh

cat > $WORK/ao-user-data.yaml <<EOF
#cloud-config
hostname: ao
fqdn: ao.lab
prefer_fqdn_over_hostname: true
manage_etc_hosts: true
users:
  - name: ansible
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - $PUBKEY
runcmd:
  - [ sh, -c, "systemctl disable --now dnf-automatic.timer dnf-automatic-install.timer || true" ]
EOF

log "4. static external address (ao-ext-ip)"
if gcloud compute addresses describe ao-ext-ip --region="$REGION" --project="$PROJECT" >/dev/null 2>&1; then
  log "address already exists"
else
  gcloud compute addresses create ao-ext-ip --region="$REGION" --project="$PROJECT" --quiet
fi
AO_EXT_IP=$(gcloud compute addresses describe ao-ext-ip --region="$REGION" --project="$PROJECT" --format='value(address)')
log "external IP: $AO_EXT_IP"

log "5. VM $INSTANCE (e2-standard-8, $AO_IMAGE, 80 GB pd-balanced)"
existing_zone=$(gcloud compute instances list --filter="name=$INSTANCE" --project="$PROJECT" --format='value(zone.basename())' | head -1)
if [ -n "$existing_zone" ]; then
  log "VM already exists in $existing_zone"
  ZONE="$existing_zone"
else
  ZONE=""
  for zone in $ZONES; do
    log "trying $zone"
    out=$(gcloud compute instances create "$INSTANCE" --project="$PROJECT" --zone="$zone" \
        --machine-type=e2-standard-8 \
        --image="$AO_IMAGE" --image-project="$PROJECT" \
        --boot-disk-size=80GB --boot-disk-type=pd-balanced \
        --network="$NETWORK" --subnet="$SUBNET" --private-network-ip=ao-ip \
        --address="$AO_EXT_IP" \
        --tags=ao-vm \
        --metadata=enable-oslogin=FALSE \
        --metadata-from-file=user-data=$WORK/ao-user-data.yaml,startup-script=$WORK/ao-add-ansible-user.sh \
        --quiet 2>&1) && { ZONE="$zone"; break; }
    printf '%s\n' "$out"
    if printf '%s' "$out" | grep -q ZONE_RESOURCE_POOL_EXHAUSTED; then
      log "zone $zone is out of e2-standard-8 capacity; trying next zone"
    else
      log "zone $zone failed for a non-capacity reason; stopping instead of hopping zones"
      exit 1
    fi
  done
  [ -n "$ZONE" ] || { log "all zones failed; see errors above"; exit 1; }
fi

log "6. waiting for SSH"
for i in $(seq 1 60); do
  ssh -i "$SSH_KEY" -o StrictHostKeyChecking=no -o ConnectTimeout=5 -o BatchMode=yes \
    ansible@"$AO_EXT_IP" true 2>/dev/null && break
  sleep 10
done
AO_EXT_IP=$(gcloud compute instances describe "$INSTANCE" --zone="$ZONE" --project="$PROJECT" --format='value(networkInterfaces[0].accessConfigs[0].natIP)')

HOSTS_LINE="$AO_EXT_IP  ao.lab"
if grep -qE '[[:space:]]ao\.lab( |$)' /etc/hosts; then
  log "/etc/hosts already maps ao.lab"
else
  log "adding '$HOSTS_LINE' to /etc/hosts (needs sudo)"
  if sudo -n sh -c "cp /etc/hosts /etc/hosts.bak.$(date +%s) && printf '\n# BEGIN automation-orchestrator (ao.lab)\n$HOSTS_LINE\n# END automation-orchestrator (ao.lab)\n' >> /etc/hosts"; then
    log "hosts entry added"
  else
    log "could not sudo — add manually:  echo '$HOSTS_LINE' | sudo tee -a /etc/hosts"
  fi
fi

cat <<EOF

VM ready. AO playbook usage:

  cp ansible/inventory.ini.example ansible/inventory.ini
  cp ansible/group_vars/all.yml.example ansible/group_vars/all.yml
  # set ansible_host=ao.lab (via /etc/hosts) or $AO_EXT_IP,
  # ao_hostname=ao.lab, ao_pull_secret=\$PWD/pull-secret.txt
  ansible-playbook -i ansible/inventory.ini ansible/install.yml

Note: ao.lab resolves via /etc/hosts on this Mac — keep that entry current if
the external IP changes. Cluster-side name resolution uses the ao-lab private zone.
EOF
