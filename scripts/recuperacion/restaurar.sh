#!/usr/bin/env bash
# Restaura en RDS el respaldo de un manifiesto y comprueba el resultado contra él (paso 7).
#
# Orden:
#   1. Descarga el manifiesto por su VersionId y toma de él la clave, el VersionId, el sha256 y el
#      tamaño del volcado.
#   2. Lee la conexión de RDS de donde la lee el backend: DB_HOST, DB_PORT, DB_USER y DB_NAME en
#      Parameter Store, y DB_PASSWORD en Secrets Manager.
#   3. Crea un pod de herramientas en el namespace default de EKS, con la contraseña en un Secret
#      temporal: en EKS no hay Secret de la base. La contraseña pasa por la entrada estándar de los
#      comandos, nunca por sus argumentos, y el Secret se crea con kubectl create, que no la copia en la
#      anotación last-applied. El Secret y el pod se borran al salir, también si algo falla.
#   4. Guarda: si la base ya tiene el esquema de Django (django_migrations), no restaura, lo dice y pasa
#      a la comparación. Repetir el paso solo termina con 0 si los datos cuadran con el manifiesto.
#   5. Sin esquema: descarga el volcado por su VersionId y comprueba el sha256 y el tamaño del
#      manifiesto; si no coinciden, no restaura. pg_restore con --no-owner --no-acl
#      --single-transaction --exit-on-error, como en Azure: si algo falla, no queda una restauración a
#      medias. El volcado entra en el pod por la entrada estándar de kubectl exec.
#   6. Calcula el estado de RDS con scripts/recuperacion/estado-base.sql y lo compara con el del
#      manifiesto con scripts/recuperacion/comparar-estado.sh.
# Deja en $TRABAJO/restauracion/ el manifiesto, el estado de RDS y el resultado de la comparación. No
# escribe marcas: t3 se marca cuando termina con 0.
#
# Variables de entorno, ninguna sensible:
#   respaldo   RESPALDO_BUCKET, RESPALDO_MANIFIESTO_CLAVE y RESPALDO_MANIFIESTO_VERSION, que deja
#              respaldo.sh en respaldo.env;
#   destino    CLUSTER_AWS (EKS), NAMESPACE_AWS (default), IMAGEN (postgres:18), PREFIJO_PARAMETROS
#              y PREFIJO_SECRETOS (los valores de AWS_PARAMETERS_PREFIX y AWS_SECRETS_PREFIX del
#              backend) y AWS_REGION (us-east-1 si falta). Con el sufijo _AWS, para que convivan en
#              la misma sesión con CLUSTER y NAMESPACE del origen en Azure (sondeo.sh, respaldo.sh);
#   ejecución  TRABAJO (carpeta de la ejecución).
# El volcado contiene los datos de la aplicación y el hash de la contraseña del superusuario: en quien
# ejecuta está en un directorio temporal que se borra al salir.
#
# Requisitos: bash, aws v2 con la sesión de AWS, kubectl, jq y las coreutils de GNU (base64,
# sha256sum, stat).
# Código de salida: 0 si la base coincide con el manifiesto, restaurada ahora o antes; 1 si no
# coincide o algo falla; 2 si el entorno no es válido o falta una herramienta, y entonces no se toca
# nada.
set -uo pipefail

pod=restauracion
secreto=restauracion-base-datos
dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
export AWS_REGION="${AWS_REGION:-us-east-1}" AWS_PAGER=""

uso() { echo "ERROR: $*" >&2; exit 2; }
fallo() { echo "FALLO: $*" >&2; exit 1; }

[ $# -eq 0 ] || uso "uso: $0, sin argumentos: todo va en variables de entorno"
for v in RESPALDO_BUCKET RESPALDO_MANIFIESTO_CLAVE RESPALDO_MANIFIESTO_VERSION CLUSTER_AWS NAMESPACE_AWS \
         IMAGEN PREFIJO_PARAMETROS PREFIJO_SECRETOS TRABAJO; do
  [ -n "${!v:-}" ] || uso "falta la variable $v"
done
for h in aws kubectl jq base64 sha256sum stat; do
  command -v "$h" >/dev/null 2>&1 || uso "falta la herramienta $h"
done
[ -d "$TRABAJO" ] || uso "no existe la carpeta TRABAJO: $TRABAJO"
[ -f "$dir/estado-base.sql" ] || uso "no está $dir/estado-base.sql"
[ -f "$dir/comparar-estado.sh" ] || uso "no está $dir/comparar-estado.sh"
salida="$TRABAJO/restauracion"
[ ! -e "$salida/estado-restaurado.json" ] || uso "ya hay una restauración en $salida"
parametros=${PREFIJO_PARAMETROS%/}
secretos=${PREFIJO_SECRETOS%/}

umask 077
tmp=$(mktemp -d)
export KUBECONFIG="$tmp/kubeconfig"
limpiar() {
  kubectl delete pod "$pod" -n "$NAMESPACE_AWS" --ignore-not-found --wait=false >/dev/null 2>&1
  kubectl delete secret "$secreto" -n "$NAMESPACE_AWS" --ignore-not-found >/dev/null 2>&1
  rm -rf "$tmp"
}
trap limpiar EXIT

# ---- 1. Manifiesto ----
aws s3api get-object --bucket "$RESPALDO_BUCKET" --key "$RESPALDO_MANIFIESTO_CLAVE" \
  --version-id "$RESPALDO_MANIFIESTO_VERSION" "$tmp/manifiesto.json" >/dev/null \
  || fallo "no se pudo descargar s3://$RESPALDO_BUCKET/$RESPALDO_MANIFIESTO_CLAVE (versión $RESPALDO_MANIFIESTO_VERSION)"
jq -e '.formato == 1 and (.estado | type) == "object"
       and all(.volcado.bucket, .volcado.clave, .volcado.version, .volcado.sha256; type == "string" and length > 0)
       and (.volcado.bytes | type) == "number"' "$tmp/manifiesto.json" >/dev/null 2>&1 \
  || fallo "el manifiesto no tiene el formato de respaldo.sh"
v_bucket=$(jq -r .volcado.bucket "$tmp/manifiesto.json")
v_clave=$(jq -r .volcado.clave "$tmp/manifiesto.json")
v_version=$(jq -r .volcado.version "$tmp/manifiesto.json")
v_sha=$(jq -r .volcado.sha256 "$tmp/manifiesto.json")
v_bytes=$(jq -r .volcado.bytes "$tmp/manifiesto.json")

# ---- 2. Conexión de RDS ----
nombres=(DB_HOST DB_PORT DB_USER DB_NAME)
respuesta=$(aws ssm get-parameters --names "${nombres[@]/#/$parametros/}" --output json) \
  || fallo "no se pudieron leer los parámetros de $parametros"
faltan=$(jq -r '.InvalidParameters // [] | join(", ")' <<<"$respuesta")
[ -z "$faltan" ] || fallo "faltan parámetros en Parameter Store: $faltan"
valor() { jq -r --arg n "$parametros/$1" '.Parameters[] | select(.Name == $n) | .Value' <<<"$respuesta"; }
PG_HOST=$(valor DB_HOST)
PG_PUERTO=$(valor DB_PORT)
DB_USUARIO=$(valor DB_USER)
DB_NOMBRE=$(valor DB_NAME)
for v in PG_HOST PG_PUERTO DB_USUARIO DB_NOMBRE; do
  [ -n "${!v}" ] || fallo "el parámetro de $v está vacío"
done
# La contraseña, en base64 para el Secret, sin pasar nunca por un argumento
contrasena_b64=$(aws secretsmanager get-secret-value --secret-id "$secretos/DB_PASSWORD" \
  --query SecretString --output json | jq -j . | base64 -w0) \
  || fallo "no se pudo leer $secretos/DB_PASSWORD de Secrets Manager"
[ -n "$contrasena_b64" ] || fallo "$secretos/DB_PASSWORD está vacío"

# ---- 3. Secret temporal y pod de herramientas ----
# kubeconfig propio en el directorio temporal: no toca ~/.kube/config de quien ejecuta
aws eks update-kubeconfig --region "$AWS_REGION" --name "$CLUSTER_AWS" --kubeconfig "$KUBECONFIG" >/dev/null \
  || fallo "no se pudo obtener el kubeconfig de $CLUSTER_AWS"
kubectl delete pod "$pod" -n "$NAMESPACE_AWS" --ignore-not-found --wait=true >/dev/null 2>&1
kubectl delete secret "$secreto" -n "$NAMESPACE_AWS" --ignore-not-found >/dev/null 2>&1
kubectl create -f - >/dev/null <<EOF || fallo "no se pudieron crear el Secret y el pod $pod"
apiVersion: v1
kind: Secret
metadata:
  name: $secreto
  namespace: $NAMESPACE_AWS
  labels:
    app.kubernetes.io/name: restauracion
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
    app.kubernetes.io/name: restauracion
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
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: ["ALL"]
      env:
        - name: PGHOST
          value: "$PG_HOST"
        - name: PGPORT
          value: "$PG_PUERTO"
        - name: PGUSER
          value: "$DB_USUARIO"
        - name: PGDATABASE
          value: "$DB_NOMBRE"
        - name: PGSSLMODE
          value: require
        - name: PGCONNECT_TIMEOUT
          value: "10"
        - name: PGAPPNAME
          value: restauracion
        - name: PGPASSWORD
          valueFrom:
            secretKeyRef:
              name: $secreto
              key: PGPASSWORD
EOF
unset contrasena_b64
kubectl wait "pod/$pod" -n "$NAMESPACE_AWS" --for=condition=Ready --timeout=3m >/dev/null \
  || fallo "el pod $pod no arrancó"

# ---- 4. Guarda ----
esquema=$(kubectl exec "$pod" -n "$NAMESPACE_AWS" -- \
  psql -X -q -tA -v ON_ERROR_STOP=1 -c "SELECT to_regclass('public.django_migrations') IS NOT NULL") \
  || fallo "no se pudo consultar la base $DB_NOMBRE en $PG_HOST"
case "$esquema" in
  t)
    situacion="la base ya tenía el esquema de Django: no se restauró; se compara con el manifiesto"
    echo "GUARDA: $situacion"
    ;;
  f)
    # ---- 5. Restauración ----
    aws s3api get-object --bucket "$v_bucket" --key "$v_clave" --version-id "$v_version" \
      "$tmp/respaldo.dump" >/dev/null \
      || fallo "no se pudo descargar s3://$v_bucket/$v_clave (versión $v_version)"
    sha=$(sha256sum "$tmp/respaldo.dump" | cut -d' ' -f1)
    bytes=$(stat -c %s "$tmp/respaldo.dump")
    if [ "$sha" != "$v_sha" ] || [ "$bytes" != "$v_bytes" ]; then
      fallo "el volcado no es el del manifiesto (sha256 $sha y $bytes bytes; el manifiesto dice $v_sha y $v_bytes): no se restaura"
    fi
    echo "Base $DB_NOMBRE sin esquema: se restaura s3://$v_bucket/$v_clave (versión $v_version)"
    kubectl exec -i "$pod" -n "$NAMESPACE_AWS" -- \
      pg_restore --no-owner --no-acl --single-transaction --exit-on-error -d "$DB_NOMBRE" \
      <"$tmp/respaldo.dump" \
      || fallo "pg_restore falló: al ir en una sola transacción, la base queda sin nada restaurado"
    situacion="restaurada ahora desde s3://$v_bucket/$v_clave (versión $v_version, sha256 $sha)"
    ;;
  *)
    fallo "respuesta inesperada de la guarda: «$esquema»"
    ;;
esac

# ---- 6. Comparación con el manifiesto ----
kubectl exec -i "$pod" -n "$NAMESPACE_AWS" -- psql -X -q -A -t -v ON_ERROR_STOP=1 \
  <"$dir/estado-base.sql" >"$tmp/estado-restaurado.json" \
  || fallo "no se pudo calcular el estado de la base restaurada"
mkdir -p "$salida" || fallo "no se pudo crear $salida"
cp "$tmp/manifiesto.json" "$salida/manifiesto.json" || fallo "no se pudo copiar el manifiesto a $salida"
cp "$tmp/estado-restaurado.json" "$salida/estado-restaurado.json" || fallo "no se pudo copiar el estado a $salida"
{
  echo "Base: $DB_NOMBRE en $PG_HOST; $situacion"
  echo "Manifiesto: s3://$RESPALDO_BUCKET/$RESPALDO_MANIFIESTO_CLAVE (versión $RESPALDO_MANIFIESTO_VERSION)"
  # Con bash, como los workflows: el modo de ejecución no se conserva desde Windows
  bash "$dir/comparar-estado.sh" "$salida/manifiesto.json" "$salida/estado-restaurado.json" 2>&1
} | tee "$salida/comparacion.txt"
codigo=${PIPESTATUS[0]}
case "$codigo" in
  0) echo "RESTAURACIÓN: la base coincide con el manifiesto; resultado en $salida/comparacion.txt" ;;
  1) fallo "la base no coincide con el manifiesto (ver $salida/comparacion.txt)" ;;
  *) fallo "no se pudo comparar con el manifiesto (ver $salida/comparacion.txt)" ;;
esac
