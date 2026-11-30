# syntax=docker/dockerfile:1

# PoultryOS production image.
#
#   docker build -t poultryos .                          # web app (default target "runner")
#   docker build -t poultryos-migrate --target migrator . # prisma migrate deploy / seed
#
# Runtime configuration comes from the environment (DATABASE_URL, APP_URL,
# APP_ENCRYPTION_KEY, CRON_SECRET, SMTP_*); nothing from .env is baked in.

ARG NODE_VERSION=22

# ---- base: Debian (glibc) so Prisma's prebuilt query engine loads; it needs OpenSSL ----
FROM node:${NODE_VERSION}-bookworm-slim AS base
RUN apt-get update \
 && apt-get install -y --no-install-recommends openssl ca-certificates \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /app
ENV NEXT_TELEMETRY_DISABLED=1

# ---- deps: full install (build tooling, prisma CLI, tsx for the seed) ----
FROM base AS deps
COPY package.json package-lock.json ./
# `postinstall` runs `prisma generate`, so the schema has to be present before `npm ci`.
COPY prisma/schema.prisma ./prisma/schema.prisma
RUN --mount=type=cache,target=/root/.npm npm ci

# ---- migrator: one-shot container for migrations (and `npm run db:seed`) ----
FROM deps AS migrator
COPY . .
CMD ["npm", "run", "db:migrate"]

# ---- builder: Next.js standalone build ----
FROM migrator AS builder
ENV NEXT_OUTPUT=standalone
RUN npm run build

# ---- runner: minimal runtime, non-root ----
FROM base AS runner
ENV NODE_ENV=production \
    PORT=3000 \
    HOSTNAME=0.0.0.0 \
    UPLOAD_DIR=/app/uploads
COPY --from=builder --chown=node:node /app/.next/standalone ./
COPY --from=builder --chown=node:node /app/.next/static ./.next/static
# Uploaded documents live here; mount a volume so they survive container restarts.
RUN mkdir -p /app/uploads && chown node:node /app/uploads
USER node
EXPOSE 3000
CMD ["node", "server.js"]
