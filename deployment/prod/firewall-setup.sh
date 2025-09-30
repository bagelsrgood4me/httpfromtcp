#!/usr/bin/env bash
# Script to set up firewall rules for the application and certbot
set -euo pipefail

setup_firewall_rules() {
    local app="$1"
    local network="$2"
    local port_tls="$3"
    local port_http="$4"

    echo "  - Setting up firewall rules for $app..."

    # App firewall rules - Allow rules first
    if ! gcloud compute firewall-rules describe "${app}-allow-https" >/dev/null 2>&1; then
        echo "    - Creating HTTPS firewall rule"
        gcloud compute firewall-rules create "${app}-allow-https" --network="$network" --direction=INGRESS --action=ALLOW --rules=tcp:${port_tls} --source-ranges=0.0.0.0/0 --target-tags="$app"
        echo "    - HTTPS firewall rule created successfully"
    else 
        echo "    - ${app}-allow-https firewall rule already exists"
    fi

    if ! gcloud compute firewall-rules describe "${app}-allow-http" >/dev/null 2>&1; then
        echo "    - Creating HTTP firewall rule"
        gcloud compute firewall-rules create "${app}-allow-http"  --network="$network" --direction=INGRESS --action=ALLOW --rules=tcp:${port_http} --source-ranges=0.0.0.0/0 --target-tags="$app"
        echo "    - HTTP firewall rule created successfully"
    else 
        echo "    - ${app}-allow-http firewall rule already exists"
    fi

    if ! gcloud compute firewall-rules describe "${app}-allow-healthcheck" >/dev/null 2>&1; then
        echo "    - Creating health check firewall rule"
        gcloud compute firewall-rules create "${app}-allow-healthcheck"    --network="$network" --direction=INGRESS --action=ALLOW --rules=tcp:${port_tls},tcp:${port_http} --source-ranges=130.211.0.0/22,35.191.0.0/16 --target-tags="$app"
        echo "    - Health check firewall rule created successfully"
    else 
        echo "    - ${app}-allow-healthcheck firewall rule already exists"
    fi

    if ! gcloud compute firewall-rules describe "${app}-allow-ssh" >/dev/null 2>&1; then
        echo "    - Creating IAP SSH access rule for app instances"
        gcloud compute firewall-rules create "${app}-allow-ssh" --network="$network" --direction=INGRESS --action=ALLOW --rules=tcp:22 --source-ranges=35.235.240.0/20 --target-tags="$app" --priority=400
        echo "    - IAP SSH rule created successfully"
    else 
        echo "    - ${app}-allow-ssh rule already exists"
    fi

    # Certbot firewall rules (for certificate bootstrap VM)
    if ! gcloud compute firewall-rules describe "certbot-allow-ssh" >/dev/null 2>&1; then
        echo "    - Creating IAP SSH access rule for certbot instances"
        gcloud compute firewall-rules create "certbot-allow-ssh" --network="$network" --direction=INGRESS --action=ALLOW --rules=tcp:22 --source-ranges=35.235.240.0/20 --target-tags=certbot --priority=400
        echo "    - Certbot SSH rule created successfully"
    else 
        echo "    - certbot-allow-ssh rule already exists"
    fi

    # Explicit deny rules (applied after all allow rules)
    if ! gcloud compute firewall-rules describe "${app}-deny-all" >/dev/null 2>&1; then
        echo "    - Creating explicit deny-all firewall rule for enhanced security"
        gcloud compute firewall-rules create "${app}-deny-all" --network="$network" --direction=INGRESS --action=DENY --rules=all --source-ranges=0.0.0.0/0 --target-tags="$app" --priority=1000
        echo "    - Deny-all firewall rule created successfully"
    else 
        echo "    - ${app}-deny-all firewall rule already exists"
    fi

    if ! gcloud compute firewall-rules describe "certbot-deny-all" >/dev/null 2>&1; then
        echo "    - Creating explicit deny-all firewall rule for certbot instances"
        gcloud compute firewall-rules create "certbot-deny-all" --network="$network" --direction=INGRESS --action=DENY --rules=all --source-ranges=0.0.0.0/0 --target-tags=certbot --priority=500
        echo "    - Certbot deny-all rule created successfully"
    else 
        echo "    - certbot-deny-all rule already exists"
    fi

    # Clean up overly permissive default firewall rules
    echo "    - Cleaning up default firewall rules for enhanced security:"

    # Remove overly permissive default rules
    if gcloud compute firewall-rules describe "default-allow-rdp" >/dev/null 2>&1; then
        echo "      - Removing default-allow-rdp (not needed for Linux VMs)"
        gcloud compute firewall-rules delete "default-allow-rdp" --quiet
        echo "      - default-allow-rdp removed successfully"
    else
        echo "      - default-allow-rdp already removed or doesn't exist"
    fi

    if gcloud compute firewall-rules describe "default-allow-ssh" >/dev/null 2>&1; then
        echo "      - Removing default-allow-ssh (replaced with IAP-based access)"
        gcloud compute firewall-rules delete "default-allow-ssh" --quiet
        echo "      - default-allow-ssh removed successfully"
    else
        echo "      - default-allow-ssh already removed or doesn't exist"
    fi

    echo "  - Firewall setup completed successfully"
}

# If script is being run directly (not sourced), execute with provided arguments
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    setup_firewall_rules "$@"
fi