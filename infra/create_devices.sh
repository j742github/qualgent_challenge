#!/bin/bash

# QualGent Android Automation - Genymotion Device Provisioning
# Creates and configures Android emulators in Genymotion Cloud

set -euo pipefail

# Configuration
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE="${SCRIPT_DIR}/../logs/genymotion_provisioning.log"
CONFIG_FILE="${SCRIPT_DIR}/genymotion_config.json"

# Colors
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

# Logging
log() {
    echo -e "$(date '+%Y-%m-%d %H:%M:%S') [$1] $2" | tee -a "$LOG_FILE"
}

info() { log "INFO" "${GREEN}$1${NC}"; }
warn() { log "WARN" "${YELLOW}$1${NC}"; }
error() { log "ERROR" "${RED}$1${NC}"; }

# Validate prerequisites
validate_prerequisites() {
    info "Validating prerequisites..."
    
    # Check required environment variables
    if [[ -z "${GENYMOTION_API_TOKEN:-}" ]]; then
        error "GENYMOTION_API_TOKEN environment variable is required"
        exit 1
    fi
    
    if [[ -z "${GENYMOTION_ORGANIZATION:-}" ]]; then
        error "GENYMOTION_ORGANIZATION environment variable is required"
        exit 1
    fi
    
    # Check required tools
    if ! command -v curl &> /dev/null; then
        error "curl is required but not installed"
        exit 1
    fi
    
    if ! command -v jq &> /dev/null; then
        error "jq is required but not installed"
        exit 1
    fi
    
    info "Prerequisites validation passed"
}

# Create Genymotion API client
call_genymotion_api() {
    local method="$1"
    local endpoint="$2"
    local data="${3:-}"
    local response_code
    
    info "API Call: $method $endpoint"
    
    if [[ -n "$data" ]]; then
        response_code=$(curl -s -w "%{http_code}" \
            -X "$method" \
            -H "Authorization: Bearer $GENYMOTION_API_TOKEN" \
            -H "Content-Type: application/json" \
            -d "$data" \
            "https://api.genymotion.com/v1$endpoint" \
            -o /tmp/genymotion_response.json)
    else
        response_code=$(curl -s -w "%{http_code}" \
            -X "$method" \
            -H "Authorization: Bearer $GENYMOTION_API_TOKEN" \
            "https://api.genymotion.com/v1$endpoint" \
            -o /tmp/genymotion_response.json)
    fi
    
    if [[ $response_code -ge 200 && $response_code -lt 300 ]]; then
        cat /tmp/genymotion_response.json
    else
        error "API call failed with status $response_code"
        cat /tmp/genymotion_response.json >&2
        return 1
    fi
}

# Get available device templates
get_device_templates() {
    info "Fetching available device templates..."
    
    call_genymotion_api "GET" "/recipes" | jq -r '.[] | select(.name | contains("Google Pixel") or contains("Samsung Galaxy")) | {name: .name, uuid: .uuid, android_version: .android_version}' > /tmp/device_templates.json
    
    info "Available device templates saved to /tmp/device_templates.json"
}

# Create device instance
create_device_instance() {
    local template_uuid="$1"
    local instance_name="$2"
    local instance_data
    
    info "Creating device instance: $instance_name"
    
    instance_data=$(jq -n \
        --arg template_uuid "$template_uuid" \
        --arg name "$instance_name" \
        '{
            "recipe_uuid": $template_uuid,
            "name": $name,
            "adb_tunnel_setup": true,
            "adb_tunnel": true
        }')
    
    local response
    response=$(call_genymotion_api "POST" "/instances" "$instance_data")
    
    local instance_uuid
    instance_uuid=$(echo "$response" | jq -r '.uuid')
    
    if [[ "$instance_uuid" != "null" && -n "$instance_uuid" ]]; then
        info "Device instance created with UUID: $instance_uuid"
        echo "$instance_uuid"
    else
        error "Failed to create device instance"
        return 1
    fi
}

# Start device instance
start_device_instance() {
    local instance_uuid="$1"
    
    info "Starting device instance: $instance_uuid"
    
    call_genymotion_api "PUT" "/instances/$instance_uuid/start" "" > /dev/null
    
    # Wait for device to be ready
    local timeout=300
    local elapsed=0
    
    while [[ $elapsed -lt $timeout ]]; do
        local status
        status=$(call_genymotion_api "GET" "/instances/$instance_uuid" | jq -r '.state')
        
        case "$status" in
            "ONLINE")
                info "Device instance is online and ready"
                return 0
                ;;
            "STARTING")
                info "Device is starting... ($elapsed/$timeout seconds)"
                ;;
            "ERROR"|"OFFLINE")
                error "Device failed to start (status: $status)"
                return 1
                ;;
            *)
                warn "Unknown device status: $status"
                ;;
        esac
        
        sleep 10
        elapsed=$((elapsed + 10))
    done
    
    error "Device failed to start within $timeout seconds"
    return 1
}

# Get device ADB connection details
get_device_adb_details() {
    local instance_uuid="$1"
    
    info "Getting ADB connection details for: $instance_uuid"
    
    local response
    response=$(call_genymotion_api "GET" "/instances/$instance_uuid")
    
    local adb_tunnel_setup
    adb_tunnel_setup=$(echo "$response" | jq -r '.adb_tunnel_setup')
    
    if [[ "$adb_tunnel_setup" == "true" ]]; then
        local adb_serial_port
        adb_serial_port=$(echo "$response" | jq -r '.adb_serial_port')
        
        echo "localhost:$adb_serial_port"
    else
        error "ADB tunnel not set up for device"
        return 1
    fi
}

# Create device pool
create_device_pool() {
    local pool_size="${DEVICE_POOL_SIZE:-3}"
    local device_type="${DEVICE_TYPE:-Google Pixel 7}"
    local android_version="${ANDROID_VERSION:-13.0}"
    
    info "Creating device pool with $pool_size instances"
    
    # Find suitable template
    get_device_templates
    
    local template_uuid
    template_uuid=$(jq -r --arg device_type "$device_type" --arg android_version "$android_version" \
        'select(.name | contains($device_type)) | select(.android_version | contains($android_version)) | .uuid' \
        /tmp/device_templates.json | head -n1)
    
    if [[ -z "$template_uuid" || "$template_uuid" == "null" ]]; then
        error "No suitable device template found for $device_type with Android $android_version"
        return 1
    fi
    
    info "Using template UUID: $template_uuid"
    
    # Create instances
    local instance_uuids=()
    local adb_endpoints=()
    
    for i in $(seq 1 "$pool_size"); do
        local instance_name="qualgen-android-$i"
        local instance_uuid
        
        instance_uuid=$(create_device_instance "$template_uuid" "$instance_name")
        if [[ $? -eq 0 ]]; then
            instance_uuids+=("$instance_uuid")
            
            # Start the instance
            if start_device_instance "$instance_uuid"; then
                local adb_endpoint
                adb_endpoint=$(get_device_adb_details "$instance_uuid")
                adb_endpoints+=("$adb_endpoint")
                
                info "Device $i ready: $adb_endpoint"
            else
                warn "Failed to start device $i"
            fi
        else
            warn "Failed to create device $i"
        fi
    done
    
    # Save device pool information
    local pool_info
    pool_info=$(jq -n \
        --argjson instance_uuids "$(printf '%s\n' "${instance_uuids[@]}" | jq -R . | jq -s .)" \
        --argjson adb_endpoints "$(printf '%s\n' "${adb_endpoints[@]}" | jq -R . | jq -s .)" \
        '{
            "created_at": now | strftime("%Y-%m-%dT%H:%M:%SZ"),
            "pool_size": ($instance_uuids | length),
            "template_uuid": "'$template_uuid'",
            "instance_uuids": $instance_uuids,
            "adb_endpoints": $adb_endpoints
        }')
    
    echo "$pool_info" > "${SCRIPT_DIR}/device_pool.json"
    
    info "Device pool created successfully!"
    info "Pool size: ${#instance_uuids[@]}"
    info "ADB endpoints: ${adb_endpoints[*]}"
    info "Pool information saved to: ${SCRIPT_DIR}/device_pool.json"
}

# Cleanup device pool
cleanup_device_pool() {
    info "Cleaning up existing device pool..."
    
    if [[ -f "${SCRIPT_DIR}/device_pool.json" ]]; then
        local instance_uuids
        instance_uuids=$(jq -r '.instance_uuids[]' "${SCRIPT_DIR}/device_pool.json")
        
        for uuid in $instance_uuids; do
            info "Stopping and deleting instance: $uuid"
            call_genymotion_api "PUT" "/instances/$uuid/stop" "" > /dev/null || true
            sleep 5
            call_genymotion_api "DELETE" "/instances/$uuid" > /dev/null || true
        done
        
        rm -f "${SCRIPT_DIR}/device_pool.json"
        info "Cleanup completed"
    else
        info "No existing device pool found"
    fi
}

# List current devices
list_devices() {
    info "Listing current device instances..."
    
    local response
    response=$(call_genymotion_api "GET" "/instances")
    
    echo "$response" | jq -r '.[] | "\(.name) (\(.uuid)) - \(.state)"'
}

# Health check for devices
health_check() {
    info "Performing health check on device pool..."
    
    if [[ ! -f "${SCRIPT_DIR}/device_pool.json" ]]; then
        error "No device pool found"
        return 1
    fi
    
    local instance_uuids
    instance_uuids=$(jq -r '.instance_uuids[]' "${SCRIPT_DIR}/device_pool.json")
    
    local healthy=0
    local total=0
    
    for uuid in $instance_uuids; do
        ((total++))
        
        local status
        status=$(call_genymotion_api "GET" "/instances/$uuid" | jq -r '.state')
        
        if [[ "$status" == "ONLINE" ]]; then
            info "Device $uuid: HEALTHY"
            ((healthy++))
        else
            warn "Device $uuid: UNHEALTHY ($status)"
        fi
    done
    
    info "Health check complete: $healthy/$total devices healthy"
    
    if [[ $healthy -eq $total ]]; then
        return 0
    else
        return 1
    fi
}

# Main function
main() {
    mkdir -p "${SCRIPT_DIR}/../logs"
    
    case "${1:-create}" in
        create)
            validate_prerequisites
            create_device_pool
            ;;
        cleanup)
            validate_prerequisites
            cleanup_device_pool
            ;;
        list)
            validate_prerequisites
            list_devices
            ;;
        health)
            validate_prerequisites
            health_check
            ;;
        *)
            echo "Usage: $0 {create|cleanup|list|health}"
            echo ""
            echo "Commands:"
            echo "  create    Create new device pool"
            echo "  cleanup   Remove all devices"
            echo "  list      List current devices"
            echo "  health    Check device pool health"
            echo ""
            echo "Environment Variables:"
            echo "  GENYMOTION_API_TOKEN     Your Genymotion API token"
            echo "  GENYMOTION_ORGANIZATION  Your Genymotion organization ID"
            echo "  DEVICE_POOL_SIZE        Number of devices to create (default: 3)"
            echo "  DEVICE_TYPE             Device model (default: Google Pixel 7)"
            echo "  ANDROID_VERSION         Android version (default: 13.0)"
            exit 1
            ;;
    esac
}

main "$@" 