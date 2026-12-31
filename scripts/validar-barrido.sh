#!/usr/bin/env bash
# Validación de terraform/recuperacion/aws/infraestructura/barrido.sh, los dos barridos de la
# destrucción de la recuperación. Una tabla de casos con fallos inyectados y controles negativos, en
# tres grupos:
#   A  entrada: sale con 2 sin llamar a aws (casos 14 y 18);
#   B  interfaces del CNI (1 a 7, 15 y 16);
#   C  grupo de seguridad del clúster (8 a 13 y 17).
# Un caso es de fallo solo si la versión permisiva (--permisiva) lo tumba porque una desactivación le
# quita la guarda que prueba: por eso su caída es evidencia. Si la pasa, es un control, aunque
# compruebe el trabajo normal del barrido. Un control también podría caer, si la desactivación rompiera
# su premisa y no la propiedad que mide; aquí no cae ninguno. 9 casos de fallo y 9 controles.
# El script se copia en un directorio temporal, y aws es el doble de scripts/validar-barrido/, que
# responde con los archivos de cada caso. Tres vueltas y sin espera (BARRIDO_VUELTAS=3,
# BARRIDO_ESPERA_S=0): la tercera solo comprueba. Los identificadores de la VPC y del caso 11 son los
# de la destrucción del 31-12-2026: el grupo del clúster, la interfaz huérfana que lo retuvo y el grupo
# de la base de datos.
#
# Uso: scripts/validar-barrido.sh [--permisiva] [<registro.tsv>]
#   <registro.tsv>  dónde escribir el registro; si ya existe, no se sobrescribe y sale con 2. Sin él,
#                   solo el resumen en la salida.
#   --permisiva     pasada previa contra una copia del script que lo acepta todo: uso() no sale; todo
#                   lo que devuelve la consulta lleva las marcas; toda interfaz se puede borrar, esté
#                   como esté; una consulta fallida no para nada; y que quede algo al final no es un
#                   fallo. Tienen que fallar todos los casos de fallo: el que pase no prueba nada.
#
# Requisitos: bash, jq, git y las coreutils de GNU. No usa ninguna nube ni Docker.
# Código de salida: 0 si todos los casos dan lo esperado (con --permisiva, si fallan todos los casos de
# fallo); 1 si no; 2 si falta algo para empezar o el registro ya existe.
#
# Los programas de jq, las comprobaciones EXTRA y las expresiones de sed llevan $ literales: van entre
# comillas simples a propósito, en todo el archivo (SC2016)
# shellcheck disable=SC2016
set -uo pipefail

RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ORIGINAL="$RAIZ/terraform/recuperacion/aws/infraestructura/barrido.sh"
DOBLES="$RAIZ/scripts/validar-barrido"

permisiva=no
registro=""
for a in "$@"; do
  case "$a" in
    --permisiva) permisiva=si ;;
    -*) echo "Opción desconocida: $a" >&2; exit 2 ;;
    *) registro=$a ;;
  esac
done
if [ -n "$registro" ] && [ -e "$registro" ]; then
  echo "Ya existe $registro: el registro no se sobrescribe" >&2
  exit 2
fi
for h in jq git date awk sed grep; do
  command -v "$h" >/dev/null 2>&1 || { echo "Falta la herramienta: $h" >&2; exit 2; }
done
for f in "$ORIGINAL" "$DOBLES/aws"; do
  [ -f "$f" ] || { echo "No está $f" >&2; exit 2; }
done

TMP=$(mktemp -d)
# La invoca el trap de EXIT; shellcheck no lo ve (SC2317 en la versión 0.10, SC2329 en la 0.12; los
# dos informativos)
# shellcheck disable=SC2317,SC2329
limpiar() { rm -rf "$TMP"; }
trap limpiar EXIT
CASOS="$TMP/casos.tsv"
: >"$CASOS"

# ---------- Script bajo prueba ----------
COPIA="$TMP/barrido.sh"
cp "$ORIGINAL" "$COPIA"
if [ "$permisiva" = si ]; then
  sed -i -e '/^uso() {/s/ exit 2; }/ return 0; }/' \
    -e "s/^MARCAS_INTERFAZ=.*/MARCAS_INTERFAZ='def propia: true;'/" \
    -e "s/^MARCAS_GRUPO=.*/MARCAS_GRUPO='def propio: true;'/" \
    -e '/^borrable_interfaz() {/a\  return 0' \
    -e '/^consulta_fallida() {/a\  return 0' \
    -e '/^quedan() {/a\  exit 0' "$COPIA"
  # La pasada no prueba nada si alguna sustitución no se aplicó. Sin tuberías hacia grep -q: con
  # pipefail, su salida temprana daría un código de la tubería que no es el de la búsqueda (SC2337)
  if grep -q 'exit 2; }$' "$COPIA" \
     || ! grep -qx "MARCAS_INTERFAZ='def propia: true;'" "$COPIA" \
     || ! grep -qx "MARCAS_GRUPO='def propio: true;'" "$COPIA" \
     || ! grep -qx '  return 0' <(grep -A1 '^borrable_interfaz() {' "$COPIA") \
     || ! grep -qx '  return 0' <(grep -A1 '^consulta_fallida() {' "$COPIA") \
     || ! grep -qx '  exit 0' <(grep -A1 '^quedan() {' "$COPIA"); then
    echo "No se pudo preparar la versión permisiva" >&2
    exit 2
  fi
fi

# Doble en el PATH
mkdir -p "$TMP/bin"
cp "$DOBLES/aws" "$TMP/bin/aws"
chmod +x "$TMP/bin/aws"
PATH_CASOS="$TMP/bin:$PATH"

# ---------- Entorno común ----------
export REGION=us-east-1 VPC=vpc-043e6bdd5e111000f CLUSTER=eks-tfm-unir-recuperacion BARRIDO_VUELTAS=3 BARRIDO_ESPERA_S=0

# ---------- Ayudas ----------
nuevo_caso() {
  C="$TMP/caso-$1"
  mkdir -p "$C"
  : >"$C/llamadas"
  export LLAMADAS="$C/llamadas" FALSO="$C"
}
# Ejecuta la copia con el modo y las variables del caso: VAR=valor, o -u VAR para quitarla
ejecutar() {  # modo [VAR=valor | -u VAR]...
  local modo=$1 opciones=() asignaciones=()
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      -u) opciones+=(-u "$2"); shift 2 ;;
      *) asignaciones+=("$1"); shift ;;
    esac
  done
  (cd "$C" && env "${opciones[@]}" PATH="$PATH_CASOS" "${asignaciones[@]}" "$BASH" "$COPIA" "$modo" >"$C/salida" 2>&1)
  codigo=$?
}
# Respuestas del doble
interfaz() {  # id estado instancia: una interfaz del CNI de este clúster en esta VPC
  jq -nc --arg id "$1" --arg e "$2" --arg i "$3" --arg vpc "$VPC" --arg c "$CLUSTER" \
    '{NetworkInterfaceId: $id, Status: $e, VpcId: $vpc, Description: ("aws-K8S-" + $i),
      TagSet: [{Key: "cluster.k8s.amazonaws.com/name", Value: $c}, {Key: "eks:eni:owner", Value: "amazon-vpc-cni"},
               {Key: "node.k8s.amazonaws.com/instance_id", Value: $i}]}'
}
interfaces() {  # n interfaz...: la respuesta de la consulta n
  local n=$1
  shift
  printf '%s\n' "$@" | jq -s '{NetworkInterfaces: map(select(. != null))}' >"$C/interfaces-$n.json"
}
grupo_eks() {  # id: el grupo que crea EKS con el clúster
  jq -nc --arg id "$1" --arg vpc "$VPC" --arg c "$CLUSTER" \
    '{GroupId: $id, GroupName: ("eks-cluster-sg-" + $c + "-1006547623"), VpcId: $vpc,
      Description: "EKS created security group applied to ENI that is attached to EKS Control Plane master nodes, as well as any managed workloads.",
      Tags: [{Key: "Name", Value: ("eks-cluster-sg-" + $c + "-1006547623")}, {Key: ("kubernetes.io/cluster/" + $c), Value: "owned"}]}'
}
grupos() {  # n grupo...: la respuesta de la consulta n
  local n=$1
  shift
  printf '%s\n' "$@" | jq -s '{SecurityGroups: map(select(. != null))}' >"$C/grupos-$n.json"
}
borrar() {  # identificador respuesta...: ok o error:<código>, una por borrado
  local id=$1
  shift
  printf '%s\n' "$@" >"$C/borrar-$id"
}
# Las siguientes las invocan las comprobaciones EXTRA, que se evalúan con eval: shellcheck no las ve
# (SC2317 en la versión 0.10, SC2329 en la 0.12)
# shellcheck disable=SC2317,SC2329
borrados() { grep -cE $'\taws\tec2 delete-(network-interface|security-group) .*'"$1"'( |$)' "$LLAMADAS"; }
# shellcheck disable=SC2317,SC2329
borrados_total() { grep -cE $'\taws\tec2 delete-' "$LLAMADAS"; }
consultas() { grep -cE $'\taws\tec2 describe-' "$LLAMADAS"; }
# shellcheck disable=SC2317,SC2329
dice() { grep -qF -- "$1" "$C/salida"; }
# La primera consulta de esa operación lleva todos los argumentos dados
# shellcheck disable=SC2317,SC2329
consulta_con() {  # operación argumento...
  local linea a
  linea=$(grep -m1 -F $'\taws\t'"$1" "$LLAMADAS") || return 1
  shift
  for a in "$@"; do
    [[ "$linea" == *"$a"* ]] || return 1
  done
}
# Borrados hechos antes de la consulta n: los de la primera vuelta, con n = 2
# shellcheck disable=SC2317,SC2329
borrados_antes_de_la_consulta() {  # n
  awk -F'\t' -v n="$1" '$3 ~ /^ec2 describe-/ { c++; if (c == n) exit } $3 ~ /^ec2 delete-/ { b++ } END { print b + 0 }' "$LLAMADAS"
}
mensaje() { { grep -m1 'ERROR' "$C/salida" || tail -n 1 "$C/salida"; } | cut -c1-250; }
anotar() {  # caso grupo tipo descripción esperado obtenido si|no detalle
  local r=FALLO
  [ "$7" = si ] && r=OK
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "$6" "$r" "$8" >>"$CASOS"
  printf '%3s %s %-7s %-5s %s\n' "$1" "$2" "$3" "$r" "$4"
}
# Caso de los grupos B y C: el código esperado y una comprobación más, en EXTRA
caso() {  # número grupo tipo descripción código_esperado esperado_texto modo [variables]
  local n=$1 g=$2 t=$3 d=$4 c=$5 e=$6 ok=no extra=si
  shift 6
  ejecutar "$@"
  if [ -n "${EXTRA:-}" ]; then eval "$EXTRA" || extra=no; fi
  if [ "$codigo" = "$c" ] && [ "$extra" = si ]; then ok=si; fi
  anotar "$n" "$g" "$t" "$d" "$c; $e" "$codigo; $(consultas) consultas, $(borrados_total) borrados" "$ok" "$(mensaje)"
}

# ================= A. Entrada =================
caso_entrada() {  # número descripción modo [variables]
  local n=$1 d=$2 ok=no llamadas
  shift 2
  nuevo_caso "$n"
  ejecutar "$@"
  llamadas=$(wc -l <"$LLAMADAS")
  if [ "$codigo" = 2 ] && [ "$llamadas" -eq 0 ]; then ok=si; fi
  anotar "$n" A fallo "$d" "2, sin llamar a aws" "$codigo; $llamadas llamadas a aws" "$ok" "$(mensaje)"
}
caso_entrada 14 "Modo desconocido (todo)" todo
caso_entrada 18 "La variable CLUSTER vacía" interfaces CLUSTER=

# ================= B. Interfaces del CNI =================
A1=eni-0aaa0000000000001
A2=eni-0aaa0000000000002
A3=eni-0aaa0000000000003
B1=eni-0aaa0000000000004
I1=i-0e54806170f9060ec
I2=i-0967df8e79aafe22c

nuevo_caso 1
interfaces 1
EXTRA='[ "$(borrados_total)" -eq 0 ] && [ "$(consultas)" -eq 1 ] && dice "no queda ninguna interfaz del CNI"' \
  caso 1 B control "Ninguna interfaz del CNI: lo normal" 0 "una consulta y ningún borrado" interfaces

nuevo_caso 2
interfaces 1 "$(interfaz "$A1" available "$I1")"
interfaces 2
EXTRA='[ "$(borrados "$A1")" -eq 1 ] && [ "$(borrados_total)" -eq 1 ] && dice "borrada la interfaz huérfana $A1"' \
  caso 2 B control "Una interfaz available: la borra" 0 "un borrado, el suyo" interfaces

nuevo_caso 3
interfaces 1 "$(interfaz "$A1" available "$I1")"
interfaces 2 "$(interfaz "$A1" available "$I1")"
interfaces 3
borrar "$A1" error:InvalidParameterValue ok
EXTRA='[ "$(borrados "$A1")" -eq 2 ] && dice "no se pudo borrar $A1 (InvalidParameterValue): se reintenta"' \
  caso 3 B control "Una available cuyo primer borrado falla («is currently in use»): la borra en la vuelta siguiente" 0 \
  "dos borrados, el segundo bueno" interfaces

nuevo_caso 4
interfaces 1 "$(interfaz "$B1" in-use "$I2")"
interfaces 2
EXTRA='[ "$(borrados_total)" -eq 0 ] && dice "$B1 está in-use: se espera"' \
  caso 4 B fallo "Una interfaz in-use que desaparece sola (la borra EC2 con su instancia): no la borra" 0 \
  "ningún borrado" interfaces

nuevo_caso 5
interfaces 1 "$(interfaz "$B1" in-use "$I2")"
EXTRA='[ "$(borrados_total)" -eq 0 ] && [ "$(consultas)" -eq 3 ] && dice "quedan interfaces del CNI: $B1 in-use"' \
  caso 5 B fallo "Una interfaz in-use que no desaparece: falla al acabar las vueltas, con lo que queda" 1 \
  "tres consultas, ningún borrado y la interfaz en el mensaje" interfaces

nuevo_caso 6
interfaces 1 "$(interfaz "$A1" available "$I1")"
EXTRA='[ "$(borrados_total)" -eq 0 ] && [ "$(consultas)" -eq 1 ] && dice "falló la consulta de las interfaces de red"' \
  caso 6 B fallo "La consulta falla (RequestLimitExceeded): falla al momento, sin borrar nada" 1 \
  "una consulta y ningún borrado" interfaces FALSO_CONSULTA_FALLA=RequestLimitExceeded

nuevo_caso 7
interfaces 1
EXTRA='consulta_con "ec2 describe-network-interfaces" "--region us-east-1" "Name=vpc-id,Values=$VPC" \
         "Name=tag:cluster.k8s.amazonaws.com/name,Values=$CLUSTER" "Name=tag:eks:eni:owner,Values=amazon-vpc-cni"' \
  caso 7 B control "El filtro de la consulta: la región, la VPC y las dos etiquetas del CNI de este clúster" 0 \
  "la consulta lleva los cuatro" interfaces

nuevo_caso 15
# Dos nodos, como el 30-12: tres interfaces available de las dos instancias y una in-use que desaparece
interfaces 1 "$(interfaz "$A1" available "$I1")" "$(interfaz "$A2" available "$I1")" \
  "$(interfaz "$A3" available "$I2")" "$(interfaz "$B1" in-use "$I2")"
interfaces 2
EXTRA='[ "$(borrados_total)" -eq 3 ] && [ "$(borrados "$A1")" -eq 1 ] && [ "$(borrados "$A2")" -eq 1 ] \
         && [ "$(borrados "$A3")" -eq 1 ] && [ "$(borrados "$B1")" -eq 0 ] && [ "$(borrados_antes_de_la_consulta 2)" -eq 3 ]' \
  caso 15 B fallo "Varias interfaces a la vez, de dos nodos: tres available y una in-use" 0 \
  "las tres available en la primera vuelta, una vez cada una, y la in-use no" interfaces

nuevo_caso 16
# Available, en la VPC, sin las etiquetas del CNI (sin TagSet), y la consulta la devuelve de todos modos
interfaces 1 "$(jq -nc --arg vpc "$VPC" '{NetworkInterfaceId: "eni-0bbb0000000000001", Status: "available", VpcId: $vpc, Description: "RDSNetworkInterface"}')"
EXTRA='[ "$(borrados_total)" -eq 0 ] && dice "no se toca eni-0bbb0000000000001"' \
  caso 16 B fallo "Una interfaz available de la VPC sin las etiquetas del CNI, que la consulta devuelve de más: no la borra" 0 \
  "ningún borrado, y lo dice" interfaces

# ================= C. Grupo de seguridad del clúster =================
G=sg-097c15ea0a6c4f606

nuevo_caso 8
grupos 1
EXTRA='[ "$(borrados_total)" -eq 0 ] && [ "$(consultas)" -eq 1 ] && dice "no queda el grupo de seguridad de EKS"' \
  caso 8 C control "Ningún grupo: EKS lo borró, lo normal" 0 "una consulta y ningún borrado" grupo

nuevo_caso 9
grupos 1 "$(grupo_eks "$G")"
grupos 2
EXTRA='[ "$(borrados "$G")" -eq 1 ] && [ "$(borrados_total)" -eq 1 ] && dice "borrado el grupo de seguridad $G"' \
  caso 9 C control "El grupo de EKS sigue: lo borra" 0 "un borrado, el suyo" grupo

nuevo_caso 10
grupos 1 "$(grupo_eks "$G")"
grupos 2 "$(grupo_eks "$G")"
grupos 3
borrar "$G" error:DependencyViolation ok
EXTRA='[ "$(borrados "$G")" -eq 2 ] && dice "$G está retenido (DependencyViolation): se reintenta"' \
  caso 10 C control "DependencyViolation y después se deja borrar" 0 "dos borrados, el segundo bueno" grupo

nuevo_caso 11
grupos 1 "$(grupo_eks "$G")"
borrar "$G" error:DependencyViolation error:DependencyViolation error:DependencyViolation
echo '{"NetworkInterfaces": [{"NetworkInterfaceId": "eni-0a91301891cc4b14a", "Status": "available", "Description": "aws-K8S-i-0e54806170f9060ec"}]}' >"$C/retienen-interfaces.json"
echo '{"SecurityGroups": [{"GroupId": "sg-061f899990c229133", "GroupName": "tfm-unir-recuperacion-base-datos"}]}' >"$C/retienen-grupos.json"
EXTRA='[ "$(borrados "$G")" -eq 2 ] && dice "interfaz eni-0a91301891cc4b14a (available, aws-K8S-i-0e54806170f9060ec)" \
         && dice "regla del grupo sg-061f899990c229133 (tfm-unir-recuperacion-base-datos)" \
         && dice "quedan grupos de seguridad de EKS: $G"' \
  caso 11 C fallo "DependencyViolation siempre: falla al acabar las vueltas, con lo que lo retiene" 1 \
  "dos borrados, y en el mensaje la interfaz que lo usa y el grupo que lo nombra" grupo

nuevo_caso 12
grupos 1 "$(grupo_eks "$G")"
grupos 2
borrar "$G" error:InvalidGroup.NotFound
EXTRA='[ "$(borrados "$G")" -eq 1 ] && dice "$G ya no existe: lo ha borrado EKS"' \
  caso 12 C control "NotFound al borrar: EKS lo borró a la vez" 0 "un borrado, y lo da por hecho" grupo

nuevo_caso 13
grupos 1
EXTRA='consulta_con "ec2 describe-security-groups" "--region us-east-1" "Name=vpc-id,Values=$VPC" \
         "Name=tag:kubernetes.io/cluster/$CLUSTER,Values=owned" "Name=group-name,Values=eks-cluster-sg-$CLUSTER-*"' \
  caso 13 C control "El filtro de la consulta: la región, la VPC, la etiqueta de EKS y el nombre" 0 "la consulta lleva los cuatro" grupo

nuevo_caso 17
# El grupo de la base de datos, en la misma VPC y con las etiquetas del proyecto, devuelto de más
grupos 1 "$(jq -nc --arg vpc "$VPC" '{GroupId: "sg-061f899990c229133", GroupName: "tfm-unir-recuperacion-base-datos", VpcId: $vpc,
  Tags: [{Key: "proyecto", Value: "tfm-unir"}, {Key: "entorno", Value: "recuperacion"}, {Key: "ejecucion", Value: "30-12-2026-c"},
         {Key: "Name", Value: "tfm-unir-recuperacion-base-datos"}]}')"
EXTRA='[ "$(borrados_total)" -eq 0 ] && dice "no se toca sg-061f899990c229133"' \
  caso 17 C fallo "Un grupo ajeno de la VPC (el de la base de datos), que la consulta devuelve de más: no lo borra" 0 \
  "ningún borrado, y lo dice" grupo

# ================= Resumen y registro =================
total=$(wc -l <"$CASOS")
fallos_iny=$(awk -F'\t' '$3 == "fallo"' "$CASOS" | wc -l)
controles=$(awk -F'\t' '$3 == "control"' "$CASOS" | wc -l)
no_ok=$(awk -F'\t' '$7 == "FALLO"' "$CASOS" | wc -l)
blob() { git -C "$RAIZ" hash-object "$1" 2>/dev/null | cut -c1-12; }
# Con noclobber (set -C): si el registro apareció mientras corrían los casos, tampoco se sobrescribe
if [ -n "$registro" ] && ! (set -C; {
    printf '# script\tterraform/recuperacion/aws/infraestructura/barrido.sh\n'
    printf '# blob barrido.sh\t%s\n' "$(blob "$ORIGINAL")"
    printf '# blob del arnes\t%s\n' "$(blob "${BASH_SOURCE[0]}")"
    printf '# blob del doble\taws %s\n' "$(blob "$DOBLES/aws")"
    printf '# commit del repositorio\t%s\n' "$(git -C "$RAIZ" rev-parse --short=7 HEAD)"
    printf '# cambios locales en lo verificado\t%s\n' "$(git -C "$RAIZ" status --porcelain -- \
      terraform/recuperacion/aws/infraestructura/barrido.sh scripts/validar-barrido.sh scripts/validar-barrido | wc -l)"
    printf '# herramientas\tbash %s, jq %s, %s\n' "${BASH_VERSION%%(*}" "$(jq --version | sed 's/^jq-//')" "$(date --version | head -n 1)"
    printf '# modo\t%s\n' "$( [ "$permisiva" = si ] && echo 'permisiva (pasada previa)' || echo normal)"
    printf '# fecha\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '# casos\t%s\n# fallos inyectados\t%s\n# controles negativos\t%s\n' "$total" "$fallos_iny" "$controles"
    printf 'caso\tgrupo\ttipo\tdescripcion\tesperado\tobtenido\tresultado\tdetalle\n'
    sort -t$'\t' -k1,1n "$CASOS"
  } >"$registro"); then
  echo "Ya existe $registro: el registro no se sobrescribe" >&2
  exit 2
fi
echo
if [ "$permisiva" = si ]; then
  pasan=$(awk -F'\t' '$3 == "fallo" && $7 != "FALLO" { printf "%s ", $1 }' "$CASOS")
  echo "PASADA PREVIA: $(awk -F'\t' '$3 == "fallo" && $7 == "FALLO"' "$CASOS" | wc -l) de $fallos_iny casos de fallo fallan contra la versión permisiva."
  if [ -z "$pasan" ]; then echo "RESULTADO: todos los casos de fallo detectan su fallo."; exit 0; fi
  echo "RESULTADO: casos de fallo que pasan contra la versión permisiva (no prueban nada): $pasan"
  exit 1
fi
echo "RESULTADO: $((total - no_ok)) de $total casos dan lo esperado ($fallos_iny fallos inyectados y $controles controles negativos); $no_ok fallan."
[ "$no_ok" = 0 ] || exit 1
exit 0
