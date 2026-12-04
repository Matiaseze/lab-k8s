#!/usr/bin/env bash
# Recolección reproducible de evidencias en el entorno kind. Corre DENTRO de la toolbox:
#   lab evidence            -> todo (tarda ~10-30 min, según el Trivy Operator)
#   lab falco-demo [esc]    -> solo los escenarios de Falco, mostrando las alertas (plan B en vivo)
# Deja los resultados en evidencia/kind-AAAA-MM-DD/ y un resumen en resumen.md.

# Sin pipefail: aquí se corta mucha salida con "head", y con pipefail el SIGPIPE (exit 141)
# abortaría la recolección entera.
set +o pipefail

# shellcheck source=dvwa.sh
source /lab/scripts/dvwa.sh

EV_DIR=${EV_DIR:-/lab/evidencia/kind-$(date +%F)}
PROM="/api/v1/namespaces/monitoring/services/kube-prometheus-stack-prometheus:9090/proxy"
AM="/api/v1/namespaces/monitoring/services/kube-prometheus-stack-alertmanager:9093/proxy"
LOKI="/api/v1/namespaces/monitoring/services/loki:3100/proxy"
OPERATOR_WAIT=${OPERATOR_WAIT:-1800}   # segundos máximos esperando el VulnerabilityReport

now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }
uri()     { jq -rn --arg v "$1" '$v|@uri'; }
promq()   { kubectl get --raw "$PROM/api/v1/query?query=$(uri "$1")"; }

# Alertas de Falco emitidas desde un instante dado (solo las del pod de DVWA).
falco_since() {
  kubectl logs -n falco -l app.kubernetes.io/name=falco -c falco --since-time="$1" --tail=-1 2>/dev/null \
    | grep -E 'k8s_ns_name=apps|k8s.ns.name=apps|container_name=dvwa' || true
}

# ------------------------------------------------------------------ escenarios de Falco
# id | título | qué se hace | payload (vacío = navegación; "EXEC" = kubectl exec -t)
FALCO_SCENARIOS=(
  "1|Navegación normal|Login y recorrido de páginas, sin usar el módulo vulnerable|"
  "2|Uso legítimo del módulo ping|Se ingresa una IP válida, como haría un usuario normal|127.0.0.1"
  "3|Explotación: reconocimiento|Command Injection: se encadenan comandos para identificar usuario y sistema|127.0.0.1; id; uname -a"
  "4|Explotación: búsqueda de credenciales|Command Injection: se buscan claves privadas en el contenedor|127.0.0.1; grep -rl 'BEGIN PRIVATE' /etc/ssl"
  "5|Acceso administrativo con kubectl exec|Un operador abre una shell interactiva (con TTY) en el pod: acción legítima|EXEC"
)

# kubectl exec -it necesita una terminal real; "script" le da una pseudo-TTY aunque el
# comando corra sin consola (como en lab evidence). Sin TTY, Falco no lo ve como shell interactiva.
kubectl_exec_tty() {
  script -qec "kubectl exec -it -n apps deploy/dvwa -- sh -c 'id; hostname; exit'" /dev/null | tr -d '\r\000' | sed 's/\^@//g'
}

run_falco_scenario() {   # $1 = línea de FALCO_SCENARIOS, $2 = archivo de salida (opcional)
  local id title what payload t0 out alerts
  IFS='|' read -r id title what payload <<<"$1"
  printf '\n\033[1;36m==> Escenario %s: %s\033[0m\n    %s\n' "$id" "$title" "$what"
  t0=$(now_utc); sleep 2
  case "$payload" in
    "")   dvwa_browse ;;
    EXEC) echo "    Comando: kubectl exec -it -n apps deploy/dvwa -- sh"; kubectl_exec_tty | sed 's/^/    | /' ;;
    *)    echo "    Payload: $payload"; echo "    --- respuesta de DVWA ---"
          dvwa_exec "$payload" | sed 's/^/    | /' | head -25 ;;
  esac
  sleep 8
  alerts=$(falco_since "$t0")
  echo "    --- alertas de Falco ($(printf '%s' "$alerts" | grep -c . ) ) ---"
  printf '%s\n' "${alerts:-    (ninguna)}" | sed 's/^/    /'
  if [ -n "${2:-}" ]; then
    {
      echo "# Escenario $id: $title"
      echo "# $what"
      echo "# Payload: ${payload:-(navegación)}"
      echo "# Inicio (UTC): $t0"
      echo
      printf '%s\n' "${alerts:-(sin alertas de Falco)}"
    } > "$2"
  fi
  FALCO_COUNT[$id]=$(printf '%s' "$alerts" | grep -c . || true)
}

cmd_falco_demo() {
  local which=${1:-all} s
  declare -gA FALCO_COUNT
  dvwa_after_falco
  dvwa_session
  for s in "${FALCO_SCENARIOS[@]}"; do
    [ "$which" = all ] || [ "${s%%|*}" = "$which" ] || continue
    run_falco_scenario "$s"
  done
}

# ------------------------------------------------------------------ evidencia completa
ev_entorno() {
  log "Entorno"
  {
    echo "Fecha (UTC): $(now_utc)"
    echo; echo "== Versiones de la toolbox"
    kubectl version --client | head -1; helm version --short; kind version; trivy --version | head -1
    echo; echo "== Nodo";            kubectl get nodes -o wide
    echo; echo "== Kernel del host de Docker (lo que ve Falco)"
    docker exec "${CLUSTER}-control-plane" sh -c 'uname -r; ls -la /sys/kernel/btf/vmlinux'
    echo; echo "== Pods";            kubectl get pods -A -o wide
    echo; echo "== Releases de Helm"; helm list -A
    echo; echo "== Ingress";         kubectl get ingress -A
    echo; echo "== Falco: arranque del driver y del plugin container"
    kubectl logs -n falco -l app.kubernetes.io/name=falco -c falco --tail=-1 \
      | grep -i -E 'modern|bpf|driver|plugin|container|engine|loaded|rules' | head -30
  } > "$EV_DIR/entorno.txt" 2>&1
}

ev_trivy_cli() {
  log "Trivy CLI (pre-deploy)"
  trivy image --quiet --format json -o "$EV_DIR/trivy-cli.json" "$DVWA_IMAGE"
  trivy convert --format table -o "$EV_DIR/trivy-cli.txt" "$EV_DIR/trivy-cli.json"
  TRIVY_TOTAL=$(jq '[.Results[]?.Vulnerabilities[]?] | length' "$EV_DIR/trivy-cli.json")
  TRIVY_SEV=$(jq -r '[.Results[]?.Vulnerabilities[]?.Severity] | group_by(.) | map("\(.[0])=\(length)") | join(" ")' "$EV_DIR/trivy-cli.json")
  TRIVY_UNIQ=$(jq '[.Results[]?.Vulnerabilities[]?.VulnerabilityID] | unique | length' "$EV_DIR/trivy-cli.json")
  TRIVY_FIX=$(jq '[.Results[]?.Vulnerabilities[]? | select(.FixedVersion != null and .FixedVersion != "")] | length' "$EV_DIR/trivy-cli.json")
  TRIVY_SECRETS=$(jq -r '[.Results[]? | .Target as $t | .Secrets[]? | "\(.Title) (\(.Severity)) en \($t)"] | join("; ")' "$EV_DIR/trivy-cli.json")
  TRIVY_DB=$(trivy --version 2>/dev/null | sed -n 's/.*UpdatedAt: //p' | head -1)
  { echo "Imagen: $DVWA_IMAGE"; echo "Hallazgos (paquete+CVE): $TRIVY_TOTAL"; echo "CVE únicos: $TRIVY_UNIQ"
    echo "Por severidad: $TRIVY_SEV"; echo "Con versión corregida disponible: $TRIVY_FIX"
    echo "Secretos: ${TRIVY_SECRETS:-ninguno}"; echo "Base de datos de Trivy actualizada: ${TRIVY_DB:-?}"
  } > "$EV_DIR/trivy-cli-resumen.txt"
  cat "$EV_DIR/trivy-cli-resumen.txt"
}

ev_trivy_operator() {
  log "Trivy Operator (espera hasta ${OPERATOR_WAIT}s por el VulnerabilityReport)"
  local waited=0
  until [ "$(kubectl get vulnerabilityreports -n apps --no-headers 2>/dev/null | wc -l)" -gt 0 ]; do
    [ "$waited" -ge "$OPERATOR_WAIT" ] && { warn "Sin VulnerabilityReport tras ${waited}s"; OPERATOR_SUMMARY="(no generado en ${OPERATOR_WAIT}s)"; return 0; }
    sleep 30; waited=$((waited + 30)); printf '.'
  done
  echo
  kubectl get vulnerabilityreports -n apps -o yaml > "$EV_DIR/trivy-operator-report.yaml"
  OPERATOR_SUMMARY=$(kubectl get vulnerabilityreports -n apps -o jsonpath='{range .items[*]}{.metadata.name}: {.report.summary}{"\n"}{end}')
  { kubectl get vulnerabilityreports -n apps -o wide; echo; echo "$OPERATOR_SUMMARY"; } > "$EV_DIR/trivy-operator-resumen.txt"
  cat "$EV_DIR/trivy-operator-resumen.txt"
}

ev_falco() {
  log "Falco: comportamiento normal vs. explotación"
  declare -gA FALCO_COUNT
  dvwa_after_falco
  dvwa_session
  local s
  for s in "${FALCO_SCENARIOS[@]}"; do
    run_falco_scenario "$s" "$EV_DIR/falco-escenario-${s%%|*}.log"
  done
}

ev_prometheus() {
  log "Prometheus/Grafana: línea base y estrés de CPU"
  local q='sum(rate(container_cpu_usage_seconds_total{namespace="apps", pod=~"dvwa-.*", container="dvwa"}[2m])) by (pod)'
  local tl="$EV_DIR/prometheus-linea-de-tiempo.txt"
  cpu_now()   { promq "$q" | jq -r '.data.result[0].value[1] // "0" | tonumber | . * 1000 | round / 1000'; }
  alert_now() { kubectl get --raw "$PROM/api/v1/alerts" | jq -r '[.data.alerts[] | select(.labels.alertname=="DVWAHighCPUUsage") | .state] | first // "inactive"'; }
  # Partir de un estado limpio: sin estrés previo y con la alerta inactiva (si no, el
  # "firing" medido sería el de una corrida anterior).
  kubectl exec -n apps deploy/dvwa -- sh -c "pkill -9 -f '[w]hile true'; true"
  local w=0
  until [ "$(alert_now)" = inactive ] || [ $w -ge 600 ]; do
    printf '  esperando que DVWAHighCPUUsage vuelva a inactive (%ss)\n' "$w"; sleep 30; w=$((w + 30))
  done
  CPU_BASE=$(cpu_now)
  echo "CPU de DVWA en reposo: $CPU_BASE cores (alerta: $(alert_now))"
  promq "$q" > "$EV_DIR/prometheus-cpu-reposo.json"
  local t0 t_fire="" t_pend="" waited=0 state cpu
  t0=$(date +%s)
  # Salida redirigida: si los busy-loops heredan stdout, kubectl exec no retorna nunca.
  kubectl exec -n apps deploy/dvwa -- sh -c 'for i in 1 2; do nohup sh -c "while true; do :; done" >/dev/null 2>&1 & done'
  echo "Estrés iniciado (2 procesos en busy-loop). Esperando la alerta DVWAHighCPUUsage..."
  { echo "# Estrés de CPU en DVWA: 2 busy-loops desde $(date -u -d "@$t0" +%FT%TZ)"
    echo "# Regla: rate(...[2m]) > 0.5 durante 1m. Muestreo cada ~20 s."
    printf '%-8s %-12s %s\n' "t(s)" "CPU(cores)" "estado"; } > "$tl"
  while [ $waited -lt 480 ]; do
    state=$(alert_now); cpu=$(cpu_now)
    printf '  t=%3ss  cpu=%-6s estado=%s\n' "$waited" "$cpu" "$state"
    printf '%-8s %-12s %s\n' "$waited" "$cpu" "$state" >> "$tl"
    [ "$state" = pending ] && [ -z "$t_pend" ] && t_pend=$waited
    [ "$state" = firing ] && { t_fire=$waited; break; }
    sleep 20; waited=$(( $(date +%s) - t0 ))
  done
  PROM_PEND=${t_pend:-"?"}
  CPU_PEAK=$(promq "$q" | jq -r '.data.result[0].value[1] // "sin datos"')
  promq "$q" > "$EV_DIR/prometheus-cpu-estres.json"
  kubectl get --raw "$PROM/api/v1/alerts" | jq '.data.alerts | map(select(.labels.alertname | startswith("DVWA")))' > "$EV_DIR/prometheus-alertas.json"
  kubectl get --raw "$AM/api/v2/alerts" | jq 'map(select(.labels.alertname | startswith("DVWA")))' > "$EV_DIR/alertmanager-alertas.json"
  PROM_FIRE=${t_fire:-"no disparó en 480s"}
  # '[w]hile true' no coincide con la línea de comando de esta misma sh (si no, se mata sola).
  kubectl exec -n apps deploy/dvwa -- sh -c "pkill -9 -f '[w]hile true'; true"
  echo "Limpieza hecha (busy-loops eliminados). CPU en pico: $CPU_PEAK cores; firing a los ${PROM_FIRE}s"
}

ev_loki_grafana() {
  log "Loki y Grafana"
  local start; start=$(( ($(date +%s) - 3600) * 1000000000 ))
  kubectl get --raw "$LOKI/loki/api/v1/query_range?query=$(uri '{namespace="falco"} |= "apps"')&limit=50&start=$start" \
    | jq '{status, lineas: [.data.result[].values[][1]]}' > "$EV_DIR/loki-falco.json"
  LOKI_LINES=$(jq '.lineas | length' "$EV_DIR/loki-falco.json")
  local g="curl -s -u admin:admin123 -H Host:grafana.local http://lab-control-plane"
  { echo "== Datasources";  $g/api/datasources | jq -r '.[] | "\(.name)\tuid=\(.uid)\tdefault=\(.isDefault)"'
    echo; echo "== Dashboard"; $g/api/search?query=DVWA | jq -r '.[] | "\(.title)\tuid=\(.uid)\t\(.url)"'
  } > "$EV_DIR/grafana.txt"
  cat "$EV_DIR/grafana.txt"; echo "Líneas de Falco recuperadas desde Loki: $LOKI_LINES"
}

ev_resumen() {
  local f="$EV_DIR/resumen.md"
  {
    echo "# Evidencia del laboratorio en kind — $(date +%F)"
    echo
    echo "Generada con \`lab evidence\` (scripts/evidencia.sh). Entorno: ver \`entorno.txt\`."
    echo
    echo "## Trivy CLI (pre-deploy)"
    echo "- Hallazgos (paquete+CVE): **$TRIVY_TOTAL** — $TRIVY_SEV"
    echo "- CVE únicos: $TRIVY_UNIQ · con versión corregida disponible: $TRIVY_FIX"
    echo "- Secretos: ${TRIVY_SECRETS:-ninguno}"
    echo "- DB de Trivy: ${TRIVY_DB:-?} (los números cambian con la fecha de la base)"
    echo
    echo "## Trivy Operator (continuo)"
    echo '```'; echo "${OPERATOR_SUMMARY:-(no ejecutado)}"; echo '```'
    echo
    echo "## Falco: comportamiento normal vs. explotación"
    echo "| # | Escenario | Alertas de Falco | Archivo |"
    echo "|---|---|---|---|"
    local s id title
    for s in "${FALCO_SCENARIOS[@]}"; do
      IFS='|' read -r id title _ <<<"$s"
      echo "| $id | $title | ${FALCO_COUNT[$id]:-?} | falco-escenario-$id.log |"
    done
    echo
    echo "## Prometheus / Alertmanager"
    echo "- CPU de DVWA en reposo: $CPU_BASE cores · bajo estrés: $CPU_PEAK cores (umbral 0.5)"
    echo "- DVWAHighCPUUsage (partiendo de inactive): pending a los ${PROM_PEND}s, firing a los ${PROM_FIRE}s de iniciado el estrés"
    echo "- Archivos: prometheus-linea-de-tiempo.txt, prometheus-cpu-*.json, prometheus-alertas.json, alertmanager-alertas.json"
    echo
    echo "## Loki / Grafana"
    echo "- Líneas de Falco recuperadas desde Loki: $LOKI_LINES (loki-falco.json)"
    echo "- Datasources y dashboard provisionados: grafana.txt"
  } > "$f"
  fix_owner "$EV_DIR"
  log "Resumen en ${f#/lab/}"; cat "$f"
}

cmd_evidence() {
  need_cluster
  mkdir -p "$EV_DIR"
  ev_entorno
  ev_trivy_cli
  ev_falco
  ev_prometheus
  ev_loki_grafana
  ev_trivy_operator
  ev_resumen
}
