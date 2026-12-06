# 🎯 damn-vulnerable-sso-labs

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![Keycloak](https://img.shields.io/badge/Keycloak-26.x-blue)](https://www.keycloak.org/)
[![GitLab](https://img.shields.io/badge/GitLab-CE-orange)](https://about.gitlab.com/)
[![Docker](https://img.shields.io/badge/Docker-Compose-blue)](https://docs.docker.com/compose/)

> ⚠️ **EDUCATIONAL PURPOSES ONLY**. Этот репозиторий содержит намеренно уязвимую конфигурацию SSO-инфраструктуры для обучения и демонстрации класса атак **MFA Bypass via Session Reuse**. **Никогда не разворачивайте его в production.** Автор не несёт ответственности за любой ущерб, причинённый использованием этих материалов.

Лабораторная среда для воспроизведения уязвимости **обхода двухфакторной аутентификации через злоупотребление доверием к существующей SSO-сессии**. Класс уязвимости соответствует [**CWE-304: Missing Critical Step in Authentication**](https://cwe.mitre.org/data/definitions/304.html) и категории **A07:2025 Authentication Failures** из [OWASP Top 10](https://owasp.org/Top10/).

Сценарий вдохновлён реальными CVE в Keycloak: **CVE-2026-97176** (ошибка в переоценке сессии при step-up) и **CVE-2026-133228** (обход MFA через эндпоинт сброса пароля).

---

## 📚 Содержание

- [Что демонстрирует лабораторная](#-что-демонстрирует-лабораторная)
- [Архитектура](#-архитектура)
- [Требования](#-требования)
- [Быстрый старт](#-быстрый-старт)
- [Воспроизведение уязвимости](#-воспроизведение-уязвимости)
- [Корневая причина](#-корневая-причина)
- [Меры защиты](#-меры-защиты)
- [Структура репозитория](#-структура-репозитория)
- [Код приложения monitoring-app](#-код-приложения-monitoring-app)
- [Troubleshooting](#-troubleshooting)
- [Ссылки](#-ссылки)
- [Дисклеймер](#-дисклеймер)

---

## 🎯 Что демонстрирует лабораторная

Два приложения используют один и тот же realm (`myrealm`) в Keycloak:

| Приложение | Требует OTP? | Роль в сценарии |
| :--- | :--- | :--- |
| **monitoring-app** | ❌ Нет | «Слабое звено»: аутентифицирует пользователя только по паролю и создаёт SSO-сессию |
| **GitLab** | ✅ Да (step-up) | «Цель»: должен требовать второй фактор, но получает доступ по уже существующей сессии |

**Сценарий атаки:**

1. Атакующий получает логин и пароль жертвы (фишинг, утечка, перебор).
2. Входит в `monitoring-app` — Keycloak создаёт SSO-сессию **без второго фактора**.
3. Не выходя из системы, открывает GitLab.
4. Keycloak, видя активную сессию, **выдаёт токен для GitLab, пропуская запрос OTP**.
5. Атакующий получает доступ к защищённому сервису без второго фактора.

Это прямая иллюстрация логической ошибки: Keycloak доверяет существующей сессии и не применяет **step-up authentication** для клиента, требующего более высокий уровень аутентификации (`acr`).

---

## 🏗 Архитектура

![Архитектура damn-vulnerable-sso-labs](architecture.png)

*Диаграмма в исходном формате: [architecture.drawio](architecture.drawio) — открыть можно в [app.diagrams.net](https://app.diagrams.net/).*

### Компоненты

| Компонент | Порт | Сеть | Роль в сценарии |
| :--- | :--- | :--- | :--- |
| **nginx** | `8443` (HTTPS) | `frontend_net` + `backend_net` | Единственная публичная точка входа в Keycloak. TLS-терминатор: расшифровывает HTTPS и проксирует HTTP в Keycloak |
| **Keycloak** | `8080` | `backend_net` | IdP. Хранит realm `myrealm`, клиентов (`gitlab`, `monitoring-app`), пользователей и SSO-сессии |
| **PostgreSQL** | `5432` | `backend_net` | Хранилище Keycloak: realm, users, sessions, credentials |
| **GitLab** | `8081` | `lab-net2` | Целевое приложение. Настроено на обязательный OTP через поток `browser-otp-required` |
| **monitoring-app** | `8082` | `lab-net2` | «Слабое звено». Flask-OIDC, использует стандартный поток `browser` **без OTP** |

### Потоки трафика

| Стрелка на диаграмме | Что означает |
| :--- | :--- |
| **Browser → nginx** (`HTTPS :8443`, синяя) | Браузер ходит в Keycloak только через TLS-терминатор |
| **Browser → GitLab** (`HTTP :8081`, красная) | Прямой HTTP-доступ к GitLab |
| **Browser → monitoring-app** (`HTTP :8082`, красная) | Прямой HTTP-доступ к monitoring-app |
| **nginx → Keycloak** (`proxy_pass :8080`, зелёная) | Внутренний HTTP-трафик после расшифровки TLS |
| **Keycloak → PostgreSQL** (`JDBC :5432`, оранжевая) | Подключение к БД |
| **GitLab → nginx** (пунктирная фиолетовая) | OIDC discovery и token-запросы. Идут через `host-gateway` → `nginx:8443` |
| **monitoring-app → nginx** (пунктирная фиолетовая) | То же самое, но для клиента `monitoring-app` |

### Ключевые детали конфигурации

- **`backend_net`** создана с `internal: true` — Keycloak и PostgreSQL **не имеют публичных портов** и доступны снаружи только через nginx. Это соответствует best practices для IdP.
- **`lab-net2`** — отдельная bridge-сеть для приложений. Она не пересекается с `backend_net`.
- **Связность между проектами** обеспечивается резолвингом `keycloak.<домен>` через `extra_hosts: host-gateway` в контейнерах GitLab и monitoring-app. Это не зависит от LAN-IP и правил firewall.
- **Оба приложения — клиенты одного realm `myrealm`.** Именно это создаёт уязвимость: Keycloak переиспользует SSO-сессию между клиентами, не проверяя, что уровень аутентификации сессии достаточен для клиента с более высокими требованиями.

---

## ✅ Требования

| Компонент | Версия | Зачем |
| :--- | :--- | :--- |
| Docker | 20.10+ | Поддержка `host-gateway` в `extra_hosts` |
| Docker Compose | v2 (плагин `docker compose`) | `name:` в compose-файле |
| `openssl` | 1.1.1+ | Генерация CA и сертификатов |
| `curl` | любой | Проверка готовности Keycloak |
| `python3` | 3.8+ | Патч `openssl.cnf` |
| RAM | **минимум 8 GB** | GitLab CE + Keycloak + Postgres + приложение |
| Диск | 20 GB свободно | GitLab съедает много места |
| Порты | 8443, 8081, 8082, 2222 | См. `deploy.sh` |

Также нужно добавить в `/etc/hosts` на **хосте и на клиентской машине** записи для доменов (см. [Шаг 1](#шаг-1-запуск-инфраструктуры)).

---

## 🚀 Быстрый старт

TL;DR — если вы уже знакомы с Keycloak и GitLab и хотите побыстрее:

```bash
# 1. Клонировать репозиторий
git clone https://github.com/<your-username>/damn-vulnerable-sso-labs.git
cd damn-vulnerable-sso-labs

# 2. Настроить параметры в deploy.sh
$EDITOR deploy.sh
#   MAIN_DOMAIN="tinoxinfra.ru"
#   MAPPING_IP="192.168.0.109"
#   USE_HOST_GATEWAY="true"

# 3. Запустить
chmod +x deploy.sh && ./deploy.sh

# 4. Добавить строки в /etc/hosts (скрипт их напечатает в конце)
# 5. Создать realm, клиентов, пользователя и OTP в Keycloak (см. Шаги 2–3)
# 6. Перезапустить приложения, чтобы подхватили секреты:
docker compose -f docker-compose-services.yml restart gitlab monitoring-app

# 7. Проверить (см. Шаг 5 и раздел «Воспроизведение уязвимости»)

## 📚 Ссылки

### Стандарты и классификации

- [OWASP Top 10:2025 — A07 Authentication Failures](https://owasp.org/Top10/)
- [CWE-304: Missing Critical Step in Authentication](https://cwe.mitre.org/data/definitions/304.html)
- [CWE-287: Improper Authentication](https://cwe.mitre.org/data/definitions/287.html)
- [CWE-613: Insufficient Session Expiration](https://cwe.mitre.org/data/definitions/613.html)
- [OWASP Authentication Cheat Sheet](https://cheatsheetseries.owasp.org/cheatsheets/Authentication_Cheat_Sheet.html)
- [OWASP Session Management Cheat Sheet](https://cheatsheetseries.owasp.org/cheatsheets/Session_Management_Cheat_Sheet.html)
- [OWASP Multifactor Authentication Cheat Sheet](https://cheatsheetseries.owasp.org/cheatsheets/Multifactor_Authentication_Cheat_Sheet.html)

### Спецификации

- [RFC 6749: The OAuth 2.0 Authorization Framework](https://datatracker.ietf.org/doc/html/rfc6749)
- [RFC 9470: OAuth 2.0 Step Up Authentication Challenge Protocol](https://datatracker.ietf.org/doc/rfc9470/)
- [OpenID Connect Core 1.0 — `acr` claim](https://openid.net/specs/openid-connect-core-1_0.html#IDToken)
- [OpenID Connect Core 1.0 — `amr` claim](https://openid.net/specs/openid-connect-core-1_0.html#IDToken)
- [OpenID Connect Session Management 1.0](https://openid.net/specs/openid-connect-session-1_0.html)

### Keycloak

- [Keycloak Documentation — Server Administration Guide](https://www.keycloak.org/docs/latest/server_admin/)
- [Keycloak — Step-up Authentication](https://www.keycloak.org/docs/latest/server_admin/#step-up-authentication)
- [Keycloak — Authentication Flows](https://www.keycloak.org/docs/latest/server_admin/#authentication-flows)
- [Keycloak — Securing Applications and Services](https://www.keycloak.org/docs/latest/securing_apps/)
- [Keycloak — Configuring a realm](https://www.keycloak.org/docs/latest/server_admin/#configuring-a-realm)

### GitLab

- [GitLab Docs — OpenID Connect OmniAuth provider](https://docs.gitlab.com/ee/administration/auth/oidc.html)
- [GitLab Docs — OmniAuth settings](https://docs.gitlab.com/ee/integration/omniauth.html)
- [GitLab Docs — Troubleshooting OmniAuth](https://docs.gitlab.com/ee/integration/omniauth.html#troubleshooting)

### CVE и публикации по теме

- [CVE-2026-97176 — Keycloak: обход step-up аутентификации](https://nvd.nist.gov/vuln/detail/CVE-2026-97176)
- [CVE-2026-133228 — Keycloak: обход MFA через эндпоинт сброса пароля](https://nvd.nist.gov/vuln/detail/CVE-2026-133228)
- [CVE-2026-133221 — Keycloak: сохранение валидности offline-токенов после сброса пароля](https://nvd.nist.gov/vuln/detail/CVE-2026-133221)
- [Keycloak Security Advisories](https://keycloak.org/security/)

### Смежные лабораторные и обучающие проекты

- [Damn Vulnerable Web Application (DVWA)](https://github.com/digininja/DVWA)
- [OWASP Web Security Testing Guide](https://owasp.org/www-project-web-security-testing-guide/)
- [PortSwigger Web Security Academy — Authentication](https://portswigger.net/web-security/authentication)
