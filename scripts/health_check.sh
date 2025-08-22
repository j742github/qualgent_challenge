#!/bin/bash

# QualGent Android Automation Agent - Health Check Script
# Comprehensive health monitoring for all system components

set -euo pipefail

# Configuration
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
HEALTH_CHECK_TIMEOUT=30
CRITICAL_SERVICES_REQUIRED=3

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# Health check results
declare -A HEALTH_RESULTS
declare -A SERVICE_STATUS
OVERALL_HEALTH="HEALTHY"

# Logging
log() {
    local level=$1
    local message=$2
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    echo -e "[$timestamp] [${level}] ${message}"
}

info() { log "INFO" "${BLUE}$1${NC}"; }
warn() { log "WARN" "${YELLOW}$1${NC}"; }
error() { log "ERROR" "${RED}$1${NC}"; }
success() { log "SUCCESS" "${GREEN}$1${NC}"; }

# Check if service is running
is_service_running() {
    local service_name="$1"
    local port="$2"
    local host="${3:-localhost}"
    
    if timeout $HEALTH_CHECK_TIMEOUT bash -c "echo >/dev/tcp/$host/$port" 2>/dev/null; then
        return 0
    else
        return 1
    fi
}

# Check HTTP endpoint
check_http_endpoint() {
    local name="$1"
    local url="$2"
    local expected_status="${3:-200}"
    
    info "Checking $name: $url"
    
    local response
    local status_code
    
    if response=$(curl -s -w "%{http_code}" -m $HEALTH_CHECK_TIMEOUT "$url" 2>/dev/null); then
        status_code="${response: -3}"
        
        if [[ "$status_code" == "$expected_status" ]]; then
            success "$name is healthy (HTTP $status_code)"
            HEALTH_RESULTS["$name"]="HEALTHY"
            SERVICE_STATUS["$name"]="UP"
            return 0
        else
            error "$name returned HTTP $status_code (expected $expected_status)"
            HEALTH_RESULTS["$name"]="UNHEALTHY"
            SERVICE_STATUS["$name"]="DOWN"
            OVERALL_HEALTH="UNHEALTHY"
            return 1
        fi
    else
        error "$name is not responding"
        HEALTH_RESULTS["$name"]="UNHEALTHY"
        SERVICE_STATUS["$name"]="DOWN"
        OVERALL_HEALTH="UNHEALTHY"
        return 1
    fi
}

# Check database connectivity
check_database() {
    info "Checking database connectivity..."
    
    if command -v pg_isready &> /dev/null; then
        if pg_isready -h localhost -p 5432 -U qualgen -d android_automation -t $HEALTH_CHECK_TIMEOUT; then
            success "PostgreSQL database is healthy"
            HEALTH_RESULTS["database"]="HEALTHY"
            SERVICE_STATUS["database"]="UP"
        else
            error "PostgreSQL database is not responding"
            HEALTH_RESULTS["database"]="UNHEALTHY"
            SERVICE_STATUS["database"]="DOWN"
            OVERALL_HEALTH="UNHEALTHY"
        fi
    else
        warn "pg_isready not available, skipping database check"
        HEALTH_RESULTS["database"]="UNKNOWN"
        SERVICE_STATUS["database"]="UNKNOWN"
    fi
}

# Check Redis connectivity
check_redis() {
    info "Checking Redis connectivity..."
    
    if command -v redis-cli &> /dev/null; then
        if timeout $HEALTH_CHECK_TIMEOUT redis-cli -h localhost -p 6379 ping | grep -q "PONG"; then
            success "Redis is healthy"
            HEALTH_RESULTS["redis"]="HEALTHY"
            SERVICE_STATUS["redis"]="UP"
        else
            error "Redis is not responding"
            HEALTH_RESULTS["redis"]="UNHEALTHY"
            SERVICE_STATUS["redis"]="DOWN"
            OVERALL_HEALTH="UNHEALTHY"
        fi
    else
        warn "redis-cli not available, checking port connectivity"
        if is_service_running "redis" 6379; then
            success "Redis port is accessible"
            HEALTH_RESULTS["redis"]="HEALTHY"
            SERVICE_STATUS["redis"]="UP"
        else
            error "Redis port is not accessible"
            HEALTH_RESULTS["redis"]="UNHEALTHY"
            SERVICE_STATUS["redis"]="DOWN"
            OVERALL_HEALTH="UNHEALTHY"
        fi
    fi
}

# Check ADB connectivity
check_adb() {
    info "Checking ADB connectivity..."
    
    if command -v adb &> /dev/null; then
        # Start ADB server if not running
        adb start-server &> /dev/null || true
        
        # Check ADB server status
        if adb devices &> /dev/null; then
            local device_count=$(adb devices | grep -c "device$" || echo "0")
            
            if [[ $device_count -gt 0 ]]; then
                success "ADB is healthy with $device_count connected device(s)"
                HEALTH_RESULTS["adb"]="HEALTHY"
                SERVICE_STATUS["adb"]="UP"
            else
                warn "ADB server is running but no devices connected"
                HEALTH_RESULTS["adb"]="DEGRADED"
                SERVICE_STATUS["adb"]="DEGRADED"
            fi
        else
            error "ADB server is not responding"
            HEALTH_RESULTS["adb"]="UNHEALTHY"
            SERVICE_STATUS["adb"]="DOWN"
            OVERALL_HEALTH="UNHEALTHY"
        fi
    else
        error "ADB command not available"
        HEALTH_RESULTS["adb"]="UNHEALTHY"
        SERVICE_STATUS["adb"]="DOWN"
        OVERALL_HEALTH="UNHEALTHY"
    fi
}

# Check system resources
check_system_resources() {
    info "Checking system resources..."
    
    # Check disk space
    local disk_usage=$(df / | awk 'NR==2 {print $5}' | sed 's/%//')
    if [[ $disk_usage -lt 90 ]]; then
        success "Disk usage is healthy ($disk_usage%)"
        HEALTH_RESULTS["disk"]="HEALTHY"
    elif [[ $disk_usage -lt 95 ]]; then
        warn "Disk usage is high ($disk_usage%)"
        HEALTH_RESULTS["disk"]="DEGRADED"
    else
        error "Disk usage is critical ($disk_usage%)"
        HEALTH_RESULTS["disk"]="UNHEALTHY"
        OVERALL_HEALTH="UNHEALTHY"
    fi
    
    # Check memory usage
    local mem_usage=$(free | grep Mem | awk '{printf("%.0f", $3/$2 * 100.0)}')
    if [[ $mem_usage -lt 85 ]]; then
        success "Memory usage is healthy ($mem_usage%)"
        HEALTH_RESULTS["memory"]="HEALTHY"
    elif [[ $mem_usage -lt 95 ]]; then
        warn "Memory usage is high ($mem_usage%)"
        HEALTH_RESULTS["memory"]="DEGRADED"
    else
        error "Memory usage is critical ($mem_usage%)"
        HEALTH_RESULTS["memory"]="UNHEALTHY"
        OVERALL_HEALTH="UNHEALTHY"
    fi
    
    # Check CPU load
    local cpu_load=$(uptime | awk -F'load average:' '{print $2}' | awk '{print $1}' | sed 's/,//')
    local cpu_cores=$(nproc)
    local cpu_usage=$(echo "scale=0; $cpu_load * 100 / $cpu_cores" | bc -l)
    
    if [[ $cpu_usage -lt 80 ]]; then
        success "CPU load is healthy (${cpu_usage}%)"
        HEALTH_RESULTS["cpu"]="HEALTHY"
    elif [[ $cpu_usage -lt 100 ]]; then
        warn "CPU load is high (${cpu_usage}%)"
        HEALTH_RESULTS["cpu"]="DEGRADED"
    else
        error "CPU load is critical (${cpu_usage}%)"
        HEALTH_RESULTS["cpu"]="UNHEALTHY"
        OVERALL_HEALTH="UNHEALTHY"
    fi
}

# Check application logs for errors
check_application_logs() {
    info "Checking application logs for recent errors..."
    
    local log_dir="${PROJECT_ROOT}/logs"
    local error_count=0
    
    if [[ -d "$log_dir" ]]; then
        # Check for errors in the last 5 minutes
        error_count=$(find "$log_dir" -name "*.log" -mmin -5 -exec grep -c "ERROR\|CRITICAL\|FATAL" {} \; 2>/dev/null | awk '{sum += $1} END {print sum+0}')
        
        if [[ $error_count -eq 0 ]]; then
            success "No recent errors found in application logs"
            HEALTH_RESULTS["logs"]="HEALTHY"
        elif [[ $error_count -lt 10 ]]; then
            warn "Found $error_count recent errors in application logs"
            HEALTH_RESULTS["logs"]="DEGRADED"
        else
            error "Found $error_count recent errors in application logs"
            HEALTH_RESULTS["logs"]="UNHEALTHY"
            OVERALL_HEALTH="UNHEALTHY"
        fi
    else
        warn "Log directory not found: $log_dir"
        HEALTH_RESULTS["logs"]="UNKNOWN"
    fi
}

# Check Docker containers (if running in Docker)
check_docker_containers() {
    if command -v docker &> /dev/null && docker info &> /dev/null; then
        info "Checking Docker containers..."
        
        local container_count=$(docker ps -q | wc -l)
        local unhealthy_containers=$(docker ps --filter "health=unhealthy" -q | wc -l)
        
        if [[ $unhealthy_containers -eq 0 ]]; then
            success "All $container_count Docker containers are healthy"
            HEALTH_RESULTS["containers"]="HEALTHY"
        else
            error "$unhealthy_containers out of $container_count containers are unhealthy"
            HEALTH_RESULTS["containers"]="UNHEALTHY"
            OVERALL_HEALTH="UNHEALTHY"
        fi
    fi
}

# Generate health report
generate_health_report() {
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    local report_file="${PROJECT_ROOT}/results/health_report_$(date +%Y%m%d_%H%M%S).json"
    
    # Create results directory if it doesn't exist
    mkdir -p "$(dirname "$report_file")"
    
    # Generate JSON report
    cat > "$report_file" << EOF
{
    "timestamp": "$timestamp",
    "overall_health": "$OVERALL_HEALTH",
    "checks": {
EOF
    
    local first_item=true
    for service in "${!HEALTH_RESULTS[@]}"; do
        if [[ "$first_item" == true ]]; then
            first_item=false
        else
            echo "," >> "$report_file"
        fi
        
        cat >> "$report_file" << EOF
        "$service": {
            "status": "${HEALTH_RESULTS[$service]}",
            "service_status": "${SERVICE_STATUS[$service]:-UNKNOWN}"
        }
EOF
    done
    
    cat >> "$report_file" << EOF
    },
    "summary": {
        "total_checks": ${#HEALTH_RESULTS[@]},
        "healthy_checks": $(printf '%s\n' "${HEALTH_RESULTS[@]}" | grep -c "HEALTHY" || echo "0"),
        "unhealthy_checks": $(printf '%s\n' "${HEALTH_RESULTS[@]}" | grep -c "UNHEALTHY" || echo "0"),
        "degraded_checks": $(printf '%s\n' "${HEALTH_RESULTS[@]}" | grep -c "DEGRADED" || echo "0")
    }
}
EOF
    
    info "Health report generated: $report_file"
}

# Print health summary
print_health_summary() {
    echo ""
    echo "==============================================="
    echo "🏥 QualGent Android Agent - Health Summary"
    echo "==============================================="
    echo ""
    
    printf "%-25s %s\n" "Overall Health:" "$OVERALL_HEALTH"
    echo ""
    printf "%-25s %-10s %s\n" "Component" "Status" "Health"
    echo "-----------------------------------------------"
    
    for service in "${!HEALTH_RESULTS[@]}"; do
        printf "%-25s %-10s %s\n" "$service" "${SERVICE_STATUS[$service]:-UNKNOWN}" "${HEALTH_RESULTS[$service]}"
    done
    
    echo ""
    echo "Legend: HEALTHY=✅ DEGRADED=⚠️ UNHEALTHY=❌ UNKNOWN=❓"
    echo "==============================================="
}

# Main health check function
main() {
    info "🏥 Starting comprehensive health check..."
    
    # Core application checks
    check_http_endpoint "main-api" "http://localhost:8080/health"
    check_http_endpoint "metrics" "http://localhost:8090/metrics"
    
    # Infrastructure checks
    check_database
    check_redis
    check_adb
    
    # Observability stack checks
    check_http_endpoint "prometheus" "http://localhost:9090/-/healthy"
    check_http_endpoint "grafana" "http://localhost:3000/api/health"
    check_http_endpoint "jaeger" "http://localhost:16686/"
    
    # System resource checks
    check_system_resources
    
    # Application health checks
    check_application_logs
    check_docker_containers
    
    # Generate reports
    generate_health_report
    print_health_summary
    
    # Exit with appropriate code
    if [[ "$OVERALL_HEALTH" == "HEALTHY" ]]; then
        success "🎉 All systems are healthy!"
        exit 0
    elif [[ "$OVERALL_HEALTH" == "DEGRADED" ]]; then
        warn "⚠️ Some systems are degraded but operational"
        exit 1
    else
        error "❌ Critical health issues detected!"
        exit 2
    fi
}

# Handle command line arguments
case "${1:-}" in
    --json-only)
        generate_health_report
        cat "${PROJECT_ROOT}/results/health_report_$(date +%Y%m%d_)*.json" | tail -n1
        exit 0
        ;;
    --quiet)
        main > /dev/null 2>&1
        exit $?
        ;;
    --help|-h)
        echo "QualGent Android Agent Health Check"
        echo "Usage: $0 [options]"
        echo ""
        echo "Options:"
        echo "  --json-only    Output only JSON health report"
        echo "  --quiet        Run silently, only exit codes"
        echo "  --help, -h     Show this help message"
        exit 0
        ;;
    *)
        main "$@"
        ;;
esac 