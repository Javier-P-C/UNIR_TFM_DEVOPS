#!/usr/bin/env bash
# Comprueba que los entornos de la capa de entorno solo difieren en valores declarados.
#
# Cada configuración (terraform/entorno/<nube>/<configuración>/) tiene un directorio por entorno
# con el mismo código. Lo único que puede diferir es la declaración de valores: terraform.tfvars
# y la clave del estado en backend.tf. Comprobaciones, en este orden:
#   1. Estructura: los directorios de entorno de cada configuración tienen los mismos archivos con
#      el mismo contenido, salvo terraform.tfvars, backend.tf y .terraform.lock.hcl (comprobación 2),
#      y k8s/overlays/ contiene exactamente un overlay, el mismo para todos los entornos.
#   2. Bloqueo: los .terraform.lock.hcl son idénticos byte a byte. Con dos raíces, un init en una
#      sola podría resolver otras versiones de los proveedores.
#   3. Variables: los terraform.tfvars asignan el mismo conjunto de variables, y todas están
#      declaradas en variables.tf.
#   4. Estado: en cada directorio, el nombre del directorio, el entorno de terraform.tfvars y el de
#      la clave de backend.tf coinciden; backend.tf no contiene nada más que el bloque backend y
#      ningún otro archivo declara un backend. Impide, por ejemplo, que la aplicación de un entorno
#      lea el estado de infraestructura de otro.
#   5. Valores de un entorno en el código: ningún valor que difiera entre los terraform.tfvars de
#      una configuración aparece en el código de Terraform ni en k8s/ (base, cluster, overlays).
#   6. Catálogo: db/conteos.json concuerda con los exercise_count que produce db/seed_data.sql.
#
# Excluidos por ser la declaración de valores o artefactos locales: terraform.tfvars, backend.tf,
# .terraform/ y *.tfplan.
#
# No necesita nube ni Terraform: solo bash, jq y las herramientas básicas de texto.
# Código de salida: 0 si todo pasa; si algo falla, el número de la primera comprobación que falla
# (1 a 6), después de informar de todas; 7 si falta una herramienta o el repositorio no tiene la
# estructura esperada.

set -uo pipefail

RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENTORNOS="$RAIZ/terraform/entorno"
CODIGO_K8S=("$RAIZ/k8s/base" "$RAIZ/k8s/cluster" "$RAIZ/k8s/overlays")

for herramienta in jq awk diff cmp comm grep sed sort uniq find; do
  command -v "$herramienta" >/dev/null 2>&1 || { echo "Falta la herramienta: $herramienta" >&2; exit 7; }
done

codigo=0
fallo() {
  echo "FALLO [$1] $2"
  if [ "$codigo" -eq 0 ] || [ "$1" -lt "$codigo" ]; then codigo=$1; fi
}
ok() { echo "OK    [$1] $2"; }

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

# ---------- 1. Estructura ----------
for c in "${configuraciones[@]}"; do
  nombre=${c#"$ENTORNOS"/}
  mapfile -t es < <(entornos_de "$c")
  if [ "${#es[@]}" -eq 0 ]; then fallo 1 "$nombre: no tiene directorios de entorno"; continue; fi
  ref=${es[0]}
  for e in "${es[@]:1}"; do
    d=$(diff -rq -x terraform.tfvars -x backend.tf -x .terraform.lock.hcl -x .terraform -x '*.tfplan' \
          "$c/$ref" "$c/$e" 2>&1)
    if [ -n "$d" ]; then
      fallo 1 "$nombre: $ref/ y $e/ difieren fuera de la declaración de valores:"
      echo "$d" | sed "s|$RAIZ/||g; s/^/        /"
    else
      ok 1 "$nombre: $ref/ y $e/ tienen el mismo código"
    fi
  done
done
# Un solo overlay para todos los entornos: un segundo directorio sería un entorno escrito aparte
mapfile -t overlays < <(find "$RAIZ/k8s/overlays" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | sort)
if [ "${#overlays[@]}" -eq 1 ]; then
  ok 1 "k8s/overlays/ tiene un solo overlay (${overlays[0]}/)"
else
  fallo 1 "k8s/overlays/ debe tener exactamente un overlay y tiene ${#overlays[@]}: ${overlays[*]:-ninguno}"
fi

# ---------- 2. Bloqueo ----------
for c in "${configuraciones[@]}"; do
  nombre=${c#"$ENTORNOS"/}
  mapfile -t es < <(entornos_de "$c")
  [ "${#es[@]}" -gt 0 ] || continue
  ref=${es[0]}
  for e in "${es[@]}"; do
    [ -f "$c/$e/.terraform.lock.hcl" ] || fallo 2 "$nombre/$e: falta .terraform.lock.hcl"
  done
  for e in "${es[@]:1}"; do
    [ -f "$c/$ref/.terraform.lock.hcl" ] && [ -f "$c/$e/.terraform.lock.hcl" ] || continue
    if cmp -s "$c/$ref/.terraform.lock.hcl" "$c/$e/.terraform.lock.hcl"; then
      ok 2 "$nombre: .terraform.lock.hcl idéntico en $ref/ y $e/"
    else
      fallo 2 "$nombre: .terraform.lock.hcl distinto en $ref/ y $e/ (versiones de proveedores distintas)"
      diff "$c/$ref/.terraform.lock.hcl" "$c/$e/.terraform.lock.hcl" | head -n 20 | sed 's/^/        /'
    fi
  done
done

# ---------- 3. Variables ----------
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
    esperada="entorno-${e}-${config}.tfstate"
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
    hallazgos=$(grep -rnE --include='*.tf' --include='*.sh' --include='*.sql' --include='*.yaml' \
                  --include='*.yml' --include='*.hcl' --include='*.tftpl' -e "$patron" \
                  "$ENTORNOS" "${CODIGO_K8S[@]}" 2>/dev/null \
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
  || ok 5 "ninguno de los $valores_propios_total valores propios de un entorno aparece en el código"

# ---------- 6. Catálogo ----------
SEED="$RAIZ/db/seed_data.sql"
CONTEOS="$RAIZ/db/conteos.json"
if [ ! -f "$SEED" ] || [ ! -f "$CONTEOS" ]; then
  fallo 6 "falta db/seed_data.sql o db/conteos.json"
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
    fallo 6 "db/seed_data.sql tiene pares que no producen fila:"
    sed 's/^/        /' "$errores_seed"
  fi
  if ! referencia=$(jq -S 'sort_by(.name)' "$CONTEOS" 2>/dev/null); then
    fallo 6 "db/conteos.json no es JSON válido"
  elif [ "$(jq -c . <<<"$calculados")" = "$(jq -c . <<<"$referencia")" ]; then
    ok 6 "db/conteos.json concuerda con db/seed_data.sql ($(jq length <<<"$referencia") grupos musculares)"
  else
    fallo 6 "db/conteos.json no concuerda con db/seed_data.sql (< conteos.json, > seed_data.sql):"
    diff <(jq -r '.[] | "\(.name)\t\(.exercise_count)"' <<<"$referencia") \
         <(jq -r '.[] | "\(.name)\t\(.exercise_count)"' <<<"$calculados") | grep -E '^[<>]' | sed 's/^/        /'
  fi
fi

echo
if [ "$codigo" -eq 0 ]; then
  echo "RESULTADO: los entornos solo difieren en valores declarados."
else
  echo "RESULTADO: falla la comprobación $codigo (código de salida $codigo)."
fi
exit "$codigo"
