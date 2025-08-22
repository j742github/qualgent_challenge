# Multi-stage build for QualGent Android Automation Agent
FROM node:18-bullseye-slim AS agent-builder

# Install system dependencies for agent
RUN apt-get update && apt-get install -y \
    python3 \
    python3-pip \
    git \
    curl \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app/agent
COPY agents/package*.json ./
RUN npm ci --only=production

COPY agents/ ./
RUN npm run build

# Android development stage
FROM ubuntu:22.04 AS android-base

# Prevent interactive prompts during package installation
ENV DEBIAN_FRONTEND=noninteractive

# Install system dependencies
RUN apt-get update && apt-get install -y \
    curl \
    wget \
    unzip \
    git \
    python3 \
    python3-pip \
    openjdk-11-jdk \
    android-tools-adb \
    android-tools-fastboot \
    usbutils \
    xvfb \
    x11-utils \
    libxtst6 \
    libxrender1 \
    libxi6 \
    socat \
    netcat \
    jq \
    && rm -rf /var/lib/apt/lists/*

# Set Java environment
ENV JAVA_HOME=/usr/lib/jvm/java-11-openjdk-amd64

# Install Android SDK
ENV ANDROID_HOME=/opt/android-sdk
ENV ANDROID_SDK_ROOT=${ANDROID_HOME}
ENV PATH=${PATH}:${ANDROID_HOME}/tools:${ANDROID_HOME}/platform-tools:${ANDROID_HOME}/cmdline-tools/latest/bin

RUN mkdir -p ${ANDROID_HOME}/cmdline-tools && \
    wget -q https://dl.google.com/android/repository/commandlinetools-linux-9477386_latest.zip -O /tmp/cmdline-tools.zip && \
    unzip -q /tmp/cmdline-tools.zip -d ${ANDROID_HOME}/cmdline-tools && \
    mv ${ANDROID_HOME}/cmdline-tools/cmdline-tools ${ANDROID_HOME}/cmdline-tools/latest && \
    rm /tmp/cmdline-tools.zip

# Accept licenses and install platform tools
RUN yes | sdkmanager --licenses >/dev/null 2>&1 && \
    sdkmanager "platform-tools" "build-tools;34.0.0" "platforms;android-34"

# Production stage
FROM android-base AS production

WORKDIR /app

# Copy Python requirements and install dependencies
COPY requirements.txt ./
RUN pip3 install --no-cache-dir -r requirements.txt

# Copy built agent from builder stage
COPY --from=agent-builder /app/agent/dist ./agents/dist
COPY --from=agent-builder /app/agent/node_modules ./agents/node_modules
COPY --from=agent-builder /app/agent/package*.json ./agents/

# Copy application code
COPY scripts/ ./scripts/
COPY agents/ ./agents/
COPY observability/ ./observability/
COPY tests/ ./tests/
COPY run.sh ./
COPY docker-entrypoint.sh ./

# Copy AndroidWorld setup
RUN git clone https://github.com/google-research/android_world.git /app/android_world && \
    cd /app/android_world && \
    pip3 install -e .

# Install Google's agent-starter-pack dependencies
RUN git clone https://github.com/google/agent-starter-pack.git /app/agent-starter-pack && \
    cd /app/agent-starter-pack && \
    pip3 install -e .

# Create necessary directories
RUN mkdir -p /app/results /app/logs /app/data /root/.android

# Set up ADB server configuration
RUN echo 'export ADB_VENDOR_KEY=/root/.android' >> ~/.bashrc

# Make scripts executable
RUN chmod +x /app/run.sh /app/docker-entrypoint.sh /app/scripts/*.sh /app/agents/*.sh

# Set up observability
ENV OTEL_EXPORTER_OTLP_ENDPOINT=http://jaeger:4317
ENV OTEL_SERVICE_NAME=android-automation-agent
ENV OTEL_RESOURCE_ATTRIBUTES=service.name=android-automation-agent,service.version=1.0.0

# Expose ports for debugging and monitoring
EXPOSE 5037 8080 8090 4317 14268

# Health check
HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
    CMD ./scripts/health_check.sh || exit 1

# Use custom entrypoint for initialization
ENTRYPOINT ["/app/docker-entrypoint.sh"]
CMD ["/app/run.sh"] 