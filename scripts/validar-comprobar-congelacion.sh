#!/usr/bin/env bash
# Valida scripts/comprobar-congelacion.sh inyectando cambios controlados en repositorios git temporales.
#
# Cada caso parte de un repositorio de un solo commit con un archivo en cada ruta del instrumento de
# las dos series (ciclo-automatizado y recuperacion), otros fuera de ellas y una copia del script.
# La preparación del caso crea etiquetas y commits, o deja el repositorio en un estado que el script
# no puede comprobar (sin .git, o un clon superficial sin etiquetas como el checkout por defecto de
# GitHub Actions), y ejecuta la copia del script. Un caso acierta si el código de salida es el
# esperado, la salida tiene la línea esperada y, si el caso la tiene, pasa su comprobación propia.
#
# Requisitos: bash, git y las herramientas básicas de texto. Sin red ni credenciales.
# Variable opcional: SALIDA, prefijo del registro. Por defecto /tmp/validacion-comprobar-congelacion-<fecha>,
# fuera del repositorio: una evidencia se registra solo poniendo SALIDA a mano.
# Código de salida: 0 si todos los casos dan lo esperado, 1 si alguno no, 2 si falta una herramienta,
# no se pudo preparar un caso o el registro ya existe.

set -uo pipefail

RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARNES="scripts/$(basename "${BASH_SOURCE[0]}")"
SCRIPT=scripts/comprobar-congelacion.sh
SALIDA="${SALIDA:-/tmp/validacion-comprobar-congelacion-$(date +%Y%m%d-%H%M%S)}"

for herramienta in git mktemp awk sed grep; do
  command -v "$herramienta" >/dev/null 2>&1 || { echo "Falta la herramienta: $herramienta" >&2; exit 2; }
done
[ -f "$RAIZ/$SCRIPT" ] || { echo "No se encontró $SCRIPT" >&2; exit 2; }

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# git sin la configuración del usuario (firma, ganchos, finales de línea)
g() { GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -c user.name=arnes -c user.email=arnes@localhost \
        -c init.defaultBranch=principal -c core.filemode=true -c commit.gpgSign=false -c tag.gpgSign=false "$@"; }

# ---------- Repositorio de referencia ----------
ARCHIVOS=(
  # Rutas del ciclo
  .github/workflows/infraestructura.yml .github/workflows/despliegues.yml
  scripts/comprobar-entornos.sh scripts/verificar-equivalencia.sh
  terraform/entorno/azure/infraestructura/main.tf docker/backend/Dockerfile
  # Rutas de las dos series
  scripts/inventario-recursos.sh scripts/verificar-funcional.sh k8s/base/backend.yaml db/seed_data.sql
  # Rutas de la recuperación
  .github/workflows/recuperacion.yml .github/workflows/replicar-imagenes.yml
  terraform/recuperacion/aws/main.tf terraform/docs/runbook-recuperacion-manual.md scripts/recuperacion/sondeo.sh
  # Fuera de las rutas
  README.md backend/app.py frontend/index.ts terraform/docs/runbook-recuperacion.md
)
mkdir -p "$T/base"
for f in "${ARCHIVOS[@]}"; do mkdir -p "$T/base/$(dirname "$f")"; echo "$f" > "$T/base/$f"; done
mkdir -p "$T/base/scripts"
cp "$RAIZ/$SCRIPT" "$T/base/$SCRIPT"
if ! { g -C "$T/base" init -q && g -C "$T/base" add -A && g -C "$T/base" commit -qm referencia; }; then
  echo "No se pudo preparar el repositorio de referencia" >&2; exit 2
fi
BASE=$(g -C "$T/base" rev-parse HEAD)

# ---------- Casos ----------
# caso|clase|código esperado|línea esperada en la salida (expresión regular extendida)|descripción
CASOS=(
  "1|Ajuste|0|^Sin etiqueta ciclo-automatizado-<n>: ejecución de ajuste|Sin ninguna etiqueta, con la serie por defecto"
  "2|Ajuste|0|^Sin etiqueta recuperacion-<n>: ejecución de ajuste|--serie recuperacion con ciclo-automatizado-1 y un cambio en k8s posterior: la etiqueta de la otra serie no cuenta"
  "3|Ajuste|0|^Sin etiqueta ciclo-automatizado-<n>: ejecución de ajuste|Etiquetas fuera del patrón (ciclo-automatizado-x, ciclo-automatizado-2-bis, recuperacion-manual) y un cambio posterior: se ignoran"
  "4|Control negativo|0|^RESULTADO: el instrumento es idéntico al de ciclo-automatizado-1\.$|ciclo-automatizado-1 en el commit que se ejecuta"
  "5|Control negativo|0|^RESULTADO: el instrumento es idéntico al de ciclo-automatizado-1\.$|--serie ciclo-automatizado escrita: igual que la serie por defecto"
  "6|Control negativo|0|^RESULTADO: el instrumento es idéntico al de ciclo-automatizado-1\.$|Cambios fuera de todas las rutas (README.md, backend/, frontend/)"
  "7|Control negativo|0|^RESULTADO: el instrumento es idéntico al de ciclo-automatizado-1\.$|Serie del ciclo con cambios solo en rutas de la recuperación"
  "8|Control negativo|0|^RESULTADO: el instrumento es idéntico al de recuperacion-1\.$|Serie de recuperación con cambios solo en rutas del ciclo (infraestructura.yml, terraform/entorno, verificar-equivalencia.sh)"
  "9|Control negativo|0|^RESULTADO: el instrumento es idéntico al de recuperacion-1\.$|Serie de recuperación con un cambio en runbook-recuperacion.md, que queda fuera a propósito"
  "10|Diferencia|1|crear ciclo-automatizado-2 |Ciclo: despliegues.yml cambiado; lista el archivo y sugiere ciclo-automatizado-2"
  "11|Diferencia|1|terraform/entorno/azure/aplicacion/nuevo\.tf|Ciclo: un archivo nuevo en terraform/entorno"
  "12|Diferencia|1|docker/backend/Dockerfile|Ciclo: un archivo borrado de docker/"
  "13|Diferencia|1|scripts/comprobar-entornos\.sh +. +0$|Ciclo: solo cambia el modo de un script de las rutas"
  "14|Diferencia|1|crear recuperacion-2 |Recuperación: un archivo cambiado en terraform/recuperacion; sugiere recuperacion-2"
  "15|Diferencia|1|terraform/docs/runbook-recuperacion-manual\.md|Recuperación: el runbook manual cambiado"
  "16|Diferencia|1|scripts/recuperacion/desastre\.sh|Recuperación: un script nuevo en scripts/recuperacion"
  "17|Diferencia|1|k8s/base/backend\.yaml|Ruta de las dos series (k8s), con la serie del ciclo"
  "18|Diferencia|1|k8s/base/backend\.yaml|Ruta de las dos series (k8s), con la serie de recuperación"
  "19|Diferencia|1|scripts/verificar-funcional\.sh|verificar-funcional.sh cambiado, con la serie de recuperación"
  "20|Diferencia|1|scripts/comprobar-congelacion\.sh|El propio comprobar-congelacion.sh cambiado, con la serie del ciclo"
  "21|Referencia|0|^Serie: recuperacion-10 |recuperacion-2 antigua y recuperacion-10 en el commit: compara con la de número más alto en orden numérico, no alfabético"
  "22|Referencia|0|^RESULTADO: el instrumento es idéntico al de ciclo-automatizado-1\.$|Etiqueta ligera en lugar de anotada"
  "23|Referencia|0|^RESULTADO: el instrumento es idéntico al de ciclo-automatizado-1\.$|Commit explícito anterior a un cambio en despliegues.yml, aunque HEAD sea distinto"
  "24|Entrada|2|^Serie desconocida: otra|--serie con un nombre desconocido"
  "25|Entrada|2|--serie necesita un valor|--serie sin valor"
  "26|Entrada|2|^No se puede leer el commit no-existe|Un commit que no existe, con etiqueta"
  "27|Sin acceso|2|^No es un repositorio git|Fuera de un repositorio git: antes salía 0, como ajuste"
  "28|Sin acceso|2|^Clon superficial sin etiquetas ciclo-automatizado-<n>|Clon superficial sin etiquetas, como el checkout por defecto de GitHub Actions: antes salía 0, como ajuste"
  "29|Entrada|2|^No se puede leer el commit no-existe|Un commit que no existe, sin etiquetas: el commit se valida antes de buscar la etiqueta; antes salía 0, como ajuste"
)

# Utilidades de las preparaciones, sobre el repositorio del caso ($C)
etiqueta() { g -C "$C" tag -a "$1" -m "$1" "${2:-HEAD}"; }
confirmar() { g -C "$C" add -A && g -C "$C" commit -qm "$1"; }
cambiar() { local f; for f in "$@"; do echo cambio >> "$C/$f"; done; confirmar cambio; }
nuevo() { mkdir -p "$C/$(dirname "$1")" && echo nuevo > "$C/$1" && confirmar nuevo; }
borrar() { g -C "$C" rm -q "$1" && g -C "$C" commit -qm borrado; }

preparar_1()  { :; }
preparar_2()  { etiqueta ciclo-automatizado-1 && cambiar k8s/base/backend.yaml && ARGUMENTOS=(--serie recuperacion); }
preparar_3()  { etiqueta ciclo-automatizado-x && etiqueta ciclo-automatizado-2-bis && etiqueta recuperacion-manual \
                  && cambiar .github/workflows/despliegues.yml; }
preparar_4()  { etiqueta ciclo-automatizado-1; }
preparar_5()  { etiqueta ciclo-automatizado-1 && ARGUMENTOS=(--serie ciclo-automatizado); }
preparar_6()  { etiqueta ciclo-automatizado-1 && cambiar README.md backend/app.py frontend/index.ts; }
preparar_7()  { etiqueta ciclo-automatizado-1 && cambiar terraform/recuperacion/aws/main.tf scripts/recuperacion/sondeo.sh \
                  terraform/docs/runbook-recuperacion-manual.md .github/workflows/recuperacion.yml .github/workflows/replicar-imagenes.yml; }
preparar_8()  { etiqueta recuperacion-1 && cambiar .github/workflows/infraestructura.yml terraform/entorno/azure/infraestructura/main.tf \
                  scripts/verificar-equivalencia.sh && ARGUMENTOS=(--serie recuperacion); }
preparar_9()  { etiqueta recuperacion-1 && cambiar terraform/docs/runbook-recuperacion.md && ARGUMENTOS=(--serie recuperacion); }
preparar_10() { etiqueta ciclo-automatizado-1 && cambiar .github/workflows/despliegues.yml; }
preparar_11() { etiqueta ciclo-automatizado-1 && nuevo terraform/entorno/azure/aplicacion/nuevo.tf; }
preparar_12() { etiqueta ciclo-automatizado-1 && borrar docker/backend/Dockerfile; }
preparar_13() { etiqueta ciclo-automatizado-1 && chmod +x "$C/scripts/comprobar-entornos.sh" && confirmar modo; }
preparar_14() { etiqueta recuperacion-1 && cambiar terraform/recuperacion/aws/main.tf && ARGUMENTOS=(--serie recuperacion); }
preparar_15() { etiqueta recuperacion-1 && cambiar terraform/docs/runbook-recuperacion-manual.md && ARGUMENTOS=(--serie recuperacion); }
preparar_16() { etiqueta recuperacion-1 && nuevo scripts/recuperacion/desastre.sh && ARGUMENTOS=(--serie recuperacion); }
preparar_17() { etiqueta ciclo-automatizado-1 && cambiar k8s/base/backend.yaml; }
preparar_18() { etiqueta recuperacion-1 && cambiar k8s/base/backend.yaml && ARGUMENTOS=(--serie recuperacion); }
preparar_19() { etiqueta recuperacion-1 && cambiar scripts/verificar-funcional.sh && ARGUMENTOS=(--serie recuperacion); }
preparar_20() { etiqueta ciclo-automatizado-1 && echo '# cambio' >> "$C/$SCRIPT" && confirmar cambio; }
preparar_21() { etiqueta recuperacion-2 && cambiar terraform/recuperacion/aws/main.tf && etiqueta recuperacion-10 \
                  && ARGUMENTOS=(--serie recuperacion); }
preparar_22() { g -C "$C" tag ciclo-automatizado-1; }
preparar_23() { etiqueta ciclo-automatizado-1 && cambiar .github/workflows/despliegues.yml && ARGUMENTOS=("$BASE"); }
preparar_24() { ARGUMENTOS=(--serie otra); }
preparar_25() { ARGUMENTOS=(--serie); }
preparar_26() { etiqueta ciclo-automatizado-1 && ARGUMENTOS=(no-existe); }
preparar_27() { etiqueta ciclo-automatizado-1 && rm -rf "$C/.git"; }
preparar_29() { ARGUMENTOS=(no-existe); }
# Como actions/checkout con la profundidad por defecto: fetch --no-tags --depth=1 del commit
preparar_28() {
  local d=$T/clon-28
  etiqueta ciclo-automatizado-1 && g clone -q --bare "$C" "$T/remoto-28.git" && g init -q "$d" \
    && g -C "$d" remote add origin "file://$T/remoto-28.git" \
    && g -C "$d" fetch -q --no-tags --depth=1 origin "+$(g -C "$C" rev-parse HEAD):refs/remotes/origin/principal" \
    && g -C "$d" checkout -q origin/principal && [ "$(g -C "$d" rev-parse --is-shallow-repository)" = true ] \
    && [ -z "$(g -C "$d" tag -l)" ] && DIRECTORIO=$d
}

# Comprobaciones propias de algunos casos, además de la línea esperada
extra_10() { grep -qE '\.github/workflows/despliegues\.yml +\|' "$T/informe"; }
extra_14() { grep -qE 'terraform/recuperacion/aws/main\.tf +\|' "$T/informe"; }
extra_23() { grep -q "^Commit que se ejecuta: ${BASE:0:7}" "$T/informe"; }

# ---------- Registro ----------
archivo="${SALIDA}.tsv"
# Un registro existente puede ser una evidencia: no se sobrescribe
[ ! -e "$archivo" ] || { echo "Ya existe $archivo: elegir otro SALIDA" >&2; exit 2; }
mkdir -p "$(dirname "$archivo")"
contar() { printf '%s\n' "${CASOS[@]}" | awk -F'|' -v c="$1" '$2 == c' | wc -l; }
ultimo=$(git -C "$RAIZ" log -1 --format='%h %ad' --date=short -- "$SCRIPT")
{
  printf '# script\t%s\n' "$SCRIPT"
  printf '# blob\t%s\n' "$(git -C "$RAIZ" hash-object "$RAIZ/$SCRIPT" | cut -c1-12)"
  printf '# ultimo commit del script\t%s\n' "${ultimo:-ninguno}"
  printf '# blob del arnes\t%s\n' "$(git -C "$RAIZ" hash-object "$RAIZ/$ARNES" | cut -c1-12)"
  printf '# commit del repositorio\t%s\n' "$(git -C "$RAIZ" rev-parse --short=7 HEAD)"
  printf '# cambios locales en lo verificado\t%s\n' "$(git -C "$RAIZ" status --porcelain --untracked-files=all -- "$SCRIPT" "$ARNES" | wc -l)"
  printf '# herramientas\tbash %s, git %s\n' "${BASH_VERSION%%(*}" "$(git --version | awk '{ print $3 }')"
  printf '# fecha\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '# casos\t%s\n' "${#CASOS[@]}"
  for clase in Ajuste "Control negativo" Diferencia Referencia Entrada "Sin acceso"; do
    printf '# %s\t%s\n' "$(tr '[:upper:]' '[:lower:]' <<<"$clase")" "$(contar "$clase")"
  done
  printf 'caso\tclase\tdescripcion\tesperado\tobtenido\tresultado\n'
} > "$archivo"

# ---------- Ejecución ----------
aciertos=0
C=$T/caso
for fila in "${CASOS[@]}"; do
  IFS='|' read -r n clase esperado linea descripcion <<<"$fila"
  rm -rf "$C" "$T/clon-28" "$T/remoto-28.git"
  cp -a "$T/base" "$C"
  ARGUMENTOS=()
  DIRECTORIO=$C
  "preparar_$n" >/dev/null 2>&1 || { echo "Caso $n: la preparación falló" >&2; exit 2; }
  # El script, sin la configuración git del usuario y sin subir por encima del directorio temporal
  (cd "$DIRECTORIO" && GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_CEILING_DIRECTORIES="$T" \
     bash "$SCRIPT" "${ARGUMENTOS[@]}") > "$T/informe" 2>&1
  obtenido=$?
  bien=1
  [ "$obtenido" = "$esperado" ] || bien=0
  grep -qE -- "$linea" "$T/informe" || bien=0
  if declare -F "extra_$n" >/dev/null && ! "extra_$n"; then bien=0; fi
  if [ "$bien" = 1 ]; then resultado=OK; aciertos=$((aciertos + 1)); else resultado=FALLO; fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$n" "$clase" "$descripcion" "$esperado" "$obtenido" "$resultado" >> "$archivo"
  printf '%-5s [%2s] %s (esperado %s, obtenido %s)\n' "$resultado" "$n" "$descripcion" "$esperado" "$obtenido"
  if [ "$resultado" = FALLO ]; then sed 's/^/        /' "$T/informe" >&2; fi
done

echo
echo "Registro en $archivo"
echo "RESULTADO: casos con lo esperado: $aciertos de ${#CASOS[@]} (ajuste: $(contar Ajuste), controles negativos: $(contar "Control negativo"), diferencias: $(contar Diferencia), referencia: $(contar Referencia), entrada no válida: $(contar Entrada), sin acceso al repositorio: $(contar "Sin acceso"))."
[ "$aciertos" -eq "${#CASOS[@]}" ]
