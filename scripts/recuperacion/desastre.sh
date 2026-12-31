#!/usr/bin/env bash
# Paso 1 de la recuperación, el desastre: para el sondeo y la aplicación del origen (prod en Azure),
# confirma que el origen ya no responde y lanza el workflow de recuperación, salvo en la recuperación
# manual (RECUPERACION=manual), que sigue a mano.
#
# Orden:
#   0. Comprobaciones previas, sin tocar nada: variables y herramientas; el sondeo iniciado y el
#      respaldo de la ejecución en $TRABAJO; ninguna marca «1 fin» de la ejecución; en el modo
#      workflow, la sesión de gh y recuperacion.yml en GitHub; los Deployments backend y frontend del
#      origen con réplicas listas y la etiqueta TAG_IMAGENES; y el origen respondiendo 200 por su
#      nombre público.
#   1. t0: scripts/recuperacion/sondeo.sh parar marca t0 y para el sondeo. Después se comprueba que
#      la marca t0 está escrita de verdad: una sola de la ejecución, con la hora que registró parar.
#      Si parar falla o la marca no está, no se sigue: la pérdida de datos no se podría contrastar,
#      así que la ejecución no vale, y la aplicación del origen queda en pie.
#   2. Para la aplicación del origen: backend y frontend a 0 réplicas. El clúster y la base siguen en
#      pie, porque el contraste lee después la base de origen desde un pod del clúster. Sin destinos,
#      Envoy responde 503.
#   3. t1: GET https://<HOST_PUBLICO>/api/v1/muscle-groups/ cada segundo, hasta 3 respuestas seguidas
#      distintas de 200 (sin respuesta también cuenta), como mucho ESPERA_CAIDA s. La hora de la
#      tercera es t1, la marca «1 fin»; la de la primera de las tres queda registrada como la caída
#      observada. t1 lo confirma este bucle segundos después de t0: el RTO medido es el del
#      procedimiento con una detección inmediata, no el de una caída real, en la que detectar lleva
#      minutos.
#   4. Con RECUPERACION=workflow, el modo por defecto, lanza recuperacion.yml (gh workflow run) con la
#      ejecución, t1, la etiqueta y el emisor, y busca la ejecución de GitHub que se creó. Con
#      RECUPERACION=manual no lanza nada: la recuperación sigue a mano, con
#      terraform/docs/runbook-recuperacion-manual.md.
#   Los pasos 1 a 3 son los mismos en los dos modos, línea a línea: t0 y t1 se marcan con el mismo
#   código.
# Deja $TRABAJO/desastre.json, con el modo, cada consulta del paso 3 (hora y código), t1 y, en el modo
# workflow, la ejecución del workflow; y la marca «1 fin» en $TRABAJO/marcas.tsv, con la misma línea
# que escribe el workflow.
#
# Consecuencia del paso 2: la destrucción del origen se lanza siempre con sin_refresco (destruir de
# infraestructura.yml; paso 10.2 de terraform/docs/runbook-capa-entorno.md). No es una opción. El
# destroy de la aplicación de Azure refresca su criterio de respuesta (un data "http" contra el
# nombre de prod): mientras el nombre apunta al origen a 0 réplicas, falla sin motivo aparente, y
# después de la conmutación comprobaría la aplicación de AWS, no la de Azure.
#
# Variables de entorno, ninguna sensible:
#   origen        las de sondeo.sh (SUSCRIPCION, GRUPO_RECURSOS, CLUSTER, NAMESPACE, IMAGEN,
#                 SECRETO_NOMBRE, SECRETO_CLAVE, PG_HOST, PG_PUERTO, DB_USUARIO y DB_NOMBRE),
#                 HOST_PUBLICO y EMISOR_CERTIFICADO, el del origen, como en respaldo.sh: con
#                 letsencrypt-staging no se verifica el certificado;
#   recuperación  TAG_IMAGENES (la etiqueta que corre en el origen, replicada en ECR) y
#                 EMISOR_RECUPERACION (el emisor del certificado en AWS);
#   ejecución     EJECUCION y TRABAJO (carpeta de la ejecución, con marcas.tsv);
#   opcionales    RECUPERACION (workflow, por defecto, o manual), RAMA (la rama del workflow; sin ella,
#                 la rama por defecto; solo en el modo workflow) y ESPERA_CAIDA (120 s).
#
# Requisitos: bash, az con sesión iniciada, kubectl, jq, curl y date de GNU; en el modo workflow,
# también gh con sesión iniciada.
# Código de salida: 0 si t1 queda marcado y, en el modo workflow, el workflow lanzado; 1 si algo falla
# después de empezar, y entonces dice qué quedó hecho y qué falta; 2 si el entorno no es válido o falta
# algo, y entonces no se toca nada.
set -uo pipefail

ESPERA_CAIDA=${ESPERA_CAIDA:-120}
RECUPERACION=${RECUPERACION:-workflow}
CONFIRMACIONES=3
# Los de k8s/base: namespace de la aplicación y sus dos Deployments, cada uno con un contenedor del
# mismo nombre
NAMESPACE_APLICACION=gymscreen
DESPLIEGUES=(backend frontend)
dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
raiz=$(cd "$dir/../.." && pwd)

uso() { echo "ERROR: $*" >&2; exit 2; }
fallo() { echo "FALLO: $*" >&2; exit 1; }

# ---- 0. Comprobaciones previas: nada de esto toca el origen ----
[ $# -eq 0 ] || uso "uso: $0, sin argumentos: todo va en variables de entorno"
for v in SUSCRIPCION GRUPO_RECURSOS CLUSTER NAMESPACE IMAGEN SECRETO_NOMBRE SECRETO_CLAVE PG_HOST \
         PG_PUERTO DB_USUARIO DB_NOMBRE HOST_PUBLICO EMISOR_CERTIFICADO TAG_IMAGENES \
         EMISOR_RECUPERACION EJECUCION TRABAJO; do
  [ -n "${!v:-}" ] || uso "falta la variable $v"
done
case "$RECUPERACION" in
  workflow | manual) ;;
  *) uso "RECUPERACION debe ser workflow o manual: '$RECUPERACION'" ;;
esac
[ "$RECUPERACION" = workflow ] || [ -z "${RAMA:-}" ] || uso "RAMA es la rama del workflow: no vale con RECUPERACION=manual"
# gh solo hace falta para lanzar el workflow
herramientas=(az kubectl jq curl date)
[ "$RECUPERACION" = manual ] || herramientas+=(gh)
for h in "${herramientas[@]}"; do
  command -v "$h" >/dev/null 2>&1 || uso "falta la herramienta $h"
done
case "$EMISOR_CERTIFICADO" in
  letsencrypt-staging) inseguro=(-k) ;;
  letsencrypt-prod) inseguro=() ;;
  *) uso "EMISOR_CERTIFICADO debe ser letsencrypt-staging o letsencrypt-prod: '$EMISOR_CERTIFICADO'" ;;
esac
case "$EMISOR_RECUPERACION" in
  letsencrypt-staging | letsencrypt-prod) ;;
  *) uso "EMISOR_RECUPERACION debe ser letsencrypt-staging o letsencrypt-prod: '$EMISOR_RECUPERACION'" ;;
esac
[[ "$TAG_IMAGENES" =~ ^[0-9a-f]{7}$ ]] || uso "TAG_IMAGENES debe ser un commit corto de 7 caracteres: '$TAG_IMAGENES'"
if ! [[ "$ESPERA_CAIDA" =~ ^[0-9]+$ ]] || [ "$ESPERA_CAIDA" -eq 0 ]; then
  uso "ESPERA_CAIDA debe ser un número de segundos mayor que 0: '$ESPERA_CAIDA'"
fi
[ -d "$TRABAJO" ] || uso "no existe la carpeta TRABAJO: $TRABAJO"
[ -f "$dir/sondeo.sh" ] || uso "no está $dir/sondeo.sh"
registro_desastre="$TRABAJO/desastre.json"
[ ! -e "$registro_desastre" ] || uso "ya existe $registro_desastre: el desastre de esta ejecución ya se lanzó"
if [ -f "$TRABAJO/marcas.tsv" ] \
   && awk -F'\t' -v ej="$EJECUCION" '$2 == ej && $4 == "1 fin" { hay = 1 } END { exit !hay }' "$TRABAJO/marcas.tsv"; then
  uso "$TRABAJO/marcas.tsv ya tiene la marca «1 fin» de $EJECUCION: no se escribe otra"
fi
[ -f "$TRABAJO/sondeo-inicio.json" ] || uso "falta $TRABAJO/sondeo-inicio.json: el sondeo de esta ejecución no se inició"
manifiesto="$TRABAJO/respaldo/manifiesto.json"
[ -f "$manifiesto" ] || uso "falta $manifiesto: sin el respaldo de esta ejecución no hay nada que recuperar"
[ "$(jq -r '.ejecucion // empty' "$manifiesto" 2>/dev/null)" = "$EJECUCION" ] \
  || uso "$manifiesto no es de la ejecución $EJECUCION"

# gh desde la raíz del repositorio, que es el que da el remoto
gh_repo() { (cd "$raiz" && gh "$@"); }
ref=()
if [ -n "${RAMA:-}" ]; then ref=(--ref "$RAMA"); fi
if [ "$RECUPERACION" = workflow ]; then
  gh_repo auth status >/dev/null 2>&1 || uso "gh no tiene sesión iniciada (gh auth login)"
  gh_repo workflow view recuperacion.yml "${ref[@]}" >/dev/null 2>&1 \
    || uso "recuperacion.yml no está en GitHub${RAMA:+ en la rama $RAMA}: lanzarlo a demanda exige el workflow en la rama por defecto"
fi

umask 077
tmp=$(mktemp -d)
export KUBECONFIG="$tmp/kubeconfig"
trap 'rm -rf "$tmp"' EXIT

# kubeconfig propio en el directorio temporal: no toca ~/.kube/config de quien ejecuta
az aks get-credentials --subscription "$SUSCRIPCION" -g "$GRUPO_RECURSOS" -n "$CLUSTER" \
  --file "$KUBECONFIG" --only-show-errors || uso "no se pudo obtener el kubeconfig de $CLUSTER"
for d in "${DESPLIEGUES[@]}"; do
  imagen=$(kubectl get deployment "$d" -n "$NAMESPACE_APLICACION" \
    -o jsonpath="{.spec.template.spec.containers[?(@.name==\"$d\")].image}") \
    || uso "no se pudo leer el Deployment $d de $NAMESPACE_APLICACION"
  [ "${imagen##*:}" = "$TAG_IMAGENES" ] || uso "$d corre $imagen, no la etiqueta $TAG_IMAGENES"
  listas=$(kubectl get deployment "$d" -n "$NAMESPACE_APLICACION" -o jsonpath='{.status.readyReplicas}')
  [ "${listas:-0}" -ge 1 ] || uso "$d no tiene réplicas listas: el origen ya estaba caído"
done

url="https://$HOST_PUBLICO/api/v1/muscle-groups/"
# Código HTTP de una consulta; 000 si no hay respuesta en 5 s
consulta() { curl -s -o /dev/null -w '%{http_code}' --max-time 5 "${inseguro[@]}" "$url" || true; }
codigo=$(consulta)
[ "$codigo" = 200 ] || uso "el origen no responde 200 por $url (código $codigo): ya estaba caído"

# Microsegundos desde 1970 a hora UTC con segundos, truncada; y una duración en segundos con coma
hora_marca() { date -u -d "@$(($1 / 1000000))" +%Y-%m-%dT%H:%M:%SZ; }
hora_ms() { date -u -d "@$(($1 / 1000000))" +%H:%M:%S,"$(printf '%03d' $(($1 % 1000000 / 1000)))"; }
segundos() { printf '%d,%03d' $(($1 / 1000000)) $(($1 % 1000000 / 1000)); }

# Registro de lo hecho, también cuando algo falla después de empezar
t0_us="" escalado_us="" primera_us="" t1_us="" lanzado_us="" ejecucion_github=""
: >"$tmp/consultas"
escribir_registro() {
  jq -n --arg ejecucion "$EJECUCION" --arg url "$url" --arg tag "$TAG_IMAGENES" --arg recuperacion "$RECUPERACION" \
    --arg emisor "$EMISOR_RECUPERACION" --arg rama "${RAMA:-}" --argjson confirmaciones "$CONFIRMACIONES" \
    --argjson espera "$ESPERA_CAIDA" --arg t0 "$t0_us" --arg escalado "$escalado_us" \
    --arg primera "$primera_us" --arg t1 "$t1_us" --arg lanzado "$lanzado_us" \
    --arg marca_t1 "${t1_us:+$(hora_marca "$t1_us")}" --arg github "$ejecucion_github" \
    --rawfile consultas "$tmp/consultas" '
    def numero: if . == "" then null else tonumber end;
    {
      ejecucion: $ejecucion,
      recuperacion: $recuperacion,
      url: $url,
      t0_ejecutor_us: ($t0 | numero),
      escalado_a_cero_us: ($escalado | numero),
      consultas: [$consultas | splits("\n") | select(length > 0) | split(" ")
                  | {hora_us: (.[0] | tonumber), codigo: .[1]}],
      confirmaciones: $confirmaciones,
      espera_caida_s: $espera,
      caida_observada_us: ($primera | numero),
      t1_us: ($t1 | numero),
      marca_t1: (if $marca_t1 == "" then null else $marca_t1 end),
      workflow: {
        rama: (if $rama == "" then null else $rama end),
        tag_imagenes: $tag,
        emisor_certificado: $emisor,
        lanzado_us: ($lanzado | numero),
        ejecucion_github: (if $github == "" then null else ($github | fromjson) end)
      }
    }' >"$registro_desastre"
}

# ---- 1. t0: sondeo.sh parar marca t0 y para el sondeo ----
echo "DESASTRE: 1. t0 y parada del sondeo"
bash "$dir/sondeo.sh" parar
codigo=$?
case "$codigo" in
  0) ;;
  2) uso "sondeo.sh parar no hizo nada (código 2): el origen sigue en pie" ;;
  *) fallo "sondeo.sh parar terminó con $codigo: t0 puede haber quedado marcada (ver marcas.tsv y sondeo-parada.json). La pérdida no se podría contrastar, así que la ejecución no vale; la aplicación del origen sigue en pie. Se repite con otra ejecución" ;;
esac
# El código 0 no basta: t0 tiene que estar escrita de verdad, como restaurar.sh comprueba el sha256
# aunque la subida esté validada. Una sola marca t0 de la ejecución en marcas.tsv, y es la hora que
# registró parar truncada al segundo. Si no, se para aquí y no en el contraste
t0_us=$(jq -r '.t0_ejecutor_us // empty' "$TRABAJO/sondeo-parada.json" 2>/dev/null)
marca_t0=$(jq -r '.marca_t0 // empty' "$TRABAJO/sondeo-parada.json" 2>/dev/null)
marcas_t0=$(awk -F'\t' -v ej="$EJECUCION" '$2 == ej && $4 == "t0" { print $1 }' "$TRABAJO/marcas.tsv" 2>/dev/null)
if ! [[ "$t0_us" =~ ^[0-9]+$ ]] || [ -z "$marca_t0" ] || [ "$marcas_t0" != "$marca_t0" ] \
   || [ "$marca_t0" != "$(hora_marca "$t0_us")" ]; then
  fallo "sondeo.sh parar terminó con 0, pero la marca t0 de $EJECUCION no está escrita como la registró (en marcas.tsv: «${marcas_t0:-ninguna}»; en sondeo-parada.json: «${marca_t0:-ninguna}»). La ejecución no vale; la aplicación del origen sigue en pie"
fi

# ---- 2. Aplicación del origen a 0 réplicas ----
echo "DESASTRE: 2. aplicación del origen a 0 réplicas"
escalado_us=$(date +%s%6N)
if ! kubectl scale deployment "${DESPLIEGUES[@]}" -n "$NAMESPACE_APLICACION" --replicas=0; then
  escribir_registro
  fallo "no se pudo escalar a 0 ${DESPLIEGUES[*]}: t0 está marcada y el sondeo parado, pero la aplicación del origen sigue en pie"
fi

# ---- 3. t1: el origen deja de responder 200 ----
seguidas=0
limite=$((SECONDS + ESPERA_CAIDA))
while [ "$SECONDS" -lt "$limite" ]; do
  vuelta=$(date +%s%6N)
  codigo=$(consulta)
  hora=$(date +%s%6N)
  echo "$hora $codigo" >>"$tmp/consultas"
  if [ "$codigo" = 200 ]; then
    seguidas=0
    primera_us=""
  else
    seguidas=$((seguidas + 1))
    [ -n "$primera_us" ] || primera_us=$hora
  fi
  if [ "$seguidas" -ge "$CONFIRMACIONES" ]; then
    t1_us=$hora
    break
  fi
  # Una consulta por segundo: se duerme solo lo que falta. Con el segundo entero, printf '0.%06d'
  # daría 0.1000000
  resto=$((1000000 - (hora - vuelta)))
  if [ "$resto" -ge 1000000 ]; then
    sleep 1
  elif [ "$resto" -gt 0 ]; then
    sleep "$(printf '0.%06d' "$resto")"
  fi
done
if [ -z "$t1_us" ]; then
  primera_us=""
  escribir_registro
  fallo "el origen no dejó de responder 200 en $ESPERA_CAIDA s: no hay t1 ni se lanza la recuperación. t0 está marcada y la aplicación escalada a 0 (ver $registro_desastre)"
fi
t1=$(hora_marca "$t1_us")
# La misma línea que escribe el workflow con MARCA_HORA = t1
printf '%s\t%s\t%s\t%s\n' "$t1" "$EJECUCION" recuperacion "1 fin" | tee -a "$TRABAJO/marcas.tsv"
n_consultas=$(wc -l <"$tmp/consultas")
echo "DESASTRE: 3. primera respuesta distinta de 200 a las $(hora_ms "$primera_us"); t1 = $t1, la $CONFIRMACIONES.ª seguida, tras $n_consultas consultas"
if [ -n "$t0_us" ]; then
  echo "DESASTRE:    de t0 a la caída observada, $(segundos $((primera_us - t0_us))) s; de t0 a t1, $(segundos $((t1_us - t0_us))) s"
fi
escribir_registro

# ---- 4. Recuperación manual: no se lanza nada ----
if [ "$RECUPERACION" = manual ]; then
  echo "DESASTRE: 4. recuperación manual: no se lanza ningún workflow; se sigue a mano desde el paso 2 (terraform/docs/runbook-recuperacion-manual.md)"
  echo "DESASTRE: registro en $registro_desastre"
  exit 0
fi

# ---- 4. Lanzamiento del workflow ----
lanzar=(workflow run recuperacion.yml "${ref[@]}" -f accion=recuperar -f "ejecucion=$EJECUCION" -f "t1=$t1"
        -f "tag_imagenes=$TAG_IMAGENES" -f "emisor_certificado=$EMISOR_RECUPERACION")
lanzado_us=$(date +%s%6N)
if ! gh_repo "${lanzar[@]}"; then
  lanzado_us=""
  escribir_registro
  fallo "no se pudo lanzar recuperacion.yml. t1 está marcada: se lanza a mano, desde la raíz del repositorio y antes de 30 min desde t1 (la guarda del workflow), con: gh ${lanzar[*]}"
fi
# La ejecución creada: la primera de workflow_dispatch creada desde el lanzamiento, con 5 s de margen
# por el reloj de GitHub. No encontrarla no impide nada: el lanzamiento ya se aceptó
for _ in $(seq 1 15); do
  ejecucion_github=$(gh_repo run list --workflow recuperacion.yml --event workflow_dispatch --limit 10 \
      --json databaseId,createdAt,url 2>/dev/null \
    | jq -c --argjson desde $((lanzado_us / 1000000 - 5)) \
        '[.[] | select((.createdAt | fromdateiso8601) >= $desde)] | sort_by(.createdAt) | first // empty' 2>/dev/null)
  [ -n "$ejecucion_github" ] && break
  sleep 2
done
escribir_registro
if [ -n "$ejecucion_github" ]; then
  echo "DESASTRE: 4. recuperacion.yml lanzado: ejecución $(jq -r .databaseId <<<"$ejecucion_github"), $(jq -r .url <<<"$ejecucion_github")"
else
  echo "AVISO: recuperacion.yml se lanzó, pero no se encontró su ejecución en 30 s: buscarla con «gh run list --workflow recuperacion.yml»"
fi
echo "DESASTRE: registro en $registro_desastre"
