# syntax=docker/dockerfile:1

# PoultryOS — one self-contained image: PostgreSQL 16 + the Next.js app + migrations,
# first-start seed and the scheduled checks.
#
#   docker build -t poultryos .
#   docker run -d --name poultryos --restart unless-stopped \
#     -p 3000:3000 -v poultryos-data:/data poultryos
#
# Then open http://<server>:3000 and log in as admin@poultryos.local / Admin#2026!
# (or the SEED_ADMIN_EMAIL / SEED_ADMIN_PASSWORD you pass on the first start).
#
# Optional environment: APP_URL (public URL, e.g. https://erp.example.uz — required for HTTPS
# cookies and email links), SEED_SKIP_DEMO=1, SEED_ADMIN_EMAIL, SEED_ADMIN_PASSWORD, SMTP_*,
# APP_ENCRYPTION_KEY / CRON_SECRET (generated and stored in /data when not given).
# DATABASE_URL is ignored: the database is built in and never exposed outside the container.

ARG NODE_VERSION=22
ARG PG_MAJOR=16

FROM node:${NODE_VERSION}-bookworm-slim AS base
ENV NEXT_TELEMETRY_DISABLED=1 \
    CHECKPOINT_DISABLE=1
# Prisma's query engine needs OpenSSL.
RUN apt-get update \
 && apt-get install -y --no-install-recommends openssl ca-certificates \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /app

# ---- build: dependencies, Prisma client, Next.js production build ----
FROM base AS build
COPY package.json package-lock.json ./
# `postinstall` runs `prisma generate`, so the schema has to be present before `npm ci`.
COPY prisma/schema.prisma ./prisma/schema.prisma
RUN --mount=type=cache,target=/root/.npm npm ci
COPY . .
RUN npm run build \
 && rm -rf .next/cache node_modules/@next/swc-linux-*-musl node_modules/@img/*linuxmusl* \
 && sed -i 's/\r$//' docker/entrypoint.sh docker/cron.mjs \
 && chmod +x docker/entrypoint.sh

# ---- runtime: PostgreSQL + Node in one container ----
FROM base
ARG PG_MAJOR
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends gosu tini tzdata postgresql-common; \
    # don't let the package create a default cluster; the entrypoint creates it in /data
    sed -ri 's/#?(create_main_cluster) .*$/\1 = false/' /etc/postgresql-common/createcluster.conf; \
    /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y; \
    apt-get install -y --no-install-recommends "postgresql-${PG_MAJOR}"; \
    rm -rf /var/lib/apt/lists/*

ENV PATH=/usr/lib/postgresql/${PG_MAJOR}/bin:$PATH \
    NODE_ENV=production \
    PORT=3000 \
    TZ=Asia/Tashkent

# Full install (not the standalone bundle): the Prisma CLI and tsx are needed at runtime
# for `prisma migrate deploy` and the seed.
COPY --from=build /app /app
RUN install -d -o node -g node /app/.next/cache

VOLUME /data
EXPOSE 3000
HEALTHCHECK --interval=30s --timeout=10s --start-period=120s --retries=3 \
  CMD node -e "fetch('http://127.0.0.1:'+(process.env.PORT||3000)+'/health').then(r=>process.exit(r.ok?0:1),()=>process.exit(1))"

ENTRYPOINT ["tini", "--", "/app/docker/entrypoint.sh"]
