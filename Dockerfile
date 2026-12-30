# syntax=docker/dockerfile:1.27

# ---------------------------------------------------------------------------
# dev: todas as dependências + código-fonte, com reload automático (tsx watch)
# ---------------------------------------------------------------------------
FROM node:22.24.0-alpine3.25 AS dev
WORKDIR /app
COPY package.json package-lock.json ./
RUN --mount=type=cache,target=/root/.npm npm ci
# O dono é o usuário node para que o `compose watch` consiga sincronizar src/.
COPY --chown=node:node tsconfig.json ./
COPY --chown=node:node src ./src
USER node
EXPOSE 3000
CMD ["npm", "run", "dev"]

# ---------------------------------------------------------------------------
# build: compila o TypeScript para dist/
# Roda na plataforma nativa do builder: a saída é JavaScript puro, idêntica
# para amd64 e arm64, então não há motivo para pagar o custo do QEMU aqui.
# ---------------------------------------------------------------------------
FROM --platform=$BUILDPLATFORM node:22.24.0-alpine3.25 AS build
WORKDIR /app
COPY package.json package-lock.json ./
RUN --mount=type=cache,target=/root/.npm npm ci
COPY tsconfig.json ./
COPY src ./src
RUN npm run build

# ---------------------------------------------------------------------------
# prod-deps: somente dependências de produção (todas em JavaScript puro)
# ---------------------------------------------------------------------------
FROM --platform=$BUILDPLATFORM node:22.24.0-alpine3.25 AS prod-deps
WORKDIR /app
COPY package.json package-lock.json ./
RUN --mount=type=cache,target=/root/.npm npm ci --omit=dev
# Correções de segurança em dependências transitivas do express. O lockfile não
# pode ser alterado neste projeto, então as versões corrigidas (compatíveis com
# os ranges semver do express) são aplicadas só na imagem, sem tocar no lock.
#   proxy-addr 2.0.8  -> CVE-2026-90711 (CRITICAL)
#   body-parser 2.4.0 -> CVE-2026-111181 (HIGH)
#   qs 6.16.1         -> CVE-2026-110816, CVE-2026-82417, CVE-2026-82562
RUN --mount=type=cache,target=/root/.npm \
    npm install --no-save --omit=dev proxy-addr@2.0.8 body-parser@2.4.0 qs@6.16.1 \
    && npm ls --omit=dev proxy-addr body-parser qs \
    && find node_modules -type d -empty -delete

# ---------------------------------------------------------------------------
# node-runtime: origem do binário do Node na plataforma de destino
# ---------------------------------------------------------------------------
FROM node:22.24.0-alpine3.25 AS node-runtime

# ---------------------------------------------------------------------------
# production: Alpine + binário do Node, sem npm, yarn ou corepack
# ---------------------------------------------------------------------------
FROM alpine:3.25.1 AS production
# apk upgrade: aplica as correções publicadas após o lançamento da imagem base.
RUN apk upgrade --no-cache \
    && apk add --no-cache libstdc++ \
    && addgroup -g 1000 -S node \
    && adduser -u 1000 -S -D -H -G node node
COPY --from=node-runtime /usr/local/bin/node /usr/local/bin/node

ENV NODE_ENV=production
WORKDIR /app
# Arquivos pertencem ao root: o processo (node) só consegue ler.
COPY --from=prod-deps /app/node_modules ./node_modules
COPY --from=build /app/dist ./dist

USER node
EXPOSE 3000

HEALTHCHECK --interval=10s --timeout=5s --start-period=15s --retries=3 \
    CMD ["node", "-e", "fetch(`http://127.0.0.1:${process.env.PORT || 3000}/health`).then((r) => process.exit(r.ok ? 0 : 1), () => process.exit(1))"]

# Exec form: o node é o PID 1 e recebe o SIGTERM diretamente. O CMD pode ser
# trocado por dist/db/migrate.js para aplicar as migrações com a mesma imagem.
ENTRYPOINT ["node"]
CMD ["dist/server.js"]

# Labels no fim: mudar a versão não invalida o cache das camadas anteriores.
ARG VERSION=1.0.0
LABEL org.opencontainers.image.title="flags-api" \
      org.opencontainers.image.description="API REST de feature flags em Node.js + TypeScript com PostgreSQL" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.source="https://github.com/LeonardoAdami21/fc4-desafio-docker-node-api"
