#!/bin/bash

# QualGent Android Automation - Genymotion ADB Connection
# Connects to provisioned Genymotion devices via ADB

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEVICE_POOL_FILE="${SCRIPT_DIR}/device_pool.json"

# Colors
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

info() { echo -e "${GREEN}[INFO]${NC} $1"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; }

# Check if device pool exists
if [[ ! -f "$DEVICE_POOL_FILE" ]]; then
    error "Device pool not found. Run './create_devices.sh create' first."
    exit 1
fi

info "Connecting to Genymotion device pool..."

# Start ADB server
adb start-server

# Read ADB endpoints from device pool
endpoints=$(jq -r '.adb_endpoints[]' "$DEVICE_POOL_FILE")

if [[ -z "$endpoints" ]]; then
    error "No ADB endpoints found in device pool"
    exit 1
fi

connected=0
total=0

# Connect to each device
for endpoint in $endpoints; do
    ((total++))
    info "Connecting to device: $endpoint"
    
    if adb connect "$endpoint" | grep -q "connected"; then
        info "✓ Connected to $endpoint"
        ((connected++))
    else
        warn "✗ Failed to connect to $endpoint"
    fi
done

info "Connection summary: $connected/$total devices connected"

# List connected devices
info "Connected devices:"
adb devices

if [[ $connected -gt 0 ]]; then
    info "Successfully connected to Genymotion devices"
    exit 0
else
    error "Failed to connect to any devices"
    exit 1
fi 