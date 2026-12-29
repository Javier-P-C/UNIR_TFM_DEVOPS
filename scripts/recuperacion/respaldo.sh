#!/usr/bin/env bash
# Respaldo lógico de la base de origen (prod en Azure) a S3, con su manifiesto y sus conteos.
#
# Orden:
#   1. Comprueba que el prefijo de la ejecución, s3://<BUCKET>/prod/recuperacion/<EJECUCION>/, está
#      sin usar: ni objetos, ni versiones anteriores, ni marcas de borrado. Cada ejecución tiene el
#      suyo y nada se sobrescribe.
#   2. Conteos: GET https://<HOST_PUBLICO>/api/v1/muscle-groups/ en el origen, con el mismo jq que el
#      recorrido A de la línea base, y -k con letsencrypt-staging, como el criterio de Azure. Se piden
#      antes de la instantánea: sin conteos no hay respaldo.
#   3. En un pod de herramientas del clúster de origen, una sola sesión de psql abre una transacción
#      REPEATABLE READ de solo lectura y exporta su instantánea. Dentro de esa transacción calcula el
#      estado de la base con scripts/recuperacion/estado-base.sql y lanza pg_dump --snapshot. El
#      volcado y el estado ven los mismos datos, así que el manifiesto sabe hasta qué fila del sondeo
#      entra en el volcado (k). Los conteos y el estado son dos fuentes por caminos distintos: los
#      primeros salen de la API y el conteo de cada tabla sale de la instantánea, de modo que una
#      divergencia queda a la vista.
#   4. Comprueba el volcado (código de pg_dump, sha256 dentro y fuera del pod, pg_restore --list) y el
#      estado: hay migraciones y están django_migrations y sondeo; el sondeo va de 1 a k sin huecos; y
#      su última fila queda a 2 s o menos de la instantánea en el reloj de la base. Si el sondeo no
#      escribía cuando se tomó el respaldo, la frontera inferior de la pérdida sería falsa.
#   5. Sube volcado, conteos y manifiesto, en ese orden y sin sobrescribir (--if-none-match '*'), y
#      comprueba cada objeto por su VersionId. El manifiesto lleva la clave, el VersionId, el sha256 y
#      el tamaño de los otros dos: para restaurar basta con el manifiesto y su VersionId.
#   6. Deja en $TRABAJO/respaldo/ el manifiesto, los conteos y respaldo.env (claves y VersionId, para
#      cargar con «.»). Escribe las marcas «respaldo inicio», con la hora de quien ejecuta en el
#      instante en que se exportó la instantánea (la frontera de los datos, no el comienzo del script),
#      y «respaldo fin». El manifiesto lleva además esa hora en microsegundos
#      (marca_respaldo_inicio_us), de la misma captura que la marca: el contraste separa así la
#      resolución de la marca de su latencia. Las dos marcas se escriben al terminar bien: un intento
#      fallido no deja marcas.
# Si falla después de subir algo, el prefijo queda usado y la ejecución se repite con otro nombre.
#
# Variables de entorno, ninguna sensible:
#   origen     SUSCRIPCION, GRUPO_RECURSOS, CLUSTER, NAMESPACE, IMAGEN, SECRETO_NOMBRE, SECRETO_CLAVE,
#              PG_HOST, PG_PUERTO, DB_USUARIO y DB_NOMBRE, como en restaurar-respaldo.sh de la
#              configuración de aplicación de Azure;
#   conteos    HOST_PUBLICO y EMISOR_CERTIFICADO (letsencrypt-staging o letsencrypt-prod);
#   destino    BUCKET (bucket de respaldos de la capa base de AWS) y AWS_REGION (us-east-1 si falta);
#   ejecución  EJECUCION y TRABAJO (carpeta de la ejecución, con marcas.tsv).
# El volcado contiene los datos de la aplicación y el hash de la contraseña del superusuario. En el
# pod está en un volumen en memoria y en quien ejecuta, en un directorio temporal que se borra al
# salir: no se guarda en $TRABAJO.
#
# Requisitos: bash, az con sesión iniciada, kubectl, aws v2 con la sesión de AWS, jq, curl y las
# coreutils de GNU (sha256sum, stat, date).
# Código de salida: 0 si el respaldo queda subido y comprobado; 1 si no hay respaldo válido; 2 si el
# entorno no es válido o falta una herramienta, y entonces no se toca nada.
set -uo pipefail

# La misma tolerancia que el contraste y que la parada del sondeo
TOLERANCIA_US=2000000
pod=respaldo
dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
export AWS_REGION="${AWS_REGION:-us-east-1}" AWS_PAGER=""

uso() { echo "ERROR: $*" >&2; exit 2; }
fallo() { echo "FALLO: $*" >&2; exit 1; }

[ $# -eq 0 ] || uso "uso: $0, sin argumentos: todo va en variables de entorno"
for v in SUSCRIPCION GRUPO_RECURSOS CLUSTER NAMESPACE IMAGEN SECRETO_NOMBRE SECRETO_CLAVE \
         PG_HOST PG_PUERTO DB_USUARIO DB_NOMBRE HOST_PUBLICO EMISOR_CERTIFICADO BUCKET \
         EJECUCION TRABAJO; do
  [ -n "${!v:-}" ] || uso "falta la variable $v"
done
[[ "$EJECUCION" =~ ^[a-z0-9][a-z0-9-]*$ ]] || uso "EJECUCION solo admite minúsculas, cifras y guiones: $EJECUCION"
case "$EMISOR_CERTIFICADO" in
  letsencrypt-staging) inseguro=(-k) ;;
  letsencrypt-prod) inseguro=() ;;
  *) uso "EMISOR_CERTIFICADO debe ser letsencrypt-staging o letsencrypt-prod" ;;
esac
for h in az kubectl aws jq curl sha256sum stat date; do
  command -v "$h" >/dev/null 2>&1 || uso "falta la herramienta $h"
done
[ -d "$TRABAJO" ] || uso "no existe la carpeta TRABAJO: $TRABAJO"
[ -f "$dir/estado-base.sql" ] || uso "no está $dir/estado-base.sql"
salida="$TRABAJO/respaldo"
[ ! -e "$salida/manifiesto.json" ] || uso "ya hay un respaldo en $salida"

prefijo="prod/recuperacion/$EJECUCION"
clave_volcado="$prefijo/respaldo.dump"
clave_conteos="$prefijo/conteos.json"
clave_manifiesto="$prefijo/manifiesto.json"

# Mismo formato que las marcas de los runbooks y los workflows: hora UTC, ejecución, entorno, texto
marca_con_hora() {
  printf '%s\t%s\t%s\t%s\n' "$1" "$EJECUCION" recuperacion "$2" | tee -a "$TRABAJO/marcas.tsv"
}

umask 077
tmp=$(mktemp -d)
export KUBECONFIG="$tmp/kubeconfig"
limpiar() {
  kubectl delete pod "$pod" -n "$NAMESPACE" --ignore-not-found --wait=false >/dev/null 2>&1
  rm -rf "$tmp"
}
trap limpiar EXIT

# ---- 1. Prefijo sin usar ----
versiones=$(aws s3api list-object-versions --bucket "$BUCKET" --prefix "$prefijo/" --output json) \
  || fallo "no se pudo consultar s3://$BUCKET/$prefijo/"
[ -n "$versiones" ] || versiones='{}'
usados=$(jq '((.Versions // []) + (.DeleteMarkers // [])) | length' <<<"$versiones") \
  || fallo "no se pudo leer el listado de s3://$BUCKET/$prefijo/"
[ "$usados" = 0 ] \
  || fallo "s3://$BUCKET/$prefijo/ ya tiene $usados objetos o versiones: cada ejecución tiene su prefijo y nada se sobrescribe"

# ---- 2. Conteos de la API del origen ----
url="https://$HOST_PUBLICO/api/v1/muscle-groups/"
curl -sS --fail --max-time 30 --retry 2 --retry-all-errors --retry-delay 5 "${inseguro[@]}" \
  -o "$tmp/api.json" "$url" || fallo "la API del origen no responde con 200: $url"
jq -e 'type == "array" and length > 0
       and all(.[]; (.name | type) == "string" and (.exercise_count | type) == "number")' \
  "$tmp/api.json" >/dev/null \
  || fallo "la API del origen no devuelve la lista de grupos musculares con name y exercise_count"
jq -S '[.[] | {name, exercise_count}] | sort_by(.name)' "$tmp/api.json" >"$tmp/conteos.json" \
  || fallo "no se pudieron preparar los conteos"

# ---- 3. Instantánea, estado y volcado en una sola transacción ----
# kubeconfig propio en el directorio temporal: no toca ~/.kube/config de quien ejecuta
az aks get-credentials --subscription "$SUSCRIPCION" -g "$GRUPO_RECURSOS" -n "$CLUSTER" \
  --file "$KUBECONFIG" --only-show-errors || fallo "no se pudo obtener el kubeconfig de $CLUSTER"

# Pod de herramientas en el namespace del Secret de la base, como el de restaurar-respaldo.sh: la
# imagen postgres no cumple la política restricted del namespace de la aplicación. La contraseña llega
# desde el Secret; el volcado va a un volumen en memoria, que desaparece con el pod.
kubectl delete pod "$pod" -n "$NAMESPACE" --ignore-not-found --wait=true >/dev/null 2>&1
kubectl apply -f - >/dev/null <<EOF || fallo "no se pudo crear el pod $pod"
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  namespace: $NAMESPACE
  labels:
    app.kubernetes.io/name: respaldo
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 999
    seccompProfile:
      type: RuntimeDefault
  volumes:
    - name: trabajo
      emptyDir:
        medium: Memory
        sizeLimit: 1Gi
  containers:
    - name: postgres
      image: $IMAGEN
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: ["ALL"]
      volumeMounts:
        - name: trabajo
          mountPath: /trabajo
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
          value: respaldo
        - name: PGPASSWORD
          valueFrom:
            secretKeyRef:
              name: "$SECRETO_NOMBRE"
              key: "$SECRETO_CLAVE"
EOF
kubectl wait "pod/$pod" -n "$NAMESPACE" --for=condition=Ready --timeout=2m >/dev/null \
  || fallo "el pod $pod no arrancó"
en_pod() { kubectl exec "$pod" -n "$NAMESPACE" -- "$@"; }

# La primera sentencia de la transacción fija la instantánea y la exporta. La señal la escribe un
# proceso hijo de psql, sin el búfer de su salida, así que llega a quien ejecuta en el momento. pg_dump
# corre dentro de la misma sesión (\!), con la transacción todavía abierta.
{
  cat <<'SQL'
BEGIN ISOLATION LEVEL REPEATABLE READ, READ ONLY;
WITH t AS (SELECT clock_timestamp() AS ts)
SELECT pg_export_snapshot() AS instantanea,
       (extract(epoch FROM t.ts) * 1000000)::bigint AS hora_us,
       to_char(t.ts AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') AS hora,
       current_setting('server_version') AS version_servidor
FROM t \gset
\! echo INSTANTANEA_EXPORTADA
\o /trabajo/estado.json
SQL
  cat "$dir/estado-base.sql"
  cat <<'SQL'
\o /trabajo/instantanea.json
SELECT json_build_object('id', :'instantanea', 'hora_servidor_us', :hora_us, 'hora_servidor', :'hora', 'version_servidor', :'version_servidor');
\o
\setenv INSTANTANEA :instantanea
\! pg_dump -Fc --no-owner --no-acl --snapshot="$INSTANTANEA" -f /trabajo/respaldo.dump; echo $? > /trabajo/pg_dump.codigo
COMMIT;
SQL
} >"$tmp/sesion.sql"

echo "Respaldo de $DB_NOMBRE en $PG_HOST: instantánea exportada y pg_dump --snapshot"
if ! kubectl exec -i "$pod" -n "$NAMESPACE" -- psql -X -q -A -t -v ON_ERROR_STOP=1 <"$tmp/sesion.sql" \
     | while IFS= read -r linea; do
         if [ "$linea" = INSTANTANEA_EXPORTADA ]; then
           date +%s%N >"$tmp/hora-instantanea"
         else
           printf '%s\n' "$linea"
         fi
       done; then
  fallo "la sesión de psql del respaldo terminó con error"
fi
[ -s "$tmp/hora-instantanea" ] || fallo "no se llegó a exportar la instantánea"
# Una sola captura: la marca es esa hora truncada al segundo, y el manifiesto la lleva entera en
# microsegundos, para que el contraste separe la resolución de la marca de su latencia
hora_respaldo_ns=$(cat "$tmp/hora-instantanea")
hora_respaldo=$(date -u -d "@$((hora_respaldo_ns / 1000000000))" +%Y-%m-%dT%H:%M:%SZ)

# ---- 4. Comprobaciones del volcado y del estado ----
codigo=$(en_pod cat /trabajo/pg_dump.codigo) || fallo "pg_dump no llegó a terminar"
[ "$codigo" = 0 ] || fallo "pg_dump terminó con código $codigo"
en_pod cat /trabajo/estado.json >"$tmp/estado.json" || fallo "no se pudo leer el estado de la base"
en_pod cat /trabajo/instantanea.json >"$tmp/instantanea.json" || fallo "no se pudo leer la instantánea"
jq -e 'type == "object" and (.migraciones | type) == "array" and (.tablas | type) == "object"
       and (.sondeo | type) == "object"' "$tmp/estado.json" >/dev/null \
  || fallo "el estado de la base no tiene el formato de estado-base.sql"
jq -e '(.id | type) == "string" and (.hora_servidor_us | type) == "number"' "$tmp/instantanea.json" \
  >/dev/null || fallo "no se pudo leer el id y la hora de la instantánea"

sha_pod=$(en_pod sha256sum /trabajo/respaldo.dump | cut -d' ' -f1) || fallo "no se pudo calcular el sha256 en el pod"
en_pod cat /trabajo/respaldo.dump >"$tmp/respaldo.dump" || fallo "no se pudo copiar el volcado"
sha=$(sha256sum "$tmp/respaldo.dump" | cut -d' ' -f1)
[ -n "$sha_pod" ] && [ "$sha" = "$sha_pod" ] \
  || fallo "el volcado no llegó entero: sha256 $sha en local y ${sha_pod:-ninguno} en el pod"
bytes=$(stat -c %s "$tmp/respaldo.dump")
datos=$(en_pod pg_restore --list /trabajo/respaldo.dump | grep -c 'TABLE DATA') || datos=0
[ "$datos" -gt 0 ] || fallo "pg_restore --list no encuentra datos de tablas en el volcado"
version_pg_dump=$(en_pod pg_dump --version) || fallo "no se pudo leer la versión de pg_dump"

error=$(jq -r --slurpfile inst "$tmp/instantanea.json" --argjson tol "$TOLERANCIA_US" '
  # Segundos con tres decimales y coma decimal, desde microsegundos
  def s: (. / 1000 | round) as $ms | ($ms | fabs) as $a
    | (if $ms < 0 then "-" else "" end) + ($a / 1000 | floor | tostring) + ","
      + ((1000 + ($a % 1000)) | tostring | .[1:]);
  ($inst[0].hora_servidor_us - (.sondeo.escrito_en_max_us // 0)) as $d
  | if (.migraciones | length) == 0 then "el origen no tiene migraciones"
    elif (.tablas | has("public.django_migrations") | not) then "falta la tabla django_migrations"
    elif (.tablas | has("public.sondeo") | not) then "falta la tabla sondeo: sondeo.sh iniciar va antes del respaldo"
    elif .sondeo.filas < 1 then "el sondeo no ha escrito ninguna fila: sondeo.sh iniciar va antes del respaldo"
    elif .sondeo.min != 1 or .sondeo.max != .sondeo.filas then
      "el sondeo tiene huecos: \(.sondeo.filas) filas, de la \(.sondeo.min) a la \(.sondeo.max)"
    elif $d < 0 or $d > $tol then
      "el sondeo no escribía cuando se tomó el respaldo: su última fila queda a \($d | s) s de la instantánea, con \($tol | s) s de tolerancia"
    else empty end' "$tmp/estado.json") || fallo "no se pudo comprobar el estado de la base"
[ -z "$error" ] || fallo "$error"

# ---- 5. Subida, sin sobrescribir ----
# Imprime el VersionId; falla si el objeto ya existe o si el bucket no tiene versionado
subir() {
  local respuesta version
  respuesta=$(aws s3api put-object --bucket "$BUCKET" --key "$2" --body "$1" --content-type "$3" \
    --if-none-match '*' --checksum-algorithm SHA256 --output json) || return 1
  version=$(jq -r '.VersionId // empty' <<<"$respuesta") || return 1
  [ -n "$version" ] && [ "$version" != null ] || return 1
  printf '%s' "$version"
}
# Comprueba un objeto subido por su VersionId: tamaño y tipo
comprobar_objeto() {
  local linea
  linea=$(aws s3api head-object --bucket "$BUCKET" --key "$1" --version-id "$2" \
    --query '[ContentLength, ContentType]' --output text) || return 1
  [ "$linea" = "$3"$'\t'"$4" ]
}

version_volcado=$(subir "$tmp/respaldo.dump" "$clave_volcado" application/octet-stream) \
  || fallo "no se pudo subir el volcado a s3://$BUCKET/$clave_volcado (¿ya existe, o el bucket no tiene versionado?)"
comprobar_objeto "$clave_volcado" "$version_volcado" "$bytes" application/octet-stream \
  || fallo "el volcado subido no coincide en tamaño o tipo"

sha_conteos=$(sha256sum "$tmp/conteos.json" | cut -d' ' -f1)
version_conteos=$(subir "$tmp/conteos.json" "$clave_conteos" application/json) \
  || fallo "no se pudieron subir los conteos a s3://$BUCKET/$clave_conteos"
comprobar_objeto "$clave_conteos" "$version_conteos" "$(stat -c %s "$tmp/conteos.json")" application/json \
  || fallo "los conteos subidos no coinciden en tamaño o tipo"

jq -n --arg ejecucion "$EJECUCION" --arg servidor "$PG_HOST" --arg base "$DB_NOMBRE" \
  --arg pg_dump "$version_pg_dump" --arg marca "$hora_respaldo" \
  --argjson marca_us "$((hora_respaldo_ns / 1000))" \
  --slurpfile inst "$tmp/instantanea.json" --slurpfile estado "$tmp/estado.json" \
  --arg bucket "$BUCKET" \
  --arg cv "$clave_volcado" --arg vv "$version_volcado" --arg sv "$sha" --argjson bv "$bytes" \
  --arg cc "$clave_conteos" --arg vc "$version_conteos" --arg sc "$sha_conteos" '{
    formato: 1,
    ejecucion: $ejecucion,
    origen: {
      servidor: $servidor,
      base: $base,
      version_servidor: $inst[0].version_servidor,
      version_pg_dump: $pg_dump
    },
    instantanea: {
      id: $inst[0].id,
      hora_servidor_us: $inst[0].hora_servidor_us,
      hora_servidor: $inst[0].hora_servidor,
      marca_respaldo_inicio: $marca,
      marca_respaldo_inicio_us: $marca_us
    },
    estado: $estado[0],
    volcado: {bucket: $bucket, clave: $cv, version: $vv, sha256: $sv, bytes: $bv},
    conteos: {bucket: $bucket, clave: $cc, version: $vc, sha256: $sc}
  }' >"$tmp/manifiesto.json" || fallo "no se pudo escribir el manifiesto"

version_manifiesto=$(subir "$tmp/manifiesto.json" "$clave_manifiesto" application/json) \
  || fallo "no se pudo subir el manifiesto a s3://$BUCKET/$clave_manifiesto"
comprobar_objeto "$clave_manifiesto" "$version_manifiesto" "$(stat -c %s "$tmp/manifiesto.json")" \
  application/json || fallo "el manifiesto subido no coincide en tamaño o tipo"

# ---- 6. Salida local y marcas ----
mkdir -p "$salida" || fallo "no se pudo crear $salida"
cp "$tmp/manifiesto.json" "$tmp/conteos.json" "$salida/" || fallo "no se pudo copiar el manifiesto a $salida"
{
  echo "# Respaldo de la ejecución $EJECUCION: cargar con «. $salida/respaldo.env»"
  printf 'export RESPALDO_BUCKET=%q\n' "$BUCKET"
  printf 'export RESPALDO_MANIFIESTO_CLAVE=%q\n' "$clave_manifiesto"
  printf 'export RESPALDO_MANIFIESTO_VERSION=%q\n' "$version_manifiesto"
  printf 'export CONTEOS_CLAVE=%q\n' "$clave_conteos"
  printf 'export CONTEOS_VERSION=%q\n' "$version_conteos"
} >"$salida/respaldo.env" || fallo "no se pudo escribir $salida/respaldo.env"

marca_con_hora "$hora_respaldo" "respaldo inicio" >/dev/null
marca_con_hora "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "respaldo fin" >/dev/null

jq -r --arg mv "$version_manifiesto" '
  "RESPALDO: s3://\(.volcado.bucket)/\(.ejecucion | "prod/recuperacion/\(.)")/manifiesto.json (versión \($mv))",
  "  instantánea \(.instantanea.id), \(.instantanea.hora_servidor) en el reloj de la base; marca «respaldo inicio» \(.instantanea.marca_respaldo_inicio)",
  "  sondeo hasta k = \(.estado.sondeo.max); \(.estado.migraciones | length) migraciones; \(.estado.tablas | length) tablas",
  "  volcado: \(.volcado.bytes) bytes, sha256 \(.volcado.sha256)"' "$salida/manifiesto.json"
echo "  claves y VersionId en $salida/respaldo.env"
