#!/usr/bin/env bash
# Barridos de la destrucción de la infraestructura de la recuperación: lo que EKS y el CNI de sus nodos
# crean en la VPC sin que Terraform lo gestione, y que a veces dejan. Lo llaman los dos terraform_data
# de cluster.tf al destruirse, cada uno en su punto del orden de destrucción:
#   interfaces  después del grupo de nodos y antes del clúster. El CNI crea sus propias interfaces de
#               red en los nodos. Cuando suelta una (al borrarse los pods), el borrado puede llegar antes
#               de que acabe la desconexión: la interfaz queda available y sin dueño, porque
#               deleteOnTermination era de la conexión. Impide borrar la subred y retiene el grupo de
#               seguridad del clúster, que EKS ya no podrá borrar. Con los nodos terminados, toda
#               interfaz available del CNI de este clúster en esta VPC es huérfana; las que siguen
#               in-use son de una instancia que termina, y las borra EC2.
#   grupo       después del clúster y antes de la VPC. EKS borra el grupo de seguridad que creó con el
#               clúster, pero solo lo intenta unos minutos: si algo lo retiene, lo deja.
# Solo toca lo que lleva las marcas que ponen el CNI o EKS, comprobadas en cada respuesta además de en
# el filtro de la consulta: una respuesta con algo de más no hace borrar nada ajeno.
# Repite hasta que no queda nada suyo, y la última vuelta solo comprueba. Si al final queda algo,
# falla con lo que queda y, para el grupo, con lo que lo retiene: la destrucción se para ahí con el
# motivo, en vez de esperar sin él en la subred o en la VPC.
#
# Uso: barrido.sh interfaces|grupo
# Variables de entorno, ninguna sensible: REGION, VPC y CLUSTER (las pone el terraform_data);
# BARRIDO_VUELTAS (20) y BARRIDO_ESPERA_S (15), unos 5 minutos en total.
# Requisitos: bash, aws v2 con sesión y jq.
# Código de salida: 0 si no queda nada suyo; 1 si queda algo al acabar las vueltas o falla una
# consulta; 2 si la entrada no es válida o falta una herramienta, y entonces no se consulta nada.
#
# Los programas de jq llevan $ literales, sus variables: van entre comillas simples a propósito (SC2016)
# shellcheck disable=SC2016
set -uo pipefail
export AWS_PAGER=""

uso() { echo "BARRIDO: ERROR: $*" >&2; exit 2; }

[ $# -eq 1 ] || uso "uso: $0 interfaces|grupo"
modo=$1
case "$modo" in
  interfaces | grupo) ;;
  *) uso "modo desconocido: $modo (interfaces o grupo)" ;;
esac
for v in REGION VPC CLUSTER; do
  [ -n "${!v:-}" ] || uso "falta la variable $v"
done
vueltas=${BARRIDO_VUELTAS:-20}
espera=${BARRIDO_ESPERA_S:-15}
[[ "$vueltas" =~ ^[1-9][0-9]*$ ]] || uso "BARRIDO_VUELTAS no es un entero positivo: $vueltas"
[[ "$espera" =~ ^[0-9]+$ ]] || uso "BARRIDO_ESPERA_S no es un entero: $espera"
for h in aws jq; do
  command -v "$h" >/dev/null 2>&1 || uso "falta la herramienta $h"
done

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

aviso() { echo "BARRIDO ($modo): $*"; }
# El código de un error de la CLI: «An error occurred (<código>) when calling …»
codigo_error() { grep -oE 'An error occurred \([A-Za-z0-9.]+\)' "$1" | head -n 1 | sed -E 's/.*\((.*)\)/\1/'; }

# Las marcas, como funciones de jq sobre cada elemento de la respuesta
MARCAS_INTERFAZ='def propia: .VpcId == $vpc and any(.TagSet[]?; .Key == "cluster.k8s.amazonaws.com/name" and .Value == $c) and any(.TagSet[]?; .Key == "eks:eni:owner" and .Value == "amazon-vpc-cni");'
MARCAS_GRUPO='def propio: .VpcId == $vpc and (.GroupName | startswith("eks-cluster-sg-" + $c + "-")) and any(.Tags[]?; .Key == "kubernetes.io/cluster/" + $c and .Value == "owned");'

consulta_fallida() {  # qué
  aviso "ERROR: falló la consulta de $1: $(tail -n 1 "$tmp/error")"
  exit 1
}
quedan() {  # lo que queda
  aviso "ERROR: tras $vueltas vueltas quedan $1"
  exit 1
}

# ---- Interfaces del CNI ----
consultar_interfaces() {
  aws ec2 describe-network-interfaces --region "$REGION" --output json --filters \
    "Name=vpc-id,Values=$VPC" \
    "Name=tag:cluster.k8s.amazonaws.com/name,Values=$CLUSTER" \
    "Name=tag:eks:eni:owner,Values=amazon-vpc-cni" </dev/null
}
# id<tab>estado de las propias, y el id de las que la consulta devolvió de más
propias_interfaces() {
  jq -r --arg vpc "$VPC" --arg c "$CLUSTER" "$MARCAS_INTERFAZ"' .NetworkInterfaces[] | select(propia) | [.NetworkInterfaceId, .Status] | @tsv'
}
ajenas_interfaces() {
  jq -r --arg vpc "$VPC" --arg c "$CLUSTER" "$MARCAS_INTERFAZ"' .NetworkInterfaces[] | select(propia | not) | .NetworkInterfaceId'
}
borrable_interfaz() {  # estado
  [ "$1" = available ]
}

barrer_interfaces() {
  local vuelta json lista id estado
  for vuelta in $(seq 1 "$vueltas"); do
    json=$(consultar_interfaces 2>"$tmp/error") || consulta_fallida "las interfaces de red"
    lista=$(propias_interfaces <<<"$json")
    while read -r id; do
      [ -z "$id" ] || aviso "no se toca $id: no lleva las marcas del CNI de $CLUSTER en $VPC"
    done < <(ajenas_interfaces <<<"$json")
    if [ -z "$lista" ]; then
      aviso "no queda ninguna interfaz del CNI de $CLUSTER en $VPC"
      return 0
    fi
    if [ "$vuelta" -eq "$vueltas" ]; then
      quedan "interfaces del CNI: $(tr '\t' ' ' <<<"$lista" | paste -sd, - | sed 's/,/, /g')"
    fi
    while IFS=$'\t' read -r id estado; do
      if borrable_interfaz "$estado"; then
        if aws ec2 delete-network-interface --region "$REGION" --network-interface-id "$id" >/dev/null 2>"$tmp/error" </dev/null; then
          aviso "borrada la interfaz huérfana $id"
        else
          aviso "no se pudo borrar $id ($(codigo_error "$tmp/error")): se reintenta"
        fi
      else
        aviso "$id está $estado: se espera a que EC2 la borre con su instancia"
      fi
    done <<<"$lista"
    sleep "$espera"
  done
}

# ---- Grupo de seguridad del clúster ----
consultar_grupos() {
  aws ec2 describe-security-groups --region "$REGION" --output json --filters \
    "Name=vpc-id,Values=$VPC" \
    "Name=tag:kubernetes.io/cluster/$CLUSTER,Values=owned" \
    "Name=group-name,Values=eks-cluster-sg-$CLUSTER-*" </dev/null
}
propios_grupos() {
  jq -r --arg vpc "$VPC" --arg c "$CLUSTER" "$MARCAS_GRUPO"' .SecurityGroups[] | select(propio) | .GroupId'
}
ajenos_grupos() {
  jq -r --arg vpc "$VPC" --arg c "$CLUSTER" "$MARCAS_GRUPO"' .SecurityGroups[] | select(propio | not) | .GroupId'
}
# Lo que retiene un grupo: las interfaces que lo usan y los grupos con reglas que lo nombran
retienen() {  # grupo
  local json f
  if json=$(aws ec2 describe-network-interfaces --region "$REGION" --output json \
              --filters "Name=group-id,Values=$1" 2>"$tmp/error" </dev/null); then
    jq -r '.NetworkInterfaces[] | "  interfaz \(.NetworkInterfaceId) (\(.Status), \(.Description // "sin descripción"))"' <<<"$json"
  else
    echo "  no se pudieron consultar las interfaces que lo usan: $(tail -n 1 "$tmp/error")"
  fi
  for f in ip-permission.group-id egress.ip-permission.group-id; do
    if json=$(aws ec2 describe-security-groups --region "$REGION" --output json \
                --filters "Name=$f,Values=$1" 2>"$tmp/error" </dev/null); then
      jq -r '.SecurityGroups[] | "  regla del grupo \(.GroupId) (\(.GroupName))"' <<<"$json"
    else
      echo "  no se pudieron consultar los grupos que lo nombran ($f): $(tail -n 1 "$tmp/error")"
    fi
  done
}

barrer_grupo() {
  local vuelta json lista g codigo
  for vuelta in $(seq 1 "$vueltas"); do
    json=$(consultar_grupos 2>"$tmp/error") || consulta_fallida "los grupos de seguridad"
    lista=$(propios_grupos <<<"$json")
    while read -r g; do
      [ -z "$g" ] || aviso "no se toca $g: no es el grupo de seguridad de EKS de $CLUSTER en $VPC"
    done < <(ajenos_grupos <<<"$json")
    if [ -z "$lista" ]; then
      aviso "no queda el grupo de seguridad de EKS de $CLUSTER en $VPC"
      return 0
    fi
    if [ "$vuelta" -eq "$vueltas" ]; then
      while read -r g; do
        aviso "lo que retiene $g:"
        retienen "$g"
      done <<<"$lista"
      quedan "grupos de seguridad de EKS: $(paste -sd, - <<<"$lista" | sed 's/,/, /g')"
    fi
    while read -r g; do
      if aws ec2 delete-security-group --region "$REGION" --group-id "$g" >/dev/null 2>"$tmp/error" </dev/null; then
        aviso "borrado el grupo de seguridad $g"
      else
        codigo=$(codigo_error "$tmp/error")
        case "$codigo" in
          InvalidGroup.NotFound) aviso "$g ya no existe: lo ha borrado EKS" ;;
          DependencyViolation) aviso "$g está retenido (DependencyViolation): se reintenta" ;;
          *) aviso "no se pudo borrar $g (${codigo:-sin código}): se reintenta" ;;
        esac
      fi
    done <<<"$lista"
    sleep "$espera"
  done
}

case "$modo" in
  interfaces) barrer_interfaces ;;
  grupo) barrer_grupo ;;
esac
