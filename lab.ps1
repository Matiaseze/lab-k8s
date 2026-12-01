# Lanzador para Windows (PowerShell). Único requisito: Docker Desktop (backend WSL2).
# Construye la imagen toolbox y ejecuta scripts/lab-inside.sh dentro de ella.
# Uso: powershell -ExecutionPolicy Bypass -File .\lab.ps1 help
Set-Location $PSScriptRoot

$Image = 'lab-k8s-toolbox:1'

docker build -q -t $Image toolbox | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Error "Fallo al construir la imagen toolbox (¿Docker Desktop está corriendo?)"; exit 1 }

# La toolbox se une a la red de kind para hablar con el API server por nombre.
# (Se consulta con "network ls" porque en PowerShell 5.1 el stderr de "inspect" corta el script.)
if (-not (docker network ls -q --filter 'name=^kind$')) { docker network create kind | Out-Null }

$tty = if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) { '-i' } else { '-it' }

docker run --rm $tty --network kind `
  -v /var/run/docker.sock:/var/run/docker.sock `
  -v lab-k8s-home:/root `
  -v "${PWD}:/lab" -w /lab `
  $Image bash scripts/lab-inside.sh @args
exit $LASTEXITCODE
