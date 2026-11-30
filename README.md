# Isolated Coding Agent Sandbox (`cline` + `gVisor` + `Squid` + `Camoufox`)

Шаблон изолированной песочницы для запуска автономного AI-агента (`cline` CLI) над рабочим проектом без прямого доступа к хосту, локальной сети, приватным подсетям и привилегированным кредам БД.

## Архитектура

```text
[ Интернет ]
     ▲
     │  internet_net (bridge)
[ proxy: ubuntu/squid @ 172.20.0.3:3128 ]  <-- режет localnet: RFC1918, 127/8, 169.254/16, 100.64/10, ::1, fc00::/7, fe80::/10
     ▲
     │  isolated_net (internal: true, 172.20.0.0/16, gw 172.20.0.1)
[ agent: runsc (gVisor) @ 172.20.0.2 ]
     ├── /workspace         <- WORKSPACE_PATH из .env
     ├── /root/.cline       <- ./cline-data (настройки, MCP, сессии)
     └── Точечные socat-мосты на хосте (слушают строго 172.20.0.1):
           ├── :8080 -> LLM API
           ├── :8888 -> SearXNG (опционально)
           └── :5432 -> Postgres под урезанной ролью (опционально)
```

### Модель безопасности
* **Нет прямого выхода наружу (`internal: true`):** у контейнера `agent` нет внешнего DNS и маршрута по умолчанию. Весь внешний HTTP/HTTPS-трафик (`curl`, Python, Node с `NODE_USE_ENV_PROXY=1`, `camoufox`) идёт только через `squid`, где заблокированы приватные, loopback, CGNAT/Tailscale (`100.64.0.0/10`) и metadata-адреса (`169.254.0.0/16`).
* **Изоляция ядра (`runtime: runsc`):** gVisor перехватывает системные вызовы в userspace + заданы лимиты ресурсов (`2.0 CPU`, `4G RAM`, `pids: 512`).
* **Безопасная работа с БД:**
  * по умолчанию доступ к БД лучше не пробрасывать (использовать локальный тестовый Postgres внутри `isolated_net`);
  * если нужен доступ к внешней БД — пробрасывается только порт `5432` через `socat` на `172.20.0.1`, а в `.env` передаётся отдельная ограниченная роль (`agent_ro`: `SELECT`, `statement_timeout = '5s'`, `default_transaction_read_only = on`);
  * в коде проекта (`os.getenv("PG_HOST", ...)` и т.д.) и в `__pycache__/*.pyc` не должно оставаться старых дефолтных паролей.

---

## Требования и важные нюансы

### 1. gVisor (`runsc`) версии `20261123.2` или новее
Пакет `runsc` из стандартного репозитория Ubuntu 24.04 (`20230807.0`) не поддерживает `arch_prctl(ARCH_SET_GS)`, из-за чего Camoufox / Firefox ≥ 136 падает при запуске с ошибкой:
`wasm_rt_syscall_set_segue_base error: Invalid argument`.

Установка актуального архива `gvisor.tar.zstd` / `gvisor.tar.bz2` (внутри `runsc`, `containerd-shim-runsc-v1` и `gvisor-bin/`, их нужно распаковывать вместе в `/usr/local/bin`):

```bash
cd /tmp
URL="https://storage.googleapis.com/gvisor/releases/release/latest/$(uname -m)"
if command -v zstd >/dev/null 2>&1; then EXT=zstd; TARFLAG="--zstd"; else EXT=bz2; TARFLAG="-j"; fi
curl -4 -fLO --connect-timeout 10 "$URL/gvisor.tar.$EXT"
curl -4 -fLO --connect-timeout 10 "$URL/gvisor.tar.$EXT.sha512"
sha512sum -c "gvisor.tar.$EXT.sha512"
sudo tar $TARFLAG -xf "gvisor.tar.$EXT" -C /usr/local/bin
rm -f "gvisor.tar.$EXT" "gvisor.tar.$EXT.sha512"
sudo /usr/local/bin/runsc install
sudo systemctl restart docker
/usr/local/bin/runsc --version
```

### 2. `camoufox-agent` в `internal: true`
* `CAMOUFOX_MCP_ALLOWED_PRIVATE_HOSTS` запрещает IP-литералы, поэтому прокси задаётся по имени `http://proxy:3128` через `extra_hosts: "proxy:172.20.0.3"`.
* Открывать DNS (`53/udp`) для контейнера нельзя (канал DNS-туннелирования), поэтому в `Dockerfile` пропатчены `dist/policy.js` и `dist/browser-options.js`: внешние домены не падают на локальном `dns.lookup()`, а идут в Squid (который сам резолвит DNS и режет `localnet`), при этом `localhost`, `*.local`, приватные IP и `/etc/hosts`-адреса (`host.docker.internal`) остаются заблокированы.
* Иногда самый первый `CONNECT` к новому домену в Squid может завершиться `503` по таймауту (например, при недоступном IPv6) — повторный запрос проходит штатно (`200`).

### 3. Особенности `cline` CLI
* `cline auth -b` не поддерживает флаг `-b` для провайдера `anthropic`, поэтому `baseUrl` и `apiKey` задаются в `providers.json`.
* Контекстное окно (`200000`) и параметры кастомной модели задаются в `models.json` (`version: 1`). Предупреждение `@ai-sdk/anthropic` о `maxOutputTokens limited to 4096` для неизвестного ID модели на обычную работу не влияет.
* Флаг `-t` принимает целое число секунд `>= 1` (`-t 0` запрещён, используйте например `-t 86400`).
* `LANG=C.UTF-8` и `LC_ALL=C.UTF-8` нужны для корректного ввода кириллицы в `tmux`.
* Контейнер запускает `cline` от `root`, поэтому файлы внутри `./cline-data/` на хосте принадлежат `root` (редактируйте через `sudo tee`).

---

## Быстрый старт

### 1. Подготовить `.env` и `requirements.txt`
```bash
cp .env.example .env
chmod 600 .env
```
Укажите в `.env` путь к проекту (`WORKSPACE_PATH`) и при необходимости креды ограниченной роли БД (`PG_USER`, `PG_PASS`). При необходимости добавьте Python-зависимости проекта в `requirements.txt`.

### 2. Настроить `socat`-мосты на хосте (`systemd`)
Требуется установленный `socat` на хосте (`sudo apt install -y socat`).

```bash
sudo cp examples/systemd/llm-docker-bridge.service /etc/systemd/system/
sudo cp examples/systemd/searxng-docker-bridge.service /etc/systemd/system/
# опционально (предварительно вписав YOUR_PG_HOST):
# sudo cp examples/systemd/pg-docker-bridge.service /etc/systemd/system/

sudo systemctl daemon-reload
sudo systemctl enable --now llm-docker-bridge searxng-docker-bridge
```

### 3. Подготовить ограниченную роль Postgres (если используется БД)
```sql
CREATE ROLE agent_ro WITH LOGIN PASSWORD 'STRONG_RANDOM_PASSWORD'
  NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT CONNECTION LIMIT 5;
ALTER ROLE agent_ro SET statement_timeout = '5s';
ALTER ROLE agent_ro SET default_transaction_read_only = on;

REVOKE ALL ON DATABASE app_db FROM PUBLIC;
GRANT CONNECT ON DATABASE app_db TO agent_ro;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO agent_ro;
GRANT SELECT ON TABLE public.target_table TO agent_ro;
```

### 4. Скопировать конфиги `cline`
```bash
mkdir -p cline-data/data/settings
cp examples/cline-settings/providers.json cline-data/data/settings/
cp examples/cline-settings/models.json cline-data/data/settings/
cp examples/cline-settings/cline_mcp_settings.json cline-data/data/settings/
```
Замените `"your-local-model-id"` в `providers.json` и `models.json` на фактический ID вашей модели.

### 5. Собрать и запустить контейнеры
```bash
docker compose build
docker compose up -d
```

---

## Smoke-тесты

```bash
# 1. Сеть и Squid (внешний HTTPS работает, локалка заблокирована)
docker exec -i $(docker compose ps -q agent) bash -c '
  curl -sS -o /dev/null -w "Squid HTTPS: %{http_code}\n" https://example.com
  curl -sS -o /dev/null -w "Squid localnet block: %{http_code}\n" -x http://172.20.0.3:3128 http://172.20.0.1:8080 || true
'

# 2. Camoufox через Squid под runsc
docker exec -i $(docker compose ps -q agent) node -e 'import("/usr/local/lib/node_modules/camoufox-agent/dist/browser-runtime.js").then(async({runBrowserOperation})=>{console.log("PAGE TITLE:",await runBrowserOperation("test",{url:"https://example.com",timeout:30000},({page})=>page.title()))})'

# 3. cline + LLM
docker exec -i $(docker compose ps -q agent) cline -P anthropic -m "your-local-model-id" -t 60 "Reply with just OK"
```

---

## Запуск агента в `tmux`

```bash
docker exec -it $(docker compose ps -q agent) bash -c 'tmux new -s cline'
```

Внутри `tmux`:
```bash
cline \
  -P anthropic \
  -m "your-local-model-id" \
  -c /workspace \
  --auto-approve true \
  --compaction agentic \
  --retries 25 \
  -t 86400 \
  "Выполни задачу в /workspace и не завершай работу, пока проверки не пройдут с exit 0."
```

* Отключиться без остановки: `Ctrl+B`, затем `D`.
* Вернуться: `docker exec -it $(docker compose ps -q agent) tmux attach -t cline`.
* Возобновить прерванную сессию:
  ```bash
  docker exec -it $(docker compose ps -q agent) cline history
  docker exec -it $(docker compose ps -q agent) cline --id <session-id> --auto-approve true --retries 25 -t 86400 "Продолжай до завершения"
  ```
