#!/usr/bin/env bash
# Contraste del sondeo: qué filas escritas en el origen se recuperaron, cuáles no y cuánto se perdió.
# Es la parte que decide de scripts/recuperacion/contrastar-sondeo.sh, separada para comprobarla sin
# nubes: solo lee archivos.
#
# Uso: scripts/recuperacion/contrastar-filas.sh <escritas> <recuperadas> <manifiesto> <parada> <marcas> [<resultado>]
#   escritas     TSV «secuencia <tab> escrito_en en microsegundos desde 1970 (UTC)», con todas las filas
#                del sondeo en el origen después de pararlo;
#   recuperadas  el mismo TSV, leído de la base restaurada;
#   manifiesto   manifiesto.json del respaldo: k, escrito_en(k) y la hora de la instantánea;
#   parada       sondeo-parada.json de sondeo.sh parar: t0 en el reloj de la base y el desfase;
#   marcas       marcas.tsv de la ejecución, con una sola «respaldo inicio» (la escribe respaldo.sh) y
#                una sola «t0» (la escribe sondeo.sh parar) de la ejecución del manifiesto;
#   resultado    opcional: archivo donde escribir el resultado en JSON.
# Un TSV vacío es un tramo sin filas, no un error de entrada.
#
# Exige:
#   - lo escrito va de 1 a n sin huecos ni repeticiones, con escrito_en creciente: un solo escritor;
#   - lo recuperado es exactamente el tramo 1..k de lo escrito, con las mismas secuencias y los mismos
#     escrito_en, k es el del manifiesto, y el escrito_en(k) del manifiesto es el del origen;
#   - el sondeo escribía en t0: escrito_en(n) a 2 s o menos de t0, los dos en el reloj de la base. Si
#     el sondeo se murió a mitad de la ventana, n se queda corto y la pérdida observada saldría menor
#     que la real;
#   - el sondeo escribía cuando se tomó el respaldo: escrito_en(k) a 2 s o menos antes de la
#     instantánea, en el reloj de la base;
#   - cada marca es la hora que registró su script (marca_respaldo_inicio_us del manifiesto,
#     t0_ejecutor_us del registro de la parada) truncada al segundo, y las latencias de las marcas no
#     son negativas: si no, las marcas no son las de las fronteras.
# Calcula:
#   - las filas no recuperadas, de k+1 a n;
#   - la pérdida observada, escrito_en(n) − escrito_en(k), con el reloj de la base;
#   - la pérdida según las marcas, t0 − «respaldo inicio», con el reloj de quien ejecuta;
#   - el desfase de los relojes en t0, de sondeo-parada.json: positivo si quien ejecuta va por delante;
#   - la diferencia entre las dos pérdidas, desglosada sin resto:
#       marcas − observada = resolución − latencias + bordes
#     resolución: marcas menos la misma resta con las horas en microsegundos; es el truncamiento de
#       las marcas al segundo, menos de 1 s en valor absoluto;
#     latencias: el intervalo entre fronteras (t0 en la base menos la hora de la instantánea) menos
#       la resta exacta de las marcas: lo que tarda la marca «respaldo inicio» desde la instantánea
#       más lo que va de la marca t0 a la lectura de la hora de la base;
#     bordes: el intervalo entre fronteras menos la pérdida observada, que es −(parada + frontera).
#     El desfase de los relojes no interviene: cada pérdida es una resta dentro de un solo reloj, y un
#     desfase constante se cancela. Cota esperada: |marcas − observada| < 1 s + |bordes| + latencias.
#
# Requisitos: bash y jq.
# Código de salida: 0 si el contraste es válido; 1 si falla alguna exigencia, con cada fallo en una
# línea; 2 si una entrada no es válida: falta, no tiene su formato, o las marcas no tienen exactamente
# una «respaldo inicio» y una «t0» de la ejecución.
set -uo pipefail

# La misma tolerancia que la parada del sondeo y la frontera del respaldo
TOLERANCIA_US=2000000

uso() { echo "ERROR: $*" >&2; exit 2; }

[ $# -eq 5 ] || [ $# -eq 6 ] \
  || uso "uso: $0 <escritas> <recuperadas> <manifiesto> <parada> <marcas> [<resultado>]"
escritas=$1
recuperadas=$2
manifiesto=$3
parada=$4
marcas=$5
resultado=${6:-}
command -v jq >/dev/null 2>&1 || uso "falta la herramienta jq"

for f in "$escritas" "$recuperadas" "$marcas"; do
  [ -f "$f" ] || uso "no existe $f"
done
for f in "$escritas" "$recuperadas"; do
  if grep -qvE $'^[0-9]+\t[0-9]+$' "$f"; then
    uso "$f tiene líneas que no son «secuencia<tab>escrito_en», dos enteros"
  fi
done
for f in "$manifiesto" "$parada"; do
  [ -f "$f" ] || uso "no existe $f"
  [ -s "$f" ] || uso "está vacío: $f"
  jq -e -s 'length == 1 and (.[0] | type) == "object"' "$f" >/dev/null 2>&1 \
    || uso "no es un solo objeto JSON: $f"
done
jq -e '(.ejecucion | type) == "string"
       and (.estado.sondeo.max | type) == "number" and .estado.sondeo.max >= 1
       and (.estado.sondeo.escrito_en_max_us | type) == "number"
       and (.instantanea.hora_servidor_us | type) == "number"
       and (.instantanea.marca_respaldo_inicio_us | type) == "number"' "$manifiesto" >/dev/null 2>&1 \
  || uso "el manifiesto no tiene la ejecución, k, escrito_en(k), la hora de la instantánea o la de la marca «respaldo inicio» ($manifiesto)"
jq -e '(.t0_servidor_us | type) == "number" and (.t0_ejecutor_us | type) == "number"
       and (.desfase_us | type) == "number" and (.incertidumbre_desfase_us | type) == "number"
       and (.sondeo_escribiendo | type) == "boolean"' "$parada" >/dev/null 2>&1 \
  || uso "el registro de la parada no tiene t0 en los dos relojes o el desfase ($parada)"

# Marcas: hora UTC, ejecución, entorno, texto. Solo cuentan las de la ejecución del manifiesto.
ejecucion=$(jq -r .ejecucion "$manifiesto")
horas=$(jq -R -s -c --arg ej "$ejecucion" '
  [split("\n")[] | select(length > 0) | split("\t")] as $filas
  | if any($filas[]; length != 4) then {error: "tiene filas sin los cuatro campos"}
    else [$filas[] | select(.[1] == $ej)] as $m
    | [$m[] | select(.[3] == "respaldo inicio") | .[0]] as $r
    | [$m[] | select(.[3] == "t0") | .[0]] as $t
    | if ($r | length) != 1 then {error: "tiene \($r | length) marcas «respaldo inicio» de \($ej): se exige una"}
      elif ($t | length) != 1 then {error: "tiene \($t | length) marcas «t0» de \($ej): se exige una"}
      else {respaldo_inicio: $r[0], t0: $t[0],
            respaldo_inicio_s: (try ($r[0] | fromdateiso8601) catch null),
            t0_s: (try ($t[0] | fromdateiso8601) catch null)}
      end
    end' "$marcas") || uso "no se pudieron leer las marcas ($marcas)"
error=$(jq -r '.error // empty' <<<"$horas")
[ -z "$error" ] || uso "marcas.tsv $error ($marcas)"
jq -e '.respaldo_inicio_s != null and .t0_s != null' <<<"$horas" >/dev/null \
  || uso "las horas de «respaldo inicio» o «t0» no tienen el formato AAAA-MM-DDTHH:MM:SSZ ($marcas)"

contraste=$(jq -n --rawfile e "$escritas" --rawfile r "$recuperadas" \
  --slurpfile m "$manifiesto" --slurpfile p "$parada" --argjson marcas "$horas" \
  --argjson tol "$TOLERANCIA_US" '
  def filas: [split("\n")[] | select(length > 0) | split("\t") | map(tonumber)] | sort_by(.[0]);
  # Segundos con tres decimales y coma decimal, desde microsegundos
  def s: (. / 1000 | round) as $ms | ($ms | fabs) as $a
    | (if $ms < 0 then "-" else "" end) + ($a / 1000 | floor | tostring) + ","
      + ((1000 + ($a % 1000)) | tostring | .[1:]);
  # Primera posición que no sigue 1, 2, 3…: «falta la fila x» o «repite la fila x»
  def primer_desvio: . as $s | [range(0; length) | select($s[.] != . + 1)][0] as $i
    | if $i == null then null
      elif $s[$i] < $i + 1 then "repite la fila \($s[$i])"
      else "falta la fila \($i + 1)" end;

  ($e | filas) as $esc | ($r | filas) as $rec
  | $m[0] as $man | $p[0] as $par
  | $man.estado.sondeo.max as $k
  | $man.estado.sondeo.escrito_en_max_us as $tk_man
  | $man.instantanea.hora_servidor_us as $hi
  | $par.t0_servidor_us as $t0s
  | ($esc | map({key: (.[0] | tostring), value: .[1]}) | from_entries) as $mapa
  | ($esc | length) as $ne | ($rec | length) as $nr
  | (if $ne > 0 then $esc[-1][0] else null end) as $n
  | (if $ne > 0 then $esc[-1][1] else null end) as $tn
  | (if $nr > 0 then $rec[-1][0] else null end) as $mr
  | $mapa[$k | tostring] as $tk
  | (if $tn != null then $tn - $t0s else null end) as $parada
  | ($hi - $tk_man) as $frontera
  | ($marcas.t0_s - $marcas.respaldo_inicio_s) as $perdida_marcas
  # Desglose de la diferencia entre las dos pérdidas (ver la cabecera)
  | $man.instantanea.marca_respaldo_inicio_us as $ri_us
  | $par.t0_ejecutor_us as $t0_us
  | ($t0_us - $ri_us) as $marcas_exacta
  | ($t0s - $hi) as $intervalo
  | ($perdida_marcas * 1000000 - $marcas_exacta) as $resolucion
  | ($intervalo - $marcas_exacta) as $latencias
  | (if $tn != null then $intervalo - ($tn - $tk_man) else null end) as $bordes
  | (if $tn != null then $perdida_marcas * 1000000 - ($tn - $tk_man) else null end) as $diferencia
  | (if $bordes != null then 1000000 + ($bordes | fabs) + $latencias else null end) as $cota
  | [
      # Lo escrito
      (if $ne == 0 then "no hay filas escritas en el origen"
       else ($esc | map(.[0]) | primer_desvio) as $d
         | if $d != null then "lo escrito no va de 1 a n sin huecos ni repeticiones: \($d)" else empty end
       end),
      ([range(1; $ne) | select($esc[.][1] <= $esc[. - 1][1]) | $esc[.][0]][0]
        | if . != null then "escrito_en no crece en la fila \(.) de lo escrito: dos escritores o un salto del reloj" else empty end),
      # Lo recuperado
      (if $nr == 0 then "no hay filas recuperadas"
       else
         (($rec | map(.[0]) | primer_desvio) as $d
           | if $d != null then "lo recuperado no va de 1 a su máximo sin huecos ni repeticiones: \($d)" else empty end),
         (if $mr > $k then "hay filas recuperadas posteriores a la instantánea: llegan a la \($mr) y k es \($k)"
          elif $mr < $k then "lo recuperado se queda en la fila \($mr) y k es \($k)"
          else empty end),
         ([$rec[] | select($mapa[.[0] | tostring] == null) | .[0]][0]
           | if . != null then "la fila \(.) recuperada no está en lo escrito" else empty end),
         ([$rec[] | select($mapa[.[0] | tostring] != null and $mapa[.[0] | tostring] != .[1]) | .[0]][0]
           | if . != null then "la fila \(.) recuperada no es la misma fila: su escrito_en no es el del origen" else empty end)
       end),
      # k del manifiesto frente a lo escrito
      (if $n != null and $n < $k then "lo escrito acaba en la fila \($n), antes que k (\($k))"
       elif $tk != null and $tk != $tk_man then "el escrito_en de la fila k en el manifiesto no es el del origen"
       else empty end),
      # El sondeo escribía en t0
      (if ($par.sondeo_escribiendo | not) then
         "el sondeo no estaba escribiendo cuando se paró (pod: \($par.estado_pod // "desconocido"))"
       else empty end),
      (if $parada == null then empty
       elif $parada < -$tol then
         "el sondeo dejó de escribir \(-$parada | s) s antes de t0 (tolerancia \($tol | s) s): n se queda corto y la pérdida observada saldría menor que la real"
       elif $parada > $tol then
         "el sondeo siguió escribiendo \($parada | s) s después de t0 (tolerancia \($tol | s) s)"
       else empty end),
      # El sondeo escribía cuando se tomó el respaldo
      (if $frontera < 0 then "la fila k es posterior a la instantánea: el manifiesto no es coherente"
       elif $frontera > $tol then
         "el sondeo no escribía cuando se tomó el respaldo: la fila k es de \($frontera | s) s antes de la instantánea (tolerancia \($tol | s) s)"
       else empty end),
      # Cada marca es la hora que registró su script, truncada al segundo
      (($ri_us / 1000000 | floor | todate) as $esperada
        | if $marcas.respaldo_inicio != $esperada then
            "la marca «respaldo inicio» de marcas.tsv (\($marcas.respaldo_inicio)) no es la hora que registró respaldo.sh (\($esperada))"
          else empty end),
      (($t0_us / 1000000 | floor | todate) as $esperada
        | if $marcas.t0 != $esperada then
            "la marca «t0» de marcas.tsv (\($marcas.t0)) no es la hora que registró sondeo.sh parar (\($esperada))"
          else empty end),
      # Las marcas quedan dentro del intervalo entre fronteras: después de la instantánea y antes de leer t0
      (if $latencias < 0 then
         "las latencias de las marcas salen negativas (\($latencias | s) s): las marcas no quedan dentro del intervalo entre la instantánea y t0"
       else empty end)
    ] as $fallos
  | {
      valido: ($fallos | length == 0),
      fallos: $fallos,
      ejecucion: $man.ejecucion,
      k: $k,
      n: $n,
      filas_escritas: $ne,
      filas_recuperadas: $nr,
      no_recuperadas: (if $n != null and $n > $k then {desde: ($k + 1), hasta: $n, filas: ($n - $k)}
                       else {desde: null, hasta: null, filas: 0} end),
      perdida_observada_us: (if $tn != null then $tn - $tk_man else null end),
      perdida_marcas_s: $perdida_marcas,
      marcas: {respaldo_inicio: $marcas.respaldo_inicio, t0: $marcas.t0},
      desfase_us: $par.desfase_us,
      incertidumbre_desfase_us: $par.incertidumbre_desfase_us,
      parada_us: $parada,
      frontera_us: $frontera,
      tolerancia_us: $tol,
      intervalo_fronteras_us: $intervalo,
      perdida_marcas_exacta_us: $marcas_exacta,
      diferencia_us: $diferencia,
      resolucion_us: $resolucion,
      latencias_us: $latencias,
      bordes_us: $bordes,
      cota_us: $cota,
      texto: [
        "lo escrito: \($ne) filas, n = \($n // "-"); lo recuperado: \($nr) filas, hasta la \($mr // "-"); k del manifiesto: \($k)",
        (if $n != null and $n > $k then "no recuperadas: \($n - $k) filas, de la \($k + 1) a la \($n)" else "no recuperadas: ninguna" end),
        "pérdida observada: \(if $tn != null then ($tn - $tk_man | s) else "-" end) s (escrito_en(n) − escrito_en(k), reloj de la base)",
        "pérdida según las marcas: \($perdida_marcas) s (t0 \($marcas.t0) − «respaldo inicio» \($marcas.respaldo_inicio), reloj de quien ejecuta)",
        "desfase de los relojes en t0: \($par.desfase_us | s) s (± \($par.incertidumbre_desfase_us | s) s), positivo si quien ejecuta va por delante",
        "parada: escrito_en(n) a \(if $parada != null then ($parada | s) else "-" end) s de t0; frontera: escrito_en(k) a \($frontera | s) s antes de la instantánea (tolerancia \($tol | s) s)",
        "diferencia entre las dos pérdidas: marcas − observada = \(if $diferencia != null then ($diferencia | s) else "-" end) s = resolución \($resolucion | s) s − latencias \($latencias | s) s + bordes \(if $bordes != null then ($bordes | s) else "-" end) s",
        "  resolución: truncamiento de las dos marcas al segundo (menos de 1 s en valor absoluto); latencias: de la instantánea a la marca «respaldo inicio» y de la marca t0 a la lectura de t0 en la base; bordes: −(parada + frontera)",
        "  el desfase de los relojes no interviene: cada pérdida es una resta dentro de un solo reloj",
        "  cota esperada: |marcas − observada| < 1 s + |bordes| + latencias = \(if $cota != null then ($cota | s) else "-" end) s"
      ]
    }') || uso "no se pudo calcular el contraste"

if [ -n "$resultado" ]; then
  jq 'del(.texto)' <<<"$contraste" >"$resultado" || uso "no se pudo escribir $resultado"
fi
if jq -e .valido <<<"$contraste" >/dev/null; then
  echo "CONTRASTE: válido"
else
  echo "CONTRASTE: no válido"
fi
jq -r '.texto[] | "  \(.)"' <<<"$contraste"
if jq -e .valido <<<"$contraste" >/dev/null; then
  exit 0
fi
echo "  fallos:"
jq -r '.fallos[] | "  - \(.)"' <<<"$contraste"
exit 1
