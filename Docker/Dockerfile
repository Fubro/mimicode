FROM node:20-slim

# Install MiMoCode CLI
RUN npm install -g @mimo-ai/cli

# Create app directory
WORKDIR /app

# Copy proxy files
COPY server.mjs ./
COPY Docker/start-docker.sh ./
RUN chmod +x start-docker.sh

# Install curl for health checks
RUN apt-get update && apt-get install -y --no-install-recommends curl && rm -rf /var/lib/apt/lists/*

# Expose ports: 18080 (MiMoCode), 9100 (Proxy)
EXPOSE 9100 18080

# Health check
HEALTHCHECK --interval=15s --timeout=5s --retries=3 \
    CMD curl -f http://localhost:9100/health || exit 1

CMD ["./start-docker.sh"]
