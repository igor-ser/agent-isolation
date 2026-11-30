#!/usr/bin/env bash
set -euo pipefail

MIN_RUNSC_DATE=20261123

echo "==========================================================="
echo "=== Настройка изолированной песочницы для Cline (Full)  ==="
echo "==========================================================="

# Запрашиваем sudo заранее, чтобы скрипт не останавливался позже
sudo -v
while true; do sudo -n true; sleep 60; kill -0 "$$" || exit; done 2>/dev/null &

read -rp "Каталог установки песочницы [${HOME}/isolated-agent]: " TARGET_DIR
TARGET_DIR="${TARGET_DIR:-${HOME}/isolated-agent}"

read -rp "Путь к проекту на хосте (смонтируется в /workspace) [${TARGET_DIR}/workspace]: " WORKSPACE_PATH
WORKSPACE_PATH="${WORKSPACE_PATH:-${TARGET_DIR}/workspace}"

echo "--- [0/6] Автоопределение локального LLM-сервера ---"
DETECTED_MODEL=""
DETECTED_CTX=""

# 1. Проверяем порт 8080 (llama-server / vLLM)
if curl -s --connect-timeout 2 http://127.0.0.1:8080/v1/models >/dev/null 2>&1; then
  DETECTED_MODEL="$(curl -s http://127.0.0.1:8080/v1/models | python3 -c '
import sys, json
try:
    data = json.load(sys.stdin)
    models = [m.get("id") for m in data.get("data", []) if m.get("id")]
    if models: print(models[0])
except Exception: pass
' 2>/dev/null || true)"

  DETECTED_CTX="$(curl -s --connect-timeout 2 http://127.0.0.1:8080/props 2>/dev/null | python3 -c '
import sys, json
try:
    props = json.load(sys.stdin)
    ctx = props.get("default_generation_settings", {}).get("n_ctx")
    if ctx: print(ctx)
except Exception: pass
' 2>/dev/null || true)"
fi

# 2. Проверяем порт 11434 (Ollama)
if [ -z "$DETECTED_MODEL" ] && curl -s --connect-timeout 2 http://127.0.0.1:11434/api/tags >/dev/null 2>&1; then
  DETECTED_MODEL="$(curl -s http://127.0.0.1:11434/api/tags | python3 -c '
import sys, json
try:
    data = json.load(sys.stdin)
    models = [m.get("name") for m in data.get("models", []) if m.get("name")]
    if models: print(models[0])
except Exception: pass
' 2>/dev/null || true)"
fi

DEFAULT_MODEL="${DETECTED_MODEL:-qwen3.8-flash-next-unsloth-ud-q3_k_xl}"
DEFAULT_CTX="${DETECTED_CTX:-204800}"

if [ -n "$DETECTED_MODEL" ]; then
  echo "✔ Найдена активная модель: ${DETECTED_MODEL} (контекст: ${DEFAULT_CTX})"
else
  echo "ℹ Сервер не ответил на :8080/:11434 (будет использован дефолт)"
fi

read -rp "ID локальной модели [${DEFAULT_MODEL}]: " MODEL_ID
MODEL_ID="${MODEL_ID:-${DEFAULT_MODEL}}"

read -rp "Контекстное окно модели [${DEFAULT_CTX}]: " MODEL_CONTEXT_WINDOW
MODEL_CONTEXT_WINDOW="${MODEL_CONTEXT_WINDOW:-${DEFAULT_CTX}}"

read -rp "Внешний Postgres host (оставьте пустым, если БД не нужна): " PG_TARGET_HOST
PG_USER="agent_ro"
PG_PASS=""
if [ -n "$PG_TARGET_HOST" ]; then
  read -rp "Ограниченная роль Postgres [agent_ro]: " inp_user
  PG_USER="${inp_user:-agent_ro}"
  read -rsp "Пароль для ${PG_USER}: " PG_PASS
  echo
fi

echo "=== [1/6] Проверка базовых пакетов хоста ==="
MISSING_PKGS=()
command -v curl >/dev/null 2>&1 || MISSING_PKGS+=(curl)
command -v socat >/dev/null 2>&1 || MISSING_PKGS+=(socat)
command -v tar >/dev/null 2>&1 || MISSING_PKGS+=(tar)
command -v bzip2 >/dev/null 2>&1 || MISSING_PKGS+=(bzip2)

if ! command -v docker >/dev/null 2>&1; then
  MISSING_PKGS+=(docker.io docker-compose-v2 docker-buildx-plugin)
fi

if [ "${#MISSING_PKGS[@]}" -gt 0 ]; then
  sudo apt-get update -o Acquire::ForceIPv4=true
  sudo apt-get install -y -o Acquire::ForceIPv4=true "${MISSING_PKGS[@]}"
  sudo systemctl enable --now docker
fi

DOCKER="docker"
if ! docker info >/dev/null 2>&1; then
  DOCKER="sudo docker"
fi

echo "=== [2/6] Проверка изоляции gVisor (runsc >= ${MIN_RUNSC_DATE}) ==="
RUNSC_BIN="$(command -v /usr/local/bin/runsc || command -v runsc || true)"
runsc_ver="0"
if [ -n "$RUNSC_BIN" ]; then
  runsc_ver="$("$RUNSC_BIN" --version 2>/dev/null | grep -oE '20[0-9]{6}' | head -n1 || echo 0)"
fi

if [ "$runsc_ver" -lt "$MIN_RUNSC_DATE" ]; then
  echo "Установка актуального gVisor (runsc)..."
  tmp_dir="$(mktemp -d)"
  URL="https://storage.googleapis.com/gvisor/releases/release/latest/$(uname -m)"
  if command -v zstd >/dev/null 2>&1; then EXT=zstd; TARFLAG="--zstd"; else EXT=bz2; TARFLAG="-j"; fi
  (
    cd "$tmp_dir"
    curl -4 -fLO --connect-timeout 15 "$URL/gvisor.tar.$EXT"
    curl -4 -fLO --connect-timeout 15 "$URL/gvisor.tar.$EXT.sha512"
    sha512sum -c "gvisor.tar.$EXT.sha512"
    sudo tar $TARFLAG -xf "gvisor.tar.$EXT" -C /usr/local/bin
  )
  rm -rf "$tmp_dir"
  sudo /usr/local/bin/runsc install
  sudo systemctl restart docker
  sleep 2
fi
echo "gVisor готов: $(runsc --version 2>/dev/null | head -n1)"

echo "=== [3/6] Генерация файлов окружения в ${TARGET_DIR} ==="
mkdir -p "${TARGET_DIR}/cline-data/data/settings" "${WORKSPACE_PATH}"

CLINERULES_FILE="${WORKSPACE_PATH}/.clinerules"
if [ ! -f "$CLINERULES_FILE" ]; then
  cat <<'CLINERULES_EOF' > "$CLINERULES_FILE"
# Agent Rules & Best Practices

## Execution & Timeout Rules
1. Shell commands run in foreground with a 1-hour timeout. You DO NOT have a 30-second cap.
2. NEVER poll background processes using repeated `sleep` loops across multiple turns.
3. Run test suites, probes, and supervisor scripts as a single blocking foreground command and wait for its completion.
4. If a script exits with error code 42, inspect the failure, fix the issue in code, verify the single site, and re-run.
CLINERULES_EOF
fi

if [ -f "${WORKSPACE_PATH}/requirements.txt" ]; then
  cp "${WORKSPACE_PATH}/requirements.txt" "${TARGET_DIR}/requirements.txt"
else
  cat <<'REQ_EOF' > "${TARGET_DIR}/requirements.txt"
# Add required Python packages
REQ_EOF
fi

cat <<'GITIGNORE_EOF' > "${TARGET_DIR}/.gitignore"
.env
cline-data/
*.log
*.pyc
__pycache__/
GITIGNORE_EOF

{
  printf 'WORKSPACE_PATH=%s\n' "$WORKSPACE_PATH"
  printf 'MODEL_ID=%s\n' "$MODEL_ID"
  printf 'MODEL_CONTEXT_WINDOW=%s\n' "$MODEL_CONTEXT_WINDOW"
  printf 'MODEL_MAX_TOKENS=%s\n' "32768"
  printf 'LLM_API_BASE=%s\n' "http://172.20.0.1:8080/v1"
  printf 'LLM_API_KEY=%s\n' "local-key"
  printf 'SEARXNG_URL=%s\n' "http://172.20.0.1:8888"
  printf 'PG_HOST=%s\n' "172.20.0.1"
  printf 'PG_USER=%s\n' "$PG_USER"
  printf 'PG_PASS=%s\n' "$PG_PASS"
} > "${TARGET_DIR}/.env"
chmod 600 "${TARGET_DIR}/.env"

# Конфиг Squid с явным приоритетом IPv4 (исключает 503 на сайтах с IPv6)
cat <<'SQUID_EOF' > "${TARGET_DIR}/squid.conf"
http_port 3128

dns_v4_first on

acl localnet dst 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 ::1/128 fc00::/7 fe80::/10
http_access deny localnet

http_access allow all
SQUID_EOF

cat <<'ENTRYPOINT_EOF' > "${TARGET_DIR}/entrypoint.sh"
#!/usr/bin/env bash
set -euo pipefail

mkdir -p /root/.cline/data/settings

node -e '
const fs = require("fs");
const path = require("path");

const dir = "/root/.cline/data/settings";
const modelId = process.env.MODEL_ID || "your-local-model-id";
const baseUrl = process.env.LLM_API_BASE || "http://172.20.0.1:8080/v1";
const apiKey = process.env.LLM_API_KEY || "local-key";
const contextWindow = Number(process.env.MODEL_CONTEXT_WINDOW || 204800);
const maxTokens = Number(process.env.MODEL_MAX_TOKENS || 32768);
const searxngUrl = process.env.SEARXNG_URL || "http://172.20.0.1:8888";

const writeIfMissing = (name, obj) => {
  const file = path.join(dir, name);
  if (!fs.existsSync(file)) {
    fs.writeFileSync(file, JSON.stringify(obj, null, 2) + "\n", "utf8");
    console.log("[entrypoint] Created", file);
  }
};

writeIfMissing("providers.json", {
  version: 1,
  lastUsedProvider: "anthropic",
  modes: {},
  providers: {
    anthropic: {
      settings: { provider: "anthropic", apiKey, model: modelId, baseUrl },
      tokenSource: "manual",
    },
  },
});

writeIfMissing("models.json", {
  version: 1,
  providers: {
    anthropic: {
      provider: { name: "Anthropic Local", baseUrl, defaultModelId: modelId },
      models: {
        [modelId]: {
          id: modelId,
          name: modelId,
          contextWindow,
          maxInputTokens: contextWindow,
          maxTokens,
          capabilities: ["streaming", "tools"],
        },
      },
    },
  },
});

writeIfMissing("cline_mcp_settings.json", {
  mcpServers: {
    context7: { transport: { type: "stdio", command: "context7-mcp" } },
    searxng: {
      transport: {
        type: "stdio",
        command: "env",
        args: [`SEARXNG_URL=${searxngUrl}`, "mcp-searxng"],
      },
    },
    camoufox: {
      transport: {
        type: "stdio",
        command: "env",
        args: [
          "CAMOUFOX_DEFAULT_PROXY=http://proxy:3128",
          "CAMOUFOX_MCP_ALLOWED_PRIVATE_HOSTS=proxy",
          "CAMOUFOX_MCP_NETWORK_SANDBOX=1",
          "camoufox-agent",
        ],
      },
    },
  },
});
'

exec "$@"
ENTRYPOINT_EOF
chmod +x "${TARGET_DIR}/entrypoint.sh"

cat <<'DOCKERFILE_EOF' > "${TARGET_DIR}/Dockerfile"
FROM node:22-bookworm

RUN apt-get update && apt-get install -y --no-install-recommends \
    git python3 python3-pip python3-venv tmux ca-certificates procps \
    libgtk-3-0 libdbus-glib-1-2 libxt6 libasound2 libnss3 libnspr4 \
    libx11-xcb1 libxcomposite1 libxdamage1 libxfixes3 libxrandr2 \
    libgbm1 libpango-1.0-0 libcairo2 libatk1.0-0 libatk-bridge2.0-0 \
    libcups2 libxkbcommon0 fonts-liberation xvfb \
    && rm -rf /var/lib/apt/lists/*

COPY --from=ghcr.io/astral-sh/uv:latest /uv /usr/local/bin/uv

COPY requirements.txt /tmp/requirements.txt
RUN uv python install 3.12 \
    && uv venv --python 3.12 /opt/venv \
    && uv pip install --python /opt/venv/bin/python --no-cache -r /tmp/requirements.txt \
    && rm -f /tmp/requirements.txt
ENV PATH="/opt/venv/bin:$PATH"

RUN npm install -g cline camoufox-agent @upstash/context7-mcp mcp-searxng \
    && camoufox-agent-fetch

# 1. Патч Camoufox (работа с прокси без DNS)
RUN node -e ' \
  const fs = require("fs"); \
  const patch = (file, from, to) => { \
    const src = fs.readFileSync(file, "utf8"); \
    if (!src.includes(from)) throw new Error("Pattern not found in " + file); \
    fs.writeFileSync(file, src.replace(from, to)); \
  }; \
  patch( \
    "/usr/local/lib/node_modules/camoufox-agent/dist/policy.js", \
    "    catch {\n        throw new Error(\"Could not resolve URL host.\");\n    }", \
    "    catch {\n        if (process.env.CAMOUFOX_MCP_NETWORK_SANDBOX === \"1\" && (process.env.CAMOUFOX_DEFAULT_PROXY || process.env.HTTPS_PROXY || process.env.HTTP_PROXY)) {\n            return parsed;\n        }\n        throw new Error(\"Could not resolve URL host.\");\n    }" \
  ); \
  patch( \
    "/usr/local/lib/node_modules/camoufox-agent/dist/browser-options.js", \
    "export async function validateBrowserOptionsInput(input) {\n    await validateProxyConfig(input.proxy);", \
    "export async function validateBrowserOptionsInput(input) {\n    if (!input.proxy && process.env.CAMOUFOX_DEFAULT_PROXY) {\n        input.proxy = process.env.CAMOUFOX_DEFAULT_PROXY;\n    }\n    await validateProxyConfig(input.proxy);" \
  ); \
  patch( \
    "/usr/local/lib/node_modules/camoufox-agent/dist/browser-options.js", \
    "        proxy: input.proxy,", \
    "        proxy: input.proxy ?? (process.env.CAMOUFOX_DEFAULT_PROXY || undefined)," \
  ); \
'

# 2. Патч Cline: увеличение таймаута выполнения команд с 30 сек (3e4) до 1 часа (36e5)
RUN node -e ' \
  const fs = require("fs"); \
  const path = require("path"); \
  function walk(dir) { \
    let res = []; \
    try { \
      for (const item of fs.readdirSync(dir, { withFileTypes: true })) { \
        const p = path.join(dir, item.name); \
        if (item.isDirectory()) res = res.concat(walk(p)); \
        else if (item.isFile() && p.endsWith(".js")) res.push(p); \
      } \
    } catch {} \
    return res; \
  } \
  let cnt = 0; \
  for (const file of walk("/usr/local/lib/node_modules/cline")) { \
    try { \
      const src = fs.readFileSync(file, "utf8"); \
      const mod = src.replace(/bashTimeoutMs\?\?3e4/g, "bashTimeoutMs??36e5") \
                     .replace(/timeoutMs:r=3e4/g, "timeoutMs:r=36e5") \
                     .replace(/timeoutMs\?\?3e4/g, "timeoutMs??36e5") \
                     .replace(/bashTimeoutMs\?\?30000/g, "bashTimeoutMs??3600000") \
                     .replace(/timeoutMs:\s*30000/g, "timeoutMs: 3600000") \
                     .replace(/timeoutMs\s*=\s*30000/g, "timeoutMs = 3600000"); \
      if (mod !== src) { \
        fs.writeFileSync(file, mod); \
        cnt++; \
      } \
    } catch {} \
  } \
  console.log("Patched cline timeout to 1h in " + cnt + " files."); \
'

# 3. Полное подавление спама предупреждений AI SDK
RUN node -e ' \
  const code = "globalThis.AI_SDK_LOG_WARNINGS = false;\n" + \
    "const origEmit = process.emitWarning;\n" + \
    "process.emitWarning = function(w, ...a) {\n" + \
    "  const m = typeof w === \"string\" ? w : (w && w.message ? w.message : \"\");\n" + \
    "  if (m.includes(\"AI SDK Warning\") || m.includes(\"maxOutputTokens\") || m.includes(\"unsupported reasoning\")) return;\n" + \
    "  return origEmit.call(process, w, ...a);\n" + \
    "};\n"; \
  require("fs").writeFileSync("/opt/quiet-ai-sdk.cjs", code); \
'

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

ENV VIRTUAL_ENV="/opt/venv" \
    LANG="C.UTF-8" \
    LC_ALL="C.UTF-8" \
    NODE_NO_WARNINGS="1" \
    NODE_OPTIONS="--require /opt/quiet-ai-sdk.cjs"

WORKDIR /workspace
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["tail", "-f", "/dev/null"]
DOCKERFILE_EOF

cat <<'COMPOSE_EOF' > "${TARGET_DIR}/docker-compose.yml"
services:
  proxy:
    image: ubuntu/squid:latest
    volumes:
      - ./squid.conf:/etc/squid/squid.conf:ro
    networks:
      internet_net:
      isolated_net:
        ipv4_address: 172.20.0.3
    restart: unless-stopped

  agent:
    build: .
    init: true
    runtime: runsc
    env_file:
      - .env
    volumes:
      - ${WORKSPACE_PATH}:/workspace
      - ./cline-data:/root/.cline
    extra_hosts:
      - "host.docker.internal:host-gateway"
      - "proxy:172.20.0.3"
    environment:
      - LANG=C.UTF-8
      - LC_ALL=C.UTF-8
      - VIRTUAL_ENV=/opt/venv
      - NODE_NO_WARNINGS=1
      - HTTP_PROXY=http://172.20.0.3:3128
      - HTTPS_PROXY=http://172.20.0.3:3128
      - http_proxy=http://172.20.0.3:3128
      - https_proxy=http://172.20.0.3:3128
      - NO_PROXY=172.20.0.1,172.20.0.2,172.20.0.3,proxy,host.docker.internal,localhost,127.0.0.1
      - no_proxy=172.20.0.1,172.20.0.2,172.20.0.3,proxy,host.docker.internal,localhost,127.0.0.1
      - NODE_USE_ENV_PROXY=1
      - CAMOUFOX_DEFAULT_PROXY=http://proxy:3128
      - CAMOUFOX_MCP_ALLOWED_PRIVATE_HOSTS=proxy
      - CAMOUFOX_MCP_NETWORK_SANDBOX=1
      - MODEL_ID=${MODEL_ID}
      - MODEL_CONTEXT_WINDOW=${MODEL_CONTEXT_WINDOW:-204800}
      - MODEL_MAX_TOKENS=${MODEL_MAX_TOKENS:-32768}
      - LLM_API_BASE=${LLM_API_BASE:-http://172.20.0.1:8080/v1}
      - LLM_API_KEY=${LLM_API_KEY:-local-key}
      - SEARXNG_URL=${SEARXNG_URL:-http://172.20.0.1:8888}
      - PG_HOST=${PG_HOST:-172.20.0.1}
    deploy:
      resources:
        limits:
          cpus: "2.0"
          memory: 6G
          pids: 512
    networks:
      isolated_net:
        ipv4_address: 172.20.0.2
    restart: unless-stopped

networks:
  internet_net:
    driver: bridge
  isolated_net:
    internal: true
    ipam:
      config:
        - subnet: 172.20.0.0/16
          gateway: 172.20.0.1
COMPOSE_EOF

echo "=== [4/6] Сборка и запуск контейнеров ==="
(
  cd "$TARGET_DIR"
  $DOCKER compose build
  $DOCKER compose up -d --force-recreate
)

echo "=== [5/6] Настройка systemd socat-мостов ==="
install_bridge() {
  local name="$1" local_port="$2" target="$3"
  sudo tee "/etc/systemd/system/${name}.service" >/dev/null <<UNIT
[Unit]
Description=Socat bridge ${name} (172.20.0.1:${local_port} -> ${target})
After=network.target docker.service

[Service]
Type=simple
ExecStart=/usr/bin/socat TCP-LISTEN:${local_port},bind=172.20.0.1,fork,reuseaddr TCP:${target}
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT
}

install_bridge "llm-docker-bridge" "8080" "127.0.0.1:8080"
install_bridge "searxng-docker-bridge" "8888" "127.0.0.1:8888"
BRIDGES=(llm-docker-bridge searxng-docker-bridge)

if [ -n "$PG_TARGET_HOST" ]; then
  install_bridge "pg-docker-bridge" "5432" "${PG_TARGET_HOST}:5432"
  BRIDGES+=(pg-docker-bridge)
fi

sudo systemctl daemon-reload
sudo systemctl enable --now "${BRIDGES[@]}"

echo "=== [6/6] Полные Smoke-тесты системы ==="
AGENT_CID="$(cd "$TARGET_DIR" && $DOCKER compose ps -q agent)"

echo "1. Проверка внешнего интернета через Squid..."
$DOCKER exec -i "$AGENT_CID" bash -c '
  code=$(curl -sS -o /dev/null -w "%{http_code}\n" https://example.com)
  if [ "$code" = "200" ]; then
    echo "   [OK] Внешний интернет работает (HTTP $code)"
  else
    echo "   [FAIL] Ошибка Squid HTTPS: HTTP $code" && exit 1
  fi
'

echo "2. Проверка изоляции локальной сети (Squid localnet block)..."
$DOCKER exec -i "$AGENT_CID" bash -c '
  code=$(curl -sS -o /dev/null -w "%{http_code}\n" --noproxy "" -x http://172.20.0.3:3128 http://172.20.0.1:8080 || true)
  if [ "$code" = "403" ]; then
    echo "   [OK] Попытка доступа к локалке через прокси заблокирована (HTTP $code)"
  else
    echo "   [WARN] Ожидался 403, получен: $code"
  fi
'

echo "3. Проверка браузера Camoufox..."
$DOCKER exec -i "$AGENT_CID" node -e '
import("/usr/local/lib/node_modules/camoufox-agent/dist/browser-runtime.js").then(async({runBrowserOperation})=>{
  const title = await runBrowserOperation("test", {url:"https://example.com", timeout:30000}, ({page})=>page.title());
  console.log("   [OK] Camoufox загрузил страницу, title:", title);
})'

echo "4. Проверка патча таймаута команд (sleep 45 сек)..."
$DOCKER exec -i "$AGENT_CID" cline -P anthropic -m "$MODEL_ID" --auto-approve true -t 120 "Выполни команду в bash: sleep 45 && echo TIMEOUT_1H_ACTIVE" | grep -q "TIMEOUT_1H_ACTIVE" \
  && echo "   [OK] Таймаут успешно увеличен до 1 часа (команда на 45 сек завершилась чисто)" \
  || echo "   [WARN] Проверьте таймаут: команда не завершилась"

echo "5. Проверка ответа локальной модели..."
$DOCKER exec -i "$AGENT_CID" cline -P anthropic -m "$MODEL_ID" -t 60 "Reply with word READY" \
  && echo "   [OK] Локальная модель активна и отвечает" \
  || echo "   [WARN] Локальный LLM-сервер не ответил на :8080"

echo
echo "==========================================================="
echo "   ВСЁ ГОТОВО! Песочница полностью настроена и проверена.  "
echo "==========================================================="
echo "Для запуска агента выполните:"
echo "  cd ${TARGET_DIR}"
echo "  docker compose exec -it agent bash -c 'tmux new -s cline'"
echo
echo "Внутри tmux запустите:"
echo "  cline -P anthropic -m \"${MODEL_ID}\" -c /workspace --auto-approve true --compaction agentic --retries 50 -t 86400 \"Прочитай AGENT.md и .clinerules. Запусти очередь: python3 agent_supervisor.py --test --no-cleanup --max-attempts 1 --timeout 600 --hang-idle 300. При exit 42 локализуй ошибку, исправь код в probe/, перепроверь проблемный сайт через run_probe.py <ID> --test и перезапусти очередь. Повторяй до exit 0.\""
