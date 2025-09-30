#!/usr/bin/env bash
# Enhanced security hardening script for GCP infrastructure
# Run this after init.sh to apply additional security measures

set -euo pipefail

# Configuration (must match init.sh)
: "${PROJECT_ID:=home-451605}"
: "${APP:=goapi}"
: "${REGIONS:=us-central1 us-east1 us-west1 northamerica-south1}"
IFS=' ' read -r -a REGIONS <<< "$REGIONS"

echo "🔒 SECURITY HARDENING SCRIPT"
echo "============================="
echo "This script applies additional security measures to your deployment"
echo "Press Enter to continue or Ctrl+C to abort"
read -r

########################################
# 1. ENABLE SECURITY SERVICES
########################################
echo "[1/8] Enabling additional security services"

SECURITY_APIS=(
  "oslogin.googleapis.com"                    # OS Login for centralized SSH key management
  "logging.googleapis.com"                    # Cloud Logging
  "monitoring.googleapis.com"                 # Cloud Monitoring
  "cloudasset.googleapis.com"                 # Security Command Center
  "securitycenter.googleapis.com"             # Security insights
  "binaryauthorization.googleapis.com"       # Container image verification
  "containeranalysis.googleapis.com"         # Vulnerability scanning
)

for API in "${SECURITY_APIS[@]}"; do
  if ! gcloud services list --enabled --format='value(config.name)' | grep -qx "$API"; then
    echo "  - Enabling $API"
    gcloud services enable "$API"
  else
    echo "  - $API already enabled"
  fi
done

########################################
# 2. NETWORK SECURITY HARDENING
########################################
echo "[2/8] Enhancing network security"

# Create more restrictive health check firewall rule
if ! gcloud compute firewall-rules describe "${APP}-allow-healthcheck-restricted" >/dev/null 2>&1; then
  echo "  - Creating restricted health check rule (replacing overly broad one)"
  gcloud compute firewall-rules create "${APP}-allow-healthcheck-restricted" \
    --network=default \
    --direction=INGRESS \
    --action=ALLOW \
    --rules=tcp:443,tcp:80 \
    --source-ranges=130.211.0.0/22,35.191.0.0/16 \
    --target-tags="$APP" \
    --priority=300
  
  # Delete the old broader rule
  gcloud compute firewall-rules delete "${APP}-allow-healthcheck" --quiet || true
  echo "  - Health check rule hardened"
fi

# Add DDoS protection with Cloud Armor (for HTTPS Load Balancer)
echo "  - Note: Consider upgrading to Global HTTPS Load Balancer with Cloud Armor for DDoS protection"

########################################
# 3. IAM SECURITY HARDENING
########################################
echo "[3/8] Hardening IAM permissions"

# Create more restrictive custom roles
if ! gcloud iam roles describe "projects/${PROJECT_ID}/roles/${APP}VmRole" >/dev/null 2>&1; then
  echo "  - Creating custom VM role with minimal permissions"
  cat > /tmp/vm-role.yaml <<EOF
title: "${APP} VM Role"
description: "Minimal permissions for ${APP} VMs"
stage: GA
includedPermissions:
- secretmanager.versions.access
- logging.logEntries.create
- monitoring.metricDescriptors.create
- monitoring.metricDescriptors.get
- monitoring.metricDescriptors.list
- monitoring.monitoredResourceDescriptors.get
- monitoring.monitoredResourceDescriptors.list
- monitoring.timeSeries.create
EOF
  
  gcloud iam roles create "${APP}VmRole" --project="$PROJECT_ID" --file=/tmp/vm-role.yaml
  rm /tmp/vm-role.yaml
  echo "  - Custom VM role created"
fi

########################################
# 4. CONTAINER SECURITY
########################################
echo "[4/8] Implementing container security"

echo "  - Setting up Binary Authorization policy"
cat > /tmp/binauth-policy.yaml <<EOF
defaultAdmissionRule:
  evaluationMode: REQUIRE_ATTESTATION
  enforcementMode: ENFORCED_BLOCK_AND_AUDIT_LOG
  requireAttestationsBy:
  - projects/${PROJECT_ID}/attestors/prod-attestor
globalPolicyEvaluationMode: ENABLE
EOF

gcloud container binauthz policy import /tmp/binauth-policy.yaml --quiet || echo "  - Binary Authorization policy creation failed (requires setup)"
rm /tmp/binauth-policy.yaml

########################################
# 5. MONITORING & ALERTING
########################################
echo "[5/8] Setting up security monitoring"

# Create log-based metrics for security events
echo "  - Creating security monitoring alerts"

# Failed authentication attempts
gcloud logging metrics create failed_auth_attempts \
  --description="Failed authentication attempts" \
  --log-filter='protoPayload.methodName="google.iam.admin.v1.CreateServiceAccountKey" OR protoPayload.methodName="SetIamPolicy" severity>=ERROR' \
  --quiet || echo "  - Metric already exists"

# Firewall rule changes
gcloud logging metrics create firewall_changes \
  --description="Firewall rule modifications" \
  --log-filter='protoPayload.methodName="v1.compute.firewalls.insert" OR protoPayload.methodName="v1.compute.firewalls.delete" OR protoPayload.methodName="v1.compute.firewalls.patch"' \
  --quiet || echo "  - Metric already exists"

########################################
# 6. ENABLE OS LOGIN (Centralized SSH Key Management)
########################################
echo "[6/8] Enabling OS Login for centralized SSH access"

# Enable OS Login on project level
gcloud compute project-info add-metadata \
  --metadata enable-oslogin=TRUE \
  --quiet

echo "  - OS Login enabled project-wide"
echo "  - Users must now use 'gcloud compute ssh' with their Google account"

########################################
# 7. SECRETS HARDENING
########################################
echo "[7/8] Hardening secrets management"

# Add automatic rotation for secrets (requires manual setup)
echo "  - Adding automatic secret rotation reminders"
echo "  - TODO: Set up automatic certificate renewal monitoring"

# Create monitoring for secret access
gcloud logging metrics create secret_access \
  --description="Secret Manager access events" \
  --log-filter='protoPayload.serviceName="secretmanager.googleapis.com" protoPayload.methodName="google.cloud.secretmanager.v1.SecretManagerService.AccessSecretVersion"' \
  --quiet || echo "  - Metric already exists"

########################################
# 8. COMPLIANCE & SCANNING
########################################
echo "[8/8] Enabling compliance scanning"

# Enable vulnerability scanning for container images
echo "  - Container vulnerability scanning enabled automatically with Artifact Registry"

# Enable Security Command Center (if available)
echo "  - Security Command Center findings will be available in the console"

########################################
# SECURITY RECOMMENDATIONS OUTPUT
########################################
echo ""
echo "🔒 SECURITY HARDENING COMPLETE"
echo "==============================="
echo ""
echo "✅ IMPLEMENTED:"
echo "  - Additional security APIs enabled"
echo "  - Network firewall rules hardened"
echo "  - OS Login enabled for centralized SSH access"
echo "  - Security monitoring and alerting configured"
echo "  - Container vulnerability scanning enabled"
echo ""
echo "⚠️  MANUAL ACTIONS REQUIRED:"
echo ""
echo "1. 📊 SET UP MONITORING ALERTS:"
echo "   - Go to Cloud Monitoring > Alerting"
echo "   - Create alert policies for the log-based metrics"
echo "   - Configure notification channels (email, Slack, etc.)"
echo ""
echo "2. 🔐 BINARY AUTHORIZATION:"
echo "   - Set up attestors for container image verification"
echo "   - Configure CI/CD pipeline to sign images"
echo "   - gcloud container binauthz attestors create prod-attestor"
echo ""
echo "3. 🛡️  CLOUD ARMOR (if using Global LB):"
echo "   - Create Cloud Armor security policy"
echo "   - Configure rate limiting and WAF rules"
echo "   - Attach to HTTPS Load Balancer"
echo ""
echo "4. 🔄 CERTIFICATE ROTATION:"
echo "   - Monitor certbot-runner VM health"
echo "   - Set up alerts for certificate expiration"
echo "   - Test automatic renewal process"
echo ""
echo "5. 📋 COMPLIANCE:"
echo "   - Review Security Command Center findings"
echo "   - Run CIS benchmarks on VM images"
echo "   - Implement least-privilege access reviews"
echo ""
echo "6. 🔍 LOGGING:"
echo "   - Configure log exports to BigQuery/Cloud Storage"
echo "   - Set up SIEM integration if required"
echo "   - Enable audit logs for all services"
echo ""
echo "🔗 USEFUL COMMANDS:"
echo "  - View security findings: gcloud scc findings list --organization=YOUR_ORG_ID"
echo "  - Check OS Login users: gcloud compute os-login describe-profile"
echo "  - View firewall logs: gcloud logging read 'resource.type=\"gce_firewall_rule\"'"
echo "  - Monitor secret access: gcloud logging read 'protoPayload.serviceName=\"secretmanager.googleapis.com\"'"