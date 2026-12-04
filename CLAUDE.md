# CLAUDE.md — Lab K8s "Defense in Depth" (UNPSJB, Adm. de Redes y Seguridad)

Responder siempre en **español**. Para archivos/manifiestos: dar el **contenido completo con
ruta exacta**, no diffs. **Antes de correr algo irreversible** (`lab down`, `helm uninstall`,
borrar namespaces/volúmenes, `refresh-certs`, editar hosts, `wsl --shutdown`) explicarlo y
pedir OK. Presentación: `presentacion/defense-in-depth-k8s.pptx` (19 slides; la versión previa
está en git). Editarla solo si se pide, desempaquetando el XML (no regenerarla) para conservar
su diseño y notas del orador; PowerPoint guarda las notas con comillas literales (sin `&apos;`).
Vocabulario fijado por la mesa: Trivy **identifica**, Falco **detecta**, Prometheus **monitorea**;
ninguna bloquea. Informe para la mesa: `presentacion/informe-defense-in-depth-k8s.docx` (+ PDF).

## Qué es
Defense in Depth sobre DVWA (app vulnerable a propósito):
- **Trivy** → ANTES: CLI pre-deploy + Trivy Operator continuo (VulnerabilityReport).
- **Falco** → DURANTE: syscalls vía eBPF (modern_ebpf). Reglas que disparan en la demo:
  "Run shell untrusted" (output "Shell spawned by untrusted binary"), "Search Private Keys or
  Passwords" y "Terminal shell in container".
- **Prometheus/Grafana + Loki** → IMPACTO: alertas DVWAHighCPUUsage/DVWAHighMemoryUsage, dashboard
  "DVWA - Defense in Depth" (4 paneles), logs de Falco en Grafana.
Doc para humanos: `README.md`. Guion de la demo: `comandos.txt`.

## Observaciones del profesor (2026-12) — guían todo el trabajo restante
1. Diferenciar funciones y **limitaciones** de cada herramienta (Trivy no bloquea; alerta de
   Falco ≠ intrusión; CPU alta ≠ ataque) y cómo se complementan.
2. Demos ligadas a escenarios: **normal vs. explotación**, qué eventos ve Falco y por qué
   dispara; medidas de **prevención/limitación** además de detección.
3. Verificar todo en kind (no MicroK8s) y tener evidencia de respaldo.
4. Informe con estructura académica (intro, objetivos, marco teórico, estado del arte,
   selección de herramientas, diseño, implementación, experimentación, limitaciones,
   conclusiones, bibliografía).
5. Preparar la defensa de los fundamentos internos. **NO agregar herramientas ni ampliar el lab.**

## Decisión de plataforma (2026-11-30)
El lab pasó de MicroK8s/Pop!_OS a **multiplataforma con kind sobre Docker**: un contenedor
(`lab-control-plane`) es el clúster completo; una imagen **toolbox** efímera trae kubectl,
helm, kind, trivy y docker CLI. Único requisito del host: Docker. Plataformas: Linux y Windows.
MicroK8s queda documentado como alternativa en README §10 (mismos manifiestos/values +
`helm-values/falco-microk8s.yaml`).

## Cómo se opera
- Windows: `powershell -ExecutionPolicy Bypass -File .\lab.ps1 <cmd>`
- Linux/Git Bash: `./lab.sh <cmd>`
- Comandos (`scripts/lab-inside.sh`): `up [cluster|dvwa|trivy|falco|monitoring|all]`, `status`,
  `scan [--save]`, `falco-logs`, `falco-demo [n]`, `evidence`, `shell`, `down [-y]`, `help`.
  Todo `up` es idempotente.
- `falco-demo`/`evidence` viven en `scripts/evidencia.sh` (5 escenarios en `FALCO_SCENARIOS`) y
  usan `scripts/dvwa.sh` (curl contra `http://lab-control-plane` con `Host: dvwa.local`, desde la
  red docker `kind`: ahí el nodo escucha en el 80, el 8080 es solo del host).
- Para comandos sueltos de kubectl desde el agente (no interactivo): escribir un script `.sh` en el
  repo o scratchpad y correrlo con
  `docker run --rm --network kind -v /var/run/docker.sock:/var/run/docker.sock -v lab-k8s-home:/root -v "<repo>:/lab" -w /lab lab-k8s-toolbox:1 bash <script>`
  (el kubeconfig interno vive en el volumen `lab-k8s-home`; si no, `kind export kubeconfig --name lab --internal`).
  Para lo que tarda (`evidence`), lanzarlo así en background, no vía `lab.ps1`.
  Alternativa desde el host: `kubectl --kubeconfig .kube/kubeconfig-host ...`.

## Estructura
```
lab.sh / lab.ps1          lanzadores (crean red docker "kind", build toolbox, docker run)
toolbox/Dockerfile        kubectl v1.35.8, helm 3.19.0, kind v0.33.0, trivy 0.74.0, docker 28.5.1
scripts/lab-inside.sh     lógica (versiones de charts fijadas arriba del archivo)
scripts/dvwa.sh           cliente HTTP de DVWA (setup DB, login, Low, Command Injection)
scripts/evidencia.sh      falco-demo y evidence (sin pipefail a propósito: SIGPIPE de head)
cluster/kind-config.yaml  nodo kindest/node:v1.35.8 (digest fijado), 8080/8443 -> 127.0.0.1
helm-values/              ingress-nginx, trivy-operator, falco, falco-microk8s, kube-prometheus-stack, loki-stack
manifest/                 dvwa.yaml, dvwa-alerts.yaml, dvwa-dashboard.yaml, monitoring-ingress.yaml
evidencia/kind-2026-12-03/  evidencia en kind (lab evidence) con resumen.md
evidencia/microk8s-2026-08/ evidencia original (MicroK8s, ago-oct 2026). No pisar
presentacion/             pptx, backup original, informe .docx/.pdf
.gitattributes            *.sh con LF obligatorio (si no, bash falla en Windows)
```
Repo en git (rama main). Commit/push solo si el usuario lo pide.

## Releases (nombre — chart@versión — namespace)
| Release | Chart | NS | Notas clave |
|---|---|---|---|
| ingress-nginx | ingress-nginx@4.15.1 | ingress-nginx | solo kind; IngressClass **`public`** (como MicroK8s), hostPort 80/443 del nodo |
| trivy-operator | aqua/trivy-operator@0.38.1 | trivy-system | `targetNamespaces: apps` es clave de **primer nivel** (no `operator.`); timeouts 20m/15m0s, concurrencia 1, 2Gi. **No** sobreescribir `trivy.dbRepository` (el chart ya usa `dbRegistry: mirror.gcr.io` + `dbRepository: aquasec/trivy-db`; poner la ruta completa la duplica → MANIFEST_UNKNOWN, sin reportes) |
| falco | falcosecurity/falco@9.1.0 (Falco 0.44.1) | falco | modern_ebpf, tty, sin metacollector; plugin container 0.7.1 vía `collectors.containerEngine.engines.cri.sockets` |
| kube-prometheus-stack | prometheus-community/kube-prometheus-stack@94.2.2 | monitoring | **release name fijo**; retención 6h; admin123; etcd/scheduler/controller-manager/kube-proxy deshabilitados |
| loki | grafana/loki-stack@2.10.3 (deprecado) | monitoring | `loki.isDefault: false` + `loki.datasource.uid: loki` (ambos obligatorios) |
| (kubectl apply) | manifest/* | apps, monitoring | después de kube-prometheus-stack y loki |

Hosts (en el archivo hosts del HOST): `127.0.0.1 dvwa.local grafana.local prometheus.local`.
URLs: `http://dvwa.local:8080`, `http://grafana.local:8080`, `http://prometheus.local:8080`.
Credenciales: DVWA admin/password (1ra vez Create/Reset DB, luego Security Low), Grafana admin/admin123.

## Estado de verificación
- ✅ (2026-11-30, Windows 11 + Docker Desktop 28.5.1/WSL2 6.6.87.2) toolbox, `lab.ps1` y `lab.sh`.
- ✅ (2026-12-03) `up` completo en kind; los 5 escenarios de Falco funcionan (modern BPF probe,
  plugin container con pod/namespace); `lab evidence` → `evidencia/kind-2026-12-03/`.
- ⏳ Sin probar: Linux nativo con kind.
- macOS: fuera de alcance por decisión del usuario (DVWA es solo amd64). No invertir tiempo ahí.

## Trampas conocidas
### Generales
- **ingressClassName es `public`** en todas las plataformas (en kind se nombra así a propósito).
- **Trivy Operator en nodo chico**: sin el tuning, los jobs vencen (deadline 5m) y no hay
  VulnerabilityReport. Si se complica, el escaneo CLI ya cubre el caso: no clavarse.
- **Probes de DVWA por tcpSocket**: con HTTP fallan (DVWA redirige hasta inicializar la DB).
- **Limpieza tras el estrés de CPU**: correr siempre el `pkill` de `comandos.txt`.
- **ingress-nginx admission webhook**: el Ingress de DVWA solo se puede aplicar con el controller
  listo (por eso `up cluster` instala ingress-nginx con `--wait`).
- Los conteos de Trivy dependen de la fecha de la DB: van a variar (ver `resumen.md`).
- **Falco y el uso legítimo**: el ping normal de DVWA (`127.0.0.1`) YA dispara "Shell spawned by
  untrusted binary" (DVWA usa shell_exec). El ataque se distingue en `command=`. Es material
  para el argumento "alerta ≠ intrusión", no un bug.

### kind / Docker (plataforma actual)
- Puertos **8080/8443** de localhost (80/443 los ocupa el stack `kb-dgr` del usuario, otro
  proyecto: no tocarlo). Publicados SOLO en 127.0.0.1 (DVWA no a la LAN).
- **DVWA OOMKilled**: containerd en kind da `nofile`≈2^31 y el MariaDB viejo reserva memoria por
  fd. Arreglo en `manifest/dvwa.yaml`: `command: ["/bin/sh","-c","ulimit -n 65536 && exec /main.sh"]`.
- **Falco no ve la ascendencia de procesos preexistentes** (corre anidado: otro PID namespace).
  Si DVWA arrancó antes que Falco, "Run shell untrusted" NO dispara (pname vacío). `dvwa_after_falco`
  (en `lab-inside.sh`) reinicia DVWA en `up falco`, `falco-demo` y `evidence`.
- Falco ve TODO el kernel de la VM de Docker Desktop: aparecen alertas de buildkit/dockerd.
  Filtrar por `k8s_ns_name=apps`.
- `kubectl exec` sin TTY real no dispara "Terminal shell in container": en scripts usar
  `script -qec "kubectl exec -it ..." /dev/null`.
- Falco depende del kernel del host de Docker (BTF). WSL2 6.6 lo tiene (verificado).
- Windows PowerShell 5.1: no usar `ErrorActionPreference=Stop` con comandos nativos que escriben
  stderr (corta el script); ExecutionPolicy obliga a `-ExecutionPolicy Bypass`.
- Git Bash: `MSYS_NO_PATHCONV=1` (ya en `lab.sh`) o rompe `-v /var/run/docker.sock`.
- Tras reiniciar Docker, si el nodo quedó detenido: `docker start lab-control-plane` (lo hace `need_cluster`).

### MicroK8s nativo (alternativa)
- **IP por DHCP / cert del kubelet**: cambio de IP → `k logs/exec` x509. Puntual:
  `sudo microk8s refresh-certs --cert server.crt` + `microk8s stop && microk8s start`. De fondo:
  IP fija/reserva DHCP.
- **Socket containerd no estándar**: `/var/snap/microk8s/common/run/containerd.sock` → usar
  `helm-values/falco-microk8s.yaml` o las alertas llegan sin pod/namespace.
- No instalar ingress-nginx (el addon `ingress` ya trae la clase `public`).
- **VS Code nativo (.deb)**, NO Flatpak: la terminal Flatpak no ve `microk8s` ni puede `sudo`.
