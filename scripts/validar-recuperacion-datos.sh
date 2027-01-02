#!/usr/bin/env bash
# Validación de los scripts de datos de la recuperación (scripts/recuperacion/): comparación con el
# manifiesto, contraste del sondeo, sondeo, respaldo y restauración. Una tabla de casos con fallos
# inyectados y controles negativos, en cuatro grupos:
#   A  comparar-estado.sh sobre estados preparados (casos 1 a 19);
#   B  contrastar-filas.sh sobre filas, manifiestos, registros de parada y marcas preparados (20 a 41,
#      63 y 64), con los dos relojes desfasados 0,3 s: el desfase no debe aparecer en ningún resultado;
#   C  los scripts enteros contra dos PostgreSQL 18 en Docker, origen y destino, con SSL,
#      PGSSLMODE=require y un usuario dueño de la base que no es superusuario; el destino, con otra zona
#      horaria. az, aws, kubectl y curl son los dobles de scripts/validar-recuperacion-datos/: kubectl
#      convierte cada pod en un contenedor de la imagen postgres:18, y aws simula S3 con versiones,
#      Parameter Store y Secrets Manager (42 a 54 y 60 a 62);
#   D  lo que los scripts hacen con la nube, sobre los registros de los dobles (55 a 59).
# Varios casos de C y D comparten un recorrido: cada uno comprueba una cosa distinta. El 42 fuerza una
# ventana de escrituras durante el respaldo: una transacción bloquea 12 s una tabla de espera, así que
# el estado y pg_dump esperan dentro de la instantánea ya exportada mientras el sondeo sigue escribiendo.
# Si aun así no hubiera escrituras en esa ventana, el caso no es concluyente.
# Un caso es de fallo solo si la versión permisiva (--permisiva) lo tumba porque una desactivación le
# quita la guarda que prueba: por eso su caída es evidencia. Si la pasa, es un control. El 20 y el 21
# del grupo B son de fallo: comprueban los valores que calcula el contraste, y la copia no calcula
# ninguno. Un control también podría caer, si la desactivación rompiera su premisa y no la propiedad
# que mide; aquí no cae ninguno.
#
# Uso: scripts/validar-recuperacion-datos.sh [--permisiva] [<registro.tsv>]
#   <registro.tsv>  dónde escribir el registro; si ya existe, no se sobrescribe y sale con 2. Sin él,
#                   solo el resumen en la salida.
#   --permisiva     pasada previa contra una copia de scripts/recuperacion/ que lo acepta todo:
#                   comparar-estado.sh y contrastar-filas.sh salen siempre con 0; uso() y fallo() no
#                   salen; sin el aviso de margen de sondeo.sh, sin la guarda de la tabla con filas del
#                   bucle, y restaurar.sh descarga la última versión del volcado en lugar de la del
#                   manifiesto. Tienen que fallar todos los casos de fallo: el que pase no prueba nada.
#
# Requisitos: bash, jq, docker con la imagen postgres:18, openssl, timeout, base64 y las coreutils de
# GNU. No usa ninguna nube.
# Código de salida: 0 si todos los casos dan lo esperado (con --permisiva, si fallan todos los casos de
# fallo); 1 si no; 3 si ninguno falla pero alguno no es concluyente; 2 si falta algo para empezar o el
# registro ya existe.
set -uo pipefail

RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ORIGINALES="$RAIZ/scripts/recuperacion"
DOBLES="$RAIZ/scripts/validar-recuperacion-datos"
TOL=2000000

permisiva=no
registro=""
for a in "$@"; do
  case "$a" in
    --permisiva) permisiva=si ;;
    -*) echo "Opción desconocida: $a" >&2; exit 2 ;;
    *) registro=$a ;;
  esac
done
if [ -n "$registro" ] && [ -e "$registro" ]; then
  echo "Ya existe $registro: el registro no se sobrescribe" >&2
  exit 2
fi
for h in jq docker openssl timeout base64 sha256sum git; do
  command -v "$h" >/dev/null 2>&1 || { echo "Falta la herramienta: $h" >&2; exit 2; }
done
docker image inspect postgres:18 >/dev/null 2>&1 || { echo "Falta la imagen postgres:18 (docker pull postgres:18)" >&2; exit 2; }

TMP=$(mktemp -d)
PREFIJO="tfm-arnes-$$"
RED="$PREFIJO-red"
ORIGEN="$PREFIJO-origen"
DESTINO="$PREFIJO-destino"
# Con CONSERVAR_TEMPORAL=1 se conservan los registros de cada ejecución en el directorio temporal.
# La invoca el trap de EXIT; shellcheck no lo ve (SC2329, informativo)
# shellcheck disable=SC2329
limpiar() {
  docker ps -aq --filter "name=$PREFIJO" | xargs -r docker rm -f >/dev/null 2>&1
  docker network rm "$RED" >/dev/null 2>&1
  if [ "${CONSERVAR_TEMPORAL:-0}" = 1 ]; then echo "Directorio temporal conservado: $TMP"; else rm -rf "$TMP"; fi
}
trap limpiar EXIT
CASOS="$TMP/casos.tsv"
REG="$TMP/registros"
mkdir -p "$REG"
: >"$CASOS"

# ---------- Scripts bajo prueba ----------
S="$TMP/scripts"
cp -R "$ORIGINALES" "$S"
# Las expresiones de sed y grep buscan un $ literal: van entre comillas simples a propósito
# shellcheck disable=SC2016
if [ "$permisiva" = si ]; then
  printf '#!/usr/bin/env bash\necho "COINCIDE (versión permisiva)"\nexit 0\n' >"$S/comparar-estado.sh"
  printf '#!/usr/bin/env bash\necho "CONTRASTE: válido (versión permisiva)"\nexit 0\n' >"$S/contrastar-filas.sh"
  sed -i -e '/^uso() {/s/ exit 2; }/ return 0; }/' -e '/^fallo() {/s/ exit 1; }/ return 0; }/' "$S"/*.sh
  sed -i "s/jq -e '.margen_us <= 0'/jq -e 'false'/" "$S/sondeo.sh"
  sed -i '/ya tiene \$filas filas/{n;s/exit 1/:/}' "$S/bucle-sondeo.sh"
  sed -i 's/--key "\$v_clave" --version-id "\$v_version"/--key "$v_clave"/' "$S/restaurar.sh"
  # La pasada no prueba nada si alguna sustitución no se aplicó
  if grep -q 'exit 2; }$' "$S/respaldo.sh" || grep -q "margen_us <= 0" "$S/sondeo.sh" \
     || ! grep -q '^  :$' "$S/bucle-sondeo.sh" || grep -q -- '--version-id "\$v_version"' "$S/restaurar.sh"; then
    echo "No se pudo preparar la versión permisiva" >&2
    exit 2
  fi
fi

# ---------- Registro de casos ----------
sanear() { tr '\t\n' '  ' | cut -c1-400; }
anotar() {  # n grupo tipo descripción esperado obtenido resultado detalle
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$(printf '%s' "$8" | sanear)" >>"$CASOS"
  printf '%3s  %s  %-8s %-15s %s\n' "$1" "$2" "$3" "$7" "$4"
  if [ "$7" != OK ]; then printf '                                 esperado: %s; obtenido: %s\n' "$5" "$6"; fi
}
veredicto() { if [ "$1" = si ]; then echo OK; else echo FALLO; fi; }
contiene() { grep -qF -- "$2" <<<"$1"; }

# ================= A. comparar-estado.sh =================
A="$TMP/a"
mkdir -p "$A"
jq -n '{
  migraciones: [["admin", "0001_initial"], ["exercises", "0001_initial"], ["exercises", "0002_b"]],
  tablas: {"public.django_migrations": 3, "public.ejercicio": 120, "public.grupo": 10, "public.sondeo": 25, "public.vacia": 0},
  sondeo: {filas: 25, min: 1, max: 25, escrito_en_max_us: 1798500025000000, escrito_en_max: "2026-12-28T23:20:25.000000Z"}
}' >"$A/estado.json"
jq '{formato: 1, ejecucion: "arnes-a", estado: .}' "$A/estado.json" >"$A/manifiesto.json"
restaurado() { jq "$1" "$A/estado.json" >"$A/r-$2.json"; echo "$A/r-$2.json"; }
manifiesto() { jq "$1" "$A/manifiesto.json" >"$A/m-$2.json"; echo "$A/m-$2.json"; }
caso_a() {  # n tipo descripción código texto manifiesto restaurado
  local salida codigo cumple=no
  salida=$(bash "$S/comparar-estado.sh" "$6" "$7" 2>&1)
  codigo=$?
  if [ "$codigo" = "$4" ] && { [ -z "$5" ] || contiene "$salida" "$5"; }; then cumple=si; fi
  anotar "$1" A "$2" "$3" "$4${5:+ «$5»}" "$codigo" "$(veredicto $cumple)" "$salida"
}
M="$A/manifiesto.json"
caso_a 1 control "Estado idéntico" 0 "COINCIDE" "$M" "$(restaurado . 1)"
caso_a 2 control "Mismas migraciones en otro orden" 0 "COINCIDE" "$M" "$(restaurado '.migraciones |= reverse' 2)"
caso_a 3 fallo "Falta una migración en lo restaurado" 1 "falta la migración exercises.0002_b" "$M" \
  "$(restaurado '.migraciones |= map(select(. != ["exercises", "0002_b"]))' 3)"
caso_a 4 fallo "Sobra una migración" 1 "sobra la migración exercises.0003_c" "$M" \
  "$(restaurado '.migraciones += [["exercises", "0003_c"]]' 4)"
caso_a 5 fallo "Una tabla con un conteo distinto en una fila" 1 "la tabla public.ejercicio tiene 119 filas y en el manifiesto 120" "$M" \
  "$(restaurado '.tablas["public.ejercicio"] = 119' 5)"
caso_a 6 fallo "Falta una tabla" 1 "falta la tabla public.grupo" "$M" "$(restaurado 'del(.tablas["public.grupo"])' 6)"
caso_a 7 fallo "Falta una tabla que en el manifiesto tiene 0 filas: que falte no cuenta como 0" 1 "falta la tabla public.vacia" "$M" \
  "$(restaurado 'del(.tablas["public.vacia"])' 7)"
caso_a 8 fallo "Sobra una tabla" 1 "sobra la tabla public.otra" "$M" "$(restaurado '.tablas["public.otra"] = 4' 8)"
caso_a 9 fallo "Sondeo restaurado con un hueco" 1 "el sondeo restaurado tiene huecos" "$M" \
  "$(restaurado '.sondeo.filas = 24 | .tablas["public.sondeo"] = 24' 9)"
caso_a 10 fallo "Sondeo restaurado que no empieza en 1" 1 "el sondeo restaurado empieza en 2" "$M" \
  "$(restaurado '.sondeo.min = 2 | .sondeo.filas = 24 | .tablas["public.sondeo"] = 24' 10)"
caso_a 11 fallo "Máximo del sondeo restaurado distinto del k del manifiesto" 1 "llega a 24 y el del manifiesto a 25" "$M" \
  "$(restaurado '.sondeo.max = 24 | .sondeo.filas = 24 | .tablas["public.sondeo"] = 24' 11)"
caso_a 12 fallo "Base restaurada sin ninguna tabla" 1 "el sondeo restaurado está vacío" "$M" \
  "$(restaurado '.tablas = {} | .migraciones = [] | .sondeo = {filas: 0, min: null, max: null, escrito_en_max_us: null, escrito_en_max: null}' 12)"
caso_a 13 fallo "Manifiesto sin django_migrations" 2 "el manifiesto no tiene la tabla django_migrations" \
  "$(manifiesto 'del(.estado.tablas["public.django_migrations"])' 13)" "$(restaurado . 13)"
caso_a 14 fallo "Manifiesto sin sondeo" 2 "el manifiesto no tiene la tabla sondeo" \
  "$(manifiesto 'del(.estado.tablas["public.sondeo"])' 14)" "$(restaurado . 14)"
echo '{}' >"$A/vacio.json"
caso_a 15 fallo "Los dos archivos {}: no «coinciden vacíos»" 2 "el manifiesto no tiene un estado" "$A/vacio.json" "$A/vacio.json"
caso_a 16 fallo "Un conteo como texto en vez de número" 2 "el estado restaurado no tiene el formato" "$M" \
  "$(restaurado '.tablas["public.grupo"] = "10"' 16)"
printf '{"migraciones": [' >"$A/roto.json"
caso_a 17 fallo "JSON mal formado" 2 "no es un solo objeto JSON" "$M" "$A/roto.json"
: >"$A/cero.json"
caso_a 18 fallo "Archivo vacío" 2 "está vacío" "$M" "$A/cero.json"
caso_a 19 fallo "Archivo inexistente" 2 "no existe" "$M" "$A/no-existe.json"

# ================= B. contrastar-filas.sh =================
# Reloj de la base: escrito_en(i) = T0 + i s + (37·i mód 200) ms. Quien ejecuta va 0,3 s por delante
# (DELTA); la marca «respaldo inicio» llega 50 ms después de la instantánea (LAMBDA) y la marca t0 se
# toma 200 ms antes de leer t0 en la base (MU): las latencias son siempre 250 ms.
T0=1798500000000000
DELTA=300000
MU=200000
LAMBDA=50000
ts() { echo $((T0 + $1 * 1000000 + ($1 * 37 % 200) * 1000)); }
iso() { date -u -d "@$(($1 / 1000000))" +%Y-%m-%dT%H:%M:%SZ; }
construir_b() {  # dir k n frontera_us parada_us
  local d=$1 k=$2 n=$3 hi ri t0s t0e i
  mkdir -p "$d"
  for ((i = 1; i <= n; i++)); do printf '%s\t%s\n' "$i" $((T0 + i * 1000000 + (i * 37 % 200) * 1000)); done >"$d/escritas.tsv"
  head -n "$k" "$d/escritas.tsv" >"$d/recuperadas.tsv"
  hi=$(($(ts "$k") + $4))
  ri=$((hi + LAMBDA + DELTA))
  t0s=$(($(ts "$n") - $5))
  t0e=$((t0s - MU + DELTA))
  jq -n --argjson k "$k" --argjson tk "$(ts "$k")" --argjson hi "$hi" --argjson ri "$ri" \
    '{formato: 1, ejecucion: "arnes-b", estado: {sondeo: {max: $k, escrito_en_max_us: $tk}},
      instantanea: {hora_servidor_us: $hi, marca_respaldo_inicio_us: $ri}}' >"$d/manifiesto.json"
  jq -n --argjson t0s "$t0s" --argjson t0e "$t0e" --argjson delta "$DELTA" \
    '{sondeo_escribiendo: true, estado_pod: "Running", t0_servidor_us: $t0s, t0_ejecutor_us: $t0e,
      desfase_us: $delta, incertidumbre_desfase_us: 100000}' >"$d/parada.json"
  printf '%s\tarnes-b\trecuperacion\trespaldo inicio\n%s\tarnes-b\trecuperacion\tt0\n' "$(iso "$ri")" "$(iso "$t0e")" >"$d/marcas.tsv"
}
caso_b() {  # n tipo descripción código texto dir
  local salida codigo cumple=no d=$6
  salida=$(bash "$S/contrastar-filas.sh" "$d/escritas.tsv" "$d/recuperadas.tsv" "$d/manifiesto.json" \
    "$d/parada.json" "$d/marcas.tsv" "$d/resultado.json" 2>&1)
  codigo=$?
  if [ "$codigo" = "$4" ] && { [ -z "$5" ] || contiene "$salida" "$5"; }; then cumple=si; fi
  anotar "$1" B "$2" "$3" "$4${5:+ «$5»}" "$codigo" "$(veredicto $cumple)" "$(grep -E '^(CONTRASTE|ERROR)|^  - ' <<<"$salida" | head -n 4)"
}
B="$TMP/b"
base_b() { construir_b "$B/$1" 25 60 400000 -600000; echo "$B/$1"; }

# 20: los valores exactos, calculados aquí por separado
d=$(base_b 20)
tk=$(ts 25); tn=$(ts 60); hi=$((tk + 400000)); ri=$((hi + LAMBDA + DELTA)); t0s=$((tn + 600000)); t0e=$((t0s - MU + DELTA))
obs=$((tn - tk)); marcas=$((t0e / 1000000 - ri / 1000000)); exacta=$((t0e - ri)); intervalo=$((t0s - hi))
resolucion=$((marcas * 1000000 - exacta)); latencias=$((intervalo - exacta)); bordes=$((intervalo - obs))
diferencia=$((marcas * 1000000 - obs)); cota=$((1000000 + ${bordes#-} + latencias))
salida=$(bash "$S/contrastar-filas.sh" "$d/escritas.tsv" "$d/recuperadas.tsv" "$d/manifiesto.json" "$d/parada.json" "$d/marcas.tsv" "$d/resultado.json" 2>&1)
codigo=$?
cumple=no
if [ "$codigo" = 0 ] && jq -e --argjson obs "$obs" --argjson marcas "$marcas" --argjson res "$resolucion" \
     --argjson lat "$latencias" --argjson bor "$bordes" --argjson dif "$diferencia" --argjson cota "$cota" \
     --argjson delta "$DELTA" '
     .valido and .k == 25 and .n == 60 and .no_recuperadas == {desde: 26, hasta: 60, filas: 35}
     and .perdida_observada_us == $obs and .perdida_marcas_s == $marcas and .desfase_us == $delta
     and .parada_us == -600000 and .frontera_us == 400000
     and .resolucion_us == $res and .latencias_us == $lat and $lat == 250000 and .bordes_us == $bor and $bor == 200000
     and .diferencia_us == $dif and .diferencia_us == .resolucion_us - .latencias_us + .bordes_us
     and .cota_us == $cota and (.resolucion_us | fabs) < 1000000' "$d/resultado.json" >/dev/null 2>&1; then
  cumple=si
fi
anotar 20 B fallo "Caso normal con valores conocidos: k, n, no recuperadas, las dos pérdidas, desfase, parada, frontera y el desglose (latencias 0,250 s y bordes 0,200 s con los relojes desfasados 0,3 s)" \
  "0 y los valores" "$codigo" "$(veredicto $cumple)" "$(jq -c '{perdida_observada_us, perdida_marcas_s, diferencia_us, resolucion_us, latencias_us, bordes_us, cota_us}' "$d/resultado.json" 2>/dev/null)"

d="$B/21"; construir_b "$d" 25 25 400000 -600000
caso_b 21 fallo "n = k: ninguna fila sin recuperar" 0 "no recuperadas: ninguna" "$d"
d="$B/22"; construir_b "$d" 25 60 400000 -300000000
caso_b 22 fallo "Sondeo muerto a mitad de la ventana: escrito_en(n) 300 s antes de t0" 1 "el sondeo dejó de escribir 300,000 s antes de t0" "$d"
d="$B/23"; construir_b "$d" 25 60 400000 -2000000
caso_b 23 control "escrito_en(n) 2,0 s antes de t0" 0 "CONTRASTE: válido" "$d"
d="$B/24"; construir_b "$d" 25 60 400000 -2100000
caso_b 24 fallo "escrito_en(n) 2,1 s antes de t0" 1 "el sondeo dejó de escribir 2,100 s antes de t0" "$d"
d="$B/25"; construir_b "$d" 25 60 400000 1500000
caso_b 25 control "escrito_en(n) 1,5 s después de t0: la fila que estaba en vuelo" 0 "CONTRASTE: válido" "$d"
d="$B/26"; construir_b "$d" 25 60 400000 2500000
caso_b 26 fallo "escrito_en(n) 2,5 s después de t0" 1 "el sondeo siguió escribiendo 2,500 s después de t0" "$d"
d=$(base_b 27); sed -i '40d' "$d/escritas.tsv"
caso_b 27 fallo "Hueco en lo escrito" 1 "lo escrito no va de 1 a n sin huecos ni repeticiones: falta la fila 40" "$d"
d=$(base_b 28); sed -i '10d' "$d/recuperadas.tsv"
caso_b 28 fallo "Hueco en lo recuperado" 1 "lo recuperado no va de 1 a su máximo sin huecos ni repeticiones: falta la fila 10" "$d"
d=$(base_b 29); head -n 26 "$d/escritas.tsv" >"$d/recuperadas.tsv"
caso_b 29 fallo "Lo recuperado pasa de k" 1 "hay filas recuperadas posteriores a la instantánea" "$d"
d=$(base_b 30); head -n 24 "$d/escritas.tsv" >"$d/recuperadas.tsv"
caso_b 30 fallo "Lo recuperado se queda en k − 1" 1 "lo recuperado se queda en la fila 24 y k es 25" "$d"
d=$(base_b 31); v=$(sed -n '7p' "$d/recuperadas.tsv" | cut -f2); sed -i "7s/.*/7\t$((v + 1))/" "$d/recuperadas.tsv"
caso_b 31 fallo "Misma secuencia con otro escrito_en" 1 "la fila 7 recuperada no es la misma fila" "$d"
d=$(base_b 32)
awk -F'\t' -v OFS='\t' 'NR == FNR { t[$1] = $2; next } $1 == 30 { $2 = t[31] } $1 == 31 { $2 = t[30] } 1' "$d/escritas.tsv" "$d/escritas.tsv" >"$d/e" && mv "$d/e" "$d/escritas.tsv"
caso_b 32 fallo "escrito_en no crece: dos escritores o un salto del reloj" 1 "escrito_en no crece en la fila 31" "$d"
d=$(base_b 33); : >"$d/recuperadas.tsv"
caso_b 33 fallo "No hay filas recuperadas" 1 "no hay filas recuperadas" "$d"
d=$(base_b 34); head -n 20 "$d/escritas.tsv" >"$d/e" && mv "$d/e" "$d/escritas.tsv"
caso_b 34 fallo "Lo escrito es más corto que lo recuperado" 1 "lo escrito acaba en la fila 20, antes que k (25)" "$d"
d="$B/35"; construir_b "$d" 25 60 30000000 -600000
caso_b 35 fallo "La instantánea se tomó 30 s después de escrito_en(k)" 1 "el sondeo no escribía cuando se tomó el respaldo" "$d"
d="$B/36"; construir_b "$d" 25 60 2000000 -600000
caso_b 36 control "La instantánea, 2,0 s después de escrito_en(k)" 0 "CONTRASTE: válido" "$d"
d=$(base_b 37); sed -i '/respaldo inicio$/d' "$d/marcas.tsv"
caso_b 37 fallo "Falta la marca «respaldo inicio»" 2 "tiene 0 marcas «respaldo inicio»" "$d"
d=$(base_b 38); sed -i '/\tt0$/d' "$d/marcas.tsv"
caso_b 38 fallo "Falta la marca t0" 2 "tiene 0 marcas «t0»" "$d"
d=$(base_b 39); grep 'respaldo inicio$' "$d/marcas.tsv" >"$d/otra" && cat "$d/otra" >>"$d/marcas.tsv"
caso_b 39 fallo "Dos marcas «respaldo inicio»: no se sabe cuál vale" 2 "tiene 2 marcas «respaldo inicio»" "$d"
d=$(base_b 40); jq 'del(.estado.sondeo.max)' "$d/manifiesto.json" >"$d/m" && mv "$d/m" "$d/manifiesto.json"
caso_b 40 fallo "Manifiesto sin k" 2 "el manifiesto no tiene" "$d"
d=$(base_b 41); printf 'x\t1798500001000000\n' >>"$d/escritas.tsv"
caso_b 41 fallo "Un TSV con una secuencia que no es número" 2 "no son «secuencia<tab>escrito_en»" "$d"
# 63: la marca t0 de marcas.tsv, un segundo después de la hora que registró sondeo.sh parar
d=$(base_b 63)
otra=$(iso $(($(jq .t0_ejecutor_us "$d/parada.json") + 1000000)))
awk -F'\t' -v OFS='\t' -v h="$otra" '$4 == "t0" { $1 = h } 1' "$d/marcas.tsv" >"$d/m" && mv "$d/m" "$d/marcas.tsv"
caso_b 63 fallo "La marca t0 de marcas.tsv no es la hora que registró sondeo.sh parar (un segundo más)" 1 \
  "la marca «t0» de marcas.tsv ($otra) no es la hora que registró sondeo.sh parar" "$d"
# 64: la marca «respaldo inicio» registrada 2 s antes de la instantánea, con marcas.tsv de acuerdo con
# ese registro: las latencias salen negativas (μ − 2 s = −1,8 s)
d=$(base_b 64)
antes=$(($(jq .instantanea.hora_servidor_us "$d/manifiesto.json") - 2000000 + DELTA))
jq --argjson v "$antes" '.instantanea.marca_respaldo_inicio_us = $v' "$d/manifiesto.json" >"$d/m" && mv "$d/m" "$d/manifiesto.json"
awk -F'\t' -v OFS='\t' -v h="$(iso "$antes")" '$4 == "respaldo inicio" { $1 = h } 1' "$d/marcas.tsv" >"$d/m" && mv "$d/m" "$d/marcas.tsv"
caso_b 64 fallo "Latencias negativas: la marca «respaldo inicio» registrada 2 s antes de la instantánea" 1 \
  "las latencias de las marcas salen negativas (-1,800 s)" "$d"

# ================= C y D. Los scripts enteros, con Docker y los dobles =================
NUBE="$TMP/nube"
mkdir -p "$NUBE/s3" "$NUBE/ssm/arnes/recuperacion" "$NUBE/secretos/arnes/recuperacion" \
  "$NUBE/k8s/azure/secret/arranque-base-datos" "$TMP/bin" "$TMP/t"
: >"$NUBE/llamadas.log"; : >"$NUBE/exec.log"; : >"$NUBE/estado.log"; : >"$NUBE/subidas.log"
for d in aws az curl kubectl; do cp "$DOBLES/$d" "$TMP/bin/$d"; chmod +x "$TMP/bin/$d"; done
export DOBLE_NUBE="$NUBE" DOBLE_RED="$RED" DOBLE_PREFIJO="$PREFIJO"
export PATH="$TMP/bin:$PATH"
PW_ORIGEN='Origen+Prueba/2026=a'
PW_DESTINO='Destino+Prueba/2026=b'
printf '%s' "$PW_ORIGEN" >"$NUBE/k8s/azure/secret/arranque-base-datos/APP_PASS"
printf '%s' "$PW_DESTINO" >"$NUBE/secretos/arnes/recuperacion/DB_PASSWORD"
printf '%s' "$DESTINO" >"$NUBE/ssm/arnes/recuperacion/DB_HOST"
printf '5432' >"$NUBE/ssm/arnes/recuperacion/DB_PORT"
printf 'tfm_app' >"$NUBE/ssm/arnes/recuperacion/DB_USER"
jq -n '[{id: 1, name: "Bíceps", exercise_count: 12}, {id: 2, name: "Gemelos", exercise_count: 0}, {id: 3, name: "Tríceps", exercise_count: 9}]' >"$NUBE/api.json"
export SUSCRIPCION=sub-arnes GRUPO_RECURSOS=rg-arnes CLUSTER=aks-arnes NAMESPACE=default IMAGEN=postgres:18 \
  SECRETO_NOMBRE=arranque-base-datos SECRETO_CLAVE=APP_PASS PG_HOST="$ORIGEN" PG_PUERTO=5432 DB_USUARIO=tfm_app \
  HOST_PUBLICO=arnes.invalid EMISOR_CERTIFICADO=letsencrypt-staging BUCKET=respaldos-arnes AWS_REGION=us-east-1 \
  CLUSTER_AWS=eks-arnes NAMESPACE_AWS=default PREFIJO_PARAMETROS=/arnes/recuperacion PREFIJO_SECRETOS=arnes/recuperacion

# Registro de argumentos de todos los comandos que se lanzan por nombre (caso 58): cada envoltorio anota
# su nombre y sus argumentos tal cual y ejecuta el comando real
SHIMS="$TMP/shims"
mkdir -p "$SHIMS"
for c in jq base64 sha256sum stat cut cp mkdir rm mktemp tee cat date grep sed awk head tail tr wc sleep seq \
         docker timeout ls mv chmod find sort md5sum basename dirname xargs; do
  real=$(command -v "$c") || continue
  cat >"$SHIMS/$c" <<EOF
#!/bin/bash
{ printf '%s' '$c'; printf '\x1f%s' "\$@"; printf '\n'; } >>'$TMP/argv.log'
exec '$real' "\$@"
EOF
  chmod +x "$SHIMS/$c"
done

# ---- Servidores ----
mkdir -p "$TMP/certs"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$TMP/certs/servidor.key" -out "$TMP/certs/servidor.crt" \
  -days 2 -subj /CN=arnes >/dev/null 2>&1 || { echo "No se pudo crear el certificado de prueba" >&2; exit 2; }
docker network create "$RED" >/dev/null || exit 2
servidor() {  # nombre zona-horaria contraseña-de-tfm_app
  docker run -d --name "$1" --network "$RED" -e POSTGRES_USER=admin -e POSTGRES_PASSWORD=admin-arnes \
    -v "$TMP/certs:/certs:ro" --entrypoint bash postgres:18 -c "
      install -o postgres -g postgres -m 600 /certs/servidor.key /etc/arnes.key &&
      install -o postgres -g postgres -m 644 /certs/servidor.crt /etc/arnes.crt &&
      exec docker-entrypoint.sh postgres -c ssl=on -c ssl_cert_file=/etc/arnes.crt -c ssl_key_file=/etc/arnes.key -c timezone=$2" >/dev/null
  for _ in $(seq 1 90); do
    grep -q 'PostgreSQL init process complete' < <(docker logs "$1" 2>&1) \
      && docker exec "$1" psql -U admin -d postgres -tAc 'select 1' >/dev/null 2>&1 && break
    sleep 1
  done
  docker exec "$1" psql -U admin -d postgres -q -v ON_ERROR_STOP=1 \
    -c "CREATE ROLE tfm_app LOGIN NOSUPERUSER NOCREATEDB PASSWORD '$3'" >/dev/null
}
servidor "$ORIGEN" UTC "$PW_ORIGEN" || exit 2
servidor "$DESTINO" America/Mexico_City "$PW_DESTINO" || exit 2
sql() { docker exec -i "$1" psql -X -q -tA -v ON_ERROR_STOP=1 -U admin -d "$2"; }  # SQL por la entrada
bases() {  # escenario: la base en los dos servidores, con el esquema en el origen
  echo "CREATE DATABASE $1 OWNER tfm_app" | sql "$ORIGEN" postgres
  echo "CREATE DATABASE $1 OWNER tfm_app" | sql "$DESTINO" postgres
  docker exec -i "$ORIGEN" psql -X -q -v ON_ERROR_STOP=1 -U tfm_app -d "$1" <<'SQL'
CREATE TABLE django_migrations (id serial PRIMARY KEY, app varchar(255) NOT NULL, name varchar(255) NOT NULL, applied timestamptz NOT NULL DEFAULT now());
INSERT INTO django_migrations (app, name) VALUES ('admin', '0001_initial'), ('exercises', '0001_initial'), ('exercises', '0002_b');
CREATE TABLE grupo (id serial PRIMARY KEY, nombre text UNIQUE NOT NULL);
CREATE TABLE ejercicio (id serial PRIMARY KEY, grupo_id int NOT NULL REFERENCES grupo(id), nombre text NOT NULL);
INSERT INTO grupo (nombre) SELECT 'g' || i FROM generate_series(1, 10) i;
INSERT INTO ejercicio (grupo_id, nombre) SELECT 1 + i % 10, 'e' || i FROM generate_series(1, 120) i;
CREATE TABLE espera (id int);
SQL
}
escenario() {  # base ejecución → variables del escenario y carpeta de trabajo nueva
  export DB_NOMBRE=$1 EJECUCION=$2 TRABAJO="$TMP/t/$2"
  mkdir -p "$TRABAJO"
  printf '%s' "$1" >"$NUBE/ssm/arnes/recuperacion/DB_NAME"
}
destino() { printf '%s' "$1" >"$NUBE/ssm/arnes/recuperacion/DB_NAME"; }  # base de RDS para restaurar.sh
correr() {  # registro script argumentos…
  local r=$1; shift
  timeout 900 bash "$@" >"$REG/$r.out" 2>&1
  echo $? >"$REG/$r.codigo"
}
vigilado() {  # como correr, con los argumentos de cada comando en $REG/<registro>.argv
  local r=$1; shift
  : >"$TMP/argv.log"
  PATH="$SHIMS:$PATH" timeout 900 bash "$@" >"$REG/$r.out" 2>&1
  echo $? >"$REG/$r.codigo"
  cp "$TMP/argv.log" "$REG/$r.argv"
}
cod() { cat "$REG/$1.codigo" 2>/dev/null || echo "-"; }
out() { cat "$REG/$1.out" 2>/dev/null; }
# Bloquea la tabla de espera de la base $1 hasta que la sesión del respaldo (application_name respaldo)
# esté esperándola, ya dentro de la instantánea, y la suelta 4 s después: el sondeo escribe durante
# esos 4 s. Si en 180 s no se ve esperar al respaldo, la suelta igual y no lo anota en $2.
bloquear() {  # base archivo-de-aviso
  docker exec -e PGAPPNAME=arnes-bloqueo "$ORIGEN" psql -X -q -U admin -d "$1" \
    -c "BEGIN; LOCK TABLE espera IN ACCESS EXCLUSIVE MODE; SELECT pg_sleep(600); COMMIT;" >/dev/null 2>&1 &
  local esperando
  for _ in $(seq 1 600); do
    esperando=$(echo "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'respaldo' AND wait_event_type = 'Lock'" | sql "$ORIGEN" postgres)
    if [ "${esperando:-0}" -ge 1 ]; then echo si >"$2"; break; fi
    sleep 0.3
  done
  sleep 4
  echo "SELECT pg_cancel_backend(pid) FROM pg_stat_activity WHERE application_name = 'arnes-bloqueo'" | sql "$ORIGEN" postgres >/dev/null
  wait
}
# Espera a que el sondeo de la base $1 escriba una fila más: lo que viene después empieza entre dos filas
tras_una_fila() {
  local antes ahora
  antes=$(echo "SELECT count(*) FROM public.sondeo" | sql "$ORIGEN" "$1")
  for _ in $(seq 1 100); do
    ahora=$(echo "SELECT count(*) FROM public.sondeo" | sql "$ORIGEN" "$1")
    [ "$ahora" != "$antes" ] && return 0
    sleep 0.05
  done
  return 1
}
cargar_respaldo() {  # carga las claves y VersionId que dejó respaldo.sh en su carpeta de trabajo
  # shellcheck source=/dev/null
  . "$1/respaldo/respaldo.env"
}
SONDEO_C="$PREFIJO-azure-sondeo"
marcas_t0() { grep -c $'\tt0$' "$TRABAJO/marcas.tsv" 2>/dev/null || true; }

# ---------- Recorrido 1: el normal ----------
bases s1
escenario s1 arnes-s1
T1=$TRABAJO
correr s1-iniciar "$S/sondeo.sh" iniciar
# Corte de red de 3 s del sondeo (caso 52), justo después de una fila: el intento siguiente ya empieza
# sin red. Si empezara con un intento en curso, esa conexión esperaría a la red y no fallaría.
tras_una_fila s1
docker network disconnect "$RED" "$SONDEO_C" >/dev/null 2>&1
corte=$?
sleep 3
docker network connect "$RED" "$SONDEO_C" >/dev/null 2>&1
sleep 3
rm -f "$TMP/visto-s1"
bloquear s1 "$TMP/visto-s1" &
bloqueo=$!
correr s1-respaldo "$S/respaldo.sh"
wait "$bloqueo"
visto=$(cat "$TMP/visto-s1" 2>/dev/null || echo no)
cp "$NUBE/fin-volcado" "$REG/s1-fin-volcado" 2>/dev/null
sleep 2
correr s1-parar "$S/sondeo.sh" parar
cargar_respaldo "$T1"
destino s1
vigilado s1-restaurar "$S/restaurar.sh"
vigilado s1-contraste "$S/contrastar-sondeo.sh"

# 60
cumple=no
if [ "$(cod s1-iniciar)" = 0 ] && jq -e --argjson tol "$TOL" '
     (.intervalos_us | length == 5 and all(.[]; type == "number" and . > 0 and . == floor))
     and .periodo_min_us <= .periodo_mediano_us and .periodo_mediano_us <= .periodo_max_us
     and .margen_us == $tol - .periodo_max_us and .margen_us > 0' "$T1/sondeo-inicio.json" >/dev/null 2>&1 \
   && [ "$(grep -c $'\tsondeo inicio$' "$T1/marcas.tsv")" = 1 ] \
   && [ "$(grep $'\tsondeo inicio$' "$T1/marcas.tsv" | cut -f1)" = "$(jq -r .marca_sondeo_inicio "$T1/sondeo-inicio.json")" ]; then
  cumple=si
fi
anotar 60 C control "iniciar registra el periodo de las filas 1 a 6 y el margen hasta la tolerancia, mayor que 0 con el ritmo de 1 s, y una sola marca «sondeo inicio»" \
  "0 y el registro" "$(cod s1-iniciar)" "$(veredicto $cumple)" "$(grep -m1 'periodo con las filas' "$REG/s1-iniciar.out")"

# 42
fin=$(tr -d '.' <"$REG/s1-fin-volcado" 2>/dev/null)
hi=$(jq -r .instantanea.hora_servidor_us "$T1/respaldo/manifiesto.json" 2>/dev/null)
ventana=0
if [ -n "$fin" ] && [ -n "$hi" ] && [ "$hi" != null ]; then
  ventana=$(echo "SELECT count(*) FROM public.sondeo WHERE (extract(epoch FROM escrito_en) * 1000000)::bigint > $hi AND (extract(epoch FROM escrito_en) * 1000000)::bigint < $fin" | sql "$ORIGEN" s1)
fi
if [ "$(cod s1-respaldo)" = 0 ] && [ "$(cod s1-restaurar)" = 0 ] && contiene "$(out s1-restaurar)" "COINCIDE"; then
  if [ "${ventana:-0}" -ge 1 ]; then r42=OK; else r42="NO CONCLUYENTE"; fi
else
  r42=FALLO
fi
anotar 42 C control "Respaldo con el sondeo escribiendo y restauración: coincide con el manifiesto, y hubo escrituras entre la instantánea y el fin del volcado que no entraron" \
  "0 y ventana ≥ 1" "respaldo $(cod s1-respaldo), restauración $(cod s1-restaurar), ventana $ventana filas (instantánea $hi, fin del volcado ${fin:-ninguno}; respaldo esperando al bloqueo: $visto)" \
  "$r42" "$(grep -m1 -E 'COINCIDE|NO COINCIDE' "$REG/s1-restaurar.out")"

# 44
cumple=no
m="$T1/respaldo/manifiesto.json"
if [ "$(grep -c $'\trespaldo inicio$' "$T1/marcas.tsv")" = 1 ] && [ "$(grep -c $'\trespaldo fin$' "$T1/marcas.tsv")" = 1 ] \
   && [ "$(grep -n $'\trespaldo inicio$' "$T1/marcas.tsv" | cut -d: -f1)" -lt "$(grep -n $'\trespaldo fin$' "$T1/marcas.tsv" | cut -d: -f1)" ] \
   && [ "$(grep $'\trespaldo inicio$' "$T1/marcas.tsv" | cut -f1)" = "$(jq -r '.instantanea.marca_respaldo_inicio_us / 1000000 | floor | todate' "$m")" ] \
   && jq -e '(.instantanea.marca_respaldo_inicio_us - .instantanea.hora_servidor_us | fabs) <= 1000000' "$m" >/dev/null 2>&1; then
  cumple=si
fi
anotar 44 C control "Marcas del respaldo: una «respaldo inicio» y una «respaldo fin», en ese orden; la primera es la hora registrada en el manifiesto y queda a 1 s o menos de la instantánea" \
  "una de cada" "$(grep -cE $'\trespaldo (inicio|fin)$' "$T1/marcas.tsv") marcas" "$(veredicto $cumple)" \
  "$(jq -c '.instantanea | {marca_respaldo_inicio, marca_respaldo_inicio_us, hora_servidor_us}' "$m" 2>/dev/null)"

# 49
cumple=no
zona=$(echo "SHOW timezone" | sql "$DESTINO" s1)
if [ "$(cod s1-contraste)" = 0 ] && [ "$zona" = America/Mexico_City ] && [ "$(echo "SHOW timezone" | sql "$ORIGEN" s1)" != "$zona" ]; then cumple=si; fi
anotar 49 C control "El destino con otra zona horaria: el contraste da los mismos escrito_en" \
  "0" "$(cod s1-contraste) (zona del destino: $zona)" "$(veredicto $cumple)" "$(grep -m1 '^CONTRASTE' "$REG/s1-contraste.out")"

# 50
cumple=no
p="$T1/sondeo-parada.json"
if [ "$(cod s1-parar)" = 0 ] && grep -q '^SONDEO PARADO' "$T1/sondeo.log" 2>/dev/null \
   && jq -e --argjson tol "$TOL" '.sondeo_paro_con_aviso and (.diferencia_n_t0_us | fabs) <= $tol' "$p" >/dev/null 2>&1 \
   && [ "$(cod s1-contraste)" = 0 ]; then
  cumple=si
fi
anotar 50 C control "Parada normal con el bucle real: termina solo en una vuelta, escrito_en(n) a 2 s o menos de t0 y el contraste da 0" \
  "0 y 0" "parar $(cod s1-parar), contraste $(cod s1-contraste)" "$(veredicto $cumple)" "$(grep -m1 '^SONDEO: n' "$REG/s1-parar.out")"

# 52
reintentos=$(grep -c '^SONDEO REINTENTO' "$T1/sondeo.log" 2>/dev/null || true)
if [ "$(cod s1-contraste)" = 0 ]; then
  if [ "${reintentos:-0}" -ge 1 ]; then r52=OK; else r52="NO CONCLUYENTE"; fi
else
  r52=FALLO
fi
anotar 52 C control "El sondeo sin red durante 3 s: reintenta con el mismo número, sin huecos ni duplicados, y el contraste da 0" \
  "0 con reintentos" "contraste $(cod s1-contraste), reintentos $reintentos, corte de red $( [ "$corte" = 0 ] && echo aplicado || echo 'no aplicado')" \
  "$r52" "$(grep -m1 '^SONDEO REINTENTO' "$T1/sondeo.log" 2>/dev/null)"

# 61
cumple=no
una_t0=$(marcas_t0)
coincide=$(jq -r --arg m "$(grep $'\tt0$' "$T1/marcas.tsv" | cut -f1)" \
  '(.t0_ejecutor_us / 1000000 | floor | todate) == $m and .t0_ejecutor_us <= .hora_ejecutor_despues_us' "$p" 2>/dev/null)
correr s1-parar-2 "$S/sondeo.sh" parar
mv "$p" "$p.guardado"
correr s1-parar-3 "$S/sondeo.sh" parar
mv "$p.guardado" "$p"
if [ "$una_t0" = 1 ] && [ "$coincide" = true ] && [ "$(cod s1-parar-2)" = 2 ] && [ "$(cod s1-parar-3)" = 2 ] && [ "$(marcas_t0)" = 1 ]; then
  cumple=si
fi
anotar 61 C fallo "parar escribe una sola marca t0, con la hora de justo antes del aviso; repetir parar sale con 2 sin otra marca, con el registro de la parada y solo con la marca" \
  "1 marca; 2 y 2" "$una_t0 marca; $(cod s1-parar-2) y $(cod s1-parar-3); $(marcas_t0) al final" "$(veredicto $cumple)" \
  "$(head -n 1 "$REG/s1-parar-3.out")"

# 57
cumple=no
orden=$(grep "^prod/recuperacion/arnes-s1/" "$NUBE/subidas.log" | cut -f1 | sed 's#.*/##' | tr '\n' ' ')
v_volcado=$(grep "^prod/recuperacion/arnes-s1/respaldo.dump" "$NUBE/subidas.log" | cut -f2)
v_conteos=$(grep "^prod/recuperacion/arnes-s1/conteos.json" "$NUBE/subidas.log" | cut -f2)
v_manifiesto=$(grep "^prod/recuperacion/arnes-s1/manifiesto.json" "$NUBE/subidas.log" | cut -f2)
if [ "$orden" = "respaldo.dump conteos.json manifiesto.json " ] \
   && jq -e --arg vv "$v_volcado" --arg vc "$v_conteos" '.volcado.version == $vv and .conteos.version == $vc' "$m" >/dev/null 2>&1 \
   && [ "${RESPALDO_MANIFIESTO_VERSION:-}" = "$v_manifiesto" ]; then
  cumple=si
fi
anotar 57 D control "Respaldo: sube volcado, conteos y manifiesto, en ese orden, y el manifiesto lleva los VersionId que devolvió S3" \
  "respaldo.dump conteos.json manifiesto.json" "$orden" "$(veredicto $cumple)" "volcado $v_volcado, conteos $v_conteos, manifiesto $v_manifiesto"

# 45 y 46: restaurar otra vez sobre la misma base
escenario s1 arnes-s1-repeticion
destino s1
correr s1-restaurar-2 "$S/restaurar.sh"
cumple=no
if [ "$(cod s1-restaurar-2)" = 0 ] && contiene "$(out s1-restaurar-2)" "GUARDA"; then cumple=si; fi
anotar 45 C control "Restaurar otra vez sobre la misma base: no restaura, lo dice y compara" \
  "0 y GUARDA" "$(cod s1-restaurar-2)" "$(veredicto $cumple)" "$(grep -m1 GUARDA "$REG/s1-restaurar-2.out")"
echo "DELETE FROM ejercicio WHERE id = 7" | sql "$DESTINO" s1
escenario s1 arnes-s1-fila-borrada
destino s1
correr s1-restaurar-3 "$S/restaurar.sh"
cumple=no
if [ "$(cod s1-restaurar-3)" = 1 ] && contiene "$(out s1-restaurar-3)" "NO COINCIDE"; then cumple=si; fi
anotar 46 C fallo "Restaurar otra vez sobre la base con una fila borrada" \
  "1" "$(cod s1-restaurar-3)" "$(veredicto $cumple)" "$(grep -m1 'public.ejercicio' "$REG/s1-restaurar-3.out")"

# ---------- 47, 48 y 59: el mismo respaldo, sobre bases nuevas ----------
objeto="$NUBE/s3/respaldos-arnes/prod/recuperacion/arnes-s1/respaldo.dump"
# 48: pg_restore falla a mitad, porque el destino ya tiene una de las tablas
echo "CREATE DATABASE s1c OWNER tfm_app" | sql "$DESTINO" postgres
echo "CREATE TABLE grupo (id int); ALTER TABLE grupo OWNER TO tfm_app" | sql "$DESTINO" s1c
escenario s1c arnes-s1-tabla-previa
cargar_respaldo "$T1"
destino s1c
correr s48-restaurar "$S/restaurar.sh"
migr=$(echo "SELECT to_regclass('public.django_migrations') IS NOT NULL" | sql "$DESTINO" s1c)
cumple=no
if [ "$(cod s48-restaurar)" != 0 ] && contiene "$(out s48-restaurar)" "pg_restore falló" && [ "$migr" = f ]; then cumple=si; fi
anotar 48 C fallo "pg_restore falla a mitad (el destino ya tiene una de las tablas): sale con error y no queda django_migrations, porque va en una sola transacción" \
  "≠ 0 y sin django_migrations" "$(cod s48-restaurar), django_migrations: $migr" "$(veredicto $cumple)" "$(grep -m1 -E 'FALLO|pg_restore' "$REG/s48-restaurar.out")"

# 59: hay una versión más nueva del volcado; tiene que usar la del manifiesto
echo "CREATE DATABASE s1d OWNER tfm_app" | sql "$DESTINO" postgres
v_actual=$(cat "$objeto/actual")
head -c 4096 /dev/urandom >"$objeto/v999.datos"
printf 'application/octet-stream' >"$objeto/v999.tipo"
echo v999 >"$objeto/actual"
escenario s1d arnes-s1-version-nueva
cargar_respaldo "$T1"
destino s1d
antes=$(wc -l <"$NUBE/llamadas.log")
correr s59-restaurar "$S/restaurar.sh"
usada=$(tail -n +"$((antes + 1))" "$NUBE/llamadas.log" | grep -- 'get-object' | grep -- 'respaldo.dump' | grep -oE -- '--version-id [^ ]+' | cut -d' ' -f2)
echo "$v_actual" >"$objeto/actual"
cumple=no
if [ "$(cod s59-restaurar)" = 0 ] && [ "$usada" = "$v_volcado" ]; then cumple=si; fi
anotar 59 D fallo "Restauración con una versión más nueva del volcado en S3: descarga la del manifiesto, no la última" \
  "0 y la versión $v_volcado" "$(cod s59-restaurar), versión ${usada:-ninguna}" "$(veredicto $cumple)" "$(grep -m1 -E 'COINCIDE|FALLO' "$REG/s59-restaurar.out")"

# 47: un byte cambiado en el volcado
echo "CREATE DATABASE s1b OWNER tfm_app" | sql "$DESTINO" postgres
cp "$objeto/$v_volcado.datos" "$TMP/volcado-original"
printf '\xff' | dd of="$objeto/$v_volcado.datos" bs=1 seek=100 conv=notrunc 2>/dev/null
escenario s1b arnes-s1-volcado-alterado
cargar_respaldo "$T1"
destino s1b
antes_exec=$(wc -l <"$NUBE/exec.log")
antes_estado=$(wc -l <"$NUBE/estado.log")
vigilado s47-restaurar "$S/restaurar.sh"
cp "$TMP/volcado-original" "$objeto/$v_volcado.datos"
restauro=$(tail -n +"$((antes_exec + 1))" "$NUBE/exec.log" | grep -c 'pg_restore' || true)
migr=$(echo "SELECT to_regclass('public.django_migrations') IS NOT NULL" | sql "$DESTINO" s1b)
cumple=no
if [ "$(cod s47-restaurar)" = 1 ] && contiene "$(out s47-restaurar)" "el volcado no es el del manifiesto" && [ "$restauro" = 0 ] && [ "$migr" = f ]; then
  cumple=si
fi
anotar 47 C fallo "Volcado con un byte cambiado: falla por el sha256 sin llegar a pg_restore" \
  "1, sin pg_restore" "$(cod s47-restaurar), pg_restore: $restauro, django_migrations: $migr" "$(veredicto $cumple)" "$(grep -m1 FALLO "$REG/s47-restaurar.out")"
estado_47=$(tail -n +"$((antes_estado + 1))" "$NUBE/estado.log")

# 58: la contraseña de RDS no aparece en ningún argumento, y el Secret y el pod se borran también si falla
b64=$(printf '%s' "$PW_DESTINO" | base64 -w0)
expuesta=$(cat "$REG/s1-restaurar.argv" "$REG/s1-contraste.argv" "$REG/s47-restaurar.argv" "$NUBE/llamadas.log" "$NUBE/exec.log" \
  | grep -cF -e "$PW_DESTINO" -e "$b64" || true)
argumentos=$(cat "$REG/s1-restaurar.argv" "$REG/s1-contraste.argv" "$REG/s47-restaurar.argv" | wc -l)
creados=$(grep -c '^secret creado aws' "$NUBE/estado.log" || true)
borrados=$(grep -c '^secret borrado aws' "$NUBE/estado.log" || true)
quedan=$(find "$NUBE/k8s/aws/secret" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l)
pods_aws=$(docker ps -aq --filter "name=$PREFIJO-aws-" | wc -l)
cumple=no
if [ "$expuesta" = 0 ] && [ "$argumentos" -gt 0 ] && [ "$creados" -ge 3 ] && [ "$creados" = "$borrados" ] && [ "$quedan" = 0 ] \
   && [ "$pods_aws" = 0 ] && grep -q '^secret borrado aws restauracion-base-datos' <<<"$estado_47"; then
  cumple=si
fi
anotar 58 D control "La contraseña de RDS no aparece en los argumentos de ningún comando, y el Secret temporal y el pod se borran al salir, también cuando la restauración falla (caso 47)" \
  "0 apariciones; cada Secret borrado" "$expuesta apariciones en $argumentos llamadas; Secrets $creados creados y $borrados borrados; quedan $quedan Secrets y $pods_aws pods" \
  "$(veredicto $cumple)" "$estado_47"

# ---------- Recorrido 2: el respaldo sin instantánea (43) ----------
bases s2
escenario s2 arnes-s2
MUT43="$TMP/mutado-43"
cp -R "$S" "$MUT43"
# shellcheck disable=SC2016  # $INSTANTANEA es literal en la expresión
sed -i -e 's/ --snapshot="\$INSTANTANEA"//' -e 's/^\\! pg_dump /\\! sleep 2\n\\! pg_dump /' "$MUT43/respaldo.sh"
aplicada=no
if ! grep -q -- '--snapshot=' "$MUT43/respaldo.sh" && grep -q '^\\! sleep 2$' "$MUT43/respaldo.sh"; then aplicada=si; fi
correr s2-iniciar "$MUT43/sondeo.sh" iniciar
sleep 3
rm -f "$TMP/visto-s2"
bloquear s2 "$TMP/visto-s2" &
bloqueo=$!
correr s2-respaldo "$MUT43/respaldo.sh"
wait "$bloqueo"
correr s2-parar "$MUT43/sondeo.sh" parar
cargar_respaldo "$TRABAJO"
destino s2
correr s2-restaurar "$MUT43/restaurar.sh"
cumple=no
if [ "$aplicada" = si ] && [ "$(cod s2-respaldo)" = 0 ] && [ "$(cod s2-restaurar)" = 1 ]; then cumple=si; fi
anotar 43 C fallo "Control negativo de la instantánea: una copia de respaldo.sh con pg_dump sin --snapshot y 2 s de pausa después del manifiesto; la restauración no coincide" \
  "1" "mutación $aplicada, respaldo $(cod s2-respaldo), restauración $(cod s2-restaurar)" "$(veredicto $cumple)" \
  "$(grep -m2 -E 'NO COINCIDE|sondeo restaurado' "$REG/s2-restaurar.out" | tr '\n' ' ')"

# ---------- Recorrido 3: el sondeo muerto (51) ----------
bases s5
escenario s5 arnes-s5
correr s5-iniciar "$S/sondeo.sh" iniciar
sleep 3
correr s5-respaldo "$S/respaldo.sh"
sleep 2
docker kill "$SONDEO_C" >/dev/null 2>&1
sleep 10
correr s5-parar "$S/sondeo.sh" parar
cargar_respaldo "$TRABAJO"
destino s5
correr s5-restaurar "$S/restaurar.sh"
correr s5-contraste "$S/contrastar-sondeo.sh"
cumple=no
if [ "$(cod s5-parar)" = 1 ] && [ "$(marcas_t0)" = 1 ] && [ "$(cod s5-contraste)" = 1 ] && contiene "$(out s5-contraste)" "el sondeo dejó de escribir"; then
  cumple=si
fi
anotar 51 C fallo "docker kill del sondeo y parar 10 s después: parar sale con 1 y deja la marca t0, y el contraste falla con el mensaje de la guarda" \
  "1, una t0 y 1" "parar $(cod s5-parar), marcas t0 $(marcas_t0), contraste $(cod s5-contraste)" "$(veredicto $cumple)" \
  "$(grep -m1 'dejó de escribir' "$REG/s5-contraste.out")"

# ---------- 53: repetir un INSERT ya confirmado ----------
echo "CREATE DATABASE s8 OWNER tfm_app" | sql "$ORIGEN" postgres
echo "CREATE TABLE public.sondeo (secuencia integer PRIMARY KEY, escrito_en timestamptz NOT NULL)" | sql "$ORIGEN" s8
insercion=$(sed -n 's/.*psql_corto -c "\(INSERT INTO public\.sondeo[^"]*\)".*/\1/p' "$S/bucle-sondeo.sh")
insercion=${insercion//\$i/1}
echo "$insercion" | sql "$ORIGEN" s8 >/dev/null 2>&1; c1=$?
echo "$insercion" | sql "$ORIGEN" s8 >/dev/null 2>&1; c2=$?
filas=$(echo "SELECT count(*) FROM public.sondeo" | sql "$ORIGEN" s8)
cumple=no
if [ -n "$insercion" ] && [ "$c1" = 0 ] && [ "$c2" = 0 ] && [ "$filas" = 1 ]; then cumple=si; fi
anotar 53 C control "Repetir el INSERT del bucle con un número ya confirmado: no falla ni duplica" \
  "0, 0 y 1 fila" "$c1, $c2 y $filas fila" "$(veredicto $cumple)" "$insercion"

# ---------- 54: iniciar con la tabla ya con filas ----------
echo "CREATE DATABASE s6 OWNER tfm_app" | sql "$ORIGEN" postgres
echo "CREATE TABLE public.sondeo (secuencia integer PRIMARY KEY, escrito_en timestamptz NOT NULL); INSERT INTO public.sondeo VALUES (1, now()); ALTER TABLE public.sondeo OWNER TO tfm_app" | sql "$ORIGEN" s6
escenario s6 arnes-s6
correr s6-iniciar "$S/sondeo.sh" iniciar
sleep 2
corriendo=$(docker ps -q --filter "name=$SONDEO_C" | wc -l)
cumple=no
if [ "$(cod s6-iniciar)" = 1 ] && [ "$corriendo" = 0 ]; then cumple=si; fi
anotar 54 C fallo "iniciar con la tabla del sondeo ya con filas: se niega y no queda el bucle" \
  "1 y ningún sondeo" "$(cod s6-iniciar), sondeos en marcha: $corriendo" "$(veredicto $cumple)" "$(grep -m1 -E 'ya tiene|FALLO' "$REG/s6-iniciar.out")"
docker rm -f "$SONDEO_C" >/dev/null 2>&1

# ---------- 62: un bucle ralentizado agota el margen ----------
echo "CREATE DATABASE s7 OWNER tfm_app" | sql "$ORIGEN" postgres
escenario s7 arnes-s7
MUT62="$TMP/mutado-62"
cp -R "$S" "$MUT62"
# 2,2 s de espera al empezar cada vuelta: el intento dura más de un segundo, el bucle no duerme nada más
# y el periodo queda en unos 2,3 s, por encima de la tolerancia
sed -i '/^  vuelta=/a\  sleep 2.2' "$MUT62/bucle-sondeo.sh"
aplicada=no
grep -q '^  sleep 2.2$' "$MUT62/bucle-sondeo.sh" && aplicada=si
correr s7-iniciar "$MUT62/sondeo.sh" iniciar
docker rm -f "$SONDEO_C" >/dev/null 2>&1
cumple=no
if [ "$aplicada" = si ] && [ "$(cod s7-iniciar)" = 0 ] && contiene "$(out s7-iniciar)" "AVISO: el periodo del bucle llega a la tolerancia" \
   && jq -e '.margen_us <= 0' "$TRABAJO/sondeo-inicio.json" >/dev/null 2>&1; then
  cumple=si
fi
anotar 62 C fallo "Una copia del bucle con 2,2 s de espera en cada vuelta (periodo de unos 2,3 s): iniciar avisa de que el margen está agotado" \
  "0 con AVISO" "mutación $aplicada, $(cod s7-iniciar)" "$(veredicto $cumple)" "$(grep -m1 'periodo con las filas' "$REG/s7-iniciar.out")"

# ---------- 55 y 56: el respaldo se niega antes de tomar nada ----------
nada_tomado() {  # desde la línea $1 de llamadas.log: ni subidas ni pods
  # Sin tubería: con pipefail, grep -q que encuentra deja a tail con SIGPIPE y el ! daría verdadero
  ! grep -qE 'put-object|^kubectl (apply|create|exec)' < <(tail -n +"$(($1 + 1))" "$NUBE/llamadas.log")
}
escenario s1 arnes-d55
mkdir -p "$NUBE/s3/respaldos-arnes/prod/recuperacion/arnes-d55/manifiesto.json"
echo '{}' >"$NUBE/s3/respaldos-arnes/prod/recuperacion/arnes-d55/manifiesto.json/v900.datos"
printf 'application/json' >"$NUBE/s3/respaldos-arnes/prod/recuperacion/arnes-d55/manifiesto.json/v900.tipo"
echo v900 >"$NUBE/s3/respaldos-arnes/prod/recuperacion/arnes-d55/manifiesto.json/actual"
antes=$(wc -l <"$NUBE/llamadas.log")
correr d55-respaldo "$S/respaldo.sh"
cumple=no
if [ "$(cod d55-respaldo)" = 1 ] && nada_tomado "$antes"; then cumple=si; fi
anotar 55 D fallo "Respaldo con un objeto ya en el prefijo de la ejecución: se niega antes de tomar nada, sin ninguna subida" \
  "1, sin subidas ni pods" "$(cod d55-respaldo)" "$(veredicto $cumple)" "$(grep -m1 FALLO "$REG/d55-respaldo.out")"

escenario s1 arnes-d56a
antes=$(wc -l <"$NUBE/llamadas.log")
export DOBLE_API=500
correr d56a-respaldo "$S/respaldo.sh"
ok_a=no; if [ "$(cod d56a-respaldo)" = 1 ] && nada_tomado "$antes"; then ok_a=si; fi
escenario s1 arnes-d56b
antes=$(wc -l <"$NUBE/llamadas.log")
export DOBLE_API=vacia
correr d56b-respaldo "$S/respaldo.sh"
unset DOBLE_API
ok_b=no; if [ "$(cod d56b-respaldo)" = 1 ] && nada_tomado "$antes"; then ok_b=si; fi
cumple=no; if [ "$ok_a" = si ] && [ "$ok_b" = si ]; then cumple=si; fi
anotar 56 D fallo "La API del origen responde 500, o devuelve una lista vacía: no hay respaldo, porque los conteos se piden antes de la instantánea" \
  "1 y 1, sin subidas ni pods" "$(cod d56a-respaldo) y $(cod d56b-respaldo)" "$(veredicto $cumple)" \
  "$(grep -m1 FALLO "$REG/d56a-respaldo.out") / $(grep -m1 FALLO "$REG/d56b-respaldo.out")"

# ================= Resumen y registro =================
total=$(wc -l <"$CASOS")
fallos_iny=$(awk -F'\t' '$3 == "fallo"' "$CASOS" | wc -l)
controles=$(awk -F'\t' '$3 == "control"' "$CASOS" | wc -l)
no_ok=$(awk -F'\t' '$7 == "FALLO"' "$CASOS" | wc -l)
no_conc=$(awk -F'\t' '$7 == "NO CONCLUYENTE"' "$CASOS" | wc -l)
blob() { git -C "$RAIZ" hash-object "$1" 2>/dev/null | cut -c1-12; }
# Con noclobber (set -C): si el registro apareció mientras corrían los casos, tampoco se sobrescribe
if [ -n "$registro" ] && ! (set -C; {
    printf '# scripts\tscripts/recuperacion/\n'
    for f in "$ORIGINALES"/*; do printf '# blob %s\t%s\n' "$(basename "$f")" "$(blob "$f")"; done
    printf '# blob del arnes\t%s\n' "$(blob "${BASH_SOURCE[0]}")"
    printf '# blobs de los dobles\t%s\n' "$(for d in aws az curl kubectl; do printf '%s %s, ' "$d" "$(blob "$DOBLES/$d")"; done | sed 's/, $//')"
    printf '# commit del repositorio\t%s\n' "$(git -C "$RAIZ" rev-parse --short=7 HEAD)"
    printf '# cambios locales en lo verificado\t%s\n' "$(git -C "$RAIZ" status --porcelain -- scripts/recuperacion scripts/validar-recuperacion-datos.sh scripts/validar-recuperacion-datos | wc -l)"
    printf '# herramientas\tbash %s, jq %s, docker %s, %s\n' "${BASH_VERSION%%(*}" "$(jq --version | sed 's/^jq-//')" \
      "$(docker version -f '{{.Server.Version}}' 2>/dev/null)" "$(docker run --rm postgres:18 postgres --version 2>/dev/null)"
    printf '# imagen\tpostgres:18 %s\n' "$(docker image inspect -f '{{index .RepoDigests 0}}' postgres:18 2>/dev/null)"
    printf '# modo\t%s\n' "$( [ "$permisiva" = si ] && echo 'permisiva (pasada previa)' || echo normal)"
    printf '# fecha\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '# casos\t%s\n# fallos inyectados\t%s\n# controles negativos\t%s\n' "$total" "$fallos_iny" "$controles"
    printf 'caso\tgrupo\ttipo\tdescripcion\tesperado\tobtenido\tresultado\tdetalle\n'
    sort -t$'\t' -k1,1n "$CASOS"
  } >"$registro"); then
  echo "Ya existe $registro: el registro no se sobrescribe" >&2
  exit 2
fi
echo
if [ "$permisiva" = si ]; then
  pasan=$(awk -F'\t' '$3 == "fallo" && $7 != "FALLO" { printf "%s ", $1 }' "$CASOS")
  echo "PASADA PREVIA: $(awk -F'\t' '$3 == "fallo" && $7 == "FALLO"' "$CASOS" | wc -l) de $fallos_iny casos de fallo fallan contra la versión permisiva."
  if [ -z "$pasan" ]; then echo "RESULTADO: todos los casos de fallo detectan su fallo."; exit 0; fi
  echo "RESULTADO: casos de fallo que pasan contra la versión permisiva (no prueban nada): $pasan"
  exit 1
fi
echo "RESULTADO: $((total - no_ok - no_conc)) de $total casos dan lo esperado ($fallos_iny fallos inyectados y $controles controles negativos); $no_ok fallan y $no_conc no son concluyentes."
[ "$no_ok" = 0 ] || exit 1
[ "$no_conc" = 0 ] || exit 3
exit 0
