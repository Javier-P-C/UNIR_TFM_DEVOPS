#!/usr/bin/env bash
# Contraste del sondeo después de una recuperación: paso R, fuera de la medición.
#
# Lee todas las filas del sondeo en el origen (Azure, que sigue entero después del desastre: solo se
# paran el sondeo y la aplicación) y en la base restaurada (RDS), y las contrasta con
# scripts/recuperacion/contrastar-filas.sh, que decide, frente al manifiesto del respaldo, el registro
# de la parada del sondeo y las marcas de la ejecución. Cada base se lee desde un pod de herramientas
# de su clúster, como en sondeo.sh y restaurar.sh: los pods y el Secret temporal de AWS se borran al
# salir, también si algo falla.
#
# Entradas en $TRABAJO: respaldo/manifiesto.json (respaldo.sh), sondeo-parada.json (sondeo.sh parar)
# y marcas.tsv, con «respaldo inicio» y «t0».
# Deja en $TRABAJO/contraste/ las filas leídas (escritas.tsv y recuperadas.tsv), el resultado
# (contraste.json) y el informe (contraste.txt).
#
# Variables de entorno, ninguna sensible:
#   origen     las de sondeo.sh: SUSCRIPCION, GRUPO_RECURSOS, CLUSTER, NAMESPACE, SECRETO_NOMBRE,
#              SECRETO_CLAVE, PG_HOST, PG_PUERTO, DB_USUARIO y DB_NOMBRE;
#   destino    las de restaurar.sh: CLUSTER_AWS, NAMESPACE_AWS, PREFIJO_PARAMETROS, PREFIJO_SECRETOS
#              y AWS_REGION (us-east-1 si falta);
#   comunes    IMAGEN (postgres:18) y TRABAJO.
# La contraseña de RDS pasa por la entrada estándar de los comandos, nunca por sus argumentos.
#
# Requisitos: bash, az con sesión iniciada, aws v2 con la sesión de AWS, kubectl, jq y las coreutils
# de GNU (base64).
# Código de salida: el de contrastar-filas.sh (0 válido; 1 falla alguna exigencia; 2 una entrada no
# es válida); 1 también si no se pudo leer alguna de las dos bases; 2 si el entorno no es válido o
# falta una herramienta, y entonces no se toca nada.
set -uo pipefail

pod=contraste
secreto=contraste-base-datos
dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
export AWS_REGION="${AWS_REGION:-us-east-1}" AWS_PAGER=""

uso() { echo "ERROR: $*" >&2; exit 2; }
fallo() { echo "FALLO: $*" >&2; exit 1; }

[ $# -eq 0 ] || uso "uso: $0, sin argumentos: todo va en variables de entorno"
for v in SUSCRIPCION GRUPO_RECURSOS CLUSTER NAMESPACE SECRETO_NOMBRE SECRETO_CLAVE PG_HOST \
         PG_PUERTO DB_USUARIO DB_NOMBRE CLUSTER_AWS NAMESPACE_AWS PREFIJO_PARAMETROS \
         PREFIJO_SECRETOS IMAGEN TRABAJO; do
  [ -n "${!v:-}" ] || uso "falta la variable $v"
done
for h in az aws kubectl jq base64; do
  command -v "$h" >/dev/null 2>&1 || uso "falta la herramienta $h"
done
[ -d "$TRABAJO" ] || uso "no existe la carpeta TRABAJO: $TRABAJO"
[ -f "$dir/contrastar-filas.sh" ] || uso "no está $dir/contrastar-filas.sh"
for f in respaldo/manifiesto.json sondeo-parada.json marcas.tsv; do
  [ -f "$TRABAJO/$f" ] || uso "falta $TRABAJO/$f"
done
salida="$TRABAJO/contraste"
[ ! -e "$salida/contraste.json" ] || uso "ya hay un contraste en $salida"
parametros=${PREFIJO_PARAMETROS%/}
secretos=${PREFIJO_SECRETOS%/}

umask 077
tmp=$(mktemp -d)
k_azure() { KUBECONFIG="$tmp/kubeconfig-azure" kubectl "$@"; }
k_aws() { KUBECONFIG="$tmp/kubeconfig-aws" kubectl "$@"; }
# La invoca el trap de EXIT; shellcheck no lo ve en este script (SC2329, informativo)
# shellcheck disable=SC2329
limpiar() {
  if [ -f "$tmp/kubeconfig-azure" ]; then
    k_azure delete pod "$pod" -n "$NAMESPACE" --ignore-not-found --wait=false >/dev/null 2>&1
  fi
  if [ -f "$tmp/kubeconfig-aws" ]; then
    k_aws delete pod "$pod" -n "$NAMESPACE_AWS" --ignore-not-found --wait=false >/dev/null 2>&1
    k_aws delete secret "$secreto" -n "$NAMESPACE_AWS" --ignore-not-found >/dev/null 2>&1
  fi
  rm -rf "$tmp"
}
trap limpiar EXIT

# Todas las filas, en microsegundos desde 1970 (UTC): no dependen de la zona horaria de la sesión
SQL_FILAS="SELECT secuencia, (extract(epoch FROM escrito_en) * 1000000)::bigint FROM public.sondeo ORDER BY secuencia"
leer_filas() {  # $1 = k_azure o k_aws, $2 = namespace
  "$1" exec "$pod" -n "$2" -- psql -X -q -tA -F "$(printf '\t')" -v ON_ERROR_STOP=1 -c "$SQL_FILAS"
}

# ---- Origen: Azure ----
az aks get-credentials --subscription "$SUSCRIPCION" -g "$GRUPO_RECURSOS" -n "$CLUSTER" \
  --file "$tmp/kubeconfig-azure" --only-show-errors || fallo "no se pudo obtener el kubeconfig de $CLUSTER"
# Pod de herramientas en el namespace del Secret de la base, como en sondeo.sh
k_azure delete pod "$pod" -n "$NAMESPACE" --ignore-not-found --wait=true >/dev/null 2>&1
jq -n --arg nombre "$pod" --arg ns "$NAMESPACE" --arg imagen "$IMAGEN" --arg host "$PG_HOST" \
  --arg puerto "$PG_PUERTO" --arg usuario "$DB_USUARIO" --arg base "$DB_NOMBRE" \
  --arg secreto "$SECRETO_NOMBRE" --arg clave "$SECRETO_CLAVE" '{
  apiVersion: "v1",
  kind: "Pod",
  metadata: {name: $nombre, namespace: $ns, labels: {"app.kubernetes.io/name": "contraste"}},
  spec: {
    restartPolicy: "Never",
    automountServiceAccountToken: false,
    securityContext: {runAsNonRoot: true, runAsUser: 999, seccompProfile: {type: "RuntimeDefault"}},
    containers: [{
      name: "postgres",
      image: $imagen,
      command: ["sleep", "600"],
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}},
      env: [
        {name: "PGHOST", value: $host},
        {name: "PGPORT", value: $puerto},
        {name: "PGUSER", value: $usuario},
        {name: "PGDATABASE", value: $base},
        {name: "PGSSLMODE", value: "require"},
        {name: "PGCONNECT_TIMEOUT", value: "10"},
        {name: "PGAPPNAME", value: "contraste"},
        {name: "PGPASSWORD", valueFrom: {secretKeyRef: {name: $secreto, key: $clave}}}
      ]
    }]
  }
}' | k_azure create -f - >/dev/null || fallo "no se pudo crear el pod $pod en $CLUSTER"
k_azure wait "pod/$pod" -n "$NAMESPACE" --for=condition=Ready --timeout=3m >/dev/null \
  || fallo "el pod $pod no arrancó en $CLUSTER"
leer_filas k_azure "$NAMESPACE" >"$tmp/escritas.tsv" \
  || fallo "no se pudieron leer las filas del sondeo en el origen ($DB_NOMBRE en $PG_HOST)"
k_azure delete pod "$pod" -n "$NAMESPACE" --ignore-not-found --wait=false >/dev/null 2>&1

# ---- Destino: RDS ----
respuesta=$(aws ssm get-parameters --names "$parametros/DB_HOST" "$parametros/DB_PORT" \
  "$parametros/DB_USER" "$parametros/DB_NAME" --output json) \
  || fallo "no se pudieron leer los parámetros de $parametros"
faltan=$(jq -r '.InvalidParameters // [] | join(", ")' <<<"$respuesta")
[ -z "$faltan" ] || fallo "faltan parámetros en Parameter Store: $faltan"
valor() { jq -r --arg n "$parametros/$1" '.Parameters[] | select(.Name == $n) | .Value' <<<"$respuesta"; }
rds_host=$(valor DB_HOST)
rds_puerto=$(valor DB_PORT)
rds_usuario=$(valor DB_USER)
rds_base=$(valor DB_NAME)
for v in rds_host rds_puerto rds_usuario rds_base; do
  [ -n "${!v}" ] || fallo "falta un valor de la conexión de RDS ($v)"
done
contrasena_b64=$(aws secretsmanager get-secret-value --secret-id "$secretos/DB_PASSWORD" \
  --query SecretString --output json | jq -j . | base64 -w0) \
  || fallo "no se pudo leer $secretos/DB_PASSWORD de Secrets Manager"
[ -n "$contrasena_b64" ] || fallo "$secretos/DB_PASSWORD está vacío"

aws eks update-kubeconfig --region "$AWS_REGION" --name "$CLUSTER_AWS" \
  --kubeconfig "$tmp/kubeconfig-aws" >/dev/null || fallo "no se pudo obtener el kubeconfig de $CLUSTER_AWS"
k_aws delete pod "$pod" -n "$NAMESPACE_AWS" --ignore-not-found --wait=true >/dev/null 2>&1
k_aws delete secret "$secreto" -n "$NAMESPACE_AWS" --ignore-not-found >/dev/null 2>&1
# Con kubectl create, como en restaurar.sh: no deja la contraseña en la anotación last-applied
k_aws create -f - >/dev/null <<EOF || fallo "no se pudieron crear el Secret y el pod $pod en $CLUSTER_AWS"
apiVersion: v1
kind: Secret
metadata:
  name: $secreto
  namespace: $NAMESPACE_AWS
  labels:
    app.kubernetes.io/name: contraste
type: Opaque
data:
  PGPASSWORD: $contrasena_b64
---
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  namespace: $NAMESPACE_AWS
  labels:
    app.kubernetes.io/name: contraste
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 999
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: postgres
      image: $IMAGEN
      command: ["sleep", "600"]
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: ["ALL"]
      env:
        - name: PGHOST
          value: "$rds_host"
        - name: PGPORT
          value: "$rds_puerto"
        - name: PGUSER
          value: "$rds_usuario"
        - name: PGDATABASE
          value: "$rds_base"
        - name: PGSSLMODE
          value: require
        - name: PGCONNECT_TIMEOUT
          value: "10"
        - name: PGAPPNAME
          value: contraste
        - name: PGPASSWORD
          valueFrom:
            secretKeyRef:
              name: $secreto
              key: PGPASSWORD
EOF
unset contrasena_b64
k_aws wait "pod/$pod" -n "$NAMESPACE_AWS" --for=condition=Ready --timeout=3m >/dev/null \
  || fallo "el pod $pod no arrancó en $CLUSTER_AWS"
leer_filas k_aws "$NAMESPACE_AWS" >"$tmp/recuperadas.tsv" \
  || fallo "no se pudieron leer las filas del sondeo en RDS ($rds_base en $rds_host)"

# ---- Contraste ----
mkdir -p "$salida" || fallo "no se pudo crear $salida"
cp "$tmp/escritas.tsv" "$tmp/recuperadas.tsv" "$salida/" || fallo "no se pudieron copiar las filas a $salida"
{
  echo "Origen: $DB_NOMBRE en $PG_HOST; restaurada: $rds_base en $rds_host"
  # Con bash, como los workflows: el modo de ejecución no se conserva desde Windows
  bash "$dir/contrastar-filas.sh" "$salida/escritas.tsv" "$salida/recuperadas.tsv" \
    "$TRABAJO/respaldo/manifiesto.json" "$TRABAJO/sondeo-parada.json" "$TRABAJO/marcas.tsv" \
    "$salida/contraste.json" 2>&1
} | tee "$salida/contraste.txt"
exit "${PIPESTATUS[0]}"
