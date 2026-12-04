#!/usr/bin/env bash
# Lógica del lab. Corre DENTRO del contenedor toolbox; no ejecutar directo en el host.
# Se invoca vía ./lab.sh (Linux/macOS) o .\lab.ps1 (Windows).
set -euo pipefail

CLUSTER=lab
cd /lab

# Versiones de charts fijadas (verificadas 2026-11-30)
INGRESS_NGINX_VERSION=4.15.1
TRIVY_OPERATOR_VERSION=0.38.1
FALCO_VERSION=9.1.0
KPS_VERSION=94.2.2
LOKI_STACK_VERSION=2.10.3
DVWA_IMAGE=vulnerables/web-dvwa:latest

log()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m%s\033[0m\n' "$*"; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

# En Linux los archivos creados desde el contenedor quedarían de root: devolverlos al dueño del repo.
fix_owner() { chown -R "$(stat -c %u:%g /lab)" "$@" 2>/dev/null || true; }

cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; }

need_cluster() {
  cluster_exists || die "El clúster '$CLUSTER' no existe. Corré primero: lab up cluster"
  if [ "$(docker inspect -f '{{.State.Running}}' "${CLUSTER}-control-plane" 2>/dev/null)" != "true" ]; then
    warn "El nodo ${CLUSTER}-control-plane estaba detenido; arrancándolo..."
    docker start "${CLUSTER}-control-plane" >/dev/null
    sleep 20
  fi
  # kubeconfig "interno": la toolbox está en la red docker "kind" y llega al API server por nombre.
  kind export kubeconfig --name "$CLUSTER" --internal >/dev/null 2>&1
}

# hi <release> <chart> <repo> <version> <namespace> [args extra de helm...]
hi() {
  local rel=$1 chart=$2 repo=$3 ver=$4 ns=$5; shift 5
  helm upgrade --install "$rel" "$chart" --repo "$repo" --version "$ver" \
    --namespace "$ns" --create-namespace "$@"
}

step_cluster() {
  if cluster_exists; then
    log "El clúster '$CLUSTER' ya existe"
  else
    log "Creando clúster kind '$CLUSTER' (un contenedor = un nodo Kubernetes completo)"
    kind create cluster --config cluster/kind-config.yaml --wait 3m
  fi
  need_cluster
  # kubeconfig para usar desde el host (kubectl/Lens/VS Code), por si se quiere.
  mkdir -p /lab/.kube
  kind get kubeconfig --name "$CLUSTER" > /lab/.kube/kubeconfig-host
  fix_owner /lab/.kube

  log "Ingress NGINX (IngressClass 'public')"
  hi ingress-nginx ingress-nginx https://kubernetes.github.io/ingress-nginx "$INGRESS_NGINX_VERSION" ingress-nginx \
    -f helm-values/ingress-nginx.yaml --wait --timeout 5m
}

step_dvwa() {
  log "DVWA (namespace apps)"
  kubectl create namespace apps --dry-run=client -o yaml | kubectl apply -f -
  kubectl apply -f manifest/dvwa.yaml
  kubectl -n apps rollout status deploy/dvwa --timeout=5m
}

step_trivy() {
  log "Trivy Operator (namespace trivy-system, escanea solo 'apps')"
  hi trivy-operator trivy-operator https://aquasecurity.github.io/helm-charts/ "$TRIVY_OPERATOR_VERSION" trivy-system \
    -f helm-values/trivy-operator.yaml --wait --timeout 5m
  echo "El VulnerabilityReport tarda varios minutos. Seguilo con: k get vulnerabilityreports -n apps -w"
}

step_falco() {
  log "Falco (namespace falco, driver modern_ebpf)"
  hi falco falco https://falcosecurity.github.io/charts "$FALCO_VERSION" falco \
    -f helm-values/falco.yaml --wait --timeout 10m
  dvwa_after_falco
}

# Falco arma el árbol de procesos (padre, abuelo...) siguiendo los fork/exec que ve desde que
# arranca. En kind corre anidado (otro PID namespace dentro del contenedor-nodo) y no logra
# reconstruir la ascendencia de procesos que YA existían: si los workers de Apache nacieron antes
# que Falco, la shell inyectada queda sin "proc.pname" y la regla "Run shell untrusted" no dispara.
# Solución: si DVWA arrancó antes que Falco, reiniciarlo para que Falco vea nacer sus procesos.
dvwa_after_falco() {
  local t_dvwa t_falco
  t_dvwa=$(kubectl get pods -n apps -l app=dvwa --field-selector=status.phase=Running \
             -o jsonpath='{.items[0].status.startTime}' 2>/dev/null || true)
  t_falco=$(kubectl get pods -n falco -l app.kubernetes.io/name=falco --field-selector=status.phase=Running \
             -o jsonpath='{.items[0].status.startTime}' 2>/dev/null || true)
  [ -n "$t_dvwa" ] && [ -n "$t_falco" ] || return 0
  if [[ "$t_dvwa" < "$t_falco" ]]; then
    warn "DVWA ($t_dvwa) arrancó antes que Falco ($t_falco): se reinicia para que Falco registre su árbol de procesos."
    kubectl -n apps rollout restart deploy/dvwa
    kubectl -n apps rollout status deploy/dvwa --timeout=5m
    sleep 15   # Apache + MariaDB terminan de iniciar (las probes son tcpSocket)
  fi
}

step_monitoring() {
  log "kube-prometheus-stack (namespace monitoring)"
  hi kube-prometheus-stack kube-prometheus-stack https://prometheus-community.github.io/helm-charts "$KPS_VERSION" monitoring \
    -f helm-values/kube-prometheus-stack.yaml --wait --timeout 15m
  log "Loki + Promtail (namespace monitoring)"
  hi loki loki-stack https://grafana.github.io/helm-charts "$LOKI_STACK_VERSION" monitoring \
    -f helm-values/loki-stack.yaml --wait --timeout 10m
  log "Reglas de alerta, dashboard e ingress de monitoreo"
  kubectl apply -f manifest/dvwa-alerts.yaml -f manifest/dvwa-dashboard.yaml -f manifest/monitoring-ingress.yaml
}

print_access() {
  cat <<'EOF'

==========================================================================
 Lab arriba. Si no lo hiciste, agregá al archivo hosts del SISTEMA HOST:
   127.0.0.1 dvwa.local grafana.local prometheus.local
     Linux:   /etc/hosts
     Windows: C:\Windows\System32\drivers\etc\hosts (como administrador)

 DVWA        http://dvwa.local:8080        admin / password
             (1ra vez: "Create / Reset Database", luego DVWA Security -> Low)
 Grafana     http://grafana.local:8080     admin / admin123
             Dashboard: http://grafana.local:8080/d/dvwa-defense-in-depth
 Prometheus  http://prometheus.local:8080
==========================================================================
EOF
}

cmd_up() {
  local target=${1:-all}
  case "$target" in
    cluster)    step_cluster ;;
    dvwa)       need_cluster; step_dvwa ;;
    trivy)      need_cluster; step_trivy ;;
    falco)      need_cluster; step_falco ;;
    monitoring) need_cluster; step_monitoring ;;
    all)        step_cluster; step_dvwa; step_trivy; step_falco; step_monitoring; print_access ;;
    *) die "Paso desconocido: $target (usar cluster|dvwa|trivy|falco|monitoring|all)" ;;
  esac
}

cmd_scan() {
  if [ "${1:-}" = "--save" ]; then
    local ts; ts=$(date +%Y%m%d-%H%M)
    log "Trivy CLI pre-deploy -> evidencia/dvwa-trivy-$ts.{json,txt}"
    trivy image --format json -o "evidencia/dvwa-trivy-$ts.json" "$DVWA_IMAGE"
    trivy convert --format table -o "evidencia/dvwa-trivy-$ts.txt" "evidencia/dvwa-trivy-$ts.json"
    fix_owner evidencia
    grep -E '^Total:|Secrets' "evidencia/dvwa-trivy-$ts.txt" || true
  else
    log "Trivy CLI pre-deploy sobre $DVWA_IMAGE (CRITICAL,HIGH)"
    trivy image --severity CRITICAL,HIGH "$DVWA_IMAGE"
  fi
}

cmd_status() {
  need_cluster
  log "Nodo";    kubectl get nodes -o wide
  log "Pods que NO están Running/Completed"
  kubectl get pods -A | grep -v -E 'Running|Completed' || true
  log "Ingress"; kubectl get ingress -A
  log "Releases de Helm"; helm list -A
}

cmd_down() {
  if [ "${1:-}" != "-y" ]; then
    read -r -p "Esto BORRA el clúster '$CLUSTER' completo (pods, reportes, métricas). ¿Seguro? [s/N] " a
    [[ "$a" =~ ^[sSyY]$ ]] || { echo "Cancelado."; exit 0; }
  fi
  kind delete cluster --name "$CLUSTER"
  rm -f /lab/.kube/kubeconfig-host
}

usage() {
  cat <<'EOF'
Uso: lab <comando> [opciones]

  up [paso]       Levanta el lab. Pasos (en orden): cluster, dvwa, trivy, falco, monitoring.
                  Sin paso = todo. Es idempotente: se puede volver a correr.
  status          Estado del nodo, pods con problemas, ingress y releases de Helm.
  scan [--save]   Trivy CLI pre-deploy sobre la imagen de DVWA (--save guarda en evidencia/).
  falco-logs      Sigue en vivo las alertas de Falco.
  falco-demo [n]  Ejecuta los escenarios de Falco (1 normal, 2 uso legítimo, 3-4 explotación,
                  5 kubectl exec) contra DVWA y muestra las alertas de cada uno. Sin n = todos.
  evidence        Genera toda la evidencia en evidencia/kind-AAAA-MM-DD/ (Trivy CLI y Operator,
                  Falco, Prometheus/Alertmanager, Loki/Grafana) con un resumen.md.
  shell           Shell interactiva con kubectl (alias k), helm, kind y trivy.
  down [-y]       Borra el clúster (pide confirmación salvo -y).
  help            Esta ayuda.
EOF
}

cmd=${1:-help}; [ $# -gt 0 ] && shift
case "$cmd" in
  up)         cmd_up "$@" ;;
  status)     cmd_status ;;
  scan)       cmd_scan "$@" ;;
  falco-logs) need_cluster; kubectl logs -n falco -l app.kubernetes.io/name=falco -c falco -f --tail=20 ;;
  falco-demo) need_cluster; source scripts/evidencia.sh; cmd_falco_demo "$@" ;;
  evidence)   source scripts/evidencia.sh; cmd_evidence ;;
  shell)      cluster_exists && need_cluster; exec bash ;;
  down)       cmd_down "$@" ;;
  help|-h|--help) usage ;;
  *) usage; exit 1 ;;
esac
