#!/usr/bin/env bash
# =============================================================================
# deploy.sh — развёртывание лабораторной среды для демонстрации обхода 2FA
# в Keycloak (сценарий SSO + step-up).
#
# Использование:
#   1. Отредактируйте переменные MAIN_DOMAIN, MAPPING_IP и USE_HOST_GATEWAY.
#   2. chmod +x deploy.sh
#   3. ./deploy.sh
# =============================================================================
set -euo pipefail

# ============================================================
# ПАРАМЕТРЫ, которые задаёт пользователь
# ============================================================
MAIN_DOMAIN="tinoxinfra.ru"        # основной домен (apex)
MAPPING_IP="192.168.0.109"         # LAN-IP хоста, куда мапятся все субдомены

# Как контейнеры будут резолвить keycloak.<домен>:
#   true  — через host-gateway (не зависит от LAN-IP и firewall) — РЕКОМЕНДУЕТСЯ
#   false — через MAPPING_IP (нужно, чтобы firewall пропускал docker → LAN-IP)
USE_HOST_GATEWAY="true"

# ============================================================
# Производные параметры (менять не нужно)
# ============================================================
KEYCLOAK_HOST="keycloak.${MAIN_DOMAIN}"
GITLAB_HOST="gitlab.${MAIN_DOMAIN}"
MYAPP_HOST="myapp.${MAIN_DOMAIN}"

KEYCLOAK_PORT="8443"
GITLAB_PORT="8081"
MYAPP_PORT="8082"

KC_REALM="myrealm"
KC_ADMIN_USER="admin"
KC_ADMIN_PASS="admin"

WORKDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CERTS_DIR="${WORKDIR}/certs"
APP_DIR="${WORKDIR}/monitoring-app"
SECRETS_FILE="${WORKDIR}/deploy-secrets.txt"

# ============================================================
# Утилиты
# ============================================================
log_info() { printf "\033[1;34m[INFO]\033[0m %s\n" "$*"; }
log_ok()   { printf "\033[1;32m[ OK ]\033[0m %s\n" "$*"; }
log_warn() { printf "\033[1;33m[WARN]\033[0m %s\n" "$*"; }
log_err()  { printf "\033[1;31m[ERR ]\033[0m %s\n" "$*" >&2; }

if docker compose version >/dev/null 2>&1; then
  DC="docker compose"
elif command -v docker-compose >/dev/null 2>&1; then
  DC="docker-compose"
else
  log_err "Docker Compose не найден."
  exit 1
fi

need() { command -v "$1" >/dev/null 2>&1 || { log_err "Не найдено: $1"; exit 1; }; }
need openssl
need curl
need python3
need docker

# ============================================================
# Шаг 0. Валидация параметров
# ============================================================
if [[ -z "${MAIN_DOMAIN}" || -z "${MAPPING_IP}" ]]; then
  log_err "MAIN_DOMAIN и MAPPING_IP должны быть заданы в начале скрипта."
  exit 1
fi

if [[ "${MAPPING_IP}" =~ ^127\. || "${MAPPING_IP}" == "localhost" ]]; then
  log_err "MAPPING_IP не может быть 127.0.0.1/localhost:"
  log_err "контейнеры не достучатся до хоста по loopback. Укажите LAN-IP хоста."
  exit 1
fi

if ! ip -4 addr show 2>/dev/null | grep -q "inet ${MAPPING_IP}/"; then
  log_warn "IP ${MAPPING_IP} не найден среди интерфейсов этого хоста."
  log_warn "Если лаборатория разворачивается не на этом хосте — проигнорируйте."
fi

log_info "Домен:        ${MAIN_DOMAIN}"
log_info "IP маппинга:  ${MAPPING_IP}"
log_info "Keycloak:     https://${KEYCLOAK_HOST}:${KEYCLOAK_PORT}"
log_info "GitLab:       http://${GITLAB_HOST}:${GITLAB_PORT}"
log_info "Monitoring:   http://${MYAPP_HOST}:${MYAPP_PORT}"
log_info "Host-gateway: ${USE_HOST_GATEWAY}"

# ============================================================
# Шаг 1. Секреты (переиспользуем, если уже есть)
# ============================================================
if [[ -f "${SECRETS_FILE}" ]]; then
  # shellcheck disable=SC1090
  source "${SECRETS_FILE}"
  log_warn "Секреты найдены в ${SECRETS_FILE} — переиспользую."
else
  GITLAB_CLIENT_SECRET="$(openssl rand -hex 32)"
  MYAPP_CLIENT_SECRET="$(openssl rand -hex 32)"
  cat > "${SECRETS_FILE}" <<EOF
# Секреты лабораторной среды. НЕ коммитьте в git.
KC_ADMIN_USER="${KC_ADMIN_USER}"
KC_ADMIN_PASS="${KC_ADMIN_PASS}"
GITLAB_CLIENT_SECRET="${GITLAB_CLIENT_SECRET}"
MYAPP_CLIENT_SECRET="${MYAPP_CLIENT_SECRET}"
EOF
  chmod 600 "${SECRETS_FILE}"
  log_ok "Секреты сохранены в ${SECRETS_FILE}"
fi

# ============================================================
# Шаг 2. CA и серверный сертификат
# ============================================================
mkdir -p "${CERTS_DIR}"

if [[ -f "${CERTS_DIR}/ca.crt" && -f "${CERTS_DIR}/keycloak.crt" ]]; then
  log_warn "Сертификаты уже существуют в ${CERTS_DIR} — переиспользую."
else
  log_info "Генерирую CA..."
  openssl genrsa -out "${CERTS_DIR}/ca.key" 4096 2>/dev/null
  openssl req -x509 -new -nodes -key "${CERTS_DIR}/ca.key" \
    -sha256 -days 3650 \
    -subj "/CN=Lab Internal CA" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -out "${CERTS_DIR}/ca.crt"

  log_info "Генерирую серверный сертификат для ${KEYCLOAK_HOST}..."
  openssl genrsa -out "${CERTS_DIR}/keycloak.key" 2048 2>/dev/null
  openssl req -new -key "${CERTS_DIR}/keycloak.key" \
    -subj "/CN=${KEYCLOAK_HOST}" \
    -out "${CERTS_DIR}/keycloak.csr"

  cat > "${CERTS_DIR}/keycloak.ext" <<EOF
basicConstraints=CA:FALSE
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:${KEYCLOAK_HOST},IP:${MAPPING_IP}
EOF

  openssl x509 -req -in "${CERTS_DIR}/keycloak.csr" \
    -CA "${CERTS_DIR}/ca.crt" -CAkey "${CERTS_DIR}/ca.key" -CAcreateserial \
    -out "${CERTS_DIR}/keycloak.crt" \
    -days 3650 -sha256 -extfile "${CERTS_DIR}/keycloak.ext"

  rm -f "${CERTS_DIR}/keycloak.csr" "${CERTS_DIR}/keycloak.ext"

  chmod 600 "${CERTS_DIR}/ca.key" "${CERTS_DIR}/keycloak.key"
  chmod 644 "${CERTS_DIR}/ca.crt" "${CERTS_DIR}/keycloak.crt"
  log_ok "Сертификаты готовы."
fi

# ============================================================
# Шаг 3. nginx.conf
# ============================================================
log_info "Генерирую nginx.conf..."
cat > "${WORKDIR}/nginx.conf" <<EOF
events {}
http {
    server {
        listen 443 ssl;
        server_name ${KEYCLOAK_HOST};

        ssl_certificate     /etc/nginx/certs/keycloak.crt;
        ssl_certificate_key /etc/nginx/certs/keycloak.key;

        location / {
            proxy_pass http://keycloak:8080;

            proxy_set_header Host              \$http_host;
            proxy_set_header X-Real-IP         \$remote_addr;
            proxy_set_header X-Forwarded-For   \$proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto \$scheme;
            proxy_set_header X-Forwarded-Host  \$http_host;
            proxy_set_header X-Forwarded-Port  \$server_port;
        }
    }
}
EOF

# ============================================================
# Шаг 4. openssl.cnf (фикс OpenSSL 3.6 для GitLab)
# ============================================================
log_info "Готовлю openssl.cnf с фиксом для OpenSSL 3.6 (GitLab 18.11+)..."
if ! docker image inspect gitlab/gitlab-ce:latest >/dev/null 2>&1; then
  log_info "Скачиваю образ GitLab (нужен для извлечения openssl.cnf)..."
  docker pull gitlab/gitlab-ce:latest >/dev/null
fi
docker run --rm --entrypoint cat gitlab/gitlab-ce:latest \
  /opt/gitlab/embedded/ssl/openssl.cnf > "${WORKDIR}/openssl.cnf"

OPENSSL_CNF_PATH="${WORKDIR}/openssl.cnf" python3 - <<'PYEOF'
import os
p = os.environ["OPENSSL_CNF_PATH"]
with open(p) as f:
    c = f.read()

if "ssl_conf = ssl_sect" not in c:
    c = c.replace(
        "[openssl_init]\nproviders = provider_sect",
        "[openssl_init]\nproviders = provider_sect\nssl_conf = ssl_sect",
        1,
    )

if "[ssl_sect]" not in c:
    c += "\n[ssl_sect]\nsystem_default = system_default_sect\n\n" \
         "[system_default_sect]\nGroups = X25519:P-256:P-384:P-521\n"

with open(p, "w") as f:
    f.write(c)
print("openssl.cnf пропатчен")
PYEOF

# ============================================================
# Шаг 5. gitlab.rb
# ============================================================
log_info "Генерирую gitlab.rb..."
cat > "${WORKDIR}/gitlab.rb" <<EOF
# GitLab + Keycloak OIDC
gitlab_rails['omniauth_enabled'] = true
gitlab_rails['omniauth_allow_single_sign_on'] = ['openid_connect']
gitlab_rails['omniauth_block_auto_created_users'] = false
gitlab_rails['rake_cache_clear'] = false

gitlab_rails['omniauth_providers'] = [
  {
    name: "openid_connect",
    label: "Keycloak",
    args: {
      name: "openid_connect",
      scope: ["openid", "profile", "email"],
      response_type: "code",
      issuer: "https://${KEYCLOAK_HOST}:${KEYCLOAK_PORT}/realms/${KC_REALM}",
      discovery: true,
      client_auth_method: "query",
      uid_field: "preferred_username",
      pkce: true,
      client_options: {
        identifier: "gitlab",
        secret: "${GITLAB_CLIENT_SECRET}",
        redirect_uri: "http://${GITLAB_HOST}:${GITLAB_PORT}/users/auth/openid_connect/callback"
      }
    }
  }
]
EOF

# ============================================================
# Шаг 6. monitoring-app
# ============================================================
log_info "Генерирую monitoring-app..."
mkdir -p "${APP_DIR}"

cat > "${APP_DIR}/Dockerfile" <<'EOF'
FROM python:3.12-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY . .
CMD ["python", "app.py"]
EOF

cat > "${APP_DIR}/requirements.txt" <<'EOF'
Flask
Flask-OIDC
requests
EOF

cat > "${APP_DIR}/app.py" <<'EOF'
import os
from flask import Flask, redirect, url_for
from flask_oidc import OpenIDConnect

app = Flask(__name__)
app.secret_key = os.environ.get("FLASK_SECRET_KEY", os.urandom(24).hex())

app.config.update({
    "OIDC_CLIENT_SECRETS": "client_secrets.json",
    "OIDC_SCOPES": ["openid", "email", "profile"],
    "OIDC_INTROSPECTION_AUTH_METHOD": "client_secret_post",
    "OIDC_VERIFY_SSL": os.environ.get("OIDC_VERIFY_SSL", "false").lower() == "true",
    "OIDC_ID_TOKEN_COOKIE_SECURE": False,
    "OIDC_COOKIE_SECURE": False,
})

oidc = OpenIDConnect(app)

@app.route("/")
def index():
    if oidc.user_loggedin:
        email = oidc.user_getfield("email") or oidc.user_getfield("preferred_username")
        return f"Monitoring App: hello, {email}! <br><a href='/logout'>Logout</a>"
    return "Not logged in. <a href='/login'>Login via Keycloak</a>"

@app.route("/login")
@oidc.require_login
def login():
    return redirect(url_for("index"))

@app.route("/logout")
def logout():
    oidc.logout()
    return redirect(url_for("index"))

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5000)
EOF

cat > "${APP_DIR}/client_secrets.json" <<EOF
{
  "web": {
    "client_id": "monitoring-app",
    "client_secret": "${MYAPP_CLIENT_SECRET}",
    "auth_uri":     "https://${KEYCLOAK_HOST}:${KEYCLOAK_PORT}/realms/${KC_REALM}/protocol/openid-connect/auth",
    "token_uri":    "https://${KEYCLOAK_HOST}:${KEYCLOAK_PORT}/realms/${KC_REALM}/protocol/openid-connect/token",
    "issuer":       "https://${KEYCLOAK_HOST}:${KEYCLOAK_PORT}/realms/${KC_REALM}",
    "userinfo_uri": "https://${KEYCLOAK_HOST}:${KEYCLOAK_PORT}/realms/${KC_REALM}/protocol/openid-connect/userinfo",
    "redirect_uris": ["http://${MYAPP_HOST}:${MYAPP_PORT}/*"]
  }
}
EOF

# ============================================================
# Шаг 7. docker-compose-kk.yml
# ============================================================
log_info "Генерирую docker-compose-kk.yml..."
cat > "${WORKDIR}/docker-compose-kk.yml" <<EOF
name: lab-kk

services:
  postgres:
    image: postgres:17-alpine
    environment:
      POSTGRES_DB: keycloak
      POSTGRES_USER: keycloak
      POSTGRES_PASSWORD: keycloak_password
    networks:
      - backend_net
    volumes:
      - postgres_data:/var/lib/postgresql/data

  keycloak:
    image: quay.io/keycloak/keycloak:26.6.2
    command: start-dev
    environment:
      KC_DB: postgres
      KC_DB_URL: jdbc:postgresql://postgres:5432/keycloak
      KC_DB_USERNAME: keycloak
      KC_DB_PASSWORD: keycloak_password
      KC_PROXY_HEADERS: xforwarded
      KC_HOSTNAME: "https://${KEYCLOAK_HOST}:${KEYCLOAK_PORT}"
      KC_BOOTSTRAP_ADMIN_USERNAME: "${KC_ADMIN_USER}"
      KC_BOOTSTRAP_ADMIN_PASSWORD: "${KC_ADMIN_PASS}"
      KC_SPI_LOGIN_PROTOCOL_OPENID_CONNECT_COOKIE_SAME_SITE: "None"
    networks:
      - backend_net
    depends_on:
      - postgres

  nginx:
    image: nginx:alpine
    ports:
      - "${KEYCLOAK_PORT}:443"
    volumes:
      - ./nginx.conf:/etc/nginx/nginx.conf:ro
      - ./certs:/etc/nginx/certs:ro
    networks:
      - backend_net
      - frontend_net
    depends_on:
      - keycloak

networks:
  backend_net:
    driver: bridge
    internal: true
  frontend_net:
    driver: bridge

volumes:
  postgres_data:
EOF

# ============================================================
# Шаг 8. docker-compose-services.yml
# ============================================================
if [[ "${USE_HOST_GATEWAY}" == "true" ]]; then
  KEYCLOAK_EXTRA_HOST="${KEYCLOAK_HOST}:host-gateway"
  RESOLVE_MODE="host-gateway (не зависит от LAN-IP и firewall)"
else
  KEYCLOAK_EXTRA_HOST="${KEYCLOAK_HOST}:${MAPPING_IP}"
  RESOLVE_MODE="${MAPPING_IP} (firewall должен пропускать docker → LAN-IP)"
fi

log_info "Резолвинг Keycloak из контейнеров: ${RESOLVE_MODE}"
log_info "Генерирую docker-compose-services.yml..."
cat > "${WORKDIR}/docker-compose-services.yml" <<EOF
name: lab-apps

services:
  gitlab:
    image: gitlab/gitlab-ce:latest
    container_name: lab-gitlab
    hostname: ${GITLAB_HOST}
    extra_hosts:
      - "${KEYCLOAK_EXTRA_HOST}"
    environment:
      SSL_CERT_FILE: /etc/gitlab/trusted-certs/ca.crt
      REQUESTS_CA_BUNDLE: /etc/gitlab/trusted-certs/ca.crt
      GITLAB_OMNIBUS_CONFIG: |
        external_url 'http://${GITLAB_HOST}:${GITLAB_PORT}'
        gitlab_rails['gitlab_shell_ssh_port'] = 2222
        gitlab_rails['omniauth_enabled'] = true
        gitlab_rails['omniauth_allow_single_sign_on'] = ['openid_connect']
        gitlab_rails['omniauth_block_auto_created_users'] = false
    ports:
      - "${GITLAB_PORT}:${GITLAB_PORT}"
      - "2222:22"
    volumes:
      - gitlab_data:/var/opt/gitlab
      - ./gitlab.rb:/etc/gitlab/gitlab.rb
      - ./openssl.cnf:/opt/gitlab/embedded/ssl/openssl.cnf:ro
      - ./certs/ca.crt:/etc/gitlab/trusted-certs/ca.crt:ro
    networks:
      - lab-net2

  monitoring-app:
    build: ./monitoring-app
    container_name: lab-monitoring
    extra_hosts:
      - "${KEYCLOAK_EXTRA_HOST}"
    ports:
      - "${MYAPP_PORT}:5000"
    environment:
      REQUESTS_CA_BUNDLE: /etc/ssl/certs/lab-ca.crt
      OIDC_VERIFY_SSL: "false"
    volumes:
      - ./certs/ca.crt:/etc/ssl/certs/lab-ca.crt:ro
    networks:
      - lab-net2

networks:
  lab-net2:
    driver: bridge

volumes:
  gitlab_data:
EOF

# ============================================================
# Шаг 9. Запуск Keycloak-стека
# ============================================================
log_info "Удаляю возможные конфликтующие контейнеры..."
docker rm -f lab-gitlab lab-monitoring 2>/dev/null || true

log_info "Запускаю Keycloak-стек (postgres + keycloak + nginx)..."
${DC} -f "${WORKDIR}/docker-compose-kk.yml" up -d

log_info "Ожидаю готовности Keycloak (может занять до 2 минут)..."
for i in $(seq 1 60); do
  if curl -kfsS --resolve "${KEYCLOAK_HOST}:${KEYCLOAK_PORT}:127.0.0.1" \
       "https://${KEYCLOAK_HOST}:${KEYCLOAK_PORT}/realms/master/.well-known/openid-configuration" \
       >/dev/null 2>&1; then
    log_ok "Keycloak готов (проверка с хоста)."
    break
  fi
  sleep 3
  if [[ $i -eq 60 ]]; then
    log_err "Keycloak не поднялся за 180с. Проверьте: ${DC} -f docker-compose-kk.yml logs"
    exit 1
  fi
done

# ============================================================
# Шаг 10. Проверка сетевой достижимости из контейнера
# ============================================================
log_info "Проверяю сетевую достижимость Keycloak из docker-контейнера..."
if docker run --rm \
    --add-host "${KEYCLOAK_EXTRA_HOST}" \
    curlimages/curl:latest \
    -kfsS --max-time 10 \
    "https://${KEYCLOAK_HOST}:${KEYCLOAK_PORT}/realms/master/.well-known/openid-configuration" \
    >/dev/null 2>&1; then
  log_ok "Контейнер видит Keycloak (${RESOLVE_MODE})."
else
  log_warn "Контейнер НЕ видит Keycloak (${RESOLVE_MODE})."
  if [[ "${USE_HOST_GATEWAY}" != "true" ]]; then
    log_warn "Проверьте firewall (ufw/firewalld): docker → ${MAPPING_IP}:${KEYCLOAK_PORT}."
    log_warn "Или переключите USE_HOST_GATEWAY=true (устойчивее к firewall)."
  else
    log_warn "Убедитесь, что nginx слушает на 0.0.0.0:${KEYCLOAK_PORT}."
  fi
fi

# ============================================================
# Шаг 11. Запуск стека приложений
# ============================================================
log_info "Запускаю стек приложений (gitlab + monitoring-app)..."
${DC} -f "${WORKDIR}/docker-compose-services.yml" up -d --build

# ============================================================
# Шаг 12. Результат
# ============================================================
cat <<EOF

╔══════════════════════════════════════════════════════════════════╗
║  Развёртывание завершено.                                        ║
╚══════════════════════════════════════════════════════════════════╝

1) Добавьте эти строки в /etc/hosts на хосте и на машине-клиенте:

# === НАЧАЛО lab-keycloak ===
${MAPPING_IP}  ${MAIN_DOMAIN}
${MAPPING_IP}  ${KEYCLOAK_HOST}  ${GITLAB_HOST}  ${MYAPP_HOST}
# === КОНЕЦ lab-keycloak ===

2) Адреса сервисов:
   - Keycloak:   https://${KEYCLOAK_HOST}:${KEYCLOAK_PORT}  (admin / ${KC_ADMIN_PASS})
   - GitLab:     http://${GITLAB_HOST}:${GITLAB_PORT}
   - Monitoring: http://${MYAPP_HOST}:${MYAPP_PORT}

3) Секреты и клиенты Keycloak (создать вручную в админке):

   Realm: ${KC_REALM}   (создать, если ещё не создан)

   Клиент "gitlab":
     - Client authentication: ON
     - Standard flow: ON
     - Valid redirect URIs:
         http://${GITLAB_HOST}:${GITLAB_PORT}/users/auth/openid_connect/callback
     - Web origins: http://${GITLAB_HOST}:${GITLAB_PORT}
     - Client secret:  ${GITLAB_CLIENT_SECRET}

   Клиент "monitoring-app":
     - Client authentication: ON
     - Standard flow: ON
     - Valid redirect URIs:
         http://${MYAPP_HOST}:${MYAPP_PORT}/*
     - Web origins: http://${MYAPP_HOST}:${MYAPP_PORT}
     - Client secret:  ${MYAPP_CLIENT_SECRET}

4) После создания клиентов перезапустите приложения:
   ${DC} -f docker-compose-services.yml restart gitlab monitoring-app

5) Проверка сценария:
   - Войти в http://${MYAPP_HOST}:${MYAPP_PORT} через Keycloak (только пароль).
   - Не выходя, открыть http://${GITLAB_HOST}:${GITLAB_PORT}.
   - Нажать "Войти через Keycloak" — GitLab должен пустить без запроса OTP.

Режим резолвинга Keycloak из контейнеров: ${RESOLVE_MODE}
Секреты сохранены в: ${SECRETS_FILE}
EOF