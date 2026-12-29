#!/usr/bin/env bash
# Compara el estado de la base restaurada con el del manifiesto del respaldo: decide el paso 7.
#
# Uso: scripts/recuperacion/comparar-estado.sh <manifiesto> <restaurado>
#   manifiesto  manifiesto.json de scripts/recuperacion/respaldo.sh: se compara su campo estado.
#   restaurado  salida de scripts/recuperacion/estado-base.sql en la base restaurada.
#
# Exige:
#   - las mismas migraciones, como conjunto de [app, name];
#   - las mismas tablas de public, sin que sobre ni falte ninguna: una tabla que falta no cuenta como
#     una tabla con 0 filas;
#   - el mismo conteo en cada tabla;
#   - el sondeo restaurado de 1 a k sin huecos, con k el máximo del sondeo en el manifiesto.
# Un manifiesto sin migraciones, sin las tablas django_migrations o sondeo, o sin filas del sondeo
# no sirve de referencia: es un error de entrada, no una coincidencia vacía.
#
# Requisitos: bash y jq.
# Código de salida: 0 si coincide; 1 si no, con cada diferencia en una línea; 2 si una entrada no es
# válida: no existe, está vacía, no es un solo objeto JSON o no tiene el formato de estado-base.sql.
set -uo pipefail

uso() { echo "ERROR: $*" >&2; exit 2; }

[ $# -eq 2 ] || uso "uso: $0 <manifiesto> <restaurado>"
manifiesto=$1
restaurado=$2
command -v jq >/dev/null 2>&1 || uso "falta la herramienta jq"
for f in "$manifiesto" "$restaurado"; do
  [ -f "$f" ] || uso "no existe $f"
  [ -s "$f" ] || uso "está vacío: $f"
  jq -e -s 'length == 1 and (.[0] | type) == "object"' "$f" >/dev/null 2>&1 \
    || uso "no es un solo objeto JSON: $f"
done

# Formato de estado-base.sql: conteos enteros no negativos; mínimo y máximo del sondeo nulos sin filas
DEFINICIONES='
def entero: type == "number" and . == floor and . >= 0;
def estado_valido:
  type == "object"
  and (.migraciones | type) == "array"
  and all(.migraciones[]; type == "array" and length == 2 and all(.[]; type == "string"))
  and (.tablas | type) == "object"
  and all(.tablas[]; entero)
  and (.sondeo | type) == "object"
  and (.sondeo.filas | entero)
  and all(.sondeo.min, .sondeo.max; . == null or entero);
'

error=$(jq -r "$DEFINICIONES"'
  .estado as $e
  | if ($e | estado_valido | not) then "el manifiesto no tiene un estado con el formato de estado-base.sql"
    elif ($e.migraciones | length) == 0 then "el manifiesto no tiene migraciones"
    elif ($e.tablas | has("public.django_migrations") | not) then "el manifiesto no tiene la tabla django_migrations"
    elif ($e.tablas | has("public.sondeo") | not) then "el manifiesto no tiene la tabla sondeo"
    elif $e.sondeo.filas < 1 or $e.sondeo.max == null then "el manifiesto no tiene filas del sondeo"
    elif $e.sondeo.min != 1 or $e.sondeo.filas != $e.sondeo.max then
      "el sondeo del manifiesto tiene huecos: \($e.sondeo.filas) filas de la \($e.sondeo.min) a la \($e.sondeo.max)"
    else empty end' "$manifiesto") || uso "no se pudo leer el manifiesto: $manifiesto"
[ -z "$error" ] || uso "$error ($manifiesto)"
jq -e "$DEFINICIONES"'estado_valido' "$restaurado" >/dev/null 2>&1 \
  || uso "el estado restaurado no tiene el formato de estado-base.sql ($restaurado)"

diferencias=$(jq -r --slurpfile m "$manifiesto" '
  $m[0].estado as $a | . as $b | $a.sondeo.max as $k
  | def nombre: join(".");
  (($a.migraciones - $b.migraciones)[] | "falta la migración \(nombre)"),
  (($b.migraciones - $a.migraciones)[] | "sobra la migración \(nombre)"),
  ((($a.tablas | keys) - ($b.tablas | keys))[] | "falta la tabla \(.)"),
  ((($b.tablas | keys) - ($a.tablas | keys))[] | "sobra la tabla \(.)"),
  (($a.tablas | keys[]) as $t | select(($b.tablas | has($t)) and $b.tablas[$t] != $a.tablas[$t])
    | "la tabla \($t) tiene \($b.tablas[$t]) filas y en el manifiesto \($a.tablas[$t])"),
  ($b.sondeo as $s
    | if $s.filas == 0 then "el sondeo restaurado está vacío; en el manifiesto llega a \($k)"
      else
        (if $s.min != 1 then "el sondeo restaurado empieza en \($s.min), no en 1" else empty end),
        (if $s.max != $k then "el sondeo restaurado llega a \($s.max) y el del manifiesto a \($k)" else empty end),
        (if $s.filas != $s.max - $s.min + 1 then
           "el sondeo restaurado tiene huecos: \($s.filas) filas de la \($s.min) a la \($s.max)"
         else empty end)
      end)
  ' "$restaurado") || uso "no se pudieron comparar $manifiesto y $restaurado"

if [ -z "$diferencias" ]; then
  jq -r '"COINCIDE: \(.estado.migraciones | length) migraciones, \(.estado.tablas | length) tablas con los mismos conteos y el sondeo de 1 a \(.estado.sondeo.max)"' "$manifiesto"
  exit 0
fi
n=$(grep -c . <<<"$diferencias")
if [ "$n" = 1 ]; then echo "NO COINCIDE con el manifiesto (1 diferencia):"; else echo "NO COINCIDE con el manifiesto ($n diferencias):"; fi
while IFS= read -r d; do printf '  - %s\n' "$d"; done <<<"$diferencias"
exit 1
