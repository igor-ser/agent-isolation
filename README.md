# Изолированный доступ из Docker-контейнера к локальному LLM API (хост `:8080`)

## Суть решения
Локальный сервер LLM API на хосте слушает только `127.0.0.1:8080`. Чтобы изолированный Docker-контейнер (с агентами `cline` и `agent_supervisor.py`) мог обращаться к этому API без перевода контейнера в режим `--network host` и без открытия порта `8080` в интернет (`0.0.0.0`), на хосте настроен точечный проброс порта строго на IP-шлюз изолированной bridge-сети контейнера (`172.20.0.1`).

### Архитектура и безопасность
* **Контейнер (агент):** работает в изолированной Docker-сети (IP `172.20.0.2`).
* **Шлюз сети (хост):** `172.20.0.1` (интерфейс `br-eb2b0737639a`).
* **Проброс на хосте:** `172.20.0.1:8080` → `127.0.0.1:8080` через `socat`.
* **Почему безопасно:** порт `8080` открыт только внутри виртуального моста `172.20.0.1`. Он недоступен из интернета, локальной сети и других Docker-сетей, а контейнер не получает доступа к остальным локальным сервисам хоста.

---

## 1. Настройка на хосте (основной сервер)

### Временный запуск (до перезагрузки)
Если нужно поднять мост вручную прямо сейчас:
```bash
# Узнать IP шлюза сети контейнера (обычно 172.20.0.1)
ip addr show | grep -E "docker0|br-" -A 2

# Запустить изолированный проброс порта 8080
socat TCP-LISTEN:8080,bind=172.20.0.1,fork,reuseaddr TCP:127.0.0.1:8080 &
```
*(Если `socat` не установлен: `sudo apt update && sudo apt install -y socat`).*

### Постоянное развертывание через `systemd` (автозапуск после ребута)
Создайте системный сервис `/etc/systemd/system/llm-docker-bridge.service`:
```bash
sudo tee /etc/systemd/system/llm-docker-bridge.service > /dev/null <<'EOF'
[Unit]
Description=Isolated Socat Bridge for Docker Agent to Localhost:8080
After=network.target docker.service
Requires=docker.service

[Service]
Type=simple
ExecStart=/usr/bin/socat TCP-LISTEN:8080,bind=172.20.0.1,fork,reuseaddr TCP:127.0.0.1:8080
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
```

Включите и запустите сервис:
```bash
sudo systemctl daemon-reload
sudo systemctl enable --now llm-docker-bridge.service
sudo systemctl status llm-docker-bridge.service
```

*(Опционально)* Если используется фаервол `ufw`, разрешите трафик только для этой подсети:
```bash
sudo ufw allow from 172.20.0.0/16 to 172.20.0.1 port 8080 proto tcp
```

*(Опционально)* Чтобы при пересоздании контейнера Docker не сменил подсеть `172.20.0.0/16`, закрепите её в `docker-compose.yml`:
```yaml
networks:
  agent_net:
    driver: bridge
    ipam:
      config:
        - subnet: 172.20.0.0/16
          gateway: 172.20.0.1
```

---

## 2. Настройка внутри Docker-контейнера (`/workspace`)

1. **Переменные окружения (`.env` или экспорт в сессии):**
   В скрипте `agent_supervisor.py` (строка 119) по умолчанию указан `http://127.0.0`. Переопределите адрес через переменную `LLM_API_BASE`:
   ```bash
   export LLM_API_BASE="http://172.20.0"
   ```
   Или добавьте строку в `/workspace/.env`:
   ```env
   LLM_API_BASE=http://172.20.0
   ```

2. **Настройка `cline` CLI:**
   В конфигурации провайдера (OpenAI Compatible) укажите Base URL:
   ```text
   http://172.20.0
   ```

---

## 3. Проверка работоспособности (изнутри контейнера)

```bash
# Проверка доступности API-эндпоинта
curl http://172.20.0/models
```
*Примечание: `curl -I` (метод `HEAD`) возвращает `501 Unsupported method ('HEAD')` от Python BaseHTTP — это нормальное поведение и подтверждает, что соединение проходит.*

---

## 4. Управление и диагностика

* **Проверить, слушает ли проброс на хосте:**
  ```bash
  ss -tlnp | grep 8080
  ```
  Ожидаемый результат: `172.20.0.1:8080` (процесс `socat`) и `127.0.0.1:8080` (процесс `python3`).
* **Перезапустить мост на хосте:**
  ```bash
  sudo systemctl restart llm-docker-bridge.service
  ```
* **Если контейнер пересоздался и получил другую подсеть (например, `172.21.0.2`):**
  Проверьте новый IP шлюза командой `cat /etc/hosts` внутри контейнера или `ip addr` на хосте и обновите `bind=` в `/etc/systemd/system/llm-docker-bridge.service`.
