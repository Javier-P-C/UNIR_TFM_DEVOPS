#!/usr/bin/env bash
# Valida scripts/comprobar-entornos.sh inyectando fallos controlados.
#
# Copia a un directorio temporal lo que lee el script: el propio script, terraform/entorno/, k8s/,
# db/, mediciones/automatizado/ y la .gitignore, con los archivos versionados y los nuevos que git
# no ignora, en su estado actual. La copia es un repositorio git de un solo commit con las etiquetas de la hoja
# de la serie: para el script, el código copiado es el de la serie. Cada caso parte de esa copia,
# inyecta su fallo y ejecuta el script copiado. El repositorio no se modifica.
# Un caso acierta si:
#   - el código de salida es el esperado;
#   - el informe tiene la línea «FALLO [n]» de cada comprobación esperada, y ninguna si se espera 0;
#   - si el caso indica un aviso, alguna línea «AVISO» coincide con él («!»: ninguna línea AVISO);
#   - si el caso indica comprobaciones correctas, el informe tiene una línea «OK [n]» de cada una.
#
# Requisitos: bash, git, jq, tar y las herramientas básicas de texto. Sin nube ni credenciales.
# Variable opcional: SALIDA, prefijo del registro. Por defecto /tmp/validacion-comprobar-entornos-<fecha>,
# fuera del repositorio: una evidencia se registra solo poniendo SALIDA a mano.
# Código de salida: 0 si todos los casos dan lo esperado, 1 si alguno no, 2 si falta una herramienta
# o no se pudo preparar la copia.

set -uo pipefail

RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARNES="scripts/$(basename "${BASH_SOURCE[0]}")"
SCRIPT=scripts/comprobar-entornos.sh
SALIDA="${SALIDA:-/tmp/validacion-comprobar-entornos-$(date +%Y%m%d-%H%M%S)}"
# .gitignore: el script pregunta a git por los archivos nuevos que no ignora
COPIADO=("$SCRIPT" terraform/entorno k8s db mediciones/automatizado .gitignore)
I=terraform/entorno/azure/infraestructura
A=terraform/entorno/azure/aplicacion
E=terraform/entorno/especificacion.json
M=mediciones/automatizado

for herramienta in git jq tar mktemp awk sed grep diff; do
  command -v "$herramienta" >/dev/null 2>&1 || { echo "Falta la herramienta: $herramienta" >&2; exit 2; }
done

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# ---------- Copia de referencia: lo que lee el script, con su contenido actual ----------
mkdir -p "$T/base"
if ! git -C "$RAIZ" ls-files -z --cached --others --exclude-standard -- "${COPIADO[@]}" \
     | (cd "$RAIZ" && tar --null -T - -cf -) | tar -xf - -C "$T/base"; then
  echo "No se pudo copiar el repositorio" >&2; exit 2
fi
for f in "$SCRIPT" "$E" "$M/serie.tsv"; do
  [ -f "$T/base/$f" ] || { echo "No se encontró $f" >&2; exit 2; }
done

# La copia es un repositorio aparte, sin la configuración git del usuario (firma, ganchos, finales
# de línea): el script la usa igual en todos los casos
git_copia() {
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
    git -C "$T/base" -c init.defaultBranch=principal -c user.name=arnes -c user.email=arnes@localhost "$@"
}
series=$(tr -d '\r' < "$T/base/$M/serie.tsv" \
  | awk -F'\t' 'NR == 1 { for (i = 1; i <= NF; i++) if ($i == "serie") c = i; next } c { print $c }' | sort -u)
preparar_git() {
  local s
  # -f: el commit lleva todo lo copiado, aunque la .gitignore copiada ignore algo versionado a la fuerza
  git_copia init -q && git_copia add -A -f && git_copia commit -q -m "copia de referencia" || return 1
  for s in $series; do git_copia tag "$s" || return 1; done
}
[ -n "$series" ] || { echo "La hoja $M/serie.tsv no tiene series" >&2; exit 2; }
preparar_git || { echo "No se pudo preparar el repositorio de la copia" >&2; exit 2; }

# El último ciclo correcto de cada entorno, como lo elige el script: los casos de registros lo tocan
ultimo_ciclo() {
  tr -d '\r' < "$T/base/$M/serie.tsv" | awk -F'\t' -v e="$1" '
    NR == 1 { for (i = 1; i <= NF; i++) c[$i] = i; next }
    $c["tipo"] == "ciclo" && $c["entorno"] == e && $c["resultado"] == "correcta" {
      s = $c["serie"]; sub(/.*-/, "", s)
      if (f == "" || s + 0 > bs || (s + 0 == bs && $c["orden"] + 0 > bo)) { bs = s + 0; bo = $c["orden"] + 0; f = $c["ejecucion"] }
    }
    END { print f }'
}
reg_dev=$(ultimo_ciclo dev)
reg_prod=$(ultimo_ciclo prod)
if [ -z "$reg_dev" ] || [ -z "$reg_prod" ] || [ ! -d "$T/base/$M/$reg_dev" ] || [ ! -d "$T/base/$M/$reg_prod" ]; then
  echo "No se encontraron los registros del último ciclo correcto de dev y de prod" >&2; exit 2
fi
RD=$M/$reg_dev
RP=$M/$reg_prod

# ---------- Casos ----------
# caso|comprobación|código esperado|comprobaciones con FALLO esperadas|¿cambia archivos?|descripción
#   y, opcionales: |aviso esperado (expresión regular; «!»: ningún aviso)|comprobaciones con OK esperadas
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
  "28|8 Especificación|8|8|s|Falta terraform/entorno/especificacion.json"
  "29|8 Especificación|8|8|s|La especificación no es JSON válido"
  "30|8 Especificación|8|8|s|formato = 2"
  "31|8 Especificación|8|8|s|Falta registros.hoja"
  "32|8 Especificación|8|8|s|Una entrada sin motivo (ttl-dns)"
  "33|8 Especificación|8|8|s|Un id repetido (ttl-dns dos veces)"
  "34|8 Especificación|8|8|s|Un control en parámetros permitidos (control-cluster-sin-ssh)"
  "35|8 Especificación|8|8|s|Un margen de tipo desconocido (rango, en datos)"
  "36|8 Especificación|8|8|s|Una variable de una configuración desconocida (azure/aplicacio)"
  "37|8 Especificación|8|8|s|Falta la comprobación de código bloqueo"
  "38|1 Estructura|1|1|s|La especificación lista una configuración que no existe (azure/recuperacion)"
  "39|9 Variables|9|9|s|Una variable declarada, igual en los dos entornos, que no está en la especificación"
  "40|9 Variables|9|9|s|Una variable en dos entradas (ttl_dns también en sesion-aplicacion)"
  "41|9 Variables|9|9|s|Una entrada que clasifica una variable no declarada"
  "42|9 Variables|9|9|s|Una variable clasificada entera y por atributos (subred_cluster)"
  "43|9 Variables|9|9|s|Un atributo sin clasificar (sin la entrada subred-cluster-nombre)"
  "44|9 Variables|9|9|s|Un invariante distinto: nodos.cantidad = 3 en prod/"
  "45|9 Margen directorio|4|4,9|s|entorno = \"dev\" en aplicacion/prod/ (también falla la 4, que compara el directorio con terraform.tfvars)"
  "46|9 Margen enumeracion|9|9,13|s|etiqueta_entorno = \"preproduccion\" en prod/ (también falla la 13: el inventario de prod lleva la etiqueta produccion)"
  "47|9 Margen patron|9|9|s|La zona DNS de prod/ con otro nombre (tfm-produccion.private...)"
  "48|9 Margen nulo_si|9|9|s|respaldo_clave con valor en aplicacion/dev/, que tiene datos = \"catalogo\""
  "49|9 Margen cidr|9|9|s|La VNet de prod/ con longitud 17"
  "50|9 Margen cidr|9|9|s|La subred de la base de prod/ fuera de la VNet (10.21.4.0/24)"
  "51|9 Margen cidr|9|9|s|La subred de la base de prod/ solapada con la del clúster (10.20.1.0/24)"
  "52|9 Margen cidr|9|9|s|La subred del clúster de prod/ sin alinear (10.20.1.0/22)"
  "53|9 Margen cidr|9|9|s|La VNet de prod/ con dos rangos"
  "54|9 Lectura|9|9,12|s|ttl_dns = 6e1 en aplicacion/prod/: HCL válido que el lector no admite (también falla la 12: sin los valores de prod/ no se sabe su rama de datos)"
  "55|10 Módulos|10|10|s|La especificación espera otro source (../modulos/publicacion-v2)"
  "56|10 Módulos|10|10|s|Una llamada a un módulo más, igual en los dos entornos"
  "57|11 Controles|11|11|s|Falta una expresión de contiene (workload_identity_enabled = false)"
  "58|11 Controles|11|11|s|Aparece una expresión de no_contiene (un bloque linux_profile en el clúster)"
  "59|11 Controles|11|11|s|No existe el archivo del control (modulos/identidad/main.tf renombrado)"
  "60|12 Recursos de Terraform|12|12|s|Un recurso de más en el log de apply de prod/"
  "61|12 Recursos de Terraform|12|12|s|Falta un recurso esperado en el log de apply de dev/ (la VNet)"
  "62|12 Recursos de Terraform|12|12|s|Las ramas de datos intercambiadas en la especificación"
  "63|12 Recursos de Terraform|12|12|s|Sin la máscara del hash del ConfigMap"
  "64|13 Inventario|13|13|s|Una fila de más en el inventario de prod/"
  "65|13 Inventario|13|13|s|Una fila del inventario de prod/ con la etiqueta de otro entorno"
  "66|13 Inventario|13|13|s|Sin la máscara del sufijo de PostgreSQL"
  "67|13 Inventario|13|13|s|Un marcador mal escrito ({entornos})"
  "68|Aviso|0||s|Sin hoja de la serie|no hay hoja de la serie"
  "69|Aviso|0||s|La hoja sin la columna resultado|no tiene todas las columnas que se leen \(faltan: resultado\)"
  "70|Aviso|0||s|Ningún ciclo correcto de dev en la hoja: se comparan los registros de prod|ningún ciclo correcto de dev|12,13"
  "71|Aviso|0||s|Falta la carpeta del registro de dev: se comparan los registros de prod|falta la carpeta del registro|12,13"
  "72|Aviso|0||s|Falta inventario-5.tsv de prod: se comparan los demás registros|falta .*inventario-5\.tsv|12,13"
  "73|Aviso|0||s|Copia sin git: no se compara el código con la etiqueta, sí los registros|sin git o sin la etiqueta|12,13"
  "74|Aviso|0||s|Código distinto de la etiqueta (un comentario en k8s/base/)|describe una versión anterior del código|12,13"
  "75|Prioridad|9|9,12|s|Los fallos 44 y 60 a la vez: sale el código más bajo y el informe lista los dos"
  "76|Aviso con fallo|11|11|s|Los casos 68 y 57 a la vez: el aviso no cambia el código de salida|no hay hoja de la serie"
  "77|Control negativo|0||n|Copia sin cambios: ningún AVISO y OK de todas las comprobaciones|!|1,2,3,4,5,6,9,10,11,12,13"
  "78|Control negativo|0||s|prod/ movida entera a 10.30.0.0/16 con sus subredes: parámetros permitidos dentro de su margen|describe una versión anterior del código|1,2,3,4,5,6,9,10,11,12,13"
  "79|Control negativo|0||s|tag_imagenes = 5155b29 en aplicacion/dev/ y bc6a724 en aplicacion/prod/: una variable fuera de alcance que difiere entre entornos|describe una versión anterior del código|1,2,3,4,5,6,9,10,11,12,13"
  "80|Control negativo|0||s|La especificación con sus listas en orden inverso|!|1,2,3,4,5,6,9,10,11,12,13"
  "81|Aviso|0||s|Un .tf nuevo sin versionar en un módulo también es código distinto de la etiqueta. Hallazgo de la validación: el aviso contaba solo los archivos versionados y los casos 2, 3, 4 y 13, que añaden archivos, terminaban sin avisos; el script cuenta ahora también los nuevos que git no ignora|describe una versión anterior del código|12,13"
  "82|Control negativo|0||s|El grupo de nodos en minúsculas (mc_) en el NSG de los nodos y el balanceador del inventario de dev/, como lo devuelve Azure después de desplegar la aplicación: tipo, nombre y grupo se comparan sin distinguir mayúsculas|!|13"
  "83|Control negativo|0||s|Los tipos del inventario de prod/ en minúsculas (microsoft.network/…): las máscaras se eligen sin distinguir mayúsculas|!|13"
  "84|Control negativo|0||s|Los nombres con parte generada del inventario de prod/ en mayúsculas (conjunto de escalado, NSG de los nodos, PostgreSQL, IP pública): las máscaras se aplican sin distinguir mayúsculas|!|13"
  "85|13 Inventario|13|13|s|El NSG de los nodos de prod/ en el grupo de nodos de dev, en minúsculas: un grupo que difiere en algo más que la caja sigue fallando"
)

# Cambia la especificación con un filtro de jq y comprueba con otro que el cambio está: reescribirla
# con jq cambia el archivo aunque el filtro no haga nada (formato)
esp() { jq "$1" "$E" > "$E.tmp" && mv "$E.tmp" "$E" && jq -e "$2" "$E" > /dev/null; }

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
# 28 a 37: especificación que falta o no es válida
inyectar_28() { rm "$E"; }
inyectar_29() { echo '{' >> "$E"; }
inyectar_30() { esp '.formato = 2' '.formato == 2'; }
inyectar_31() { esp 'del(.registros.hoja)' '.registros | has("hoja") | not'; }
inyectar_32() {
  esp '(.invariantes.entradas[] | select(.id == "ttl-dns")) |= del(.motivo)' \
      '.invariantes.entradas[] | select(.id == "ttl-dns") | has("motivo") | not'
}
inyectar_33() {
  esp '.invariantes.entradas += [.invariantes.entradas[] | select(.id == "ttl-dns")]' \
      '[.invariantes.entradas[] | select(.id == "ttl-dns")] | length == 2'
}
inyectar_34() {
  esp '[.invariantes.entradas[] | select(.id == "control-cluster-sin-ssh")] as $c
       | .invariantes.entradas -= $c | .parametros_permitidos.entradas += $c' \
      'any(.parametros_permitidos.entradas[]; .id == "control-cluster-sin-ssh") and all(.invariantes.entradas[]; .id != "control-cluster-sin-ssh")'
}
inyectar_35() {
  esp '(.parametros_permitidos.entradas[] | select(.id == "datos") | .margen.tipo) = "rango"' \
      '.parametros_permitidos.entradas[] | select(.id == "datos") | .margen.tipo == "rango"'
}
inyectar_36() {
  esp '(.invariantes.entradas[] | select(.id == "ttl-dns") | .configuracion) = "azure/aplicacio"' \
      '.invariantes.entradas[] | select(.id == "ttl-dns") | .configuracion == "azure/aplicacio"'
}
inyectar_37() { esp '.invariantes.entradas |= map(select(.id != "codigo-bloqueo"))' 'all(.invariantes.entradas[]; .id != "codigo-bloqueo")'; }
inyectar_38() { esp '.configuraciones += ["azure/recuperacion"]' 'any(.configuraciones[]; . == "azure/recuperacion")'; }
# 39 a 54: variables
inyectar_39() {
  for e in dev prod; do printf '\nvariable "inyectada" {\n  type    = string\n  default = "inyeccion-39"\n}\n' >> "$A/$e/variables.tf"; done
}
inyectar_40() {
  esp '(.fuera_de_alcance.entradas[] | select(.id == "sesion-aplicacion") | .variable) += ["ttl_dns"]' \
      '.fuera_de_alcance.entradas[] | select(.id == "sesion-aplicacion") | any(.variable[]; . == "ttl_dns")'
}
inyectar_41() {
  esp '.invariantes.entradas += [{"id": "no-declarada", "tipo": "variable", "configuracion": "azure/aplicacion", "variable": "no_declarada", "motivo": "inyectada"}]' \
      'any(.invariantes.entradas[]; .id == "no-declarada")'
}
inyectar_42() {
  esp '.invariantes.entradas += [{"id": "subred-cluster-entera", "tipo": "variable", "configuracion": "azure/infraestructura", "variable": "subred_cluster", "motivo": "inyectada"}]' \
      'any(.invariantes.entradas[]; .id == "subred-cluster-entera")'
}
inyectar_43() { esp '.invariantes.entradas |= map(select(.id != "subred-cluster-nombre"))' 'all(.invariantes.entradas[]; .id != "subred-cluster-nombre")'; }
inyectar_44() {
  sed -i -E 's/(cantidad[[:space:]]*=[[:space:]]*)2/\13/' "$I/prod/terraform.tfvars"
  grep -qE 'cantidad[[:space:]]*=[[:space:]]*3' "$I/prod/terraform.tfvars"
}
inyectar_45() {
  sed -i -E 's/^entorno[[:space:]]*=[[:space:]]*"prod"/entorno = "dev"/' "$A/prod/terraform.tfvars"
  grep -q '^entorno = "dev"' "$A/prod/terraform.tfvars"
}
inyectar_46() {
  sed -i -E 's/^(etiqueta_entorno[[:space:]]*=[[:space:]]*)"produccion"/\1"preproduccion"/' "$I/prod/terraform.tfvars"
  grep -q '"preproduccion"' "$I/prod/terraform.tfvars"
}
inyectar_47() {
  sed -i 's/"tfm-prod\.private\./"tfm-produccion.private./' "$I/prod/terraform.tfvars"
  grep -q '"tfm-produccion\.private\.' "$I/prod/terraform.tfvars"
}
inyectar_48() {
  sed -i -E 's|^respaldo_clave[[:space:]]*=[[:space:]]*null|respaldo_clave = "dev/inyectado.dump"|' "$A/dev/terraform.tfvars"
  grep -q '"dev/inyectado.dump"' "$A/dev/terraform.tfvars"
}
inyectar_49() { sed -i 's|"10\.20\.0\.0/16"|"10.20.0.0/17"|' "$I/prod/terraform.tfvars" && grep -q '"10\.20\.0\.0/17"' "$I/prod/terraform.tfvars"; }
inyectar_50() { sed -i 's|"10\.20\.4\.0/24"|"10.21.4.0/24"|' "$I/prod/terraform.tfvars" && grep -q '"10\.21\.4\.0/24"' "$I/prod/terraform.tfvars"; }
inyectar_51() { sed -i 's|"10\.20\.4\.0/24"|"10.20.1.0/24"|' "$I/prod/terraform.tfvars" && grep -q '"10\.20\.1\.0/24"' "$I/prod/terraform.tfvars"; }
inyectar_52() { sed -i 's|"10\.20\.0\.0/22"|"10.20.1.0/22"|' "$I/prod/terraform.tfvars" && grep -q '"10\.20\.1\.0/22"' "$I/prod/terraform.tfvars"; }
inyectar_53() {
  sed -i 's|\["10\.20\.0\.0/16"\]|["10.20.0.0/16", "10.21.0.0/16"]|' "$I/prod/terraform.tfvars"
  grep -q '"10\.21\.0\.0/16"\]' "$I/prod/terraform.tfvars"
}
inyectar_54() {
  sed -i -E 's/^(ttl_dns[[:space:]]*=[[:space:]]*)60$/\16e1/' "$A/prod/terraform.tfvars"
  grep -qE '^ttl_dns[[:space:]]*=[[:space:]]*6e1$' "$A/prod/terraform.tfvars"
}
# 55 a 59: módulos y controles
inyectar_55() {
  esp '(.invariantes.entradas[] | select(.id == "modulos-aplicacion") | .modulos.publicacion) = "../modulos/publicacion-v2"' \
      '.invariantes.entradas[] | select(.id == "modulos-aplicacion") | .modulos.publicacion == "../modulos/publicacion-v2"'
}
inyectar_56() { for e in dev prod; do printf '\nmodule "inyectado" {\n  source = "../modulos/controladores"\n}\n' >> "$A/$e/main.tf"; done; }
inyectar_57() {
  sed -i -E 's/(workload_identity_enabled[[:space:]]*=[[:space:]]*)true/\1false/' "$I/modulos/cluster/main.tf"
  grep -qE 'workload_identity_enabled[[:space:]]*=[[:space:]]*false' "$I/modulos/cluster/main.tf"
}
inyectar_58() {
  awk '{ print } /^resource "azurerm_kubernetes_cluster" "cluster" \{/ { print "  linux_profile {"; print "    admin_username = \"azureuser\""; print "  }" }' \
    "$I/modulos/cluster/main.tf" > "$I/modulos/cluster/main.tmp" && mv "$I/modulos/cluster/main.tmp" "$I/modulos/cluster/main.tf"
  grep -q '^  linux_profile {$' "$I/modulos/cluster/main.tf"
}
inyectar_59() { mv "$I/modulos/identidad/main.tf" "$I/modulos/identidad/credencial.tf"; }
# 60 a 67: registros
inyectar_60() { printf '\n%s\n' 'module.red.azurerm_subnet.inyectada: Creation complete after 5s [id=inyectado]' >> "$RP/prod-infraestructura-apply.log"; }
inyectar_61() {
  sed -i '/^module\.red\.azurerm_virtual_network\.entorno: Creation complete/d' "$RD/dev-infraestructura-apply.log"
  ! grep -q '^module\.red\.azurerm_virtual_network\.entorno: Creation complete' "$RD/dev-infraestructura-apply.log"
}
inyectar_62() {
  esp '(.invariantes.entradas[] | select(.id == "recursos-aplicacion") | .segun.valores) |= {catalogo: .respaldo, respaldo: .catalogo}' \
      '.invariantes.entradas[] | select(.id == "recursos-aplicacion") | (.segun.valores.respaldo | length) == 2'
}
inyectar_63() { esp '.fuera_de_alcance.entradas |= map(select(.id != "generado-hash-configmap"))' 'all(.fuera_de_alcance.entradas[]; .id != "generado-hash-configmap")'; }
inyectar_64() {
  printf '\nazure\tproduccion\t%s\tMicrosoft.Network/publicIPAddresses\tpip-inyectada\trg-tfm-unir-prod\n' "$reg_prod" >> "$RP/inventario-5.tsv"
}
inyectar_65() {
  awk -F'\t' -v OFS='\t' '$2 == "produccion" && $4 == "Microsoft.Network/virtualNetworks" { $2 = "desarrollo" } { print }' \
    "$RP/inventario-5.tsv" > "$RP/inventario.tmp" && mv "$RP/inventario.tmp" "$RP/inventario-5.tsv"
  awk -F'\t' '$2 == "desarrollo" && $4 == "Microsoft.Network/virtualNetworks" { f = 1 } END { exit !f }' "$RP/inventario-5.tsv"
}
inyectar_66() { esp '.fuera_de_alcance.entradas |= map(select(.id != "generado-sufijo-postgresql"))' 'all(.fuera_de_alcance.entradas[]; .id != "generado-sufijo-postgresql")'; }
inyectar_67() {
  esp '(.invariantes.entradas[] | select(.id == "inventario-infraestructura") | .recursos[] | select(.tipo == "Microsoft.ContainerService/managedClusters") | .nombre) = "aks-tfm-unir-{entornos}"' \
      'any(.invariantes.entradas[] | select(.id == "inventario-infraestructura") | .recursos[]; .nombre == "aks-tfm-unir-{entornos}")'
}
# 68 a 74: avisos
inyectar_68() { rm "$M/serie.tsv"; }
inyectar_69() { sed -i '1s/\tresultado\t/\testado\t/' "$M/serie.tsv" && [[ "$(head -n 1 "$M/serie.tsv")" == *$'\testado\t'* ]]; }
inyectar_70() {
  awk -F'\t' -v OFS='\t' 'NR == 1 { for (i = 1; i <= NF; i++) c[$i] = i }
       NR > 1 && $c["tipo"] == "ciclo" && $c["entorno"] == "dev" { $c["resultado"] = "fallida" } { print }' \
    "$M/serie.tsv" > "$M/serie.tmp" && mv "$M/serie.tmp" "$M/serie.tsv"
  [ -z "$(awk -F'\t' 'NR == 1 { for (i = 1; i <= NF; i++) c[$i] = i; next }
       $c["tipo"] == "ciclo" && $c["entorno"] == "dev" && $c["resultado"] == "correcta"' "$M/serie.tsv")" ]
}
inyectar_71() { rm -rf "$RD"; }
inyectar_72() { rm "$RP/inventario-5.tsv"; }
inyectar_73() { rm -rf .git; }
inyectar_74() { echo '# comentario' >> k8s/base/backend.yaml; }
# 75 y 76: combinaciones
inyectar_75() { inyectar_44 && inyectar_60; }
inyectar_76() { inyectar_68 && inyectar_57; }
# 77 a 80: controles negativos
inyectar_77() { :; }
inyectar_78() {
  sed -i 's/"10\.20\./"10.30./g' "$I/prod/terraform.tfvars"
  grep -q '"10\.30\.0\.0/16"' "$I/prod/terraform.tfvars" && ! grep -q '"10\.20\.' "$I/prod/terraform.tfvars"
}
inyectar_79() {
  printf '\ntag_imagenes = "5155b29"\n' >> "$A/dev/terraform.tfvars"
  printf '\ntag_imagenes = "bc6a724"\n' >> "$A/prod/terraform.tfvars"
}
inyectar_80() {
  local ultima; ultima=$(jq -r '.invariantes.entradas[-1].id' "$E")
  esp '.configuraciones |= reverse | .invariantes.entradas |= reverse
       | .parametros_permitidos.entradas |= reverse | .fuera_de_alcance.entradas |= reverse' \
      ".invariantes.entradas[0].id == \"$ultima\""
}
# 81: aviso por un archivo que git aún no conoce
inyectar_81() { echo '# inyectado' > "$I/modulos/red/inyectado.tf"; }
# 82 a 85: Azure devuelve tipos, nombres y grupos con la caja que tenga cada llamada.
# inventario_caja <registro> <etiqueta> <condición awk> <acción awk> <filas que cambian>
inventario_caja() {
  local f=$1/inventario-5.tsv cambiadas
  cp "$f" "$f.antes"
  awk -F'\t' -v OFS='\t' -v t="$2" "\$2 == t && ($3) { $4 } 1" "$f.antes" > "$f" || return 1
  cambiadas=$(diff "$f.antes" "$f" | grep -c '^>')
  rm "$f.antes"
  [ "$cambiadas" -eq "$5" ]
}
inyectar_82() { inventario_caja "$RD" desarrollo '$5 ~ /^aks-agentpool-/ || $4 == "Microsoft.Network/loadBalancers"' 'sub(/^MC_/, "mc_", $6)' 2; }
inyectar_83() { inventario_caja "$RP" produccion '1' '$4 = tolower($4)' 13; }
inyectar_84() { inventario_caja "$RP" produccion '$4 ~ /virtualMachineScaleSets|networkSecurityGroups|flexibleServers|publicIPAddresses/ && $5 != "nsg-snet-postgres"' '$5 = toupper($5)' 4; }
inyectar_85() { inventario_caja "$RP" produccion '$5 ~ /^aks-agentpool-/' '$6 = "mc_rg-tfm-unir-dev_aks-tfm-unir-dev_eastus2"' 1; }

# ---------- Registro ----------
archivo="${SALIDA}.tsv"
# Un registro existente puede ser una evidencia: no se sobrescribe
[ ! -e "$archivo" ] || { echo "Ya existe $archivo: elegir otro SALIDA" >&2; exit 2; }
mkdir -p "$(dirname "$archivo")"
n_casos=${#CASOS[@]}
n_negativos=$(printf '%s\n' "${CASOS[@]}" | awk -F'|' '$2 == "Control negativo"' | wc -l)
n_avisos=$(printf '%s\n' "${CASOS[@]}" | awk -F'|' '$2 == "Aviso"' | wc -l)
n_fallos=$((n_casos - n_negativos - n_avisos))
cambios=$(git -C "$RAIZ" status --porcelain --untracked-files=all -- "${COPIADO[@]}" | wc -l)
{
  printf '# script\t%s\n' "$SCRIPT"
  printf '# blob\t%s\n' "$(git -C "$RAIZ" hash-object "$SCRIPT" | cut -c1-12)"
  printf '# ultimo commit del script\t%s\n' "$(git -C "$RAIZ" log -1 --format='%h %ad' --date=short -- "$SCRIPT")"
  printf '# blob de la especificacion\t%s\n' "$(git -C "$RAIZ" hash-object "$E" | cut -c1-12)"
  printf '# blob del arnes\t%s\n' "$(git -C "$RAIZ" hash-object "$ARNES" | cut -c1-12)"
  printf '# commit del repositorio\t%s\n' "$(git -C "$RAIZ" rev-parse --short=7 HEAD)"
  printf '# cambios locales en lo copiado\t%s\n' "$cambios"
  printf '# registros\tdev %s, prod %s\n' "$reg_dev" "$reg_prod"
  printf '# fecha\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '# casos\t%s\n' "$n_casos"
  printf '# fallos inyectados\t%s\n' "$n_fallos"
  printf '# avisos\t%s\n' "$n_avisos"
  printf '# controles negativos\t%s\n' "$n_negativos"
  printf 'caso\tcomprobacion\tdescripcion\tesperado\tfallos_esperados\taviso_esperado\tok_esperadas\tobtenido\tfallos_informados\tavisos\tresultado\n'
} > "$archivo"

# ---------- Ejecución ----------
aciertos=0
for fila in "${CASOS[@]}"; do
  IFS='|' read -r n comprobacion esperado esperadas cambia descripcion aviso correctas <<<"$fila"
  rm -rf "$T/caso"; cp -a "$T/base" "$T/caso"
  RUTA=$PATH
  (cd "$T/caso" && "inyectar_$n") || { echo "Caso $n: no se pudo inyectar el fallo" >&2; exit 2; }
  [ "$n" = 22 ] && inyectar_22
  # Una inyección que no cambia nada no prueba nada
  if [ "$cambia" = s ] && diff -rq "$T/base" "$T/caso" >/dev/null 2>&1; then
    echo "Caso $n: la inyección no cambió ningún archivo" >&2; exit 2
  fi
  # git del script: el de la copia, sin la configuración del usuario y sin subir por encima de ella
  (cd "$T/caso" && GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_CEILING_DIRECTORIES="$T" \
     PATH="$RUTA" "$BASH" "$SCRIPT") > "$T/informe" 2>&1
  obtenido=$?
  informados=$(grep -oE '^FALLO \[[0-9]+\]' "$T/informe" | grep -oE '[0-9]+' | sort -un | paste -sd, -)
  avisos=$(grep -c '^AVISO ' "$T/informe")
  bien=1
  [ "$obtenido" = "$esperado" ] || bien=0
  for c in ${esperadas//,/ }; do
    grep -q "^FALLO \[$c\]" "$T/informe" || bien=0
  done
  if [ "$esperado" = 0 ] && [ -n "$informados" ]; then bien=0; fi
  case "$aviso" in
    '') ;;
    '!') [ "$avisos" -eq 0 ] || bien=0 ;;
    *) grep -qE -e "^AVISO .*$aviso" "$T/informe" || bien=0 ;;
  esac
  for c in ${correctas//,/ }; do
    grep -qE "^OK +\[$c\]" "$T/informe" || bien=0
  done
  if [ "$bien" = 1 ]; then resultado=OK; aciertos=$((aciertos + 1)); else resultado=FALLO; fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$n" "$comprobacion" "$descripcion" "$esperado" "${esperadas:--}" \
    "${aviso:--}" "${correctas:--}" "$obtenido" "${informados:--}" "$avisos" "$resultado" >> "$archivo"
  printf '%-5s [%2s] %s (esperado %s, obtenido %s, fallos informados: %s, avisos: %s)\n' \
    "$resultado" "$n" "$descripcion" "$esperado" "$obtenido" "${informados:-ninguno}" "$avisos"
  if [ "$resultado" = FALLO ]; then sed 's/^/        /' "$T/informe" >&2; fi
done

echo
echo "Registro en $archivo"
echo "RESULTADO: casos con lo esperado: $aciertos de $n_casos (fallos inyectados: $n_fallos, avisos: $n_avisos, controles negativos: $n_negativos)."
[ "$aciertos" -eq "$n_casos" ]
