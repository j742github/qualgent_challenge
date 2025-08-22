#!/bin/bash

# QualGent Android Automation Agent - Docker Entrypoint
# Handles container initialization and setup

set -euo pipefail

# Colors for output
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

echo -e "${GREEN}🚀 QualGent Android Automation Agent${NC}"
echo -e "${GREEN}========================================${NC}"

# Initialize ADB
echo -e "${YELLOW}Initializing ADB server...${NC}"
adb start-server

# Set up Android environment
echo -e "${YELLOW}Setting up Android environment...${NC}"
mkdir -p /root/.android
echo "# ADB key" > /root/.android/adbkey

# Wait for ADB to be ready
sleep 2

# Set proper permissions
chmod +x /app/run.sh /app/scripts/*.sh /app/agents/*.sh 2>/dev/null || true

# Start background services if needed
if [[ "${ENABLE_BACKGROUND_SERVICES:-false}" == "true" ]]; then
    echo -e "${YELLOW}Starting background services...${NC}"
    # Add any background service startup here
fi

echo -e "${GREEN}Container initialization complete!${NC}"
echo -e "${GREEN}Starting main application...${NC}"

# Execute the main command
exec "$@" 