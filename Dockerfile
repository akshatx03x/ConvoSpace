# ====================================================
# ConvoSpace - Production Single Dockerfile for AWS ECS
# Multi-stage build: Frontend + Backend Monolith
# ====================================================

# ----------------------------------------------------
# Stage 1: Build Frontend (Vite / React SPA)
# ----------------------------------------------------
FROM node:20-alpine AS frontend-builder
WORKDIR /app/frontend

# Build-time arguments for Vite environment variables
ARG VITE_API_BASE_URL=""
ARG VITE_GOOGLE_CLIENT_ID=""

ENV VITE_API_BASE_URL=$VITE_API_BASE_URL
ENV VITE_GOOGLE_CLIENT_ID=$VITE_GOOGLE_CLIENT_ID

COPY frontend/package*.json ./
RUN npm ci

COPY frontend/ ./
RUN npm run build

# ----------------------------------------------------
# Stage 2: Install Backend Production Dependencies
# ----------------------------------------------------
FROM node:20-bookworm-slim AS backend-deps
WORKDIR /app/backend

# Install build dependencies for native C++ modules (e.g. bcrypt)
RUN apt-get update && apt-get install -y --no-install-recommends \
    python3 \
    make \
    g++ \
    && rm -rf /var/lib/apt/lists/*

COPY backend/package*.json ./
RUN npm ci --omit=dev && npm cache clean --force

# ----------------------------------------------------
# Stage 3: Production Runtime Image
# ----------------------------------------------------
FROM node:20-bookworm-slim AS runner
WORKDIR /app

ENV NODE_ENV=production
ENV PORT=5000

# Create uploads directory and public static asset directory with non-root ownership
RUN mkdir -p /app/uploads /app/public && chown -R node:node /app

# Copy production node_modules from backend-deps stage
COPY --chown=node:node --from=backend-deps /app/backend/node_modules ./node_modules

# Copy backend application source code
COPY --chown=node:node backend/ ./

# Copy compiled frontend assets from frontend-builder stage into backend public/ directory
COPY --chown=node:node --from=frontend-builder /app/frontend/dist ./public

# Run as non-root user for security best practices
USER node

EXPOSE 5000

# AWS ECS & Docker native Healthcheck
HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD node -e "fetch('http://localhost:' + (process.env.PORT || 5000) + '/health').then(r => process.exit(r.ok ? 0 : 1)).catch(() => process.exit(1))"

CMD ["node", "index.js"]
