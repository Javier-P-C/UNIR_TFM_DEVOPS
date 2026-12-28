#!/usr/bin/env bash
# Renderiza la aplicación de la recuperación en AWS: el overlay común k8s/overlays/entorno con la
# capa de AWS de esta carpeta (kustomization.yaml) encima. Trabaja sobre una copia temporal de k8s/,
# así que los archivos del repositorio no cambian. Mismo mecanismo que
# terraform/entorno/azure/aplicacion/modulos/aplicacion/renderizar-overlay.sh.
#
# Lo usan igual la configuración de Terraform (fuente de datos external) y el runbook manual: lee un
# objeto JSON de la entrada estándar y escribe otro en la salida estándar.
#   Entrada: ruta_k8s, ruta_capa (esta carpeta) y marcadores (objeto JSON {"<marcador>": "valor"}
#            como texto), con los marcadores del overlay común y los de la capa.
#   Salida:  manifiestos (la capa renderizada) y certificado (certificado.yaml del overlay común con
#            los marcadores sustituidos).
# Requiere bash, jq y kubectl en quien ejecuta.
set -euo pipefail

entrada=$(cat)
ruta_k8s=$(jq -r .ruta_k8s <<<"$entrada")
ruta_capa=$(jq -r .ruta_capa <<<"$entrada")
marcadores=$(jq -r .marcadores <<<"$entrada")

copia=$(mktemp -d)
trap 'rm -rf "$copia"' EXIT
cp -R "$ruta_k8s/." "$copia/"
overlay="$copia/overlays/entorno"
capa="$copia/overlays/recuperacion"
mkdir -p "$capa"
cp "$ruta_capa"/*.yaml "$capa/"

# Sustitución literal (sin expresiones regulares), así que los valores no necesitan escaparse.
# El printf x conserva los saltos de línea finales del archivo.
sustituir() {
  local archivo=$1 contenido marcador valor
  contenido=$(cat "$archivo"; printf x)
  contenido=${contenido%x}
  while IFS=$'\t' read -r marcador valor; do
    contenido=${contenido//"$marcador"/"$valor"}
  done < <(jq -r 'to_entries[] | [.key, .value] | @tsv' <<<"$marcadores")
  printf '%s' "$contenido" > "$archivo"
}

for archivo in "$overlay"/*.yaml "$capa"/*.yaml; do
  sustituir "$archivo"
done

# Verificación: ningún marcador pendiente
pendientes=$(grep -nE '^[^#]*<[a-z_-]+>' "$overlay"/*.yaml "$capa"/*.yaml || true)
if [ -n "$pendientes" ]; then
  echo "Marcadores sin valor:" >&2
  echo "$pendientes" >&2
  exit 1
fi

manifiestos=$(kubectl kustomize "$capa")
certificado=$(cat "$overlay/certificado.yaml")

jq -n --arg manifiestos "$manifiestos" --arg certificado "$certificado" \
  '{manifiestos: $manifiestos, certificado: $certificado}'
