# Laboratorio: Defense in Depth en Kubernetes con Trivy, Falco y Prometheus/Grafana

**Materia:** Administración de Redes y Seguridad (UNPSJB)
**Aplicación víctima:** DVWA (Damn Vulnerable Web Application)

Este laboratorio aplica *Defense in Depth* a una aplicación deliberadamente vulnerable.
Usa tres capas de seguridad, y cada una actúa en un momento distinto del ciclo de vida:

| Capa | Herramienta | Momento | Qué ve |
|---|---|---|---|
| 1 | **Trivy** (CLI + Operator) | **Antes** de ejecutar | Vulnerabilidades conocidas (CVE) y secretos en la imagen |
| 2 | **Falco** (eBPF) | **Durante** la ejecución | Comportamiento anómalo a nivel kernel: procesos, archivos, red |
| 3 | **Prometheus + Grafana + Loki** | **Impacto** observable | Consumo de recursos, alertas y logs centralizados |

Corre en **Linux y Windows**. El único requisito es **Docker**.

> ⚠️ **Advertencia:** DVWA es vulnerable a propósito. El lab la publica solo en `127.0.0.1`,
> nunca en la red local. No exponer a Internet ni a redes compartidas.

---

## 1. Cómo funciona (arquitectura multiplataforma)

```
  Host (Linux / Windows) ── solo necesita Docker
  │
  ├── contenedor "lab-control-plane"   ← TODO el clúster Kubernetes (kind)
  │     ├── ingress-nginx     (IngressClass "public", puertos 80/443 → 127.0.0.1 del host)
  │     ├── apps/            DVWA
  │     ├── trivy-system/    Trivy Operator
  │     ├── falco/           Falco (DaemonSet, modern_ebpf)
  │     └── monitoring/      Prometheus, Alertmanager, Grafana, Loki, Promtail
  │
  └── contenedor "toolbox" (efímero)   ← kubectl, helm, kind, trivy, docker CLI
        lo lanzan ./lab.sh o .\lab.ps1 y se borra al terminar cada comando
```

- **[kind](https://kind.sigs.k8s.io/)** (*Kubernetes IN Docker*) corre un nodo completo
  de Kubernetes dentro de un solo contenedor. El nodo usa containerd adentro, igual que un
  nodo real.
- La **toolbox** trae todas las herramientas con versiones fijas. Por eso no hay que
  instalar kubectl, Helm ni Trivy en el host, y el lab se comporta igual en cualquier
  sistema operativo.
- Todas las herramientas de seguridad se instalan con **Helm charts** y versiones fijas
  (`helm-values/`). Así se instala tooling de seguridad en clústeres productivos.

> **¿Por qué no un único contenedor?** Técnicamente se podría meter todo en un contenedor
> con Docker-in-Docker, pero no aporta nada y complica la depuración. Falco igual tiene que
> ver el kernel del host. La separación actual mantiene el clúster en un contenedor
> persistente y las herramientas en uno desechable.

## 2. Requisitos

| Plataforma | Qué instalar | Notas |
|---|---|---|
| **Linux** (x86_64) | Docker Engine | Opción recomendada. El usuario tiene que poder usar `docker` (grupo `docker`). |
| **Windows 10/11** | Docker Desktop con backend **WSL2** | El kernel de WSL2 trae BTF, que Falco necesita. |

macOS no está soportado: la imagen `vulnerables/web-dvwa` existe solo para amd64.

Recursos que hay que asignarle a Docker: **4 CPU, 8 GB de RAM y ~20 GB de disco**, como
mínimo. En Windows, con WSL2, Docker usa por defecto el 50 % de la RAM; si hace falta, se
ajusta en `%USERPROFILE%\.wslconfig`.

Los **puertos 80 y 443 de localhost** tienen que estar libres (sin Apache, IIS, otro
Ingress, etc.).

## 3. Inicio rápido

**1. Levantar todo.** La primera vez tarda 10–20 minutos, porque descarga imágenes.

```bash
# Linux (o Git Bash en Windows)
./lab.sh up
```
```powershell
# Windows (PowerShell)
powershell -ExecutionPolicy Bypass -File .\lab.ps1 up
```

También se puede ir **paso a paso**, en este orden: `up cluster`, `up dvwa`, `up trivy`,
`up falco`, `up monitoring`. Todos los pasos son idempotentes: si uno falla, se vuelve a
correr.

**2. Configurar el archivo hosts** del sistema (una sola vez):

```
127.0.0.1 dvwa.local grafana.local prometheus.local
```
- Linux: `/etc/hosts`, editado con `sudo`
- Windows: `C:\Windows\System32\drivers\etc\hosts`, con el Bloc de notas abierto **como administrador**

**3. Abrir los servicios:**

| Servicio | URL | Credenciales |
|---|---|---|
| DVWA | http://dvwa.local | `admin` / `password` |
| Grafana | http://grafana.local | `admin` / `admin123` |
| Dashboard del lab | http://grafana.local/d/dvwa-defense-in-depth | |
| Prometheus | http://prometheus.local | sin login |

La primera vez que entres a DVWA: **Create / Reset Database**, volver a loguearse y después
**DVWA Security → Low**.

### Comandos del lab

En los ejemplos se usa `./lab.sh`. En Windows es `powershell -ExecutionPolicy Bypass -File .\lab.ps1 <comando>`.

| Comando | Qué hace |
|---|---|
| `./lab.sh up [paso]` | Levanta el lab completo o un paso (`cluster`, `dvwa`, `trivy`, `falco`, `monitoring`) |
| `./lab.sh status` | Muestra el nodo, los pods con problemas, los Ingress y los releases de Helm |
| `./lab.sh scan [--save]` | Corre Trivy CLI sobre la imagen de DVWA. Con `--save` guarda el resultado en `evidencia/` |
| `./lab.sh falco-logs` | Muestra en vivo las alertas de Falco |
| `./lab.sh shell` | Abre una shell con `kubectl` (alias `k`), `helm`, `kind` y `trivy` |
| `./lab.sh down` | **Borra** el clúster (pide confirmación) |

El guion de la demo está en [`comandos.txt`](comandos.txt). Esos comandos se corren dentro de
`./lab.sh shell`.

Si querés usar `kubectl` o Lens **desde el host**, `up cluster` genera
`.kube/kubeconfig-host`. Usalo con `kubectl --kubeconfig .kube/kubeconfig-host get pods -A`.

## 4. Aplicación víctima: DVWA

- Deployment, Service (ClusterIP) e Ingress en el namespace `apps` ([`manifest/dvwa.yaml`](manifest/dvwa.yaml)).
- Imagen: `vulnerables/web-dvwa:latest`.
- Recursos: requests `cpu=250m` / `mem=256Mi`, limit `mem=1Gi`. **No tiene límite de CPU, a
  propósito**: así se puede demostrar consumo elevado sin que Kubernetes lo limite.
- Las probes usan `tcpSocket`, no HTTP, porque DVWA redirige hasta que se inicializa su base de datos.
- El nivel de seguridad de DVWA va en **Low** para poder explotar las vulnerabilidades,
  sobre todo Command Injection.

## 5. Capa 1: Trivy (análisis de vulnerabilidades)

Trivy se usa de dos formas, que corresponden a dos momentos del ciclo de vida.

**a) Trivy CLI: escaneo pre-deploy (*shift-left security*)**
- Trivy v0.74.0, incluido en la toolbox: `./lab.sh scan`.
- Escanea la imagen **antes** de que llegue al clúster.
- Resultado de referencia (DB de agosto de 2026): **805 vulnerabilidades (254 CRITICAL,
  551 HIGH)** en la imagen base Debian 9.5, más un secreto detectado (el certificado SSL
  *snakeoil* embebido). Los números varían según la fecha de la base de datos de Trivy.

**b) Trivy Operator: escaneo continuo dentro del clúster**
- Chart `aqua/trivy-operator`, namespace `trivy-system`. Valores en [`helm-values/trivy-operator.yaml`](helm-values/trivy-operator.yaml).
- Detecta workloads, crea Jobs de escaneo y guarda el resultado como un CRD
  **`VulnerabilityReport`**. Es un recurso nativo de Kubernetes y se consulta como cualquier
  otro: `k get vulnerabilityreports -n apps`.
- Configuración clave para un nodo chico. Sin ella, los Jobs vencen y no se genera ningún reporte:

  | Valor | Para qué |
  |---|---|
  | `targetNamespaces: apps` | Escanea solo el namespace de DVWA (es una clave de **primer nivel** del chart) |
  | `operator.scanJobTimeout: 20m`, `trivy.timeout: 15m0s` | Más tiempo por escaneo |
  | `operator.scanJobsConcurrentLimit: 1` | Un escaneo a la vez |
  | `trivy.dbRepository` / `javaDbRepository: mirror.gcr.io/...` | Evita el rate-limit de ghcr.io |
  | `trivy.resources.limits.memory: 2Gi` | Evita que el escaneo muera por falta de memoria (OOM) |

## 6. Capa 2: Falco (detección de intrusiones en runtime)

- Chart `falcosecurity/falco` **9.1.0** (Falco 0.44.1), namespace `falco`. Se despliega como
  DaemonSet, con un pod por nodo. Valores en [`helm-values/falco.yaml`](helm-values/falco.yaml).
- **Driver `modern_ebpf`.** Captura las syscalls a nivel de kernel sin compilar ni cargar un
  módulo. Necesita que el kernel del host de Docker tenga BTF (`/sys/kernel/btf/vmlinux`), y
  lo tienen los kernels de Linux modernos, WSL2 y Docker Desktop. Corre con capabilities
  acotadas, no como contenedor privilegiado completo.
- **Plugin `container` (0.7.1).** Se conecta al socket del runtime y le agrega a cada evento el
  pod, el namespace y el contenedor. En kind se usa el socket estándar de containerd. En
  MicroK8s hay que apuntarlo a la ruta propia del snap (ver la sección 10).
- **Metadata de Kubernetes en modo liviano.** Sale de las anotaciones del runtime, sin el
  componente `k8s-metacollector`.
- **Funcionamiento.** Falco compara continuamente las syscalls contra un set de reglas
  (`falco_rules.yaml`) y emite alertas con severidad: Notice, Warning, Critical o Emergency.

**Flujo de ataque que se detecta en la demo:**
```
Usuario explota "Command Injection" de DVWA desde el navegador
  → Apache (www-data) ejecuta PHP
  → PHP invoca exec()/system() con el comando inyectado (ej. "127.0.0.1 && id")
  → aparece un proceso hijo "sh" de Apache
  → Falco dispara "Shell spawned by untrusted binary" (un servidor web nunca debería abrir una shell)
  → el evento llega enriquecido: container_name=dvwa, k8s_pod_name, k8s_ns_name=apps
```

## 7. Capa 3: Prometheus + Grafana (monitoreo, observabilidad y alertas)

Un solo release de Helm, `prometheus-community/kube-prometheus-stack`, en el namespace
`monitoring`, con valores en [`helm-values/kube-prometheus-stack.yaml`](helm-values/kube-prometheus-stack.yaml).
El chart despliega, mediante Prometheus Operator:
- **Prometheus**, con retención de 6 h
- **Alertmanager**
- **Grafana**
- **kube-state-metrics** y **node-exporter**

Las métricas de CPU y memoria por contenedor salen de **cAdvisor**, que expone el kubelet.

> El release **tiene que llamarse `kube-prometheus-stack`**. La regla de alerta se descubre por
> la label `release: kube-prometheus-stack`, y los Ingress apuntan a los Services que llevan ese prefijo.

**Reglas de alerta propias** (`PrometheusRule`, en [`manifest/dvwa-alerts.yaml`](manifest/dvwa-alerts.yaml)):
- **DVWAHighCPUUsage**: el pod de DVWA usa más de 0.5 cores durante 1 minuto seguido. El
  umbral es el doble del request de 250m, así que indica una anomalía clara.
  ```
  sum(rate(container_cpu_usage_seconds_total{namespace="apps", pod=~"dvwa-.*", container="dvwa"}[2m])) by (pod) > 0.5
  ```
- **DVWAHighMemoryUsage**: el *working set* supera 800Mi (el límite del contenedor es 1Gi).

**Flujo de estrés que se detecta en la demo.** Se generan 2 procesos en *busy-loop* dentro de
DVWA con `kubectl exec`. Prometheus scrapea el aumento cada 30 s. La alerta pasa a
**pending**, al minuto pasa a **firing**, Alertmanager la marca como **active** y aparece en
el dashboard de Grafana.

## 8. Logs centralizados: Loki + Promtail, y el dashboard

- Chart `grafana/loki-stack`, release `loki`, namespace `monitoring`. Valores en [`helm-values/loki-stack.yaml`](helm-values/loki-stack.yaml).
  - **Loki** corre en modo single-binary y **sin persistencia**, porque el lab es de corta duración.
  - **Promtail** es un DaemonSet: lee los logs de todos los pods, incluido Falco, y los envía
    a Loki etiquetados por namespace, pod y contenedor.
  - Se registra solo en Grafana como datasource (uid `loki`), mediante el sidecar que busca
    ConfigMaps etiquetados.
- **Dashboard "DVWA - Defense in Depth"**, provisionado como código ([`manifest/dvwa-dashboard.yaml`](manifest/dvwa-dashboard.yaml)). Tiene 4 paneles:
  1. CPU del pod de DVWA, con una línea de umbral en 0.5 cores
  2. Memoria del pod de DVWA, con una línea de umbral en 800Mi
  3. Tabla de alertas activas (`ALERTS{alertname=~"DVWA.*"}`)
  4. Logs de Falco en vivo vía Loki, sin el ruido de falsos positivos conocidos

## 9. Problemas conocidos

| Síntoma | Causa / solución |
|---|---|
| Windows: `.\lab.ps1` no está firmado / no se puede ejecutar | Lanzarlo con `powershell -ExecutionPolicy Bypass -File .\lab.ps1 ...` |
| `$'\r': command not found` | El repo se clonó con finales de línea CRLF. `.gitattributes` lo evita en clones nuevos. Si ya pasó: `git rm --cached -r . && git reset --hard` |
| `up cluster` falla con "port is already allocated" | Algo ocupa el 80 o el 443 de localhost (IIS, Apache, otro Ingress, un contenedor). Liberarlo y reintentar |
| `dvwa.local` no resuelve | Falta la línea en el archivo hosts **del host**, no en el de la toolbox |
| Después de reiniciar la PC, el clúster no responde | Arrancar Docker. `./lab.sh status` arranca solo el nodo si estaba detenido (`docker start lab-control-plane`) |
| No aparece ningún `VulnerabilityReport` | Hay que esperar: tarda varios minutos (`k get jobs -n trivy-system`). Si no aparece, el escaneo CLI (`./lab.sh scan`) cubre el caso |
| Las alertas de Falco llegan sin pod/namespace | El plugin `container` no encuentra el socket del runtime. En MicroK8s falta `helm-values/falco-microk8s.yaml` |
| Falco no arranca (`CrashLoopBackOff`, error de eBPF/BTF) | El kernel del host de Docker no tiene BTF o es muy viejo. Actualizar Docker Desktop o el kernel |
| El panel de logs de Falco aparece vacío | Revisar que el datasource Loki tenga uid `loki` y que **no** sea el datasource por defecto (lo fija `loki-stack.yaml`) |

> Nota: el proyecto `ingress-nginx` dejó de recibir mantenimiento activo en 2026. Para un lab
> local no importa, pero en producción convendría migrar a Gateway API u otro controlador.

## 10. Alternativa: MicroK8s nativo (Linux)

El lab se armó originalmente sobre **MicroK8s v1.29 en Pop!_OS**, y sigue siendo una opción
válida en Linux. Los manifiestos y los values son los mismos:

```bash
sudo snap install microk8s --classic --channel=1.29/stable
sudo usermod -aG microk8s $USER && newgrp microk8s
microk8s enable dns hostpath-storage ingress registry helm3
alias k='microk8s kubectl'; alias helm='microk8s helm3'

k create ns apps && k apply -f manifest/dvwa.yaml
helm upgrade --install trivy-operator trivy-operator --repo https://aquasecurity.github.io/helm-charts/ \
  --version 0.38.1 -n trivy-system --create-namespace -f helm-values/trivy-operator.yaml
helm upgrade --install falco falco --repo https://falcosecurity.github.io/charts --version 9.1.0 \
  -n falco --create-namespace -f helm-values/falco.yaml -f helm-values/falco-microk8s.yaml
helm upgrade --install kube-prometheus-stack kube-prometheus-stack \
  --repo https://prometheus-community.github.io/helm-charts --version 94.2.2 \
  -n monitoring --create-namespace -f helm-values/kube-prometheus-stack.yaml
helm upgrade --install loki loki-stack --repo https://grafana.github.io/helm-charts --version 2.10.3 \
  -n monitoring -f helm-values/loki-stack.yaml
k apply -f manifest/dvwa-alerts.yaml -f manifest/dvwa-dashboard.yaml -f manifest/monitoring-ingress.yaml
```

Particularidades de MicroK8s:
- **No** se instala `ingress-nginx`: el addon `ingress` ya trae la IngressClass `public`.
- El socket de containerd está en `/var/snap/microk8s/common/run/containerd.sock`. Por eso
  hace falta `falco-microk8s.yaml`.
- **IP por DHCP:** si cambia la IP de la máquina, `k logs` y `k exec` fallan con x509 porque
  el certificado del kubelet es para la IP anterior. Solución puntual:
  `sudo microk8s refresh-certs --cert server.crt && microk8s stop && microk8s start`.
  Solución de fondo: IP fija o reserva DHCP en el router.
- Si usás VS Code, que sea el `.deb` nativo y no el Flatpak: la terminal del Flatpak corre en
  sandbox y no ve `microk8s` ni puede usar `sudo`.

## 11. Estructura del repositorio

```
lab.sh / lab.ps1          lanzadores (Linux / Windows): construyen la toolbox y la ejecutan
toolbox/Dockerfile        imagen con kubectl, helm, kind, trivy, docker CLI (versiones fijas)
scripts/lab-inside.sh     lógica del lab (corre dentro de la toolbox)
cluster/kind-config.yaml  clúster kind de 1 nodo, puertos 80/443 en 127.0.0.1
helm-values/              values de cada chart (ingress-nginx, trivy-operator, falco, kube-prometheus-stack, loki-stack)
manifest/                 manifiestos propios: DVWA, PrometheusRule, dashboard, Ingress de monitoreo
evidencia/                salidas de la demo original
comandos.txt              guion de la demo y credenciales
```

## 12. Resumen del argumento "Defense in Depth"

Cada herramienta cubre una etapa distinta y **ninguna cubre la de las otras**:
- **Trivy** actúa **antes** de ejecutar: encuentra vulnerabilidades conocidas en la imagen,
  tanto antes del deploy como de forma continua.
- **Falco** actúa **durante** la ejecución: detecta comportamiento anómalo a nivel de sistema
  operativo y kernel.
- **Prometheus/Grafana** muestran las **consecuencias**: consumo de recursos, salud del
  sistema y alertas.

**Limitación reconocida:** ninguna de las tres capas ve la capa de aplicación (SQLi, XSS).
Para eso hace falta una capa adicional tipo **WAF**, por ejemplo ModSecurity + OWASP CRS
delante del Ingress. Es el próximo paso natural de esta estrategia.

## 13. Evidencia recolectada (`evidencia/`)

Se recolectó en el entorno original (MicroK8s). Con `./lab.sh scan --save` se puede generar
un escaneo nuevo con fecha.

| Archivo | Contenido |
|---|---|
| `dvwa-trivy.txt` / `.json` | Escaneo CLI pre-deploy |
| `dvwa-trivy-operator-report.yaml` + `summary.txt` | VulnerabilityReport del operator |
| `dvwa-falco-detection.log` + `summary.txt` | Detección de Falco en una prueba controlada (`kubectl exec`) |
| `dvwa-falco-real-attack.log` + `summary.txt` | Detección de Falco de la explotación real desde el navegador |
| `dvwa-prometheus-alert.json` + `summary.txt` | Alerta de Prometheus/Alertmanager disparada por estrés de CPU |
