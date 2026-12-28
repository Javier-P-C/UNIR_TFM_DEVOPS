#!/usr/bin/env bash
# Comprueba que lo que participa en una serie medida es idéntico a lo de la última etiqueta de
# congelación de esa serie (apartado 8 de terraform/docs/runbook-workflows.md). Dos series:
#   ciclo-automatizado  el ciclo de entorno de Azure. Lo ejecutan como primer paso los workflows de
#                       la serie automatizada (infraestructura.yml al crear y al destruir, y
#                       despliegues.yml), para que ninguna ejecución salga con el instrumento cambiado;
#   recuperacion        la recuperación en AWS, manual (su runbook) y automatizada (su workflow).
# - Sin ninguna etiqueta <serie>-<n>: ejecución de ajuste. No bloquea.
# - Con etiqueta: compara las rutas del instrumento de la serie entre su etiqueta de número más alto
#   y el commit que se ejecuta. backend/ y frontend/ no se comparan: sus commits son lo que se mide.
# Si no hay un repositorio git que leer, o es un clon superficial sin etiquetas (el checkout por
# defecto de GitHub Actions), no se puede saber si hay congelación: termina con 2, no como ajuste.
#
# Uso: scripts/comprobar-congelacion.sh [--serie ciclo-automatizado|recuperacion] [commit]
#   Por defecto, la serie ciclo-automatizado y HEAD.
# Requiere la historia y las etiquetas del repositorio (en GitHub Actions, checkout con fetch-depth: 0).
# Límite: un clon completo sin las etiquetas (git clone --no-tags) no se distingue de un repositorio
# sin congelación, y pasa como ajuste.
# Código de salida: 0 si no hay etiqueta o no hay diferencias; 1 si hay diferencias; 2 si la serie o
# el commit no son válidos, la etiqueta no se puede leer o no se puede saber si hay congelación.

set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2
serie=ciclo-automatizado
commit=HEAD
while [ "$#" -gt 0 ]; do
  case "$1" in
    --serie)
      [ "$#" -ge 2 ] || { echo "--serie necesita un valor: ciclo-automatizado o recuperacion" >&2; exit 2; }
      serie=$2; shift 2 ;;
    -*) echo "Opción desconocida: $1" >&2; exit 2 ;;
    *) commit=$1; shift ;;
  esac
done

# Instrumento de cada serie: los workflows que intervienen, los scripts que ejecutan y los
# artefactos que despliegan. La recuperación va por carpetas, para que sus scripts y su
# configuración nuevos entren sin cambiar este archivo. Su serie manual mide su runbook, y la
# automatizada, el workflow: runbook-recuperacion.md queda fuera, como runbook-capa-entorno.md
case "$serie" in
  ciclo-automatizado)
    RUTAS=(
      .github/workflows/infraestructura.yml
      .github/workflows/despliegues.yml
      scripts/comprobar-congelacion.sh
      scripts/comprobar-entornos.sh
      scripts/inventario-recursos.sh
      scripts/verificar-funcional.sh
      scripts/verificar-equivalencia.sh
      terraform/entorno
      k8s
      docker
      db
    ) ;;
  recuperacion)
    RUTAS=(
      .github/workflows/recuperacion.yml
      .github/workflows/replicar-imagenes.yml
      terraform/recuperacion
      terraform/docs/runbook-recuperacion-manual.md
      scripts/recuperacion
      scripts/comprobar-congelacion.sh
      scripts/inventario-recursos.sh
      scripts/verificar-funcional.sh
      k8s
      docker
      db
    ) ;;
  *) echo "Serie desconocida: $serie (ciclo-automatizado o recuperacion)" >&2; exit 2 ;;
esac

# Sin un repositorio, o sin el commit que se ejecuta, no se sabe si hay congelación: no pasa como ajuste
if ! git rev-parse --git-dir >/dev/null 2>&1; then
  echo "No es un repositorio git: no se puede comprobar la congelación" >&2
  exit 2
fi
if ! git rev-parse -q --verify "$commit^{commit}" >/dev/null; then
  echo "No se puede leer el commit $commit" >&2
  exit 2
fi
if ! etiquetas=$(git tag -l "$serie-*" 2>&1); then
  echo "No se pudieron leer las etiquetas: $etiquetas" >&2
  exit 2
fi
# La de número más alto, en orden numérico
etiqueta=$(grep -E "^$serie-[0-9]+$" <<<"$etiquetas" | awk -F- '{ print $NF "\t" $0 }' | sort -n | tail -n 1 | cut -f2)
if [ -z "$etiqueta" ]; then
  # Un clon superficial no trae las etiquetas (checkout por defecto de GitHub Actions): que no
  # haya ninguna no significa que no exista la congelación
  if [ "$(git rev-parse --is-shallow-repository)" = true ]; then
    echo "Clon superficial sin etiquetas $serie-<n>: no se puede saber si hay congelación. El checkout necesita fetch-depth: 0" >&2
    exit 2
  fi
  echo "Sin etiqueta $serie-<n>: ejecución de ajuste, no cuenta para los indicadores."
  exit 0
fi

if ! base=$(git rev-parse -q --verify "$etiqueta^{commit}"); then
  echo "No se puede leer la etiqueta $etiqueta" >&2
  exit 2
fi

echo "Serie: $etiqueta (commit $(git rev-parse --short "$base"))"
echo "Commit que se ejecuta: $(git rev-parse --short "$commit")"
if git diff --quiet "$base" "$commit" -- "${RUTAS[@]}"; then
  echo "RESULTADO: el instrumento es idéntico al de $etiqueta."
  exit 0
fi

echo "RESULTADO: el instrumento difiere de $etiqueta:"
git diff --stat "$base" "$commit" -- "${RUTAS[@]}" | sed 's/^/  /'
siguiente=$(( ${etiqueta##*-} + 1 ))
echo "Si el cambio es legítimo, la serie vuelve a empezar: crear $serie-$siguiente y anotar el motivo del descarte de $etiqueta (tabla «Etiquetas del instrumento» de mediciones/README.md)."
exit 1
