#!/usr/bin/env bash
# ==============================================================================
# EdenaHealth / Atlas - Despliegue de producción en Linux (dominio edenahealth.ink)
#
# Arquitectura que despliega:
#   1. Java 17 + Maven 3.9.x en el host y Docker Engine + Compose plugin.
#   2. Compila packages-common y los 8 microservicios con Maven (target/*.jar).
#   3. Red externa mi_signes_networks.
#   4. ms-postgres-database  -> PostgreSQL 17 (contenedor postgres_db, athena_db)
#   5. signes-keycloak       -> Keycloak 21.1.1 (/auth, realm edenahealth-realm)
#   6. nginx-stack           -> nginx-proxy + acme-companion + Prometheus/Grafana
#                               en https://edenahealth.ink (certs + vhost propios)
#   7. Los 8 microservicios en perfil prod, sin publicar sus puertos al exterior:
#      nginx-proxy los enruta según las reglas de nginx-stack/vhost/edenahealth.ink
#      (evitando VIRTUAL_PATH en los apps para no duplicar 'location' en nginx).
#      Keycloak se expone en /auth mediante VIRTUAL_PATH del override generado.
#
# Uso:
#   sudo ./deploy-all.sh                       # producción completa (por defecto)
#   sudo ./deploy-all.sh --skip-build          # reutiliza los JAR ya compilados
#   sudo ./deploy-all.sh --infra external      # no gestiona BD/Keycloak/nginx
#   sudo ./deploy-all.sh --no-nginx            # no levanta nginx-stack
#   sudo ./deploy-all.sh --publish-ports       # publica además los puertos de los apps
#   sudo ./deploy-all.sh --with-rabbitmq       # añade RabbitMQ para integration/orders
#   sudo ./deploy-all.sh --no-keycloak-setup   # omite realm/clientes de Keycloak
#   sudo ./deploy-all.sh --help
#
# Variables de entorno admitidas (todas opcionales):
#   BACKEND_DIR, DOMAIN, PROFILE, INFRA, MAVEN_VERSION,
#   GITHUB_USERNAME, GITHUB_TOKEN,
#   PGDB_USER, PGDB_ROOT_PASSWORD, PGDB_DATABASE, PG_URL,
#   KEYCLOAK_HOST, KEYCLOAK_PUBLIC_URL, KEYCLOAK_ADMIN, KEYCLOAK_ADMIN_PASSWORD,
#   CLIENT_ID, CLIENT_SECRET, GLPI_HOST_IP, IHCE_*
# ==============================================================================

set -euo pipefail

# ------------------------------------------------------------------------------
# Configuración y CLI
# ------------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# El script puede estar en backend/, en la raiz plana (/opt/edenahealth) o
# dentro de un subrepo (p. ej. nginx-stack/deploy-all.sh en layout plano).
if [[ -f "${SCRIPT_DIR}/packages-common/pom.xml" ]]; then
  BACKEND_DIR="${BACKEND_DIR:-${SCRIPT_DIR}}"
elif [[ -f "${SCRIPT_DIR}/../packages-common/pom.xml" ]]; then
  BACKEND_DIR="${BACKEND_DIR:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
elif [[ -f "${SCRIPT_DIR}/../nginx-stack/docker-compose-prod.yml" && -f "${SCRIPT_DIR}/../client-services/.env" ]]; then
  BACKEND_DIR="${BACKEND_DIR:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
elif [[ -f "${SCRIPT_DIR}/backend/packages-common/pom.xml" ]]; then
  BACKEND_DIR="${BACKEND_DIR:-${SCRIPT_DIR}/backend}"
else
  BACKEND_DIR="${BACKEND_DIR:-${SCRIPT_DIR}}"
fi

PROFILE="${PROFILE:-prod}"
INFRA="${INFRA:-managed}"           # managed (repos del proyecto) | external
DOMAIN="${DOMAIN:-}"
MAVEN_VERSION="${MAVEN_VERSION:-3.9.9}"
KEYCLOAK_REALM="edenahealth-realm"
INSTALL_DOCKER=1
SKIP_BUILD=0
BOOTSTRAP_KEYCLOAK=1
MANAGE_NGINX=1
WITH_RABBITMQ=0
PUBLISH_APP_PORTS=0

COMPOSE_FILE="${BACKEND_DIR}/docker-compose.deploy.yml"
DEPLOY_ENV_FILE="${BACKEND_DIR}/.deploy.env"
PG_OVERRIDE_FILE="${BACKEND_DIR}/.deploy-postgres-override.yml"
KC_OVERRIDE_FILE="${BACKEND_DIR}/.deploy-keycloak-override.yml"

usage() {
  sed -n '2,37p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
}

die_opt() { echo "Opción desconocida: $1 (usa --help)" >&2; exit 2; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile)             PROFILE="${2:?}"; shift 2 ;;
    --infra)               INFRA="${2:?}"; shift 2 ;;
    --domain)              DOMAIN="${2:?}"; shift 2 ;;
    --maven-version)       MAVEN_VERSION="${2:?}"; shift 2 ;;
    --skip-build)          SKIP_BUILD=1; shift ;;
    --no-docker-install)   INSTALL_DOCKER=0; shift ;;
    --no-keycloak-setup)   BOOTSTRAP_KEYCLOAK=0; shift ;;
    --no-nginx)            MANAGE_NGINX=0; shift ;;
    --publish-ports)       PUBLISH_APP_PORTS=1; shift ;;
    --with-rabbitmq)       WITH_RABBITMQ=1; shift ;;
    -h|--help)             usage ;;
    *) die_opt "$1" ;;
  esac
done

[[ "$PROFILE" == "dev" || "$PROFILE" == "prod" ]] || { echo "--profile debe ser dev o prod" >&2; exit 2; }
[[ "$INFRA" == "managed" || "$INFRA" == "external" || "$INFRA" == "local" ]] || { echo "--infra debe ser managed o external" >&2; exit 2; }
[[ "$INFRA" == "local" ]] && INFRA="managed"
[[ "$PROFILE" == "prod" ]] || DOMAIN="${DOMAIN:-dev-edenahealth.ink}"
DOMAIN="${DOMAIN:-edenahealth.ink}"
DOMAIN="${DOMAIN#https://}"
DOMAIN="${DOMAIN%/}"

[[ -f "${BACKEND_DIR}/packages-common/pom.xml" ]] || { echo "No se encontró packages-common en ${BACKEND_DIR}" >&2; exit 1; }

if [[ "${EUID}" -ne 0 ]]; then
  echo "Este script necesita permisos root para instalar paquetes y gestionar Docker." >&2
  echo "Ejecútalo con: sudo $0 $*" >&2
  exit 1
fi

# ------------------------------------------------------------------------------
# Utilidades
# ------------------------------------------------------------------------------
RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; YELLOW='\033[1;33m'; NC='\033[0m'
log()  { echo -e "${CYAN}[deploy]${NC} $*"; }
ok()   { echo -e "${GREEN}[ok]${NC} $*"; }
warn() { echo -e "${YELLOW}[aviso]${NC} $*"; }
die()  { echo -e "${RED}[error]${NC} $*" >&2; exit 1; }

# Lee una clave de un archivo .env (ignora comentarios y CR)
env_get() {
  local file="$1" key="$2" val=""
  [[ -f "$file" ]] || return 0
  val="$(grep -E "^[[:space:]]*${key}=" "$file" | tail -n1 | cut -d= -f2- | sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s/\r$//' || true)"
  printf '%s' "$val"
}

env_set() {
  local file="$1" key="$2" val="$3"
  [[ -f "$file" ]] || return 0
  if grep -qE "^[[:space:]]*${key}=" "$file"; then
    sed -i "s|^[[:space:]]*${key}=.*|${key}=${val}|" "$file"
  else
    printf '%s=%s\n' "$key" "$val" >> "$file"
  fi
}

normalize_env_file() {
  [[ -f "$1" ]] || return 0
  sed -i 's/\r$//' "$1"
}

install_curl() {
  command -v curl >/dev/null 2>&1 && return 0
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update -y && apt-get install -y --no-install-recommends curl
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y curl
  elif command -v yum >/dev/null 2>&1; then
    yum install -y curl
  else
    die "curl no está disponible y no se detectó un gestor de paquetes compatible"
  fi
}

# ------------------------------------------------------------------------------
# 1. Java 17
# ------------------------------------------------------------------------------
install_java17() {
  if command -v java >/dev/null 2>&1 && java -version 2>&1 | grep -Eq 'version "17\.'; then
    ok "Java 17 ya está instalado: $(java -version 2>&1 | head -n1)"
  else
    log "Instalando Java 17..."
    if command -v apt-get >/dev/null 2>&1; then
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -y
      apt-get install -y --no-install-recommends openjdk-17-jdk-headless \
        || apt-get install -y --no-install-recommends openjdk-17-jdk
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y java-17-openjdk-devel || dnf install -y java-17-amazon-corretto-devel
    elif command -v yum >/dev/null 2>&1; then
      yum install -y java-17-openjdk-devel || yum install -y java-17-amazon-corretto-devel
    else
      die "No se detectó un gestor de paquetes compatible (apt/dnf/yum)"
    fi
  fi

  command -v javac >/dev/null 2>&1 || die "javac no está disponible después de la instalación"
  if ! java -version 2>&1 | grep -Eq 'version "17\.'; then
    local jdk17
    jdk17="$(find /usr/lib/jvm -maxdepth 1 -type d \( -name 'java-17-*' -o -name 'java-1.17.0-*' \) 2>/dev/null | sort -r | head -n1 || true)"
    [[ -n "$jdk17" ]] || die "Java 17 no quedó como versión activa"
    export JAVA_HOME="$jdk17"
    export PATH="${jdk17}/bin:${PATH}"
  else
    local javac_real
    javac_real="$(readlink -f "$(command -v javac)")"
    export JAVA_HOME="${JAVA_HOME:-$(dirname "$(dirname "$javac_real")")}"
  fi
  echo "export JAVA_HOME=${JAVA_HOME}" > /etc/profile.d/edenahealth-java.sh
  ok "JAVA_HOME=${JAVA_HOME}  ($(java -version 2>&1 | head -n1))"
}

# ------------------------------------------------------------------------------
# 2. Maven 3.9.x
# ------------------------------------------------------------------------------
install_maven() {
  if command -v mvn >/dev/null 2>&1 && mvn -version 2>/dev/null | grep -Eq 'Apache Maven 3\.(8|9)\.'; then
    ok "Maven ya está instalado: $(mvn -version 2>/dev/null | head -n1)"
    return 0
  fi

  log "Instalando Apache Maven ${MAVEN_VERSION}..."
  install_curl
  command -v tar >/dev/null 2>&1 || die "tar no está disponible"

  local tarball="apache-maven-${MAVEN_VERSION}-bin.tar.gz"
  local dest="/opt/apache-maven-${MAVEN_VERSION}"
  local url="https://repo.maven.apache.org/maven2/org/apache/maven/apache-maven/${MAVEN_VERSION}/${tarball}"
  local tmp="/tmp/${tarball}"

  curl -fsSL "$url" -o "$tmp" \
    || curl -fsSL "https://archive.apache.org/dist/maven/maven-3/${MAVEN_VERSION}/binaries/${tarball}" -o "$tmp" \
    || die "No se pudo descargar Maven ${MAVEN_VERSION}"

  rm -rf "$dest"
  mkdir -p /opt
  tar -xzf "$tmp" -C /opt
  rm -f "$tmp"
  ln -sf "${dest}/bin/mvn" /usr/local/bin/mvn
  export M2_HOME="$dest"
  export PATH="${dest}/bin:${PATH}"
  cat > /etc/profile.d/edenahealth-maven.sh <<EOF
export M2_HOME=${dest}
export PATH=\${M2_HOME}/bin:\${PATH}
EOF
  ok "Maven instalado: $(mvn -version | head -n1)"
}

# ------------------------------------------------------------------------------
# 3. Docker + Compose plugin
# ------------------------------------------------------------------------------
install_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    [[ "$INSTALL_DOCKER" -eq 1 ]] || die "Docker no está instalado"
    log "Instalando Docker Engine..."
    install_curl
    curl -fsSL https://get.docker.com | sh || die "Falló la instalación de Docker"
  fi

  if command -v systemctl >/dev/null 2>&1; then
    systemctl enable --now docker >/dev/null 2>&1 || true
  elif command -v service >/dev/null 2>&1; then
    service docker start >/dev/null 2>&1 || true
  fi
  docker info >/dev/null 2>&1 || die "El daemon de Docker no está respondiendo"

  if ! docker compose version >/dev/null 2>&1; then
    log "Instalando Docker Compose plugin..."
    local arch
    arch="$(uname -m)"
    [[ "$arch" == "aarch64" ]] || arch="x86_64"
    mkdir -p /usr/local/lib/docker/cli-plugins
    curl -fsSL "https://github.com/docker/compose/releases/download/v2.30.3/docker-compose-linux-${arch}" \
      -o /usr/local/lib/docker/cli-plugins/docker-compose \
      || die "No se pudo instalar Docker Compose plugin"
    chmod +x /usr/local/lib/docker/cli-plugins/docker-compose
  fi
  ok "Docker $(docker version --format '{{.Server.Version}}') + $(docker compose version --short)"
}

# ------------------------------------------------------------------------------
# 4. Maven settings.xml para GitHub Packages
# ------------------------------------------------------------------------------
configure_maven_settings() {
  local gh_user="${GITHUB_USERNAME:-}"
  local gh_token="${GITHUB_TOKEN:-}"

  if [[ -z "$gh_token" ]]; then
    gh_token="$(env_get "${BACKEND_DIR}/client-services/.env" GITHUB_TOKEN)"
  fi
  if [[ -z "$gh_user" ]]; then
    gh_user="$(env_get "${BACKEND_DIR}/client-services/.env" GITHUB_USERNAME)"
  fi
  [[ -n "$gh_user" ]] || gh_user="split-admin"

  mkdir -p "${HOME}/.m2"
  if [[ -n "$gh_token" ]]; then
    cat > "${HOME}/.m2/settings.xml" <<EOF
<settings xmlns="http://maven.apache.org/SETTINGS/1.0.0"
          xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
          xsi:schemaLocation="http://maven.apache.org/SETTINGS/1.0.0
                              http://maven.apache.org/xsd/settings-1.0.0.xsd">
  <servers>
    <server>
      <id>github</id>
      <username>${gh_user}</username>
      <password>${gh_token}</password>
    </server>
  </servers>
</settings>
EOF
    chmod 600 "${HOME}/.m2/settings.xml"
    ok "~/.m2/settings.xml configurado para GitHub Packages (usuario ${gh_user})"
  else
    warn "Sin GITHUB_TOKEN: packages-common se compila en local para resolver atl-packages-common"
  fi
}

# ------------------------------------------------------------------------------
# 5. Preparar .env (perfil + normalización CRLF)
# ------------------------------------------------------------------------------
SERVICE_DIRS=(
  "client-services"
  "company-service"
  "integration-service"
  "login-services"
  "ms-facturacion-dian"
  "orders-services"
  "parameters-services"
  "products-services"
)

prepare_env_files() {
  log "Preparando archivos .env (perfil: ${PROFILE})..."
  local backup_dir="${BACKEND_DIR}/.env-backups/$(date +%Y%m%d-%H%M%S)"
  local d
  for d in "${SERVICE_DIRS[@]}"; do
    [[ -f "${BACKEND_DIR}/${d}/.env" ]] || die "Falta ${BACKEND_DIR}/${d}/.env"
    if [[ "$PROFILE" == "prod" && -f "${BACKEND_DIR}/${d}/.env-prod" ]]; then
      mkdir -p "$backup_dir"
      cp -a "${BACKEND_DIR}/${d}/.env" "${backup_dir}/${d}.env"
      cp -a "${BACKEND_DIR}/${d}/.env-prod" "${BACKEND_DIR}/${d}/.env"
    fi
    normalize_env_file "${BACKEND_DIR}/${d}/.env"
    [[ -f "${BACKEND_DIR}/${d}/.env-prod" ]] && normalize_env_file "${BACKEND_DIR}/${d}/.env-prod"
  done
  normalize_env_file "${BACKEND_DIR}/signes-keycloak/secrets.env"
  if [[ "$PROFILE" == "prod" ]]; then
    ok "Aplicados .env-prod (backups en ${backup_dir})"
  else
    ok "Conservados .env de desarrollo"
  fi
}

# ------------------------------------------------------------------------------
# 6. Compilación Maven
# ------------------------------------------------------------------------------
MAVEN_FLAGS=(-B -ntp -Djava.version=17 -Dmaven.compiler.release=17 -DskipTests)

mvn_build() {
  local dir="$1"
  shift
  log "Compilando ${dir}..."
  ( cd "${BACKEND_DIR}/${dir}" && mvn "${MAVEN_FLAGS[@]}" "$@" ) \
    || die "Falló la compilación de ${dir}"
  ok "${dir} compilado"
}

build_all() {
  [[ "$SKIP_BUILD" -eq 1 ]] && { warn "Compilación omitida (--skip-build)"; return 0; }

  # Primero la librería común: resuelve atl-packages-common sin GitHub Packages
  mvn_build "packages-common" clean install

  local d jar
  for d in "${SERVICE_DIRS[@]}"; do
    mvn_build "$d" clean package
    jar="$(find "${BACKEND_DIR}/${d}/target" -maxdepth 1 -name '*.jar' ! -name '*.original' | head -n1 || true)"
    [[ -n "$jar" ]] || die "No se generó JAR en ${d}/target"
  done
  ok "Todos los módulos compilados correctamente"
}

# ------------------------------------------------------------------------------
# 7. Generar configuración de despliegue
# ------------------------------------------------------------------------------
json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

declare -A HOST_PORTS=(
  [client-services]=8081
  [company-service]=9095
  [integration-service]=9999
  [login-services]=9898
  [ms-facturacion-dian]=8199
  [orders-services]=8087
  [parameters-services]=10020
  [products-services]=8084
)

declare -A CONTAINER_NAMES=(
  [client-services]=ms-client-services
  [company-service]=company-services
  [integration-service]=integration-service
  [login-services]=login-services
  [ms-facturacion-dian]=facturacion-services
  [orders-services]=orders-services
  [parameters-services]=parametros-services
  [products-services]=product-services
)

generate_deployment_files() {
  log "Generando configuración de despliegue (dominio ${DOMAIN})..."

  local ref_env="${BACKEND_DIR}/client-services/.env"
  local pg_user="${PGDB_USER:-$(env_get "$ref_env" PGDB_USER)}"
  local pg_pass="${PGDB_ROOT_PASSWORD:-$(env_get "$ref_env" PGDB_ROOT_PASSWORD)}"
  local pg_db="${PGDB_DATABASE:-$(env_get "$ref_env" PGDB_DATABASE)}"
  [[ -n "$pg_user" ]] || pg_user="postgres"
  [[ -n "$pg_db" ]]   || pg_db="athena_db"
  [[ -n "$pg_pass" ]] || die "No se encontró PGDB_ROOT_PASSWORD"

  local pg_host="postgres_db"
  local pg_url="jdbc:postgresql://${pg_host}:5432/${pg_db}"
  if [[ "$INFRA" == "external" ]]; then
    pg_url="${PG_URL:-$(env_get "$ref_env" PG_URL)}"
    [[ -n "$pg_url" ]] || die "En --infra external define PG_URL"
  else
    [[ -f "${BACKEND_DIR}/ms-postgres-database/docker-compose.yml" ]] \
      || die "Falta ms-postgres-database/docker-compose.yml (usa --infra external si la BD es externa)"
    pg_url="${PG_URL:-$pg_url}"
  fi

  # Keycloak: URL interna para llamadas backend->Keycloak, URL pública para issuer/JWT
  local kc_public="${KEYCLOAK_PUBLIC_URL:-https://${DOMAIN}/auth}"
  kc_public="${kc_public%/}"
  local issuer="${kc_public}/realms/${KEYCLOAK_REALM}"
  local jwk="${issuer}/protocol/openid-connect/certs"

  local kc_internal=""
  if [[ "$INFRA" == "external" ]]; then
    kc_internal="${KEYCLOAK_HOST:-$(env_get "$ref_env" KEYCLOAK_HOST)}"
  else
    [[ -f "${BACKEND_DIR}/signes-keycloak/docker-compose.yml" ]] \
      || die "Falta signes-keycloak/docker-compose.yml"
    kc_internal="${KEYCLOAK_HOST:-http://keycloak:8080/auth}"
  fi
  kc_internal="${kc_internal%/}"
  # El token emitido por /api/auth/signin debe traer el issuer PUBLICo (https),
  # porque ese mismo token se usa luego Bearer contra los microservicios.
  # Llamar al endpoint interno http://keycloak:8080 con KC_HOSTNAME_STRICT_HTTPS=false
  # hace que Keycloak emita iss=http://... y Spring rechace el JWT.
  local kc_token="${kc_public}/realms/${KEYCLOAK_REALM}/protocol/openid-connect/token"
  [[ -n "$kc_internal" ]] || die "No se pudo determinar KEYCLOAK_HOST"

  local client_id="${CLIENT_ID:-$(env_get "$ref_env" CLIENT_ID)}"
  # En .env-prod, client-services tiene un CLIENT_SECRET distinto al del resto
  local client_secret="${CLIENT_SECRET:-$(env_get "${BACKEND_DIR}/company-service/.env" CLIENT_SECRET)}"
  [[ -n "$client_id" ]]     || client_id="edenahealth-client-api"
  [[ -n "$client_secret" ]] || client_secret=""

  local secrets="${BACKEND_DIR}/signes-keycloak/secrets.env"
  local kc_admin="${KEYCLOAK_ADMIN:-$(env_get "$secrets" KEYCLOAK_ADMIN)}"
  local kc_admin_pass="${KEYCLOAK_ADMIN_PASSWORD:-$(env_get "$secrets" KEYCLOAK_ADMIN_PASSWORD)}"
  [[ -n "$kc_admin" ]]      || kc_admin="admin"
  [[ -n "$kc_admin_pass" ]] || kc_admin_pass="Asd.123+-"

  local glpi_host="${GLPI_HOST_IP:-127.0.0.1}"
  local rabbit_host="${SPRING_RABBITMQ_HOST:-rabbitmq}"
  if [[ "$INFRA" == "external" ]]; then
    rabbit_host="${SPRING_RABBITMQ_HOST:-$(env_get "${BACKEND_DIR}/integration-service/.env" SPRING_RABBITMQ_HOST)}"
    [[ -n "$rabbit_host" ]] || rabbit_host="rabbitmq"
  fi

  cat > "${DEPLOY_ENV_FILE}" <<EOF
# Generado por deploy-all.sh - no editar a mano
DOMAIN=${DOMAIN}
SPRING_PROFILES_ACTIVE=${PROFILE}
PGDB_USER=${pg_user}
PGDB_ROOT_PASSWORD=${pg_pass}
PGDB_DATABASE=${pg_db}
PG_HOST=${pg_host}
PG_URL=${pg_url}
KEYCLOAK_HOST=${kc_internal}
KEYCLOAK_URL=${kc_token}
KEYCLOAK_PUBLIC_URL=${kc_public}
USER_URI=${issuer}
SET_URI=${jwk}
CLIENT_ID=${client_id}
CLIENT_SECRET=nY04H1DeqTLpEPK3c7nbf2vZ8bMeE6Zm
KEYCLOAK_ADMIN=${kc_admin}
KEYCLOAK_ADMIN_PASSWORD=${kc_admin_pass}
GLPI_HOST_IP=${glpi_host}
IHCE_BASE_URL=${IHCE_BASE_URL:-}
IHCE_TOKEN_URL=${IHCE_TOKEN_URL:-}
IHCE_CLIENT_ID=${IHCE_CLIENT_ID:-}
IHCE_CLIENT_SECRET=${IHCE_CLIENT_SECRET:-}
IHCE_API_KEY=${IHCE_API_KEY:-}
IHCE_SUBSCRIPTION_KEY=${IHCE_SUBSCRIPTION_KEY:-}
IHCE_TLS_TRUSTSTORE=${IHCE_TLS_TRUSTSTORE:-}
EOF
  chmod 600 "${DEPLOY_ENV_FILE}"

  # Propiedades comunes: BD del repo postgres_db, Keycloak interno para llamadas
  # y emulator de JWT con el issuer público de https://edenahealth.ink/auth.
  local common_props="\"spring.datasource.url\":\"$(json_escape "$pg_url")\",\"spring.datasource.username\":\"$(json_escape "$pg_user")\",\"spring.datasource.password\":\"$(json_escape "$pg_pass")\",\"spring.datasource.type\":\"com.zaxxer.hikari.HikariDataSource\",\"spring.jpa.properties.hibernate.dialect\":\"org.hibernate.dialect.PostgreSQLDialect\",\"atlas.keycloak.host\":\"$(json_escape "$kc_internal")\",\"atlas.keycloak.url\":\"$(json_escape "$kc_token")\",\"atlas.keycloak.client_id\":\"$(json_escape "$client_id")\",\"atlas.keycloak.secret\":\"$(json_escape "$client_secret")\",\"spring.security.oauth2.resourceserver.jwt.issuer-uri\":\"$(json_escape "$issuer")\",\"spring.security.oauth2.resourceserver.jwt.jwk-set-uri\":\"$(json_escape "$jwk")\""

  # Override del repo ms-postgres-database: conecta postgres_db a la red compartida
  # (el compose original declara la red pero no asocia el servicio a ella).
  cat > "${PG_OVERRIDE_FILE}" <<EOF_PG
# Generado por deploy-all.sh
services:
  postgres:
    environment:
      POSTGRES_USER: \${PGDB_USER}
      POSTGRES_PASSWORD: \${PGDB_ROOT_PASSWORD}
      POSTGRES_DB: \${PGDB_DATABASE}
    networks:
      - mi_signes_networks
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U \${PGDB_USER} -d \${PGDB_DATABASE}"]
      interval: 5s
      timeout: 5s
      retries: 30
networks:
  mi_signes_networks:
    name: mi_signes_networks
    external: true
EOF_PG

  # Override del repo signes-keycloak para producción en el dominio configurado
  cat > "${KC_OVERRIDE_FILE}" <<EOF_KC
# Generado por deploy-all.sh
services:
  keycloak:
    environment:
      VIRTUAL_HOST: \${DOMAIN}
      VIRTUAL_PATH: /auth
      VIRTUAL_PORT: 8080
      KEYCLOAK_ADMIN: \${KEYCLOAK_ADMIN}
      KEYCLOAK_ADMIN_PASSWORD: \${KEYCLOAK_ADMIN_PASSWORD}
      KC_HOSTNAME: \${DOMAIN}
      KC_HOSTNAME_STRICT: "false"
      KC_HOSTNAME_STRICT_HTTPS: "true"
      KC_PROXY: edge
      KC_HTTP_ENABLED: "true"
      KC_HTTP_RELATIVE_PATH: /auth
    networks:
      - mi_signes_networks
EOF_KC

  # Servicios de aplicación
  local apps_block="" d name port extra_env extra_json extra_command var_key kc_real kc_master kc_cli kc_console kc_pwd
  for d in "${SERVICE_DIRS[@]}"; do
    name="${CONTAINER_NAMES[$d]}"
    port="${HOST_PORTS[$d]}"
    extra_env=""
    extra_json=",\"server.port\":\"${port}\""
    extra_command=""

    case "$d" in
      integration-service)
        extra_env="      SPRING_RABBITMQ_HOST: ${rabbit_host}
      IHCE_BASE_URL: \${IHCE_BASE_URL:-}
      IHCE_TOKEN_URL: \${IHCE_TOKEN_URL:-}
      IHCE_CLIENT_ID: \${IHCE_CLIENT_ID:-}
      IHCE_CLIENT_SECRET: \${IHCE_CLIENT_SECRET:-}
      IHCE_API_KEY: \${IHCE_API_KEY:-}
      IHCE_SUBSCRIPTION_KEY: \${IHCE_SUBSCRIPTION_KEY:-}
      IHCE_TLS_TRUSTSTORE: \${IHCE_TLS_TRUSTSTORE:-}
"
        extra_json+=",\"spring.rabbitmq.host\":\"${rabbit_host}\""
        ;;
      company-service)
        # El Dockerfile fija -Dspring.profiles.active=dev; un argumento de línea
        # de comandos tiene mayor precedencia y permite respetar --profile.
        extra_command="    command: [\"--spring.profiles.active=\${SPRING_PROFILES_ACTIVE}\"]
"
        extra_json+=",\"atlas.persona.api\":\"http://ms-client-services:8081/empleados/crear\",\"atlas.integraciones.endpont\":\"http://integration-service:9999/api/alfresco\""
        ;;
      orders-services)
        extra_json+=",\"spring.gdoc.endpoint\":\"http://integration-service:9999/api/alfresco\""
        ;;
      client-services)
        kc_real="$(env_get "${BACKEND_DIR}/${d}/.env" KEYCLOAK_REAL_NAME)"
        kc_master="$(env_get "${BACKEND_DIR}/${d}/.env" KEYCLOAK_REAL_MASTER)"
        kc_cli="$(env_get "${BACKEND_DIR}/${d}/.env" KEYCLOAK_ADMIN_CLI)"
        kc_console="$(env_get "${BACKEND_DIR}/${d}/.env" KEYCLOAK_ADMIN_CONSOLE)"
        kc_pwd="$(env_get "${BACKEND_DIR}/${d}/.env" KEYCLOAK_PASSW_CONSOLE)"
        extra_json+=",\"atlas.keycloak.real_name\":\"$(json_escape "$kc_real")\",\"atlas.keycloak.real_master\":\"$(json_escape "$kc_master")\",\"atlas.keycloak.admin_cli\":\"$(json_escape "$kc_cli")\",\"atlas.keycloak.user_console\":\"$(json_escape "$kc_console")\",\"atlas.keycloak.pwd_console\":\"$(json_escape "$kc_pwd")\""
        ;;
    esac

    local ports_block=""
    if [[ "$PUBLISH_APP_PORTS" -eq 1 ]]; then
      ports_block="    ports:
      - \"${port}:${port}\"
"
    fi

    apps_block+="  ${d}:
    build:
      context: ./${d}
      dockerfile: Dockerfile
    container_name: \"${name}\"
    restart: unless-stopped
${extra_command}    env_file:
      - ./${d}/.env
    environment:
      SPRING_PROFILES_ACTIVE: \${SPRING_PROFILES_ACTIVE}
      KEYCLOAK_HOST: \${KEYCLOAK_HOST}
      KEYCLOAK_URL: \${KEYCLOAK_URL}
      USER_URI: \${USER_URI}
      SET_URI: \${SET_URI}
      CLIENT_ID: \${CLIENT_ID}
      CLIENT_SECRET: \${CLIENT_SECRET}
      VIRTUAL_HOST: \${DOMAIN}
      SPRING_APPLICATION_JSON: '{${common_props}${extra_json}}'
${extra_env}${ports_block}    extra_hosts:
      - \"glpi:\${GLPI_HOST_IP}\"
    networks:
      - mi_signes_networks

"
  done

  local rabbit_block="" volumes_block=""
  if [[ "$WITH_RABBITMQ" -eq 1 && "$INFRA" == "managed" ]]; then
    rabbit_block="  rabbitmq:
    image: rabbitmq:3.12-management-alpine
    container_name: rabbitmq
    restart: unless-stopped
    environment:
      RABBITMQ_DEFAULT_USER: guest
      RABBITMQ_DEFAULT_PASS: guest
    volumes:
      - rabbitmq-data:/var/lib/rabbitmq
    networks:
      - mi_signes_networks

"
    volumes_block="volumes:
  rabbitmq-data:

"
  fi

  cat > "${COMPOSE_FILE}" <<EOF_COMPOSE
# Generado automáticamente por deploy-all.sh
# Levantar: docker compose --env-file .deploy.env -f docker-compose.deploy.yml up -d --build
services:
${rabbit_block}${apps_block}${volumes_block}networks:
  mi_signes_networks:
    name: mi_signes_networks
    external: true
EOF_COMPOSE

  ok "Generados ${COMPOSE_FILE}, .deploy.env y overrides de postgres/keycloak"
}

# ------------------------------------------------------------------------------
# 8. Arrancar la pila (en orden: red -> BD -> Keycloak -> nginx -> apps)
# ------------------------------------------------------------------------------
start_managed_postgres() {
  [[ "$INFRA" == "managed" ]] || return 0
  log "Levantando PostgreSQL desde ms-postgres-database (postgres_db)..."
  docker compose --env-file "${DEPLOY_ENV_FILE}" \
    -f "${BACKEND_DIR}/ms-postgres-database/docker-compose.yml" \
    -f "${PG_OVERRIDE_FILE}" up -d --remove-orphans

  local i ready=0
  local user db
  user="$(env_get "${DEPLOY_ENV_FILE}" PGDB_USER)"
  db="$(env_get "${DEPLOY_ENV_FILE}" PGDB_DATABASE)"
  for i in $(seq 1 60); do
    if docker exec postgres_db pg_isready -U "$user" -d "$db" >/dev/null 2>&1; then
      ready=1; break
    fi
    sleep 2
  done
  [[ "$ready" -eq 1 ]] || die "PostgreSQL (postgres_db) no respondió a tiempo"
  ok "PostgreSQL listo en postgres_db:5432/${db}"
}

start_managed_keycloak() {
  [[ "$INFRA" == "managed" ]] || return 0
  log "Levantando Keycloak para https://${DOMAIN}/auth..."
  docker compose --env-file "${DEPLOY_ENV_FILE}" \
    -f "${BACKEND_DIR}/signes-keycloak/docker-compose.yml" \
    -f "${KC_OVERRIDE_FILE}" up -d --force-recreate --remove-orphans
  ok "Keycloak iniciado (contenedor keycloak)"
}

start_nginx_stack() {
  [[ "$MANAGE_NGINX" -eq 1 ]] || { warn "nginx-stack omitido (--no-nginx)"; return 0; }
  [[ "$INFRA" == "managed" ]] || { warn "Infra externa: nginx-stack omitido"; return 0; }

  local stack="${BACKEND_DIR}/nginx-stack"
  [[ -f "${stack}/docker-compose-prod.yml" ]] || die "Falta nginx-stack/docker-compose-prod.yml"
  [[ -f "${stack}/vhost/${DOMAIN}" ]] || die "Falta nginx-stack/vhost/${DOMAIN} (reglas de enrutamiento de la API)"
  [[ -f "${stack}/certs/${DOMAIN}.crt" ]] || warn "No se encontró certs/${DOMAIN}.crt (nginx-proxy usará el certificado por defecto)"
  mkdir -p "${stack}/html"

  local compose="${stack}/docker-compose.yml"
  [[ "$PROFILE" == "prod" ]] && compose="${stack}/docker-compose-prod.yml"
  log "Levantando nginx-stack (${compose##*/})..."
  docker compose -f "$compose" up -d --remove-orphans
  ok "nginx-proxy/publicado en 80/443 para ${DOMAIN}"
}

start_apps() {
  log "Construyendo imágenes y arrancando los 8 microservicios..."
  docker compose --env-file "${DEPLOY_ENV_FILE}" -f "${COMPOSE_FILE}" up -d --build --remove-orphans
  ok "Microservicios arrancados"
}

start_stack() {
  log "Creando red mi_signes_networks si no existe..."
  docker network inspect mi_signes_networks >/dev/null 2>&1 || docker network create mi_signes_networks >/dev/null

  start_managed_postgres
  start_managed_keycloak
  start_nginx_stack
  start_apps
}

# ------------------------------------------------------------------------------
# 9. Bootstrap idempotente de Keycloak
# ------------------------------------------------------------------------------
bootstrap_keycloak() {
  [[ "$BOOTSTRAP_KEYCLOAK" -eq 1 ]] || { warn "Bootstrap de Keycloak omitido"; return 0; }
  [[ "$INFRA" == "managed" ]] || { warn "Infra externa: se omite la creación del realm"; return 0; }

  # kcadm.sh corre DENTRO del contenedor, sin depender de puertos publicados
  local admin_url="http://localhost:8080/auth"
  local kcadm=(docker exec keycloak /opt/keycloak/bin/kcadm.sh)
  local admin_user admin_pass secret
  admin_user="$(env_get "${DEPLOY_ENV_FILE}" KEYCLOAK_ADMIN)"
  admin_pass="$(env_get "${DEPLOY_ENV_FILE}" KEYCLOAK_ADMIN_PASSWORD)"
  secret="$(env_get "${DEPLOY_ENV_FILE}" CLIENT_SECRET)"
  local base_url="https://${DOMAIN}"

  log "Esperando a Keycloak y autenticando como '${admin_user}'..."
  local i ready=0
  for i in $(seq 1 60); do
    if "${kcadm[@]}" config credentials --server "$admin_url" --realm master \
        --user "$admin_user" --password "$admin_pass" >/dev/null 2>&1; then
      ready=1; break
    fi
    sleep 3
  done
  [[ "$ready" -eq 1 ]] || die "No se pudo autenticar contra Keycloak en ${admin_url}"

  if ! "${kcadm[@]}" get "realms/${KEYCLOAK_REALM}" >/dev/null 2>&1; then
    log "Creando realm ${KEYCLOAK_REALM}..."
    "${kcadm[@]}" create realms -s "realm=${KEYCLOAK_REALM}" -s enabled=true >/dev/null
  fi

  local api_client
  api_client="$("${kcadm[@]}" get clients -r "${KEYCLOAK_REALM}" -q clientId=edenahealth-client-api \
    --fields id --format csv --noquotes 2>/dev/null | tr -d '\r' | head -n1 || true)"
  if [[ -z "$api_client" ]]; then
    log "Creando cliente confidencial edenahealth-client-api..."
    "${kcadm[@]}" create clients -r "${KEYCLOAK_REALM}" \
      -s clientId=edenahealth-client-api \
      -s enabled=true \
      -s publicClient=false \
      -s "secret=${secret}" \
      -s standardFlowEnabled=true \
      -s directAccessGrantsEnabled=true \
      -s serviceAccountsEnabled=true >/dev/null
    api_client="$("${kcadm[@]}" get clients -r "${KEYCLOAK_REALM}" -q clientId=edenahealth-client-api \
      --fields id --format csv --noquotes | tr -d '\r' | head -n1)"
  fi

  local public_client
  public_client="$("${kcadm[@]}" get clients -r "${KEYCLOAK_REALM}" -q clientId=edenahealth-client-public \
    --fields id --format csv --noquotes 2>/dev/null | tr -d '\r' | head -n1 || true)"
  if [[ -z "$public_client" ]]; then
    log "Creando cliente público edenahealth-client-public (${base_url})..."
    "${kcadm[@]}" create clients -r "${KEYCLOAK_REALM}" \
      -s clientId=edenahealth-client-public \
      -s enabled=true \
      -s publicClient=true \
      -s "rootUrl=${base_url}" \
      -s "baseUrl=${base_url}" \
      -s "redirectUris=[\"${base_url}/*\",\"http://localhost:8080\"]" \
      -s 'webOrigins=["+"]' \
      -s standardFlowEnabled=true \
      -s directAccessGrantsEnabled=true \
      -s "attributes.\"post.logout.redirect.uris\"=${base_url}/*" >/dev/null
    public_client="$("${kcadm[@]}" get clients -r "${KEYCLOAK_REALM}" -q clientId=edenahealth-client-public \
      --fields id --format csv --noquotes | tr -d '\r' | head -n1)"
  fi

  local mappers
  mappers="$("${kcadm[@]}" get "clients/${public_client}/protocol-mappers/models" -r "${KEYCLOAK_REALM}" 2>/dev/null || true)"
  if ! grep -q 'edenahealth-client-api' <<<"$mappers"; then
    "${kcadm[@]}" create "clients/${public_client}/protocol-mappers/models" -r "${KEYCLOAK_REALM}" \
      -s name=audience-edenahealth-client-api \
      -s protocol=openid-connect \
      -s protocolMapper=oidc-audience-mapper \
      -s 'config."included.client.audience"=edenahealth-client-api' \
      -s 'config."access.token.claim"=true' \
      -s 'config."id.token.claim"=false' >/dev/null
  fi

  # Workaround del bug del Admin Console de Keycloak 21.1.1 (#19883):
  # LogoutPanel.tsx llama .startsWith() sobre post.logout.redirect.uris cuando
  # el atributo está undefined y eso bloquea el botón Save de todos los clientes.
  # Asegurar que TODOS los clientes (incluido admin-cli en master) tengan el
  # atributo definido, conservando el resto de sus atributos.
  local realm cid attrs
  for realm in "${KEYCLOAK_REALM}" master; do
    while IFS= read -r cid; do
      [[ -n "$cid" ]] || continue
      attrs="$("${kcadm[@]}" get "clients/${cid}" -r "$realm" --fields attributes --format json 2>/dev/null || true)"
      if ! grep -q '"post\.logout\.redirect\.uris"' <<<"$attrs"; then
        if command -v jq >/dev/null 2>&1 && [[ -n "$attrs" ]]; then
          attrs="$(jq -c '. + {"post.logout.redirect.uris": "+"}' <<<"$attrs")"
        else
          attrs='{"post.logout.redirect.uris":"+"}'
        fi
        "${kcadm[@]}" update "clients/${cid}" -r "$realm" \
          -s "attributes=${attrs}" >/dev/null 2>&1 || true
      fi
    done < <("${kcadm[@]}" get clients -r "$realm" --fields id --format csv --noquotes 2>/dev/null | tr -d '\r')
  done

  # Alinear CLIENT_SECRET con el valor real del cliente en Keycloak (el repo trae
  # secretos contradictorios entre client-services y el resto de módulos).
  local kc_secret
  kc_secret="$("${kcadm[@]}" get "clients/${api_client}/client-secret" -r "${KEYCLOAK_REALM}" \
    | sed -n 's/.*"value"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)"
  if [[ -n "$kc_secret" && "$kc_secret" != "$secret" ]]; then
    log "Sincronizando CLIENT_SECRET de Keycloak en los .env..."
    env_set "${DEPLOY_ENV_FILE}" CLIENT_SECRET "$kc_secret"
    local d
    for d in "${SERVICE_DIRS[@]}"; do
      env_set "${BACKEND_DIR}/${d}/.env" CLIENT_SECRET "$kc_secret"
      [[ -f "${BACKEND_DIR}/${d}/.env-prod" ]] && env_set "${BACKEND_DIR}/${d}/.env-prod" CLIENT_SECRET "$kc_secret"
    done
    start_apps
  fi
  ok "Keycloak listo: realm ${KEYCLOAK_REALM}, clientes api/public y audience mapper"
}

# ------------------------------------------------------------------------------
# 10. Resumen final
# ------------------------------------------------------------------------------
show_summary() {
  echo ""
  ok "Despliegue finalizado (perfil=${PROFILE}, infra=${INFRA}, dominio=${DOMAIN})"
  echo -e "${CYAN}Contenedores:${NC}"
  docker compose --env-file "${DEPLOY_ENV_FILE}" -f "${COMPOSE_FILE}" ps --format 'table {{.Name}}\t{{.Status}}'
  echo ""
  echo -e "${CYAN}URLs de producción:${NC}"
  echo "  Frontend / API:     https://${DOMAIN}/"
  echo "  Keycloak Admin:     https://${DOMAIN}/auth/admin/"
  echo "  Grafana:            https://${DOMAIN}/grafana/"
  echo "  Prometheus:         https://${DOMAIN}/prometheus/"
  echo ""
  echo -e "${CYAN}Comandos útiles:${NC}"
  echo "  Logs de los apps:   docker compose --env-file ${DEPLOY_ENV_FILE} -f ${COMPOSE_FILE} logs -f"
  echo "  Logs de nginx:      docker logs -f nginx-proxy"
  echo "  Logs de PostgreSQL: docker logs -f postgres_db"
  echo "  Logs de Keycloak:   docker logs -f keycloak"
  echo "  Reiniciar los apps: sudo $0 --skip-build"
  echo "  Detener los apps:   docker compose --env-file ${DEPLOY_ENV_FILE} -f ${COMPOSE_FILE} down"
  echo ""
  warn "PostgreSQL usa el volumen postgres_data de ms-postgres-database: no lo borres."
  warn "Keycloak usa start-dev (heredado del repo): para un entorno exigente, endurecer su compose y el admin password."
}

# ------------------------------------------------------------------------------
# Flujo principal
# ------------------------------------------------------------------------------
main() {
  echo -e "${CYAN}=== EdenaHealth Backend Deploy (producción) ===${NC}"
  log "Backend: ${BACKEND_DIR} | perfil: ${PROFILE} | infra: ${INFRA} | dominio: ${DOMAIN}"
  install_java17
  install_maven
  configure_maven_settings
  install_docker
  prepare_env_files
  build_all
  generate_deployment_files
  start_stack
  bootstrap_keycloak
  show_summary
}

main "$@"
