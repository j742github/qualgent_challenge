#!/bin/bash

# QualGent Android Automation Agent - Evaluation Script
# Runs N episodes, aggregates metrics, and generates comprehensive reports

set -euo pipefail

# Configuration
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
RESULTS_DIR="${PROJECT_ROOT}/results"
LOGS_DIR="${PROJECT_ROOT}/logs"
TIMESTAMP=$(date +"%Y%m%d_%H%M%S")
EVALUATION_ID="eval_${TIMESTAMP}"

# Default values
DEFAULT_EPISODES=50
DEFAULT_TIMEOUT=300
DEFAULT_PARALLEL_WORKERS=3
DEFAULT_OUTPUT_FORMAT="json,csv,html"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
PURPLE='\033[0;35m'
CYAN='\033[0;36m'
NC='\033[0m'

# Logging
log() {
    local level=$1
    local message=$2
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    echo -e "[$timestamp] [${level}] ${message}" | tee -a "${LOGS_DIR}/evaluation_${TIMESTAMP}.log"
}

info() { log "INFO" "${GREEN}$1${NC}"; }
warn() { log "WARN" "${YELLOW}$1${NC}"; }
error() { log "ERROR" "${RED}$1${NC}"; }
success() { log "SUCCESS" "${PURPLE}$1${NC}"; }
debug() { log "DEBUG" "${CYAN}$1${NC}"; }

# Help function
show_help() {
    cat << EOF
QualGent Android Automation Agent - Evaluation Script

Usage: $0 [OPTIONS]

Options:
    --episodes N           Number of episodes to run (default: ${DEFAULT_EPISODES})
    --timeout N            Timeout per episode in seconds (default: ${DEFAULT_TIMEOUT})
    --parallel N           Number of parallel workers (default: ${DEFAULT_PARALLEL_WORKERS})
    --config FILE          Configuration file path
    --output-format FORMAT Comma-separated formats: json,csv,html,report (default: ${DEFAULT_OUTPUT_FORMAT})
    --device-filter FILTER Device filter (e.g., "pixel", "galaxy")
    --task-type TYPE       Specific task type to test
    --difficulty LEVEL     Difficulty level: easy,medium,hard,all (default: all)
    --dry-run              Show what would be executed without running
    --continue-on-error    Continue evaluation even if some episodes fail
    --generate-report      Generate detailed HTML report
    --upload-results       Upload results to cloud storage
    --help, -h             Show this help message

Examples:
    $0 --episodes 100 --parallel 5
    $0 --episodes 25 --task-type "ui_interaction" --difficulty "medium"
    $0 --episodes 50 --generate-report --upload-results
    $0 --dry-run --episodes 10

Environment Variables:
    AGENT_MODEL           AI model to use (default: gpt-4o-mini)
    GENYMOTION_API_TOKEN  Genymotion API token
    GOOGLE_CLOUD_PROJECT  Google Cloud project ID
    EVALUATION_WEBHOOK    Webhook URL for notifications

EOF
}

# Parse command line arguments
parse_arguments() {
    EPISODES=${DEFAULT_EPISODES}
    TIMEOUT=${DEFAULT_TIMEOUT}
    PARALLEL_WORKERS=${DEFAULT_PARALLEL_WORKERS}
    OUTPUT_FORMAT=${DEFAULT_OUTPUT_FORMAT}
    CONFIG_FILE=""
    DEVICE_FILTER=""
    TASK_TYPE=""
    DIFFICULTY="all"
    DRY_RUN=false
    CONTINUE_ON_ERROR=false
    GENERATE_REPORT=false
    UPLOAD_RESULTS=false
    
    while [[ $# -gt 0 ]]; do
        case $1 in
            --episodes)
                EPISODES="$2"
                shift 2
                ;;
            --timeout)
                TIMEOUT="$2"
                shift 2
                ;;
            --parallel)
                PARALLEL_WORKERS="$2"
                shift 2
                ;;
            --config)
                CONFIG_FILE="$2"
                shift 2
                ;;
            --output-format)
                OUTPUT_FORMAT="$2"
                shift 2
                ;;
            --device-filter)
                DEVICE_FILTER="$2"
                shift 2
                ;;
            --task-type)
                TASK_TYPE="$2"
                shift 2
                ;;
            --difficulty)
                DIFFICULTY="$2"
                shift 2
                ;;
            --dry-run)
                DRY_RUN=true
                shift
                ;;
            --continue-on-error)
                CONTINUE_ON_ERROR=true
                shift
                ;;
            --generate-report)
                GENERATE_REPORT=true
                shift
                ;;
            --upload-results)
                UPLOAD_RESULTS=true
                shift
                ;;
            --help|-h)
                show_help
                exit 0
                ;;
            *)
                error "Unknown option: $1"
                show_help
                exit 1
                ;;
        esac
    done
}

# Validate environment and setup
validate_setup() {
    info "Validating evaluation setup..."
    
    # Create directories
    mkdir -p "$RESULTS_DIR" "$LOGS_DIR"
    mkdir -p "${RESULTS_DIR}/${EVALUATION_ID}"
    
    # Check required commands
    local required_commands=("python3" "adb" "jq" "curl")
    for cmd in "${required_commands[@]}"; do
        if ! command -v "$cmd" &> /dev/null; then
            error "Required command '$cmd' not found"
            return 1
        fi
    done
    
    # Validate episodes count
    if [[ $EPISODES -lt 1 || $EPISODES -gt 1000 ]]; then
        error "Episodes must be between 1 and 1000"
        return 1
    fi
    
    # Check parallel workers
    if [[ $PARALLEL_WORKERS -lt 1 || $PARALLEL_WORKERS -gt 10 ]]; then
        error "Parallel workers must be between 1 and 10"
        return 1
    fi
    
    # Validate Android devices
    local connected_devices=$(adb devices | grep -c "device$" || echo "0")
    if [[ $connected_devices -eq 0 ]]; then
        error "No Android devices connected"
        return 1
    fi
    
    info "Connected to $connected_devices Android device(s)"
    
    # Test Python agent
    if ! python3 -c "from agents.src.main import main" 2>/dev/null; then
        error "Python agent not properly installed"
        return 1
    fi
    
    success "Setup validation passed"
    return 0
}

# Execute evaluation episodes
run_evaluation() {
    info "Starting evaluation: $EPISODES episodes with $PARALLEL_WORKERS workers"
    
    local start_time=$(date +%s)
    local results_file="${RESULTS_DIR}/${EVALUATION_ID}/raw_results.json"
    local progress_file="${RESULTS_DIR}/${EVALUATION_ID}/progress.json"
    
    # Initialize progress tracking
    echo '{"completed": 0, "successful": 0, "failed": 0, "running": 0}' > "$progress_file"
    
    # Prepare agent configuration
    local agent_args=(
        "--max-episodes" "$EPISODES"
        "--timeout" "$TIMEOUT"
        "--output-dir" "${RESULTS_DIR}/${EVALUATION_ID}"
        "--log-level" "INFO"
    )
    
    if [[ -n "$CONFIG_FILE" ]]; then
        agent_args+=("--config" "$CONFIG_FILE")
    fi
    
    # Set environment variables
    export EVALUATION_ID="$EVALUATION_ID"
    export PARALLEL_WORKERS="$PARALLEL_WORKERS"
    export CONTINUE_ON_ERROR="$CONTINUE_ON_ERROR"
    
    if [[ "$DRY_RUN" == "true" ]]; then
        info "DRY RUN - Would execute: python3 -m agents.src.main ${agent_args[*]}"
        return 0
    fi
    
    # Start background progress monitor
    monitor_progress &
    local monitor_pid=$!
    
    # Execute evaluation
    info "Executing agent evaluation..."
    if python3 -m agents.src.main "${agent_args[@]}"; then
        success "Agent evaluation completed successfully"
    else
        error "Agent evaluation failed"
        if [[ "$CONTINUE_ON_ERROR" != "true" ]]; then
            kill $monitor_pid 2>/dev/null || true
            return 1
        fi
    fi
    
    # Stop progress monitor
    kill $monitor_pid 2>/dev/null || true
    
    local end_time=$(date +%s)
    local duration=$((end_time - start_time))
    
    info "Evaluation completed in $(date -d@$duration -u +%H:%M:%S)"
}

# Monitor evaluation progress
monitor_progress() {
    local progress_file="${RESULTS_DIR}/${EVALUATION_ID}/progress.json"
    
    while true; do
        if [[ -f "$progress_file" ]]; then
            local completed=$(jq -r '.completed // 0' "$progress_file")
            local successful=$(jq -r '.successful // 0' "$progress_file")
            local failed=$(jq -r '.failed // 0' "$progress_file")
            local success_rate=0
            
            if [[ $completed -gt 0 ]]; then
                success_rate=$(echo "scale=1; $successful * 100 / $completed" | bc -l)
            fi
            
            debug "Progress: $completed/$EPISODES episodes ($success_rate% success rate)"
        fi
        
        sleep 10
    done
}

# Aggregate results and generate metrics
aggregate_results() {
    info "Aggregating evaluation results..."
    
    local results_dir="${RESULTS_DIR}/${EVALUATION_ID}"
    local raw_results="$results_dir/results.json"
    
    if [[ ! -f "$raw_results" ]]; then
        error "Results file not found: $raw_results"
        return 1
    fi
    
    # Generate aggregated metrics using Python
    python3 << EOF
import json
import sys
import os
from pathlib import Path
from datetime import datetime
import statistics

# Load results
results_file = "${raw_results}"
with open(results_file) as f:
    data = json.load(f)

execution_summary = data.get('execution_summary', {})
detailed_results = data.get('detailed_results', [])

# Calculate comprehensive metrics
total_episodes = len(detailed_results)
successful_episodes = sum(1 for r in detailed_results if r.get('success', False))
failed_episodes = total_episodes - successful_episodes
success_rate = (successful_episodes / total_episodes * 100) if total_episodes > 0 else 0

durations = [r.get('duration', 0) for r in detailed_results if r.get('duration')]
avg_duration = statistics.mean(durations) if durations else 0
median_duration = statistics.median(durations) if durations else 0
p95_duration = statistics.quantiles(durations, n=20)[18] if len(durations) >= 20 else max(durations) if durations else 0
p99_duration = statistics.quantiles(durations, n=100)[98] if len(durations) >= 100 else max(durations) if durations else 0

# Task type analysis
task_types = {}
for result in detailed_results:
    task = result.get('task', {})
    task_type = task.get('type', 'unknown')
    if task_type not in task_types:
        task_types[task_type] = {'total': 0, 'successful': 0}
    task_types[task_type]['total'] += 1
    if result.get('success'):
        task_types[task_type]['successful'] += 1

# Error analysis
error_types = {}
for result in detailed_results:
    if not result.get('success') and result.get('error'):
        error = str(result['error'])[:100]  # Truncate long errors
        error_types[error] = error_types.get(error, 0) + 1

# Performance metrics
total_duration = sum(durations)
episodes_per_minute = (total_episodes / (total_duration / 60)) if total_duration > 0 else 0

# Flakiness analysis (simple heuristic)
flaky_tasks = []
task_success_rates = {}
for result in detailed_results:
    task_name = result.get('task', {}).get('name', 'unknown')
    if task_name not in task_success_rates:
        task_success_rates[task_name] = {'total': 0, 'successful': 0}
    task_success_rates[task_name]['total'] += 1
    if result.get('success'):
        task_success_rates[task_name]['successful'] += 1

for task_name, stats in task_success_rates.items():
    if stats['total'] >= 3:  # Only consider tasks run multiple times
        success_rate = stats['successful'] / stats['total']
        if 0.2 < success_rate < 0.8:  # Flaky range
            flaky_tasks.append({
                'task': task_name,
                'success_rate': success_rate,
                'runs': stats['total']
            })

# Generate aggregated results
aggregated_results = {
    'evaluation_id': '${EVALUATION_ID}',
    'timestamp': datetime.now().isoformat(),
    'configuration': {
        'total_episodes': ${EPISODES},
        'timeout_seconds': ${TIMEOUT},
        'parallel_workers': ${PARALLEL_WORKERS},
        'task_type_filter': '${TASK_TYPE}' or None,
        'difficulty_filter': '${DIFFICULTY}' if '${DIFFICULTY}' != 'all' else None
    },
    'summary': {
        'total_episodes': total_episodes,
        'successful_episodes': successful_episodes,
        'failed_episodes': failed_episodes,
        'success_rate': round(success_rate, 2),
        'total_duration_seconds': round(total_duration, 2),
        'average_duration_seconds': round(avg_duration, 2),
        'median_duration_seconds': round(median_duration, 2),
        'p95_duration_seconds': round(p95_duration, 2),
        'p99_duration_seconds': round(p99_duration, 2),
        'episodes_per_minute': round(episodes_per_minute, 2)
    },
    'task_type_breakdown': {
        task_type: {
            'total': stats['total'],
            'successful': stats['successful'],
            'success_rate': round((stats['successful'] / stats['total'] * 100), 2)
        }
        for task_type, stats in task_types.items()
    },
    'error_analysis': dict(sorted(error_types.items(), key=lambda x: x[1], reverse=True)[:10]),
    'flakiness_report': sorted(flaky_tasks, key=lambda x: x['runs'], reverse=True)[:10],
    'performance_insights': {
        'fastest_episode': min(durations) if durations else 0,
        'slowest_episode': max(durations) if durations else 0,
        'duration_std_dev': round(statistics.stdev(durations), 2) if len(durations) > 1 else 0,
        'success_rate_trend': 'stable'  # Could be enhanced with trend analysis
    }
}

# Save aggregated results
output_file = '${results_dir}/aggregated_results.json'
with open(output_file, 'w') as f:
    json.dump(aggregated_results, f, indent=2)

print(f"Aggregated results saved to: {output_file}")
EOF
    
    success "Results aggregation completed"
}

# Generate output in different formats
generate_outputs() {
    info "Generating output files in requested formats..."
    
    local results_dir="${RESULTS_DIR}/${EVALUATION_ID}"
    local aggregated_file="$results_dir/aggregated_results.json"
    
    if [[ ! -f "$aggregated_file" ]]; then
        error "Aggregated results file not found"
        return 1
    fi
    
    IFS=',' read -ra formats <<< "$OUTPUT_FORMAT"
    
    for format in "${formats[@]}"; do
        case "$format" in
            "json")
                info "JSON output already generated"
                ;;
            "csv")
                generate_csv_output "$aggregated_file" "$results_dir"
                ;;
            "html")
                generate_html_output "$aggregated_file" "$results_dir"
                ;;
            "report")
                generate_markdown_report "$aggregated_file" "$results_dir"
                ;;
            *)
                warn "Unknown output format: $format"
                ;;
        esac
    done
}

# Generate CSV output
generate_csv_output() {
    local aggregated_file="$1"
    local output_dir="$2"
    local csv_file="$output_dir/results.csv"
    
    info "Generating CSV output..."
    
    python3 << EOF
import json
import csv
from pathlib import Path

with open('${aggregated_file}') as f:
    data = json.load(f)

# Generate summary CSV
with open('${csv_file}', 'w', newline='') as f:
    writer = csv.writer(f)
    
    # Header
    writer.writerow(['Metric', 'Value'])
    
    # Summary metrics
    summary = data['summary']
    for key, value in summary.items():
        writer.writerow([key.replace('_', ' ').title(), value])
    
    # Task type breakdown
    writer.writerow(['', ''])
    writer.writerow(['Task Type', 'Total', 'Successful', 'Success Rate %'])
    
    for task_type, stats in data['task_type_breakdown'].items():
        writer.writerow([task_type, stats['total'], stats['successful'], stats['success_rate']])

print("CSV output generated: ${csv_file}")
EOF
}

# Generate HTML output
generate_html_output() {
    local aggregated_file="$1"
    local output_dir="$2"
    local html_file="$output_dir/results.html"
    
    info "Generating HTML output..."
    
    python3 << EOF
import json
import html
from datetime import datetime

with open('${aggregated_file}') as f:
    data = json.load(f)

html_content = f"""
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>QualGent Android Automation - Evaluation Results</title>
    <style>
        body {{ font-family: 'Segoe UI', Tahoma, Geneva, Verdana, sans-serif; margin: 40px; background: #f5f5f5; }}
        .container {{ max-width: 1200px; margin: 0 auto; background: white; padding: 30px; border-radius: 8px; box-shadow: 0 2px 10px rgba(0,0,0,0.1); }}
        h1 {{ color: #2c3e50; border-bottom: 3px solid #3498db; padding-bottom: 10px; }}
        h2 {{ color: #34495e; margin-top: 30px; }}
        .metrics-grid {{ display: grid; grid-template-columns: repeat(auto-fit, minmax(250px, 1fr)); gap: 20px; margin: 20px 0; }}
        .metric-card {{ background: #ecf0f1; padding: 20px; border-radius: 6px; text-align: center; }}
        .metric-value {{ font-size: 2em; font-weight: bold; color: #2980b9; }}
        .metric-label {{ color: #7f8c8d; text-transform: uppercase; font-size: 0.9em; }}
        table {{ width: 100%; border-collapse: collapse; margin: 20px 0; }}
        th, td {{ padding: 12px; text-align: left; border-bottom: 1px solid #ddd; }}
        th {{ background-color: #3498db; color: white; }}
        .success {{ color: #27ae60; font-weight: bold; }}
        .error {{ color: #e74c3c; font-weight: bold; }}
        .warning {{ color: #f39c12; font-weight: bold; }}
        .footer {{ margin-top: 30px; padding-top: 20px; border-top: 1px solid #ddd; color: #7f8c8d; text-align: center; }}
    </style>
</head>
<body>
    <div class="container">
        <h1>🚀 QualGent Android Automation - Evaluation Results</h1>
        <p><strong>Evaluation ID:</strong> {data['evaluation_id']}</p>
        <p><strong>Generated:</strong> {datetime.now().strftime('%Y-%m-%d %H:%M:%S')}</p>
        
        <h2>📊 Summary Metrics</h2>
        <div class="metrics-grid">
            <div class="metric-card">
                <div class="metric-value">{data['summary']['total_episodes']}</div>
                <div class="metric-label">Total Episodes</div>
            </div>
            <div class="metric-card">
                <div class="metric-value success">{data['summary']['success_rate']}%</div>
                <div class="metric-label">Success Rate</div>
            </div>
            <div class="metric-card">
                <div class="metric-value">{data['summary']['average_duration_seconds']:.1f}s</div>
                <div class="metric-label">Avg Duration</div>
            </div>
            <div class="metric-card">
                <div class="metric-value">{data['summary']['episodes_per_minute']:.1f}</div>
                <div class="metric-label">Episodes/Min</div>
            </div>
        </div>
        
        <h2>📱 Task Type Breakdown</h2>
        <table>
            <tr><th>Task Type</th><th>Total</th><th>Successful</th><th>Success Rate</th></tr>
"""

for task_type, stats in data['task_type_breakdown'].items():
    success_class = 'success' if stats['success_rate'] >= 80 else 'warning' if stats['success_rate'] >= 60 else 'error'
    html_content += f"""
            <tr>
                <td>{html.escape(task_type)}</td>
                <td>{stats['total']}</td>
                <td>{stats['successful']}</td>
                <td class="{success_class}">{stats['success_rate']:.1f}%</td>
            </tr>
"""

html_content += f"""
        </table>
        
        <h2>🔍 Error Analysis</h2>
        <table>
            <tr><th>Error Message</th><th>Count</th></tr>
"""

for error, count in list(data['error_analysis'].items())[:10]:
    html_content += f"""
            <tr>
                <td>{html.escape(error)}</td>
                <td class="error">{count}</td>
            </tr>
"""

html_content += f"""
        </table>
        
        <h2>⚡ Performance Insights</h2>
        <div class="metrics-grid">
            <div class="metric-card">
                <div class="metric-value">{data['performance_insights']['fastest_episode']:.1f}s</div>
                <div class="metric-label">Fastest Episode</div>
            </div>
            <div class="metric-card">
                <div class="metric-value">{data['performance_insights']['slowest_episode']:.1f}s</div>
                <div class="metric-label">Slowest Episode</div>
            </div>
            <div class="metric-card">
                <div class="metric-value">{data['summary']['p95_duration_seconds']:.1f}s</div>
                <div class="metric-label">P95 Duration</div>
            </div>
            <div class="metric-card">
                <div class="metric-value">{data['summary']['p99_duration_seconds']:.1f}s</div>
                <div class="metric-label">P99 Duration</div>
            </div>
        </div>
        
        <div class="footer">
            <p>Generated by QualGent Android Automation Agent | {datetime.now().strftime('%Y-%m-%d %H:%M:%S')}</p>
        </div>
    </div>
</body>
</html>
"""

with open('${html_file}', 'w') as f:
    f.write(html_content)

print("HTML report generated: ${html_file}")
EOF
}

# Generate markdown report
generate_markdown_report() {
    local aggregated_file="$1"
    local output_dir="$2"
    local report_file="$output_dir/report.md"
    
    info "Generating Markdown report..."
    
    python3 << EOF
import json
from datetime import datetime

with open('${aggregated_file}') as f:
    data = json.load(f)

report_content = f"""# QualGent Android Automation - Evaluation Report

**Evaluation ID:** {data['evaluation_id']}  
**Generated:** {datetime.now().strftime('%Y-%m-%d %H:%M:%S')}  
**Episodes:** {data['summary']['total_episodes']}  
**Duration:** {data['summary']['total_duration_seconds']:.1f} seconds  

## 📊 Executive Summary

- **Success Rate:** {data['summary']['success_rate']:.1f}%
- **Episodes Completed:** {data['summary']['successful_episodes']}/{data['summary']['total_episodes']}
- **Average Duration:** {data['summary']['average_duration_seconds']:.1f} seconds
- **Throughput:** {data['summary']['episodes_per_minute']:.1f} episodes per minute

## 📱 Task Performance by Type

| Task Type | Total | Successful | Success Rate |
|-----------|-------|------------|--------------|
"""

for task_type, stats in data['task_type_breakdown'].items():
    report_content += f"| {task_type} | {stats['total']} | {stats['successful']} | {stats['success_rate']:.1f}% |\n"

report_content += f"""

## ⚡ Performance Metrics

- **Fastest Episode:** {data['performance_insights']['fastest_episode']:.1f}s
- **Slowest Episode:** {data['performance_insights']['slowest_episode']:.1f}s
- **Median Duration:** {data['summary']['median_duration_seconds']:.1f}s
- **95th Percentile:** {data['summary']['p95_duration_seconds']:.1f}s
- **99th Percentile:** {data['summary']['p99_duration_seconds']:.1f}s
- **Standard Deviation:** {data['performance_insights']['duration_std_dev']:.1f}s

## 🔍 Error Analysis

| Error Message | Occurrences |
|---------------|-------------|
"""

for error, count in list(data['error_analysis'].items())[:10]:
    error_truncated = error[:80] + "..." if len(error) > 80 else error
    report_content += f"| {error_truncated} | {count} |\n"

if data['flakiness_report']:
    report_content += f"""

## 🎯 Flakiness Report

Tasks showing inconsistent behavior:

| Task | Success Rate | Runs |
|------|--------------|------|
"""
    
    for flaky_task in data['flakiness_report']:
        report_content += f"| {flaky_task['task']} | {flaky_task['success_rate']:.1f}% | {flaky_task['runs']} |\n"

report_content += f"""

## 🏁 Recommendations

Based on the evaluation results:

"""

# Generate recommendations based on metrics
if data['summary']['success_rate'] < 70:
    report_content += "- ⚠️ **Low success rate detected** - Review task definitions and agent logic\n"
elif data['summary']['success_rate'] > 95:
    report_content += "- ✅ **Excellent success rate** - Consider increasing task complexity\n"

if data['summary']['average_duration_seconds'] > 120:
    report_content += "- 🐌 **High average duration** - Optimize action sequences and reduce wait times\n"

if len(data['flakiness_report']) > 0:
    report_content += f"- 🎯 **{len(data['flakiness_report'])} flaky tasks identified** - Focus on improving consistency\n"

if data['summary']['episodes_per_minute'] < 1:
    report_content += "- ⚡ **Low throughput** - Consider parallel execution or infrastructure scaling\n"

report_content += """

---
*Generated by QualGent Android Automation Agent*
"""

with open('${report_file}', 'w') as f:
    f.write(report_content)

print("Markdown report generated: ${report_file}")
EOF
}

# Upload results to cloud storage
upload_results() {
    if [[ "$UPLOAD_RESULTS" != "true" ]]; then
        return 0
    fi
    
    info "Uploading results to cloud storage..."
    
    local results_dir="${RESULTS_DIR}/${EVALUATION_ID}"
    local bucket="${GOOGLE_CLOUD_PROJECT}-android-automation-results"
    
    if command -v gsutil &> /dev/null; then
        if gsutil -m cp -r "$results_dir" "gs://$bucket/evaluations/"; then
            success "Results uploaded to gs://$bucket/evaluations/${EVALUATION_ID}"
        else
            warn "Failed to upload results to cloud storage"
        fi
    else
        warn "gsutil not available - skipping cloud upload"
    fi
}

# Send notification webhook
send_notification() {
    if [[ -z "${EVALUATION_WEBHOOK:-}" ]]; then
        return 0
    fi
    
    info "Sending evaluation notification..."
    
    local results_file="${RESULTS_DIR}/${EVALUATION_ID}/aggregated_results.json"
    local summary=$(jq -c '.summary' "$results_file")
    
    local payload=$(jq -n \
        --arg evaluation_id "$EVALUATION_ID" \
        --argjson summary "$summary" \
        --arg timestamp "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{
            "evaluation_id": $evaluation_id,
            "timestamp": $timestamp,
            "summary": $summary,
            "message": "Android automation evaluation completed"
        }')
    
    if curl -s -X POST -H "Content-Type: application/json" -d "$payload" "$EVALUATION_WEBHOOK" > /dev/null; then
        info "Notification sent successfully"
    else
        warn "Failed to send notification webhook"
    fi
}

# Print final summary
print_summary() {
    info "Evaluation Summary"
    echo "==================="
    
    local results_file="${RESULTS_DIR}/${EVALUATION_ID}/aggregated_results.json"
    
    if [[ -f "$results_file" ]]; then
        echo "📁 Results Directory: ${RESULTS_DIR}/${EVALUATION_ID}"
        echo "📊 Success Rate: $(jq -r '.summary.success_rate' "$results_file")%"
        echo "⏱️  Average Duration: $(jq -r '.summary.average_duration_seconds' "$results_file")s"
        echo "🚀 Episodes per Minute: $(jq -r '.summary.episodes_per_minute' "$results_file")"
        echo ""
        echo "Available outputs:"
        ls -la "${RESULTS_DIR}/${EVALUATION_ID}"/*.{json,csv,html,md} 2>/dev/null || true
    else
        error "Results file not found"
    fi
}

# Main execution
main() {
    info "🚀 QualGent Android Automation - Evaluation Script"
    info "=================================================="
    
    parse_arguments "$@"
    
    if ! validate_setup; then
        error "Setup validation failed"
        exit 1
    fi
    
    # Execute evaluation
    if ! run_evaluation; then
        error "Evaluation execution failed"
        exit 1
    fi
    
    # Process results
    if ! aggregate_results; then
        error "Results aggregation failed"
        exit 1
    fi
    
    # Generate outputs
    generate_outputs
    
    # Upload results if requested
    upload_results
    
    # Send notifications
    send_notification
    
    # Print summary
    print_summary
    
    success "🎉 Evaluation completed successfully!"
    success "Results available at: ${RESULTS_DIR}/${EVALUATION_ID}"
}

# Execute main function
main "$@" 