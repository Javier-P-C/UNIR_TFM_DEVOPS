#!/usr/bin/env bash
# Comprueba que lo que participa en el ciclo medido es idéntico a lo de la última etiqueta de
# congelación, ciclo-automatizado-<n> (apartado 8 de terraform/docs/runbook-workflows.md).
#
# Lo ejecutan como primer paso los workflows de la serie automatizada (infraestructura.yml al crear
# y al destruir, y despliegues.yml), para que ninguna ejecución salga con el instrumento cambiado.
# - Sin ninguna etiqueta ciclo-automatizado-<n>: ejecución de ajuste. No bloquea.
# - Con etiqueta: compara las rutas del instrumento entre la etiqueta de número más alto y el
#   commit que se ejecuta. backend/ y frontend/ no se comparan: sus commits son lo que se mide.
#
# Uso: scripts/comprobar-congelacion.sh [commit]   (por defecto HEAD)
# Requiere la historia y las etiquetas del repositorio (en GitHub Actions, checkout con fetch-depth: 0).
# Código de salida: 0 si no hay etiqueta o no hay diferencias; 1 si hay diferencias; 2 si el commit
# o la etiqueta no se pueden leer.

set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2
commit="${1:-HEAD}"

# Instrumento del ciclo medido: los workflows que intervienen, los scripts que ejecutan y los
# artefactos que despliegan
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
)

etiqueta=$(git tag -l 'ciclo-automatizado-*' | grep -E '^ciclo-automatizado-[0-9]+$' | sort -t- -k3,3n | tail -n 1)
if [ -z "$etiqueta" ]; then
  echo "Sin etiqueta ciclo-automatizado-<n>: ejecución de ajuste, no cuenta para los indicadores."
  exit 0
fi

if ! git rev-parse -q --verify "$commit^{commit}" >/dev/null; then
  echo "No se puede leer el commit $commit" >&2
  exit 2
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
echo "Si el cambio es legítimo, la serie vuelve a empezar: crear ciclo-automatizado-$siguiente y anotar el motivo del descarte de $etiqueta (apartado 8 de terraform/docs/runbook-workflows.md)."
exit 1
