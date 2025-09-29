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
# 0) Variables — adjust to your deployment
########################################
: "${PROJECT_ID:=home-451605}"
: "${APP:=goapi}"                           # base prefix used by resources
: "${ENV_HINT:=prod}"                       # only for log context
: "${ORG_DOMAIN:=joejohnson.space}"              # apex
: "${DNS_ZONE_NAME:=prod-zone}"             # Cloud DNS managed zone name
: "${FQDN:=api.joejohnson.space}"                # record to remove

# Regions & zones used by the deployment
REGIONS=(us-central1 us-east1)
# Map: region -> space-separated zones (match the deploy)
declare -A ZONES
ZONES[us-central1]="us-central1-a us-central1-b"
ZONES[us-east1]="us-east1-b us-east1-c"

# Names/IDs used during deploy
: "${SEC_CERT:=${APP}-tls-crt}"
: "${SEC_KEY:=${APP}-tls-key}"
: "${REPO_LOC:=us}"
: "${REPO_NAME:=${APP}}"
: "${BUCKET:=${APP}-nam4-${PROJECT_ID}}"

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
: "${DELETE_DNS_ZONE:=false}"                 # ⚠️ delete the entire managed zone
: "${DELETE_STRAY_INSTANCES_WITH_TAG:=true}"
: "${DELETE_UNATTACHED_APP_DISKS:=true}"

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
# 2) Regional LBs (FRs, BEs, HCs, IPs)
########################################
for REGION in "${REGIONS[@]}"; do
  log "Region ${REGION}: deleting forwarding rules"
  run _del_fr "fr-${APP}-${REGION}-443" "$REGION"
  run _del_fr "fr-${APP}-${REGION}-80"  "$REGION"
  # Clean any other FRs with app prefix
  FR_EXTRA=$(gcloud compute forwarding-rules list --regions="$REGION" --filter="name~'${APP}-'" --format="value(name)" 2>/dev/null || true)
  for FR in $FR_EXTRA; do run _del_fr "$FR" "$REGION"; done

  log "Region ${REGION}: deleting backend services & health checks"
  run _del_be "be-${APP}-${REGION}-tcp" "$REGION"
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
# 3) MIGs, stray instances, instance templates
########################################
for REGION in "${REGIONS[@]}"; do
  for Z in ${ZONES[$REGION]}; do
    MIG_NAME="${APP}-${Z}"
    log "Deleting MIG ${MIG_NAME} in ${Z}"
    run _del_mig "$MIG_NAME" "$Z"
  done
  # Any IGM that matches pattern
  IGMS=$(gcloud compute instance-groups managed list --filter="name~'${APP}-'" --format="value(name,zone.basename())" 2>/dev/null || true)
  while read -r LINE; do [[ -z "$LINE" ]] && continue; NAME=$(echo "$LINE"|awk '{print $1}'); Z=$(echo "$LINE"|awk '{print $2}'); run _del_mig "$NAME" "$Z"; done <<< "$IGMS"

  # Instance templates
  ITS=$(gcloud compute instance-templates list --filter="name~'^${APP}-tmpl-${REGION}-'" --format="value(name)" 2>/dev/null || true)
  for T in $ITS; do run _del_it "$T"; done
  ITS2=$(gcloud compute instance-templates list --filter="name~'${APP}-'" --format="value(name)" 2>/dev/null || true)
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
# 5) Firewall rules
########################################
log "Deleting firewall rules"
run gcloud compute firewall-rules delete "${APP}-https" --quiet
run gcloud compute firewall-rules delete "${APP}-http"  --quiet
run gcloud compute firewall-rules delete "${APP}-hc"    --quiet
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

log "\nTeardown complete for app='${APP}', env='${ENV_HINT}'."
