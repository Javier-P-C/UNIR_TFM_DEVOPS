#!/usr/bin/env bash
# Criterio de «no queda nada» después de destruir la recuperación en AWS: la parte 3 del inventario
# sin ningún servicio de AWS, y cada fila de AWS de la parte 2 confirmada como inexistente en su API.
# Es el criterio de la sesión («la parte 3 vacía, y cualquier fila de la parte 2 confirmada como
# inexistente en la API de su propia nube»), limitado a AWS: lo de Azure es de la destrucción del
# origen, que tiene su propio inventario.
#
# El código del inventario no basta: la API de etiquetado conserva durante horas entradas de recursos
# ya borrados y de llamadas CreateSubnet rechazadas (mediciones/evidencias/hallazgo-subredes-rechazadas.tsv),
# así que el inventario termina con 1 aunque no quede nada. Y sin sesión de Azure, como en el workflow,
# termina con 3 aunque AWS esté limpio.
#
# Orden:
#   1. Ejecuta scripts/inventario-recursos.sh con SALIDA. Su código no decide nada.
#   2. Guardas sobre lo que devolvió: el TSV con su cabecera; ningún aviso de la consulta de AWS de la
#      parte 1; y alguna fila de AWS, aunque sea de la capa base, que siempre tiene recursos de AWS
#      etiquetados. Sin filas de AWS, sea cual sea la causa, el inventario no consultó AWS o consultó
#      otra cuenta o región, y no se puede confirmar nada.
#   3. Parte 3: cada línea de AWS es un servicio activo; cada aviso de AWS, una consulta que no se pudo
#      hacer. Las de Azure no cuentan. Sin la parte 3 no se puede confirmar nada.
#   4. Parte 2: cada fila de AWS fuera de la capa base, de cualquier ejecución, se consulta en su API
#      (subredes, NAT, reglas de grupo de seguridad y parámetros de Parameter Store). De otro tipo no
#      se puede confirmar, y sale como OTRO TIPO. Solo un error NotFound cuenta como inexistente; un
#      NAT en deleted también.
#   5. DB_HOST, directamente en Parameter Store, tenga fila en la parte 2 o no.
# Deja <SALIDA>.tsv (el inventario), <SALIDA>.txt (su salida, sus avisos, su código y cada
# comprobación, con el resultado en la última línea) y <SALIDA>-residuos.tsv (una línea por
# comprobación: origen, tipo, nombre, resultado y detalle).
# Una sola pasada: los reintentos, mientras algo se está borrando, los pone quien lo llama.
#
# Variables de entorno, ninguna sensible: SALIDA (prefijo de los tres archivos, que no pueden existir),
# PREFIJO_PARAMETROS (el de Parameter Store del backend, para DB_HOST) y AWS_REGION (us-east-1 si falta).
# Requisitos: bash, aws v2 con sesión, az (el inventario lo exige aunque no haya sesión) y jq.
# Código de salida: 0 si se cumple el criterio; 1 si queda algo (aunque haya además cosas sin
# confirmar); 3 si no queda nada confirmado pero algo no se pudo comprobar; 2 si la entrada no es
# válida o falta una herramienta, y entonces no se consulta nada.
set -uo pipefail

export AWS_REGION="${AWS_REGION:-us-east-1}" AWS_PAGER=""
dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
inventario="$(cd "$dir/.." && pwd)/inventario-recursos.sh"
CABECERA=$'nube\tentorno\tejecucion\ttipo\tnombre\tgrupo'

uso() { echo "ERROR: $*" >&2; exit 2; }

[ $# -eq 0 ] || uso "uso: $0, sin argumentos: todo va en variables de entorno"
for v in SALIDA PREFIJO_PARAMETROS; do
  [ -n "${!v:-}" ] || uso "falta la variable $v"
done
for h in aws az jq; do
  command -v "$h" >/dev/null 2>&1 || uso "falta la herramienta $h"
done
[ -f "$inventario" ] || uso "no está $inventario"
# SALIDA viene del entorno, como en el inventario; no es una errata de la variable local salida (SC2153)
# shellcheck disable=SC2153
[ -d "$(dirname "$SALIDA")" ] || uso "no existe la carpeta de SALIDA: $(dirname "$SALIDA")"
for f in "$SALIDA.tsv" "$SALIDA.txt" "$SALIDA-residuos.tsv"; do
  [ ! -e "$f" ] || uso "ya existe $f: no se sobrescribe"
done

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
resultados="$SALIDA-residuos.tsv"
printf 'origen\ttipo\tnombre\tresultado\tdetalle\n' >"$resultados"
: >"$tmp/informe"
quedan=0
sin_confirmar=0
comprobaciones=0

# Una línea por comprobación, en el registro y en la salida. EXISTE y ACTIVO: queda algo. OTRO TIPO y
# NO SE PUDO COMPROBAR: sin confirmar. El detalle va en una sola línea, sin tabuladores
anotar() {  # origen tipo nombre resultado detalle
  local detalle
  detalle=$(printf '%s' "$5" | tr '\t\n\r' '   ' | sed 's/  */ /g; s/^ //; s/ $//')
  printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$detalle" >>"$resultados"
  printf '%-20s %s: %s %s%s\n' "$4" "$1" "$2" "$3" "${detalle:+ ($detalle)}" | tee -a "$tmp/informe"
  comprobaciones=$((comprobaciones + 1))
  case "$4" in
    EXISTE | ACTIVO) quedan=$((quedan + 1)) ;;
    "no existe") ;;
    *) sin_confirmar=$((sin_confirmar + 1)) ;;
  esac
}
nota() { echo "$*" | tee -a "$tmp/informe"; }
# El código de un error de la CLI de AWS: «An error occurred (InvalidSubnetID.NotFound) when calling…»
codigo_error() { sed -n 's/.*An error occurred (\([^)]*\)).*/\1/p' <<<"$1" | head -n 1; }

# ---- 1. Inventario ----
SALIDA="$SALIDA" bash "$inventario" >"$tmp/salida" 2>"$tmp/avisos"
codigo_inventario=$?
nota "Inventario: scripts/inventario-recursos.sh terminó con $codigo_inventario (no decide: se comprueba lo que devolvió)"

# ---- 2. Guardas sobre lo que devolvió el inventario ----
tsv_valido=si
if [ ! -f "$SALIDA.tsv" ] || [ "$(head -n 1 "$SALIDA.tsv")" != "$CABECERA" ]; then
  tsv_valido=no
  anotar inventario tsv "$SALIDA.tsv" "NO SE PUDO COMPROBAR" "el inventario no dejó su TSV con la cabecera esperada"
fi
guardas_parte1() {
  if grep -q '^Aviso: no se pudo consultar AWS' "$tmp/avisos"; then
    anotar inventario aws "parte 1" "NO SE PUDO COMPROBAR" "falló la consulta de AWS de la parte 1 (API de etiquetado)"
  fi
  # El síntoma, sea cual sea la causa: la capa base siempre tiene recursos de AWS etiquetados
  if [ "$tsv_valido" = si ] && ! awk -F'\t' 'NR > 1 && $1 == "aws" { hay = 1 } END { exit !hay }' "$SALIDA.tsv"; then
    anotar inventario aws "parte 1" "NO SE PUDO COMPROBAR" "el inventario no trae ninguna fila de AWS, ni de la capa base (código $codigo_inventario)"
  fi
}
guardas_parte1

# ---- 3. Parte 3: servicios de costo activos, sin etiquetas ----
leer_parte3() {
  local linea servicio valor
  if ! grep -q '^== 3\. ' "$tmp/salida"; then
    anotar parte3 - - "NO SE PUDO COMPROBAR" "la salida del inventario no tiene la parte 3"
    return
  fi
  while IFS= read -r linea; do
    case "$linea" in
      "" | "  Ninguno.") ;;
      # Del origen en Azure: no cuentan
      "  azure "* | "  Aviso: no se pudo consultar azure "*) ;;
      "  Aviso: no se pudo consultar aws "*)
        servicio=${linea#  Aviso: no se pudo consultar }
        anotar parte3 "${servicio%%: *}" - "NO SE PUDO COMPROBAR" "${linea#  }"
        ;;
      "  aws "*)
        servicio=${linea#  }
        valor=${servicio#*: }
        anotar parte3 "${servicio%%: *}" "$valor" ACTIVO ""
        ;;
      *) anotar parte3 - - "NO SE PUDO COMPROBAR" "línea de la parte 3 que no se reconoce: $linea" ;;
    esac
  done < <(awk '/^== 3\. / { dentro = 1; next } dentro && /^$/ { exit } dentro' "$tmp/salida")
}
leer_parte3

# ---- 4. Parte 2: cada fila de AWS fuera de la capa base, en su API ----
comprobar_fila() {  # tipo nombre, como en el inventario: ec2 subnet/subnet-…
  local tipo=$1 nombre=$2 id=${2#*/} salida codigo
  case "$tipo:$nombre" in
    ec2:subnet/*)
      salida=$(aws ec2 describe-subnets --subnet-ids "$id" --query 'Subnets[0].State' --output text 2>&1 </dev/null) ;;
    ec2:natgateway/*)
      salida=$(aws ec2 describe-nat-gateways --nat-gateway-ids "$id" --query 'NatGateways[0].State' --output text 2>&1 </dev/null) ;;
    ec2:security-group-rule/*)
      salida=$(aws ec2 describe-security-group-rules --security-group-rule-ids "$id" \
        --query 'SecurityGroupRules[0].SecurityGroupRuleId' --output text 2>&1 </dev/null) ;;
    ssm:parameter/*)
      salida=$(aws ssm get-parameter --name "/${nombre#parameter/}" --query Parameter.Name --output text 2>&1 </dev/null) ;;
    *)
      anotar parte2 "$tipo" "$nombre" "OTRO TIPO" "sin comprobación para este tipo"
      return
      ;;
  esac
  codigo=$?
  if [ "$codigo" -ne 0 ]; then
    # Solo un NotFound del propio recurso cuenta como inexistente; cualquier otro error, no
    case "$salida" in
      *"NotFound) when calling"*) anotar parte2 "$tipo" "$nombre" "no existe" "$(codigo_error "$salida")" ;;
      *) anotar parte2 "$tipo" "$nombre" "NO SE PUDO COMPROBAR" "$salida" ;;
    esac
    return
  fi
  case "$tipo:$nombre" in
    ec2:subnet/*)
      case "$salida" in
        available | pending) anotar parte2 "$tipo" "$nombre" EXISTE "$salida" ;;
        *) anotar parte2 "$tipo" "$nombre" "NO SE PUDO COMPROBAR" "respuesta inesperada: $salida" ;;
      esac ;;
    ec2:natgateway/*)
      case "$salida" in
        deleted) anotar parte2 "$tipo" "$nombre" "no existe" "NAT en deleted" ;;
        pending | available | deleting | failed) anotar parte2 "$tipo" "$nombre" EXISTE "$salida" ;;
        *) anotar parte2 "$tipo" "$nombre" "NO SE PUDO COMPROBAR" "respuesta inesperada: $salida" ;;
      esac ;;
    ec2:security-group-rule/*)
      if [ "$salida" = "$id" ]; then anotar parte2 "$tipo" "$nombre" EXISTE "$salida"
      else anotar parte2 "$tipo" "$nombre" "NO SE PUDO COMPROBAR" "respuesta inesperada: $salida"; fi ;;
    ssm:parameter/*)
      if [ "$salida" = "/${nombre#parameter/}" ]; then anotar parte2 "$tipo" "$nombre" EXISTE "el parámetro sigue en Parameter Store"
      else anotar parte2 "$tipo" "$nombre" "NO SE PUDO COMPROBAR" "respuesta inesperada: $salida"; fi ;;
  esac
}
if [ "$tsv_valido" = si ]; then
  # Campos separados por «|»: con un tabulador, read juntaría los campos vacíos
  awk -F'\t' -v OFS='|' 'NR > 1 && $1 == "aws" && $2 != "base" { print $4, $5 }' "$SALIDA.tsv" >"$tmp/filas"
  [ -s "$tmp/filas" ] || nota "Parte 2: ninguna fila de AWS fuera de la capa base"
  while IFS='|' read -r tipo nombre; do
    comprobar_fila "$tipo" "$nombre"
  done <"$tmp/filas"
fi

# ---- 5. DB_HOST, directamente ----
comprobar_db_host() {
  local nombre="${PREFIJO_PARAMETROS%/}/DB_HOST" salida codigo
  salida=$(aws ssm get-parameter --name "$nombre" --query Parameter.Name --output text 2>&1 </dev/null)
  codigo=$?
  if [ "$codigo" -eq 0 ] && [ "$salida" = "$nombre" ]; then
    anotar db_host ssm "$nombre" EXISTE "el parámetro sigue en Parameter Store"
  elif [ "$codigo" -ne 0 ] && [[ "$salida" == *"ParameterNotFound) when calling"* ]]; then
    anotar db_host ssm "$nombre" "no existe" "ParameterNotFound"
  else
    anotar db_host ssm "$nombre" "NO SE PUDO COMPROBAR" "$salida"
  fi
}
comprobar_db_host

# ---- Resultado ----
if [ "$quedan" -gt 0 ]; then
  nota "RESULTADO: queda algo de la recuperación en AWS (queda: $quedan; sin confirmar: $sin_confirmar; comprobaciones: $comprobaciones)"
  codigo=1
elif [ "$sin_confirmar" -gt 0 ]; then
  nota "RESULTADO: no se puede confirmar que no quede nada (sin confirmar: $sin_confirmar; comprobaciones: $comprobaciones)"
  codigo=3
else
  nota "RESULTADO: no queda nada de la recuperación en AWS (comprobaciones: $comprobaciones)"
  codigo=0
fi
{
  echo "== Salida de scripts/inventario-recursos.sh (código $codigo_inventario)"
  cat "$tmp/salida"
  echo "== Avisos del inventario"
  cat "$tmp/avisos"
  echo "== Comprobaciones"
  cat "$tmp/informe"
} >"$SALIDA.txt"
exit "$codigo"
