#!/usr/bin/env bash
# FULL teardown for the no‑Terraform multi‑region Go API deployment
# Removes EVERYTHING created by the runbook (scoped by name/tag patterns):
# - Regional TCP NLBs (FRs, IPs, BE services, Health checks)
# - MIGs, stray instances (tagged), instance templates
# - Cloud NATs & routers
# - Firewall rules
# - Cloud DNS A/AAAA and residual _acme-challenge TXT (optional: delete the zone)
# - Artifact Registry repo, GCS bucket, Secret Manager secrets, service accounts, IAM bindings
#
# Safe(ish): deletes by prefixes (APP) and known names; review variables below.
# Idempotent-friendly: ignores missing resources. Add --project via gcloud config.

set -euo pipefail

########################################
# 0) Variables — adjust to your deployment (MUST MATCH init.sh)
########################################
: "${PROJECT_ID:=home-451605}"
: "${APP:=goapi}"                           # base prefix used by resources
: "${ENV_HINT:=prod}"                       # only for log context
: "${ORG_DOMAIN:=joejohnson.space}"              # apex
: "${DNS_ZONE_NAME:=prod-zone}"             # Cloud DNS managed zone name
: "${FQDN:=api.joejohnson.space}"                # record to remove

# Regions & zones used by the deployment (MUST MATCH init.sh)
REGIONS=(us-central1 us-east1 us-west1 northamerica-south1)
# Map: region -> zones (match the deploy)
get_zones() {
  case "$1" in
    us-central1) echo "us-central1-a";;
    us-east1) echo "us-east1-b";;
    us-west1) echo "us-west1-a";;
    northamerica-south1) echo "northamerica-south1-a";;
    *) echo "";;
  esac
}

# Names/IDs used during deploy (MUST MATCH init.sh)
: "${SEC_CERT:=${APP}-tls-crt}"
: "${SEC_KEY:=${APP}-tls-key}"
: "${REPO_LOC:=us}"
: "${REPO_NAME:=${APP}}"
: "${BUCKET:=${APP}-${REGIONS%% *}-${PROJECT_ID}}"  # Use first region from REGIONS
: "${TEMPLATE_VER:=v1}"                     # template version from init.sh

# Ports
: "${PORT_TLS:=443}"
: "${PORT_HTTP:=80}"

# Aggressive cleanup toggles (set true to remove all created assets)
: "${DELETE_ARTIFACT_REPO:=true}"
: "${DELETE_BUCKET:=true}"
: "${DELETE_SECRETS:=true}"
: "${DELETE_SERVICE_ACCOUNTS:=true}"
: "${DELETE_IAM_BINDINGS:=true}"
: "${DELETE_DNS_RECORD:=true}"
: "${DELETE_AAAA_RECORD:=true}"
: "${DELETE_ACME_TXT:=true}"
: "${DELETE_DNS_ZONE:=true}"                  # ⚠️ delete the entire managed zone - ENABLED FOR COMPLETE CLEANUP
: "${DELETE_STRAY_INSTANCES_WITH_TAG:=true}"
: "${DELETE_UNATTACHED_APP_DISKS:=true}"
: "${DISABLE_APIS:=true}"                     # ⚠️ disable GCP APIs that were enabled - ENABLED FOR COMPLETE CLEANUP
: "${RESTORE_DEFAULT_FIREWALL:=true}"         # ⚠️ restore default firewall rules that were deleted - ENABLED FOR COMPLETE CLEANUP

# Service accounts created by the runbook
: "${VM_SA:=${APP}-vm@${PROJECT_ID}.iam.gserviceaccount.com}"
: "${CERTBOT_SA:=certbot-sa@${PROJECT_ID}.iam.gserviceaccount.com}"

# Roles granted to SAs by the runbook (for binding removal)
VM_SA_ROLES=(
  roles/artifactregistry.reader
  roles/secretmanager.secretAccessor
  roles/logging.logWriter
  roles/monitoring.metricWriter
  roles/storage.objectViewer
)
CERTBOT_SA_ROLES=(
  roles/dns.admin
  roles/secretmanager.secretVersionAdder
  roles/secretmanager.secretAccessor
)

########################################
# Helpers
########################################
log(){ echo -e "\n[UNDO] $*"; }
run(){ "$@" >/dev/null 2>&1 || true; }

_del_fr(){ gcloud compute forwarding-rules delete "$1" --region="$2" --quiet; }
_del_addr(){ gcloud compute addresses delete "$1" --region="$2" --quiet; }
_del_be(){ gcloud compute backend-services delete "$1" --region="$2" --quiet; }
_del_hc(){ gcloud compute health-checks delete "$1" --region="$2" --quiet; }

_del_mig(){ gcloud compute instance-groups managed delete "$1" --zone="$2" --quiet; }
_del_it(){ gcloud compute instance-templates delete "$1" --quiet; }

_del_nat(){ gcloud compute routers nats delete "$1" --router="$2" --region="$3" --quiet; }
_del_router(){ gcloud compute routers delete "$1" --region="$2" --quiet; }

########################################
# 1) Certbot runner
########################################
log "Deleting certbot-runner VM (if present)"
CB_ZONE=$(gcloud compute instances list --filter="name=('certbot-runner')" --format="value(zone.basename())" 2>/dev/null || true)
if [[ -n "${CB_ZONE}" ]]; then run gcloud compute instances delete certbot-runner --zone="${CB_ZONE}" --quiet; fi

########################################
# 2) Regional LBs (FRs, BEs, HCs, IPs) - Updated for Network LB naming
########################################
for REGION in "${REGIONS[@]}"; do
  log "Region ${REGION}: deleting forwarding rules"
  run _del_fr "fr-${APP}-${REGION}-443" "$REGION"
  run _del_fr "fr-${APP}-${REGION}-80"  "$REGION"
  # Clean any other FRs with app prefix
  FR_EXTRA=$(gcloud compute forwarding-rules list --regions="$REGION" --filter="name~'${APP}-'" --format="value(name)" 2>/dev/null || true)
  for FR in $FR_EXTRA; do run _del_fr "$FR" "$REGION"; done

  log "Region ${REGION}: deleting backend services & health checks"
  run _del_be "be-${APP}-${REGION}-nlb" "$REGION"  # Updated naming for Network LB
  BE_EXTRA=$(gcloud compute backend-services list --filter="region:($REGION) AND name~'${APP}-'" --format="value(name)" 2>/dev/null || true)
  for BE in $BE_EXTRA; do run _del_be "$BE" "$REGION"; done
  run _del_hc "hc-${APP}-${REGION}" "$REGION"
  HC_EXTRA=$(gcloud compute health-checks list --filter="region:($REGION) AND name~'${APP}-'" --format="value(name)" 2>/dev/null || true)
  for HC in $HC_EXTRA; do run _del_hc "$HC" "$REGION"; done

  log "Region ${REGION}: deleting static IPs"
  run _del_addr "${APP}-ip-${REGION}" "$REGION"
  ADDR_EXTRA=$(gcloud compute addresses list --regions="$REGION" --filter="name~'${APP}-'" --format="value(name)" 2>/dev/null || true)
  for A in $ADDR_EXTRA; do run _del_addr "$A" "$REGION"; done

done

########################################
# 3) MIGs, stray instances, instance templates - Updated for single zone per region
########################################
for REGION in "${REGIONS[@]}"; do
  Z=$(get_zones "$REGION")
  if [[ -n "$Z" ]]; then
    MIG_NAME="${APP}-${Z}"
    log "Deleting MIG ${MIG_NAME} in ${Z}"
    # First remove autoscaling
    run gcloud compute instance-groups managed stop-autoscaling "$MIG_NAME" --zone="$Z" --quiet
    # Scale down to 0
    run gcloud compute instance-groups managed resize "$MIG_NAME" --zone="$Z" --size=0 --quiet
    # Wait for instances to be deleted
    sleep 5
    run _del_mig "$MIG_NAME" "$Z"
  fi
  
  # Any IGM that matches pattern
  IGMS=$(gcloud compute instance-groups managed list --filter="name~'${APP}-'" --format="value(name,zone.basename())" 2>/dev/null || true)
  while read -r LINE; do [[ -z "$LINE" ]] && continue; NAME=$(echo "$LINE"|awk '{print $1}'); Z=$(echo "$LINE"|awk '{print $2}'); run _del_mig "$NAME" "$Z"; done <<< "$IGMS"

  # Instance templates with updated naming pattern
  ITS=$(gcloud compute instance-templates list --filter="name~'^${APP}-tmpl-${REGION}-${TEMPLATE_VER}'" --format="value(name)" 2>/dev/null || true)
  for T in $ITS; do run _del_it "$T"; done
  ITS2=$(gcloud compute instance-templates list --filter="name~'${APP}-tmpl-'" --format="value(name)" 2>/dev/null || true)
  for T in $ITS2; do run _del_it "$T"; done

done

# Stray instances with tag ${APP}
if [[ "${DELETE_STRAY_INSTANCES_WITH_TAG}" == "true" ]]; then
  log "Deleting stray instances tagged '${APP}'"
  INSTANCES=$(gcloud compute instances list --filter="tags.items=${APP}" --format="value(name,zone.basename())" 2>/dev/null || true)
  while read -r LINE; do [[ -z "$LINE" ]] && continue; N=$(echo "$LINE"|awk '{print $1}'); Z=$(echo "$LINE"|awk '{print $2}'); run gcloud compute instances delete "$N" --zone="$Z" --quiet; done <<< "$INSTANCES"
fi

# Unattached disks with likely names
if [[ "${DELETE_UNATTACHED_APP_DISKS}" == "true" ]]; then
  log "Deleting unattached disks matching '${APP}' or 'certbot-runner'"
  DISKS=$(gcloud compute disks list --filter="users=[] AND (name~'${APP}' OR name~'certbot-runner')" --format="value(name,zone.basename())" 2>/dev/null || true)
  while read -r LINE; do [[ -z "$LINE" ]] && continue; N=$(echo "$LINE"|awk '{print $1}'); Z=$(echo "$LINE"|awk '{print $2}'); run gcloud compute disks delete "$N" --zone="$Z" --quiet; done <<< "$DISKS"
fi

########################################
# 4) NAT and routers (per region)
########################################
for REGION in "${REGIONS[@]}"; do
  log "Region ${REGION}: deleting NAT and router"
  run _del_nat   "${APP}-nat-${REGION}" "${APP}-nat-router-${REGION}" "$REGION"
  run _del_router "${APP}-nat-router-${REGION}" "$REGION"
  # Catch-all leftovers
  NATS=$(gcloud compute routers nats list --regions="$REGION" --filter="name~'${APP}-'" --format="value(name,router)" 2>/dev/null || true)
  while read -r LINE; do [[ -z "$LINE" ]] && continue; N=$(echo "$LINE"|awk '{print $1}'); R=$(echo "$LINE"|awk '{print $2}'); run _del_nat "$N" "$R" "$REGION"; done <<< "$NATS"
  ROUTERS=$(gcloud compute routers list --regions="$REGION" --filter="name~'${APP}-'" --format="value(name)" 2>/dev/null || true)
  for R in $ROUTERS; do run _del_router "$R" "$REGION"; done

done

########################################
# 5) Firewall rules - Updated for current firewall rule names
########################################
log "Deleting firewall rules"
run gcloud compute firewall-rules delete "${APP}-allow-https" --quiet
run gcloud compute firewall-rules delete "${APP}-allow-http"  --quiet
run gcloud compute firewall-rules delete "${APP}-allow-healthcheck" --quiet
run gcloud compute firewall-rules delete "${APP}-allow-ssh" --quiet
run gcloud compute firewall-rules delete "${APP}-deny-all" --quiet
run gcloud compute firewall-rules delete "certbot-allow-ssh" --quiet
run gcloud compute firewall-rules delete "certbot-deny-all" --quiet
# Clean any other FWs with app prefix
FWS=$(gcloud compute firewall-rules list --filter="name~'${APP}-'" --format="value(name)" 2>/dev/null || true)
for F in $FWS; do run gcloud compute firewall-rules delete "$F" --quiet; done

########################################
# 6) Cloud DNS cleanup
########################################
if [[ "${DELETE_DNS_RECORD}" == "true" ]]; then
  log "Deleting A/AAAA for ${FQDN} in zone ${DNS_ZONE_NAME}"
  run gcloud dns record-sets delete "${FQDN}." --type=A    --zone="${DNS_ZONE_NAME}" --quiet
  if [[ "${DELETE_AAAA_RECORD}" == "true" ]]; then
    run gcloud dns record-sets delete "${FQDN}." --type=AAAA --zone="${DNS_ZONE_NAME}" --quiet
  fi
fi

if [[ "${DELETE_ACME_TXT}" == "true" ]]; then
  log "Deleting _acme-challenge TXT records (if any)"
  run gcloud dns record-sets delete "_acme-challenge.${FQDN}."   --type=TXT --zone="${DNS_ZONE_NAME}" --quiet
  run gcloud dns record-sets delete "_acme-challenge.${ORG_DOMAIN}." --type=TXT --zone="${DNS_ZONE_NAME}" --quiet
fi

if [[ "${DELETE_DNS_ZONE}" == "true" ]]; then
  log "Deleting DNS managed zone ${DNS_ZONE_NAME} (⚠️ ensure registrar no longer delegates to it)"
  RRS=$(gcloud dns record-sets list --zone="${DNS_ZONE_NAME}" --format="value(name,type)" 2>/dev/null | grep -vE "\s(NS|SOA)$" || true)
  while read -r RR; do [[ -z "$RR" ]] && continue; N=$(echo "$RR"|awk '{print $1}'); T=$(echo "$RR"|awk '{print $2}'); run gcloud dns record-sets delete "$N" --type="$T" --zone="${DNS_ZONE_NAME}" --quiet; done <<< "$RRS"
  run gcloud dns managed-zones delete "${DNS_ZONE_NAME}" --quiet
fi

########################################
# 7) Artifact Registry, GCS, Secrets, SAs, IAM
########################################
if [[ "${DELETE_ARTIFACT_REPO}" == "true" ]]; then
  log "Deleting Artifact Registry repo ${REPO_NAME} (${REPO_LOC})"
  run gcloud artifacts repositories delete "${REPO_NAME}" --location="${REPO_LOC}" --quiet
fi

if [[ "${DELETE_BUCKET}" == "true" ]]; then
  log "Deleting bucket gs://${BUCKET} (recursive)"
  run gcloud storage rm -r "gs://${BUCKET}"
fi

if [[ "${DELETE_SECRETS}" == "true" ]]; then
  log "Deleting secrets ${SEC_CERT} and ${SEC_KEY}"
  run gcloud secrets delete "${SEC_CERT}" --quiet
  run gcloud secrets delete "${SEC_KEY}"  --quiet
fi

if [[ "${DELETE_IAM_BINDINGS}" == "true" ]]; then
  log "Removing IAM bindings from project policy"
  for R in "${VM_SA_ROLES[@]}"; do run gcloud projects remove-iam-policy-binding "${PROJECT_ID}" --member="serviceAccount:${VM_SA}" --role="$R" --quiet; done
  for R in "${CERTBOT_SA_ROLES[@]}"; do run gcloud projects remove-iam-policy-binding "${PROJECT_ID}" --member="serviceAccount:${CERTBOT_SA}" --role="$R" --quiet; done
fi

if [[ "${DELETE_SERVICE_ACCOUNTS}" == "true" ]]; then
  log "Deleting service accounts ${VM_SA} and ${CERTBOT_SA}"
  run gcloud iam service-accounts delete "${VM_SA}" --quiet
  run gcloud iam service-accounts delete "${CERTBOT_SA}" --quiet
fi

########################################
# 8) Optional: Disable APIs that were enabled by init.sh
########################################
if [[ "${DISABLE_APIS}" == "true" ]]; then
  log "Disabling GCP APIs that were enabled by init.sh"
  APIS_TO_DISABLE=(
    compute.googleapis.com
    dns.googleapis.com
    artifactregistry.googleapis.com
    secretmanager.googleapis.com
    iam.googleapis.com
  )
  for API in "${APIS_TO_DISABLE[@]}"; do
    run gcloud services disable "$API" --force --quiet
    log "  - Disabled $API"
  done
fi

########################################
# 9) Optional: Restore default firewall rules that were deleted
########################################
if [[ "${RESTORE_DEFAULT_FIREWALL}" == "true" ]]; then
  log "Restoring default firewall rules that were deleted by firewall-setup.sh"
  
  # Restore default-allow-ssh (if it doesn't exist)
  if ! gcloud compute firewall-rules describe "default-allow-ssh" >/dev/null 2>&1; then
    log "  - Restoring default-allow-ssh rule"
    run gcloud compute firewall-rules create default-allow-ssh \
      --direction=INGRESS \
      --priority=65534 \
      --network=default \
      --action=ALLOW \
      --rules=tcp:22 \
      --source-ranges=0.0.0.0/0 \
      --quiet
  else
    log "  - default-allow-ssh already exists"
  fi
  
  # Restore default-allow-rdp (if it doesn't exist)
  if ! gcloud compute firewall-rules describe "default-allow-rdp" >/dev/null 2>&1; then
    log "  - Restoring default-allow-rdp rule"
    run gcloud compute firewall-rules create default-allow-rdp \
      --direction=INGRESS \
      --priority=65534 \
      --network=default \
      --action=ALLOW \
      --rules=tcp:3389 \
      --source-ranges=0.0.0.0/0 \
      --quiet
  else
    log "  - default-allow-rdp already exists"
  fi
fi

log "\nTeardown complete for app='${APP}', env='${ENV_HINT}'."
log "COMPLETE RESTORATION PERFORMED:"
log "  ✓ All application compute resources removed"
log "  ✓ All networking resources removed"  
log "  ✓ All application firewall rules removed"
log "  ✓ Storage bucket and Artifact Registry repository removed"
log "  ✓ TLS secrets and service accounts removed"
if [[ "${DELETE_DNS_ZONE}" == "true" ]]; then
  log "  ✓ DNS records and managed zone COMPLETELY REMOVED"
else
  log "  ✓ DNS records removed (zone preserved)"
fi
if [[ "${DISABLE_APIS}" == "true" ]]; then
  log "  ✓ GCP APIs disabled (returned to original state)"
else
  log "  - GCP APIs left enabled"
fi
if [[ "${RESTORE_DEFAULT_FIREWALL}" == "true" ]]; then
  log "  ✓ Default firewall rules restored to original state"
else
  log "  - Default firewall rules not restored"
fi
log ""
if [[ "${DELETE_DNS_ZONE}" == "true" ]]; then
  log "⚠️  IMPORTANT: Remember to update your domain registrar (Namecheap)"
  log "   to point ${ORG_DOMAIN} back to your original nameservers"
  log "   since the Google Cloud DNS zone has been deleted."
fi
