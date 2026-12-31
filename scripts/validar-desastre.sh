#!/usr/bin/env bash
# Validación de scripts/recuperacion/desastre.sh, el paso 1 de la recuperación: t0, la parada del
# origen, t1 y el lanzamiento del workflow, también en la recuperación manual (RECUPERACION=manual).
# Una tabla de casos con fallos inyectados y controles negativos, en cuatro grupos:
#   A  comprobaciones previas: salen con 2 sin tocar nada (casos 1 a 22, 44 y 45; los controles 9 y
#      46 terminan con 0);
#   B  fallos a mitad: salen con 1 y dicen qué quedó hecho (23 a 27 y 41 a 43);
#   C  la caída y t1 (28 a 34 y 48);
#   D  lanzamiento y registro (35 a 40, 47 y 49).
# Un caso es de fallo solo si la versión permisiva (--permisiva) lo tumba porque una desactivación le
# quita la guarda que prueba: por eso su caída es evidencia. Si la pasa, es un control. Un control
# también puede caer, cuando la desactivación rompe la premisa del caso y no la propiedad que mide:
# entonces no prueba nada en ninguna dirección. Son tres, todos por la desactivación 2:
#   29  la respuesta 000 sigue contando como caída, pero el caso necesita tres consultas y hay una;
#   31  los intervalos siguen entre 0,9 y 1,2 s, pero el caso necesita cuatro y hay dos;
#   48  los dos modos siguen dando la misma forma, pero ya no es la del caso 30.
# desastre.sh se copia en un directorio temporal junto al sondeo.sh falso de
# scripts/validar-desastre/, y az, kubectl, curl y gh son los dobles de esa carpeta: registran cada
# llamada con su hora y se comportan según variables FALSO_*. Nada tocado quiere decir: ni parar, ni
# escalado, ni lanzamiento, y marcas.tsv y desastre.json como estaban.
#
# Uso: scripts/validar-desastre.sh [--permisiva] [<registro.tsv>]
#   <registro.tsv>  dónde escribir el registro; si ya existe, no se sobrescribe y sale con 2. Sin él,
#                   solo el resumen en la salida.
#   --permisiva     pasada previa contra una copia de desastre.sh que lo acepta todo, con cinco
#                   desactivaciones:
#                     1. uso() y fallo() no salen;
#                     2. basta una respuesta distinta de 200 para t1 (CONFIRMACIONES=1);
#                     3. las consultas al origen no verifican el certificado, tampoco con
#                        letsencrypt-prod;
#                     4. la ejecución de GitHub se toma sin mirar su hora;
#                     5. la recuperación manual lanza el workflow igual: su bloque no salta.
#                   Tienen que fallar todos los casos de fallo: el que pase no prueba nada.
#
# Requisitos: bash, jq, git y las coreutils de GNU. No usa ninguna nube ni Docker.
# Código de salida: 0 si todos los casos dan lo esperado (con --permisiva, si fallan todos los casos de
# fallo); 1 si no; 2 si falta algo para empezar o el registro ya existe.
#
# PREPARAR, EXTRA, los programas de jq y las expresiones de sed llevan $ literales: van entre comillas
# simples a propósito, en todo el archivo (SC2016)
# shellcheck disable=SC2016
set -uo pipefail

RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ORIGINAL="$RAIZ/scripts/recuperacion/desastre.sh"
DOBLES="$RAIZ/scripts/validar-desastre"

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
[ -f "$ORIGINAL" ] || { echo "No está $ORIGINAL" >&2; exit 2; }
for d in az kubectl curl gh sondeo.sh; do
  [ -f "$DOBLES/$d" ] || { echo "No está el doble $DOBLES/$d" >&2; exit 2; }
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
S="$TMP/repo/scripts/recuperacion"
mkdir -p "$S" "$TMP/bin" "$TMP/bin-sin-gh"
cp "$ORIGINAL" "$S/desastre.sh"
cp "$DOBLES/sondeo.sh" "$S/sondeo.sh"
for d in az kubectl curl gh; do
  cp "$DOBLES/$d" "$TMP/bin/$d"
  chmod +x "$TMP/bin/$d"
done
# Las expresiones de sed y grep buscan un $ literal: van entre comillas simples a propósito
# shellcheck disable=SC2016
if [ "$permisiva" = si ]; then
  sed -i -e '/^uso() {/s/ exit 2; }/ return 0; }/' -e '/^fallo() {/s/ exit 1; }/ return 0; }/' "$S/desastre.sh"
  sed -i 's/^CONFIRMACIONES=3$/CONFIRMACIONES=1/' "$S/desastre.sh"
  sed -i 's/letsencrypt-prod) inseguro=() ;;/letsencrypt-prod) inseguro=(-k) ;;/' "$S/desastre.sh"
  sed -i 's/select((.createdAt | fromdateiso8601) >= \$desde)/select(true)/' "$S/desastre.sh"
  sed -i 's/^if \[ "\$RECUPERACION" = manual \]; then$/if false; then/' "$S/desastre.sh"
  # La pasada no prueba nada si alguna sustitución no se aplicó
  if grep -q 'exit [12]; }$' "$S/desastre.sh" || ! grep -q '^CONFIRMACIONES=1$' "$S/desastre.sh" \
     || ! grep -q 'letsencrypt-prod) inseguro=(-k) ;;' "$S/desastre.sh" || ! grep -q 'select(true)' "$S/desastre.sh" \
     || ! grep -q '^if false; then$' "$S/desastre.sh" || grep -q '^if \[ "\$RECUPERACION" = manual \]; then$' "$S/desastre.sh"; then
    echo "No se pudo preparar la versión permisiva" >&2
    exit 2
  fi
fi
# PATH del caso 2: los dobles y lo que desastre.sh usa antes de comprobar las herramientas, sin gh
for d in az kubectl curl; do ln -s "$TMP/bin/$d" "$TMP/bin-sin-gh/$d"; done
for h in jq date dirname; do ln -s "$(command -v "$h")" "$TMP/bin-sin-gh/$h"; done
# PATH del caso 46, que llega hasta t1: todo lo del sistema menos gh, con los dobles delante. Solo los
# directorios de Linux: los de Windows que añade WSL no hacen falta
mkdir -p "$TMP/bin-todo-sin-gh"
for d in az kubectl curl; do ln -s "$TMP/bin/$d" "$TMP/bin-todo-sin-gh/$d"; done
IFS=: read -ra dirs_path <<<"$PATH"
for dp in "${dirs_path[@]}"; do
  case "$dp" in /mnt/* | "") continue ;; esac
  for f in "$dp"/*; do
    n=${f##*/}
    [ "$n" = gh ] || [ -e "$TMP/bin-todo-sin-gh/$n" ] || [ -d "$f" ] || [ ! -x "$f" ] || ln -s "$f" "$TMP/bin-todo-sin-gh/$n"
  done
done

# ---------- Entorno común de los casos ----------
export SUSCRIPCION=suscripcion-arnes GRUPO_RECURSOS=rg-arnes CLUSTER=aks-arnes NAMESPACE=default \
  IMAGEN=postgres:18 SECRETO_NOMBRE=secreto-arnes SECRETO_CLAVE=clave PG_HOST=pg.arnes.invalid PG_PUERTO=5432 \
  DB_USUARIO=usuario DB_NOMBRE=tfm HOST_PUBLICO=origen.arnes.invalid EMISOR_CERTIFICADO=letsencrypt-staging \
  TAG_IMAGENES=abc1234 EMISOR_RECUPERACION=letsencrypt-staging EJECUCION=31-12-2026-arnes
# El origen cae tras escalar y la espera de t1 es de 10 s, salvo en los casos que fijan otra cosa. En
# la pasada normal los casos de A salen antes de consultar el origen; en la previa siguen adelante, y
# con los 120 s por defecto cada uno esperaría dos minutos
export FALSO_CURL="200 503" ESPERA_CAIDA=10
PATH_CASOS="$TMP/bin:$PATH"

# ---------- Ayudas ----------
# Caso nuevo: carpeta de la ejecución con el sondeo iniciado y el respaldo, registros vacíos y un HOME
# propio, para que ningún kubeconfig vaya al de quien ejecuta el arnés
nuevo_caso() {
  C="$TMP/caso-$1"
  mkdir -p "$C/trabajo/respaldo" "$C/home"
  echo '{}' >"$C/trabajo/sondeo-inicio.json"
  printf '{"ejecucion": "%s"}\n' "$EJECUCION" >"$C/trabajo/respaldo/manifiesto.json"
  : >"$C/llamadas"
  export TRABAJO="$C/trabajo" LLAMADAS="$C/llamadas" CONTADOR="$C/contador"
}
# Huella de lo que desastre.sh podría escribir, para comprobar que no tocó nada
huella() {
  local f
  for f in "$TRABAJO/marcas.tsv" "$TRABAJO/desastre.json"; do
    if [ -f "$f" ]; then sha256sum <"$f"; else echo ausente; fi
  done
}
# Ejecuta la copia de desastre.sh con las variables del caso: VAR=valor, o -u VAR para quitarla. env
# exige las opciones antes de las asignaciones, y las del caso van después de las comunes para ganar
ejecutar() {
  local opciones=() asignaciones=()
  while [ $# -gt 0 ]; do
    if [ "$1" = -u ]; then opciones+=(-u "$2"); shift 2; else asignaciones+=("$1"); shift; fi
  done
  antes=$(huella)
  env "${opciones[@]}" HOME="$C/home" PATH="$PATH_CASOS" "${asignaciones[@]}" "$BASH" "$S/desastre.sh" >"$C/salida" 2>&1
  codigo=$?
}
# Llamadas a una herramienta cuyos argumentos empiezan por un texto, y la hora de la primera
n_llamadas() { awk -F'\t' -v h="$1" -v p="$2" '$2 == h && index($4, p) == 1' "$LLAMADAS" | wc -l; }
hora_llamada() { awk -F'\t' -v h="$1" -v p="$2" '$2 == h && index($4, p) == 1 { print $1; exit }' "$LLAMADAS"; }
marcas_1fin() { awk -F'\t' -v ej="$EJECUCION" '$2 == ej && $4 == "1 fin"' "$TRABAJO/marcas.tsv" 2>/dev/null | wc -l; }
curl_con_k() { awk -F'\t' '$2 == "curl" && $4 ~ /(^| )-k( |$)/' "$LLAMADAS" | wc -l; }
curl_total() { awk -F'\t' '$2 == "curl"' "$LLAMADAS" | wc -l; }
nada_tocado() {
  [ "$(n_llamadas sondeo.sh parar)" -eq 0 ] && [ "$(n_llamadas kubectl scale)" -eq 0 ] \
    && [ "$(n_llamadas gh 'workflow run')" -eq 0 ] && [ "$(huella)" = "$antes" ]
}
jr() { jq -r "$1" "$TRABAJO/desastre.json" 2>/dev/null; }
mensaje() { grep -E '^(ERROR|FALLO|AVISO)' "$C/salida" | head -n 2 | tr '\n' ' ' | cut -c1-300; }
en_salida() { grep -qF -- "$1" "$C/salida"; }
anotar() {  # caso grupo tipo descripción esperado obtenido si|no detalle
  local r=FALLO
  [ "$7" = si ] && r=OK
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "$6" "$r" "$8" >>"$CASOS"
  printf '%3s %s %-7s %-5s %s\n' "$1" "$2" "$3" "$r" "$4"
}
efectos() { echo "parar $(n_llamadas sondeo.sh parar), escalado $(n_llamadas kubectl scale), lanzamiento $(n_llamadas gh 'workflow run'), «1 fin» $(marcas_1fin)"; }

# ================= A. Comprobaciones previas =================
# Salen con 2 y no tocan nada. PREPARAR prepara la carpeta antes de ejecutar; EXTRA es una comprobación
# más del caso
caso_previo() {  # número descripción [VAR=valor | -u VAR]...
  local n=$1 d=$2 ok=no extra=si
  shift 2
  nuevo_caso "$n"
  if [ -n "${PREPARAR:-}" ]; then eval "$PREPARAR"; fi
  ejecutar "$@"
  if [ -n "${EXTRA:-}" ]; then eval "$EXTRA" || extra=no; fi
  if [ "$codigo" = 2 ] && nada_tocado && [ "$extra" = si ]; then ok=si; fi
  anotar "$n" A fallo "$d" "2, nada tocado" "$codigo, $(nada_tocado && echo 'nada tocado' || echo "algo tocado: $(efectos)")" \
    "$ok" "$(mensaje)"
}
caso_previo 1 "Falta una variable (EJECUCION)" -u EJECUCION
caso_previo 2 "Falta una herramienta: gh no está en el PATH" PATH="$TMP/bin-sin-gh"
caso_previo 3 "EMISOR_CERTIFICADO no válido" EMISOR_CERTIFICADO=otro
caso_previo 4 "EMISOR_RECUPERACION no válido" EMISOR_RECUPERACION=otro
caso_previo 5 "TAG_IMAGENES que no es un commit corto (8 caracteres)" TAG_IMAGENES=abc12345
caso_previo 6 "ESPERA_CAIDA = 0" ESPERA_CAIDA=0
PREPARAR='echo "{}" >"$TRABAJO/desastre.json"' \
  caso_previo 7 "Ya existe desastre.json"
PREPARAR='printf "2026-12-31T00:00:00Z\t%s\trecuperacion\t1 fin\n" "$EJECUCION" >"$TRABAJO/marcas.tsv"' \
  EXTRA='[ "$(marcas_1fin)" -eq 1 ]' \
  caso_previo 8 "marcas.tsv ya tiene «1 fin» de la ejecución: sigue habiendo una sola"
PREPARAR='rm "$TRABAJO/sondeo-inicio.json"' \
  caso_previo 10 "Sin sondeo-inicio.json: el sondeo no se inició"
PREPARAR='rm "$TRABAJO/respaldo/manifiesto.json"' \
  caso_previo 11 "Sin respaldo/manifiesto.json"
PREPARAR='echo "{\"ejecucion\": \"otra\"}" >"$TRABAJO/respaldo/manifiesto.json"' \
  caso_previo 12 "El manifiesto es de otra ejecución"
caso_previo 13 "gh sin sesión" FALSO_GH_SESION=1
caso_previo 14 "recuperacion.yml no está en GitHub" FALSO_GH_VIEW=1
EXTRA='[ "$(n_llamadas gh "workflow view recuperacion.yml --ref rama-sin-workflow")" -eq 1 ]' \
  caso_previo 15 "Con RAMA, el workflow no está en esa rama: la comprobación lleva --ref RAMA" \
  RAMA=rama-sin-workflow FALSO_GH_VIEW=1
caso_previo 16 "az no da el kubeconfig" FALSO_AZ=1
caso_previo 17 "No se puede leer un Deployment" FALSO_KUBECTL_GET=1
caso_previo 18 "El backend corre otra etiqueta" FALSO_TAG_BACKEND=0000000
caso_previo 19 "Solo el frontend corre otra etiqueta" FALSO_TAG_FRONTEND=1111111
caso_previo 20 "Sin réplicas listas" FALSO_LISTAS=0
caso_previo 21 "El origen responde 503 antes de empezar" FALSO_CURL=503
caso_previo 22 "El origen no responde (000) antes de empezar" FALSO_CURL=000

# Control: un «1 fin» de otra ejecución no impide nada
nuevo_caso 9
printf '2026-12-31T00:00:00Z\totra-ejecucion\trecuperacion\t1 fin\n' >"$TRABAJO/marcas.tsv"
ejecutar FALSO_CURL="200 503"
ok=no
otra=$(awk -F'\t' '$2 == "otra-ejecucion" && $4 == "1 fin"' "$TRABAJO/marcas.tsv" | wc -l)
if [ "$codigo" = 0 ] && [ "$(marcas_1fin)" -eq 1 ] && [ "$otra" -eq 1 ]; then ok=si; fi
anotar 9 A control "marcas.tsv tiene «1 fin» de otra ejecución: la guarda mira la ejecución" \
  "0, una «1 fin» de la ejecución y la otra intacta" "$codigo, $(marcas_1fin) de la ejecución y $otra de la otra" "$ok" "$(mensaje)"

# Recuperación manual: el modo se valida antes de tocar nada, y no exige gh
caso_previo 44 "RECUPERACION con un valor desconocido (automatica)" RECUPERACION=automatica
caso_previo 45 "RECUPERACION=manual con RAMA, que solo vale para lanzar el workflow" RECUPERACION=manual RAMA=dev
nuevo_caso 46
ejecutar RECUPERACION=manual PATH="$TMP/bin-todo-sin-gh" FALSO_CURL="200 503"
ok=no
if [ "$codigo" = 0 ] && [ "$(marcas_1fin)" -eq 1 ]; then ok=si; fi
anotar 46 A control "RECUPERACION=manual sin gh en el PATH: no lo exige, y llega a t1" "0 y una «1 fin»" \
  "$codigo, $(efectos)" "$ok" "$(mensaje)"

# ================= B. Fallos a mitad =================
nuevo_caso 23
ejecutar FALSO_PARAR=1 FALSO_CURL="200 503"
ok=no
if [ "$codigo" = 1 ] && [ "$(n_llamadas sondeo.sh parar)" -eq 1 ] && [ "$(n_llamadas kubectl scale)" -eq 0 ] \
   && [ "$(n_llamadas gh 'workflow run')" -eq 0 ] && [ "$(marcas_1fin)" -eq 0 ] && en_salida "la ejecución no vale" \
   && en_salida "sigue en pie"; then ok=si; fi
anotar 23 B fallo "parar sale con 1: no escala ni lanza, y dice que la ejecución no vale y que la aplicación sigue en pie" \
  "1, sin escalado ni lanzamiento ni «1 fin»" "$codigo, $(efectos)" "$ok" "$(mensaje)"

nuevo_caso 24
ejecutar FALSO_PARAR=2 FALSO_CURL="200 503"
ok=no
if [ "$codigo" = 2 ] && [ "$(n_llamadas sondeo.sh parar)" -eq 1 ] && [ "$(n_llamadas kubectl scale)" -eq 0 ] \
   && [ "$(n_llamadas gh 'workflow run')" -eq 0 ] && [ "$(marcas_1fin)" -eq 0 ]; then ok=si; fi
anotar 24 B fallo "parar sale con 2 (no hizo nada): sale con 2 sin escalar" "2, sin escalado" "$codigo, $(efectos)" "$ok" "$(mensaje)"

nuevo_caso 25
ejecutar FALSO_ESCALAR=1 FALSO_CURL="200 503"
ok=no
if [ "$codigo" = 1 ] && [ "$(n_llamadas kubectl scale)" -eq 1 ] && [ "$(n_llamadas gh 'workflow run')" -eq 0 ] \
   && [ "$(marcas_1fin)" -eq 0 ] && [ "$(jr '(.t0_ejecutor_us | type) == "number" and (.consultas | length) == 0')" = true ]; then ok=si; fi
anotar 25 B fallo "El escalado falla: no lanza, y desastre.json tiene t0 y ninguna consulta" \
  "1, sin lanzamiento ni «1 fin»; registro con t0 y 0 consultas" "$codigo, $(efectos); consultas $(jr '.consultas | length')" "$ok" "$(mensaje)"

nuevo_caso 26
ejecutar FALSO_CURL=200 ESPERA_CAIDA=4
ok=no
if [ "$codigo" = 1 ] && [ "$(n_llamadas gh 'workflow run')" -eq 0 ] && [ "$(marcas_1fin)" -eq 0 ] \
   && [ "$(jr '(.consultas | length) >= 3 and all(.consultas[]; .codigo == "200") and .t1_us == null')" = true ]; then ok=si; fi
anotar 26 B fallo "El origen sigue respondiendo 200 durante ESPERA_CAIDA (4 s): sin t1 ni lanzamiento" \
  "1, sin «1 fin» ni lanzamiento; registro con las consultas, todas 200, y t1 nulo" \
  "$codigo, $(efectos); consultas $(jr '[.consultas[].codigo] | join(" ")'), t1 $(jr .t1_us)" "$ok" "$(mensaje)"

nuevo_caso 27
ejecutar FALSO_GH_RUN=1 FALSO_CURL="200 503"
ok=no
if [ "$codigo" = 1 ] && [ "$(marcas_1fin)" -eq 1 ] && [ "$(jr '.lanzado_us == null and .workflow.lanzado_us == null and (.t1_us | type) == "number"')" = true ] \
   && en_salida "gh workflow run recuperacion.yml" && en_salida "-f t1=$(jr .marca_t1)"; then ok=si; fi
anotar 27 B fallo "El lanzamiento falla: t1 queda marcada y el mensaje trae la orden manual con el mismo t1" \
  "1, una «1 fin», registro sin lanzado_us, orden manual con t1" "$codigo, $(efectos); t1 $(jr .marca_t1)" "$ok" "$(mensaje)"

nuevo_caso 41
ejecutar FALSO_PARAR_MARCA=no FALSO_CURL="200 503"
ok=no
if [ "$codigo" = 1 ] && [ "$(n_llamadas sondeo.sh parar)" -eq 1 ] && [ "$(n_llamadas kubectl scale)" -eq 0 ] \
   && [ "$(n_llamadas gh 'workflow run')" -eq 0 ] && [ "$(marcas_1fin)" -eq 0 ] && en_salida "la marca t0"; then ok=si; fi
anotar 41 B fallo "parar sale con 0 sin escribir la marca t0: se comprueba la marca, no solo el código, y no se escala" \
  "1, sin escalado ni lanzamiento ni «1 fin»" "$codigo, $(efectos)" "$ok" "$(mensaje)"

# 42 y 43: parar sale con 0 y escribe la marca t0, pero no como la registró
caso_marca_t0() {  # número modo descripción
  nuevo_caso "$1"
  ejecutar FALSO_PARAR_MARCA="$2" FALSO_CURL="200 503"
  local ok=no
  if [ "$codigo" = 1 ] && [ "$(n_llamadas sondeo.sh parar)" -eq 1 ] && [ "$(n_llamadas kubectl scale)" -eq 0 ] \
     && [ "$(n_llamadas gh 'workflow run')" -eq 0 ] && [ "$(marcas_1fin)" -eq 0 ] && en_salida "la marca t0"; then ok=si; fi
  anotar "$1" B fallo "$3" "1, sin escalado ni lanzamiento ni «1 fin»" \
    "$codigo, $(efectos); marcas t0: $(awk -F'\t' '$4 == "t0" { print $1 }' "$TRABAJO/marcas.tsv" 2>/dev/null | tr '\n' ' ')" "$ok" "$(mensaje)"
}
caso_marca_t0 42 desplazada "parar sale con 0 y la marca t0 es 1 s posterior a la hora que registró: no se escala"
caso_marca_t0 43 doble "parar sale con 0 y hay dos marcas t0 de la ejecución: no se escala"

# ================= C. La caída y t1 =================
nuevo_caso 28
ejecutar FALSO_CURL="200 503"
ok=no
t_parar=$(hora_llamada sondeo.sh parar)
t_escalado=$(hora_llamada kubectl scale)
antes_parar=$(awk -F'\t' -v t="$t_parar" '$2 == "curl" && $1 < t' "$LLAMADAS" | wc -l)
tras_escalado=$(awk -F'\t' -v t="$t_escalado" '$2 == "curl" && $1 > t' "$LLAMADAS" | wc -l)
linea=$(awk -F'\t' -v ej="$EJECUCION" '$2 == ej && $4 == "1 fin"' "$TRABAJO/marcas.tsv" 2>/dev/null)
esperada=$(printf '%s\t%s\trecuperacion\t1 fin' "$(jr .marca_t1)" "$EJECUCION")
if [ "$codigo" = 0 ] && [ -n "$t_parar" ] && [ -n "$t_escalado" ] && [ "$t_parar" -lt "$t_escalado" ] \
   && [ "$antes_parar" -eq 1 ] && [ "$tras_escalado" -eq 3 ] \
   && [ "$(jr '(.consultas | length) == 3 and .t1_us == .consultas[2].hora_us and .caida_observada_us == .consultas[0].hora_us')" = true ] \
   && [ "$(marcas_1fin)" -eq 1 ] && [ "$linea" = "$esperada" ] && [ "$(curl_con_k)" -eq "$(curl_total)" ]; then ok=si; fi
anotar 28 C fallo "Camino normal (503 tras escalar): parar, escalado y consultas en orden; t1 en la 3.ª; una «1 fin» con la línea del workflow; -k con staging" \
  "0; 1 consulta antes de parar y 3 después del escalado; t1 = la 3.ª; caída = la 1.ª; la línea exacta; -k en todas" \
  "$codigo; $antes_parar antes y $tras_escalado después; consultas $(jr '.consultas | length'); «1 fin» $(marcas_1fin); -k en $(curl_con_k) de $(curl_total)" "$ok" "$linea"

nuevo_caso 29
ejecutar FALSO_CURL="200 000"
ok=no
if [ "$codigo" = 0 ] && [ "$(jr '[.consultas[].codigo] == ["000", "000", "000"] and .t1_us == .consultas[2].hora_us')" = true ]; then ok=si; fi
anotar 29 C control "Sin respuesta (000) cuenta como caída" "0; t1 en la 3.ª de tres 000" \
  "$codigo; consultas $(jr '[.consultas[].codigo] | join(" ")')" "$ok" "$(jr .marca_t1)"

nuevo_caso 30
ejecutar FALSO_CURL="200 503 503 200 503 503 503"
ok=no
if [ "$codigo" = 0 ] && [ "$(jr '(.consultas | length) == 6 and .t1_us == .consultas[5].hora_us and .caida_observada_us == .consultas[3].hora_us')" = true ]; then ok=si; fi
anotar 30 C fallo "Un 200 entre respuestas distintas de 200 (503 503 200 503 503 503): la racha se reinicia" \
  "0; t1 en la 6.ª consulta; caída observada en la 4.ª" \
  "$codigo; consultas $(jr '[.consultas[].codigo] | join(" ")'); t1 en la $(jr '. as $r | [.consultas[].hora_us] | index($r.t1_us) + 1').ª; caída en la $(jr '. as $r | [.consultas[].hora_us] | index($r.caida_observada_us) + 1').ª" \
  "$ok" "$(jr .marca_t1)"

nuevo_caso 31
ejecutar FALSO_CURL="200 200 200 503"
ok=no
intervalos=$(jr '[.consultas | . as $c | range(1; length) | $c[.].hora_us - $c[. - 1].hora_us]')
if [ "$codigo" = 0 ] && [ "$(jq 'length >= 4 and all(.[]; . >= 900000 and . <= 1200000)' <<<"${intervalos:-null}")" = true ]; then ok=si; fi
anotar 31 C control "Ritmo: una consulta por segundo (intervalos entre 0,9 y 1,2 s)" "0; todos los intervalos entre 900000 y 1200000 µs" \
  "$codigo; intervalos $(jq -c . <<<"${intervalos:-null}")" "$ok" "$(jr '.consultas | length') consultas"

nuevo_caso 32
ejecutar EMISOR_CERTIFICADO=letsencrypt-prod FALSO_CURL="200 503"
ok=no
if [ "$codigo" = 0 ] && [ "$(curl_total)" -ge 4 ] && [ "$(curl_con_k)" -eq 0 ]; then ok=si; fi
anotar 32 C fallo "Origen con letsencrypt-prod: ninguna consulta lleva -k, tampoco la previa" "0; -k en ninguna" \
  "$codigo; -k en $(curl_con_k) de $(curl_total)" "$ok" "$(mensaje)"

nuevo_caso 33
ejecutar FALSO_CURL="200 503"
ok=no
archivo=$(awk -F'\t' '$2 == "az" { n = split($4, a, " "); for (i = 1; i < n; i++) if (a[i] == "--file") print a[i + 1] }' "$LLAMADAS" | head -n 1)
vistos=$(awk -F'\t' '$2 == "kubectl" { print $3 }' "$LLAMADAS" | sort -u)
if [ "$codigo" = 0 ] && [ -n "$archivo" ] && [ "$vistos" = "$archivo" ] && [ "$archivo" != "$C/home/.kube/config" ] \
   && [ "${archivo#"$C/home/"}" = "$archivo" ] && [ ! -e "$archivo" ] && [ ! -e "$(dirname "$archivo")" ] \
   && [ ! -e "$C/home/.kube" ]; then ok=si; fi
anotar 33 C control "kubeconfig temporal: az --file y el KUBECONFIG de kubectl son el mismo, fuera de HOME, y no queda al salir" \
  "0; el mismo archivo, fuera de HOME, borrado con su directorio" "$codigo; $archivo; kubectl con «$(tr '\n' ' ' <<<"$vistos")»" "$ok" \
  "existe al terminar: $([ -e "$archivo" ] && echo si || echo no)"

nuevo_caso 34
ejecutar FALSO_CURL="200 503"
ok=no
if [ "$codigo" = 0 ] && [ "$(jr '.t0_ejecutor_us < .escalado_a_cero_us and .escalado_a_cero_us < .consultas[0].hora_us
     and .consultas[0].hora_us <= .caida_observada_us and .caida_observada_us <= .t1_us
     and ([.consultas[].hora_us] | . == sort) and .marca_t1 == ((.t1_us / 1000000 | floor) | todate)')" = true ]; then ok=si; fi
anotar 34 C control "Registro coherente: t0 < escalado < 1.ª consulta ≤ caída ≤ t1, horas crecientes y marca_t1 = floor(t1_us)" \
  "0 y todo coherente" "$codigo; t0 $(jr .t0_ejecutor_us), escalado $(jr .escalado_a_cero_us), t1 $(jr .t1_us)" "$ok" "$(jr .marca_t1)"

# 48: el bucle de t1 es el mismo en los dos modos. La misma secuencia que el caso 30, con la racha que
# se reinicia, da en los dos los mismos códigos, t1 en la misma consulta y la misma caída observada
forma() { jr '. as $r | [.consultas[].hora_us] as $h
  | {codigos: [.consultas[].codigo], t1: ($h | index($r.t1_us)), caida: ($h | index($r.caida_observada_us))} | tostring'; }
nuevo_caso 48
ejecutar RECUPERACION=manual FALSO_CURL="200 503 503 200 503 503 503"
codigo_manual=$codigo forma_manual=$(forma)
nuevo_caso 48b
ejecutar FALSO_CURL="200 503 503 200 503 503 503"
forma_workflow=$(forma)
ok=no
if [ "$codigo_manual" = 0 ] && [ "$codigo" = 0 ] && [ -n "$forma_manual" ] && [ "$forma_manual" = "$forma_workflow" ] \
   && [ "$forma_manual" = '{"codigos":["503","503","200","503","503","503"],"t1":5,"caida":3}' ]; then ok=si; fi
anotar 48 C control "El mismo bucle de t1 en los dos modos: la secuencia del caso 30 da la misma forma en manual y en workflow" \
  "0 y 0; la misma forma, la del caso 30: t1 en la 6.ª y caída en la 4.ª" \
  "$codigo_manual y $codigo; manual $forma_manual; workflow $forma_workflow" "$ok" ""

# ================= D. Lanzamiento y registro =================
nuevo_caso 35
ejecutar EMISOR_RECUPERACION=letsencrypt-prod FALSO_CURL="200 503"
ok=no
lanzamiento=$(awk -F'\t' '$2 == "gh" && index($4, "workflow run") == 1 { print $4 }' "$LLAMADAS")
todas=si
for f in "-f accion=recuperar" "-f ejecucion=$EJECUCION" "-f t1=$(jr .marca_t1)" "-f tag_imagenes=abc1234" \
         "-f emisor_certificado=letsencrypt-prod"; do
  grep -qF -- "$f" <<<"$lanzamiento" || todas=no
done
if [ "$codigo" = 0 ] && [ "$todas" = si ] && [ "$(curl_con_k)" -eq "$(curl_total)" ]; then ok=si; fi
anotar 35 D control "Entradas del workflow, con el origen en staging y la recuperación en prod: se pasa el emisor de AWS" \
  "0; accion, ejecución, t1 = la marca, etiqueta y emisor letsencrypt-prod; -k en las consultas al origen" \
  "$codigo; entradas completas: $todas; -k en $(curl_con_k) de $(curl_total)" "$ok" "$lanzamiento"

nuevo_caso 36
ejecutar RAMA=dev FALSO_CURL="200 503"
con_rama=$(awk -F'\t' '$2 == "gh" && $4 ~ /^workflow (view|run) / && $4 ~ /--ref dev( |$)/' "$LLAMADAS" | wc -l)
codigo_con=$codigo
nuevo_caso 36b
ejecutar FALSO_CURL="200 503"
sin_rama=$(awk -F'\t' '$2 == "gh" && $4 ~ /--ref/' "$LLAMADAS" | wc -l)
ok=no
if [ "$codigo_con" = 0 ] && [ "$con_rama" -eq 2 ] && [ "$codigo" = 0 ] && [ "$sin_rama" -eq 0 ]; then ok=si; fi
anotar 36 D control "Con RAMA, --ref RAMA en la comprobación y en el lanzamiento; sin RAMA, en ninguno" \
  "0 y 0; --ref dev en 2 llamadas; --ref en 0 sin RAMA" "$codigo_con y $codigo; con RAMA $con_rama; sin RAMA $sin_rama" "$ok" ""

nuevo_caso 37
ejecutar FALSO_CURL="200 503"
ok=no
if [ "$codigo" = 0 ] && [ "$(jr '.workflow.ejecucion_github.databaseId == 4242 and (.workflow.ejecucion_github.url | endswith("/4242"))')" = true ]; then ok=si; fi
anotar 37 D control "Ejecución de GitHub encontrada: databaseId y url en desastre.json" "0; 4242 y su url" \
  "$codigo; $(jr '.workflow.ejecucion_github | tostring')" "$ok" "$(grep -m1 '^DESASTRE: 4' "$C/salida")"

nuevo_caso 38
ejecutar FALSO_GH_LISTA=anterior FALSO_CURL="200 503"
ok=no
if [ "$codigo" = 0 ] && en_salida "AVISO" && [ "$(jr '.workflow.ejecucion_github == null')" = true ]; then ok=si; fi
anotar 38 D fallo "Solo hay una ejecución de 1 min antes del lanzamiento: no se toma, avisa y termina con 0" \
  "0, AVISO, ejecucion_github nulo" "$codigo; ejecucion_github $(jr '.workflow.ejecucion_github | tostring')" "$ok" "$(mensaje)"

nuevo_caso 39
ejecutar FALSO_GH_LISTA=las_dos FALSO_CURL="200 503"
ok=no
if [ "$codigo" = 0 ] && [ "$(jr '.workflow.ejecucion_github.databaseId')" = 4242 ]; then ok=si; fi
anotar 39 D fallo "Una ejecución anterior y la nueva: se toma la nueva" "0; 4242, no 4241" \
  "$codigo; $(jr '.workflow.ejecucion_github.databaseId')" "$ok" ""

nuevo_caso 40
ejecutar FALSO_CURL="200 503"
ok=no
comprobacion=$(awk -F'\t' '$2 == "gh-marca" { print $4 }' "$LLAMADAS")
if [ "$codigo" = 0 ] && [ "$comprobacion" = "marca_1_fin_presente=si t1=$(jr .marca_t1)" ]; then ok=si; fi
anotar 40 D control "«1 fin» ya está en marcas.tsv cuando se llama a gh workflow run, con el mismo t1 que el -f" \
  "0; marca presente con el t1 del lanzamiento" "$codigo; $comprobacion" "$ok" ""

nuevo_caso 47
ejecutar RECUPERACION=manual FALSO_CURL="200 503"
ok=no
llamadas_gh=$(awk -F'\t' '$2 == "gh" || $2 == "gh-marca"' "$LLAMADAS" | wc -l)
if [ "$codigo" = 0 ] && [ "$llamadas_gh" -eq 0 ] && [ "$(marcas_1fin)" -eq 1 ] && en_salida "recuperación manual" \
   && [ "$(jr '.recuperacion == "manual" and .workflow.lanzado_us == null and .workflow.ejecucion_github == null
              and (.t1_us | type) == "number"')" = true ]; then ok=si; fi
anotar 47 D fallo "RECUPERACION=manual: t1 marcada, ninguna llamada a gh y el registro sin lanzamiento" \
  "0; 0 llamadas a gh; una «1 fin»; recuperacion manual, lanzado_us y ejecucion_github nulos" \
  "$codigo; gh $llamadas_gh; «1 fin» $(marcas_1fin); $(jr '{recuperacion, lanzado_us: .workflow.lanzado_us} | tostring')" "$ok" \
  "$(grep -m1 '^DESASTRE: 4' "$C/salida")"

nuevo_caso 49
ejecutar -u RECUPERACION FALSO_CURL="200 503"
ok=no
if [ "$codigo" = 0 ] && [ "$(jr .recuperacion)" = workflow ] && [ "$(n_llamadas gh 'workflow run')" -eq 1 ]; then ok=si; fi
anotar 49 D control "Sin RECUPERACION: el modo es workflow, el registro lo dice y el workflow se lanza" \
  "0; recuperacion workflow; un lanzamiento" "$codigo; $(jr .recuperacion); lanzamientos $(n_llamadas gh 'workflow run')" "$ok" ""

# ================= Resumen y registro =================
total=$(wc -l <"$CASOS")
fallos_iny=$(awk -F'\t' '$3 == "fallo"' "$CASOS" | wc -l)
controles=$(awk -F'\t' '$3 == "control"' "$CASOS" | wc -l)
no_ok=$(awk -F'\t' '$7 == "FALLO"' "$CASOS" | wc -l)
blob() { git -C "$RAIZ" hash-object "$1" 2>/dev/null | cut -c1-12; }
if [ -n "$registro" ]; then
  {
    printf '# script\tscripts/recuperacion/desastre.sh\n'
    printf '# blob desastre.sh\t%s\n' "$(blob "$ORIGINAL")"
    printf '# blob del arnes\t%s\n' "$(blob "${BASH_SOURCE[0]}")"
    printf '# blobs de los dobles\t%s\n' "$(for d in az curl gh kubectl sondeo.sh; do printf '%s %s, ' "$d" "$(blob "$DOBLES/$d")"; done | sed 's/, $//')"
    printf '# commit del repositorio\t%s\n' "$(git -C "$RAIZ" rev-parse --short=7 HEAD)"
    printf '# cambios locales en lo verificado\t%s\n' "$(git -C "$RAIZ" status --porcelain -- scripts/recuperacion/desastre.sh scripts/validar-desastre.sh scripts/validar-desastre | wc -l)"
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
