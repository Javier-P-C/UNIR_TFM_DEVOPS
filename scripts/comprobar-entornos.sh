#!/usr/bin/env bash
# Comprueba los entornos de la capa de entorno contra su especificación,
# terraform/entorno/especificacion.json (formato en terraform/docs/especificacion-entornos.md).
#
# Cada configuración (terraform/entorno/<nube>/<configuración>/) tiene un directorio por entorno
# con el mismo código. Cada entorno se compara con la especificación, no con los demás: si todos
# la cumplen, solo difieren en lo que ella permite. Comprobaciones, en este orden:
#   Código, con los parámetros de las entradas «codigo» de la especificación:
#   1. Estructura: las configuraciones son las de la especificación; sus directorios de entorno
#      tienen los mismos archivos con el mismo contenido, salvo los excluidos (la declaración de
#      valores y los artefactos locales), y hay tantos overlays de Kubernetes como dice.
#   2. Bloqueo: los .terraform.lock.hcl son idénticos byte a byte. Con dos raíces, un init en una
#      sola podría resolver otras versiones de los proveedores.
#   3. Variables asignadas: los terraform.tfvars asignan el mismo conjunto de variables, y todas
#      están declaradas en variables.tf.
#   4. Estado: en cada directorio, el nombre del directorio, el entorno de terraform.tfvars y el de
#      la clave de backend.tf coinciden; backend.tf no contiene nada más que el bloque backend y
#      ningún otro archivo declara un backend.
#   5. Valores de un entorno en el código: ningún valor que difiera entre los terraform.tfvars de
#      una configuración aparece en el código de Terraform ni en k8s/.
#   6. Catálogo: db/conteos.json concuerda con los exercise_count que produce db/seed_data.sql.
#   Especificación:
#   9. Variables: cada variable declarada está en una sola entrada (o, si es un objeto repartido,
#      cada atributo); los invariantes valen lo mismo en todos los entornos y los parámetros
#      permitidos cumplen su margen en cada uno.
#   10. Módulos: cada entorno llama a los módulos de la especificación con sus source.
#   11. Controles: los archivos de los controles de seguridad contienen lo que exigen.
#   Registros, del último ciclo correcto de cada entorno en la hoja de la serie:
#   12. Recursos de Terraform: las direcciones creadas según el log de apply.
#   13. Inventario: los recursos del entorno en la nube según inventario-5.tsv.
#   Cada línea de los registros dice de qué ejecución y de qué etiqueta de serie sale. Si el código
#   actual difiere de esa etiqueta, o falta un registro, el script lo avisa (AVISO) sin fallar.
#
# Excluidos de la comparación del código: lo que diga la entrada «estructura» (terraform.tfvars,
# backend.tf, el lock, .terraform/ y *.tfplan).
#
# No necesita nube ni Terraform: solo bash, jq y las herramientas básicas de texto. git es
# opcional: sin él no se compara el código con la etiqueta de la serie.
# Código de salida: 0 si todo pasa; si algo falla, el número de la primera comprobación que falla
# (1 a 6, 9 a 13), después de informar de todas; 7 si falta una herramienta o el repositorio no
# tiene la estructura esperada; 8 si la especificación falta o no es válida. Con 7 y 8 no se
# comprueba nada más.

set -uo pipefail

RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENTORNOS="$RAIZ/terraform/entorno"
ESPECIFICACION="$ENTORNOS/especificacion.json"

for herramienta in jq awk diff cmp comm grep sed sort uniq find; do
  command -v "$herramienta" >/dev/null 2>&1 || { echo "Falta la herramienta: $herramienta" >&2; exit 7; }
done

codigo=0
avisos=0
fallo() {
  echo "FALLO [$1] $2"
  if [ "$codigo" -eq 0 ] || [ "$1" -lt "$codigo" ]; then codigo=$1; fi
}
ok() { echo "OK    [$1] $2"; }
aviso() { echo "AVISO $1"; avisos=$((avisos + 1)); }
# Cantidad con su nombre en singular o plural: cantidad <n> <singular> <plural>
cantidad() { if [ "$1" -eq 1 ]; then echo "1 $2"; else echo "$1 $3"; fi; }
relativa() { printf '%s' "${1#"$RAIZ"/}"; }

# Configuraciones y sus directorios de entorno (todo salvo modulos/)
mapfile -t configuraciones < <(find "$ENTORNOS" -mindepth 2 -maxdepth 2 -type d | sort)
[ "${#configuraciones[@]}" -gt 0 ] || { echo "No hay configuraciones en $ENTORNOS" >&2; exit 7; }

entornos_de() {
  find "$1" -mindepth 1 -maxdepth 1 -type d ! -name modulos ! -name '.*' -printf '%f\n' | sort
}

# Valor de una variable de texto en un terraform.tfvars (vacío si no es una cadena)
valor_tfvars() {
  sed -nE "s/^$2[[:space:]]*=[[:space:]]*\"([^\"]*)\".*/\1/p" "$1" | head -n1
}

# ---------- Especificación ----------
especificacion_invalida() {
  printf 'FALLO [8] %s\n' "$@"
  echo
  echo "RESULTADO: la especificación $(relativa "$ESPECIFICACION") no es válida (código de salida 8)."
  exit 8
}

# Errores de forma: una línea por error, vacío si la especificación se puede usar
VALIDAR='
def tipos: {"invariantes": ["codigo", "modulos", "variable", "control", "recursos_terraform", "inventario"],
            "parametros_permitidos": ["variable"],
            "fuera_de_alcance": ["variable", "generado", "nota"]};
def margenes: ["directorio", "enumeracion", "patron", "cidr", "nulo_si"];
. as $e
| (if .formato != 1 then "formato \(.formato | tostring) no admitido: se espera 1" else empty end),
  (if (.configuraciones | type) != "array" then "falta la lista configuraciones" else empty end),
  (if (.registros.hoja | type) != "string" or (.registros.carpeta | type) != "string"
      or (.registros.codigo | type) != "array" then "faltan registros.hoja, registros.carpeta o registros.codigo" else empty end),
  (tipos | keys[] as $c
    | if ($e[$c].entradas | type) != "array" then "falta \($c).entradas"
      else $e[$c].entradas[]
        | (.id // "sin id" | tostring) as $id
        | if (.id | type) != "string" then "\($c): una entrada sin id"
          elif (.motivo | type) != "string" or .motivo == "" then "\($id): sin motivo"
          elif (.tipo as $t | tipos | .[$c] | index([$t])) == null then "\($id): tipo \(.tipo | tostring) no admitido en \($c)"
          elif .tipo == "variable" and ((.configuracion as $k | $e.configuraciones | index([$k])) == null)
            then "\($id): configuración \(.configuracion | tostring) desconocida"
          elif .tipo == "variable" and (.variable | type) != "string" and (.variable | type) != "array" then "\($id): falta variable"
          elif $c == "parametros_permitidos" and ((.margen.tipo as $m | margenes | index([$m])) == null)
            then "\($id): margen \(.margen.tipo | tostring) no admitido"
          else empty end
      end),
  ([$e.invariantes.entradas[]?, $e.parametros_permitidos.entradas[]?, $e.fuera_de_alcance.entradas[]? | .id]
    | group_by(.) | map(select(length > 1) | .[0])[] | "id repetido: \(.)"),
  (["estructura", "bloqueo", "estado", "valores_en_codigo", "catalogo"][] as $k
    | [$e.invariantes.entradas[]? | select(.tipo == "codigo" and .comprobacion == $k)] | length
    | if . != 1 then "la comprobación de código \($k) aparece \(.) veces" else empty end)
'
[ -f "$ESPECIFICACION" ] || especificacion_invalida "falta $(relativa "$ESPECIFICACION")"
ESP=$(jq -c . "$ESPECIFICACION" 2>/dev/null) || especificacion_invalida "$(relativa "$ESPECIFICACION") no es JSON válido"
errores=$(jq -r "$VALIDAR" <<<"$ESP" 2>&1) || especificacion_invalida "no se pudo validar: $errores"
if [ -n "$errores" ]; then mapfile -t lista_errores <<<"$errores"; especificacion_invalida "${lista_errores[@]}"; fi

# Parámetro de una comprobación de código: parametro <comprobación> <ruta jq>
parametro() {
  jq -r --arg k "$1" '.invariantes.entradas[] | select(.tipo == "codigo" and .comprobacion == $k) | '"$2"' | if type == "array" then .[] else . end' <<<"$ESP"
}

# ---------- 1. Estructura ----------
encontradas=$(for c in "${configuraciones[@]}"; do echo "${c#"$ENTORNOS"/}"; done)
esperadas=$(jq -r '.configuraciones[]' <<<"$ESP" | sort)
if [ "$encontradas" = "$esperadas" ]; then
  ok 1 "las configuraciones son las de la especificación: $(echo $encontradas)"
else
  fallo 1 "las configuraciones del repositorio ($(echo $encontradas)) no son las de la especificación ($(echo $esperadas))"
fi
mapfile -t excluir < <(parametro estructura .excluir)
opciones_diff=()
for x in "${excluir[@]}"; do opciones_diff+=(-x "$x"); done
for c in "${configuraciones[@]}"; do
  nombre=${c#"$ENTORNOS"/}
  mapfile -t es < <(entornos_de "$c")
  if [ "${#es[@]}" -eq 0 ]; then fallo 1 "$nombre: no tiene directorios de entorno"; continue; fi
  ref=${es[0]}
  for e in "${es[@]:1}"; do
    d=$(diff -rq "${opciones_diff[@]}" "$c/$ref" "$c/$e" 2>&1)
    if [ -n "$d" ]; then
      fallo 1 "$nombre: $ref/ y $e/ difieren fuera de la declaración de valores:"
      echo "$d" | sed "s|$RAIZ/||g; s/^/        /"
    else
      ok 1 "$nombre: $ref/ y $e/ tienen el mismo código"
    fi
  done
done
# Tantos overlays como dice la especificación: uno de más sería un entorno escrito aparte
ruta_overlays=$(parametro estructura .overlays.ruta)
cantidad_overlays=$(parametro estructura .overlays.cantidad)
mapfile -t overlays < <(find "$RAIZ/$ruta_overlays" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | sort)
if [ "${#overlays[@]}" -eq "$cantidad_overlays" ]; then
  ok 1 "$ruta_overlays/ tiene los overlays que dice la especificación ($cantidad_overlays): ${overlays[*]/%//}"
else
  fallo 1 "$ruta_overlays/ no tiene los overlays que dice la especificación (esperados: $cantidad_overlays, encontrados: ${#overlays[@]}): ${overlays[*]:-ninguno}"
fi

# ---------- 2. Bloqueo ----------
bloqueo=$(parametro bloqueo .archivo)
for c in "${configuraciones[@]}"; do
  nombre=${c#"$ENTORNOS"/}
  mapfile -t es < <(entornos_de "$c")
  [ "${#es[@]}" -gt 0 ] || continue
  ref=${es[0]}
  for e in "${es[@]}"; do
    [ -f "$c/$e/$bloqueo" ] || fallo 2 "$nombre/$e: falta $bloqueo"
  done
  for e in "${es[@]:1}"; do
    [ -f "$c/$ref/$bloqueo" ] && [ -f "$c/$e/$bloqueo" ] || continue
    if cmp -s "$c/$ref/$bloqueo" "$c/$e/$bloqueo"; then
      ok 2 "$nombre: $bloqueo idéntico en $ref/ y $e/"
    else
      fallo 2 "$nombre: $bloqueo distinto en $ref/ y $e/ (versiones de proveedores distintas)"
      diff "$c/$ref/$bloqueo" "$c/$e/$bloqueo" | head -n 20 | sed 's/^/        /'
    fi
  done
done

# ---------- 3. Variables asignadas ----------
variables_asignadas() { grep -oE '^[a-z_][a-z0-9_]*' "$1" | sort -u; }
for c in "${configuraciones[@]}"; do
  nombre=${c#"$ENTORNOS"/}
  mapfile -t es < <(entornos_de "$c")
  [ "${#es[@]}" -gt 0 ] || continue
  ref=${es[0]}
  for e in "${es[@]}"; do
    t="$c/$e/terraform.tfvars"
    if [ ! -f "$t" ]; then fallo 3 "$nombre/$e: falta terraform.tfvars"; continue; fi
    no_declaradas=$(comm -23 <(variables_asignadas "$t") \
      <(sed -nE 's/^variable "([^"]+)".*/\1/p' "$c/$e"/*.tf | sort -u))
    [ -z "$no_declaradas" ] || fallo 3 "$nombre/$e: terraform.tfvars asigna variables no declaradas: $(echo $no_declaradas)"
  done
  for e in "${es[@]:1}"; do
    [ -f "$c/$ref/terraform.tfvars" ] && [ -f "$c/$e/terraform.tfvars" ] || continue
    d=$(diff <(variables_asignadas "$c/$ref/terraform.tfvars") <(variables_asignadas "$c/$e/terraform.tfvars"))
    if [ -z "$d" ]; then
      ok 3 "$nombre: $ref/ y $e/ asignan las mismas variables"
    else
      fallo 3 "$nombre: $ref/ y $e/ asignan variables distintas (< solo en $ref, > solo en $e):"
      echo "$d" | grep -E '^[<>]' | sed 's/^/        /'
    fi
  done
done

# ---------- 4. Estado ----------
plantilla_clave=$(parametro estado .clave)
for c in "${configuraciones[@]}"; do
  nombre=${c#"$ENTORNOS"/}
  config=$(basename "$c")
  for e in $(entornos_de "$c"); do
    b="$c/$e/backend.tf"
    if [ ! -f "$b" ]; then fallo 4 "$nombre/$e: falta backend.tf"; continue; fi
    # Sin comentarios ni líneas vacías, backend.tf es exactamente el bloque con la clave
    cuerpo=$(sed -E 's/#.*//; s/[[:space:]]+//g' "$b" | grep -v '^$' | tr '\n' ' ')
    if ! [[ "$cuerpo" =~ ^terraform\{\ backend\"[a-z0-9]+\"\{\ key=\"[^\"]+\"\ \}\ \}\ $ ]]; then
      fallo 4 "$nombre/$e: backend.tf debe contener solo terraform { backend \"...\" { key = \"...\" } }"
    fi
    clave=$(sed -nE 's/^[[:space:]]*key[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$b")
    entorno_tfvars=$(valor_tfvars "$c/$e/terraform.tfvars" entorno 2>/dev/null)
    esperada=$(sed "s/{entorno}/$e/g; s/{configuracion}/$config/g" <<<"$plantilla_clave")
    if [ "$clave" = "$esperada" ] && [ "$entorno_tfvars" = "$e" ]; then
      ok 4 "$nombre/$e: directorio, entorno = \"$entorno_tfvars\" y clave $clave coinciden"
    else
      fallo 4 "$nombre/$e: directorio $e, entorno = \"$entorno_tfvars\" y clave \"$clave\" no coinciden (se espera $esperada)"
    fi
    otros=$(grep -lE '^[[:space:]]*backend[[:space:]]+"' "$c/$e"/*.tf 2>/dev/null | grep -v '/backend\.tf$')
    [ -z "$otros" ] || fallo 4 "$nombre/$e: hay un bloque backend fuera de backend.tf: $(echo "$otros" | sed "s|$RAIZ/||g")"
  done
done

# ---------- 5. Valores de un entorno en el código ----------
# Un valor es propio de un entorno si aparece entre comillas en el terraform.tfvars de alguno de
# ellos y no en el de todos. No lo es si forma parte del dominio declarado de una variable
# (validación contains([...], var.x)): es una opción, como datos = "catalogo", y que el código la
# use es justo una rama gobernada por una variable declarada.
# Se busca como palabra completa, con -, _ y . como parte de la palabra y / como separador: "prod"
# no coincide con letsencrypt-prod ni con producción, pero sí con ENV=prod y con overlays/prod.
# El literal /dev/null se descarta de cada línea antes de buscar, para que "dev" no coincida con él.
mapfile -t rutas_codigo < <(parametro valores_en_codigo .rutas)
rutas_codigo=("${rutas_codigo[@]/#/$RAIZ/}")
opciones_grep=()
for x in $(parametro valores_en_codigo .extensiones); do opciones_grep+=("--include=*.$x"); done
escapar() { printf '%s' "$1" | sed 's/[][\.*^$/+?(){}|]/\\&/g'; }
valores_propios_total=0
fallos_5=0
for c in "${configuraciones[@]}"; do
  nombre=${c#"$ENTORNOS"/}
  mapfile -t es < <(entornos_de "$c")
  [ "${#es[@]}" -gt 1 ] || continue
  dominios=$(find "$c" -name '*.tf' -not -path '*/.terraform/*' -exec cat {} + \
    | grep -oE 'contains\(\[[^]]*\]' | grep -oE '"[^"]+"' | sed 's/^"//; s/"$//' | sort -u)
  todos=$(for e in "${es[@]}"; do grep -oE '"[^"]+"' "$c/$e/terraform.tfvars" 2>/dev/null | sort -u; done)
  mapfile -t propios < <(echo "$todos" | sort | uniq -c | awk -v n="${#es[@]}" '$1 < n { $1 = ""; print substr($0, 2) }' \
    | sed 's/^"//; s/"$//' | grep -vxF -f <(printf '%s\n' "$dominios") )
  for v in "${propios[@]}"; do
    [ -n "$v" ] || continue
    valores_propios_total=$((valores_propios_total + 1))
    patron="(^|[^A-Za-z0-9_.-])$(escapar "$v")($|[^A-Za-z0-9_.-])"
    # grep -n da ruta:línea:contenido; el contenido se vuelve a comprobar sin /dev/null
    # .terraform/ se descarta también al recorrer: tiene los binarios de los proveedores
    hallazgos=$(grep -rnE --exclude-dir=.terraform "${opciones_grep[@]}" -e "$patron" "${rutas_codigo[@]}" 2>/dev/null \
                | grep -vE '/\.terraform/|/terraform\.tfvars:|/backend\.tf:' \
                | while IFS= read -r linea; do
                    contenido=${linea#*:}; contenido=${contenido#*:}
                    grep -qE -e "$patron" <<<"${contenido//\/dev\/null/}" && printf '%s\n' "$linea"
                  done)
    if [ -n "$hallazgos" ]; then
      fallos_5=$((fallos_5 + 1))
      fallo 5 "$nombre: el valor \"$v\", propio de un entorno, aparece en el código:"
      echo "$hallazgos" | sed "s|$RAIZ/||g; s/^/        /"
    fi
  done
done
[ "$fallos_5" -gt 0 ] || [ "$valores_propios_total" -eq 0 ] \
  || ok 5 "ningún valor propio de un entorno aparece en el código (valores propios: $valores_propios_total)"

# ---------- 6. Catálogo ----------
SEED="$RAIZ/$(parametro catalogo .sql)"
CONTEOS="$RAIZ/$(parametro catalogo .conteos)"
if [ ! -f "$SEED" ] || [ ! -f "$CONTEOS" ]; then
  fallo 6 "falta $(relativa "$SEED") o $(relativa "$CONTEOS")"
else
  # exercise_count = filas de exercise_musclegroup por grupo. En seed_data.sql son los pares
  # ('ejercicio', 'grupo') del INSERT INTO exercise_musclegroup, unidos por nombre; un par cuyo
  # ejercicio o grupo no existe no produce fila.
  errores_seed=$(mktemp); trap 'rm -f "$errores_seed"' EXIT
  calculados=$(tr -d '\r' < "$SEED" | awk -v q="'" '
    BEGIN { par = "\\(" q "[^" q "]+" q ", " q "[^" q "]+" q "\\)"; uno = "\\(" q "[^" q "]+" q }
    /^INSERT INTO muscle_group \(name\) VALUES/ { grupos = 1; next }
    grupos && match($0, uno "\\)") { g = substr($0, RSTART + 2, RLENGTH - 4); cuenta[g] += 0 }
    grupos && /;$/ { grupos = 0 }
    /^INSERT INTO exercise \(name, description\) VALUES/ { ejercicios = 1; next }
    ejercicios && match($0, "^ *" uno) { e = substr($0, RSTART, RLENGTH); sub("^ *\\(" q, "", e); sub(q "$", "", e); existe[e] = 1 }
    ejercicios && /;$/ { ejercicios = 0 }
    /^INSERT INTO exercise_musclegroup/ { pares = 1; next }
    pares && /^\) AS v\(exercise, muscle_group\)/ { pares = 0 }
    pares && match($0, par) {
      split(substr($0, RSTART + 2, RLENGTH - 4), p, q ", " q)
      if (!(p[1] in existe)) { print "par con un ejercicio que no existe: " p[1] > "/dev/stderr"; next }
      if (!(p[2] in cuenta)) { print "par con un grupo que no existe: " p[2] > "/dev/stderr"; next }
      cuenta[p[2]]++
    }
    END { for (g in cuenta) printf "%s\t%d\n", g, cuenta[g] }
  ' 2>"$errores_seed" | jq -R -s -S 'split("\n") | map(select(length > 0) | split("\t")
        | {name: .[0], exercise_count: (.[1] | tonumber)}) | sort_by(.name)')
  if [ -s "$errores_seed" ]; then
    fallo 6 "$(relativa "$SEED") tiene pares que no producen fila:"
    sed 's/^/        /' "$errores_seed"
  fi
  if ! referencia=$(jq -S 'sort_by(.name)' "$CONTEOS" 2>/dev/null); then
    fallo 6 "$(relativa "$CONTEOS") no es JSON válido"
  elif [ "$(jq -c . <<<"$calculados")" = "$(jq -c . <<<"$referencia")" ]; then
    ok 6 "$(relativa "$CONTEOS") concuerda con $(relativa "$SEED") (grupos musculares: $(jq length <<<"$referencia"))"
  else
    fallo 6 "$(relativa "$CONTEOS") no concuerda con $(relativa "$SEED") (< conteos, > seed):"
    diff <(jq -r '.[] | "\(.name)\t\(.exercise_count)"' <<<"$referencia") \
         <(jq -r '.[] | "\(.name)\t\(.exercise_count)"' <<<"$calculados") | grep -E '^[<>]' | sed 's/^/        /'
  fi
fi

# ---------- Valores declarados, como JSON ----------
# terraform.tfvars a JSON: asignaciones de primer nivel con cadenas, números, null, true, false,
# listas y objetos, en una línea o en varias. Es el subconjunto de HCL que usan estos archivos.
TFVARS_A_JSON='
function error(m) { print "terraform.tfvars: " m > "/dev/stderr"; exit 1 }
function valor(   t, s, primero, k) {
  t = tok[p++]
  if (t ~ /^"/) return t
  if (t == "[") {
    s = "["; primero = 1
    while (p <= n && tok[p] != "]") { if (tok[p] == ",") { p++; continue }; s = s (primero ? "" : ",") valor(); primero = 0 }
    p++; return s "]"
  }
  if (t == "{") {
    s = "{"; primero = 1
    while (p <= n && tok[p] != "}") {
      if (tok[p] == ",") { p++; continue }
      k = tok[p++]; if (tok[p++] != "=") error("se esperaba = tras " k)
      s = s (primero ? "" : ",") "\"" k "\":" valor(); primero = 0
    }
    p++; return s "}"
  }
  if (t == "null" || t == "true" || t == "false" || t ~ /^-?[0-9]+(\.[0-9]+)?$/) return t
  error("valor no admitido: " t)
}
{ texto = texto $0 "\n" }
END {
  n = 0; i = 1; L = length(texto)
  while (i <= L) {
    c = substr(texto, i, 1)
    if (c ~ /[ \t\r\n]/) { i++; continue }
    if (c == "#" || substr(texto, i, 2) == "//") { while (i <= L && substr(texto, i, 1) != "\n") i++; continue }
    if (c == "\"") {
      j = i + 1
      while (j <= L && substr(texto, j, 1) != "\"") { if (substr(texto, j, 1) == "\\") j++; j++ }
      tok[++n] = substr(texto, i, j - i + 1); i = j + 1; continue
    }
    if (index("{}[]=,", c)) { tok[++n] = c; i++; continue }
    if (c ~ /[A-Za-z0-9_.+-]/) {
      j = i; while (j <= L && substr(texto, j, 1) ~ /[A-Za-z0-9_.+-]/) j++
      tok[++n] = substr(texto, i, j - i); i = j; continue
    }
    error("carácter inesperado: " c)
  }
  p = 1; salida = "{"; primero = 1
  while (p <= n) {
    clave = tok[p++]; if (tok[p++] != "=") error("se esperaba = tras " clave)
    salida = salida (primero ? "" : ",") "\"" clave "\":" valor(); primero = 0
  }
  print salida "}"
}'
lineas_tf=""
lineas_decl=""
for c in "${configuraciones[@]}"; do
  nombre=${c#"$ENTORNOS"/}
  mapfile -t es < <(entornos_de "$c")
  [ "${#es[@]}" -gt 0 ] || continue
  for e in "${es[@]}"; do
    t="$c/$e/terraform.tfvars"
    j=null
    if [ -f "$t" ]; then
      if salida=$(tr -d '\r' < "$t" | awk "$TFVARS_A_JSON" 2>/dev/null) && compacto=$(jq -c . 2>/dev/null <<<"$salida") \
         && [ -n "$compacto" ]; then
        j=$compacto
      else
        fallo 9 "$nombre/$e: terraform.tfvars no se pudo leer"
      fi
    fi
    lineas_tf+="$nombre"$'\t'"$e"$'\t'"$j"$'\n'
  done
  while IFS= read -r v; do
    [ -n "$v" ] && lineas_decl+="$nombre"$'\t'"$v"$'\n'
  done < <(sed -nE 's/^variable "([^"]+)".*/\1/p' "$c/${es[0]}"/*.tf | sort -u)
done
TF=$(printf '%s' "$lineas_tf" | jq -R -s -c 'split("\n") | map(select(length > 0) | split("\t"))
  | reduce .[] as $f ({}; .[$f[0]][$f[1]] = ($f[2] | fromjson))')
DECL=$(printf '%s' "$lineas_decl" | jq -R -s -c 'split("\n") | map(select(length > 0) | split("\t"))
  | reduce .[] as $f ({}; .[$f[0]] += [$f[1]])')

# Líneas «OK|FALLO <tab> número <tab> mensaje» de jq, al informe
informar() {
  local r n m
  while IFS=$'\t' read -r r n m; do
    [ -n "$r" ] || continue
    if [ "$r" = OK ]; then ok "$n" "$m"; else fallo "$n" "$m"; fi
  done <<<"$1"
}

# ---------- 9. Variables ----------
VARIABLES='
def lista: if type == "array" then . else [.] end;
def valor_de($conf; $ent; $v; $campo): $tf[$conf][$ent][$v] | if $campo != null and type == "object" then .[$campo] else . end;
def ref($conf; $ent; $r): ($r | split(".")) as $p | valor_de($conf; $ent; $p[0]; $p[1]) | if type == "array" then .[0] else . end;
def texto: if . == null then "sin asignar" else tojson end;
def ip4: split(".") | map(tonumber) | .[0] * 16777216 + .[1] * 65536 + .[2] * 256 + .[3];
def red: if type == "string" and test("^[0-9]{1,3}(\\.[0-9]{1,3}){3}/[0-9]{1,2}$")
         then (split("/") | {ip: (.[0] | ip4), n: (.[1] | tonumber)}) else null end;
def bloque($n): pow(2; 32 - $n);
def mismo_bloque($a; $b; $n): (($a.ip / bloque($n)) | floor) == (($b.ip / bloque($n)) | floor);
def alineada: ((.ip / bloque(.n)) | floor) * bloque(.n) == .ip;
def cumple($m; $conf; $x; $val):
  if $m.tipo == "directorio" then $val == $x
  elif $m.tipo == "enumeracion" then ($m.valores | index([$val])) != null
  elif $m.tipo == "patron" then ($val | type) == "string" and ($val | test($m.regex | split("{entorno}") | join($x)))
  elif $m.tipo == "nulo_si" then ($val == null) == ($tf[$conf][$x][$m.variable] == $m.valor)
  elif $m.tipo == "cidr" then
    ($val | lista) as $l
    | ($m.elementos == null or ($l | length) == $m.elementos)
      and all($l[]; red as $r | $r != null and ($r | alineada) and $r.n == $m.longitud
        and all(($m.dentro_de // [])[]; (ref($conf; $x; .) | red) as $d
                | $d != null and $r.n >= $d.n and mismo_bloque($r; $d; $d.n))
        and all(($m.no_solapa // [])[]; (ref($conf; $x; .) | red) as $o
                | $o != null and (mismo_bloque($r; $o; ([$r.n, $o.n] | min)) | not)))
  else false end;
[$esp.invariantes.entradas[], $esp.parametros_permitidos.entradas[], $esp.fuera_de_alcance.entradas[]
  | select(.tipo == "variable")] as $todas
| $esp.configuraciones[] as $conf
| (($tf[$conf] // {}) | keys) as $ents
| ($decl[$conf] // []) as $declaradas
| [$todas[] | select(.configuracion == $conf)] as $ev
| (
    # Clasificación: cada variable declarada en una sola entrada, o cada atributo si se reparte
    [ ($declaradas[] as $v
        | [$ev[] | select(.variable | lista | index([$v]) != null)] as $es
        | if ($es | length) == 0 then "FALLO\t9\t\($conf): la variable \($v) no está en la especificación"
          elif any($es[]; .campo != null) then
            ([$ents[] as $x | $tf[$conf][$x][$v] | select(type == "object") | keys[]] | unique) as $campos
            | ([$es[] | .campo] | sort) as $cubiertos
            | if any($es[]; .campo == null) then "FALLO\t9\t\($conf): la variable \($v) está clasificada entera y por atributos"
              elif $cubiertos != $campos then "FALLO\t9\t\($conf): los atributos clasificados de \($v) (\($cubiertos | join(", "))) no son los de su valor (\($campos | join(", ")))"
              else empty end
          elif ($es | length) > 1 then "FALLO\t9\t\($conf): la variable \($v) está en \($es | length) entradas: \([$es[].id] | join(", "))"
          else empty end),
      ($ev[] | .id as $id | (.variable | lista[]) as $v | select(($declaradas | index([$v])) == null)
        | "FALLO\t9\t\($conf): la entrada \($id) clasifica \($v), que no está declarada")
    ] as $fallos
    | if ($fallos | length) == 0 and ($declaradas | length) > 0
      then "OK\t9\t\($conf): todas las variables declaradas están clasificadas en la especificación (variables: \($declaradas | length))"
      else $fallos[] end
  ),
  (
    # Invariantes: el mismo valor en todos los entornos
    $ev[] | select(.id as $id | $esp.invariantes.entradas | any(.id == $id))
    | . as $e | ($e.variable | lista[]) as $v
    | ($v + (if $e.campo then "." + $e.campo else "" end)) as $nombre
    | [$ents[] as $x | valor_de($conf; $x; $v; $e.campo)] as $vals
    | if ($vals | unique | length) == 1
      then "OK\t9\tinvariante \($e.id) (\($conf)): \($nombre) = \($vals[0] | texto) en \($ents | join(" y "))"
      else "FALLO\t9\tinvariante \($e.id) (\($conf)): \($nombre) difiere entre entornos: \([range($ents | length) as $i | "\($ents[$i]) \($vals[$i] | texto)"] | join(", "))" end
  ),
  (
    # Parámetros permitidos: el margen en cada entorno
    $ev[] | select(.id as $id | $esp.parametros_permitidos.entradas | any(.id == $id))
    | . as $e | ($e.variable | lista[]) as $v
    | ($v + (if $e.campo then "." + $e.campo else "" end)) as $nombre
    | $ents[] as $x
    | valor_de($conf; $x; $v; $e.campo) as $val
    | "\(if cumple($e.margen; $conf; $x; $val) then "OK" else "FALLO" end)\t9\tmargen \($e.id) (\($e.margen.tipo)) en \($conf)/\($x): \($nombre) = \($val | texto)"
  )
'
if salida=$(jq -rn --argjson esp "$ESP" --argjson tf "$TF" --argjson decl "$DECL" "$VARIABLES" 2>&1); then
  informar "$salida"
else
  fallo 9 "no se pudieron evaluar las variables: $salida"
fi

# ---------- 10. Módulos ----------
MODULOS_A_TSV='
/^module "[^"]+"/ { match($0, /"[^"]+"/); m = substr($0, RSTART + 1, RLENGTH - 2); next }
m != "" && /^[[:space:]]*source[[:space:]]*=/ { match($0, /"[^"]+"/); print m "\t" substr($0, RSTART + 1, RLENGTH - 2); m = "" }'
# Filas configuración, entorno, módulo y source de todos los entornos; jq las compara de una vez
llamadas=$(for c in "${configuraciones[@]}"; do
  nombre=${c#"$ENTORNOS"/}
  for e in $(entornos_de "$c"); do
    echo "$nombre"$'\t'"$e"$'\t-\t-'
    awk "$MODULOS_A_TSV" "$c/$e"/*.tf | sed "s|^|$nombre\t$e\t|"
  done
done)
MODULOS='
(split("\n") | map(select(length > 0) | split("\t"))) as $filas
| $esp.invariantes.entradas[] | select(.tipo == "modulos") | . as $m
| ($filas | map(select(.[0] == $m.configuracion)) | map(.[1]) | unique)[] as $e
| ($filas | map(select(.[0] == $m.configuracion and .[1] == $e and .[2] != "-") | {(.[2]): .[3]}) | add // {}) as $hallados
| if $hallados == $m.modulos
  then "OK\t10\tmódulos \($m.id) en \($m.configuracion)/\($e): \($hallados | keys | join(", "))"
  else "FALLO\t10\tmódulos \($m.id) en \($m.configuracion)/\($e): el código llama a \($hallados | tojson) y la especificación dice \($m.modulos | tojson)" end
'
if salida=$(jq -R -s -r --argjson esp "$ESP" "$MODULOS" <<<"$llamadas" 2>&1); then
  informar "$salida"
else
  fallo 10 "no se pudieron comparar los módulos: $salida"
fi

# ---------- 11. Controles ----------
# Una fila por expresión: id, archivo, clase (contiene o no_contiene) y expresión
declare -A archivo_control problemas_control
orden_controles=()
while IFS=$'\t' read -r id archivo clase re; do
  [ -n "$id" ] || continue
  if [ -z "${archivo_control[$id]+x}" ]; then archivo_control[$id]=$archivo; problemas_control[$id]=""; orden_controles+=("$id"); fi
  f="$RAIZ/$archivo"
  [ -f "$f" ] || continue
  if [ "$clase" = contiene ] && ! grep -Eq -e "$re" "$f"; then problemas_control[$id]+="no contiene «$re»; "; fi
  if [ "$clase" = no_contiene ] && grep -Eq -e "$re" "$f"; then problemas_control[$id]+="contiene «$re»; "; fi
done < <(jq -r '.invariantes.entradas[] | select(.tipo == "control")
  | . as $c | ((.contiene // [])[] | [$c.id, $c.archivo, "contiene", .]), ((.no_contiene // [])[] | [$c.id, $c.archivo, "no_contiene", .])
  | join("\t")' <<<"$ESP")
for id in "${orden_controles[@]}"; do
  archivo=${archivo_control[$id]}
  if [ ! -f "$RAIZ/$archivo" ]; then
    fallo 11 "control $id: falta $archivo"
  elif [ -z "${problemas_control[$id]}" ]; then
    ok 11 "control $id ($archivo)"
  else
    fallo 11 "control $id ($archivo): ${problemas_control[$id]%; }"
  fi
done

# ---------- 12 y 13. Registros ----------
# Tipos, nombres y grupos de Azure no distinguen mayúsculas, y Azure los devuelve con la caja que
# tenga cada llamada (el grupo de nodos sale como MC_… o como mc_…): con un tipo, la máscara se
# elige y se aplica sin distinguirlas, y una fila que coincide sin distinguirlas con una esperada
# se escribe como ella. Las direcciones de Terraform (tipo null) se enmascaran como siempre
MASCARAS='
def enmascarar($tipo):
  ($tipo | if . == null then null else ascii_downcase end) as $t
  | reduce ($esp.fuera_de_alcance.entradas[] | select(.tipo == "generado") | .mascara
            | select(.tipo == null or ([.tipo] | flatten | map(ascii_downcase) | index([$t])) != null)) as $m
      (.; sub($m.patron; $m.token; if $t == null then "" else "i" end));
def como_en($esperadas): . as $v | first($esperadas[] | select(ascii_downcase == ($v | ascii_downcase))) // $v;
def diferencias($vistos; $esperados):
  ($vistos - $esperados) as $sobran | ($esperados - $vistos) as $faltan
  | (if ($sobran | length) > 0 then "; de más: \($sobran | join(", "))" else "" end)
    + (if ($faltan | length) > 0 then "; faltan: \($faltan | join(", "))" else "" end);
'
RECURSOS="$MASCARAS"'
(split("\n") | map(select(length > 0) | enmascarar(null)) | unique) as $vistos
| (if $ent.segun then ($tf[$ent.configuracion][$e][$ent.segun.variable] | tostring) else null end) as $rama
| ($ent.comunes + (if $rama then ($ent.segun.valores[$rama] // []) else [] end) | unique) as $esperados
| if $vistos == $esperados
  then "OK\t12\t\($ent.id) en \($e) (registro \($reg)): los recursos son los esperados (recursos: \($vistos | length))"
  else "FALLO\t12\t\($ent.id) en \($e) (registro \($reg)): los recursos no son los esperados (en el registro: \($vistos | length), esperados: \($esperados | length))" + diferencias($vistos; $esperados) end
'
INVENTARIO="$MASCARAS"'
def sust($s): split("{entorno}") | join($s.entorno) | split("{ubicacion}") | join($s.ubicacion // "")
              | split("{etiqueta_entorno}") | join($s.etiqueta_entorno // "");
({entorno: $e} + ([$tf[] | .[$e] // {}] | add)) as $s
| (split("\n") | map(select(length > 0) | split("\t")) | map(select(.[1] != $ent.excluir_etiqueta))) as $filas
| ($filas | map(.[1]) | unique) as $etiquetas
| ($ent.recursos | map([.tipo, (.nombre | sust($s)), (.grupo | sust($s))] | join("\t")) | sort) as $esperados
| ($filas | map(. as $f | [$f[3], ($f[4] | enmascarar($f[3])), $f[5]] | join("\t") | como_en($esperados)) | sort) as $vistos
| (if $etiquetas == [$ent.etiqueta | sust($s)]
   then "OK\t13\t\($ent.id) en \($e) (registro \($reg)): todos los recursos con entorno = \($etiquetas[0])"
   else "FALLO\t13\t\($ent.id) en \($e) (registro \($reg)): etiquetas entorno \($etiquetas | join(", ")); se espera \($ent.etiqueta | sust($s))" end),
  (if $vistos == $esperados
   then "OK\t13\t\($ent.id) en \($e) (registro \($reg)): los recursos son los esperados (recursos: \($vistos | length))"
   else "FALLO\t13\t\($ent.id) en \($e) (registro \($reg)): los recursos no son los esperados (en el registro: \($vistos | length), esperados: \($esperados | length))" + diferencias($vistos; $esperados) end)
'
HOJA="$RAIZ/$(jq -r .registros.hoja <<<"$ESP")"
CARPETA="$RAIZ/$(jq -r .registros.carpeta <<<"$ESP")"
mapfile -t codigo_registros < <(jq -r '.registros.codigo[]' <<<"$ESP")
columnas=(serie orden tipo entorno ejecucion resultado)
# Entradas de los registros, una fila por entrada con sus campos y la entrada entera en JSON
entradas_recursos=$(jq -r '.invariantes.entradas[] | select(.tipo == "recursos_terraform")
  | [.id, .configuracion, .registro, tojson] | join("\t")' <<<"$ESP")
entradas_inventario=$(jq -r '.invariantes.entradas[] | select(.tipo == "inventario")
  | [.id, .registro, tojson] | join("\t")' <<<"$ESP")
if [ ! -f "$HOJA" ]; then
  aviso "no hay hoja de la serie ($(relativa "$HOJA")): no se comparan los registros (12 y 13)"
elif cabecera=$(head -n 1 "$HOJA" | tr -d '\r' | tr '\t' '\n') \
     && faltan=$(for k in "${columnas[@]}"; do grep -qx -e "$k" <<<"$cabecera" || echo "$k"; done) && [ -n "$faltan" ]; then
  aviso "a la hoja $(relativa "$HOJA") no tiene todas las columnas que se leen (faltan: $(echo $faltan)): no se comparan los registros (12 y 13)"
else
  for e in $(for c in "${configuraciones[@]}"; do entornos_de "$c"; done | sort -u); do
    # El último ciclo correcto del entorno: la serie de número más alto y, en ella, el orden más alto
    fila=$(tr -d '\r' < "$HOJA" | awk -F'\t' -v e="$e" '
      NR == 1 { for (i = 1; i <= NF; i++) col[$i] = i; next }
      $col["tipo"] == "ciclo" && $col["entorno"] == e && $col["resultado"] == "correcta" {
        s = $col["serie"]; sub(/.*-/, "", s)
        if (f == "" || s + 0 > bs || (s + 0 == bs && $col["orden"] + 0 > bo)) {
          bs = s + 0; bo = $col["orden"] + 0; f = $col["serie"] "\t" $col["orden"] "\t" $col["ejecucion"]
        }
      }
      END { print f }')
    if [ -z "$fila" ]; then
      aviso "$e: la hoja no tiene ningún ciclo correcto de $e; no se comparan sus registros"
      continue
    fi
    IFS=$'\t' read -r serie orden ejecucion <<<"$fila"
    dir="$CARPETA/$ejecucion"
    if [ ! -d "$dir" ]; then
      aviso "$e: falta la carpeta del registro $(relativa "$dir"); no se comparan sus registros"
      continue
    fi
    reg="$ejecucion, serie $serie, orden $orden"
    # El registro describe el código de la etiqueta de su serie
    if ! git -C "$RAIZ" rev-parse -q --verify "refs/tags/$serie^{commit}" >/dev/null 2>&1; then
      aviso "$e: no se pudo comparar el código actual con $serie (sin git o sin la etiqueta); el registro $ejecucion es de esa serie"
    else
      # Cuentan también los archivos nuevos sin versionar que git no ignora
      cambiados=$( { git -C "$RAIZ" diff --name-only "$serie" -- "${codigo_registros[@]}"
                     git -C "$RAIZ" ls-files --others --exclude-standard -- "${codigo_registros[@]}"; } | wc -l)
      if [ "$cambiados" -gt 0 ]; then
        aviso "$e: el registro $ejecucion es de $serie y el código actual difiere de esa etiqueta en $(cantidad "$cambiados" archivo archivos) de $(echo "${codigo_registros[@]}"): describe una versión anterior del código"
      fi
    fi
    # 12. Recursos de Terraform
    while IFS=$'\t' read -r id conf registro entrada; do
      [ -n "$id" ] && [ -d "$ENTORNOS/$conf/$e" ] || continue
      log="$dir/${registro//\{entorno\}/$e}"
      if [ ! -f "$log" ]; then aviso "$e: falta $(relativa "$log"); no se comparan sus recursos de Terraform"; continue; fi
      if salida=$(sed -nE 's/^(.+): Creation complete after .*/\1/p' "$log" | tr -d '\r' \
          | jq -R -s -r --argjson esp "$ESP" --argjson ent "$entrada" --argjson tf "$TF" --arg e "$e" --arg reg "$reg" "$RECURSOS" 2>&1); then
        informar "$salida"
      else
        fallo 12 "$id en $e: no se pudo comparar: $salida"
      fi
    done <<<"$entradas_recursos"
    # 13. Inventario
    while IFS=$'\t' read -r id registro entrada; do
      [ -n "$id" ] || continue
      inventario="$dir/$registro"
      if [ ! -f "$inventario" ]; then aviso "$e: falta $(relativa "$inventario"); no se compara su inventario"; continue; fi
      if salida=$(tail -n +2 "$inventario" | tr -d '\r' \
          | jq -R -s -r --argjson esp "$ESP" --argjson ent "$entrada" --argjson tf "$TF" --arg e "$e" --arg reg "$reg" "$INVENTARIO" 2>&1); then
        informar "$salida"
      else
        fallo 13 "$id en $e: no se pudo comparar: $salida"
      fi
    done <<<"$entradas_inventario"
  done
fi

echo
if [ "$codigo" -eq 0 ]; then
  echo "RESULTADO: los entornos cumplen la especificación: solo difieren en lo que ella permite ($(cantidad "$avisos" aviso avisos))."
else
  echo "RESULTADO: falla la comprobación $codigo (código de salida $codigo; $(cantidad "$avisos" aviso avisos))."
fi
exit "$codigo"
