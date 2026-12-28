#!/usr/bin/env bash
# Verificación funcional de la aplicación publicada, desde quien ejecuta. Tres comprobaciones:
#   1. Disponibilidad: GET <url>/api/v1/muscle-groups/ responde 200 con la lista de grupos
#      musculares, cada uno con id, name y exercise_count. Con reintentos, como el criterio de
#      respuesta: el nombre puede tardar en resolver desde quien ejecuta.
#   2. Consulta filtrada: para cada grupo, GET <url>/api/v1/exercises/?muscle_group=<id> devuelve
#      tantos ejercicios como su exercise_count, y todos tienen ese grupo.
#   3. Datos persistidos: el exercise_count de cada grupo, por nombre, es el de la referencia.
# Si falla la 1, la 2 y la 3 se informan como fallidas sin comprobar. Cada línea dice los intentos
# o reintentos que usó, también si pasa, y la línea RESULTADO los resume: un reintento que acaba
# bien queda a la vista.
#
# Uso: scripts/verificar-funcional.sh [--inseguro] [--resolver <ipv4>] <url> <referencia>
#   url          URL pública de la aplicación (terraform output -raw url).
#   referencia   JSON con el exercise_count de cada grupo muscular: la salida conteos
#                (terraform output -json conteos) o una lista con el formato de db/conteos.json.
#   --inseguro   no verifica el certificado (emisor letsencrypt-staging).
#   --resolver   conecta a esa dirección en lugar de la que da el DNS para el nombre de la URL, con
#                el mismo nombre en el SNI y en la cabecera Host: el certificado y el host permitido
#                se comprueban contra el nombre (curl --resolve). Sirve para verificar un entorno
#                antes de que el nombre apunte a él. El informe empieza con la línea «Resolución:».
#   Las opciones van en cualquier orden, antes de la URL.
#
# Reintentos y tiempos, con variables opcionales:
#   TIEMPO_MAXIMO (10 s)     lo que puede durar cada intento.
#   REINTENTOS (5)           reintentos de la comprobación 1.
#   ESPERA_REINTENTO (10 s)  espera antes de cada reintento.
#   Las consultas filtradas comparten 2 reintentos en total. Si una los agota, las siguientes no
#   se lanzan y se informan como sin comprobar.
# Tiempo de los intentos fallidos, como mucho:
#   en la 1, (REINTENTOS + 1) × TIEMPO_MAXIMO + REINTENTOS × ESPERA_REINTENTO;
#   en la 2, 3 × TIEMPO_MAXIMO + 2 × ESPERA_REINTENTO.
#   Con errores inmediatos (503, conexión rechazada) solo cuentan las esperas.
#
# Requisitos: bash, curl y jq.
# Código de salida: 0 si pasan las tres; si alguna falla, el número de la primera que falla, después
# de informar de las tres; 4 si los argumentos no son válidos, la referencia no se puede leer o falta
# una herramienta. Con 4 no se comprueba nada.

set -uo pipefail

for herramienta in curl jq; do
  command -v "$herramienta" >/dev/null 2>&1 || { echo "Falta la herramienta: $herramienta" >&2; exit 4; }
done
uso() { echo "Uso: $0 [--inseguro] [--resolver <ipv4>] <url> <referencia>" >&2; exit 4; }

inseguro=0
resolver=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --inseguro) inseguro=1; shift ;;
    --resolver) [ "$#" -ge 2 ] || uso; resolver=$2; shift 2 ;;
    --*) uso ;;
    *) break ;;
  esac
done
[ "$#" -eq 2 ] || uso
URL=${1%/}
[[ "$URL" =~ ^https?://[^/]+ ]] || { echo "La URL debe empezar por http:// o https://: $1" >&2; exit 4; }
# Con --resolver, el nombre y el puerto de la URL (443 o 80 por defecto) van a curl --resolve
if [ -n "$resolver" ]; then
  [[ "$URL" =~ ^(https?)://([^/:@]+)(:([0-9]+))?(/.*)?$ ]] \
    || { echo "Con --resolver, la URL tiene que ser <esquema>://<nombre>[:<puerto>][/<ruta>]: $1" >&2; exit 4; }
  nombre=${BASH_REMATCH[2]}
  puerto=${BASH_REMATCH[4]:-$([ "${BASH_REMATCH[1]}" = https ] && echo 443 || echo 80)}
  octeto='(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])'
  [[ "$resolver" =~ ^$octeto\.$octeto\.$octeto\.$octeto$ ]] \
    || { echo "--resolver necesita una dirección IPv4, no un nombre: $resolver" >&2; exit 4; }
fi
TIEMPO_MAXIMO=${TIEMPO_MAXIMO:-10}
REINTENTOS=${REINTENTOS:-5}
ESPERA_REINTENTO=${ESPERA_REINTENTO:-10}
REINTENTOS_FILTRADAS=2
if ! [[ "$REINTENTOS" =~ ^[0-9]+$ && "$ESPERA_REINTENTO" =~ ^[0-9]+$ && "$TIEMPO_MAXIMO" =~ ^[1-9][0-9]*$ ]]; then
  echo "REINTENTOS y ESPERA_REINTENTO deben ser enteros, y TIEMPO_MAXIMO un entero mayor que 0" >&2
  exit 4
fi

# Referencia como {nombre: exercise_count}, con las claves ordenadas para compararla como texto
if ! referencia=$(jq -cS '
    (if type == "array" then map({(.name): .exercise_count}) | add else . end) as $r
    | if ($r | type) == "object" and ($r | length) > 0 and all($r[]; type == "number") then $r
      else error("formato no admitido") end' "$2" 2>/dev/null); then
  echo "No se pudo leer la referencia $2: se espera la salida conteos o el formato de db/conteos.json" >&2
  exit 4
fi

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
opciones_curl=(-sS --fail --max-time "$TIEMPO_MAXIMO" -o "$T/cuerpo")
if [ "$inseguro" = 1 ]; then opciones_curl+=(--insecure); fi
if [ -n "$resolver" ]; then opciones_curl+=(--resolve "$nombre:$puerto:$resolver"); fi

codigo=0
reintentos_1=0
reintentos_2=0
fallo() {
  echo "FALLO [$1] $2"
  if [ "$codigo" -eq 0 ] || [ "$1" -lt "$codigo" ]; then codigo=$1; fi
}
ok() { echo "OK    [$1] $2"; }
terminar() {
  local reintentos="reintentos: $reintentos_1 en la disponibilidad, $reintentos_2 en las consultas filtradas"
  echo
  if [ "$codigo" -eq 0 ]; then
    echo "RESULTADO: la aplicación responde, filtra y sirve los datos de la referencia ($reintentos)."
  else
    echo "RESULTADO: falla la comprobación $codigo (código de salida $codigo; $reintentos)."
  fi
  exit "$codigo"
}

# GET de una ruta con hasta <reintentos>: el cuerpo en $T/cuerpo, el error de curl del último
# intento en $T/error y los reintentos usados en $usados
obtener() {
  usados=0
  until curl "${opciones_curl[@]}" "$URL$1" 2>"$T/error"; do
    [ "$usados" -lt "$2" ] || return 1
    usados=$((usados + 1))
    sleep "$ESPERA_REINTENTO"
  done
}
# El error de curl es su línea «curl: (n) ...»: algunos, como el de certificado, siguen con una explicación
error_curl() { grep -m 1 -E '^curl: \([0-9]+\)' "$T/error" || grep -v '^[[:space:]]*$' "$T/error" | tail -n 1; }

if [ -n "$resolver" ]; then echo "Resolución: $nombre:$puerto → $resolver (--resolver), sin DNS"; fi

# ---------- 1. Disponibilidad ----------
ruta=/api/v1/muscle-groups/
obtener "$ruta" "$REINTENTOS"; respuesta=$?
reintentos_1=$usados
intentos="intentos: $((usados + 1))"
if [ "$respuesta" -ne 0 ]; then
  fallo 1 "GET $URL$ruta no responde 200 ($intentos): $(error_curl)"
elif ! jq -e 'type == "array" and length > 0
      and all(.[]; (.id | type) == "number" and (.name | type) == "string" and (.exercise_count | type) == "number")' \
      "$T/cuerpo" >/dev/null 2>&1; then
  fallo 1 "GET $URL$ruta responde 200, pero no con la lista de grupos musculares con id, name y exercise_count ($intentos)"
else
  grupos=$(cat "$T/cuerpo")
  ok 1 "GET $URL$ruta responde 200 con la lista de grupos musculares (grupos: $(jq length <<<"$grupos"), $intentos)"
fi
if [ "$codigo" -ne 0 ]; then
  fallo 2 "sin comprobar: la API no está disponible"
  fallo 3 "sin comprobar: la API no está disponible"
  terminar
fi
n_grupos=$(jq length <<<"$grupos")

# ---------- 2. Consulta filtrada ----------
problemas=()
ejercicios=0
quedan=$REINTENTOS_FILTRADAS
agotados=0
sin_comprobar=0
while IFS=$'\t' read -r id nombre cuenta; do
  if [ "$agotados" = 1 ]; then sin_comprobar=$((sin_comprobar + 1)); continue; fi
  ruta="/api/v1/exercises/?muscle_group=$id"
  obtener "$ruta" "$quedan"; respuesta=$?
  quedan=$((quedan - usados))
  if [ "$respuesta" -ne 0 ]; then
    problemas+=("$nombre: GET $ruta no responde 200: $(error_curl)")
    agotados=1
    continue
  fi
  problema=$(jq -r --argjson id "$id" --argjson n "$cuenta" '
    if type != "array" then "no devuelve una lista"
    elif length != $n then "devuelve \(length) y su exercise_count es \($n)"
    elif any(.[]; ([.muscle_groups[]?.id] | index([$id])) == null) then "devuelve ejercicios sin ese grupo"
    else empty end' "$T/cuerpo" 2>/dev/null) || problema="la respuesta no es JSON"
  if [ -n "$problema" ]; then
    problemas+=("$nombre (id $id): $problema")
  else
    ejercicios=$((ejercicios + cuenta))
  fi
done < <(jq -r '.[] | [.id, .name, .exercise_count] | @tsv' <<<"$grupos")
reintentos_2=$((REINTENTOS_FILTRADAS - quedan))
if [ "$sin_comprobar" -gt 0 ]; then
  problemas+=("se agotaron los reintentos compartidos de las consultas filtradas (grupos sin comprobar: $sin_comprobar)")
fi
reintentos="reintentos: $reintentos_2 de $REINTENTOS_FILTRADAS"
if [ "${#problemas[@]}" -eq 0 ]; then
  ok 2 "GET /api/v1/exercises/?muscle_group=<id> devuelve en cada grupo sus exercise_count ejercicios, todos con ese grupo (grupos: $n_grupos, ejercicios: $ejercicios, $reintentos)"
else
  fallo 2 "la consulta filtrada falla: $(printf '%s; ' "${problemas[@]}" | sed 's/; $//') ($reintentos)"
fi

# ---------- 3. Datos persistidos ----------
servidos=$(jq -cS 'map({(.name): .exercise_count}) | add' <<<"$grupos")
if [ "$servidos" = "$referencia" ]; then
  ok 3 "el exercise_count de cada grupo coincide con la referencia (grupos: $n_grupos)"
else
  diferencias=$(jq -rn --argjson s "$servidos" --argjson r "$referencia" '
    [([$s, $r] | map(keys) | add | unique)[] as $k | select($s[$k] != $r[$k])
     | "\($k): API \($s[$k] // "sin el grupo"), referencia \($r[$k] // "sin el grupo")"] | join("; ")')
  fallo 3 "los exercise_count no coinciden con la referencia: $diferencias"
fi

terminar
