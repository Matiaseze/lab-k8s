#!/usr/bin/env bash
# Funciones para manejar DVWA por HTTP desde la toolbox (sin navegador ni archivo hosts).
# La toolbox está en la red docker "kind": llega al Ingress por el puerto 80 del nodo y
# elige el sitio con el header Host, igual que el navegador.
# Uso: source scripts/dvwa.sh; dvwa_session; dvwa_exec "127.0.0.1"

DVWA_URL=${DVWA_URL:-http://lab-control-plane}
DVWA_HOST=${DVWA_HOST:-dvwa.local}
DVWA_JAR=${DVWA_JAR:-/tmp/dvwa-cookies.txt}

_dv() { curl -s --max-time 60 -b "$DVWA_JAR" -c "$DVWA_JAR" -H "Host: $DVWA_HOST" "$@"; }
_token() { sed -n "s/.*name='user_token' value='\([0-9a-f]*\)'.*/\1/p" | head -1; }

# Inicializa la base, inicia sesión como admin y fija el nivel de seguridad en Low.
dvwa_session() {
  rm -f "$DVWA_JAR"
  local t
  t=$(_dv "$DVWA_URL/setup.php" | _token)
  _dv -o /dev/null --data "create_db=Create+%2F+Reset+Database&user_token=$t" "$DVWA_URL/setup.php"
  sleep 2
  t=$(_dv "$DVWA_URL/login.php" | _token)
  _dv -o /dev/null --data "username=admin&password=password&Login=Login&user_token=$t" "$DVWA_URL/login.php"
  t=$(_dv "$DVWA_URL/security.php" | _token)
  _dv -o /dev/null --data "security=low&seclev_submit=Submit&user_token=$t" "$DVWA_URL/security.php"
  if ! _dv "$DVWA_URL/index.php" | grep -q "logout.php"; then
    echo "ERROR: no se pudo iniciar sesión en DVWA ($DVWA_URL, Host: $DVWA_HOST)" >&2
    return 1
  fi
}

# Navegación normal (sin tocar el módulo vulnerable).
dvwa_browse() {
  local p
  for p in index.php about.php instructions.php vulnerabilities/exec/ security.php; do
    _dv -o /dev/null -w "  GET /$p -> HTTP %{http_code}\n" "$DVWA_URL/$p"
  done
}

# Envía un valor al campo "IP" del módulo Command Injection y devuelve la salida (<pre>).
dvwa_exec() {
  _dv --data-urlencode "ip=$1" --data "Submit=Submit" "$DVWA_URL/vulnerabilities/exec/" \
    | sed -n '/<pre>/,/<\/pre>/p' | sed -e 's/<\/\?pre>//g'
}
