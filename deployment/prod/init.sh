#!/usr/bin/env bash
# Step‑by‑step, *idempotent* deploy for a multi‑region Go API (TLS on app via Certbot DNS‑01),
# regional passthrough TCP LBs, MIGs, Cloud NAT, and GeoDNS.
#
# - No helper functions. Each step stands alone and can be run independently.
# - Safe to re‑run: each command checks for existing resources before creating.
# - Set ENV=nonprod for 1 VM/zone; ENV=prod for 2 VMs/zone.

set -euo pipefail

########################################
# 0) CONFIG — EDIT ME (or export as env vars)
########################################
: "${PROJECT_ID:=home-451605}"
: "${ORG_DOMAIN:=joejohnson.space}"        # apex (delegated at Namecheap)
: "${DNS_ZONE_NAME:=prod-zone}"             # Cloud DNS managed zone
: "${FQDN:=api.joejohnson.space}"          # service FQDN
: "${EMAIL:=joejohnson417@gmail.com}"      # Let's Encrypt email
: "${APP:=goapi}"

# Regions & zones
: "${REGIONS:=us-central1 us-east1 us-west1 northamerica-south1}"
IFS=' ' read -r -a REGIONS <<< "$REGIONS"

# Map: region -> zones
get_zones() {
  case "$1" in
    us-central1) echo "us-central1-a";;
    us-east1) echo "us-east1-b";;
    us-west1) echo "us-west1-a";;
    northamerica-south1) echo "northamerica-south1-a";;
    *) echo "";;
  esac
}

# VPC & Subnets
: "${NETWORK:=default}"
: "${SUBNET:=default}"

# Artifact Registry image
: "${REPO_LOC:=us}"                        # multi‑region
: "${REPO_NAME:=${APP}}"
: "${IMAGE_TAG:=1.0.0}"
: "${IMAGE:=${REPO_LOC}-docker.pkg.dev/${PROJECT_ID}/${REPO_NAME}/${APP}:${IMAGE_TAG}}"

# Shared bucket (optional)
: "${BUCKET:=${APP}-${REGIONS%% *}-${PROJECT_ID}}"  # Use first region from REGIONS

# TLS secrets in Secret Manager
: "${SEC_CERT:=${APP}-tls-crt}"
: "${SEC_KEY:=${APP}-tls-key}"

# Ports & sizing
: "${PORT_TLS:=443}"
: "${PORT_HTTP:=80}"
: "${ENV:=prod}"                            # prod|nonprod
if [[ "$ENV" == "prod" ]]; then MIN=2; MAX=10; else MIN=1; MAX=5; fi
: "${MACHINE_TYPE:=e2-medium}"
: "${TEMPLATE_VER:=v1}"                     # bump to roll a new instance template

# APIs to enable
: "${APIS:=compute.googleapis.com dns.googleapis.com artifactregistry.googleapis.com secretmanager.googleapis.com iam.googleapis.com}"
IFS=' ' read -r -a APIS <<< "$APIS"

# Service Accounts (created if missing)
VM_SA="${APP}-vm@${PROJECT_ID}.iam.gserviceaccount.com"
CB_SA="certbot-sa@${PROJECT_ID}.iam.gserviceaccount.com"

# Print configuration before proceeding
    echo "Current Configuration:"
    echo "====================="
    echo "Project ID:       $PROJECT_ID"
    echo "Organization:     $ORG_DOMAIN"
    echo "DNS Zone:         $DNS_ZONE_NAME"
    echo "FQDN:             $FQDN"
    echo "Email:            $EMAIL"
    echo "App Name:         $APP"
    echo "Environment:      ${ENV:-prod}"
    echo "Machine Type:     ${MACHINE_TYPE:-e2-medium}"
    echo "Network:          ${NETWORK:-default}"
    echo "Subnet:           ${SUBNET:-default}"
    echo "Repo Location:    ${REPO_LOC:-us}"
    echo "Repo Name:        ${REPO_NAME:-$APP}"
    echo "Image Tag:        ${IMAGE_TAG:-1.0.0}"
    echo "Image:            $IMAGE"
    echo "Bucket:           $BUCKET"
    echo "TLS Cert:         $SEC_CERT"
    echo "TLS Key:          $SEC_KEY"
    echo "HTTPS Port:       ${PORT_TLS:-443}"
    echo "HTTP Port:        ${PORT_HTTP:-80}"
    echo "Min Replicas:     ${MIN:-1}"
    echo "Max Replicas:     ${MAX:-5}"
    echo "Template Ver:     ${TEMPLATE_VER:-v1}"
    echo "Regions:          ${REGIONS[*]}"
    echo "Enabled GCP APIs: ${APIS[*]}"
    echo "VM SA:            $VM_SA"
    echo "Certbot SA:       $CB_SA"
    echo "====================="
    echo "Press Enter to continue or Ctrl+C to abort"
    read -r


echo "[1/8] Set project & enable APIs"
gcloud config set project "$PROJECT_ID" >/dev/null
for SVC in "${APIS[@]}"; do
  if ! gcloud services list --enabled --format='value(config.name)' | grep -qx "$SVC"; then
    echo "  - Enabling $SVC"
    gcloud services enable "$SVC"
  else
    echo "  - $SVC already enabled"
  fi
done

echo "[2/8] Artifact Registry"

# 2.1 Artifact Registry repo
if ! gcloud artifacts repositories describe "$REPO_NAME" --location="$REPO_LOC" >/dev/null 2>&1; then
  echo "  - Creating Artifact Registry repo: ${REPO_LOC}-docker.pkg.dev/${PROJECT_ID}/${REPO_NAME}"
  gcloud artifacts repositories create "$REPO_NAME" --repository-format=docker --location="$REPO_LOC" --description="${APP} images"
  echo "  - Repository created successfully"
else
  echo "  - Repository ${REPO_LOC}-docker.pkg.dev/${PROJECT_ID}/${REPO_NAME} already exists"
fi

echo "[3/8] Storage Bucket"
FIRST_REGION=${REGIONS%% *}  # Get first region from REGIONS list
if ! gcloud storage buckets describe "gs://${BUCKET}" >/dev/null 2>&1; then
  echo "  - Creating storage bucket: gs://${BUCKET} in ${FIRST_REGION}"
  gcloud storage buckets create "gs://${BUCKET}" --location="$FIRST_REGION" --uniform-bucket-level-access
  echo "  - Bucket created successfully with uniform bucket-level access enabled"
else
  echo "  - Bucket gs://${BUCKET} already exists"
fi

echo "[4/8] Service Accounts and IAM"
echo "  - Setting up VM service account:"
if ! gcloud iam service-accounts describe "$VM_SA" >/dev/null 2>&1; then
  echo "    - Creating service account: $VM_SA"
  gcloud iam service-accounts create "${VM_SA%%@*}" --display-name="${APP} vm"
  echo "    - Service account created successfully"
else
  echo "    - Service account $VM_SA already exists"
fi
echo "    - Checking IAM roles:"
for ROLE in roles/artifactregistry.reader roles/secretmanager.secretAccessor roles/logging.logWriter roles/monitoring.metricWriter roles/storage.objectViewer; do
  if ! gcloud projects get-iam-policy "$PROJECT_ID" --format='get(bindings)' | grep -q "serviceAccount:${VM_SA}.*${ROLE}"; then
    echo "      - Adding missing role $ROLE"
    gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="serviceAccount:${VM_SA}" --role="$ROLE" >/dev/null 2>&1
    echo "      - Role granted successfully"
  else
    echo "      - Role $ROLE already assigned"
  fi
done

echo "  - Setting up Certbot service account:"
if ! gcloud iam service-accounts describe "$CB_SA" >/dev/null 2>&1; then
  echo "    - Creating service account: $CB_SA"
  gcloud iam service-accounts create "${CB_SA%%@*}" --display-name="certbot"
  echo "    - Service account created successfully"
else
  echo "    - Service account $CB_SA already exists"
fi
echo "    - Checking IAM roles:"
for ROLE in roles/dns.admin roles/secretmanager.secretVersionAdder roles/secretmanager.secretAccessor; do
  if ! gcloud projects get-iam-policy "$PROJECT_ID" --format='get(bindings)' | grep -q "serviceAccount:${CB_SA}.*${ROLE}"; then
    echo "      - Adding missing role $ROLE"
    gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="serviceAccount:${CB_SA}" --role="$ROLE" >/dev/null 2>&1
    echo "      - Role granted successfully"
  else
    echo "      - Role $ROLE already assigned"
  fi
done

echo "[5/8] TLS Cert/Key Secrets"
echo "  - Checking TLS certificate secrets:"
if ! gcloud secrets describe "$SEC_CERT" >/dev/null 2>&1; then
  echo "    - Creating certificate secret: $SEC_CERT"
  gcloud secrets create "$SEC_CERT"
  echo "    - Certificate secret created successfully"
else 
  echo "    - Certificate secret $SEC_CERT already exists"
fi

if ! gcloud secrets describe "$SEC_KEY" >/dev/null 2>&1; then
  echo "    - Creating private key secret: $SEC_KEY"
  gcloud secrets create "$SEC_KEY"
  echo "    - Private key secret created successfully"
else
  echo "    - Private key secret $SEC_KEY already exists"
fi

echo "[6/8] GeoDNS Zone"
if ! gcloud dns managed-zones describe "$DNS_ZONE_NAME" >/dev/null 2>&1; then
  echo "  - Creating DNS zone: $DNS_ZONE_NAME for domain: $ORG_DOMAIN"
  gcloud dns managed-zones create "$DNS_ZONE_NAME" --dns-name="${ORG_DOMAIN}." --visibility=public --description="$ENV"
  echo "  - DNS zone created successfully"
  echo "  - IMPORTANT: Update your domain registrar (Namecheap) with these name servers:"
  gcloud dns managed-zones describe "$DNS_ZONE_NAME" --format="value(nameServers[])"
  echo "  - Waiting for you to update DNS at Namecheap..."
  echo "  - Press Enter after updating nameservers at Namecheap to continue"
  read -r
else 
  echo "  - DNS zone $DNS_ZONE_NAME already exists"
fi

echo "[7/8] Bootstrapping TLS certs (if needed)"
CRT_V=$(gcloud secrets versions list "$SEC_CERT" --format="value(name)" | wc -l | tr -d ' ')
KEY_V=$(gcloud secrets versions list "$SEC_KEY"  --format="value(name)" | wc -l | tr -d ' ')
if [[ $CRT_V -eq 0 || $KEY_V -eq 0 ]]; then
  echo "  - Bootstrapping certs with certbot‑runner"
  FIRST_REGION=${REGIONS[0]}
  FIRST_ZONE=$(get_zones "$FIRST_REGION")
  
  if [[ -z "$FIRST_ZONE" ]]; then
    echo "Error: Could not determine zone for region $FIRST_REGION"
    exit 1
  fi
  
  # Source and execute the certbot setup script
  source "$(dirname "$0")/certbot-setup.sh"
  setup_certbot_runner "$FIRST_ZONE" "$EMAIL" "$FQDN" "$SEC_CERT" "$SEC_KEY" "$NETWORK" "$SUBNET" "$CB_SA" "$PROJECT_ID"
else
  echo "  - TLS secrets already have versions; skip bootstrap"
fi


echo "[8/8] Firewall"
# Source and execute the firewall setup script
source "$(dirname "$0")/firewall-setup.sh"
setup_firewall_rules "$APP" "$NETWORK" "$PORT_TLS" "$PORT_HTTP"


echo "[9/12] Regional infra — NAT, template, MIGs, HC, BE, IP, FR"
for REGION in "${REGIONS[@]}"; do
  echo "  == ${REGION} =="
  # 6.1 NAT (router + nat)
  if ! gcloud compute routers describe "${APP}-nat-router-${REGION}" --region="$REGION" >/dev/null 2>&1; then
    echo "    - Creating NAT router"
    gcloud compute routers create "${APP}-nat-router-${REGION}" --region="$REGION" --network="$NETWORK"
    echo "    - NAT router created successfully"
  else 
    echo "    - NAT router already exists"
  fi
  if ! gcloud compute routers nats describe "${APP}-nat-${REGION}" --router="${APP}-nat-router-${REGION}" --region="$REGION" >/dev/null 2>&1; then
    echo "    - Creating Cloud NAT"
    gcloud compute routers nats create "${APP}-nat-${REGION}" --router="${APP}-nat-router-${REGION}" --region="$REGION" --nat-all-subnet-ip-ranges --auto-allocate-nat-external-ips
    echo "    - Cloud NAT created successfully"
  else 
    echo "    - Cloud NAT already exists"
  fi

  # 6.2 Instance template (versioned by TEMPLATE_VER) - Network LB with passthrough
  TMPL="${APP}-tmpl-${REGION}-${TEMPLATE_VER}"
  if ! gcloud compute instance-templates describe "$TMPL" >/dev/null 2>&1; then
    echo "    - Creating instance template: $TMPL (for Network LB passthrough)"
    STARTUP=$(cat <<EOF
#!/usr/bin/env bash
set -euxo pipefail
apt-get update && apt-get install -y docker.io jq
# TLS files
mkdir -p /var/lib/${APP}-certs
gcloud secrets versions access latest --secret ${SEC_CERT} > /var/lib/${APP}-certs/cert.pem
gcloud secrets versions access latest --secret ${SEC_KEY}  > /var/lib/${APP}-certs/key.pem
chmod 600 /var/lib/${APP}-certs/*.pem
# Run container
/usr/bin/docker run -d --name ${APP} --restart unless-stopped \
  -p ${PORT_TLS}:443 -p ${PORT_HTTP}:80 \
  -v /var/lib/${APP}-certs:/app:ro \
  -e FQDN=${FQDN} \
  ${IMAGE}
EOF
)
    gcloud compute instance-templates create "$TMPL" \
      --machine-type="$MACHINE_TYPE" \
      --service-account="$VM_SA" --scopes=https://www.googleapis.com/auth/cloud-platform \
      --tags="$APP" \
      --metadata=startup-script="$STARTUP" \
      --network-interface=network="$NETWORK",subnet="projects/${PROJECT_ID}/regions/${REGION}/subnetworks/${SUBNET}",no-address \
      --image-family=ubuntu-2204-lts --image-project=ubuntu-os-cloud
    echo "    - Instance template created successfully"
  else 
    echo "    - Instance template $TMPL already exists"
  fi

  # 6.3 MIG for the single zone (create/scale; ensure template)
  Z=$(get_zones "$REGION")
  MIG="${APP}-${Z}"
  if ! gcloud compute instance-groups managed describe "$MIG" --zone="$Z" >/dev/null 2>&1; then
    echo "    - Creating managed instance group: $MIG"
    gcloud compute instance-groups managed create "$MIG" --zone="$Z" --template="$TMPL" --size="$MIN"
    echo "    - Managed instance group created successfully"
  else
    echo "    - Managed instance group $MIG already exists"
    # Ensure MIG uses current template
    CUR_T=$(gcloud compute instance-groups managed describe "$MIG" --zone="$Z" --format="value(instanceTemplate)" || echo "")
    if [[ "$CUR_T" != *"/$TMPL" ]]; then
      echo "    - Updating MIG to use current template"
      gcloud compute instance-groups managed set-instance-template "$MIG" --zone="$Z" --template="$TMPL"
      echo "    - Template updated successfully"
    else
      echo "    - MIG already using current template"
    fi
  fi
  # Autoscaling (idempotent to set)
  echo "    - Configuring autoscaling (min: $MIN, max: $MAX)"
  gcloud compute instance-groups managed set-autoscaling "$MIG" --zone="$Z" --min-num-replicas="$MIN" --max-num-replicas="$MAX" --target-cpu-utilization=0.6 --cool-down-period=60 >/dev/null

  # 6.4 Health check & backend service for Network Load Balancer
  if ! gcloud compute health-checks describe "hc-${APP}-${REGION}" --region="$REGION" >/dev/null 2>&1; then
    echo "    - Creating TCP health check for Network LB"
    gcloud compute health-checks create tcp "hc-${APP}-${REGION}" --region="$REGION" --port="$PORT_TLS" --check-interval=10s --timeout=5s --healthy-threshold=2 --unhealthy-threshold=3
    echo "    - Health check created successfully"
  else 
    echo "    - Health check already exists"
  fi

  if ! gcloud compute backend-services describe "be-${APP}-${REGION}-nlb" --region="$REGION" >/dev/null 2>&1; then
    echo "    - Creating backend service for Network LB (external passthrough)"
    gcloud compute backend-services create "be-${APP}-${REGION}-nlb" \
      --load-balancing-scheme=EXTERNAL \
      --protocol=TCP \
      --region="$REGION" \
      --health-checks="hc-${APP}-${REGION}" \
      --health-checks-region="$REGION"
    echo "    - Backend service created successfully"
  else 
    echo "    - Backend service already exists"
  fi

  # attach MIG if missing
  IG_URL=$(gcloud compute instance-groups managed describe "$MIG" --zone="$Z" --format="value(instanceGroup)")
  if ! gcloud compute backend-services describe "be-${APP}-${REGION}-nlb" --region="$REGION" --format=json | grep -q "$IG_URL"; then
    echo "    - Attaching MIG to Network LB backend service"
    gcloud compute backend-services add-backend "be-${APP}-${REGION}-nlb" \
      --region="$REGION" \
      --instance-group="$MIG" \
      --instance-group-zone="$Z" \
      --balancing-mode=CONNECTION
    echo "    - MIG attached successfully"
  else
    echo "    - MIG already attached to backend service"
  fi

  # 6.5 External IP & Network Load Balancer forwarding rule
  if ! gcloud compute addresses describe "${APP}-ip-${REGION}" --region="$REGION" >/dev/null 2>&1; then
    echo "    - Creating external IP address for Network LB"
    gcloud compute addresses create "${APP}-ip-${REGION}" --region="$REGION"
    echo "    - External IP address created successfully"
  else 
    echo "    - External IP address already exists"
  fi

  # HTTPS forwarding rule (443) - Network Load Balancer
  if ! gcloud compute forwarding-rules describe "fr-${APP}-${REGION}-443" --region="$REGION" >/dev/null 2>&1; then
    echo "    - Creating Network LB forwarding rule for HTTPS (passthrough)"
    gcloud compute forwarding-rules create "fr-${APP}-${REGION}-443" \
      --region="$REGION" \
      --load-balancing-scheme=EXTERNAL \
      --address="${APP}-ip-${REGION}" \
      --ports="$PORT_TLS" \
      --backend-service="be-${APP}-${REGION}-nlb"
    echo "    - HTTPS forwarding rule created successfully"
  else 
    echo "    - HTTPS forwarding rule already exists"
  fi

  # HTTP forwarding rule (80) - Network Load Balancer  
  if ! gcloud compute forwarding-rules describe "fr-${APP}-${REGION}-80" --region="$REGION" >/dev/null 2>&1; then
    echo "    - Creating Network LB forwarding rule for HTTP (redirect)"
    gcloud compute forwarding-rules create "fr-${APP}-${REGION}-80" \
      --region="$REGION" \
      --load-balancing-scheme=EXTERNAL \
      --address="${APP}-ip-${REGION}" \
      --ports="$PORT_HTTP" \
      --backend-service="be-${APP}-${REGION}-nlb"
    echo "    - HTTP forwarding rule created successfully"
  else 
    echo "    - HTTP forwarding rule already exists"
  fi

done

echo "[10/12] DNS A Record - Network Load Balancer IPs"
# Create A record with geolocation policy using Network LB IPs
if ! gcloud dns record-sets list --zone="$DNS_ZONE_NAME" --name="${FQDN}." --type=A --format="value(name)" | grep -q "^${FQDN}.\s*$"; then
  echo "  - Creating geo-distributed A record for ${FQDN} using Network LB IPs"
  
  # Get IP addresses for all regions and build geo routing data
  declare -a GEO_DATA=()
  
  for REGION in "${REGIONS[@]}"; do
    IP=$(gcloud compute addresses describe "${APP}-ip-${REGION}" --region="$REGION" --format='get(address)')
    
    # Use GCP regions directly for geo routing
    GEO_DATA+=("${REGION}=${IP}")
    echo "    - Region $REGION: $IP"
  done
  
  # Join geo data with semicolons
  GEO_POLICY_DATA=$(IFS=';'; echo "${GEO_DATA[*]}")
  
  echo "    - Creating A record with geo routing policy: $GEO_POLICY_DATA"
  gcloud dns record-sets create "${FQDN}." --zone="$DNS_ZONE_NAME" --type=A --ttl=30 \
    --routing-policy-type=GEO \
    --routing-policy-data="$GEO_POLICY_DATA"
    
  echo "  - A record created successfully with geo-routing to closest regions"
else
  echo "  - A record for ${FQDN} already exists, not modifying"
fi

########################################
# 11) OUTPUTS
########################################
echo "[11/12] Outputs"
echo "Network Load Balancer IP addresses (external passthrough):"
for REGION in "${REGIONS[@]}"; do
  IP=$(gcloud compute addresses describe "${APP}-ip-${REGION}" --region="$REGION" --format='get(address)' 2>/dev/null || echo "<not-created>")
  echo "  ${REGION}: ${IP}"
done

echo ""
echo "Backend health status:"
for REGION in "${REGIONS[@]}"; do
  echo "  ${REGION}:"
  gcloud compute backend-services get-health "be-${APP}-${REGION}-nlb" --region="$REGION" --format="table(status.healthStatus[].instance.basename(),status.healthStatus[].healthState)" 2>/dev/null || echo "    - Backend service not ready yet"
done

########################################
# 12) SMOKE TEST REMINDER
########################################
echo "[12/12] Deployment complete"
echo ""
echo "Deployment complete! After DNS propagates, test with:"
echo "  curl -vk https://${FQDN}/healthz"
echo ""
echo "To verify DNS propagation:"
echo "  nslookup ${FQDN}"
echo "  dig ${FQDN}"
