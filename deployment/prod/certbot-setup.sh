#!/usr/bin/env bash
# Script to set up certbot-runner VM and configure TLS certificates
set -euo pipefail

setup_certbot_runner() {
    local zone="$1"
    local email="$2"
    local fqdn="$3"
    local sec_cert="$4"
    local sec_key="$5"
    local network="$6"
    local subnet="$7"
    local cb_sa="$8"
    local project_id="$9"

    echo "  - Setting up certbot VM with external IP for internet access..."
    local region="${zone%-*}"

    # Create firewall rule to allow IAP SSH access to certbot VMs
    if ! gcloud compute firewall-rules describe "allow-iap-ssh-certbot" >/dev/null 2>&1; then
        echo "    - Creating firewall rule to allow IAP SSH access to certbot VMs"
        gcloud compute firewall-rules create "allow-iap-ssh-certbot" \
            --network="$network" \
            --direction=INGRESS \
            --action=ALLOW \
            --rules=tcp:22 \
            --source-ranges=35.235.240.0/20 \
            --target-tags=certbot \
            --priority=400
    else
        echo "    - Firewall rule 'allow-iap-ssh-certbot' already exists, skipping creation"
    fi

    # Create firewall rule to block all other inbound traffic to certbot VMs
    if ! gcloud compute firewall-rules describe "deny-certbot-ingress" >/dev/null 2>&1; then
        echo "    - Creating firewall rule to block other inbound traffic to certbot VMs"
        gcloud compute firewall-rules create "deny-certbot-ingress" \
            --network="$network" \
            --direction=INGRESS \
            --action=DENY \
            --rules=all \
            --source-ranges=0.0.0.0/0 \
            --target-tags=certbot \
            --priority=500
    else
        echo "    - Firewall rule 'deny-certbot-ingress' already exists, skipping creation"
    fi

    local startup_script=$(cat << 'EOSCRIPT'
#!/usr/bin/env bash
set -xe

# Update and install packages
apt-get update && apt-get install -y python3-pip jq
pip3 install certbot certbot-dns-google google-cloud-secret-manager
# Set up Google Cloud DNS credentials for certbot
export GOOGLE_CLOUD_PROJECT=${PROJECT_ID}
certbot certonly --agree-tos --email ${EMAIL} --dns-google --non-interactive -d ${FQDN} \
    --dns-google-propagation-seconds 30
CRT_DIR="/etc/letsencrypt/live/${FQDN}"
[ -d "$CRT_DIR" ] || exit 1
gcloud secrets versions add ${SEC_CERT} --data-file="$CRT_DIR/fullchain.pem"
gcloud secrets versions add ${SEC_KEY} --data-file="$CRT_DIR/privkey.pem"
cat > /etc/cron.daily/certbot-renew << 'EOF'
#!/bin/sh
export GOOGLE_CLOUD_PROJECT=${PROJECT_ID}
certbot renew --dns-google --quiet --deploy-hook "bash -c 'CRT_DIR=/etc/letsencrypt/live/${FQDN}' && gcloud secrets versions add ${SEC_CERT} --data-file=\$CRT_DIR/fullchain.pem && gcloud secrets versions add ${SEC_KEY} --data-file=\$CRT_DIR/privkey.pem"
EOF
chmod +x /etc/cron.daily/certbot-renew
EOSCRIPT
)

    startup_script=${startup_script//'${EMAIL}'/$email}
    startup_script=${startup_script//'${FQDN}'/$fqdn}
    startup_script=${startup_script//'${SEC_CERT}'/$sec_cert}
    startup_script=${startup_script//'${SEC_KEY}'/$sec_key}
    startup_script=${startup_script//'${PROJECT_ID}'/$project_id}

    echo "Certbot Runner Configuration:"
    echo "========================="
    echo "Zone:             $zone"
    echo "Email:            $email"
    echo "FQDN:             $fqdn"
    echo "Secret Cert:      $sec_cert"
    echo "Secret Key:       $sec_key"
    echo "Network:          $network"
    echo "Subnet:           $subnet"
    echo "Service Account:  $cb_sa"
    echo "Project ID:       $project_id"
    echo "========================="
    echo "Press Enter to continue with certbot VM creation, or Ctrl+C to abort"
    read -r

    if ! gcloud compute instances describe certbot-runner --zone="$zone" >/dev/null 2>&1; then
        echo "  - Creating certbot-runner VM in zone $zone"
        gcloud compute instances create certbot-runner \
            --zone="$zone" \
            --machine-type=e2-micro \
            --network-interface="network=$network,subnet=$subnet" \
            --service-account="$cb_sa" \
            --scopes=https://www.googleapis.com/auth/cloud-platform \
            --tags=certbot \
            --image-family=ubuntu-2204-lts \
            --image-project=ubuntu-os-cloud \
            --metadata="startup-script=$startup_script"
        echo "  - VM created successfully"
    else
        echo "  - certbot-runner VM already exists in zone $zone, skipping creation"
    fi
}

# If script is being run directly (not sourced), execute with provided arguments
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    setup_certbot_runner "$@"
fi