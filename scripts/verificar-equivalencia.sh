#!/usr/bin/env bash
# Equivalencia de un entorno en pie con su declaración, en cinco dimensiones. La referencia es lo
# que el entorno declara: el código, sus terraform.tfvars, los valores de sesión con que se aplicó
# (salida valores_sesion) y terraform/entorno/especificacion.json. Que las declaraciones de los
# entornos sean iguales donde la especificación lo exige lo comprueba scripts/comprobar-entornos.sh.
#   1. Recursos: los recursos de Terraform de las dos configuraciones son los de la especificación,
#      y los etiquetados en la nube (scripts/inventario-recursos.sh) son los suyos, todos de la
#      ejecución. Con la aplicación en pie se admite una fila más: la IP pública del Gateway.
#   2. Configuración efectiva: plan sin cambios en las dos configuraciones, y lo que el plan no ve:
#      base preparada, DB_HOST, nodos Ready, emisor OIDC y Workload Identity, credencial federada,
#      clúster sin SSH, Deployments disponibles, Jobs completos, certificados Ready del emisor de la
#      sesión y listener https del Gateway Programmed.
#   3. Versiones: las declaradas son las que corren (Kubernetes, PostgreSQL, Envoy Gateway,
#      cert-manager, imagen del cliente de PostgreSQL e imágenes de la aplicación). Lo que la
#      declaración no fija se registra como DATO, sin compararlo: parche de Kubernetes, imagen y
#      canales de actualización de los nodos, versiones del servidor PostgreSQL y digests.
#   4. Conectividad: registro A en la zona autoritativa, balanceador e IP del Gateway, redirección
#      de HTTP a HTTPS, admin no publicado, PostgreSQL sin acceso público, NSG de la base, enlace de
#      la zona DNS privada e IP de los nodos en su subred. El camino del backend a la base lo prueba
#      su readiness, que consulta la base: entra en los Deployments disponibles (2).
#   5. Funcionamiento: scripts/verificar-funcional.sh, con la salida conteos como referencia.
# Se comprueban las cinco aunque alguna falle. Una consulta que no se puede hacer no es un fallo:
# se informa como NO VERIFICADO.
#
# Uso: scripts/verificar-equivalencia.sh <entorno>
#   entorno   directorio del entorno en terraform/entorno/azure/infraestructura/ y aplicacion/.
# Necesita, como el paso 9 del runbook de la capa de entorno:
#   - las dos configuraciones del entorno inicializadas (terraform init);
#   - EJECUCION: la ejecución que creó el entorno;
#   - las variables TF_VAR_ de sesión de los pasos 1 y 6, con los valores con que se aplicó la
#     aplicación (salida valores_sesion). Con otros, el plan mostraría cambios que no son del
#     entorno, y el script termina sin comprobar nada;
#   - kubectl apuntando al clúster del entorno (salida cluster_host);
#   - sesión de az y de aws.
# Variable opcional: SALIDA, prefijo del registro (/tmp/equivalencia-<entorno>-<fecha>).
#
# Registro: <SALIDA>.tsv, con una fila por comprobación o dato y una de resultado por dimensión.
# Columnas: ejecucion, entorno, dimension, comprobacion, resultado (OK, FALLO, NO VERIFICADO o
# DATO), esperado y observado. El detalle del inventario queda en <SALIDA>-inventario.tsv. Si
# alguno de los dos ya existe, el script termina sin comprobar nada.
#
# Requisitos: bash, az, aws, kubectl, terraform, jq, curl, dig y python3.
# Código de salida: 0 si pasan las cinco; si alguna falla, el número de la primera que falla, después
# de comprobarlas todas; 6 si ninguna falla pero algo quedó sin verificar; 7 si la entrada no es
# válida o falta una herramienta. Con 7 no se comprueba nada.

set -uo pipefail

for herramienta in az aws kubectl terraform jq curl dig python3; do
  command -v "$herramienta" >/dev/null 2>&1 || { echo "Falta la herramienta: $herramienta" >&2; exit 7; }
done
no_valida() { echo "$*" >&2; exit 7; }

# ---------- Entrada ----------
[ "$#" -eq 1 ] || no_valida "Uso: $0 <entorno>"
ENTORNO=$1
RAIZ=$(cd "$(dirname "$0")/.." && pwd)
INFRA=$RAIZ/terraform/entorno/azure/infraestructura/$ENTORNO
APLICACION=$RAIZ/terraform/entorno/azure/aplicacion/$ENTORNO
if ! [[ "$ENTORNO" =~ ^[a-z][a-z0-9-]*$ && "$ENTORNO" != modulos \
        && -f "$INFRA/terraform.tfvars" && -f "$APLICACION/terraform.tfvars" ]]; then
  no_valida "No hay un entorno $ENTORNO con terraform.tfvars en terraform/entorno/azure/infraestructura/ y aplicacion/"
fi
[ -n "${EJECUCION:-}" ] || no_valida "Falta EJECUCION: la ejecución que creó el entorno"
ESP=$(jq -c . "$RAIZ/terraform/entorno/especificacion.json" 2>/dev/null) \
  || no_valida "No se pudo leer terraform/entorno/especificacion.json"
SALIDA=${SALIDA:-/tmp/equivalencia-$ENTORNO-$(date +%Y%m%d-%H%M%S)}
REGISTRO=$SALIDA.tsv
INVENTARIO=$SALIDA-inventario
[ -d "$(dirname "$REGISTRO")" ] || no_valida "No existe el directorio de SALIDA: $(dirname "$REGISTRO")"
for archivo in "$REGISTRO" "$INVENTARIO.tsv"; do
  [ ! -e "$archivo" ] || no_valida "Ya existe $archivo: un registro no se sobrescribe (elegir otra SALIDA)"
done

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# Valor de texto de un terraform.tfvars, como en los pasos 5 y 9 del runbook: valor <dir> <variable>
valor() { sed -n "s/^$2 *= *\"\([^\"]*\)\".*/\1/p" "$1/terraform.tfvars" | tr -d '\r'; }
ETIQUETA=$(valor "$INFRA" etiqueta_entorno)
UBICACION=$(valor "$INFRA" ubicacion)
V_KUBERNETES=$(valor "$INFRA" version_kubernetes)
V_POSTGRESQL=$(valor "$INFRA" version_postgresql)
IMAGEN_PG_INFRA=$(valor "$INFRA" imagen_cliente_postgresql)
ZONA_PG=$(valor "$INFRA" zona_dns_postgresql)
NODOS=$(sed -n 's/^nodos.*cantidad *= *\([0-9]*\).*/\1/p' "$INFRA/terraform.tfvars" | tr -d '\r')
SUBRED_AKS=$(sed -n 's/^subred_cluster.*prefijo *= *"\([^"]*\)".*/\1/p' "$INFRA/terraform.tfvars" | tr -d '\r')
SUBRED_PG=$(sed -n 's/^subred_base_datos.*nombre *= *"\([^"]*\)".*/\1/p' "$INFRA/terraform.tfvars" | tr -d '\r')
CUENTA_SERVICIO=$(sed -n 's/^service_account_backend.*namespace *= *"\([^"]*\)".*nombre *= *"\([^"]*\)".*/\1:\2/p' \
  "$INFRA/terraform.tfvars" | tr -d '\r')
DATOS=$(valor "$APLICACION" datos)
V_ENVOY=$(valor "$APLICACION" version_envoy_gateway)
V_CERT_MANAGER=$(valor "$APLICACION" version_cert_manager)
IMAGEN_PG_APLICACION=$(valor "$APLICACION" imagen_cliente_postgresql)
faltan=()
for par in ETIQUETA:etiqueta_entorno UBICACION:ubicacion V_KUBERNETES:version_kubernetes \
           V_POSTGRESQL:version_postgresql IMAGEN_PG_INFRA:imagen_cliente_postgresql ZONA_PG:zona_dns_postgresql \
           NODOS:nodos.cantidad SUBRED_AKS:subred_cluster.prefijo SUBRED_PG:subred_base_datos.nombre \
           CUENTA_SERVICIO:service_account_backend DATOS:datos V_ENVOY:version_envoy_gateway \
           V_CERT_MANAGER:version_cert_manager IMAGEN_PG_APLICACION:imagen_cliente_postgresql; do
  variable=${par%%:*}
  [ -n "${!variable}" ] || faltan+=("${par#*:}")
done
[ "${#faltan[@]}" -eq 0 ] || no_valida "Los terraform.tfvars de $ENTORNO no declaran: ${faltan[*]}"
NS_APLICACION=${CUENTA_SERVICIO%%:*}

# Variables de sesión de los pasos 1 y 6
sesion=(suscripcion_id cuenta_estado ejecucion bucket_estado_aws tag_imagenes emisor_certificado)
if [ "$DATOS" = respaldo ]; then sesion+=(respaldo_version conteos_version); fi
faltan=()
for v in "${sesion[@]}"; do n=TF_VAR_$v; [ -n "${!n:-}" ] || faltan+=("$n"); done
[ "${#faltan[@]}" -eq 0 ] || no_valida "Faltan variables de sesión (pasos 1 y 6 del runbook): ${faltan[*]}"

# Salidas de las dos configuraciones. De la infraestructura solo se guardan las que no son secretas,
# más cluster_host, que no se muestra
salidas() { terraform -chdir="$1" output -json 2>"$T/error" | jq -c "$2"; }
S_INFRA=$(salidas "$INFRA" '{grupo_recursos, cluster_nombre, cluster_host, postgresql_fqdn,
  app_configuration_endpoint, acr_servidor, secreto_base_datos} | map_values(.value)') \
  || no_valida "No se pudieron leer las salidas de la infraestructura de $ENTORNO: $(tail -n 1 "$T/error")"
S_APLICACION=$(salidas "$APLICACION" '{url, gateway_ip, conteos, valores_sesion} | map_values(.value)') \
  || no_valida "No se pudieron leer las salidas de la aplicación de $ENTORNO: $(tail -n 1 "$T/error")"
sin_salida=$(jq -rn --argjson a "$S_INFRA" --argjson b "$S_APLICACION" '$a + $b | to_entries | map(select(.value == null) | .key) | join(" ")')
[ -z "$sin_salida" ] || no_valida "Faltan salidas en el estado de $ENTORNO: $sin_salida"
salida() { jq -r --arg k "$2" '.[$k] | if type == "string" then . else tojson end' <<<"$1"; }
RG=$(salida "$S_INFRA" grupo_recursos)
AKS=$(salida "$S_INFRA" cluster_nombre)
CLUSTER_HOST=$(salida "$S_INFRA" cluster_host)
PG_HOST=$(salida "$S_INFRA" postgresql_fqdn)
PG=${PG_HOST%%.*}
APPCS=$(salida "$S_INFRA" app_configuration_endpoint)
ACR=$(salida "$S_INFRA" acr_servidor)
NS_DATOS=$(jq -r '.secreto_base_datos.namespace // empty' <<<"$S_INFRA")
URL=$(salida "$S_APLICACION" url)
HOST=$(sed 's|^https://||; s|/.*$||' <<<"$URL")
GATEWAY_IP=$(salida "$S_APLICACION" gateway_ip)
salida "$S_APLICACION" conteos > "$T/conteos.json"
VALORES_SESION=$(salida "$S_APLICACION" valores_sesion)
EMISOR=$(jq -r '.emisor_certificado // empty' <<<"$VALORES_SESION")
TAG=$(jq -r '.tag_imagenes // empty' <<<"$VALORES_SESION")
[ -n "$NS_DATOS" ] || no_valida "La salida secreto_base_datos de $ENTORNO no tiene namespace"

# Los valores de sesión son los aplicados
distintas=()
for v in tag_imagenes emisor_certificado respaldo_version conteos_version; do
  aplicado=$(jq -r --arg k "$v" '.[$k] // ""' <<<"$VALORES_SESION")
  n=TF_VAR_$v
  [ "${!n:-}" = "$aplicado" ] || distintas+=("$n (aplicado: ${aplicado:-ninguno}; en la sesión: ${!n:-ninguno})")
done
if [ "${#distintas[@]}" -gt 0 ]; then
  no_valida "Los valores de sesión no son los aplicados (salida valores_sesion): $(printf '%s; ' "${distintas[@]}" | sed 's/; $//')"
fi

# kubectl apunta al clúster del entorno: se comparan los nombres del servidor, sin esquema ni puerto
anfitrion() { sed -E 's|^[a-z]+://||; s|[:/].*$||' <<<"$1"; }
servidor=$(kubectl config view --minify -o json 2>/dev/null | jq -r '.clusters[0].cluster.server // empty' 2>/dev/null)
if [ -z "$servidor" ] || [ "$(anfitrion "$servidor")" != "$(anfitrion "$CLUSTER_HOST")" ]; then
  no_valida "kubectl no apunta al clúster de $ENTORNO: su servidor (${servidor:-ninguno}) no es el de la salida cluster_host"
fi

# Entradas de la especificación que se usan
entrada_esp() {
  jq -c --arg t "$1" --arg c "${2:-}" \
    'first(.invariantes.entradas[] | select(.tipo == $t and ($c == "" or .configuracion == $c))) // empty' <<<"$ESP"
}
ESP_RECURSOS_INFRA=$(entrada_esp recursos_terraform azure/infraestructura)
ESP_RECURSOS_APLICACION=$(entrada_esp recursos_terraform azure/aplicacion)
ESP_INVENTARIO=$(entrada_esp inventario)
if [ -z "$ESP_RECURSOS_INFRA" ] || [ -z "$ESP_RECURSOS_APLICACION" ] || [ -z "$ESP_INVENTARIO" ]; then
  no_valida "La especificación no tiene las entradas de recursos de Terraform de las dos configuraciones y la del inventario"
fi
# Objetos de Kubernetes de la aplicación que nombra la especificación: nombres <Kind>
nombres() {
  jq -c --arg k "$1" '[.comunes[] | capture("kubectl_manifest\\.\($k | ascii_downcase)\\[\"\($k)/(?<n>[^\"]+)\"\\]") | .n]' \
    <<<"$ESP_RECURSOS_APLICACION"
}
DEPLOYMENTS=$(nombres Deployment)
JOBS_APLICACION=$(nombres Job)
GATEWAYS=$(nombres Gateway)
# Jobs de la base, en el namespace del Secret, con la imagen que declara cada configuración: el de la
# infraestructura y, con el catálogo, el de la carga (arranque-base-datos.tf y
# modulos/aplicacion/datos.tf). La restauración del respaldo usa un pod que borra al terminar
JOBS_DATOS=$(jq -cn --arg i "$IMAGEN_PG_INFRA" --arg a "$IMAGEN_PG_APLICACION" --arg d "$DATOS" \
  '{"arranque-base-datos": $i} + (if $d == "catalogo" then {"carga-catalogo": $a} else {} end)')
# Namespaces de los controladores (modulos/controladores/main.tf)
NS_ENVOY=envoy-gateway-system
NS_CERT_MANAGER=cert-manager

# ---------- Registro e informe ----------
DIMENSIONES=(recursos "configuración efectiva" versiones conectividad funcionamiento)
printf 'ejecucion\tentorno\tdimension\tcomprobacion\tresultado\tesperado\tobservado\n' > "$REGISTRO"
codigo=0
sin_verificar=0
declare -A cuenta=()
una_linea() { tr '\t\r\n' '   ' <<<"$1" | sed 's/  */ /g; s/ $//'; }
fila() { printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$EJECUCION" "$ENTORNO" "${DIMENSIONES[$(($1 - 1))]}" "$2" "$3" "$4" "$5" >> "$REGISTRO"; }
# informe <dimensión> <resultado> <comprobación> <esperado> <observado>
informe() {
  local n=$1 resultado=$2 que=$3 esperado observado
  esperado=$(una_linea "$4")
  observado=$(una_linea "$5")
  case "$resultado" in
    OK)    echo "OK    [$n] $que: $observado" ;;
    FALLO) echo "FALLO [$n] $que: $observado (se espera: $esperado)"
           if [ "$codigo" -eq 0 ] || [ "$n" -lt "$codigo" ]; then codigo=$n; fi ;;
    DATO)  echo "DATO  [$n] $que: $observado" ;;
    *)     resultado="NO VERIFICADO"
           echo "NO VERIFICADO [$n] $que: $observado"
           sin_verificar=$((sin_verificar + 1)) ;;
  esac
  fila "$n" "$que" "$resultado" "$esperado" "$observado"
  cuenta["$n $resultado"]=$(( ${cuenta["$n $resultado"]:-0} + 1 ))
}

# observar <variable> <comando...>: la salida del comando en la variable y, si falla, su último
# mensaje de error en <variable>_ERROR
observar() {
  local nombre=$1 resultado
  shift
  if resultado=$("$@" 2>"$T/error"); then
    printf -v "$nombre" '%s' "$resultado"
    printf -v "${nombre}_ERROR" '%s' ""
    return 0
  fi
  printf -v "$nombre" '%s' ""
  printf -v "${nombre}_ERROR" '%s' "$(grep -v '^[[:space:]]*$' "$T/error" | tail -n 1 | cut -c1-300)"
  return 1
}
# evaluar <dimensión> <comprobación> <esperado> <variable> <filtro jq> [opciones de jq...]
# El filtro devuelve «OK|FALLO|DATO <tab> observado». Si la observación falló, o no tiene la forma
# que espera el filtro, la comprobación queda sin verificar
evaluar() {
  local n=$1 que=$2 esperado=$3 nombre=$4 filtro=$5 error r
  shift 5
  error=${nombre}_ERROR
  if [ -z "${!nombre:-}" ]; then
    informe "$n" "NO VERIFICADO" "$que" "$esperado" "no se pudo observar: ${!error:-sin salida}"
    return
  fi
  if ! r=$(jq -r "$@" "$filtro" <<<"${!nombre}" 2>&1) \
     || [[ "$r" != OK$'\t'* && "$r" != FALLO$'\t'* && "$r" != DATO$'\t'* ]]; then
    informe "$n" "NO VERIFICADO" "$que" "$esperado" "la observación no tiene la forma esperada: $(una_linea "$r" | cut -c1-200)"
    return
  fi
  informe "$n" "${r%%$'\t'*}" "$que" "$esperado" "${r#*$'\t'}"
}
k() { kubectl --request-timeout=30s "$@"; }

# Mismas máscaras y diferencias que scripts/comprobar-entornos.sh (comprobaciones 12 y 13).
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
# Objetos con nombre de un JSON de kubectl: estado(Kind; nombres; filtro que da {ok, t} de cada uno)
ESTADOS='
def estado($kind; $nombres; f):
  [.items[] | select(.kind == $kind)] as $o
  | [$nombres[] as $n | (first($o[] | select(.metadata.name == $n)) // null) as $x
     | if $x == null then {ok: false, t: "\($n): no existe"} else ($x | f) end]
  | (if length > 0 and all(.[]; .ok) then "OK" else "FALLO" end) + "\t" + (map(.t) | join(", "));
def completo:
  any(.status.conditions[]?; .type == "Complete" and .status == "True") as $c
  | {ok: $c, t: "\(.metadata.name): \(if $c then "Complete" else "sin completar" end)"};
'
# Imágenes de los pods en marcha de un JSON de kubectl
IMAGENES='
def corriendo: [.items[] | select(.kind == "Pod" and .status.phase == "Running")];
def etiqueta: (capture(":(?<t>[^:/@]+)$") | .t) // "sin etiqueta";
def repositorio: sub("@.*$"; "") | sub(":[^:/]+$"; "");
def digests: [.[] | .status.containerStatuses[]? | "\(.image) \(.imageID | sub("^.*@"; ""))"] | unique | join(", ");
'

# ---------- Observaciones comunes ----------
observar AKS_JSON az aks show -g "$RG" -n "$AKS" -o json
MC_RG=$(jq -r '.nodeResourceGroup // empty' <<<"${AKS_JSON:-null}" 2>/dev/null)
observar NODOS_JSON k get nodes -o json
observar PG_JSON az postgres flexible-server show -g "$RG" -n "$PG" -o json
observar OBJETOS_APLICACION k get deployments,jobs,pods -n "$NS_APLICACION" -o json
observar OBJETOS_DATOS k get jobs,pods -n "$NS_DATOS" -o json
observar ENVOY_JSON k get pods,services -n "$NS_ENVOY" -o json
# La IP pública del Gateway, en el grupo de nodos: si lleva etiquetas, el inventario la incluye
IP_GATEWAY_NOMBRE=""
if [ -z "$MC_RG" ]; then
  IPS_NODOS=""
  IPS_NODOS_ERROR="sin el grupo de nodos del clúster: ${AKS_JSON_ERROR:-az aks show no lo devuelve}"
elif observar IPS_NODOS az network public-ip list -g "$MC_RG" -o json; then
  IP_GATEWAY_NOMBRE=$(jq -r --arg ip "$GATEWAY_IP" 'first(.[] | select(.ipAddress == $ip) | .name) // empty' <<<"$IPS_NODOS" 2>/dev/null)
fi

# ---------- 1. Recursos ----------
# Recursos de Terraform de una configuración, sin las fuentes de datos: recursos_tf <conf> <dir> <entrada>
recursos_tf() {
  local conf=$1 dir=$2 ent=$3 id variable rama=""
  id=$(jq -r .id <<<"$ent")
  variable=$(jq -r '.segun.variable // empty' <<<"$ent")
  if [ -n "$variable" ]; then rama=$(valor "$dir" "$variable"); fi
  observar ESTADO terraform -chdir="$dir" state list
  evaluar 1 "recursos de Terraform de $conf" "los de la entrada $id de la especificación" ESTADO "$MASCARAS"'
    (split("\n") | map(select(length > 0 and (test("^(module\\.[^.]+\\.)*data\\.") | not)) | enmascarar(null)) | unique) as $vistos
    | ($ent.comunes + (if $rama != "" then ($ent.segun.valores[$rama] // []) else [] end) | unique) as $esperados
    | if $vistos == $esperados then "OK\trecursos: \($vistos | length)"
      else "FALLO\ten el estado: \($vistos | length), esperados: \($esperados | length)" + diferencias($vistos; $esperados) end' \
    -R -s --argjson esp "$ESP" --argjson ent "$ent" --arg rama "$rama"
}
recursos_tf azure/infraestructura "$INFRA" "$ESP_RECURSOS_INFRA"
recursos_tf azure/aplicacion "$APLICACION" "$ESP_RECURSOS_APLICACION"

# Inventario de la nube. Si falla una consulta por etiquetas, el inventario queda incompleto: el
# script lo avisa por stderr, y su código (1 con el entorno en pie) no lo distingue
id_inventario=$(jq -r .id <<<"$ESP_INVENTARIO")
que_inventario="recursos etiquetados con entorno = $ETIQUETA"
que_ejecucion="recursos etiquetados de la ejecución"
que_gateway="fila de la IP del Gateway en el inventario"
SALIDA="$INVENTARIO" bash "$RAIZ/scripts/inventario-recursos.sh" > "$T/inventario.out" 2> "$T/inventario.err"
codigo_inventario=$?
r=""
if [ "$codigo_inventario" -ne 2 ] && [ -f "$INVENTARIO.tsv" ] && ! grep -q 'no se pudo consultar' "$T/inventario.err"; then
  r=$(tail -n +2 "$INVENTARIO.tsv" | tr -d '\r' | jq -R -s -c --argjson esp "$ESP" --argjson ent "$ESP_INVENTARIO" \
      --arg e "$ENTORNO" --arg ubicacion "$UBICACION" --arg etiqueta "$ETIQUETA" --arg ip "$IP_GATEWAY_NOMBRE" \
      --arg grupo "$MC_RG" --arg x "$EJECUCION" "$MASCARAS"'
    def sust: split("{entorno}") | join($e) | split("{ubicacion}") | join($ubicacion)
              | split("{etiqueta_entorno}") | join($etiqueta);
    (split("\n") | map(select(length > 0) | split("\t")) | map(select(.[1] == $etiqueta))) as $filas
    | ($filas | map(select($ip != "" and (.[3] | ascii_downcase) == "microsoft.network/publicipaddresses"
                           and (.[4] | ascii_downcase) == ($ip | ascii_downcase)
                           and (.[5] | ascii_downcase) == ($grupo | ascii_downcase)))) as $gateway
    | ($ent.recursos | map([.tipo, (.nombre | sust), (.grupo | sust)] | join(" ")) | sort) as $esperados
    | ($filas - $gateway | map(. as $f | [$f[3], ($f[4] | enmascarar($f[3])), $f[5]] | join(" ") | como_en($esperados))
       | sort) as $vistos
    | {vistos: ($vistos | length), esperados: ($esperados | length), gateway: ($gateway | length),
       diferencias: diferencias($vistos; $esperados), ajenas: ($filas | map(.[2]) | unique - [$x] | join(", "))}' 2>&1)
fi
if [ -z "$r" ]; then
  motivo="el inventario no pudo consultar todo (código $codigo_inventario): $(grep -h -m 1 -e 'no se pudo consultar' -e 'Falta' "$T/inventario.err" || echo 'sin registro')"
  informe 1 "NO VERIFICADO" "$que_inventario" "los de la entrada $id_inventario de la especificación" "$motivo"
  informe 1 "NO VERIFICADO" "$que_ejecucion" "$EJECUCION" "$motivo"
  informe 1 "NO VERIFICADO" "$que_gateway" "" "$motivo"
elif ! jq -e '.vistos' >/dev/null 2>&1 <<<"$r"; then
  motivo="no se pudo leer $INVENTARIO.tsv: $(una_linea "$r" | cut -c1-200)"
  informe 1 "NO VERIFICADO" "$que_inventario" "los de la entrada $id_inventario de la especificación" "$motivo"
  informe 1 "NO VERIFICADO" "$que_ejecucion" "$EJECUCION" "$motivo"
  informe 1 "NO VERIFICADO" "$que_gateway" "" "$motivo"
else
  campo() { jq -r ".$1" <<<"$r"; }
  vistos=$(campo vistos); diferencias=$(campo diferencias); gateway=$(campo gateway); ajenas=$(campo ajenas)
  esperado="los $(campo esperados) de la entrada $id_inventario de la especificación, más la IP pública del Gateway si lleva etiquetas"
  if [ -z "$diferencias" ]; then
    informe 1 OK "$que_inventario" "$esperado" "recursos: $vistos, IP del Gateway: $gateway"
  elif [ -z "$IP_GATEWAY_NOMBRE" ]; then
    informe 1 "NO VERIFICADO" "$que_inventario" "$esperado" \
      "no se pudo identificar la IP del Gateway (${IPS_NODOS_ERROR:-ninguna IP del grupo de nodos es $GATEWAY_IP}); en el inventario: $vistos$diferencias"
  else
    informe 1 FALLO "$que_inventario" "$esperado" "en el inventario: $vistos$diferencias"
  fi
  if [ -z "$ajenas" ]; then
    informe 1 OK "$que_ejecucion" "$EJECUCION" "todos con ejecucion = $EJECUCION"
  else
    informe 1 FALLO "$que_ejecucion" "$EJECUCION" "también de: $ajenas"
  fi
  sin_declarar="no declarada: la crea AKS para el Service LoadBalancer"
  if [ "$gateway" -gt 0 ]; then
    informe 1 DATO "$que_gateway" "$sin_declarar" "sí: $IP_GATEWAY_NOMBRE"
  elif [ -n "$IP_GATEWAY_NOMBRE" ]; then
    informe 1 DATO "$que_gateway" "$sin_declarar" "no: $IP_GATEWAY_NOMBRE no lleva la etiqueta entorno = $ETIQUETA"
  else
    informe 1 "NO VERIFICADO" "$que_gateway" "$sin_declarar" "sin identificar la IP del Gateway"
  fi
fi

# ---------- 2. Configuración efectiva ----------
# Plan sin cambios: plan <configuración> <directorio>. El de la aplicación repite el GET del criterio
plan() {
  local codigo_plan
  terraform -chdir="$2" plan -detailed-exitcode -input=false -no-color > "$T/plan.out" 2>&1
  codigo_plan=$?
  case "$codigo_plan" in
    0) informe 2 OK "plan sin cambios de $1" "código 0" "sin cambios" ;;
    2) informe 2 FALLO "plan sin cambios de $1" "código 0" "$(grep -m 1 -E '^Plan: ' "$T/plan.out" || echo 'el plan tiene cambios')" ;;
    *) informe 2 FALLO "plan sin cambios de $1" "código 0" \
         "el plan no termina (código $codigo_plan): $(grep -m 1 -E '^(│ )?Error' "$T/plan.out" || tail -n 1 "$T/plan.out")" ;;
  esac
}
plan azure/infraestructura "$INFRA"
plan azure/aplicacion "$APLICACION"

observar LOGS_ARRANQUE k logs job/arranque-base-datos -n "$NS_DATOS"
evaluar 2 "base preparada (Job arranque-base-datos)" "CREATE ROLE, GRANT ROLE, CREATE DATABASE y GRANT en sus registros" LOGS_ARRANQUE '
  . as $l | ["CREATE ROLE", "GRANT ROLE", "CREATE DATABASE", "GRANT"] | map(select(. as $t | $l | contains($t) | not))
  | if length == 0 then "OK\tlos cuatro mensajes" else "FALLO\tfaltan: \(join(", "))" end' -R -s

observar DB_HOST_JSON az appconfig kv show --endpoint "$APPCS" --key DB_HOST --label "$ENTORNO" --auth-mode login -o json
evaluar 2 "DB_HOST con etiqueta $ENTORNO" "$PG_HOST" DB_HOST_JSON '
  .value as $v | if $v == $pg then "OK\t\($v)" else "FALLO\t\($v // "sin valor")" end' --arg pg "$PG_HOST"

evaluar 2 "nodos Ready" "$NODOS nodos, todos Ready" NODOS_JSON '
  (.items | length) as $t | ([.items[] | select(any(.status.conditions[]; .type == "Ready" and .status == "True"))] | length) as $l
  | (if $t == $n and $l == $n then "OK" else "FALLO" end) + "\tnodos: \($t), Ready: \($l)"' --argjson n "$NODOS"

evaluar 2 "emisor OIDC y Workload Identity" "habilitados los dos" AKS_JSON '
  [.oidcIssuerProfile.enabled, .securityProfile.workloadIdentity.enabled] as $h
  | (if $h == [true, true] then "OK" else "FALLO" end) + "\temisor OIDC: \($h[0]), Workload Identity: \($h[1])"'

observar CREDENCIALES az identity federated-credential list -g "$RG" --identity-name "id-tfm-unir-$ENTORNO-backend" -o json
evaluar 2 "credencial federada de id-tfm-unir-$ENTORNO-backend" "system:serviceaccount:$CUENTA_SERVICIO, y ninguna más" CREDENCIALES '
  [.[].subject] as $s | (if $s == [$e] then "OK" else "FALLO" end) + "\t" + (if $s == [] then "ninguna" else ($s | join(", ")) end)' \
  --arg e "system:serviceaccount:$CUENTA_SERVICIO"

evaluar 2 "clúster sin claves SSH" "sin linuxProfile" AKS_JSON '
  if .linuxProfile == null then "OK\tsin linuxProfile" else "FALLO\tlinuxProfile: \(.linuxProfile | tojson)" end'

evaluar 2 "Deployments disponibles" "$(jq -r 'join(", ")' <<<"$DEPLOYMENTS") con todas sus réplicas listas" OBJETOS_APLICACION "$ESTADOS"'
  estado("Deployment"; $d; {ok: ((.status.readyReplicas // 0) == .spec.replicas and .spec.replicas > 0),
                            t: "\(.metadata.name) \(.status.readyReplicas // 0)/\(.spec.replicas)"})' --argjson d "$DEPLOYMENTS"
evaluar 2 "Jobs de la aplicación completos" "$(jq -r 'join(", ")' <<<"$JOBS_APLICACION") en Complete" OBJETOS_APLICACION "$ESTADOS"'
  estado("Job"; $j; completo)' --argjson j "$JOBS_APLICACION"
evaluar 2 "Jobs de la base completos" "$(jq -r 'keys | join(", ")' <<<"$JOBS_DATOS") en Complete" OBJETOS_DATOS "$ESTADOS"'
  estado("Job"; $j | keys; completo)' --argjson j "$JOBS_DATOS"

observar CERTIFICADOS k get certificates -n "$NS_APLICACION" -o json
evaluar 2 "certificados Ready" "al menos uno, todos Ready" CERTIFICADOS '
  [.items[] | {n: .metadata.name, r: (first(.status.conditions[]? | select(.type == "Ready") | .status) // "sin condición")}] as $c
  | (if ($c | length) > 0 and all($c[]; .r == "True") then "OK" else "FALLO" end) + "\t"
    + (if ($c | length) == 0 then "ningún Certificate" else ($c | map("\(.n) Ready \(.r)") | join(", ")) end)'
evaluar 2 "certificados del emisor de la sesión" "$EMISOR" CERTIFICADOS '
  [.items[] | {n: .metadata.name, e: (.spec.issuerRef.name // "sin emisor")}] as $c
  | (if ($c | length) > 0 and all($c[]; .e == $emisor) then "OK" else "FALLO" end) + "\t"
    + (if ($c | length) == 0 then "ningún Certificate" else ($c | map("\(.n): \(.e)") | join(", ")) end)' --arg emisor "$EMISOR"

observar GATEWAYS_JSON k get gateways.gateway.networking.k8s.io -n "$NS_APLICACION" -o json
evaluar 2 "listener https del Gateway Programmed" "$(jq -r 'join(", ")' <<<"$GATEWAYS"): listener https Programmed" GATEWAYS_JSON "$ESTADOS"'
  estado("Gateway"; $g;
    (first(.status.listeners[]? | select(.name == "https") | .conditions[]? | select(.type == "Programmed") | .status) // "sin condición") as $p
    | {ok: ($p == "True"), t: "\(.metadata.name): https Programmed \($p)"})' --argjson g "$GATEWAYS"

# ---------- 3. Versiones ----------
# shellcheck disable=SC2034  # evaluar lee la observación y su error por el nombre
if [ -n "${AKS_JSON:-}" ] && [ -n "${NODOS_JSON:-}" ]; then
  KUBERNETES_JSON=$(jq -cn --argjson a "$AKS_JSON" --argjson n "$NODOS_JSON" '{a: $a, n: $n}' 2>/dev/null)
  KUBERNETES_JSON_ERROR=""
else
  KUBERNETES_JSON=""
  KUBERNETES_JSON_ERROR=$(printf '%s\n' "${AKS_JSON_ERROR:-}" "${NODOS_JSON_ERROR:-}" | grep -v '^$' | paste -sd ';' | sed 's/;/; /g')
fi
evaluar 3 "Kubernetes en la versión declarada" "$V_KUBERNETES.x en el plano de control, el grupo de nodos y cada nodo, la misma en todos" \
  KUBERNETES_JSON '
  .a.currentKubernetesVersion as $cp
  | [.a.agentPoolProfiles[].currentOrchestratorVersion] as $grupos
  | [.n.items[].status.nodeInfo.kubeletVersion | ltrimstr("v")] as $nodos
  | (if ($nodos | length) > 0 and ($cp | type) == "string" and ($cp | startswith($v + "."))
        and all(($grupos + $nodos)[]; . == $cp) then "OK" else "FALLO" end)
    + "\tplano de control \($cp), grupo de nodos \($grupos | join(", ")), nodos \($nodos | join(", "))"' --arg v "$V_KUBERNETES"
evaluar 3 "parche de Kubernetes" "no declarado" AKS_JSON '"DATO\t\(.currentKubernetesVersion)"'
evaluar 3 "imagen de los nodos" "no declarada" AKS_JSON '"DATO\t\([.agentPoolProfiles[].nodeImageVersion] | unique | join(", "))"'
evaluar 3 "canales de actualización del clúster" "no declarados" AKS_JSON '"DATO\t\(.autoUpgradeProfile // {} | tojson)"'

evaluar 3 "PostgreSQL en la versión declarada" "$V_POSTGRESQL" PG_JSON '
  (if .version == $v then "OK" else "FALLO" end) + "\t\(.version)"' --arg v "$V_POSTGRESQL"
evaluar 3 "versiones del servidor PostgreSQL" "no declaradas salvo la mayor" PG_JSON '
  "DATO\t\(to_entries | map(select(.key | test("version"; "i"))) | from_entries | tojson)"'

evaluar 3 "Envoy Gateway en la versión declarada" "imagen del controlador (…/gateway) con la etiqueta $V_ENVOY" ENVOY_JSON "$IMAGENES"'
  [corriendo[] | .spec.containers[].image | select(repositorio | endswith("/gateway"))] | unique as $c
  | (if ($c | length) > 0 and all($c[]; etiqueta == $v) then "OK" else "FALLO" end) + "\t"
    + (if ($c | length) == 0 then "ningún pod en marcha con la imagen del controlador" else ($c | join(", ")) end)' --arg v "$V_ENVOY"
evaluar 3 "imágenes de $NS_ENVOY" "no declaradas salvo la del controlador" ENVOY_JSON "$IMAGENES"'"DATO\t" + (corriendo | digests)'

observar CERT_MANAGER_JSON k get pods -n "$NS_CERT_MANAGER" -o json
evaluar 3 "cert-manager en la versión declarada" "todas sus imágenes con la etiqueta $V_CERT_MANAGER" CERT_MANAGER_JSON "$IMAGENES"'
  [corriendo[] | .spec.containers[].image] | unique as $c
  | (if ($c | length) > 0 and all($c[]; etiqueta == $v) then "OK" else "FALLO" end) + "\t"
    + (if ($c | length) == 0 then "ningún pod en marcha" else ($c | join(", ")) end)' --arg v "$V_CERT_MANAGER"
evaluar 3 "imágenes de $NS_CERT_MANAGER" "digests no declarados" CERT_MANAGER_JSON "$IMAGENES"'"DATO\t" + (corriendo | digests)'

# Los pods de los Jobs de la base: el Job los etiqueta con su nombre
POR_JOB='def job: (.metadata.labels // {}) | (.["batch.kubernetes.io/job-name"] // .["job-name"]);'
evaluar 3 "imagen del cliente de PostgreSQL" "$(jq -r 'to_entries | map("\(.key): \(.value)") | join("; ")' <<<"$JOBS_DATOS")" \
  OBJETOS_DATOS "$POR_JOB"'
  [.items[] | select(.kind == "Pod" and job != null) | {j: job, i: [.spec.containers[].image]}] as $p
  | [$jobs | to_entries[] | .key as $j | .value as $img | [$p[] | select(.j == $j) | .i[]] as $i
     | {ok: (($i | length) > 0 and all($i[]; . == $img)),
        t: "\($j): \(if ($i | length) == 0 then "sin pods" else ($i | unique | join(", ")) end)"}]
  | (if all(.[]; .ok) then "OK" else "FALLO" end) + "\t" + (map(.t) | join("; "))' --argjson jobs "$JOBS_DATOS"
evaluar 3 "digests del cliente de PostgreSQL" "no declarados: la etiqueta es la de la versión mayor" OBJETOS_DATOS "$POR_JOB$IMAGENES"'
  "DATO\t" + ([.items[] | select(.kind == "Pod" and job != null)] | digests)'

evaluar 3 "imágenes de la aplicación con la etiqueta de la sesión" "$ACR/<repositorio>:$TAG en todos los Deployments y Jobs" \
  OBJETOS_APLICACION '
  [.items[] | select(.kind == "Deployment" or .kind == "Job") | .spec.template.spec.containers[].image] | unique as $i
  | (if ($i | length) > 0 and all($i[]; startswith($acr + "/") and endswith(":" + $tag)) then "OK" else "FALLO" end) + "\t"
    + (if ($i | length) == 0 then "ningún Deployment ni Job" else ($i | join(", ")) end)' --arg acr "$ACR" --arg tag "$TAG"
# Digest de la etiqueta en el ACR para cada repositorio de los Deployments, y el de cada pod en marcha
DIGESTS_JSON=""
DIGESTS_JSON_ERROR=${OBJETOS_APLICACION_ERROR:-}
# shellcheck disable=SC2034  # evaluar lee la observación por el nombre
if [ -n "${OBJETOS_APLICACION:-}" ]; then
  digests='{}'
  while IFS= read -r repositorio; do
    if observar ACR_IMAGEN az acr repository show -n "${ACR%%.*}" --image "$repositorio:$TAG" -o json; then
      digests=$(jq -c --arg r "$repositorio" --argjson i "$ACR_IMAGEN" '. + {($r): $i.digest}' <<<"$digests")
    else
      DIGESTS_JSON_ERROR="$repositorio:$TAG en el ACR: $ACR_IMAGEN_ERROR"
      break
    fi
  done < <(jq -r --arg acr "$ACR" '[.items[] | select(.kind == "Deployment") | .spec.template.spec.containers[].image
           | select(startswith($acr + "/")) | ltrimstr($acr + "/") | sub(":[^:/]+$"; "")] | unique[]' <<<"$OBJETOS_APLICACION")
  if [ -z "$DIGESTS_JSON_ERROR" ]; then
    DIGESTS_JSON=$(jq -cn --argjson o "$OBJETOS_APLICACION" --argjson d "$digests" '{o: $o, d: $d}')
  fi
fi
evaluar 3 "pods de la aplicación con los digests de la etiqueta" "el digest de $TAG en el ACR para cada repositorio" DIGESTS_JSON '
  .d as $d
  | [.o.items[] | select(.kind == "Pod" and .status.phase == "Running" and .metadata.deletionTimestamp == null)
     | .status.containerStatuses[]
     | {r: (.image | ltrimstr($acr + "/") | sub(":[^:/]+$"; "")), d: (.imageID | sub("^.*@"; ""))}
     | . + {ok: ($d[.r] != null and $d[.r] == .d)}] as $p
  | (if ($p | length) > 0 and all($p[]; .ok) then "OK" else "FALLO" end) + "\t"
    + (if ($p | length) == 0 then "ningún pod en marcha"
       else ($p | map("\(.r) \(.d)" + (if .ok then "" else " (en el ACR: \($d[.r] // "sin el repositorio"))" end)) | unique | join(", ")) end)' \
  --arg acr "$ACR"

# ---------- 4. Conectividad ----------
# Registro A en la zona autoritativa. El id de la zona está en el estado de la aplicación, en el
# registro que crea: así no hace falta la capa base inicializada
que_dns="registro A de $HOST en la zona autoritativa"
dns_error=""
if observar REGISTRO_A terraform -chdir="$APLICACION" state show -no-color module.publicacion.aws_route53_record.host; then
  zona=$(sed -n 's/^ *zone_id *= *"\([^"]*\)".*/\1/p' <<<"$REGISTRO_A" | head -n 1)
  if [ -z "$zona" ]; then
    dns_error="el estado no tiene el zone_id del registro"
  elif observar ZONA_JSON aws route53 get-hosted-zone --id "$zona" --output json; then
    ns_zona=$(jq -r '.DelegationSet.NameServers[0] // empty' <<<"$ZONA_JSON" 2>/dev/null)
    [ -n "$ns_zona" ] || dns_error="la zona $zona no tiene servidores de nombres"
  else
    dns_error="zona $zona: $ZONA_JSON_ERROR"
  fi
else
  dns_error="registro en el estado de la aplicación: $REGISTRO_A_ERROR"
fi
if [ -n "$dns_error" ]; then
  informe 4 "NO VERIFICADO" "$que_dns" "$GATEWAY_IP" "no se pudo observar: $dns_error"
elif respuesta=$(dig +short +time=5 +tries=2 "@$ns_zona" "$HOST" A 2>"$T/error"); then
  a=$(grep -v -e '^;' -e '^$' <<<"$respuesta" | sort | tr '\n' ' ' | sed 's/ $//')
  if [ "$a" = "$GATEWAY_IP" ]; then
    informe 4 OK "$que_dns" "$GATEWAY_IP" "$a (servidor $ns_zona)"
  else
    informe 4 FALLO "$que_dns" "$GATEWAY_IP" "${a:-sin registro A} (servidor $ns_zona)"
  fi
else
  informe 4 "NO VERIFICADO" "$que_dns" "$GATEWAY_IP" "dig a $ns_zona no responde: $(una_linea "$respuesta $(cat "$T/error")" | cut -c1-200)"
fi

evaluar 4 "Service LoadBalancer con la IP del Gateway" "$GATEWAY_IP" ENVOY_JSON '
  [.items[] | select(.kind == "Service" and .spec.type == "LoadBalancer") | .status.loadBalancer.ingress[]?.ip] as $ips
  | (if any($ips[]; . == $ip) then "OK" else "FALLO" end) + "\t"
    + (if ($ips | length) == 0 then "ningún Service LoadBalancer con IP" else ($ips | join(", ")) end)' --arg ip "$GATEWAY_IP"
evaluar 4 "IP del Gateway en el grupo de nodos" "una IP pública de ${MC_RG:-el grupo de nodos} con la dirección $GATEWAY_IP" IPS_NODOS '
  [.[] | select(.ipAddress == $ip) | .name] as $n
  | (if ($n | length) == 1 then "OK" else "FALLO" end) + "\t" + (if ($n | length) == 0 then "ninguna" else ($n | join(", ")) end)' \
  --arg ip "$GATEWAY_IP"

observar REDIRECCION curl -sS -o /dev/null --max-time 10 -w '%{http_code} %{redirect_url}' "http://$HOST/"
evaluar 4 "redirección de HTTP a HTTPS" "301 https://$HOST/" REDIRECCION '
  rtrimstr("\n") as $r | (if $r == $e then "OK" else "FALLO" end) + "\t\($r)"' -R -s --arg e "301 https://$HOST/"

# El admin no se publica: /admin/ llega al frontend. Como el criterio, el certificado solo se
# verifica con letsencrypt-prod
opciones_curl=(-sS --max-time 10 -o "$T/admin" -w '%{http_code}')
if [ "$EMISOR" != letsencrypt-prod ]; then opciones_curl+=(--insecure); fi
que_admin="admin no publicado"
if observar ADMIN curl "${opciones_curl[@]}" "https://$HOST/admin/"; then
  if grep -q Django "$T/admin"; then
    informe 4 FALLO "$que_admin" "https://$HOST/admin/ sin el admin de Django" "responde $ADMIN con el admin de Django"
  else
    informe 4 OK "$que_admin" "https://$HOST/admin/ sin el admin de Django" "responde $ADMIN sin el admin de Django"
  fi
else
  informe 4 "NO VERIFICADO" "$que_admin" "https://$HOST/admin/ sin el admin de Django" "no se pudo observar: $ADMIN_ERROR"
fi

evaluar 4 "PostgreSQL sin acceso público" "publicNetworkAccess Disabled" PG_JSON '
  (if .network.publicNetworkAccess == "Disabled" then "OK" else "FALLO" end) + "\tpublicNetworkAccess \(.network.publicNetworkAccess)"'

observar REGLAS az network nsg rule list -g "$RG" --nsg-name "nsg-$SUBRED_PG" -o json
evaluar 4 "NSG de la base: 5432 desde la subred del clúster" "regla de entrada Allow al 5432 desde $SUBRED_AKS" REGLAS '
  [.[] | select(.direction == "Inbound" and .access == "Allow" and .destinationPortRange == "5432" and .sourceAddressPrefix == $s) | .name] as $r
  | if ($r | length) > 0 then "OK\t" + ($r | join(", ")) else "FALLO\tninguna regla" end' --arg s "$SUBRED_AKS"
evaluar 4 "NSG de la base: resto de la VNet denegado" "regla de entrada Deny desde VirtualNetwork" REGLAS '
  [.[] | select(.direction == "Inbound" and .access == "Deny" and .sourceAddressPrefix == "VirtualNetwork") | .name] as $r
  | if ($r | length) > 0 then "OK\t" + ($r | join(", ")) else "FALLO\tninguna regla" end'

observar ENLACES az network private-dns link vnet list -g "$RG" -z "$ZONA_PG" -o json
evaluar 4 "zona DNS privada enlazada a la VNet" "al menos un enlace de $ZONA_PG" ENLACES '
  [.[] | .name] as $e | if ($e | length) > 0 then "OK\t" + ($e | join(", ")) else "FALLO\tningún enlace" end'

que_ips="IP de los nodos en $SUBRED_AKS"
if [ -z "${NODOS_JSON:-}" ]; then
  informe 4 "NO VERIFICADO" "$que_ips" "todas dentro de $SUBRED_AKS" "no se pudo observar: ${NODOS_JSON_ERROR:-sin salida}"
else
  mapfile -t ips < <(jq -r '.items[].status.addresses[]? | select(.type == "InternalIP") | .address' <<<"$NODOS_JSON" 2>/dev/null)
  if [ "${#ips[@]}" -eq 0 ]; then
    informe 4 FALLO "$que_ips" "todas dentro de $SUBRED_AKS" "ningún nodo con InternalIP"
  elif python3 -c 'import ipaddress, sys
red = ipaddress.ip_network(sys.argv[1])
sys.exit(0 if all(ipaddress.ip_address(i) in red for i in sys.argv[2:]) else 1)' "$SUBRED_AKS" "${ips[@]}" 2>/dev/null; then
    informe 4 OK "$que_ips" "todas dentro de $SUBRED_AKS" "${ips[*]}"
  else
    informe 4 FALLO "$que_ips" "todas dentro de $SUBRED_AKS" "${ips[*]}"
  fi
fi

# ---------- 5. Funcionamiento ----------
opciones_funcional=()
if [ "$EMISOR" != letsencrypt-prod ]; then opciones_funcional+=(--inseguro); fi
bash "$RAIZ/scripts/verificar-funcional.sh" "${opciones_funcional[@]}" "$URL" "$T/conteos.json" > "$T/funcional.out" 2> "$T/funcional.err"
codigo_funcional=$?
nombres_funcional=("" disponibilidad "consulta filtrada" "datos persistidos")
esperados_funcional=("" "200 con la lista de grupos musculares" "en cada grupo, sus exercise_count ejercicios, todos con ese grupo"
                     "los exercise_count de la salida conteos")
for c in 1 2 3; do
  linea=$(grep -m 1 -E "^(OK|FALLO) +\[$c\] " "$T/funcional.out")
  if [ "$codigo_funcional" -eq 4 ] || [ -z "$linea" ]; then
    informe 5 "NO VERIFICADO" "${nombres_funcional[$c]}" "${esperados_funcional[$c]}" \
      "verificar-funcional.sh no lo comprobó (código $codigo_funcional): $(una_linea "$(cat "$T/funcional.err")" | cut -c1-200)"
  else
    informe 5 "${linea%% *}" "${nombres_funcional[$c]}" "${esperados_funcional[$c]}" "$(sed -E 's/^(OK|FALLO) +\[[0-9]\] //' <<<"$linea")"
  fi
done

# ---------- Resultado ----------
echo
con_fallo=()
for n in 1 2 3 4 5; do
  ok=${cuenta["$n OK"]:-0}; fallos=${cuenta["$n FALLO"]:-0}; nv=${cuenta["$n NO VERIFICADO"]:-0}; datos=${cuenta["$n DATO"]:-0}
  if [ "$fallos" -gt 0 ]; then resultado=FALLO; con_fallo+=("$n")
  elif [ "$nv" -gt 0 ]; then resultado="NO VERIFICADO"
  else resultado=OK; fi
  resumen="OK: $ok, FALLO: $fallos, NO VERIFICADO: $nv, DATO: $datos"
  echo "RESULTADO [$n] ${DIMENSIONES[$((n - 1))]}: $resultado ($resumen)"
  fila "$n" "resultado de la dimensión" "$resultado" "todas OK" "$resumen"
done
if [ "$codigo" -ne 0 ]; then
  printf -v lista '%s, ' "${con_fallo[@]}"
  echo "RESULTADO: falla la dimensión $codigo (código de salida $codigo; dimensiones con FALLO: ${lista%, }; sin verificar: $sin_verificar; registro: $REGISTRO)."
elif [ "$sin_verificar" -gt 0 ]; then
  codigo=6
  echo "RESULTADO: ninguna dimensión falla, pero hay comprobaciones sin verificar (código de salida 6; sin verificar: $sin_verificar; registro: $REGISTRO)."
else
  echo "RESULTADO: $ENTORNO es equivalente a su declaración en las cinco dimensiones (registro: $REGISTRO)."
fi
exit "$codigo"
