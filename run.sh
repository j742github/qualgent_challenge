#!/bin/bash

# QualGent Android Automation Agent - Main Execution Script
# This script orchestrates the entire Android automation pipeline

set -euo pipefail

# Configuration
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_DIR="${SCRIPT_DIR}/logs"
RESULTS_DIR="${SCRIPT_DIR}/results"
TIMESTAMP=$(date +"%Y%m%d_%H%M%S")
LOG_FILE="${LOG_DIR}/main_${TIMESTAMP}.log"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Logging function
log() {
    local level=$1
    shift
    local message="$*"
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    echo -e "[$timestamp] [$level] $message" | tee -a "$LOG_FILE"
}

info() { log "INFO" "$@"; }
warn() { log "WARN" "${YELLOW}$*${NC}"; }
error() { log "ERROR" "${RED}$*${NC}"; }
success() { log "SUCCESS" "${GREEN}$*${NC}"; }

# Cleanup function
cleanup() {
    info "Cleaning up processes..."
    # Kill background processes
    if [[ -n "${AGENT_PID:-}" ]]; then
        kill "$AGENT_PID" 2>/dev/null || true
    fi
    if [[ -n "${MONITOR_PID:-}" ]]; then
        kill "$MONITOR_PID" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# Create required directories
setup_directories() {
    info "Setting up directories..."
    mkdir -p "$LOG_DIR" "$RESULTS_DIR" /tmp/android_automation
}

# Validate environment
validate_environment() {
    info "Validating environment..."
    
    local required_vars=(
        "GENYMOTION_API_TOKEN"
        "GOOGLE_CLOUD_PROJECT"
    )
    
    for var in "${required_vars[@]}"; do
        if [[ -z "${!var:-}" ]]; then
            error "Required environment variable $var is not set"
            return 1
        fi
    done
    
    # Check required commands
    local required_commands=("adb" "python3" "node" "curl" "jq")
    for cmd in "${required_commands[@]}"; do
        if ! command -v "$cmd" &> /dev/null; then
            error "Required command '$cmd' is not available"
            return 1
        fi
    done
    
    success "Environment validation passed"
}

# Initialize observability
setup_observability() {
    info "Initializing observability stack..."
    
    # Start Jaeger tracing
    if [[ "${ENABLE_TRACING:-true}" == "true" ]]; then
        info "Starting distributed tracing..."
        export OTEL_EXPORTER_OTLP_ENDPOINT="${JAEGER_ENDPOINT:-http://jaeger:4317}"
        export OTEL_SERVICE_NAME="android-automation-agent"
        export OTEL_RESOURCE_ATTRIBUTES="service.name=android-automation-agent,service.version=1.0.0,environment=${ENVIRONMENT:-development}"
    fi
    
    # Initialize metrics collection
    if [[ "${ENABLE_METRICS:-true}" == "true" ]]; then
        info "Starting metrics collection..."
        "${SCRIPT_DIR}/observability/start_metrics.sh" &
        MONITOR_PID=$!
    fi
    
    success "Observability stack initialized"
}

# Check ADB connectivity
check_adb_connection() {
    info "Checking ADB connectivity..."
    
    # Start ADB server
    adb start-server || {
        error "Failed to start ADB server"
        return 1
    }
    
    # Wait for devices with timeout
    local timeout=60
    local elapsed=0
    
    while [[ $elapsed -lt $timeout ]]; do
        local devices=$(adb devices | grep -c "device$" || echo "0")
        if [[ $devices -gt 0 ]]; then
            success "Connected to $devices Android device(s)"
            adb devices
            return 0
        fi
        
        warn "Waiting for Android devices... ($elapsed/$timeout seconds)"
        sleep 5
        elapsed=$((elapsed + 5))
    done
    
    error "No Android devices detected after $timeout seconds"
    return 1
}

# Connect to Genymotion devices
connect_genymotion() {
    info "Connecting to Genymotion devices..."
    
    if [[ -f "${SCRIPT_DIR}/infra/connect_genymotion.sh" ]]; then
        if "${SCRIPT_DIR}/infra/connect_genymotion.sh"; then
            success "Connected to Genymotion devices"
        else
            error "Failed to connect to Genymotion devices"
            return 1
        fi
    else
        warn "Genymotion connection script not found, assuming local setup"
    fi
}

# Install required Android applications
install_apps() {
    info "Installing required Android applications..."
    
    local app_dir="${SCRIPT_DIR}/apps"
    if [[ -d "$app_dir" ]]; then
        for apk in "$app_dir"/*.apk; do
            if [[ -f "$apk" ]]; then
                info "Installing $(basename "$apk")..."
                adb install -r "$apk" || warn "Failed to install $(basename "$apk")"
            fi
        done
    else
        info "No APK directory found, skipping app installation"
    fi
}

# Start the agent system
start_agent() {
    info "Starting Android automation agent..."
    
    # Set agent configuration
    export PYTHONPATH="${SCRIPT_DIR}/android_world:${SCRIPT_DIR}/agent-starter-pack:${PYTHONPATH:-}"
    export AGENT_CONFIG_PATH="${SCRIPT_DIR}/agents/config/agent_config.json"
    export ANDROID_WORLD_CONFIG_PATH="${SCRIPT_DIR}/agents/config/android_world_config.json"
    
    # Start the agent in background
    cd "${SCRIPT_DIR}/agents"
    python3 -m src.main \
        --log-level "${LOG_LEVEL:-INFO}" \
        --output-dir "$RESULTS_DIR" \
        --max-episodes "${AGENT_MAX_EPISODES:-10}" \
        --timeout "${AGENT_TIMEOUT:-300}" \
        > "${LOG_DIR}/agent_${TIMESTAMP}.log" 2>&1 &
    
    AGENT_PID=$!
    info "Agent started with PID: $AGENT_PID"
}

# Run AndroidWorld tasks
run_android_world() {
    info "Executing AndroidWorld tasks..."
    
    local episodes="${1:-10}"
    local task_config="${SCRIPT_DIR}/agents/config/tasks.json"
    
    if [[ ! -f "$task_config" ]]; then
        warn "Task configuration not found, using default tasks"
        task_config=""
    fi
    
    # Execute AndroidWorld with our agent
    python3 -c "
import sys
sys.path.append('${SCRIPT_DIR}/android_world')
sys.path.append('${SCRIPT_DIR}/agent-starter-pack')
sys.path.append('${SCRIPT_DIR}/agents/src')

from android_world_runner import AndroidWorldRunner
from agent_integration import QualGenAgent

runner = AndroidWorldRunner(
    agent=QualGenAgent(),
    episodes=int('$episodes'),
    output_dir='$RESULTS_DIR',
    log_dir='$LOG_DIR'
)

results = runner.run()
print(f'Execution completed. Results saved to: $RESULTS_DIR')
"
}

# Monitor execution
monitor_execution() {
    info "Monitoring execution..."
    
    while [[ -n "${AGENT_PID:-}" ]] && kill -0 "$AGENT_PID" 2>/dev/null; do
        # Check system resources
        local cpu_usage=$(top -bn1 | grep "Cpu(s)" | sed "s/.*, *\([0-9.]*\)%* id.*/\1/" | awk '{print 100 - $1}')
        local mem_usage=$(free | grep Mem | awk '{printf("%.1f", $3/$2 * 100.0)}')
        
        info "System Status - CPU: ${cpu_usage}%, Memory: ${mem_usage}%"
        
        # Check for any stuck processes
        if ! pgrep -f "android_world" > /dev/null; then
            warn "AndroidWorld process not found, checking agent status..."
        fi
        
        sleep 30
    done
}

# Generate execution report
generate_report() {
    info "Generating execution report..."
    
    local report_file="${RESULTS_DIR}/execution_report_${TIMESTAMP}.md"
    
    cat > "$report_file" << EOF
# Android Automation Execution Report

**Generated**: $(date)
**Duration**: $(date -d@$(($(date +%s) - start_time)) -u +%H:%M:%S)
**Episodes Requested**: ${AGENT_MAX_EPISODES:-10}

## System Information
- **Container**: $(hostname)
- **Python Version**: $(python3 --version)
- **ADB Version**: $(adb --version | head -n1)
- **Node Version**: $(node --version)

## Execution Summary
EOF

    # Add results analysis
    if [[ -f "${RESULTS_DIR}/results.json" ]]; then
        python3 -c "
import json
import os

results_file = '${RESULTS_DIR}/results.json'
if os.path.exists(results_file):
    with open(results_file) as f:
        data = json.load(f)
    
    total_tasks = len(data.get('episodes', []))
    successful = sum(1 for ep in data.get('episodes', []) if ep.get('success', False))
    success_rate = (successful / total_tasks * 100) if total_tasks > 0 else 0
    
    with open('$report_file', 'a') as f:
        f.write(f'''
- **Total Tasks**: {total_tasks}
- **Successful**: {successful}
- **Success Rate**: {success_rate:.1f}%
- **Average Duration**: {data.get('avg_duration', 'N/A')}s

## Detailed Results
See \`results.json\` for complete execution details.
''')
"
    fi
    
    success "Report generated: $report_file"
}

# Main execution flow
main() {
    local start_time=$(date +%s)
    
    info "🚀 Starting QualGent Android Automation Agent"
    info "Timestamp: $(date)"
    info "Log file: $LOG_FILE"
    
    # Setup phase
    setup_directories
    validate_environment
    setup_observability
    
    # Connection phase
    check_adb_connection
    connect_genymotion
    install_apps
    
    # Execution phase
    start_agent
    run_android_world "${AGENT_MAX_EPISODES:-10}"
    
    # Monitoring phase
    monitor_execution &
    
    # Wait for agent to complete
    if [[ -n "${AGENT_PID:-}" ]]; then
        wait "$AGENT_PID" || {
            error "Agent execution failed"
            return 1
        }
    fi
    
    # Reporting phase
    generate_report
    
    local end_time=$(date +%s)
    local duration=$((end_time - start_time))
    
    success "🎉 Execution completed successfully!"
    success "Total duration: $(date -d@$duration -u +%H:%M:%S)"
    success "Results available in: $RESULTS_DIR"
}

# Handle command line arguments
case "${1:-}" in
    --help|-h)
        echo "QualGent Android Automation Agent"
        echo "Usage: $0 [options]"
        echo ""
        echo "Options:"
        echo "  --help, -h     Show this help message"
        echo "  --validate     Validate environment only"
        echo "  --debug        Enable debug mode"
        echo ""
        echo "Environment Variables:"
        echo "  AGENT_MAX_EPISODES   Number of episodes to run (default: 10)"
        echo "  AGENT_TIMEOUT        Timeout per episode in seconds (default: 300)"
        echo "  LOG_LEVEL           Logging level (default: INFO)"
        echo "  ENABLE_TRACING      Enable distributed tracing (default: true)"
        echo "  ENABLE_METRICS      Enable metrics collection (default: true)"
        exit 0
        ;;
    --validate)
        validate_environment
        exit $?
        ;;
    --debug)
        set -x
        main "$@"
        ;;
    *)
        main "$@"
        ;;
esac 