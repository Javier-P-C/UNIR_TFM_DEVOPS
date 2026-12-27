#!/usr/bin/env bash
# Valida scripts/verificar-equivalencia.sh inyectando fallos controlados en un entorno simulado.
#
# Cada caso trabaja en un directorio temporal propio, con:
#   - una copia mínima del repositorio: el script, la especificación y los terraform.tfvars de dev
#     y de prod, con scripts/inventario-recursos.sh y scripts/verificar-funcional.sh sustituidos;
#   - sustitutos de az, aws, kubectl, terraform, dig y curl al principio del PATH, que responden con
#     los datos de ejemplo del caso;
#   - datos de ejemplo de un entorno correcto con la forma de las salidas que leen los pasos 5 y 9
#     del runbook. El inventario son las filas reales de inventario-5.tsv de un ciclo correcto de
#     cada entorno de la serie, más la IP pública del Gateway.
# La preparación de cada caso rompe una sola cosa, o ninguna, y ejecuta el script. Un caso acierta si:
#   - el código de salida es el esperado y el informe tiene la línea esperada;
#   - con 0, no hay ninguna línea FALLO ni NO VERIFICADO; con 6, ninguna FALLO;
#   - con 7, no hay ninguna línea de comprobación y no queda registro (o el que había, intacto);
#   - en los demás, el registro tiene una fila por línea de comprobación del informe más una de
#     resultado por dimensión;
#   - ningún valor secreto de las salidas de Terraform aparece en el informe ni en el registro.
#
# Requisitos: bash, git, jq, python3 y las herramientas básicas de texto. Sin nube ni credenciales.
# Variable opcional: SALIDA, prefijo del registro. Por defecto /tmp/validacion-verificar-equivalencia-<fecha>,
# fuera del repositorio: una evidencia se registra solo poniendo SALIDA a mano.
# Código de salida: 0 si todos los casos dan lo esperado, 1 si alguno no, 2 si falta una herramienta,
# un archivo del repositorio o el registro ya existe.

set -uo pipefail

RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARNES="scripts/$(basename "${BASH_SOURCE[0]}")"
SCRIPT=scripts/verificar-equivalencia.sh
ESPECIFICACION=terraform/entorno/especificacion.json
SALIDA="${SALIDA:-/tmp/validacion-verificar-equivalencia-$(date +%Y%m%d-%H%M%S)}"
# Ciclo correcto de cada entorno cuyo inventario-5.tsv da las filas del inventario simulado
declare -A EJECUCIONES=([dev]=21-12-2026-a [prod]=21-12-2026-h)
SECRETO="SECRETO-DE-PRUEBA-NO-DEBE-SALIR"

for herramienta in git jq python3 mktemp awk sed grep; do
  command -v "$herramienta" >/dev/null 2>&1 || { echo "Falta la herramienta: $herramienta" >&2; exit 2; }
done
for archivo in "$SCRIPT" "$ESPECIFICACION" mediciones/automatizado/{21-12-2026-a,21-12-2026-h}/inventario-5.tsv \
               terraform/entorno/azure/{infraestructura,aplicacion}/{dev,prod}/terraform.tfvars; do
  [ -f "$RAIZ/$archivo" ] || { echo "No se encontró $archivo" >&2; exit 2; }
done

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# ---------- Sustitutos de las herramientas ----------
# Cada uno responde con un archivo de $FIXTURAS. Si existe $FIXTURAS/fallo-<clave>, falla con ese
# mensaje, como la herramienta real cuando la consulta no se puede hacer
B=$T/bin
mkdir -p "$B"
cat > "$B/comun.sh" <<'EOF'
servir() {
  if [ -f "$FIXTURAS/fallo-$1" ]; then cat "$FIXTURAS/fallo-$1" >&2; exit 1; fi
  cat "$FIXTURAS/$2"
}
EOF
cat > "$B/terraform" <<'EOF'
#!/usr/bin/env bash
. "$(dirname "$0")/comun.sh"
dir=""
if [[ "$1" == -chdir=* ]]; then dir=${1#-chdir=}; shift; fi
capa=$(basename "$(dirname "$dir")")
case "$1 ${2:-}" in
  "output -json") servir "$capa-salidas" "$capa-salidas.json" ;;
  "state list")   servir "$capa-estado" "$capa-estado.txt" ;;
  "state show")   servir "$capa-registro-a" "$capa-registro-a.txt" ;;
  plan*)          cat "$FIXTURAS/$capa-plan.txt"; exit "$(cat "$FIXTURAS/$capa-plan.codigo")" ;;
  *)              echo "terraform simulado: orden no prevista: $*" >&2; exit 99 ;;
esac
EOF
cat > "$B/az" <<'EOF'
#!/usr/bin/env bash
. "$(dirname "$0")/comun.sh"
case "$1 $2 ${3:-}" in
  "aks show "*)                         servir aks aks.json ;;
  "postgres flexible-server show")      servir pg pg.json ;;
  "network public-ip list")             servir ips ips.json ;;
  "appconfig kv show")                  servir dbhost dbhost.json ;;
  "identity federated-credential list") servir credenciales credenciales.json ;;
  "network nsg rule")                   servir reglas reglas.json ;;
  "network private-dns link")           servir enlaces enlaces.json ;;
  "acr repository show")
    imagen=""
    while [ "$#" -gt 0 ]; do if [ "$1" = --image ]; then imagen=$2; fi; shift; done
    servir "acr-${imagen%%:*}" "acr-${imagen%%:*}.json" ;;
  *) echo "az simulado: orden no prevista: $*" >&2; exit 99 ;;
esac
EOF
cat > "$B/kubectl" <<'EOF'
#!/usr/bin/env bash
. "$(dirname "$0")/comun.sh"
if [[ "$1" == --request-timeout=* ]]; then shift; fi
case "$1 ${2:-}" in
  "config view")                            servir kubeconfig kubeconfig.json ;;
  "get nodes")                              servir nodos nodos.json ;;
  "get deployments,jobs,pods")              servir objetos-aplicacion objetos-aplicacion.json ;;
  "get jobs,pods")                          servir objetos-datos objetos-datos.json ;;
  "get pods,services")                      servir envoy envoy.json ;;
  "get pods")                               servir cert-manager cert-manager.json ;;
  "get certificates")                       servir certificados certificados.json ;;
  "get gateways.gateway.networking.k8s.io") servir gateways gateways.json ;;
  "logs job/arranque-base-datos")           servir logs-arranque logs-arranque.txt ;;
  *) echo "kubectl simulado: orden no prevista: $*" >&2; exit 99 ;;
esac
EOF
cat > "$B/aws" <<'EOF'
#!/usr/bin/env bash
. "$(dirname "$0")/comun.sh"
case "$1 $2" in
  "route53 get-hosted-zone") servir zona zona.json ;;
  *) echo "aws simulado: orden no prevista: $*" >&2; exit 99 ;;
esac
EOF
# dig escribe sus errores en la salida estándar y termina con 9 si no alcanza el servidor
cat > "$B/dig" <<'EOF'
#!/usr/bin/env bash
echo "$*" > "$FIXTURAS/dig.argumentos"
if [ -f "$FIXTURAS/fallo-dig" ]; then cat "$FIXTURAS/fallo-dig"; exit 9; fi
cat "$FIXTURAS/dig.txt"
EOF
cat > "$B/curl" <<'EOF'
#!/usr/bin/env bash
a=("$@")
salida=""
for i in "${!a[@]}"; do if [ "${a[$i]}" = -o ]; then salida=${a[$((i + 1))]}; fi; done
url=${a[$((${#a[@]} - 1))]}
case "$url" in
  http://*) cat "$FIXTURAS/redireccion.txt" ;;
  https://*/admin/)
    echo "$*" > "$FIXTURAS/curl-admin.argumentos"
    if [ -f "$FIXTURAS/fallo-admin" ]; then cat "$FIXTURAS/fallo-admin" >&2; exit 28; fi
    cp "$FIXTURAS/admin-cuerpo.html" "$salida"
    printf '%s' "$(cat "$FIXTURAS/admin-codigo.txt")" ;;
  *) echo "curl simulado: orden no prevista: $*" >&2; exit 99 ;;
esac
EOF
chmod +x "$B/terraform" "$B/az" "$B/kubectl" "$B/aws" "$B/dig" "$B/curl"
# Sin dig: los sustitutos salvo dig y las herramientas del sistema que usan el script y los sustitutos
mkdir -p "$T/bin-sin-dig" "$T/sistema-sin-dig"
for h in terraform az kubectl aws curl comun.sh; do cp "$B/$h" "$T/bin-sin-dig/"; done
for h in bash sh env cat cp mv rm mkdir mktemp basename dirname sed tr grep tail head cut sort uniq paste wc date jq python3; do
  ruta=$(command -v "$h") && ln -sf "$ruta" "$T/sistema-sin-dig/$h"
done

# ---------- Datos de ejemplo de un entorno correcto ----------
valor() { sed -n "s/^$2 *= *\"\([^\"]*\)\".*/\1/p" "$1" | tr -d '\r'; }
# generar <entorno> <directorio>
generar() {
  local e=$1 F=$2 ej infra apl inventario etiqueta ubicacion subred cuenta datos pg pg_host srv mc red tag=bc6a724
  local ip=20.1.2.3 host="$1.tfm.example" acr=acrtfmunir.azurecr.io k8s envoy cm imagen_pg version_pg
  ej=${EJECUCIONES[$e]}
  infra=$RAIZ/terraform/entorno/azure/infraestructura/$e/terraform.tfvars
  apl=$RAIZ/terraform/entorno/azure/aplicacion/$e/terraform.tfvars
  inventario=$RAIZ/mediciones/automatizado/$ej/inventario-5.tsv
  etiqueta=$(valor "$infra" etiqueta_entorno)
  ubicacion=$(valor "$infra" ubicacion)
  k8s=$(valor "$infra" version_kubernetes)
  version_pg=$(valor "$infra" version_postgresql)
  imagen_pg=$(valor "$infra" imagen_cliente_postgresql)
  subred=$(sed -n 's/^subred_cluster.*prefijo *= *"\([^"]*\)".*/\1/p' "$infra" | tr -d '\r')
  cuenta=$(sed -n 's/^service_account_backend.*namespace *= *"\([^"]*\)".*nombre *= *"\([^"]*\)".*/\1:\2/p' "$infra" | tr -d '\r')
  datos=$(valor "$apl" datos)
  envoy=$(valor "$apl" version_envoy_gateway)
  cm=$(valor "$apl" version_cert_manager)
  pg=$(tr -d '\r' < "$inventario" | awk -F'\t' -v t="$etiqueta" '$2 == t && $4 == "Microsoft.DBforPostgreSQL/flexibleServers" { print $5 }')
  pg_host=$pg.postgres.database.azure.com
  srv="https://aks-tfm-unir-$e-0a1b2c3d.hcp.$ubicacion.azmk8s.io:443"
  mc="MC_rg-tfm-unir-${e}_aks-tfm-unir-${e}_$ubicacion"
  red=${subred%/*}
  red=${red%.*}
  mkdir -p "$F"
  # Salidas de Terraform, con un valor secreto que no debe aparecer en ningún sitio
  jq -n --arg srv "$srv" --arg pg "$pg_host" --arg acr "$acr" --arg e "$e" --arg s "$SECRETO" '{
    grupo_recursos: {value: "rg-tfm-unir-\($e)"}, cluster_nombre: {value: "aks-tfm-unir-\($e)"},
    cluster_host: {value: $srv, sensitive: true}, cluster_clave_cliente: {value: $s, sensitive: true},
    cluster_certificado_cliente: {value: $s, sensitive: true}, postgresql_fqdn: {value: $pg},
    app_configuration_endpoint: {value: "https://appcs-tfm-unir.azconfig.io"}, acr_servidor: {value: $acr},
    secreto_base_datos: {value: {namespace: "default", nombre: "arranque-base-datos", clave: "APP_PASS"}}}' \
    > "$F/infraestructura-salidas.json"
  jq -n --arg h "$host" --arg ip "$ip" --arg tag "$tag" --arg d "$datos" '{
    url: {value: "https://\($h)/"}, gateway_ip: {value: $ip}, conteos: {value: {"Pecho": 12, "Espalda": 10}},
    valores_sesion: {value: {tag_imagenes: $tag, emisor_certificado: "letsencrypt-prod",
      respaldo_version: (if $d == "respaldo" then "version-respaldo-1" else null end),
      conteos_version: (if $d == "respaldo" then "version-conteos-1" else null end)}}}' > "$F/aplicacion-salidas.json"
  # Estados: los recursos de la especificación más fuentes de datos, que no cuentan
  { jq -r '.invariantes.entradas[] | select(.id == "recursos-infraestructura") | .comunes[]' "$RAIZ/$ESPECIFICACION"
    echo 'data.terraform_remote_state.base'; } > "$F/infraestructura-estado.txt"
  { jq -r --arg d "$datos" '.invariantes.entradas[] | select(.id == "recursos-aplicacion") | (.comunes[], .segun.valores[$d][])' \
      "$RAIZ/$ESPECIFICACION" | sed 's/backend-config-<hash>/backend-config-5k2m9t7h4c/'
    echo 'data.terraform_remote_state.infraestructura'
    echo 'module.publicacion.data.http.criterio'; } > "$F/aplicacion-estado.txt"
  printf '# module.publicacion.aws_route53_record.host:\nresource "aws_route53_record" "host" {\n    fqdn    = "%s"\n    name    = "%s"\n    records = [\n        "%s",\n    ]\n    ttl     = 60\n    type    = "A"\n    zone_id = "Z0123456789ABC"\n}\n' \
    "$host" "$host" "$ip" > "$F/aplicacion-registro-a.txt"
  for capa in infraestructura aplicacion; do
    echo "No changes. Your infrastructure matches the configuration." > "$F/$capa-plan.txt"
    echo 0 > "$F/$capa-plan.codigo"
  done
  # Azure
  jq -n --arg mc "$mc" --arg v "$k8s" '{nodeResourceGroup: $mc, kubernetesVersion: $v, currentKubernetesVersion: "\($v).2",
    agentPoolProfiles: [{name: "nodepool1", orchestratorVersion: $v, currentOrchestratorVersion: "\($v).2",
                         nodeImageVersion: "AKSUbuntu-2404gen2containerd-202612.01.0"}],
    oidcIssuerProfile: {enabled: true}, securityProfile: {workloadIdentity: {enabled: true}}, linuxProfile: null,
    autoUpgradeProfile: {upgradeChannel: null, nodeOsUpgradeChannel: "NodeImage"}}' > "$F/aks.json"
  jq -n --arg v "$version_pg" '{version: $v, minorVersion: "1", network: {publicNetworkAccess: "Disabled"}}' > "$F/pg.json"
  jq -n --arg ip "$ip" '[{name: "kubernetes-a8f3c1d2e4b5", ipAddress: $ip}, {name: "2ff175f9-3654-473b-b8e1-c44f4a28eb52", ipAddress: "4.5.6.7"}]' \
    > "$F/ips.json"
  jq -n --arg pg "$pg_host" --arg e "$e" '{key: "DB_HOST", label: $e, value: $pg}' > "$F/dbhost.json"
  jq -n --arg c "$cuenta" '[{name: "backend", subject: "system:serviceaccount:\($c)"}]' > "$F/credenciales.json"
  jq -n --arg s "$subred" '[
    {name: "permitir-postgresql-desde-cluster", direction: "Inbound", access: "Allow", destinationPortRange: "5432", sourceAddressPrefix: $s},
    {name: "denegar-resto-vnet", direction: "Inbound", access: "Deny", destinationPortRange: "*", sourceAddressPrefix: "VirtualNetwork"}]' \
    > "$F/reglas.json"
  jq -n --arg e "$e" '[{name: "enlace-vnet-tfm-unir-\($e)"}]' > "$F/enlaces.json"
  echo '{"digest": "sha256:bbbb"}' > "$F/acr-gymscreen-backend.json"
  echo '{"digest": "sha256:ffff"}' > "$F/acr-gymscreen-frontend.json"
  # Kubernetes
  jq -n --arg srv "$srv" --arg e "$e" '{clusters: [{name: "aks-tfm-unir-\($e)", cluster: {server: $srv}}]}' > "$F/kubeconfig.json"
  jq -n --arg v "$k8s" --arg r "$red" '{kind: "List", items: [range(2) as $i | {kind: "Node", metadata: {name: "aks-nodepool1-vmss00000\($i)"},
    status: {conditions: [{type: "Ready", status: "True"}], nodeInfo: {kubeletVersion: "v\($v).2"},
             addresses: [{type: "InternalIP", address: "\($r).\(4 + $i)"}, {type: "Hostname", address: "aks-nodepool1-vmss00000\($i)"}]}}]}' \
    > "$F/nodos.json"
  jq -n --arg acr "$acr" --arg tag "$tag" '
    def imagen($n): "\($acr)/gymscreen-\($n):\($tag)";
    def dep($n): {kind: "Deployment", metadata: {name: $n}, spec: {replicas: 2, template: {spec: {containers: [{image: imagen($n)}]}}},
                  status: {readyReplicas: 2}};
    def pod($n; $s): {kind: "Pod", metadata: {name: "\($n)-\($s)"}, spec: {containers: [{image: imagen($n)}]},
      status: {phase: "Running", containerStatuses: [{image: imagen($n),
        imageID: "\($acr)/gymscreen-\($n)@sha256:\(if $n == "backend" then "bbbb" else "ffff" end)"}]}};
    {kind: "List", items: [dep("backend"), dep("frontend"),
      {kind: "Job", metadata: {name: "migrate"}, spec: {template: {spec: {containers: [{image: imagen("backend")}]}}},
       status: {conditions: [{type: "Complete", status: "True"}]}},
      pod("backend"; "a"), pod("backend"; "b"), pod("frontend"; "a"), pod("frontend"; "b"),
      {kind: "Pod", metadata: {name: "migrate-x7k2p"}, spec: {containers: [{image: imagen("backend")}]},
       status: {phase: "Succeeded", containerStatuses: [{image: imagen("backend"), imageID: "\($acr)/gymscreen-backend@sha256:bbbb"}]}}]}' \
    > "$F/objetos-aplicacion.json"
  jq -n --arg img "$imagen_pg" --arg d "$datos" '
    def job($n): {kind: "Job", metadata: {name: $n}, status: {conditions: [{type: "Complete", status: "True"}]}};
    def pod($n): {kind: "Pod", metadata: {name: "\($n)-q8w4z", labels: {"job-name": $n, "batch.kubernetes.io/job-name": $n}},
      spec: {containers: [{image: $img}]},
      status: {phase: "Succeeded", containerStatuses: [{image: "docker.io/library/\($img)", imageID: "docker.io/library/postgres@sha256:pppp"}]}};
    (["arranque-base-datos"] + (if $d == "catalogo" then ["carga-catalogo"] else [] end)) as $j
    | {kind: "List", items: ([$j[] | job(.)] + [$j[] | pod(.)])}' > "$F/objetos-datos.json"
  jq -n --arg ip "$ip" --arg v "$envoy" '
    def estado($i; $d): {image: $i, imageID: "\($i | sub(":[^:/]+$"; ""))@sha256:\($d)"};
    {kind: "List", items: [
      {kind: "Pod", metadata: {name: "envoy-gateway-7d9f8"}, spec: {containers: [{image: "docker.io/envoyproxy/gateway:\($v)"}]},
       status: {phase: "Running", containerStatuses: [estado("docker.io/envoyproxy/gateway:\($v)"; "gggg")]}},
      {kind: "Pod", metadata: {name: "envoy-gymscreen-gymscreen-5c4b"},
       spec: {containers: [{image: "docker.io/envoyproxy/envoy:distroless-v1.36.2"}, {image: "docker.io/envoyproxy/gateway:\($v)"}]},
       status: {phase: "Running", containerStatuses: [estado("docker.io/envoyproxy/envoy:distroless-v1.36.2"; "eeee"),
                                                      estado("docker.io/envoyproxy/gateway:\($v)"; "gggg")]}},
      {kind: "Service", metadata: {name: "envoy-gateway"}, spec: {type: "ClusterIP"}, status: {loadBalancer: {}}},
      {kind: "Service", metadata: {name: "envoy-gymscreen-gymscreen-5c4b"}, spec: {type: "LoadBalancer"},
       status: {loadBalancer: {ingress: [{ip: $ip}]}}}]}' > "$F/envoy.json"
  jq -n --arg v "$cm" '{kind: "List", items: [["controller", "cainjector", "webhook"][] as $c |
    {kind: "Pod", metadata: {name: "cert-manager-\($c)"}, spec: {containers: [{image: "quay.io/jetstack/cert-manager-\($c):\($v)"}]},
     status: {phase: "Running", containerStatuses: [{image: "quay.io/jetstack/cert-manager-\($c):\($v)",
                                                     imageID: "quay.io/jetstack/cert-manager-\($c)@sha256:\($c)"}]}}]}' > "$F/cert-manager.json"
  echo '{"kind": "List", "items": [{"kind": "Certificate", "metadata": {"name": "gymscreen-tls"}, "spec": {"issuerRef": {"name": "letsencrypt-prod"}},
         "status": {"conditions": [{"type": "Ready", "status": "True"}]}}]}' > "$F/certificados.json"
  echo '{"kind": "List", "items": [{"kind": "Gateway", "metadata": {"name": "gymscreen"}, "status": {"listeners": [
         {"name": "http", "conditions": [{"type": "Programmed", "status": "True"}]},
         {"name": "https", "conditions": [{"type": "Programmed", "status": "True"}]}]}}]}' > "$F/gateways.json"
  printf 'CREATE ROLE\nGRANT ROLE\nCREATE DATABASE\nGRANT\n' > "$F/logs-arranque.txt"
  # DNS, publicación y funcionamiento
  echo '{"HostedZone": {"Id": "/hostedzone/Z0123456789ABC"}, "DelegationSet": {"NameServers": ["ns-1.awsdns-01.org", "ns-2.awsdns-02.com"]}}' > "$F/zona.json"
  echo "$ip" > "$F/dig.txt"
  printf '301 https://%s/' "$host" > "$F/redireccion.txt"
  echo '<!doctype html><html><body>frontend</body></html>' > "$F/admin-cuerpo.html"
  echo 200 > "$F/admin-codigo.txt"
  { head -n 1 "$inventario"; tail -n +2 "$inventario"
    printf 'azure\t%s\t%s\tMicrosoft.Network/publicIPAddresses\tkubernetes-a8f3c1d2e4b5\t%s\n' "$etiqueta" "$ej" "$mc"; } | tr -d '\r' > "$F/inventario.tsv"
  { printf 'OK    [1] GET https://%s/api/v1/muscle-groups/ responde 200 con la lista de grupos musculares (grupos: 2, intentos: 1)\n' "$host"
    printf 'OK    [2] GET /api/v1/exercises/?muscle_group=<id> devuelve en cada grupo sus exercise_count ejercicios, todos con ese grupo (grupos: 2, ejercicios: 22, reintentos: 0 de 2)\n'
    printf 'OK    [3] el exercise_count de cada grupo coincide con la referencia (grupos: 2)\n\n'
    printf 'RESULTADO: la aplicación responde, filtra y sirve los datos de la referencia (reintentos: 0 en la disponibilidad, 0 en las consultas filtradas).\n'; } \
    > "$F/funcional.out"
  echo 0 > "$F/funcional.codigo"
  # Variables de sesión con que se ejecuta el script
  VARIABLES=(EJECUCION="$ej" TF_VAR_suscripcion_id=00000000-0000-0000-0000-000000000000 TF_VAR_cuenta_estado=sttfmunirestado
             TF_VAR_ejecucion="$ej" TF_VAR_bucket_estado_aws=tfm-unir-estado TF_VAR_tag_imagenes="$tag"
             TF_VAR_emisor_certificado=letsencrypt-prod)
  if [ "$datos" = respaldo ]; then
    VARIABLES+=(TF_VAR_respaldo_version=version-respaldo-1 TF_VAR_conteos_version=version-conteos-1)
  fi
}
# Copia mínima del repositorio, con los dos scripts que llama sustituidos
copiar_repositorio() {
  local C=$1 e c
  mkdir -p "$C/scripts" "$C/terraform/entorno"
  cp "$RAIZ/$SCRIPT" "$C/scripts/"
  cp "$RAIZ/$ESPECIFICACION" "$C/terraform/entorno/"
  for c in infraestructura aplicacion; do
    for e in dev prod; do
      mkdir -p "$C/terraform/entorno/azure/$c/$e"
      cp "$RAIZ/terraform/entorno/azure/$c/$e/terraform.tfvars" "$C/terraform/entorno/azure/$c/$e/"
    done
  done
  cat > "$C/scripts/inventario-recursos.sh" <<'EOF'
#!/usr/bin/env bash
if [ -f "$FIXTURAS/inventario.tsv" ]; then cp "$FIXTURAS/inventario.tsv" "$SALIDA.tsv"; fi
if [ -f "$FIXTURAS/inventario.err" ]; then cat "$FIXTURAS/inventario.err" >&2; fi
exit "$(cat "$FIXTURAS/inventario.codigo" 2>/dev/null || echo 1)"
EOF
  cat > "$C/scripts/verificar-funcional.sh" <<'EOF'
#!/usr/bin/env bash
echo "$*" > "$FIXTURAS/funcional.argumentos"
cat "$FIXTURAS/funcional.out"
if [ -f "$FIXTURAS/funcional.err" ]; then cat "$FIXTURAS/funcional.err" >&2; fi
exit "$(cat "$FIXTURAS/funcional.codigo")"
EOF
}

# ---------- Casos ----------
# caso|grupo|código esperado|línea esperada en el informe (expresión regular extendida)|descripción
CASOS=(
  "1|Control negativo|0|^RESULTADO: dev es equivalente a su declaración|Entorno correcto con catálogo (dev); el registro tiene una fila por comprobación más 5 de resultado"
  "2|Control negativo|0|^RESULTADO: prod es equivalente a su declaración|Entorno correcto con respaldo (prod): sin el Job de carga, con restauracion[0] y los VersionId de sesión"
  "3|Control negativo|0|^DATO  \[1\] fila de la IP del Gateway en el inventario: no:|La IP del Gateway sin etiquetas: el inventario tiene solo los 13 recursos"
  "4|Control negativo|0|^OK    \[2\] certificados del emisor de la sesión: gymscreen-tls: letsencrypt-staging|Emisor letsencrypt-staging en la sesión y en el certificado; verificar-funcional.sh recibe --inseguro y el curl del admin --insecure"
  "5|Control negativo|0|^OK    \[1\] recursos etiquetados con entorno = desarrollo: recursos: 13|Valores generados distintos (hash del ConfigMap, sufijo de PostgreSQL, ids del conjunto de escalado y del NSG) y filas de la capa base y de otro entorno en el inventario"
  "6|Control negativo|0|^RESULTADO: dev es equivalente a su declaración|El servidor del kubeconfig sin el puerto 443: se compara el nombre"
  "7|Control negativo|0|^DATO  \[3\] parche de Kubernetes: 1\.36\.5$|Cambia lo no declarado: otro parche en todo, otra imagen de nodos, otros digests de postgres:18 y del proxy Envoy; los DATO lo registran"
  "8|Entrada|7|^Uso: |Sin argumento"
  "9|Entrada|7|^No hay un entorno qa |Entorno que no existe"
  "10|Entrada|7|^Falta EJECUCION|EJECUCION vacía"
  "11|Entrada|7|^Faltan variables de sesión .*TF_VAR_bucket_estado_aws|Falta TF_VAR_bucket_estado_aws"
  "12|Entrada|7|^Faltan variables de sesión .*TF_VAR_respaldo_version|Con respaldo (prod), falta TF_VAR_respaldo_version"
  "13|Entrada|7|TF_VAR_tag_imagenes \(aplicado: 5155b29; en la sesión: bc6a724\)|TF_VAR_tag_imagenes distinto del aplicado (valores_sesion)"
  "14|Entrada|7|^kubectl no apunta al clúster de dev|Kubeconfig de otro clúster"
  "15|Entrada|7|^Faltan salidas en el estado de dev: gateway_ip$|Estado sin la salida gateway_ip"
  "16|Entrada|7|^No se pudieron leer las salidas de la infraestructura de dev|terraform output falla"
  "17|Entrada|7|^Ya existe .*registro\.tsv|El registro ya existe: termina sin tocarlo"
  "18|Entrada|7|^Falta la herramienta: dig|Falta dig en el PATH"
  "19|Entrada|7|^No se pudo leer terraform/entorno/especificacion\.json|La especificación no se puede leer"
  "20|1 Recursos|1|^FALLO \[1\] recursos de Terraform de azure/infraestructura: .*faltan: module\.red\.azurerm_subnet\.cluster|Estado de la infraestructura sin azurerm_subnet.cluster"
  "21|1 Recursos|1|^FALLO \[1\] recursos de Terraform de azure/aplicacion: .*de más: .*HTTPRoute/gymscreen-extra|Estado de la aplicación con un HTTPRoute de más"
  "22|1 Recursos|1|^FALLO \[1\] recursos de Terraform de azure/aplicacion: .*de más: module\.aplicacion\.terraform_data\.restauracion|Estado de la aplicación con la rama de datos equivocada (restauracion[0] con catalogo)"
  "23|1 Recursos|1|^FALLO \[1\] recursos etiquetados con entorno = desarrollo: .*faltan: Microsoft\.Network/virtualNetworks|Inventario sin la VNet"
  "24|1 Recursos|1|^FALLO \[1\] recursos etiquetados con entorno = desarrollo: .*de más: Microsoft\.Compute/disks|Inventario con un disco del entorno de más"
  "25|1 Recursos|1|^FALLO \[1\] recursos etiquetados de la ejecución: también de: 20-12-2026-z \(se espera: 21-12-2026-a\)|Inventario con un recurso de otra ejecución"
  "26|1 Recursos|1|^FALLO \[1\] recursos etiquetados con entorno = desarrollo: .*de más: Microsoft\.Network/publicIPAddresses kubernetes-b7e6d5c4|Inventario con otra IP pública etiquetada que no es la del Gateway"
  "27|1 Recursos|6|^NO VERIFICADO \[1\] recursos etiquetados con entorno = desarrollo: el inventario no pudo consultar todo \(código 1\): Aviso: no se pudo consultar Azure|Falla la consulta por etiquetas de Azure: el inventario avisa por stderr y termina con 1"
  "28|1 Recursos|6|^NO VERIFICADO \[1\] recursos etiquetados con entorno = desarrollo: el inventario no pudo consultar todo \(código 2\)|El inventario termina con 2: falta una herramienta"
  "29|2 Configuración efectiva|2|^FALLO \[2\] plan sin cambios de azure/infraestructura: Plan: 0 to add, 1 to change, 0 to destroy|Plan de la infraestructura con cambios"
  "30|2 Configuración efectiva|2|^FALLO \[2\] plan sin cambios de azure/aplicacion: el plan no termina \(código 1\): │ Error|Plan de la aplicación que no termina: falla el criterio de respuesta"
  "31|2 Configuración efectiva|2|^FALLO \[2\] base preparada \(Job arranque-base-datos\): faltan: GRANT ROLE|Registros del arranque sin GRANT ROLE"
  "32|2 Configuración efectiva|2|^FALLO \[2\] DB_HOST con etiqueta dev: psql-tfm-unir-otro|DB_HOST con otro servidor"
  "33|2 Configuración efectiva|2|^FALLO \[2\] nodos Ready: nodos: 2, Ready: 1|Un nodo NotReady"
  "34|2 Configuración efectiva|2|^FALLO \[2\] nodos Ready: nodos: 3, Ready: 3|Tres nodos con dos declarados"
  "35|2 Configuración efectiva|2|^FALLO \[2\] emisor OIDC y Workload Identity: emisor OIDC: true, Workload Identity: false|Workload Identity deshabilitado"
  "36|2 Configuración efectiva|2|^FALLO \[2\] credencial federada de id-tfm-unir-dev-backend: system:serviceaccount:default:backend|Credencial federada con otro subject"
  "37|2 Configuración efectiva|2|^FALLO \[2\] credencial federada de id-tfm-unir-dev-backend: system:serviceaccount:gymscreen:backend, system:serviceaccount:gymscreen:otro|Una credencial federada de más"
  "38|2 Configuración efectiva|2|^FALLO \[2\] clúster sin claves SSH: linuxProfile|El clúster tiene linuxProfile con clave SSH"
  "39|2 Configuración efectiva|2|^FALLO \[2\] Deployments disponibles: backend 1/2|backend con 1 de 2 réplicas listas"
  "40|2 Configuración efectiva|2|^FALLO \[2\] Deployments disponibles: .*frontend: no existe|Sin el Deployment frontend ni sus pods"
  "41|2 Configuración efectiva|2|^FALLO \[2\] Jobs de la aplicación completos: migrate: sin completar|Job migrate sin completar"
  "42|2 Configuración efectiva|2|^FALLO \[2\] Jobs de la base completos: .*carga-catalogo: sin completar|Job carga-catalogo sin completar"
  "43|2 Configuración efectiva|2|^FALLO \[2\] certificados Ready: gymscreen-tls Ready False|Certificado con Ready False"
  "44|2 Configuración efectiva|2|^FALLO \[2\] certificados Ready: ningún Certificate|Ningún Certificate"
  "45|2 Configuración efectiva|2|^FALLO \[2\] certificados del emisor de la sesión: gymscreen-tls: letsencrypt-staging|Certificado de letsencrypt-staging con la sesión en letsencrypt-prod"
  "46|2 Configuración efectiva|2|^FALLO \[2\] listener https del Gateway Programmed: gymscreen: https Programmed False|Listener https sin Programmed"
  "47|3 Versiones|3|^FALLO \[3\] Kubernetes en la versión declarada: plano de control 1\.35\.4|Kubernetes 1.35.4 en el plano de control, el grupo y los nodos, con 1.36 declarado"
  "48|3 Versiones|3|^FALLO \[3\] Kubernetes en la versión declarada: .*nodos 1\.36\.2, 1\.36\.1|Un nodo con otro parche"
  "49|3 Versiones|3|^FALLO \[3\] PostgreSQL en la versión declarada: 17|PostgreSQL 17 con 18 declarado"
  "50|3 Versiones|3|^FALLO \[3\] Envoy Gateway en la versión declarada: docker\.io/envoyproxy/gateway:v1\.9\.2|Controlador de Envoy Gateway en v1.9.2"
  "51|3 Versiones|3|^FALLO \[3\] cert-manager en la versión declarada: .*cert-manager-webhook:v1\.21\.2|Un pod de cert-manager con otra etiqueta"
  "52|3 Versiones|3|^FALLO \[3\] imagen del cliente de PostgreSQL: arranque-base-datos: postgres:17|Job de arranque con postgres:17"
  "53|3 Versiones|3|^FALLO \[3\] imágenes de la aplicación con la etiqueta de la sesión: .*gymscreen-frontend:5155b29|Un Deployment con otra etiqueta de imagen"
  "54|3 Versiones|3|^FALLO \[3\] pods de la aplicación con los digests de la etiqueta: .*gymscreen-frontend sha256:0000 \(en el ACR: sha256:ffff\)|Un pod con un digest distinto del de la etiqueta en el ACR"
  "55|3 Versiones|6|^NO VERIFICADO \[3\] pods de la aplicación con los digests de la etiqueta: no se pudo observar: gymscreen-frontend:bc6a724 en el ACR|El ACR no responde por la etiqueta de frontend"
  "56|4 Conectividad|4|^FALLO \[4\] registro A de dev\.tfm\.example en la zona autoritativa: 9\.9\.9\.9|El registro A apunta a otra IP"
  "57|4 Conectividad|4|^FALLO \[4\] registro A de dev\.tfm\.example en la zona autoritativa: sin registro A|Sin registro A"
  "58|4 Conectividad|6|^NO VERIFICADO \[4\] registro A de dev\.tfm\.example en la zona autoritativa: dig a ns-1\.awsdns-01\.org no responde|dig no alcanza el servidor de la zona"
  "59|4 Conectividad|6|^NO VERIFICADO \[4\] registro A de dev\.tfm\.example en la zona autoritativa: no se pudo observar: el estado no tiene el zone_id|El estado no tiene el zone_id del registro"
  "60|4 Conectividad|4|^FALLO \[4\] Service LoadBalancer con la IP del Gateway: 20\.9\.9\.9|El Service LoadBalancer tiene otra IP"
  "61|4 Conectividad|4|^FALLO \[4\] IP del Gateway en el grupo de nodos: ninguna|Ninguna IP del grupo de nodos tiene la dirección del Gateway"
  "62|4 Conectividad|4|^FALLO \[4\] redirección de HTTP a HTTPS: 200|HTTP responde 200 en lugar de 301"
  "63|4 Conectividad|4|^FALLO \[4\] redirección de HTTP a HTTPS: 301 http://dev\.tfm\.example/|301 a otro destino"
  "64|4 Conectividad|4|^FALLO \[4\] admin no publicado: responde 200 con el admin de Django|El admin está publicado"
  "65|4 Conectividad|6|^NO VERIFICADO \[4\] admin no publicado: no se pudo observar|/admin/ no responde"
  "66|4 Conectividad|4|^FALLO \[4\] PostgreSQL sin acceso público: publicNetworkAccess Enabled|PostgreSQL con acceso público"
  "67|4 Conectividad|4|^FALLO \[4\] NSG de la base: 5432 desde la subred del clúster: ninguna regla|La regla del 5432 permite otra subred"
  "68|4 Conectividad|4|^FALLO \[4\] NSG de la base: resto de la VNet denegado: ninguna regla|Sin la regla Deny del resto de la VNet"
  "69|4 Conectividad|4|^FALLO \[4\] zona DNS privada enlazada a la VNet: ningún enlace|Zona DNS privada sin enlaces"
  "70|4 Conectividad|4|^FALLO \[4\] IP de los nodos en 10\.10\.0\.0/22: .*10\.30\.0\.4|Un nodo con IP fuera de la subred"
  "71|5 Funcionamiento|5|^FALLO \[5\] consulta filtrada: |verificar-funcional.sh falla la consulta filtrada"
  "72|5 Funcionamiento|6|^NO VERIFICADO \[5\] disponibilidad: verificar-funcional.sh no lo comprobó \(código 4\)|verificar-funcional.sh termina con 4"
  "73|Precedencia|2|dimensiones con FALLO: 2, 4;|FALLO en las dimensiones 4 y 2: sale 2 y el resultado lista las dos"
  "74|Precedencia|5|^RESULTADO: falla la dimensión 5 |NO VERIFICADO en la 1 y FALLO en la 5: sale 5"
  "75|Precedencia|6|^NO VERIFICADO \[3\] Kubernetes en la versión declarada: no se pudo observar|az aks show falla: lo que depende de él sin verificar y el resto comprobado"
  "76|Control negativo|0|^OK    \[1\] recursos etiquetados con entorno = desarrollo: recursos: 13, IP del Gateway: 1$|El grupo de nodos en minúsculas (mc_) en el NSG de los nodos, el balanceador y la IP del Gateway, como lo devolvió Azure en la validación: tipo, nombre y grupo se comparan sin distinguir mayúsculas"
  "77|Control negativo|0|^OK    \[1\] recursos etiquetados con entorno = desarrollo: recursos: 13, IP del Gateway: 1$|Los tipos de las filas del entorno en minúsculas (microsoft.network/…): las máscaras se eligen sin distinguir mayúsculas"
  "78|Control negativo|0|^OK    \[1\] recursos etiquetados con entorno = desarrollo: recursos: 13, IP del Gateway: 1$|Nombres con otra caja: la IP del Gateway en mayúsculas en el inventario y en minúsculas en az network public-ip list, y en mayúsculas los nombres con parte generada (conjunto de escalado, NSG de los nodos, PostgreSQL, IP de salida)"
  "79|1 Recursos|1|^FALLO \[1\] recursos etiquetados con entorno = desarrollo: .*de más: Microsoft\.Network/networkSecurityGroups aks-agentpool-<id>-nsg mc_rg-tfm-unir-prod_aks-tfm-unir-prod_eastus2; faltan: Microsoft\.Network/networkSecurityGroups aks-agentpool-<id>-nsg MC_rg-tfm-unir-dev_aks-tfm-unir-dev_eastus2 \(se espera|El NSG de los nodos de dev en el grupo de nodos de prod, en minúsculas: un grupo que difiere en algo más que la caja sigue fallando, con la grafía observada"
)

# Utilidades de las preparaciones, que trabajan en el directorio del caso
jqi() { local f=$1; shift; jq "$@" "$f" > "$f.nuevo" && mv "$f.nuevo" "$f"; }
quitar() { local v=$1 i nuevas=(); for i in "${VARIABLES[@]}"; do [[ "$i" == "$v="* ]] || nuevas+=("$i"); done; VARIABLES=("${nuevas[@]}"); }
poner() { quitar "${1%%=*}"; VARIABLES+=("$1"); }
sin_linea() { grep -v -- "$2" "$1" > "$1.nuevo"; mv "$1.nuevo" "$1"; }
fila_inventario() { printf 'azure\t%s\t%s\t%s\t%s\t%s\n' "$@" >> inventario.tsv; }
MC_DEV=MC_rg-tfm-unir-dev_aks-tfm-unir-dev_eastus2

# Cada preparación rompe una sola cosa del entorno correcto, o ninguna. Por defecto, dev
preparar_1()  { :; }
preparar_2()  { ENTORNO=prod; }
preparar_3()  { sin_linea inventario.tsv kubernetes-a8f3c1d2e4b5; }
preparar_4()  { jqi aplicacion-salidas.json '.valores_sesion.value.emisor_certificado = "letsencrypt-staging"'
                jqi certificados.json '.items[0].spec.issuerRef.name = "letsencrypt-staging"'
                poner TF_VAR_emisor_certificado=letsencrypt-staging; }
preparar_5()  { local f
                for f in infraestructura-salidas.json dbhost.json inventario.tsv; do sed -i 's/ag9q0b/zz11yy/g' "$f"; done
                sed -i 's/backend-config-5k2m9t7h4c/backend-config-q1w2e3r4t5/' aplicacion-estado.txt
                sed -i 's/aks-nodepool1-[0-9]*-vmss/aks-nodepool1-77777777-vmss/; s/aks-agentpool-[0-9]*-nsg/aks-agentpool-88888888-nsg/' inventario.tsv
                tr -d '\r' < "$RAIZ/mediciones/automatizado/21-12-2026-h/inventario-5.tsv" | awk -F'\t' '$2 == "produccion"' >> inventario.tsv; }
preparar_6()  { jqi kubeconfig.json '.clusters[0].cluster.server |= sub(":443$"; "")'; }
preparar_7()  { jqi aks.json '.currentKubernetesVersion = "1.36.5" | .agentPoolProfiles[0].currentOrchestratorVersion = "1.36.5"
                             | .agentPoolProfiles[0].nodeImageVersion = "AKSUbuntu-2404gen2containerd-202701.15.0"'
                jqi nodos.json '.items[].status.nodeInfo.kubeletVersion = "v1.36.5"'
                jqi objetos-datos.json '(.items[] | select(.kind == "Pod") | .status.containerStatuses[].imageID) |= sub("pppp"; "9999")'
                jqi envoy.json '(.items[] | select(.kind == "Pod") | .status.containerStatuses[] | select(.image | contains("envoy:"))) |=
                                (.image = "docker.io/envoyproxy/envoy:distroless-v1.36.4" | .imageID = "docker.io/envoyproxy/envoy@sha256:dddd")'; }
preparar_8()  { ARGUMENTOS=(); }
preparar_9()  { ARGUMENTOS=(qa); }
preparar_10() { quitar EJECUCION; }
preparar_11() { quitar TF_VAR_bucket_estado_aws; }
preparar_12() { ENTORNO=prod; quitar TF_VAR_respaldo_version; }
preparar_13() { jqi aplicacion-salidas.json '.valores_sesion.value.tag_imagenes = "5155b29"'; }
preparar_14() { jqi kubeconfig.json '.clusters[0].cluster.server = "https://aks-tfm-unir-prod-9z8y7x6w.hcp.eastus2.azmk8s.io:443"'; }
preparar_15() { jqi aplicacion-salidas.json 'del(.gateway_ip)'; }
preparar_16() { echo "Error: Backend initialization required, please run \"terraform init\"" > fallo-infraestructura-salidas; }
preparar_17() { printf 'registro anterior\n' > registro.tsv; }
preparar_18() { RUTA="$T/bin-sin-dig:$T/sistema-sin-dig"; }
preparar_19() { rm repositorio/terraform/entorno/especificacion.json; }
preparar_20() { sin_linea infraestructura-estado.txt 'module.red.azurerm_subnet.cluster'; }
preparar_21() { echo 'module.aplicacion.kubectl_manifest.objeto["HTTPRoute/gymscreen-extra"]' >> aplicacion-estado.txt; }
preparar_22() { echo 'module.aplicacion.terraform_data.restauracion[0]' >> aplicacion-estado.txt; }
preparar_23() { sin_linea inventario.tsv 'virtualNetworks'; }
preparar_24() { fila_inventario desarrollo 21-12-2026-a Microsoft.Compute/disks pvc-0a1b2c3d "$MC_DEV"; }
preparar_25() { sed -i '/nsg-snet-postgres/s/21-12-2026-a/20-12-2026-z/' inventario.tsv; }
preparar_26() { fila_inventario desarrollo 21-12-2026-a Microsoft.Network/publicIPAddresses kubernetes-b7e6d5c4 "$MC_DEV"; }
preparar_27() { awk -F'\t' 'NR == 1 || $1 == "aws"' inventario.tsv > x && mv x inventario.tsv
                echo "Aviso: no se pudo consultar Azure (revisar az login y la suscripción)." > inventario.err; }
preparar_28() { rm inventario.tsv; echo "Falta la herramienta: aws" > inventario.err; echo 2 > inventario.codigo; }
preparar_29() { echo "Plan: 0 to add, 1 to change, 0 to destroy." > infraestructura-plan.txt; echo 2 > infraestructura-plan.codigo; }
preparar_30() { printf '╷\n│ Error: Respuesta no válida de la aplicación\n│\n│   with module.publicacion.data.http.criterio\n╵\n' > aplicacion-plan.txt
                echo 1 > aplicacion-plan.codigo; }
preparar_31() { sin_linea logs-arranque.txt 'GRANT ROLE'; }
preparar_32() { jqi dbhost.json '.value = "psql-tfm-unir-otro.postgres.database.azure.com"'; }
preparar_33() { jqi nodos.json '.items[1].status.conditions[0].status = "False"'; }
preparar_34() { jqi nodos.json '.items += [.items[0] | .metadata.name = "aks-nodepool1-vmss000002" | .status.addresses[0].address = "10.10.0.6"]'; }
preparar_35() { jqi aks.json '.securityProfile.workloadIdentity.enabled = false'; }
preparar_36() { jqi credenciales.json '.[0].subject = "system:serviceaccount:default:backend"'; }
preparar_37() { jqi credenciales.json '. += [{name: "otro", subject: "system:serviceaccount:gymscreen:otro"}]'; }
preparar_38() { jqi aks.json '.linuxProfile = {adminUsername: "azureuser", ssh: {publicKeys: [{keyData: "ssh-rsa AAAA"}]}}'; }
preparar_39() { jqi objetos-aplicacion.json '(.items[] | select(.kind == "Deployment" and .metadata.name == "backend") | .status.readyReplicas) = 1'; }
preparar_40() { jqi objetos-aplicacion.json '.items |= map(select((.metadata.name | startswith("frontend")) | not))'; }
preparar_41() { jqi objetos-aplicacion.json '(.items[] | select(.kind == "Job") | .status.conditions) = []'; }
preparar_42() { jqi objetos-datos.json '(.items[] | select(.kind == "Job" and .metadata.name == "carga-catalogo") | .status) = {active: 1}'; }
preparar_43() { jqi certificados.json '.items[0].status.conditions[0].status = "False"'; }
preparar_44() { jqi certificados.json '.items = []'; }
preparar_45() { jqi certificados.json '.items[0].spec.issuerRef.name = "letsencrypt-staging"'; }
preparar_46() { jqi gateways.json '(.items[0].status.listeners[] | select(.name == "https") | .conditions[0].status) = "False"'; }
preparar_47() { jqi aks.json '.currentKubernetesVersion = "1.35.4" | .agentPoolProfiles[0].currentOrchestratorVersion = "1.35.4"'
                jqi nodos.json '.items[].status.nodeInfo.kubeletVersion = "v1.35.4"'; }
preparar_48() { jqi nodos.json '.items[1].status.nodeInfo.kubeletVersion = "v1.36.1"'; }
preparar_49() { jqi pg.json '.version = "17"'; }
preparar_50() { sed -i 's/gateway:v1\.9\.3/gateway:v1.9.2/g' envoy.json; }
preparar_51() { sed -i 's/cert-manager-webhook:v1\.21\.3/cert-manager-webhook:v1.21.2/g' cert-manager.json; }
preparar_52() { jqi objetos-datos.json '(.items[] | select(.kind == "Pod" and .metadata.labels["job-name"] == "arranque-base-datos") | .spec.containers[0].image) = "postgres:17"'; }
preparar_53() { jqi objetos-aplicacion.json '(.items[] | select(.kind == "Deployment" and .metadata.name == "frontend") | .spec.template.spec.containers[0].image) |= sub(":bc6a724$"; ":5155b29")'; }
preparar_54() { jqi objetos-aplicacion.json '(.items[] | select(.kind == "Pod" and .metadata.name == "frontend-b") | .status.containerStatuses[0].imageID) |= sub("ffff$"; "0000")'; }
preparar_55() { echo "ERROR: (ManifestUnknown) manifest tagged by \"bc6a724\" is not found" > fallo-acr-gymscreen-frontend; }
preparar_56() { echo 9.9.9.9 > dig.txt; }
preparar_57() { : > dig.txt; }
preparar_58() { echo ";; connection timed out; no servers could be reached" > fallo-dig; }
preparar_59() { sin_linea aplicacion-registro-a.txt 'zone_id'; }
preparar_60() { jqi envoy.json '(.items[] | select(.kind == "Service" and .spec.type == "LoadBalancer") | .status.loadBalancer.ingress[0].ip) = "20.9.9.9"'; }
preparar_61() { jqi ips.json 'map(select(.ipAddress != "20.1.2.3"))'; }
preparar_62() { printf '200 ' > redireccion.txt; }
preparar_63() { printf '301 http://dev.tfm.example/' > redireccion.txt; }
preparar_64() { echo '<title>Log in | Django site admin</title>' > admin-cuerpo.html; }
preparar_65() { echo "curl: (28) Operation timed out after 10001 milliseconds with 0 bytes received" > fallo-admin; }
preparar_66() { jqi pg.json '.network.publicNetworkAccess = "Enabled"'; }
preparar_67() { jqi reglas.json '(.[] | select(.access == "Allow") | .sourceAddressPrefix) = "10.99.0.0/22"'; }
preparar_68() { jqi reglas.json 'map(select(.access != "Deny"))'; }
preparar_69() { echo '[]' > enlaces.json; }
preparar_70() { jqi nodos.json '.items[1].status.addresses[0].address = "10.30.0.4"'; }
preparar_71() { sed -i 's/^OK    \[2\] .*/FALLO [2] la consulta filtrada falla: Pecho (id 1): devuelve 11 y su exercise_count es 12 (reintentos: 0 de 2)/' funcional.out
                echo 2 > funcional.codigo; }
preparar_72() { : > funcional.out; echo "No se pudo leer la referencia: se espera la salida conteos o el formato de db/conteos.json" > funcional.err
                echo 4 > funcional.codigo; }
preparar_73() { preparar_56; preparar_29; }
preparar_74() { preparar_27; preparar_71; }
preparar_75() { echo "ERROR: (AuthorizationFailed) The client does not have authorization to perform action" > fallo-aks; }
# 76 a 79: Azure devuelve tipos, nombres y grupos con la caja que tenga cada llamada
filas_entorno() { awk -F'\t' -v OFS='\t' "\$2 == \"desarrollo\" && ($1) { $2 } 1" inventario.tsv > x && mv x inventario.tsv; }
preparar_76() { filas_entorno '$5 ~ /^aks-agentpool-/ || $4 == "Microsoft.Network/loadBalancers" || $5 == "kubernetes-a8f3c1d2e4b5"' 'sub(/^MC_/, "mc_", $6)'; }
preparar_77() { filas_entorno '1' '$4 = tolower($4)'; }
preparar_78() { filas_entorno '$4 ~ /virtualMachineScaleSets|networkSecurityGroups|flexibleServers|publicIPAddresses/ && $5 != "nsg-snet-postgres"' '$5 = toupper($5)'; }
preparar_79() { filas_entorno '$5 ~ /^aks-agentpool-/' '$6 = "mc_rg-tfm-unir-prod_aks-tfm-unir-prod_eastus2"'; }

# Comprobaciones propias de algunos casos, además de las comunes
extra_1() { [ "$(grep -c $'\tresultado de la dimensión\t' "$F/registro.tsv")" -eq 5 ]; }
extra_2() { grep -q $'\tJobs de la base completos\tOK\t' "$F/registro.tsv" && ! grep -q carga-catalogo "$F/informe"; }
extra_4() { grep -q -- '--inseguro' "$F/funcional.argumentos" && grep -q -- '--insecure' "$F/curl-admin.argumentos"; }
extra_5() { ! grep -qE '^(FALLO|NO VERIFICADO)' "$F/informe"; }
extra_7() { grep -q '^DATO  \[3\] imagen de los nodos: AKSUbuntu-2404gen2containerd-202701\.15\.0$' "$F/informe" \
            && grep -q '^DATO  \[3\] digests del cliente de PostgreSQL: .*sha256:9999' "$F/informe" \
            && grep -q '^DATO  \[3\] imágenes de envoy-gateway-system: .*envoy:distroless-v1\.36\.4 sha256:dddd' "$F/informe"; }
extra_17() { [ "$(cat "$F/registro.tsv")" = "registro anterior" ]; }
extra_61() { grep -q '^NO VERIFICADO \[1\] recursos etiquetados con entorno = desarrollo: no se pudo identificar la IP del Gateway' "$F/informe"; }
extra_75() { grep -q '^OK    \[4\] registro A' "$F/informe" && grep -q '^OK    \[5\] disponibilidad' "$F/informe"; }
# 76 a 78: el inventario que consultó el script lleva de verdad la otra caja
extra_76() { [ "$(awk -F'\t' '$2 == "desarrollo" && $6 ~ /^mc_/' "$F/registro-inventario.tsv" | wc -l)" -eq 3 ]; }
extra_77() { [ "$(awk -F'\t' '$2 == "desarrollo" && $4 == tolower($4)' "$F/registro-inventario.tsv" | wc -l)" -eq 14 ] \
             && [ "$(awk -F'\t' '$2 == "desarrollo"' "$F/registro-inventario.tsv" | wc -l)" -eq 14 ]; }
extra_78() { grep -q $'\tKUBERNETES-A8F3C1D2E4B5\t' "$F/registro-inventario.tsv" && grep -q '"kubernetes-a8f3c1d2e4b5"' "$F/ips.json" \
             && grep -q '^DATO  \[1\] fila de la IP del Gateway en el inventario: sí: kubernetes-a8f3c1d2e4b5$' "$F/informe"; }

# ---------- Registro ----------
archivo="${SALIDA}.tsv"
# Un registro existente puede ser una evidencia: no se sobrescribe
[ ! -e "$archivo" ] || { echo "Ya existe $archivo: elegir otro SALIDA" >&2; exit 2; }
mkdir -p "$(dirname "$archivo")"
contar_grupo() { printf '%s\n' "${CASOS[@]}" | awk -F'|' -v g="$1" -v c="$2" '($2 == g || g == "") && (c == "" || $3 == c)' | wc -l; }
n_casos=${#CASOS[@]}
n_negativos=$(contar_grupo "Control negativo" "")
n_entrada=$(contar_grupo Entrada "")
n_sin_verificar=$(contar_grupo "" 6)
ultimo=$(git -C "$RAIZ" log -1 --format='%h %ad' --date=short -- "$SCRIPT")
{
  printf '# script\t%s\n' "$SCRIPT"
  printf '# blob\t%s\n' "$(git -C "$RAIZ" hash-object "$RAIZ/$SCRIPT" | cut -c1-12)"
  printf '# ultimo commit del script\t%s\n' "${ultimo:-ninguno}"
  printf '# blob de la especificacion\t%s\n' "$(git -C "$RAIZ" hash-object "$RAIZ/$ESPECIFICACION" | cut -c1-12)"
  printf '# blob del arnes\t%s\n' "$(git -C "$RAIZ" hash-object "$RAIZ/$ARNES" | cut -c1-12)"
  printf '# commit del repositorio\t%s\n' "$(git -C "$RAIZ" rev-parse --short=7 HEAD)"
  printf '# cambios locales en lo verificado\t%s\n' "$(git -C "$RAIZ" status --porcelain --untracked-files=all -- "$SCRIPT" "$ESPECIFICACION" "$ARNES" | wc -l)"
  printf '# inventarios\tdev %s, prod %s (inventario-5.tsv)\n' "${EJECUCIONES[dev]}" "${EJECUCIONES[prod]}"
  printf '# herramientas\tbash %s, jq %s, python3 %s\n' "${BASH_VERSION%%(*}" "$(jq --version | sed 's/^jq-//')" "$(python3 --version | awk '{ print $2 }')"
  printf '# fecha\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '# casos\t%s\n' "$n_casos"
  printf '# fallos inyectados\t%s\n' "$((n_casos - n_negativos - n_entrada - n_sin_verificar))"
  printf '# sin verificar\t%s\n' "$n_sin_verificar"
  printf '# entrada no valida\t%s\n' "$n_entrada"
  printf '# controles negativos\t%s\n' "$n_negativos"
  printf 'caso\tgrupo\tdescripcion\tesperado\tobtenido\tok\tfallo\tno_verificado\tdato\tresultado\n'
} > "$archivo"

# ---------- Ejecución ----------
aciertos=0
for fila in "${CASOS[@]}"; do
  IFS='|' read -r n grupo esperado linea descripcion <<<"$fila"
  F=$T/caso-$n
  ENTORNO=dev
  RUTA="$B:$PATH"
  ARGUMENTOS=()
  # Primero los datos de dev, para que la preparación pueda cambiar de entorno. La preparación corre
  # en una subshell en el directorio del caso y devuelve sus variables con declare -p
  preparar() {
    (cd "$F" && ARGUMENTOS=(__) && "preparar_$n" && declare -p "$@") > "$T/preparacion" 2> "$T/preparacion.err" \
      || { echo "Caso $n: la preparación falló" >&2; cat "$T/preparacion.err" >&2; exit 2; }
  }
  generar dev "$F"
  copiar_repositorio "$F/repositorio"
  preparar ENTORNO ARGUMENTOS VARIABLES RUTA
  # shellcheck source=/dev/null
  . "$T/preparacion"
  if [ "$ENTORNO" != dev ]; then
    # Datos del otro entorno, y la preparación otra vez sobre ellos
    rm -rf "$F"
    generar "$ENTORNO" "$F"
    copiar_repositorio "$F/repositorio"
    preparar ARGUMENTOS VARIABLES RUTA
    # shellcheck source=/dev/null
    . "$T/preparacion"
  fi
  if [ "${ARGUMENTOS[*]}" = __ ]; then ARGUMENTOS=("$ENTORNO"); fi
  (cd "$F" && env -i HOME="$T" LANG=C.UTF-8 PATH="$RUTA" FIXTURAS="$F" SALIDA="$F/registro" "${VARIABLES[@]}" \
     "$BASH" "$F/repositorio/$SCRIPT" "${ARGUMENTOS[@]}") > "$F/informe" 2>&1
  obtenido=$?
  cuenta() { grep -cE "^$1 +\[[1-5]\]" "$F/informe"; }
  ok=$(cuenta OK); fallo=$(cuenta FALLO); nv=$(cuenta "NO VERIFICADO"); dato=$(cuenta DATO)
  bien=1
  [ "$obtenido" = "$esperado" ] || bien=0
  grep -qE -- "$linea" "$F/informe" || bien=0
  case "$esperado" in
    0) [ "$fallo" -eq 0 ] && [ "$nv" -eq 0 ] || bien=0 ;;
    6) [ "$fallo" -eq 0 ] || bien=0 ;;
  esac
  if [ "$esperado" = 7 ]; then
    [ $((ok + fallo + nv + dato)) -eq 0 ] || bien=0
    [ ! -e "$F/registro-inventario.tsv" ] || bien=0
    if [ "$n" != 17 ] && [ -e "$F/registro.tsv" ]; then bien=0; fi
  else
    filas=$(($(wc -l < "$F/registro.tsv") - 1))
    [ "$filas" -eq $((ok + fallo + nv + dato + 5)) ] || bien=0
  fi
  if grep -rqs -- "$SECRETO" "$F/informe" "$F/registro.tsv" "$F/registro-inventario.tsv"; then bien=0; fi
  if declare -F "extra_$n" >/dev/null && ! "extra_$n"; then bien=0; fi
  if [ "$bien" = 1 ]; then resultado=OK; aciertos=$((aciertos + 1)); else resultado=FALLO; fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$n" "$grupo" "$descripcion" "$esperado" "$obtenido" \
    "$ok" "$fallo" "$nv" "$dato" "$resultado" >> "$archivo"
  printf '%-5s [%2s] %s (esperado %s, obtenido %s; OK: %s, FALLO: %s, NO VERIFICADO: %s, DATO: %s)\n' "$resultado" "$n" \
    "$descripcion" "$esperado" "$obtenido" "$ok" "$fallo" "$nv" "$dato"
  if [ "$resultado" = FALLO ]; then sed 's/^/        /' "$F/informe" >&2; fi
done

echo
echo "Registro en $archivo"
echo "RESULTADO: casos con lo esperado: $aciertos de $n_casos (fallos inyectados: $((n_casos - n_negativos - n_entrada - n_sin_verificar)), sin verificar: $n_sin_verificar, entrada no válida: $n_entrada, controles negativos: $n_negativos)."
[ "$aciertos" -eq "$n_casos" ]
