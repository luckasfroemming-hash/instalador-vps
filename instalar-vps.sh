#!/usr/bin/env bash
# Instalador unico da VPS - conector MCP "CFW Marketplaces"
# Ubuntu 24.04 + Docker + Traefik (HTTPS automatico) + conector.
# Pode rodar de novo sem estragar nada. Nao imprime nem grava senhas no log.
#
# Uso (como root):
#   bash instalar-vps.sh base                      # so prepara o servidor (sem dominio)
#   DOMINIO=mcp.seudominio.com.br EMAIL=voce@email.com bash instalar-vps.sh tudo
#   bash instalar-vps.sh estado                    # mostra como esta
#   bash instalar-vps.sh env [NOME]                # preenche chaves (digitadas escondidas)
#   bash instalar-vps.sh mostrar NOME              # mostra UMA variavel so na tela
set -Eeuo pipefail

BASE="${BASE:-/docker}"
PACOTE="${PACOTE:-/root/pacote-conector.tar.gz}"
LOG="${LOG:-/root/instalacao-vps.log}"
TTY="${TTY:-/dev/tty}"
DOMINIO="${DOMINIO:-}"
EMAIL="${EMAIL:-}"
TRAEFIK_IMG="${TRAEFIK_IMG:-traefik:v3.6}"
APP="$BASE/mcp-cfw"
TRF="$BASE/traefik"
MODO="${1:-ajuda}"
DOMINIO="${DOMINIO,,}"

# Nos modos que mexem com segredos, nada vai para o arquivo de log.
case "$MODO" in
  env|mostrar) ;;
  *) exec > >(tee -a "$LOG") 2>&1 ;;
esac

ok()    { printf '\n[OK] %s\n' "$*"; }
info()  { printf '[..] %s\n' "$*"; }
aviso() { printf '[ATENCAO] %s\n' "$*"; }
falha() { printf '\n[ERRO] %s\n' "$*" >&2; exit 1; }
trap 'printf "\n[ERRO] parou na linha %s. Nada foi apagado. Copie esta mensagem e mostre ao Claude.\n" "$LINENO" >&2' ERR

[ "$(id -u)" -eq 0 ] || falha "Rode como root (no terminal da Hostinger voce ja esta como root)."

# ---------- utilidades do .env ----------
nomes()  { # nomes conhecidos: lista do pacote (env.modelo) + o que ja esta no .env
  { if [ -f "$APP/env.modelo" ]; then sed -E 's/=.*//' "$APP/env.modelo"; fi
    if [ -f "$APP/.env" ]; then sed -nE 's/^([A-Z_][A-Z0-9_]*)=.*/\1/p' "$APP/.env"; fi; } | sort -u
}
valor()  { grep -E "^$1=" "$APP/.env" | head -1 | cut -d= -f2- || true; }
definir() { # definir NOME VALOR (sem passar o valor por linha de comando de outro programa)
  local n="$1" tmp
  tmp="$(mktemp "$APP/.env.XXXXXX")"
  if grep -qE "^${n}=" "$APP/.env"; then
    V="$2" awk -v k="$n" 'BEGIN{FS="="} $1==k {print k "=" ENVIRON["V"]; next} {print}' "$APP/.env" > "$tmp"
  else
    cat "$APP/.env" > "$tmp"; printf '%s=%s\n' "$n" "$2" >> "$tmp"
  fi
  chmod 600 "$tmp"; mv "$tmp" "$APP/.env"
}

# ---------- 1. base: Docker, firewall, protecao ----------
instalar_docker() {
  if command -v docker >/dev/null 2>&1; then
    if docker compose version >/dev/null 2>&1; then
      ok "Docker ja instalado: $(docker --version)"; return 0
    fi
    info "Docker existe, mas falta o 'docker compose'. Instalando o plugin..."
    apt-get install -y docker-compose-plugin || apt-get install -y docker-compose-v2
    return 0
  fi
  # shellcheck disable=SC1091
  . /etc/os-release
  [ "${ID:-}" = "ubuntu" ] || falha "Este instalador e para Ubuntu (encontrei: ${ID:-desconhecido})."
  info "Instalando Docker pelo repositorio oficial..."
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" > /etc/apt/sources.list.d/docker.list
  apt-get update -y
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  systemctl enable --now docker
  ok "Docker instalado: $(docker --version)"
}

firewall() {
  local p
  p="$(sshd -T 2>/dev/null | awk '/^port /{print $2; exit}' || true)"
  p="${p:-22}"
  ufw allow "${p}/tcp" >/dev/null
  ufw allow 80/tcp >/dev/null
  ufw allow 443/tcp >/dev/null
  ufw --force enable >/dev/null
  ok "Firewall ligado. Portas abertas: ${p} (SSH), 80 e 443."
}

base() {
  export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
  info "Atualizando a lista de pacotes..."
  apt-get update -y
  apt-get install -y ca-certificates curl gnupg ufw fail2ban unattended-upgrades openssl
  instalar_docker
  firewall
  systemctl enable --now fail2ban >/dev/null 2>&1 || aviso "Nao consegui ligar o fail2ban (protecao contra tentativas de senha)."
  mkdir -p "$APP" "$TRF"
  docker network inspect proxy >/dev/null 2>&1 || docker network create proxy >/dev/null
  ok "Base pronta: Docker, firewall, fail2ban, atualizacoes de seguranca e rede interna 'proxy'."
}

# ---------- 2. dominio: Traefik + HTTPS ----------
checar_dominio_email() {
  [ -n "$DOMINIO" ] || falha "Falta o DOMINIO. Exemplo: DOMINIO=mcp.seudominio.com.br EMAIL=voce@email.com bash instalar-vps.sh tudo"
  [ -n "$EMAIL" ]   || falha "Falta o EMAIL (o Let's Encrypt avisa por ele quando o certificado estiver para vencer)."
  [[ "$DOMINIO" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?\.[a-z]{2,}$ ]] || falha "DOMINIO invalido: $DOMINIO"
  [[ "$EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || falha "EMAIL invalido."
}

conferir_dns() {
  local dns meu
  dns="$(getent ahostsv4 "$DOMINIO" 2>/dev/null | awk '{print $1; exit}' || true)"
  meu="$(curl -4fsS --max-time 10 https://api.ipify.org 2>/dev/null || hostname -I | awk '{print $1}')"
  [ -n "$dns" ] || falha "O endereco $DOMINIO ainda nao existe na internet. No painel de DNS crie um registro tipo A, nome 'mcp', apontando para $meu, espere uns minutos e rode de novo."
  if [ "$dns" != "$meu" ] && [ "${FORCAR:-0}" != 1 ]; then
    falha "$DOMINIO aponta para $dns, mas esta VPS e $meu. Corrija o registro A no DNS e rode de novo."
  fi
  ok "DNS certo: $DOMINIO -> $dns"
}

portas_livres() {
  local n
  n="$(ss -ltnH '( sport = :80 or sport = :443 )' 2>/dev/null | wc -l)"
  if [ "$n" -gt 0 ] && ! docker ps --format '{{.Names}}' | grep -qx traefik; then
    falha "As portas 80/443 ja estao em uso por outro programa. Pare esse programa antes (me mostre: ss -ltnp | grep -E ':80|:443')."
  fi
}

dominio() {
  checar_dominio_email
  command -v docker >/dev/null 2>&1 || falha "Docker nao encontrado. Rode antes: bash instalar-vps.sh base"
  docker network inspect proxy >/dev/null 2>&1 || docker network create proxy >/dev/null
  conferir_dns
  portas_livres
  mkdir -p "$TRF/letsencrypt"
  touch "$TRF/letsencrypt/acme.json"; chmod 600 "$TRF/letsencrypt/acme.json"
  local ca=""
  if [ "${STAGING:-0}" = 1 ]; then
    ca="      - --certificatesresolvers.le.acme.caserver=https://acme-staging-v02.api.letsencrypt.org/directory"
    touch "$TRF/.staging"
    aviso "Modo de TESTE do certificado: o navegador vai mostrar aviso de seguranca. Nao use em producao."
  elif [ -f "$TRF/.staging" ]; then
    : > "$TRF/letsencrypt/acme.json"; rm -f "$TRF/.staging"
    info "Saindo do modo de teste: certificado de teste descartado."
  fi
  cat > "$TRF/docker-compose.yml" <<EOF
# gerado por instalar-vps.sh
services:
  traefik:
    image: ${TRAEFIK_IMG}
    container_name: traefik
    restart: unless-stopped
    command:
      - --providers.docker=true
      - --providers.docker.exposedbydefault=false
      - --providers.docker.network=proxy
      - --entrypoints.web.address=:80
      - --entrypoints.websecure.address=:443
      - --entrypoints.web.http.redirections.entrypoint.to=websecure
      - --entrypoints.web.http.redirections.entrypoint.scheme=https
      - --certificatesresolvers.le.acme.email=${EMAIL}
      - --certificatesresolvers.le.acme.storage=/letsencrypt/acme.json
      - --certificatesresolvers.le.acme.httpchallenge=true
      - --certificatesresolvers.le.acme.httpchallenge.entrypoint=web
${ca}
      - --api.dashboard=false
      - --log.level=INFO
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
      - ./letsencrypt:/letsencrypt
    networks:
      - proxy
networks:
  proxy:
    external: true
EOF
  (cd "$TRF" && docker compose up -d)
  sleep 8
  if docker logs traefik 2>&1 | grep -qi "too old"; then
    aviso "O Traefik acusou incompatibilidade com esta versao do Docker (API antiga). Mostre ao Claude: docker logs traefik --tail 30"
  fi
  ok "Traefik ligado (HTTPS automatico para $DOMINIO)."
}

# ---------- 3. conector ----------
validar_pacote() {
  [ -f "$PACOTE" ] || falha "Nao achei $PACOTE. Gere o pacote na VPS antiga com exportar-pacote.sh e envie com scp (passo a passo na ficha)."
  if [ -n "${PACOTE_SHA256:-}" ]; then
    echo "${PACOTE_SHA256}  ${PACOTE}" | sha256sum -c - >/dev/null || falha "O SHA256 do pacote nao confere. Nao instalei nada."
  fi
  local lista
  lista="$(tar -tzf "$PACOTE")" || falha "Pacote corrompido (nao consegui ler)."
  if grep -qE '(^|/)\.\.(/|$)|^/' <<<"$lista"; then falha "Pacote com caminho perigoso. Nao instalei nada."; fi
  if grep -qiE '^(\./)?data(/|$)|(^|/)\.env(\.[^/]*)?$|auditoria|\.jsonl$|token[^/]*\.json$|\.pem$|\.key$' <<<"$lista"; then
    falha "O pacote contem arquivo que nao deveria (.env, data, token, auditoria). Gere de novo com exportar-pacote.sh."
  fi
  grep -qE '(^|/)Dockerfile$' <<<"$lista"      || falha "Pacote sem Dockerfile."
  grep -qE '(^|/)package\.json$' <<<"$lista"   || falha "Pacote sem package.json."
  grep -qE '(^|/)src/server\.ts$' <<<"$lista"  || falha "Pacote sem src/server.ts."
  ok "Pacote conferido (sem .env, sem dados, sem tokens)."
}

detectar_porta() {
  local p=""
  p="$(awk '/^[[:space:]]*EXPOSE[[:space:]]+[0-9]+/{sub(/[^0-9].*/,"",$2); print $2; exit}' "$APP/Dockerfile" || true)"
  if [ -z "$p" ] && [ -f "$APP/src/server.ts" ]; then
    p="$(grep -oE 'PORT[^;]*\?\?[[:space:]]*"?[0-9]{2,5}' "$APP/src/server.ts" | grep -oE '[0-9]{2,5}$' | head -1 || true)"
  fi
  [ -n "$p" ] || falha "Nao descobri a porta interna do conector (nem no Dockerfile nem no server.ts). Mostre ao Claude: grep -n -i 'port' $APP/Dockerfile $APP/src/server.ts"
  printf '%s' "$p"
}

montar_env() {
  [ -f "$APP/.env" ] || : > "$APP/.env"
  chmod 600 "$APP/.env"
  local n
  # Importante: nao grava variaveis vazias no .env (um valor vazio apaga o padrao do codigo, ex.: PORT).
  definir PUBLIC_URL "https://${DOMINIO}"
  definir DATA_DIR "/app/data"
  # Segredos internos do servidor (usados so no server.ts): gera valor aleatorio se estiverem vazios.
  local gerados=""
  if [ -f "$APP/src/server.ts" ]; then
    for n in $(grep -ohE 'process\.env\.[A-Z0-9_]+' "$APP/src/server.ts" | sed 's/process\.env\.//' | sort -u); do
      [[ "$n" =~ (TOKEN|SEGREDO|SECRET|CHAVE|KEY) ]] || continue
      if grep -rlE "process\.env\.${n}\b" "$APP/src" --exclude='server.ts*' >/dev/null 2>&1; then continue; fi
      if [ -z "$(valor "$n")" ]; then definir "$n" "$(openssl rand -hex 24)"; gerados="$gerados $n"; fi
    done
  fi
  [ -z "$gerados" ] || ok "Segredos internos gerados (valores nao exibidos):${gerados}"
}

aguardar_saude() {
  local i
  info "Esperando o conector responder em https://${DOMINIO}/saude (o certificado pode levar ate 2 minutos)..."
  for i in $(seq 1 40); do
    if curl -fsS --max-time 5 "https://${DOMINIO}/saude" 2>/dev/null | grep -q '"ok":true'; then
      ok "Conector no ar: https://${DOMINIO}/saude respondeu ok."; return 0
    fi
    sleep 3
  done
  aviso "O conector nao respondeu a tempo. Diagnostico (sem segredos):"
  (cd "$APP" && docker compose ps) || true
  docker logs mcp-cfw --tail 25 2>&1 | sed -E 's/[A-Za-z0-9_-]{32,}/[MASCARADO]/g' || true
  docker logs traefik --tail 15 2>&1 | sed -E 's/[A-Za-z0-9_-]{32,}/[MASCARADO]/g' || true
  return 1
}

conector() {
  checar_dominio_email
  command -v docker >/dev/null 2>&1 || falha "Docker nao encontrado. Rode antes: bash instalar-vps.sh base"
  validar_pacote
  mkdir -p "$APP"
  if [ -d "$APP/src" ]; then
    mv "$APP/src" "$APP/src.antes-$(date +%Y%m%d%H%M%S)"
    info "Ja havia um src/: guardei como src.antes-<data>."
  fi
  tar -xzf "$PACOTE" -C "$APP" --no-same-owner --no-same-permissions
  ok "Codigo do conector colocado em $APP."

  local achados
  achados="$(grep -rIlE -i "${PADROES_CFW:-cfwbrasil|retiparts|froemming}" "$APP/src" "$APP/Dockerfile" "$APP/package.json" 2>/dev/null || true)"
  if [ -n "$achados" ]; then
    aviso "Estes arquivos ainda citam a marca/dados do Lucas (revise antes de usar para o cliente):"
    sed "s#^$APP/#   #" <<<"$achados"
  fi

  local porta; porta="$(detectar_porta)"
  info "Porta interna do conector: $porta"
  montar_env
  mkdir -p "$APP/data"
  if grep -qiE '^USER[[:space:]]' "$APP/Dockerfile"; then chown 1000:1000 "$APP/data" || true; fi

  cat > "$APP/docker-compose.yml" <<EOF
# gerado por instalar-vps.sh
services:
  mcp-cfw:
    build: .
    container_name: mcp-cfw
    restart: unless-stopped
    env_file: .env
    volumes:
      - ./data:/app/data
    networks:
      - proxy
    labels:
      - traefik.enable=true
      - traefik.docker.network=proxy
      - traefik.http.routers.mcp.rule=Host(\`${DOMINIO}\`)
      - traefik.http.routers.mcp.entrypoints=websecure
      - traefik.http.routers.mcp.tls.certresolver=le
      - traefik.http.services.mcp.loadbalancer.server.port=${porta}
networks:
  proxy:
    external: true
EOF
  # Garante que segredos e dados nunca entrem na imagem do Docker.
  touch "$APP/.dockerignore"
  for n in .env 'src.antes-*' data env.modelo node_modules; do
    grep -qxF "$n" "$APP/.dockerignore" || printf '%s\n' "$n" >> "$APP/.dockerignore"
  done
  info "Construindo o conector (pode levar alguns minutos)..."
  (cd "$APP" && docker compose up -d --build)
  aguardar_saude || aviso "O conector foi construido, mas ainda nao respondeu. Mostre o diagnostico acima ao Claude antes de seguir."
}

# ---------- 4. env interativo e mostrar ----------
env_interativo() {
  [ -f "$APP/.env" ] || falha "Ainda nao existe $APP/.env. Rode antes: bash instalar-vps.sh conector"
  [ -r "$TTY" ] || falha "Sem terminal interativo. Rode este comando direto no terminal da VPS."
  local alvo="${2:-}" n v mudou=0
  printf 'Digite cada valor (fica escondido). ENTER sem digitar = pular. "gerar" = valor aleatorio.\n' > "$TTY"
  while IFS= read -r n; do
    case "$n" in PUBLIC_URL|DATA_DIR|PORT) continue ;; esac
    if [ -n "$alvo" ]; then
      [ "$n" = "$alvo" ] || continue
    else
      [ -z "$(valor "$n")" ] || continue
      [[ "$n" =~ (_ID$|SECRET|_KEY$|TOKEN|SEGREDO|CHAVE|SENHA|PASSWORD) ]] || continue
    fi
    read -rsp "  $n: " v < "$TTY" || v=""
    printf '\n' > "$TTY"
    [ -n "$v" ] || continue
    [ "$v" = gerar ] && v="$(openssl rand -hex 24)"
    definir "$n" "$v"; mudou=1
  done < <(nomes)
  if [ "$mudou" = 1 ]; then
    (cd "$APP" && docker compose up -d --force-recreate)
    printf 'Pronto. O conector foi reiniciado para ler os novos valores.\n' > "$TTY"
  else
    printf 'Nada foi alterado.\n' > "$TTY"
  fi
}

mostrar() {
  local n="${2:-}"
  [[ "$n" =~ ^[A-Z_][A-Z0-9_]*$ ]] || falha "Uso: bash instalar-vps.sh mostrar NOME_DA_VARIAVEL"
  [ -f "$APP/.env" ] || falha "Nao existe $APP/.env"
  printf '%s=%s\n(Aparece so nesta tela. Nao cole no chat.)\n' "$n" "$(valor "$n")" > "$TTY"
}

estado() {
  echo "Docker: $(docker --version 2>/dev/null || echo ausente)"
  docker ps --format 'container {{.Names}}: {{.Status}}' 2>/dev/null || true
  ufw status 2>/dev/null | head -6 || true
  if [ -f "$APP/.env" ]; then
    echo "Variaveis do .env (so os nomes):"
    local n
    while IFS= read -r n; do
      if [ -n "$(valor "$n")" ]; then echo "  $n: preenchida"; else echo "  $n: nao definida"; fi
    done < <(nomes)
    local d="${DOMINIO:-$(valor PUBLIC_URL | sed 's#^https\?://##')}"
    if [ -n "$d" ]; then
      if curl -fsS --max-time 8 "https://${d}/saude" 2>/dev/null | grep -q '"ok":true'; then echo "Saude: https://${d}/saude = OK"; else echo "Saude: https://${d}/saude = SEM RESPOSTA"; fi
    fi
  fi
}

ajuda() {
  cat <<'EOT'
Instalador da VPS - CFW Marketplaces
  bash instalar-vps.sh base       prepara o servidor (Docker, firewall). Nao precisa de dominio.
  DOMINIO=mcp.seudominio.com.br EMAIL=voce@email.com bash instalar-vps.sh tudo
                                  faz base + HTTPS + conector (precisa do DNS e do pacote)
  bash instalar-vps.sh estado     mostra como esta tudo
  bash instalar-vps.sh env        preenche as chaves que faltam (digitadas escondidas)
  bash instalar-vps.sh env NOME   troca o valor de uma variavel
  bash instalar-vps.sh mostrar NOME   mostra o valor de uma variavel so na tela
EOT
}

case "$MODO" in
  base)     base ;;
  dominio)  dominio ;;
  conector) conector ;;
  tudo)     checar_dominio_email; base; dominio; conector; estado ;;
  env)      env_interativo "$@" ;;
  mostrar)  mostrar "$@" ;;
  estado)   estado ;;
  *)        ajuda ;;
esac
