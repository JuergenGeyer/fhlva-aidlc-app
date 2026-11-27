@echo off
rem =============================================================================
rem deploy-minikube.cmd - Deploy Beer Tracker to a local minikube cluster (Windows)
rem
rem Usage:
rem   scripts\deploy-minikube.cmd [--help]
rem
rem Prerequisites:
rem   - minikube running (minikube-start.cmd)
rem   - kubectl configured for minikube
rem   - helm >= 3.10
rem   - .env file at repo root (copy from .env.example and fill values)
rem
rem This script is idempotent - safe to re-run.
rem =============================================================================
setlocal

rem Repo root = parent folder of this script's folder
for %%I in ("%~dp0..") do set "REPO_ROOT=%%~fI"
set "NAMESPACE=beer-tracker"
set "RELEASE=beer-tracker"
set "CHART=%REPO_ROOT%\charts\beer-tracker"

rem --- Help -------------------------------------------------------------------
if /i "%~1"=="--help" goto :help
if /i "%~1"=="-h" goto :help

rem --- Check minikube is running -----------------------------------------------
echo Checking minikube status...
minikube status --format="{{.Host}}" 2>nul | findstr /c:"Running" >nul
if errorlevel 1 (
  echo ERROR: minikube is not running. Start it with: minikube-start.cmd 1>&2
  exit /b 1
)

rem --- Load .env ---------------------------------------------------------------
if not exist "%REPO_ROOT%\.env" (
  echo ERROR: .env file not found at %REPO_ROOT%\.env 1>&2
  echo        Copy .env.example to .env and fill in your values. 1>&2
  exit /b 1
)
rem Reads KEY=VALUE lines, skips lines starting with #, strips surrounding quotes.
for /f "usebackq eol=# tokens=1,* delims==" %%A in ("%REPO_ROOT%\.env") do set "%%A=%%~B"

rem Validate required variables
if not defined POSTGRES_PASSWORD (
  echo ERROR: POSTGRES_PASSWORD is not set in .env 1>&2
  exit /b 1
)
if not defined INTERNAL_API_KEY (
  echo ERROR: INTERNAL_API_KEY is not set in .env 1>&2
  exit /b 1
)
if not defined AUTH_RSA_KEY_PATH (
  echo ERROR: AUTH_RSA_KEY_PATH is not set in .env 1>&2
  exit /b 1
)

rem Resolve the RSA key path: relative to repo root, then as given, then the default.
set "KEY_PATH=%AUTH_RSA_KEY_PATH:/=\%"
if "%KEY_PATH:~0,2%"==".\" set "KEY_PATH=%KEY_PATH:~2%"
if exist "%REPO_ROOT%\%KEY_PATH%" (
  set "RSA_KEY_ABS=%REPO_ROOT%\%KEY_PATH%"
) else if exist "%KEY_PATH%" (
  set "RSA_KEY_ABS=%KEY_PATH%"
) else (
  set "RSA_KEY_ABS=%REPO_ROOT%\secrets\auth-rs256-private-key.pem"
)

if not exist "%RSA_KEY_ABS%" (
  echo ERROR: RSA private key not found at %RSA_KEY_ABS% 1>&2
  echo        Generate with: openssl genrsa -out secrets\auth-rs256-private-key.pem 2048 1>&2
  exit /b 1
)

rem --- Enable ingress addon ----------------------------------------------------
echo Enabling minikube ingress addon...
minikube addons enable ingress || goto :fail

rem --- Build images directly into minikube -------------------------------------
echo Building Docker images...
for %%S in (auth-service beer-tracking-service health-notification-service statistics-service) do (
  echo   Building %%S...
  minikube image build -t %%S:latest "%REPO_ROOT%\services\%%S" || goto :fail
)
echo   Building frontend...
minikube image build -t frontend:latest "%REPO_ROOT%\frontend" || goto :fail

rem --- Create namespace --------------------------------------------------------
kubectl create namespace %NAMESPACE% --dry-run=client -o yaml | kubectl apply -f - || goto :fail
kubectl label namespace %NAMESPACE% app.kubernetes.io/managed-by=Helm --overwrite || goto :fail
kubectl annotate namespace %NAMESPACE% meta.helm.sh/release-name=%RELEASE% meta.helm.sh/release-namespace=%NAMESPACE% --overwrite || goto :fail

rem --- Create Kubernetes Secrets -----------------------------------------------
echo Creating Kubernetes Secrets...
rem Same name and keys as deploy-azure.sh: the charts consume this Secret via envFrom.
rem The key is read with --from-file because cmd cannot pass a multi-line value as a literal.
kubectl create secret generic beer-tracker-secrets ^
  --namespace=%NAMESPACE% ^
  "--from-file=auth-rs256-private-key=%RSA_KEY_ABS%" ^
  "--from-literal=SPRING_DATASOURCE_PASSWORD=%POSTGRES_PASSWORD%" ^
  "--from-literal=INTERNAL_API_KEY=%INTERNAL_API_KEY%" ^
  --dry-run=client -o yaml | kubectl apply -f - || goto :fail

rem --- Install Bitnami PostgreSQL (if not already installed) -------------------
echo Setting up PostgreSQL...
helm status postgresql --namespace=%NAMESPACE% >nul 2>&1
if errorlevel 1 (
  helm repo add bitnami https://charts.bitnami.com/bitnami >nul 2>&1
  helm repo update || goto :fail
  helm install postgresql bitnami/postgresql ^
    --namespace=%NAMESPACE% ^
    "--set=auth.postgresPassword=%POSTGRES_PASSWORD%" ^
    --set=auth.username=postgres ^
    --wait --timeout=5m || goto :fail
)

rem --- Initialize databases (idempotent) ---------------------------------------
echo Initializing databases...
kubectl exec -i -n %NAMESPACE% postgresql-0 -- env "PGPASSWORD=%POSTGRES_PASSWORD%" psql -U postgres < "%REPO_ROOT%\postgres-init\init.sql" || goto :fail

rem --- Helm dependency update --------------------------------------------------
echo Updating Helm dependencies...
helm dependency update "%CHART%" || goto :fail

rem --- Deploy ------------------------------------------------------------------
echo Deploying Beer Tracker...
helm upgrade --install %RELEASE% "%CHART%" ^
  --namespace=%NAMESPACE% ^
  --create-namespace ^
  -f "%REPO_ROOT%\values-minikube.yaml" ^
  --wait --timeout=10m || goto :fail

for /f "delims=" %%I in ('minikube ip') do set "MINIKUBE_IP=%%I"

echo.
echo Deployment complete!
echo.
echo Access the app at: http://%MINIKUBE_IP%
echo.
echo Next step: initialise the database schema
echo   kubectl run psql-init --rm -i --restart=Never --image=postgres:16 --namespace=%NAMESPACE% -- psql -h postgresql -U postgres -f /dev/stdin ^< postgres-init\init.sql
exit /b 0

:help
echo Deploy Beer Tracker to a local minikube cluster
echo.
echo Usage:
echo   scripts\deploy-minikube.cmd [--help]
echo.
echo Prerequisites:
echo   - minikube running (minikube-start.cmd)
echo   - kubectl configured for minikube
echo   - helm ^>= 3.10
echo   - .env file at repo root (copy from .env.example and fill values)
echo.
echo This script is idempotent - safe to re-run.
exit /b 0

:fail
echo ERROR: deployment step failed, aborting. 1>&2
exit /b 1