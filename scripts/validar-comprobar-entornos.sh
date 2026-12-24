#!/usr/bin/env bash
# Valida scripts/comprobar-entornos.sh inyectando fallos controlados.
#
# Para cada caso copia a un directorio temporal lo que lee el script (el propio script,
# terraform/entorno/, k8s/ y db/, solo los archivos versionados), inyecta el fallo en la copia y
# ejecuta el script copiado. El repositorio no se modifica. Un caso acierta si el código de salida
# es el esperado y el informe tiene la línea «FALLO [n]» de cada comprobación esperada; en los
# controles negativos, si termina con 0 y no informa de ningún fallo.
#
# Requisitos: bash, git, jq, tar y las herramientas básicas de texto. Sin nube ni credenciales.
# Variable opcional: SALIDA, prefijo del registro. Por defecto /tmp/validacion-comprobar-entornos-<fecha>,
# fuera del repositorio: una evidencia se registra solo poniendo SALIDA a mano.
# Código de salida: 0 si todos los casos dan lo esperado, 1 si alguno no, 2 si falta una herramienta
# o no se pudo preparar la copia.

set -uo pipefail

RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT=scripts/comprobar-entornos.sh
SALIDA="${SALIDA:-/tmp/validacion-comprobar-entornos-$(date +%Y%m%d-%H%M%S)}"
COPIADO=("$SCRIPT" terraform/entorno k8s db)
I=terraform/entorno/azure/infraestructura

for herramienta in git jq tar mktemp awk sed grep diff; do
  command -v "$herramienta" >/dev/null 2>&1 || { echo "Falta la herramienta: $herramienta" >&2; exit 2; }
done

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# ---------- Copia de referencia: los archivos versionados, con su contenido actual ----------
mkdir -p "$T/base"
if ! git -C "$RAIZ" ls-files -z -- "${COPIADO[@]}" | (cd "$RAIZ" && tar --null -T - -cf -) | tar -xf - -C "$T/base"; then
  echo "No se pudo copiar el repositorio" >&2; exit 2
fi
[ -f "$T/base/$SCRIPT" ] || { echo "No se encontró $SCRIPT" >&2; exit 2; }

# ---------- Casos ----------
# caso|comprobación|código esperado|comprobaciones con FALLO esperadas|¿cambia archivos?|descripción
CASOS=(
  "1|1 Estructura|1|1|s|Un archivo común con contenido distinto en prod/ (main.tf)"
  "2|1 Estructura|1|1|s|Un archivo que solo existe en prod/"
  "3|1 Estructura|1|1|s|Un segundo overlay en k8s/overlays/"
  "4|1 Estructura|1|1|s|Una configuración nueva sin directorios de entorno (solo modulos/)"
  "5|2 Bloqueo|2|2|s|.terraform.lock.hcl distinto en prod/ (una versión de proveedor cambiada)"
  "6|2 Bloqueo|2|2|s|Falta .terraform.lock.hcl en prod/"
  "7|3 Variables|3|3|s|Los dos terraform.tfvars asignan una variable no declarada"
  "8|3 Variables|3|3|s|Solo prod/ asigna una variable declarada (ejecucion)"
  "9|3 Variables|3|3,4,5|s|Falta terraform.tfvars en prod/ (también fallan la 4 y la 5: sin él, todos los valores de dev cuentan como propios de un entorno)"
  "10|4 Estado|4|4|s|backend.tf de prod/ con la clave de dev"
  "11|4 Estado|4|4|s|entorno = \"dev\" en el terraform.tfvars de prod/"
  "12|4 Estado|4|4|s|backend.tf con algo más que la clave"
  "13|4 Estado|4|4|s|Un bloque backend en otro archivo, igual en los dos entornos"
  "14|4 Estado|4|4|s|Falta backend.tf en prod/"
  "15|5 Valores en el código|5|5|s|Un valor de prod (10.20.0.0/16) en un módulo de Terraform"
  "16|5 Valores en el código|5|5|s|Un valor de un entorno (produccion) en k8s/base/"
  "17|6 Catálogo|6|6|s|Un exercise_count cambiado en db/conteos.json"
  "18|6 Catálogo|6|6|s|db/conteos.json no es JSON válido"
  "19|6 Catálogo|6|6|s|Un par de db/seed_data.sql con un ejercicio que no existe"
  "20|6 Catálogo|6|6|s|Un par de db/seed_data.sql con un grupo muscular que no existe"
  "21|6 Catálogo|6|6|s|Falta db/conteos.json"
  "22|Herramientas|7||n|Falta jq en el PATH"
  "23|Estructura del repositorio|7||s|terraform/entorno/ sin configuraciones"
  "24|Prioridad|2|2,5|s|Los fallos 5 y 15 a la vez: sale el código más bajo y el informe lista los dos"
  "25|Control negativo|0||n|Copia sin cambios (incluye los valores del dominio de datos que usa el código)"
  "26|Control negativo|0||s|.terraform/ y plan.tfplan con valores de prod solo en prod/: artefactos locales excluidos"
  "27|Control negativo|0||s|letsencrypt-prod, producción y /dev/null en un módulo: contienen el nombre de un entorno sin ser ese valor"
)

# Cada inyección se ejecuta dentro de la copia del caso
inyectar_1()  { echo '# inyectado' >> "$I/prod/main.tf"; }
inyectar_2()  { echo '# inyectado' > "$I/prod/inyectado.tf"; }
inyectar_3()  { mkdir -p k8s/overlays/inyectado && cp k8s/overlays/entorno/kustomization.yaml k8s/overlays/inyectado/; }
inyectar_4()  { mkdir -p terraform/entorno/azure/inyectada/modulos/m && echo '# inyectado' > terraform/entorno/azure/inyectada/modulos/m/main.tf; }
inyectar_5()  { sed -i '0,/version *= *"[^"]*"/s//version     = "0.0.0"/' "$I/prod/.terraform.lock.hcl"; }
inyectar_6()  { rm "$I/prod/.terraform.lock.hcl"; }
inyectar_7()  { for e in dev prod; do echo 'variable_inyectada = "inyeccion-7"' >> "$I/$e/terraform.tfvars"; done; }
inyectar_8()  { echo 'ejecucion = "inyeccion-8"' >> "$I/prod/terraform.tfvars"; }
inyectar_9()  { rm "$I/prod/terraform.tfvars"; }
inyectar_10() { sed -i 's/entorno-prod-infraestructura/entorno-dev-infraestructura/' "$I/prod/backend.tf"; }
inyectar_11() { sed -i -E 's/^entorno[[:space:]]*=[[:space:]]*"prod"/entorno = "dev"/' "$I/prod/terraform.tfvars"; }
inyectar_12() { sed -i '/key *=/a\    resource_group_name = "inyectado"' "$I/prod/backend.tf"; }
inyectar_13() { for e in dev prod; do printf 'terraform {\n  backend "local" {}\n}\n' > "$I/$e/backend-inyectado.tf"; done; }
inyectar_14() { rm "$I/prod/backend.tf"; }
inyectar_15() { echo '# 10.20.0.0/16' >> "$I/modulos/red/main.tf"; }
inyectar_16() { echo '# produccion' >> k8s/base/backend.yaml; }
# 17 y 19 reescriben el archivo entero: comprueban que el cambio está, porque reescribir sin él
# también cambiaría el archivo (formato del JSON, salto de línea final)
inyectar_17() {
  local antes; antes=$(jq '.[] | select(.name == "Bíceps") | .exercise_count' db/conteos.json)
  jq '(.[] | select(.name == "Bíceps") | .exercise_count) |= . + 1' db/conteos.json > db/conteos.tmp && mv db/conteos.tmp db/conteos.json
  [ -n "$antes" ] && [ "$(jq '.[] | select(.name == "Bíceps") | .exercise_count' db/conteos.json)" = "$((antes + 1))" ]
}
inyectar_18() { echo '{' >> db/conteos.json; }
inyectar_19() {
  # seed_data.sql puede tener finales de línea CRLF, que el script quita antes de leerlo
  awk '{ print } /^INSERT INTO exercise_musclegroup/ { b = 1 }
       b && /^FROM \(VALUES\r?$/ { print "    (\047Ejercicio inexistente\047, \047Bíceps\047),"; b = 0 }' \
    db/seed_data.sql > db/seed.tmp && mv db/seed.tmp db/seed_data.sql
  grep -q "^    ('Ejercicio inexistente', 'Bíceps'),$" db/seed_data.sql
}
inyectar_20() {
  # Un ejercicio que sí existe (el primer par del bloque) con un grupo que no existe
  awk '{ print } /^INSERT INTO exercise_musclegroup/ { b = 1 }
       b && /^FROM \(VALUES\r?$/ { print "    (\047Patada en polea\047, \047Grupo inexistente\047),"; b = 0 }' \
    db/seed_data.sql > db/seed.tmp && mv db/seed.tmp db/seed_data.sql
  grep -q "^    ('Patada en polea', 'Grupo inexistente'),$" db/seed_data.sql
}
inyectar_21() { rm db/conteos.json; }
inyectar_22() {
  # PATH con las herramientas que usa el script, salvo jq
  mkdir -p "$T/sin-jq"
  for h in dirname find sort awk diff cmp comm grep sed uniq head tr mktemp rm cat; do
    ln -sf "$(command -v "$h")" "$T/sin-jq/$h"
  done
  RUTA="$T/sin-jq"
}
inyectar_23() { rm -rf terraform/entorno/*; }
inyectar_24() { inyectar_5 && inyectar_15; }
inyectar_25() { :; }
inyectar_26() {
  mkdir -p "$I/prod/.terraform/modules"
  echo 'cidr = "10.20.0.0/16"' > "$I/prod/.terraform/modules/inyectado.tf"
  echo 'prod 10.20.0.0/16' > "$I/prod/plan.tfplan"
}
inyectar_27() { echo '# letsencrypt-prod, producción, /dev/null' >> "$I/modulos/red/main.tf"; }

# ---------- Registro ----------
archivo="${SALIDA}.tsv"
# Un registro existente puede ser una evidencia: no se sobrescribe
[ ! -e "$archivo" ] || { echo "Ya existe $archivo: elegir otro SALIDA" >&2; exit 2; }
mkdir -p "$(dirname "$archivo")"
n_casos=${#CASOS[@]}
n_negativos=$(printf '%s\n' "${CASOS[@]}" | awk -F'|' '$3 == 0' | wc -l)
cambios=$(git -C "$RAIZ" status --porcelain --untracked-files=no -- "${COPIADO[@]}" | wc -l)
{
  printf '# script\t%s\n' "$SCRIPT"
  printf '# blob\t%s\n' "$(git -C "$RAIZ" hash-object "$SCRIPT" | cut -c1-12)"
  printf '# ultimo commit del script\t%s\n' "$(git -C "$RAIZ" log -1 --format='%h %ad' --date=short -- "$SCRIPT")"
  printf '# commit del repositorio\t%s\n' "$(git -C "$RAIZ" rev-parse --short=7 HEAD)"
  printf '# cambios locales en lo copiado\t%s\n' "$cambios"
  printf '# fecha\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '# casos\t%s\n' "$n_casos"
  printf '# fallos inyectados\t%s\n' "$((n_casos - n_negativos))"
  printf '# controles negativos\t%s\n' "$n_negativos"
  printf 'caso\tcomprobacion\tdescripcion\tesperado\tobtenido\tfallos_informados\tresultado\n'
} > "$archivo"

# ---------- Ejecución ----------
aciertos=0
for fila in "${CASOS[@]}"; do
  IFS='|' read -r n comprobacion esperado esperadas cambia descripcion <<<"$fila"
  rm -rf "$T/caso"; cp -a "$T/base" "$T/caso"
  RUTA=$PATH
  (cd "$T/caso" && "inyectar_$n") || { echo "Caso $n: no se pudo inyectar el fallo" >&2; exit 2; }
  [ "$n" = 22 ] && inyectar_22
  # Una inyección que no cambia nada no prueba nada
  if [ "$cambia" = s ] && diff -rq "$T/base" "$T/caso" >/dev/null 2>&1; then
    echo "Caso $n: la inyección no cambió ningún archivo" >&2; exit 2
  fi
  (cd "$T/caso" && PATH="$RUTA" "$BASH" "$SCRIPT") > "$T/informe" 2>&1
  obtenido=$?
  informados=$(grep -oE '^FALLO \[[0-9]+\]' "$T/informe" | grep -oE '[0-9]+' | sort -un | paste -sd, -)
  bien=1
  [ "$obtenido" = "$esperado" ] || bien=0
  for c in ${esperadas//,/ }; do
    grep -q "^FALLO \[$c\]" "$T/informe" || bien=0
  done
  if [ "$esperado" = 0 ] && [ -n "$informados" ]; then bien=0; fi
  if [ "$bien" = 1 ]; then resultado=OK; aciertos=$((aciertos + 1)); else resultado=FALLO; fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$n" "$comprobacion" "$descripcion" "$esperado" "$obtenido" "${informados:--}" "$resultado" >> "$archivo"
  printf '%-5s [%2s] %s (esperado %s, obtenido %s, fallos informados: %s)\n' "$resultado" "$n" "$descripcion" "$esperado" "$obtenido" "${informados:-ninguno}"
  if [ "$resultado" = FALLO ]; then sed 's/^/        /' "$T/informe" >&2; fi
done

echo
echo "Registro en $archivo"
echo "RESULTADO: $aciertos de $n_casos casos dan lo esperado ($((n_casos - n_negativos)) fallos inyectados, $n_negativos controles negativos)."
[ "$aciertos" -eq "$n_casos" ]
