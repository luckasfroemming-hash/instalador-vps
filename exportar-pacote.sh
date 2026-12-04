#!/usr/bin/env bash
# Gera o pacote do conector SEM segredos, para instalar numa VPS nova.
# Rode na VPS ANTIGA (onde o conector ja funciona). Ele so le: nao altera o conector.
#
# Uso:  bash exportar-pacote.sh
# Saida: /root/pacote-conector.tar.gz  (+ imprime o SHA256 para conferir no destino)
set -Eeuo pipefail

ORIG="${ORIG:-/docker/mcp-cfw}"
SAIDA="${SAIDA:-/root/pacote-conector.tar.gz}"
PADROES="${PADROES_CFW:-cfwbrasil|retiparts|froemming}"

falha() { printf '\n[ERRO] %s\n' "$*" >&2; exit 1; }
[ -d "$ORIG/src" ] || falha "Nao achei $ORIG/src. Confira a pasta do conector."
cd "$ORIG"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# 1) Lista de variaveis do .env: SO OS NOMES, nunca os valores.
{
  if [ -f .env ]; then sed -nE 's/^([A-Za-z_][A-Za-z0-9_]*)=.*/\1/p' .env; fi
  grep -rhoE 'process\.env\.[A-Z0-9_]+' src | sed 's/process\.env\.//'
} | sort -u | sed 's/$/=/' > "$TMP/env.modelo"
echo "[..] Variaveis encontradas (so nomes): $(wc -l < "$TMP/env.modelo")"

# 2) Procura segredos escritos direto no codigo (mostra so arquivo:linha, nunca o texto).
ARQS=(src Dockerfile package.json)
SUSP="$( { grep -rInEi "(secret|token|senha|password|api[_-]?key|authorization)[a-z_]*[\"']?[[:space:]]*[:=][[:space:]]*[\"'][A-Za-z0-9_./+=-]{16,}[\"']" "${ARQS[@]}" 2>/dev/null \
            | grep -v 'process\.env' || true;
          grep -rInE 'APP_USR-|TG-[0-9a-f]{16}|sk-[A-Za-z0-9]{20}|[0-9a-f]{40,}' "${ARQS[@]}" 2>/dev/null || true; } | cut -d: -f1,2 | sort -u )"
if [ -n "$SUSP" ] && [ "${IGNORAR_SCAN:-0}" != 1 ]; then
  echo "[ERRO] Possiveis segredos escritos no codigo (arquivo:linha):" >&2
  echo "$SUSP" >&2
  falha "Confira essas linhas. Se forem falso alarme, rode de novo com IGNORAR_SCAN=1."
fi
echo "[OK] Nenhum segredo escrito no codigo."

# 3) Referencias a marca/dados do dono atual (so para revisar; nao bloqueia).
echo "[..] Arquivos que citam a sua marca/dados (arquivo:ocorrencias). Revise antes de entregar:"
{ grep -rIcEi "$PADROES" src Dockerfile package.json 2>/dev/null | grep -v ':0$' || true; } | sed 's/^/     /'

# 4) Monta o pacote. Fora: segredos, dados, copias de seguranca, compose do servidor antigo.
tar -czf "$SAIDA" \
  --exclude='./.env' --exclude='./.env.*' --exclude='./data' --exclude='./node_modules' --exclude='./dist' \
  --exclude='./docker-compose*.yml' --exclude='./docker-compose*.yaml' --exclude='./compose*.yml' --exclude='./.git' \
  --exclude='*.antes-*' --exclude='*.bak' --exclude='*.log' --exclude='*.tar.gz' --exclude='*.tgz' --exclude='*.jsonl' \
  --exclude='./backup*' --exclude="$(basename "$SAIDA")" \
  -C "$ORIG" . -C "$TMP" env.modelo

# 5) Confere o pacote pronto. Se algo proibido entrou, apaga e para.
LISTA="$(tar -tzf "$SAIDA")"
if grep -qiE '^(\./)?data(/|$)|(^|/)\.env(\.[^/]*)?$|auditoria|\.jsonl$|token[^/]*\.json$|\.pem$|\.key$' <<<"$LISTA"; then
  rm -f "$SAIDA"
  falha "O pacote pegou arquivo proibido (.env, data, token, auditoria). Apaguei o pacote. Mostre ao Claude."
fi
for f in Dockerfile package.json src/server.ts env.modelo; do
  grep -qE "(^|/)${f}$" <<<"$LISTA" || falha "Faltou $f no pacote."
done
chmod 600 "$SAIDA"

echo
echo "[OK] Pacote criado: $SAIDA ($(du -h "$SAIDA" | cut -f1))"
echo "     Itens da raiz do pacote:"
tar -tzf "$SAIDA" | awk -F/ '{ if ($1=="." ) print $2; else print $1 }' | sort -u | grep -v '^$' | sed 's/^/       /'
echo "     SHA256: $(sha256sum "$SAIDA" | cut -d' ' -f1)"
echo
echo "Proximo passo: enviar para a VPS nova (vai pedir a senha root DA VPS NOVA, digitada so no terminal):"
echo "   scp $SAIDA root@IP_DA_VPS_NOVA:/root/"
