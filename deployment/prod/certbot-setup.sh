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

    echo "  - Setting up NAT components for certbot..."
    local region="${zone%-*}"
    
    # Create Cloud Router for NAT if it doesn't exist
    if ! gcloud compute routers describe "certbot-nat-router" --region="$region" >/dev/null 2>&1; then
        echo "    - Creating NAT router"
        gcloud compute routers create "certbot-nat-router" \
            --network="$network" \
            --region="$region"
    fi
    
    # Create Cloud NAT if it doesn't exist
    if ! gcloud compute routers nats describe "certbot-nat" --router="certbot-nat-router" --region="$region" >/dev/null 2>&1; then
        echo "    - Creating NAT configuration"
        gcloud compute routers nats create "certbot-nat" \
            --router="certbot-nat-router" \
            --region="$region" \
            --nat-all-subnet-ip-ranges \
            --auto-allocate-nat-external-ips
    fi

    # Create firewall rule to DENY all egress traffic by default
    if ! gcloud compute firewall-rules describe "deny-all-egress" >/dev/null 2>&1; then
        echo "    - Creating default deny egress rule"
        gcloud compute firewall-rules create "deny-all-egress" \
            --network="$network" \
            --direction=EGRESS \
            --action=DENY \
            --rules=all \
            --destination-ranges=0.0.0.0/0 \
            --priority=1000
    fi

    # Create firewall rule to allow egress traffic ONLY for certbot-tagged instances
    if ! gcloud compute firewall-rules describe "allow-certbot-egress" >/dev/null 2>&1; then
        echo "    - Creating firewall rule for certbot egress"
        gcloud compute firewall-rules create "allow-certbot-egress" \
            --network="$network" \
            --direction=EGRESS \
            --action=ALLOW \
            --rules=all \
            --destination-ranges=0.0.0.0/0 \
            --target-tags=certbot \
            --priority=500
    fi

    # Create firewall rule to allow Private Google Access for all VMs (Google APIs)
    if ! gcloud compute firewall-rules describe "allow-private-google-access" >/dev/null 2>&1; then
        echo "    - Creating firewall rule for Private Google Access"
        gcloud compute firewall-rules create "allow-private-google-access" \
            --network="$network" \
            --direction=EGRESS \
            --action=ALLOW \
            --rules=tcp:443,tcp:80 \
            --destination-ranges=199.36.153.8/30,199.36.153.4/30 \
            --priority=500
    fi

    local startup_script=$(cat << 'EOSCRIPT'
#!/usr/bin/env bash
set -xe

# Update and install packages
apt-get update && apt-get install -y python3-pip jq
pip3 install certbot certbot-dns-google google-cloud-secret-manager
certbot certonly --agree-tos --email ${EMAIL} --dns-google --non-interactive -d ${FQDN} --dns-google-propagation-seconds 30
CRT_DIR="/etc/letsencrypt/live/${FQDN}"
[ -d "$CRT_DIR" ] || exit 1
gcloud secrets versions add ${SEC_CERT} --data-file="$CRT_DIR/fullchain.pem"
gcloud secrets versions add ${SEC_KEY} --data-file="$CRT_DIR/privkey.pem"
cat > /etc/cron.daily/certbot-renew << 'EOF'
#!/bin/sh
certbot renew --dns-google --quiet --deploy-hook "bash -c 'CRT_DIR=/etc/letsencrypt/live/${FQDN}' && gcloud secrets versions add ${SEC_CERT} --data-file=\$CRT_DIR/fullchain.pem && gcloud secrets versions add ${SEC_KEY} --data-file=\$CRT_DIR/privkey.pem"
EOF
chmod +x /etc/cron.daily/certbot-renew
EOSCRIPT
)

    startup_script=${startup_script//'${EMAIL}'/$email}
    startup_script=${startup_script//'${FQDN}'/$fqdn}
    startup_script=${startup_script//'${SEC_CERT}'/$sec_cert}
    startup_script=${startup_script//'${SEC_KEY}'/$sec_key}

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
    echo "========================="
    read -r

    if ! gcloud compute instances describe certbot-runner --zone="$zone" >/dev/null 2>&1; then
        echo "  - Creating certbot-runner VM in zone $zone"
        gcloud compute instances create certbot-runner \
            --zone="$zone" \
            --machine-type=e2-micro \
            --network-interface="network=$network,subnet=$subnet,no-address" \
            --service-account="$cb_sa" \
            --scopes=https://www.googleapis.com/auth/cloud-platform \
            --tags=certbot \
            --image-family=ubuntu-2204-lts \
            --image-project=ubuntu-os-cloud \
            --metadata="startup-script=$startup_script"
        echo "  - VM created successfully"
    else
        echo "  - certbot‑runner VM already exists in zone $zone"
    fi
}

# If script is being run directly (not sourced), execute with provided arguments
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    setup_certbot_runner "$@"
fi