# Flags API: do dev à produção com Docker

## Sobre a entrega

Este repositório containeriza uma API REST de feature flags (Node.js 22, TypeScript e PostgreSQL) sem alterar o código da aplicação. Um único `Dockerfile` multi-stage atende dois ambientes. O de desenvolvimento (`compose.yaml`) traz todas as dependências, reload automático com `docker compose watch` e um cliente de banco opcional. O de produção (`compose.prod.yaml`) consome uma imagem multi-arch com apenas o binário do Node, o código compilado e as dependências de produção.

Nos dois ambientes as migrações são aplicadas automaticamente na subida. Em desenvolvimento, o `command` do serviço `app` roda `npm run db:migrate` antes do servidor. Em produção, um serviço de execução única (`migrate`) usa a mesma imagem da aplicação para rodar `dist/db/migrate.js`, e o `app` só inicia se ele terminar com sucesso.

## Imagem no Docker Hub

- Repositório: <https://hub.docker.com/r/leonardorossato/flags-api>
- Tags: `1.0.0` e `latest`, apontando para o mesmo digest
- Digest do manifest: `sha256:9b0616937459a17fba38dd7c7735e9d8d2e02518038d4800e655a26cd5a6a3da`

```bash
docker pull leonardorossato/flags-api:1.0.0
```

Tamanhos em `linux/amd64`, reportados por `docker image ls` (Docker 29, coluna DISK USAGE):

| Imagem | Tamanho | Conteúdo comprimido |
| --- | --- | --- |
| `dev` | 298 MB | 72,8 MB |
| `production` | 205 MB | 55 MB |

### Como a imagem é publicada

```bash
docker login
```

```bash
export IMAGE=leonardorossato/flags-api VERSION=1.0.0
docker buildx build \
  --platform linux/amd64,linux/arm64 \
  --target production \
  --build-arg VERSION="${VERSION}" \
  --sbom=true --provenance=true \
  -t "${IMAGE}:${VERSION}" -t "${IMAGE}:latest" \
  --push .
```

A publicação foi feita com o builder padrão do Docker Desktop, que já é multi-plataforma por usar o containerd image store. Em outros ambientes, crie antes um builder com `docker buildx create --name multiarch --driver docker-container --use`.

No Docker Engine para Linux, instale também a emulação arm64: `docker run --privileged --rm tonistiigi/binfmt --install arm64`. O Docker Desktop já a inclui.

## Decisões técnicas

### Imagem base de produção

A produção parte de `alpine:3.25.1` e recebe apenas o binário do Node, copiado da imagem oficial `node:22.24.0-alpine3.25`, e a biblioteca `libstdc++`.

| Alternativa | Tamanho da base | Avaliação |
| --- | --- | --- |
| **`alpine` + binário do Node (escolhida)** | 205 MB já com a aplicação | Sem npm, yarn ou corepack; versões fixadas; mantém um shell para diagnóstico |
| `node:22.24.0-alpine3.25` | 240 MB | Mais simples, mas leva npm, yarn e corepack, que não são usados em execução e ampliam a superfície de ataque |
| `node:22.24.0-trixie-slim` | 333 MB | Usa glibc, útil para módulos nativos, mas esta aplicação não tem nenhum; a base sozinha quase atinge o limite de 350 MB |
| `gcr.io/distroless/nodejs22-debian13:nonroot` | 212 MB | Sem shell nem gerenciador de pacotes, mas as tags não fixam a versão do Node |

O custo da escolha é usar musl em vez de glibc. Uma futura dependência com binário nativo precisaria ter suporte a musl.

### Cache de build

- **Ordem das instruções:** `package.json` e `package-lock.json` são copiados antes do código. Uma mudança em `src/` não reinstala dependências.
- **Cache do npm:** as instalações usam `RUN --mount=type=cache,target=/root/.npm`. Quando o lockfile muda, só os pacotes novos são baixados, e o cache não entra na imagem.
- **Estágios independentes:** `build` e `prod-deps` são executados em paralelo pelo BuildKit.
- **Build multi-arch sem emulação desnecessária:** `build` e `prod-deps` rodam em `$BUILDPLATFORM`, porque geram apenas JavaScript. O QEMU só é usado na instalação de pacotes do Alpine.
- **Labels no fim:** mudar a versão não invalida as camadas anteriores.

### Correções de segurança sem alterar o lockfile

O `package-lock.json` não pode ser alterado e fixa versões vulneráveis de dependências transitivas do Express. O estágio `prod-deps` instala as versões corrigidas com `npm install --no-save`, dentro dos ranges aceitos pelo Express:

| Pacote | Lockfile | Imagem | CVEs corrigidas |
| --- | --- | --- | --- |
| `proxy-addr` | 2.0.7 | 2.0.8 | CVE-2026-90711 (CRITICAL) |
| `body-parser` | 2.3.0 | 2.4.0 | CVE-2026-111181 (HIGH) |
| `qs` | 6.15.3 | 6.16.1 | CVE-2026-110816, CVE-2026-82417, CVE-2026-82562 (MEDIUM) |

Além disso, `apk upgrade` aplica as correções do Alpine lançadas depois da imagem base. Em um projeto sem essa restrição, o correto seria atualizar o lockfile. A imagem `dev` segue o lockfile original e não deve ser exposta.

## Como rodar (desenvolvimento)

Pré-requisito: Docker com Compose v2. As portas 3000 e 8081 (esta só com o profile `tools`) devem estar livres.

```bash
cp .env.example .env
```

```bash
docker compose up
```

A API responde em `http://localhost:3000`:

```bash
curl -i http://localhost:3000/flags
```

### Reload automático (watch)

```bash
docker compose up --watch
```

| Alteração em | Ação |
| --- | --- |
| `src/` | `sync`: copia o arquivo e o `tsx watch` recarrega o processo, sem rebuild |
| `src/db/migrations/` | `sync+restart`: reinicia o container e aplica as migrações |
| `package.json`, `package-lock.json`, `tsconfig.json` | `rebuild`: reconstrói a imagem e recria o container |

Ao adicionar uma dependência, atualize também o lockfile: o `npm ci` falha se os dois arquivos divergirem.

### Cliente de banco (profile `tools`)

```bash
docker compose --profile tools up -d
```

Acesse o Adminer em `http://localhost:8081` com o sistema PostgreSQL, o servidor `db` e os valores de `DB_USER`, `DB_PASSWORD` e `DB_NAME` do `.env`.

### Encerrar

```bash
docker compose --profile tools down
```

Acrescente `-v` para apagar também os dados do banco.

## Como rodar (produção)

Encerre antes o ambiente de desenvolvimento, pois ambos usam a porta 3000. Os volumes são separados (`flags-api-dev` e `flags-api-prod`).

```bash
cp .env.example .env
```

```bash
docker compose -f compose.prod.yaml up -d
```

```bash
docker compose -f compose.prod.yaml ps
```

```bash
curl -i http://localhost:3000/flags
```

O serviço `migrate` termina com código 0 e aparece apenas em `ps -a`. O container `app` roda com sistema de arquivos somente leitura, sem capabilities e com `no-new-privileges`. Em produção real, as credenciais viriam de um gerenciador de segredos, não de um `.env`.

Para encerrar:

```bash
docker compose -f compose.prod.yaml down
```

## Segurança e supply chain

Os comandos abaixo usam esta variável:

```bash
export IMAGE=leonardorossato/flags-api
```

Usuário não-root, healthcheck e labels:

```bash
docker pull --platform linux/amd64 "${IMAGE}:1.0.0"
docker image inspect "${IMAGE}:1.0.0" --format '{{.Config.User}}'
docker image inspect "${IMAGE}:1.0.0" --format '{{json .Config.Healthcheck}}'
docker image inspect "${IMAGE}:1.0.0" --format '{{json .Config.Labels}}'
```

SBOM e provenance:

```bash
docker buildx imagetools inspect "${IMAGE}:1.0.0" --format '{{json .SBOM}}'
docker buildx imagetools inspect "${IMAGE}:1.0.0" --format '{{json .Provenance}}'
```

### Relatório do Docker Scout

O relatório completo está em [reports/scout-cves.txt](reports/scout-cves.txt). Resultado para a imagem publicada, em 30/12/2026:

| Plataforma | CRITICAL | HIGH | MEDIUM | LOW |
| --- | --- | --- | --- | --- |
| `linux/amd64` | 0 | 0 | 0 | 0 |
| `linux/arm64` | 0 | 0 | 0 | 0 |

Não há CVEs HIGH, nem CRITICAL sem correção, a justificar. Novas CVEs podem ser divulgadas depois dessa data; nesse caso, a mitigação é atualizar as versões no `Dockerfile` e publicar uma nova tag.

Para reproduzir:

```bash
docker scout cves "registry://${IMAGE}:1.0.0" --platform linux/amd64 --output reports/scout-cves.txt
docker scout cves "registry://${IMAGE}:1.0.0" --platform linux/amd64 --only-severity critical --only-fixed
```

## Validação

Defina `export IMAGE=leonardorossato/flags-api` antes de executar os comandos.

### Dockerfile e contexto de build

| Critério | Comando | Esperado |
| --- | --- | --- |
| Estágios nomeados | `grep -E '^FROM' Dockerfile` | `dev`, `build` e `production` |
| Tags fixadas | `grep -hE '^FROM\|image:' Dockerfile compose.yaml compose.prod.yaml` | Nenhuma imagem com `latest` ou sem tag |
| `.dockerignore` | `grep -xE 'node_modules\|dist\|\.git\|\.env' .dockerignore` | As 4 entradas |
| Cache de dependências | `grep -A1 'type=cache' Dockerfile` | Todos os `npm ci` e `npm install` |
| Build dev | `docker build --target dev .` | Sem erro |
| Build produção | `docker build --target production .` | Sem erro |

### Ambiente de desenvolvimento

| Critério | Comando | Esperado |
| --- | --- | --- |
| Subida sem passos manuais | `cp .env.example .env && docker compose up -d --wait && curl -i localhost:3000/flags` | HTTP 200 |
| Healthcheck e dependência | `docker compose config \| grep -B1 'condition: service_healthy'` | `db` com `service_healthy` |
| Watch: sync | `docker compose up --watch` e editar um arquivo em `src/` | Processo recarrega, sem rebuild |
| Watch: rebuild | Com o watch ativo, editar `package.json` | Imagem reconstruída |
| Adminer | `docker compose --profile tools up -d && curl -I localhost:8081` | HTTP 200 |
| Usuário não-root | `docker compose exec app id -u` | `1000` |
| `.env` fora do Git | `git ls-files .env .env.example` | Apenas `.env.example` |

### Imagem de produção e Docker Hub

| Critério | Comando | Esperado |
| --- | --- | --- |
| Plataformas e attestations | `docker buildx imagetools inspect "${IMAGE}:1.0.0"` | `linux/amd64`, `linux/arm64` e 2 `attestation-manifest` |
| Mesmo digest nas tags | `for t in 1.0.0 latest; do docker buildx imagetools inspect "${IMAGE}:${t}" \| grep Digest; done` | Dois digests iguais |
| Tamanho | `docker pull --platform linux/amd64 "${IMAGE}:1.0.0" && docker image ls "${IMAGE}"` | Até 350 MB |
| User, healthcheck e labels | `docker image inspect "${IMAGE}:1.0.0"` | `node`, `Healthcheck` e 4 labels OCI |
| Healthcheck da imagem | `docker inspect -f '{{.State.Health.Status}}' flags-api-prod-app-1` | `healthy` |
| Encerramento gracioso | `time docker stop flags-api-prod-app-1` | Menos de 10 segundos (cerca de 0,3 s nos testes) |

### Docker Scout

| Critério | Comando | Esperado |
| --- | --- | --- |
| Relatório completo | `cat reports/scout-cves.txt` | Saída do `docker scout cves` |
| Zero CRITICAL com correção | `docker scout cves "registry://${IMAGE}:1.0.0" --only-severity critical --only-fixed` | Nenhuma vulnerabilidade |
| CVEs remanescentes | Seção [Relatório do Docker Scout](#relatório-do-docker-scout) | HIGH e CRITICAL sem correção justificadas |

### Ambiente de produção

| Critério | Comando | Esperado |
| --- | --- | --- |
| Sem `build`, tag semver | `grep -nE 'build:\|image:' compose.prod.yaml` | Só `image:`, com `flags-api:1.0.0` |
| Restart e limites | `docker compose -f compose.prod.yaml config \| grep -E 'restart:\|cpus:\|memory:'` | Presentes em `app` e `db` |
| Volumes | `docker compose -f compose.prod.yaml config \| grep 'type:'` | Só `volume`, sem `bind` |
| Subida completa | `cp .env.example .env && docker compose -f compose.prod.yaml up -d --wait app db && curl -i localhost:3000/flags` | HTTP 200 |
| Serviços saudáveis | `docker compose -f compose.prod.yaml ps` | `app` e `db` como `healthy` |

### Documentação e consistência geral

| Critério | Comando | Esperado |
| --- | --- | --- |
| Seções do README | `grep '^## ' README.md` | As 7 seções obrigatórias |
| Link e `docker pull` | Seção [Imagem no Docker Hub](#imagem-no-docker-hub) | Presentes |
| Base justificada | Seção [Imagem base de produção](#imagem-base-de-produção) | Comparação com 3 alternativas |
| Código intacto | `git diff --stat c956e42 -- src package.json package-lock.json tsconfig.json` | Saída vazia |
| Sem credenciais fixas | `grep -niE 'password' Dockerfile compose*.yaml` | Apenas interpolação `${DB_PASSWORD...}` |
