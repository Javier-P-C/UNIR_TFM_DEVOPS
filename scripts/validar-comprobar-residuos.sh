#!/usr/bin/env bash
# Validación de scripts/recuperacion/comprobar-residuos.sh, el criterio de «no queda nada» después de
# destruir la recuperación en AWS. Una tabla de casos con fallos inyectados y controles negativos, en
# cinco grupos:
#   A  entrada: sale con 2 sin consultar nada ni escribir nada (casos 1 a 5);
#   B  se cumple el criterio: sale con 0 (6 a 11);
#   C  queda algo: sale con 1 (12 a 21);
#   D  no se pudo comprobar: sale con 3, nunca con 0 (22 a 28 y 31);
#   E  registro (29 y 30).
# Un caso es de fallo solo si la versión permisiva (--permisiva) lo tumba porque una desactivación le
# quita la guarda que prueba: por eso su caída es evidencia. Si la pasa, es un control. Los casos 6, 7
# y 10 del grupo B son de fallo: además de salir con 0, comprueban DB_HOST directamente, y la copia no
# lo hace. Un control también puede caer, cuando la desactivación rompe la premisa del caso y no la
# propiedad que mide: entonces no prueba nada en ninguna dirección. Es uno:
#   29  el registro sigue teniendo cinco campos por línea, pero sus cuatro líneas exactas salen de las
#       comprobaciones de las filas, de la parte 3 y de DB_HOST, que la copia cambia o no hace: cae
#       con cualquiera de esas tres desactivaciones, y con ninguna por el formato.
# El script se copia en un árbol temporal junto al scripts/inventario-recursos.sh de verdad, sin
# cambios, y aws y az son los dobles de scripts/validar-comprobar-residuos/: el inventario y las
# comprobaciones consultan los mismos dobles. Solo dos casos cambian el inventario: el 28 usa una copia
# con la cabecera de la parte 3 renombrada, y el 31 uno falso que deja solo filas de Azure, ningún
# aviso de AWS y un código que el de verdad no usa.
#
# Uso: scripts/validar-comprobar-residuos.sh [--permisiva] [<registro.tsv>]
#   <registro.tsv>  dónde escribir el registro; si ya existe, no se sobrescribe y sale con 2. Sin él,
#                   solo el resumen en la salida.
#   --permisiva     pasada previa contra una copia del script que lo acepta todo: uso() no sale; cada
#                   fila sale como «no existe»; no se lee la parte 3; no se miran ni el aviso de AWS de
#                   la parte 1 ni la falta de filas de AWS; y no se comprueba DB_HOST directamente.
#                   Tienen que fallar todos los casos de fallo: el que pase no prueba nada.
#
# Requisitos: bash, jq, git y las coreutils de GNU. No usa ninguna nube ni Docker.
# Código de salida: 0 si todos los casos dan lo esperado (con --permisiva, si fallan todos los casos de
# fallo); 1 si no; 2 si falta algo para empezar o el registro ya existe.
#
# Los programas de jq, PREPARAR y las expresiones de sed llevan $ literales: van entre comillas simples
# a propósito, en todo el archivo (SC2016)
# shellcheck disable=SC2016
set -uo pipefail

RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ORIGINAL="$RAIZ/scripts/recuperacion/comprobar-residuos.sh"
INVENTARIO="$RAIZ/scripts/inventario-recursos.sh"
DOBLES="$RAIZ/scripts/validar-comprobar-residuos"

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
for h in jq git date awk sed sha256sum; do
  command -v "$h" >/dev/null 2>&1 || { echo "Falta la herramienta: $h" >&2; exit 2; }
done
for f in "$ORIGINAL" "$INVENTARIO" "$DOBLES/aws" "$DOBLES/az"; do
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
COPIA="$TMP/comprobar-residuos.sh"
cp "$ORIGINAL" "$COPIA"
if [ "$permisiva" = si ]; then
  sed -i -e '/^uso() {/s/ exit 2; }/ return 0; }/' \
    -e '/^comprobar_fila() {/a\  anotar parte2 "$1" "$2" "no existe" "versión permisiva"; return' \
    -e '/^leer_parte3() {/a\  return' \
    -e '/^guardas_parte1() {/a\  return' \
    -e '/^comprobar_db_host() {/a\  return' "$COPIA"
  # La pasada no prueba nada si alguna sustitución no se aplicó. Sin tuberías hacia grep -q: con
  # pipefail, su salida temprana daría un código de la tubería que no es el de la búsqueda (SC2337)
  if grep -q 'exit 2; }$' "$COPIA" \
     || ! grep -q 'versión permisiva' <(grep -A1 '^comprobar_fila() {' "$COPIA") \
     || ! grep -qx '  return' <(grep -A1 '^leer_parte3() {' "$COPIA") \
     || ! grep -qx '  return' <(grep -A1 '^guardas_parte1() {' "$COPIA") \
     || ! grep -qx '  return' <(grep -A1 '^comprobar_db_host() {' "$COPIA"); then
    echo "No se pudo preparar la versión permisiva" >&2
    exit 2
  fi
fi
# Árboles: el script junto al inventario de verdad, sin inventario (caso 5), con la parte 3 renombrada
# (caso 28) o con un inventario falso que solo trae filas de Azure (caso 31)
arbol() {  # directorio modo
  mkdir -p "$1/scripts/recuperacion"
  cp "$COPIA" "$1/scripts/recuperacion/comprobar-residuos.sh"
  case "$2" in
    normal) cp "$INVENTARIO" "$1/scripts/inventario-recursos.sh" ;;
    sin-inventario) ;;
    parte3-renombrada)
      sed 's/^echo "== 3\. Servicios/echo "== Tres. Servicios/' "$INVENTARIO" >"$1/scripts/inventario-recursos.sh"
      grep -q '^echo "== Tres\. Servicios' "$1/scripts/inventario-recursos.sh" \
        || { echo "No se pudo preparar el inventario del caso 28" >&2; exit 2; }
      ;;
    solo-azure)
      cat >"$1/scripts/inventario-recursos.sh" <<'EOF'
#!/usr/bin/env bash
# Inventario falso del caso 31: un TSV con solo filas de Azure, la parte 3 sin nada, ningún aviso de
# AWS y un código que el inventario de verdad no usa
archivo="${SALIDA}.tsv"
printf 'nube\tentorno\tejecucion\ttipo\tnombre\tgrupo\n' >"$archivo"
printf 'azure\tbase\tcapa-base\tMicrosoft.KeyVault/vaults\tkv-tfm-unir-prod-arnes\trg-tfm-unir-base\n' >>"$archivo"
printf 'azure\tbase\tcapa-base\tMicrosoft.Resources/resourceGroups\trg-tfm-unir-base\trg-tfm-unir-base\n' >>"$archivo"
echo "Consultando Azure..." >&2
printf '\n== 1. Recursos con la etiqueta proyecto=tfm-unir ==\nTotal: 2\n\n'
printf '== 2. Recursos etiquetados fuera de la capa base ==\n  Ninguno.\n\n'
printf '== 3. Servicios de costo relevante activos (la capa base no crea ninguno de estos) ==\n  Ninguno.\n\n'
echo "Detalle guardado en ${archivo}"
exit 5
EOF
      ;;
  esac
}
arbol "$TMP/arbol-normal" normal
arbol "$TMP/arbol-sin-inventario" sin-inventario
arbol "$TMP/arbol-parte3-renombrada" parte3-renombrada
arbol "$TMP/arbol-solo-azure" solo-azure

# Dobles en el PATH; el del caso 3, sin aws: solo lo que el script usa antes de comprobar las herramientas
mkdir -p "$TMP/bin" "$TMP/bin-sin-aws"
for d in aws az; do cp "$DOBLES/$d" "$TMP/bin/$d"; chmod +x "$TMP/bin/$d"; done
ln -s "$TMP/bin/az" "$TMP/bin-sin-aws/az"
for h in jq dirname; do ln -s "$(command -v "$h")" "$TMP/bin-sin-aws/$h"; done
PATH_CASOS="$TMP/bin:$PATH"

# ---------- Entorno común ----------
export PREFIJO_PARAMETROS=/tfm-unir/recuperacion AWS_REGION=us-east-1 FALSO_AZ=vacio
DB_HOST=/tfm-unir/recuperacion/DB_HOST
CUENTA=111111111111
# La capa base de AWS: siempre está, con entorno base
BASE=(
  "arn:aws:s3:::tfm-unir-estado-arnes|arranque"
  "arn:aws:s3:::tfm-unir-respaldos-arnes|capa-base"
  "arn:aws:ecr:us-east-1:$CUENTA:repository/tfm-unir/backend|capa-base"
  "arn:aws:ecr:us-east-1:$CUENTA:repository/tfm-unir/frontend|capa-base"
  "arn:aws:ssm:us-east-1:$CUENTA:parameter/tfm-unir/recuperacion/DB_USER|capa-base"
  "arn:aws:ssm:us-east-1:$CUENTA:parameter/tfm-unir/recuperacion/DB_NAME|capa-base"
  "arn:aws:secretsmanager:us-east-1:$CUENTA:secret:tfm-unir/recuperacion/DB_PASSWORD-AbCdEf|capa-base"
  "arn:aws:route53:::hostedzone/Z0000000000ARNES|capa-base"
  "arn:aws:iam::$CUENTA:oidc-provider/token.actions.githubusercontent.com|capa-base"
)

# ---------- Ayudas ----------
etiquetada() {  # ARN entorno ejecución: una entrada más en la API de etiquetado del caso
  jq -nc --arg a "$1" --arg e "$2" --arg x "$3" \
    '{ResourceARN: $a, Tags: [{Key: "proyecto", Value: "tfm-unir"}, {Key: "entorno", Value: $e}, {Key: "ejecucion", Value: $x}]}' \
    >>"$C/etiquetadas.jsonl"
}
ec2() { echo "arn:aws:ec2:us-east-1:$CUENTA:$1"; }
respuesta() { printf '%s\t%s\n' "$1" "$2" >>"$C/recursos.tsv"; }  # identificador respuesta
nuevo_caso() {
  C="$TMP/caso-$1"
  mkdir -p "$C"
  : >"$C/llamadas"
  : >"$C/etiquetadas.jsonl"
  : >"$C/recursos.tsv"
  local b
  for b in "${BASE[@]}"; do etiquetada "${b%|*}" base "${b#*|}"; done
  export LLAMADAS="$C/llamadas" FALSO_ETIQUETADO="$C/etiquetado.json" FALSO_RECURSOS="$C/recursos.tsv" SALIDA="$C/residuos"
}
# Ejecuta la copia con las variables del caso: VAR=valor, -u VAR para quitarla, ARBOL=<directorio>
# para otro árbol. Desde la carpeta del caso: lo que escriba con SALIDA vacía se queda ahí
ejecutar() {
  local opciones=() asignaciones=() arbol="$TMP/arbol-normal"
  while [ $# -gt 0 ]; do
    case "$1" in
      -u) opciones+=(-u "$2"); shift 2 ;;
      ARBOL=*) arbol=${1#ARBOL=}; shift ;;
      *) asignaciones+=("$1"); shift ;;
    esac
  done
  jq -s '{ResourceTagMappingList: .}' "$C/etiquetadas.jsonl" >"$C/etiquetado.json"
  (cd "$C" && env "${opciones[@]}" PATH="$PATH_CASOS" "${asignaciones[@]}" "$BASH" \
     "$arbol/scripts/recuperacion/comprobar-residuos.sh" >"$C/salida" 2>&1)
  codigo=$?
}
RESIDUOS() { echo "$C/residuos-residuos.tsv"; }
# Las tres siguientes las invocan las comprobaciones EXTRA, que se evalúan con eval: shellcheck no las
# ve (SC2317 en la versión 0.10, SC2329 en la 0.12)
# shellcheck disable=SC2317,SC2329
resultado_de() { awk -F'\t' -v n="$1" 'NR > 1 && $3 == n { print $4 }' "$(RESIDUOS)" 2>/dev/null | paste -sd' '; }
# shellcheck disable=SC2317,SC2329
cuenta() { awk -F'\t' -v r="$1" 'NR > 1 && $4 == r' "$(RESIDUOS)" 2>/dev/null | wc -l; }
# shellcheck disable=SC2317,SC2329
filas_parte2() { awk -F'\t' 'NR > 1 && $1 == "parte2"' "$(RESIDUOS)" 2>/dev/null | wc -l; }
resumen() { awk -F'\t' 'NR > 1 { c[$4]++ } END { for (r in c) printf "%s %d; ", r, c[r] }' "$(RESIDUOS)" 2>/dev/null; }
mensaje() { grep -E '^(ERROR|RESULTADO)' "$C/salida" | head -n 1 | cut -c1-250; }
huella() { (cd "$C" && for f in residuos*; do [ -e "$f" ] && sha256sum "$f"; done) 2>/dev/null | paste -sd' '; }
anotar() {  # caso grupo tipo descripción esperado obtenido si|no detalle
  local r=FALLO
  [ "$7" = si ] && r=OK
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "$6" "$r" "$8" >>"$CASOS"
  printf '%3s %s %-7s %-5s %s\n' "$1" "$2" "$3" "$r" "$4"
}
# Caso de los grupos B, C y D: el código esperado y una comprobación más, en EXTRA
caso() {  # número grupo tipo descripción código_esperado esperado_texto [args de ejecutar]
  local n=$1 g=$2 t=$3 d=$4 c=$5 e=$6 ok=no extra=si
  shift 6
  ejecutar "$@"
  if [ -n "${EXTRA:-}" ]; then eval "$EXTRA" || extra=no; fi
  if [ "$codigo" = "$c" ] && [ "$extra" = si ]; then ok=si; fi
  anotar "$n" "$g" "$t" "$d" "$c; $e" "$codigo; $(resumen)" "$ok" "$(mensaje)"
}

# ================= A. Entrada =================
caso_entrada() {  # número descripción [args de ejecutar]
  local n=$1 d=$2 ok=no antes despues consultas
  shift 2
  nuevo_caso "$n"
  if [ -n "${PREPARAR:-}" ]; then eval "$PREPARAR"; fi
  antes=$(huella)
  ejecutar "$@"
  despues=$(huella)
  consultas=$(wc -l <"$LLAMADAS")
  if [ "$codigo" = 2 ] && [ "$consultas" -eq 0 ] && [ "$antes" = "$despues" ]; then ok=si; fi
  anotar "$n" A fallo "$d" "2, sin consultar nada ni escribir" \
    "$codigo; $consultas consultas; archivos $( [ "$antes" = "$despues" ] && echo 'como estaban' || echo cambiados)" "$ok" "$(mensaje)"
}
caso_entrada 1 "Falta PREFIJO_PARAMETROS" -u PREFIJO_PARAMETROS
caso_entrada 2 "Falta SALIDA" -u SALIDA
caso_entrada 3 "Falta una herramienta: aws no está en el PATH" PATH="$TMP/bin-sin-aws"
PREPARAR=': >"$SALIDA.tsv"' caso_entrada 4 "Ya existe <SALIDA>.tsv: no se sobrescribe"
caso_entrada 5 "No está scripts/inventario-recursos.sh junto al script" ARBOL="$TMP/arbol-sin-inventario"

# ================= B. Se cumple el criterio =================
nuevo_caso 6
EXTRA='[ "$(resultado_de "$DB_HOST")" = "no existe" ] && [ "$(filas_parte2)" -eq 0 ]' \
  caso 6 B fallo "Nada fuera de la capa base, ninguna línea de AWS en la parte 3 y DB_HOST borrado" 0 "DB_HOST no existe y ninguna fila de la parte 2"

nuevo_caso 7
# Las seis filas del inventario de después de la destrucción del 29-12-2026 (hallazgo-subredes-rechazadas.tsv)
etiquetada "$(ec2 natgateway/nat-03c814b27e8341392)" recuperacion 29-12-2026-a
etiquetada "$(ec2 security-group-rule/sgr-00e6511bb9cdc4b16)" recuperacion 29-12-2026-a
for s in subnet-060fb0b289be874a1 subnet-0a7dea9946a1868de subnet-0799504a34af9c938 subnet-02ad50a337dd4928f; do
  etiquetada "$(ec2 "subnet/$s")" recuperacion 29-12-2026-a
done
respuesta nat-03c814b27e8341392 deleted
EXTRA='[ "$(filas_parte2)" -eq 6 ] && [ "$(cuenta "no existe")" -eq 7 ] && [ "$(resultado_de natgateway/nat-03c814b27e8341392)" = "no existe" ]' \
  caso 7 B fallo "Las seis filas del 29-12 (NAT en deleted; regla y cuatro subredes NotFound)" 0 "6 filas de la parte 2 y DB_HOST, todas no existe"

nuevo_caso 8
EXTRA='head -n 1 "$C/residuos.txt" | grep -q "(código 3)$"' \
  caso 8 B control "Sin sesión de Azure, como en el workflow: el inventario termina con 3 y Azure no cuenta" 0 "el inventario terminó con 3" FALSO_AZ=sin_sesion

nuevo_caso 9
EXTRA='grep -q "produccion" "$C/residuos.tsv" && ! grep -qi azure "$(RESIDUOS)"' \
  caso 9 B control "Azure con prod en pie (filas produccion, AKS y PostgreSQL en la parte 3): no cuentan" 0 "filas de prod en el inventario y ninguna comprobación de Azure" FALSO_AZ=prod

nuevo_caso 10
etiquetada "arn:aws:ssm:us-east-1:$CUENTA:parameter/tfm-unir/recuperacion/DB_HOST" recuperacion 29-12-2026-a
EXTRA='[ "$(resultado_de parameter/tfm-unir/recuperacion/DB_HOST)" = "no existe" ] && [ "$(resultado_de "$DB_HOST")" = "no existe" ]' \
  caso 10 B fallo "La fila de DB_HOST sigue en la API de etiquetado con el parámetro ya borrado" 0 "la fila y la comprobación directa, no existe"

nuevo_caso 11
etiquetada "$(ec2 subnet/subnet-0189761ee610e8998)" recuperacion 28-12-2026-a
EXTRA='[ "$(resultado_de subnet/subnet-0189761ee610e8998)" = "no existe" ]' \
  caso 11 B control "Una fila de otra ejecución de recuperación, ya inexistente: se comprueba igual" 0 "la fila de 28-12-2026-a, no existe"

# ================= C. Queda algo =================
fila() {  # número descripción ARN identificador respuesta resultado_esperado
  nuevo_caso "$1"
  etiquetada "$3" recuperacion 31-12-2026-arnes
  respuesta "$4" "$5"
  EXTRA="[ \"\$(resultado_de \"${3#arn:aws:*:us-east-1:"$CUENTA":}\")\" = \"$6\" ]" \
    caso "$1" C fallo "$2" 1 "la fila, $6"
}
fila 12 "Una subred available" "$(ec2 subnet/subnet-0aaa0000000000001)" subnet-0aaa0000000000001 available EXISTE
fila 13 "Un NAT en deleting" "$(ec2 natgateway/nat-0aaa0000000000001)" nat-0aaa0000000000001 deleting EXISTE
fila 14 "Un NAT en available" "$(ec2 natgateway/nat-0aaa0000000000002)" nat-0aaa0000000000002 available EXISTE
fila 15 "Una regla de grupo de seguridad que existe" "$(ec2 security-group-rule/sgr-0aaa0000000000001)" \
  sgr-0aaa0000000000001 sgr-0aaa0000000000001 EXISTE
nuevo_caso 16
etiquetada "arn:aws:ssm:us-east-1:$CUENTA:parameter/tfm-unir/recuperacion/EXTRA" recuperacion 31-12-2026-arnes
respuesta /tfm-unir/recuperacion/EXTRA /tfm-unir/recuperacion/EXTRA
EXTRA='[ "$(resultado_de parameter/tfm-unir/recuperacion/EXTRA)" = EXISTE ] && [ "$(resultado_de "$DB_HOST")" = "no existe" ]' \
  caso 16 C fallo "Una fila de Parameter Store cuyo parámetro sigue vivo" 1 "la fila EXISTE y DB_HOST no existe"
nuevo_caso 17
respuesta "$DB_HOST" "$DB_HOST"
EXTRA='[ "$(resultado_de "$DB_HOST")" = EXISTE ] && [ "$(filas_parte2)" -eq 0 ]' \
  caso 17 C fallo "DB_HOST vivo y sin fila en la API de etiquetado: lo ve la comprobación directa" 1 "DB_HOST EXISTE sin filas en la parte 2"
nuevo_caso 18
EXTRA='[ "$(resultado_de eks-tfm-unir-recuperacion)" = ACTIVO ]' \
  caso 18 C fallo "Un clúster EKS en la parte 3, sin ninguna fila etiquetada" 1 "aws eks ACTIVO" FALSO_P3_EKS=eks-tfm-unir-recuperacion
nuevo_caso 19
EXTRA='[ "$(resultado_de a87c85e23ff59407db7ff4b971de0439)" = ACTIVO ]' \
  caso 19 C fallo "Un NLB en la parte 3" 1 "aws balanceador ACTIVO" FALSO_P3_ELB=a87c85e23ff59407db7ff4b971de0439
nuevo_caso 20
EXTRA='[ "$(resultado_de vol-0aaa0000000000001)" = ACTIVO ]' \
  caso 20 C fallo "Un volumen sin adjuntar en la parte 3" 1 "aws volumen sin adjuntar ACTIVO" FALSO_P3_VOLUMENES=vol-0aaa0000000000001
nuevo_caso 21
etiquetada "$(ec2 subnet/subnet-0aaa0000000000002)" recuperacion 31-12-2026-arnes
etiquetada "$(ec2 vpc/vpc-0aaa0000000000001)" recuperacion 31-12-2026-arnes
respuesta subnet-0aaa0000000000002 available
EXTRA='[ "$(resultado_de subnet/subnet-0aaa0000000000002)" = EXISTE ] && [ "$(resultado_de vpc/vpc-0aaa0000000000001)" = "OTRO TIPO" ]' \
  caso 21 C fallo "Una fila que existe y otra de un tipo sin comprobación: gana queda algo, e informa de las dos" 1 "EXISTE y OTRO TIPO"

# ================= D. No se pudo comprobar =================
nuevo_caso 22
EXTRA='[ "$(cuenta "NO SE PUDO COMPROBAR")" -ge 1 ]' \
  caso 22 D fallo "Falla la consulta de AWS de la parte 1: sin filas de AWS, pero no vale como limpio" 3 "NO SE PUDO COMPROBAR" FALSO_ETIQUETADO_FALLA=1
nuevo_caso 23
EXTRA='awk -F"\t" '"'"'NR > 1 && $2 == "aws rds" && $4 == "NO SE PUDO COMPROBAR"'"'"' "$(RESIDUOS)" | grep -q .' \
  caso 23 D fallo "Falla una consulta de AWS de la parte 3 (aws rds)" 3 "aws rds NO SE PUDO COMPROBAR" FALSO_P3_FALLA=RDS
nuevo_caso 24
etiquetada "$(ec2 vpc/vpc-0d415fb2b834279d0)" recuperacion 29-12-2026-a
EXTRA='[ "$(resultado_de vpc/vpc-0d415fb2b834279d0)" = "OTRO TIPO" ]' \
  caso 24 D fallo "Una fila de un tipo sin comprobación (vpc)" 3 "OTRO TIPO"
nuevo_caso 25
etiquetada "$(ec2 subnet/subnet-0aaa0000000000003)" recuperacion 31-12-2026-arnes
respuesta subnet-0aaa0000000000003 error:RequestLimitExceeded
EXTRA='[ "$(resultado_de subnet/subnet-0aaa0000000000003)" = "NO SE PUDO COMPROBAR" ]' \
  caso 25 D fallo "describe-subnets falla con RequestLimitExceeded: no cuenta como inexistente" 3 "la fila, NO SE PUDO COMPROBAR"
nuevo_caso 26
etiquetada "$(ec2 natgateway/nat-0aaa0000000000003)" recuperacion 31-12-2026-arnes
respuesta nat-0aaa0000000000003 None
EXTRA='[ "$(resultado_de natgateway/nat-0aaa0000000000003)" = "NO SE PUDO COMPROBAR" ]' \
  caso 26 D fallo "describe-nat-gateways devuelve un estado que no se conoce (None)" 3 "la fila, NO SE PUDO COMPROBAR"
nuevo_caso 27
respuesta "$DB_HOST" error:AccessDeniedException
EXTRA='[ "$(resultado_de "$DB_HOST")" = "NO SE PUDO COMPROBAR" ]' \
  caso 27 D fallo "La comprobación directa de DB_HOST falla con otro error (AccessDeniedException)" 3 "DB_HOST NO SE PUDO COMPROBAR"
nuevo_caso 28
EXTRA='grep -q "no tiene la parte 3" "$(RESIDUOS)"' \
  caso 28 D fallo "La salida del inventario no trae la cabecera de la parte 3" 3 "sin la parte 3" ARBOL="$TMP/arbol-parte3-renombrada"
nuevo_caso 31
EXTRA='grep -q "ninguna fila de AWS" "$(RESIDUOS)" && head -n 1 "$C/residuos.txt" | grep -q "(código 5)$"' \
  caso 31 D fallo "Inventario con un código inesperado (5), solo filas de Azure y ningún aviso de AWS" 3 "ninguna fila de AWS" ARBOL="$TMP/arbol-solo-azure"

# ================= E. Registro =================
nuevo_caso 29
etiquetada "$(ec2 subnet/subnet-0aaa0000000000004)" recuperacion 31-12-2026-arnes
etiquetada "$(ec2 natgateway/nat-0aaa0000000000004)" recuperacion 31-12-2026-arnes
respuesta nat-0aaa0000000000004 deleted
# La usa la comprobación EXTRA del caso, con eval (SC2034)
# shellcheck disable=SC2034
esperadas=$(printf '%s\n' \
  $'parte2\tec2\tsubnet/subnet-0aaa0000000000004\tno existe\tInvalidSubnetID.NotFound' \
  $'parte2\tec2\tnatgateway/nat-0aaa0000000000004\tno existe\tNAT en deleted' \
  $'parte3\taws eks\teks-tfm-unir-recuperacion\tACTIVO\t' \
  $'db_host\tssm\t/tfm-unir/recuperacion/DB_HOST\tno existe\tParameterNotFound')
EXTRA='[ "$(head -n 1 "$(RESIDUOS)")" = "$(printf "origen\ttipo\tnombre\tresultado\tdetalle")" ] \
  && [ "$(tail -n +2 "$(RESIDUOS)" | sort)" = "$(sort <<<"$esperadas")" ] \
  && [ "$(awk -F"\t" "NF != 5" "$(RESIDUOS)" | wc -l)" -eq 0 ]' \
  caso 29 E control "<SALIDA>-residuos.tsv: una línea por comprobación, con origen, tipo, nombre, resultado y detalle, sin campos desplazados" \
  1 "las cuatro líneas exactas y 5 campos en cada una" FALSO_P3_EKS=eks-tfm-unir-recuperacion

nuevo_caso 30
EXTRA='[ "$(head -n 1 "$C/residuos.tsv")" = "$(printf "nube\tentorno\tejecucion\ttipo\tnombre\tgrupo")" ] \
  && [ "$(awk -F"\t" "NR > 1 && \$1 == \"aws\"" "$C/residuos.tsv" | wc -l)" -eq ${#BASE[@]} ] \
  && grep -q "^== Salida de scripts/inventario-recursos.sh (código 0)$" "$C/residuos.txt" \
  && grep -q "^== 1. Recursos con la etiqueta" "$C/residuos.txt" && grep -q "^Consultando AWS" "$C/residuos.txt" \
  && grep -q "^== Comprobaciones$" "$C/residuos.txt" && tail -n 1 "$C/residuos.txt" | grep -q "^RESULTADO: no queda nada"' \
  caso 30 E control "El inventario en <SALIDA>.tsv; su salida, sus avisos y su código en <SALIDA>.txt; el resultado en su última línea" \
  0 "TSV con la cabecera y las filas de la base; el .txt con todo y RESULTADO al final"

# ================= Resumen y registro =================
total=$(wc -l <"$CASOS")
fallos_iny=$(awk -F'\t' '$3 == "fallo"' "$CASOS" | wc -l)
controles=$(awk -F'\t' '$3 == "control"' "$CASOS" | wc -l)
no_ok=$(awk -F'\t' '$7 == "FALLO"' "$CASOS" | wc -l)
blob() { git -C "$RAIZ" hash-object "$1" 2>/dev/null | cut -c1-12; }
if [ -n "$registro" ]; then
  {
    printf '# script\tscripts/recuperacion/comprobar-residuos.sh\n'
    printf '# blob comprobar-residuos.sh\t%s\n' "$(blob "$ORIGINAL")"
    printf '# blob inventario-recursos.sh (sin cambios)\t%s\n' "$(blob "$INVENTARIO")"
    printf '# blob del arnes\t%s\n' "$(blob "${BASH_SOURCE[0]}")"
    printf '# blobs de los dobles\taws %s, az %s\n' "$(blob "$DOBLES/aws")" "$(blob "$DOBLES/az")"
    printf '# commit del repositorio\t%s\n' "$(git -C "$RAIZ" rev-parse --short=7 HEAD)"
    printf '# cambios locales en lo verificado\t%s\n' "$(git -C "$RAIZ" status --porcelain -- scripts/recuperacion/comprobar-residuos.sh \
      scripts/inventario-recursos.sh scripts/validar-comprobar-residuos.sh scripts/validar-comprobar-residuos | wc -l)"
    printf '# herramientas\tbash %s, jq %s, %s\n' "${BASH_VERSION%%(*}" "$(jq --version | sed 's/^jq-//')" "$(date --version | head -n 1)"
    printf '# modo\t%s\n' "$( [ "$permisiva" = si ] && echo 'permisiva (pasada previa)' || echo normal)"
    printf '# fecha\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '# casos\t%s\n# fallos inyectados\t%s\n# controles negativos\t%s\n' "$total" "$fallos_iny" "$controles"
    printf 'caso\tgrupo\ttipo\tdescripcion\tesperado\tobtenido\tresultado\tdetalle\n'
    sort -t$'\t' -k1,1n "$CASOS"
  } >"$registro"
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
