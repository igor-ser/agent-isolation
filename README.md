# Isolated Coding Agent Sandbox (`bootstrap-isolated-agent.sh`)

Однофайловый установщик изолированной песочницы для автономного AI-агента (`cline` CLI) на Ubuntu / Debian.

Скрипт `bootstrap-isolated-agent.sh` на чистом сервере сам:
1. Установит недостающие зависимости (`curl`, `socat`, `docker`, `docker compose`).
2. Проверит и при необходимости обновит `gVisor (runsc >= 20261123)` для совместимости с Camoufox / Firefox ≥ 136.
3. Сгенерирует всю структуру песочницы (`Dockerfile`, `docker-compose.yml`, `squid.conf`, `entrypoint.sh`, `.env`, `.gitignore`, подхватит `requirements.txt` из вашего проекта).
4. Соберёт образ, поднимет контейнеры и при первом старте автоматически создаст конфиги `cline` (`providers.json`, `models.json`, `cline_mcp_settings.json`).
5. Настроит и запустит `systemd`-мосты `socat` на шлюзе `172.20.0.1`.
6. Прогонит smoke-тесты (`Squid`, `Camoufox`, `cline`).

---

## Быстрый старт

### Вариант 1: через `git clone`
```bash
git clone https://github.com/<USER>/<REPO>.git
cd <REPO>
chmod +x bootstrap-isolated-agent.sh
./bootstrap-isolated-agent.sh
```

### Вариант 2: одной командой без клонирования
```bash
curl -fsSL https://raw.githubusercontent.com/<USER>/<REPO>/main/bootstrap-isolated-agent.sh -o bootstrap-isolated-agent.sh
chmod +x bootstrap-isolated-agent.sh
./bootstrap-isolated-agent.sh
```

### Что спросит скрипт при запуске
* **Каталог установки** (по умолчанию `~/isolated-agent`).
* **Путь к проекту на хосте** (монтируется в `/workspace`; если там есть `requirements.txt`, он автоматически попадёт в образ `/opt/venv`).
* **ID локальной модели** и размер **контекстного окна** (по умолчанию `200000`).
* **Внешний Postgres host** (опционально; если оставить пустым — мост `:5432` не создаётся и БД полностью недоступна).

---

## Архитектура и модель безопасности

```text
[ Интернет ]
     ▲
     │  internet_net (bridge)
[ proxy: ubuntu/squid @ 172.20.0.3:3128 ]  <-- режет localnet: 0.0.0.0/8, RFC1918, 127/8, 169.254/16, 100.64/10, ::1, fc00::/7, fe80::/10
     ▲
     │  isolated_net (internal: true, 172.20.0.0/16, gw 172.20.0.1)
[ agent: runsc (gVisor) @ 172.20.0.2 ]
     ├── /workspace         <- каталог вашего проекта
     ├── /root/.cline       <- ./cline-data (настройки и история сессий)
     └── Точечные socat-мосты на хосте (слушают строго 172.20.0.1):
           ├── :8080 -> 127.0.0.1:8080     (LLM API, Anthropic-совместимый /v1)
           ├── :8888 -> 127.0.0.1:8888     (SearXNG)
           └── :5432 -> <PG_HOST>:5432     (Postgres под урезанной ролью, опционально)
```

### Основные рубежи изоляции
* **Сеть `isolated_net` (`internal: true`):** нет внешнего DNS и маршрута по умолчанию. Весь внешний трафик (`curl`, Python, Node с `NODE_USE_ENV_PROXY=1`, `camoufox`) идёт только через `squid`.
* **Фильтр `squid.conf`:** блокирует локальные сети (`10/8`, `172.16/12`, `192.168/16`), `127/8`, cloud metadata (`169.254/16`), CGNAT/Tailscale (`100.64/10`) и приватный IPv6.
* **gVisor (`runtime: runsc`):** системные вызовы контейнера изолируются в userspace; заданы лимиты `cpus: 2.0`, `memory: 4G`, `pids: 512`.
* **Защита БД:** используйте отдельную ограниченную роль (например, `agent_ro`) и убедитесь, что в коде проекта и старых `__pycache__/*.pyc` не остались админские пароли.

---

## Что скрипт решает «из коробки»

* **gVisor >= `20261123.2`:** стандартный пакет Ubuntu 24.04 (`20230807.0`) не поддерживает `arch_prctl(ARCH_SET_GS)`, из-за чего Camoufox / Firefox ≥ 136 падает с `wasm_rt_syscall_set_segue_base error: Invalid argument`. Скрипт автоматически ставит актуальный архив `gvisor.tar.*` в `/usr/local/bin` и прописывает `runsc` в Docker.
* **`camoufox-agent` без внешнего DNS:** открывать `53/udp` наружу нельзя (риск DNS-туннелирования), а `CAMOUFOX_MCP_ALLOWED_PRIVATE_HOSTS` запрещает IP-литералы. Поэтому настроены `extra_hosts: "proxy:172.20.0.3"`, `CAMOUFOX_DEFAULT_PROXY=http://proxy:3128` и патч `policy.js`/`browser-options.js` (внешние домены уходят в Squid, локальные и `/etc/hosts` по-прежнему блокируются).
* **Автонастройка `cline`:** `entrypoint.sh` при первом запуске создаёт `providers.json` (с `baseUrl` для `anthropic`), `models.json` (с нужным `contextWindow` и `maxTokens`) и `cline_mcp_settings.json` (`context7`, `searxng`, `camoufox`).
* **Чистый вывод и кириллица:** включены `LANG=C.UTF-8`, `LC_ALL=C.UTF-8`, `NODE_NO_WARNINGS=1` и `/opt/quiet-ai-sdk.cjs` (`globalThis.AI_SDK_LOG_WARNINGS = false`) против спама предупреждений AI SDK в `tmux`.

---

## Подготовка ограниченной роли Postgres (если нужен доступ к БД)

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

*(Если приложению нужна запись результатов — уберите `default_transaction_read_only = on` и выдайте `INSERT, UPDATE` только на конкретную целевую таблицу.)*

---

## Повседневная работа

### Запуск `cline` в `tmux`
```bash
cd ~/isolated-agent
docker exec -it $(docker compose ps -q agent) bash -c 'tmux new -s cline'
```

Внутри `tmux`:
```bash
cline \
  -P anthropic \
  -m "<MODEL_ID>" \
  -c /workspace \
  --auto-approve true \
  --compaction agentic \
  --retries 25 \
  -t 86400 \
  "Выполни задачу в /workspace и не завершай работу, пока проверки не пройдут с exit 0."
```

* Отключиться без остановки агента: `Ctrl+B`, затем `D`.
* Вернуться к сессии:
  ```bash
  cd ~/isolated-agent && docker exec -it $(docker compose ps -q agent) tmux attach -t cline
  ```
* Возобновить прерванную задачу:
  ```bash
  cd ~/isolated-agent
  docker exec -it $(docker compose ps -q agent) cline history
  docker exec -it $(docker compose ps -q agent) cline --id <session-id> --auto-approve true --retries 25 -t 86400 "Продолжай до завершения"
  ```

### Изменение параметров модели или БД после установки
* Конфиги `cline` (`providers.json`, `models.json`, `cline_mcp_settings.json`) лежат в `~/isolated-agent/cline-data/data/settings/` (созданы от `root`, редактируются через `sudo`). Чтобы пересоздать их из `.env` заново — удалите нужный JSON и перезапустите `docker compose up -d`.
* После правки `~/isolated-agent/.env` примените изменения командой:
  ```bash
  cd ~/isolated-agent && docker compose up -d
  ```
