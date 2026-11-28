#!/usr/bin/env bash
# Renderiza un overlay de k8s/ : sustituye los
# marcadores <...> por los valores de la sesión y ejecuta kubectl kustomize. Trabaja sobre una
# copia temporal de k8s/, así que los archivos del repositorio no cambian.
#
# Es el programa de la fuente de datos external: lee un objeto JSON de la entrada estándar y
# escribe otro en la salida estándar.
#   Entrada: ruta_k8s, overlay y marcadores (objeto JSON {"<marcador>": "valor"} como texto).
#   Salida:  manifiestos (el overlay renderizado) y certificado (certificado.yaml del overlay con
#            los marcadores sustituidos; vacío si el overlay no lo tiene).
# Requiere bash, jq y kubectl en quien ejecuta.
set -euo pipefail

entrada=$(cat)
ruta_k8s=$(jq -r .ruta_k8s <<<"$entrada")
overlay=$(jq -r .overlay <<<"$entrada")
marcadores=$(jq -r .marcadores <<<"$entrada")

copia=$(mktemp -d)
trap 'rm -rf "$copia"' EXIT
cp -R "$ruta_k8s/." "$copia/"
dir_overlay="$copia/overlays/$overlay"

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

for archivo in "$dir_overlay"/*.yaml; do
  sustituir "$archivo"
done

# Verificación: ningún marcador pendiente
pendientes=$(grep -nE '^[^#]*<[a-z_-]+>' "$dir_overlay"/*.yaml || true)
if [ -n "$pendientes" ]; then
  echo "Marcadores sin valor en k8s/overlays/$overlay:" >&2
  echo "$pendientes" >&2
  exit 1
fi

manifiestos=$(kubectl kustomize "$dir_overlay")
certificado=""
if [ -f "$dir_overlay/certificado.yaml" ]; then
  certificado=$(cat "$dir_overlay/certificado.yaml")
fi

jq -n --arg manifiestos "$manifiestos" --arg certificado "$certificado" \
  '{manifiestos: $manifiestos, certificado: $certificado}'
