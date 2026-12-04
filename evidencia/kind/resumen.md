# Evidencia del laboratorio en kind — 2026-12-03

Generada con `lab evidence` (scripts/evidencia.sh). Entorno: ver `entorno.txt`.

## Trivy CLI (pre-deploy)
- Hallazgos (paquete+CVE): **1575** — CRITICAL=254 HIGH=551 LOW=116 MEDIUM=642 UNKNOWN=12
- CVE únicos: 439 · con versión corregida disponible: 1380
- Secretos: Asymmetric Private Key (HIGH) en /etc/ssl/private/ssl-cert-snakeoil.key
- DB de Trivy: 2026-12-03 13:06:23.121645681 +0000 UTC (los números cambian con la fecha de la base)

## Trivy Operator (continuo)
```
replicaset-dvwa-78855d88d-dvwa: {"criticalCount":254,"highCount":551,"lowCount":116,"mediumCount":642,"noneCount":0,"unknownCount":12}
```

## Falco: comportamiento normal vs. explotación
| # | Escenario | Alertas de Falco | Archivo |
|---|---|---|---|
| 1 | Navegación normal | 0 | falco-escenario-1.log |
| 2 | Uso legítimo del módulo ping | 1 | falco-escenario-2.log |
| 3 | Explotación: reconocimiento | 1 | falco-escenario-3.log |
| 4 | Explotación: búsqueda de credenciales | 2 | falco-escenario-4.log |
| 5 | Acceso administrativo con kubectl exec | 1 | falco-escenario-5.log |

## Prometheus / Alertmanager
- CPU de DVWA en reposo: 0.002 cores · bajo estrés: 1.816040668929814 cores (umbral 0.5)
- DVWAHighCPUUsage (partiendo de inactive): pending a los 101s, firing a los 161s de iniciado el estrés
- Archivos: prometheus-linea-de-tiempo.txt, prometheus-cpu-*.json, prometheus-alertas.json, alertmanager-alertas.json

## Loki / Grafana
- Líneas de Falco recuperadas desde Loki: 21 (loki-falco.json)
- Datasources y dashboard provisionados: grafana.txt
