#!/usr/bin/env bash
# Valida scripts/verificar-funcional.sh inyectando fallos controlados en una API simulada.
#
# La API simulada es un servidor HTTP local (python3, en 127.0.0.1) con los grupos musculares de
# db/conteos.json y, para cada grupo, tantos ejercicios como su exercise_count. Cada caso la arranca
# en un modo que rompe una sola cosa, o sin ella, y ejecuta el script contra ella. Los casos HTTPS
# usan certificados que se generan con openssl en el directorio temporal: uno autofirmado para
# 127.0.0.1 y, firmados por una CA de prueba que curl acepta con CURL_CA_BUNDLE, uno para
# funcional.invalid y otro para otro.invalid. Los casos de --resolver usan ese nombre, que no
# resuelve nunca: solo se llega a la API si la opción da la dirección.
# Un caso acierta si:
#   - el código de salida es el esperado;
#   - el informe tiene la línea «FALLO [n]» de cada comprobación esperada y la línea «OK [n]» de
#     cada una que debe pasar; con 0, ninguna FALLO; con 4, ninguna OK ni FALLO;
#   - si el caso fija un máximo de segundos, el script termina antes;
#   - si el caso fija una línea esperada, el informe la tiene.
#
# Requisitos: bash, git, curl, jq, python3 y openssl. Sin nube ni credenciales.
# Variable opcional: SALIDA, prefijo del registro. Por defecto /tmp/validacion-verificar-funcional-<fecha>,
# fuera del repositorio: una evidencia se registra solo poniendo SALIDA a mano.
# Código de salida: 0 si todos los casos dan lo esperado, 1 si alguno no, 2 si falta una herramienta,
# el registro ya existe o la API simulada no arranca.

set -uo pipefail

RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARNES="scripts/$(basename "${BASH_SOURCE[0]}")"
SCRIPT=scripts/verificar-funcional.sh
CONTEOS=db/conteos.json
SALIDA="${SALIDA:-/tmp/validacion-verificar-funcional-$(date +%Y%m%d-%H%M%S)}"

for herramienta in git curl jq python3 openssl mktemp awk sed grep; do
  command -v "$herramienta" >/dev/null 2>&1 || { echo "Falta la herramienta: $herramienta" >&2; exit 2; }
done
[ -f "$RAIZ/$SCRIPT" ] && [ -f "$RAIZ/$CONTEOS" ] || { echo "No se encontró $SCRIPT o $CONTEOS" >&2; exit 2; }

T=$(mktemp -d)
pid=""
trap '[ -z "$pid" ] || kill "$pid" 2>/dev/null; rm -rf "$T"' EXIT

# ---------- API simulada ----------
# python3 api.py <conteos> <archivo del puerto> <modo> [<certificado> <clave>]
cat > "$T/api.py" <<'EOF'
import json
import ssl
import sys
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse

ruta_conteos, archivo_puerto, modo = sys.argv[1:4]
tls = sys.argv[4:6]
with open(ruta_conteos, encoding="utf-8") as f:
    conteos = json.load(f)
grupos = [{"id": i + 1, "name": g["name"], "exercise_count": g["exercise_count"]}
          for i, g in enumerate(sorted(conteos, key=lambda g: g["name"]))]
con_ejercicios = [g for g in grupos if g["exercise_count"] > 0]
objetivo = con_ejercicios[0]
if modo in ("datos-distintos", "prioridad"):
    objetivo["exercise_count"] += 1
if modo == "grupo-de-mas":
    grupos.append({"id": 99, "name": "Grupo de más", "exercise_count": 0})
ejercicios = []
for g in grupos:
    for k in range(g["exercise_count"]):
        ejercicios.append({"id": len(ejercicios) + 1, "name": f"{g['name']} {k}", "image": None,
                           "muscle_groups": [{"id": g["id"], "name": g["name"]}], "equipment": []})
if modo == "grupo-de-menos":
    grupos = grupos[:-1]
# Consultas filtradas que fallan su primer intento: las de los primeros grupos con ejercicios
n_fallan = {"filtrada-falla-una-vez": 1, "filtradas-fallan-una-vez-2": 2,
            "filtradas-fallan-una-vez-3": 3}.get(modo, 0)
ids_fallan = {g["id"] for g in con_ejercicios[:n_fallan]}
peticiones = {}
HTML = b"<!doctype html><html><body>frontend</body></html>"


class Manejador(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def responder(self, codigo, cuerpo, tipo="application/json"):
        datos = cuerpo if isinstance(cuerpo, bytes) else json.dumps(cuerpo).encode()
        self.send_response(codigo)
        self.send_header("Content-Type", tipo)
        self.send_header("Content-Length", str(len(datos)))
        self.end_headers()
        self.wfile.write(datos)

    def do_GET(self):
        u = urlparse(self.path)
        n = peticiones[self.path] = peticiones.get(self.path, 0) + 1
        if u.path == "/api/v1/muscle-groups/":
            if modo == "colgada":
                time.sleep(60)
            if modo == "500":
                return self.responder(500, {"detail": "error"})
            if (modo == "falla-una-vez" and n <= 1) or (modo == "falla-dos-veces" and n <= 2):
                return self.responder(503, {"detail": "no disponible"})
            if modo == "objeto":
                return self.responder(200, {"detail": "sin lista"})
            if modo == "vacia":
                return self.responder(200, [])
            if modo == "sin-cuenta":
                return self.responder(200, [{k: v for k, v in grupos[0].items() if k != "exercise_count"}] + grupos[1:])
            if modo == "html":
                return self.responder(200, HTML, "text/html")
            return self.responder(200, grupos)
        if u.path == "/api/v1/exercises/":
            ids = [int(x) for x in parse_qs(u.query).get("muscle_group", [""])[0].split(",") if x]
            del_objetivo = ids == [objetivo["id"]]
            if modo == "filtrada-colgada" and del_objetivo:
                time.sleep(60)
            if modo == "filtrada-500" and del_objetivo:
                return self.responder(500, {"detail": "error"})
            if modo == "filtrada-html" and del_objetivo:
                return self.responder(200, HTML, "text/html")
            if modo == "filtrada-objeto" and del_objetivo:
                return self.responder(200, {"detail": "sin lista"})
            if ids and ids[0] in ids_fallan and n == 1:
                return self.responder(503, {"detail": "no disponible"})
            if modo in ("filtro-ignorado", "prioridad"):
                return self.responder(200, ejercicios)
            lista = [e for e in ejercicios if any(m["id"] in ids for m in e["muscle_groups"])]
            if modo == "cuenta-menor" and del_objetivo:
                lista = lista[1:]
            if modo == "grupo-ajeno" and del_objetivo:
                lista[0] = dict(lista[0], muscle_groups=[{"id": 98, "name": "Otro"}])
            return self.responder(200, lista)
        return self.responder(404, {"detail": "no encontrado"})


servidor = HTTPServer(("127.0.0.1", 0), Manejador)
if tls:
    contexto = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    contexto.load_cert_chain(tls[0], tls[1])
    servidor.socket = contexto.wrap_socket(servidor.socket, server_side=True)
with open(archivo_puerto, "w") as f:
    f.write(str(servidor.server_address[1]))
servidor.serve_forever()
EOF

# Certificado autofirmado para 127.0.0.1: curl no lo acepta sin --inseguro
if ! openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=127.0.0.1" -addext "subjectAltName=IP:127.0.0.1" \
     -keyout "$T/clave.pem" -out "$T/certificado.pem" >/dev/null 2>&1; then
  echo "No se pudo generar el certificado de la API simulada" >&2; exit 2
fi
# CA de prueba y dos certificados firmados por ella, cada uno para un nombre: <nombre>.pem y <nombre>.clave
certificado_de_la_ca() {
  openssl req -newkey rsa:2048 -nodes -subj "/CN=$1" -keyout "$T/$1.clave" -out "$T/$1.csr" >/dev/null 2>&1 \
    && openssl x509 -req -in "$T/$1.csr" -CA "$T/ca.pem" -CAkey "$T/ca.clave" -CAcreateserial -days 1 -out "$T/$1.pem" \
         -extfile <(printf 'subjectAltName=DNS:%s\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' "$1") >/dev/null 2>&1
}
if ! openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=CA de prueba" -keyout "$T/ca.clave" -out "$T/ca.pem" \
       -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" >/dev/null 2>&1 \
   || ! certificado_de_la_ca funcional.invalid || ! certificado_de_la_ca otro.invalid; then
  echo "No se pudieron generar la CA de prueba y sus certificados" >&2; exit 2
fi

# Arranca la API en un modo; deja la URL base en $base. Con HTTPS, el certificado es el autofirmado
# o, si CERTIFICADO tiene un nombre, el de la CA de prueba para ese nombre
arrancar() {
  local esquema=http tls=()
  if [ "$HTTPS" = 1 ]; then
    esquema=https
    if [ -n "$CERTIFICADO" ]; then tls=("$T/$CERTIFICADO.pem" "$T/$CERTIFICADO.clave"); else tls=("$T/certificado.pem" "$T/clave.pem"); fi
  fi
  rm -f "$T/puerto"
  python3 -I "$T/api.py" "$RAIZ/$CONTEOS" "$T/puerto" "$1" "${tls[@]}" 2>>"$T/api.log" &
  pid=$!
  for _ in $(seq 100); do
    if [ -s "$T/puerto" ]; then base="$esquema://127.0.0.1:$(cat "$T/puerto")"; return 0; fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  return 1
}
parar() { [ -z "$pid" ] || { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; }; pid=""; }

# ---------- Referencias ----------
jq 'map({(.name): .exercise_count}) | add' "$RAIZ/$CONTEOS" > "$T/conteos-salida.json"
echo '{' > "$T/no-json.json"
echo '[]' > "$T/vacia.json"
echo '{"Bíceps": "12"}' > "$T/no-numero.json"
# PATH con las herramientas que usa el script, salvo jq
mkdir -p "$T/sin-jq"
for h in curl mktemp rm cat grep tail sed sleep; do ln -sf "$(command -v "$h")" "$T/sin-jq/$h"; done

# ---------- Casos ----------
# caso|comprobación|código esperado|comprobaciones con FALLO esperadas|con OK esperadas|máximo de segundos|descripción
#   y, opcional: |línea esperada en el informe (expresión regular extendida)
CASOS=(
  "1|Entrada|4||||Falta jq en el PATH"
  "2|Entrada|4||||Sin argumentos"
  "3|Entrada|4||||URL sin esquema"
  "4|Entrada|4||||REINTENTOS no es un entero"
  "5|Entrada|4||||La referencia no existe"
  "6|Entrada|4||||La referencia no es JSON"
  "7|Entrada|4||||La referencia está vacía ([])"
  "8|Entrada|4||||La referencia tiene un exercise_count que no es número"
  "9|1 Disponibilidad|1|1,2,3|||Sin servidor: conexión rechazada"
  "10|1 Disponibilidad|1|1,2,3|||muscle-groups/ responde 500"
  "11|1 Disponibilidad|1|1,2,3|||200 con un objeto en lugar de la lista"
  "12|1 Disponibilidad|1|1,2,3|||200 con la lista vacía"
  "13|1 Disponibilidad|1|1,2,3|||200 con un grupo sin exercise_count"
  "14|1 Disponibilidad|1|1,2,3|||200 con HTML, como el index del frontend en lugar de la API"
  "15|1 Disponibilidad|1|1,2,3||4|Reintentos agotados: responde 503 dos veces, con REINTENTOS=1 (una espera de 1 s)"
  "16|1 Disponibilidad|1|1,2,3|||HTTPS con certificado no fiable, sin --inseguro"
  "17|2 Consulta filtrada|2|2|1,3||La API ignora el filtro: cada consulta devuelve todos los ejercicios"
  "18|2 Consulta filtrada|2|2|1,3||Un grupo devuelve un ejercicio menos"
  "19|2 Consulta filtrada|2|2|1,3||Un grupo devuelve un ejercicio sin ese grupo"
  "20|2 Consulta filtrada|2|2|1,3|5|Una consulta filtrada responde 500 en los tres intentos (dos esperas de 1 s)"
  "21|2 Consulta filtrada|2|2|1,3||Una consulta filtrada responde HTML"
  "22|2 Consulta filtrada|2|2|1,3||Una consulta filtrada devuelve un objeto"
  "23|3 Datos persistidos|3|3|1,2||Un exercise_count distinto de la referencia, con su consulta filtrada coherente"
  "24|3 Datos persistidos|3|3|1,2||Un grupo en la API que no está en la referencia"
  "25|3 Datos persistidos|3|3|1,2||Un grupo de la referencia que falta en la API"
  "26|Prioridad|2|2,3|1||Los casos 17 y 23 a la vez: sale el código más bajo y el informe lista los dos"
  "27|Control negativo|0||1,2,3||API correcta, referencia como db/conteos.json, URL con barra final y tres grupos con 0 ejercicios"
  "28|Control negativo|0||1,2,3||Referencia con el formato de terraform output -json conteos, URL sin barra final"
  "29|Control negativo|0||1,2,3||HTTPS con certificado no fiable y --inseguro (emisor letsencrypt-staging)"
  "30|Control negativo|0||1,2,3||Reintento que acaba bien en la disponibilidad: 503 la primera vez y 200 la segunda, con REINTENTOS=1"
  "31|Control negativo|0||1,2,3||Reintento que acaba bien en una consulta filtrada: falla la primera vez y responde a la segunda"
  "32|2 Consulta filtrada|2|2|1,3|5|Tres consultas filtradas fallan una vez cada una: la tercera ya no tiene reintentos (2 en total)"
  "33|1 Disponibilidad|1|1,2,3||8|La API acepta la conexión y no contesta: con TIEMPO_MAXIMO=2 y REINTENTOS=1, dos intentos cortados y una espera (5 s)"
  "34|Control negativo|0||1,2,3||Dos consultas filtradas fallan una vez cada una: los 2 reintentos compartidos las cubren"
  "35|2 Consulta filtrada|2|2|1,3|11|Una consulta filtrada no contesta: con TIEMPO_MAXIMO=2, tres intentos cortados y dos esperas (8 s)"
  "36|Control negativo|0||1,2,3||HTTP a funcional.invalid con --resolver 127.0.0.1: el nombre no resuelve en DNS y las tres comprobaciones pasan|^Resolución: funcional\.invalid:[0-9]+ → 127\.0\.0\.1 \(--resolver\), sin DNS$"
  "37|1 Disponibilidad|1|1,2,3|||La misma URL sin --resolver: el nombre no resuelve, así que la dirección del caso 36 sale de la opción|curl: \(6\)"
  "38|Control negativo|0||1,2,3||HTTPS con un certificado de la CA de prueba para funcional.invalid, --resolver y sin --inseguro: el certificado se verifica contra el nombre|^Resolución: funcional\.invalid:"
  "39|1 Disponibilidad|1|1,2,3|||HTTPS con un certificado de la CA de prueba para otro.invalid, --resolver y sin --inseguro: --resolver no desactiva la verificación del certificado|curl: \((51|60)\)"
  "40|Control negativo|0||1,2,3||--resolver antes que --inseguro, con el certificado autofirmado: las opciones van en cualquier orden"
  "41|1 Disponibilidad|1|1,2,3|||URL https sin puerto y --resolver 127.0.0.1: se conecta al 443, que no escucha|port 443"
  "42|Entrada|4||||--resolver sin dirección"
  "43|Entrada|4||||--resolver con un nombre en lugar de una IPv4"
)

# Cada preparación fija el modo de la API (ninguno: sin servidor) y, si hace falta, los argumentos,
# las variables y el PATH del script. Por defecto: API correcta, referencia db/conteos.json, URL con
# barra final, sin reintentos en la disponibilidad, esperas de 1 s y 5 s por intento.
preparar_1()  { RUTA="$T/sin-jq"; }
preparar_2()  { ARGUMENTOS=(); }
preparar_3()  { URL="127.0.0.1:8000"; }
preparar_4()  { ENTORNO+=(REINTENTOS=dos); }
preparar_5()  { REFERENCIA="$T/no-existe.json"; }
preparar_6()  { REFERENCIA="$T/no-json.json"; }
preparar_7()  { REFERENCIA="$T/vacia.json"; }
preparar_8()  { REFERENCIA="$T/no-numero.json"; }
preparar_9()  { MODO=ninguno; }
preparar_10() { MODO=500; }
preparar_11() { MODO=objeto; }
preparar_12() { MODO=vacia; }
preparar_13() { MODO=sin-cuenta; }
preparar_14() { MODO=html; }
preparar_15() { MODO=falla-dos-veces; ENTORNO+=(REINTENTOS=1); }
preparar_16() { HTTPS=1; }
preparar_17() { MODO=filtro-ignorado; }
preparar_18() { MODO=cuenta-menor; }
preparar_19() { MODO=grupo-ajeno; }
preparar_20() { MODO=filtrada-500; }
preparar_21() { MODO=filtrada-html; }
preparar_22() { MODO=filtrada-objeto; }
preparar_23() { MODO=datos-distintos; }
preparar_24() { MODO=grupo-de-mas; }
preparar_25() { MODO=grupo-de-menos; }
preparar_26() { MODO=prioridad; }
preparar_27() { :; }
preparar_28() { REFERENCIA="$T/conteos-salida.json"; SUFIJO=""; }
preparar_29() { HTTPS=1; INSEGURO=1; }
preparar_30() { MODO=falla-una-vez; ENTORNO+=(REINTENTOS=1); }
preparar_31() { MODO=filtrada-falla-una-vez; }
preparar_32() { MODO=filtradas-fallan-una-vez-3; }
preparar_33() { MODO=colgada; ENTORNO+=(REINTENTOS=1 TIEMPO_MAXIMO=2); }
preparar_34() { MODO=filtradas-fallan-una-vez-2; }
preparar_35() { MODO=filtrada-colgada; ENTORNO+=(TIEMPO_MAXIMO=2); }
# 36 a 43: --resolver. NOMBRE sustituye a 127.0.0.1 en la URL, y CERTIFICADO elige el de la CA de prueba
preparar_36() { NOMBRE=funcional.invalid; OPCIONES=(--resolver 127.0.0.1); }
preparar_37() { NOMBRE=funcional.invalid; }
preparar_38() { HTTPS=1; CERTIFICADO=funcional.invalid; NOMBRE=funcional.invalid; OPCIONES=(--resolver 127.0.0.1)
                ENTORNO+=(CURL_CA_BUNDLE="$T/ca.pem"); }
preparar_39() { HTTPS=1; CERTIFICADO=otro.invalid; NOMBRE=funcional.invalid; OPCIONES=(--resolver 127.0.0.1)
                ENTORNO+=(CURL_CA_BUNDLE="$T/ca.pem"); }
preparar_40() { HTTPS=1; NOMBRE=funcional.invalid; OPCIONES=(--resolver 127.0.0.1 --inseguro); }
preparar_41() { MODO=ninguno; URL="https://funcional.invalid/"; OPCIONES=(--resolver 127.0.0.1); }
preparar_42() { OPCIONES=(--resolver); }
preparar_43() { OPCIONES=(--resolver balanceador.example); }

# ---------- Registro ----------
archivo="${SALIDA}.tsv"
# Un registro existente puede ser una evidencia: no se sobrescribe
[ ! -e "$archivo" ] || { echo "Ya existe $archivo: elegir otro SALIDA" >&2; exit 2; }
mkdir -p "$(dirname "$archivo")"
n_casos=${#CASOS[@]}
n_negativos=$(printf '%s\n' "${CASOS[@]}" | awk -F'|' '$2 == "Control negativo"' | wc -l)
ultimo=$(git -C "$RAIZ" log -1 --format='%h %ad' --date=short -- "$SCRIPT")
{
  printf '# script\t%s\n' "$SCRIPT"
  printf '# blob\t%s\n' "$(git -C "$RAIZ" hash-object "$RAIZ/$SCRIPT" | cut -c1-12)"
  printf '# ultimo commit del script\t%s\n' "${ultimo:-ninguno}"
  printf '# blob del arnes\t%s\n' "$(git -C "$RAIZ" hash-object "$RAIZ/$ARNES" | cut -c1-12)"
  printf '# commit del repositorio\t%s\n' "$(git -C "$RAIZ" rev-parse --short=7 HEAD)"
  printf '# cambios locales en lo verificado\t%s\n' "$(git -C "$RAIZ" status --porcelain --untracked-files=all -- "$SCRIPT" "$CONTEOS" "$ARNES" | wc -l)"
  printf '# herramientas\tcurl %s, jq %s, python3 %s, openssl %s\n' "$(curl --version | awk 'NR == 1 { print $2 }')" \
    "$(jq --version | sed 's/^jq-//')" "$(python3 --version | awk '{ print $2 }')" "$(openssl version | awk '{ print $2 }')"
  printf '# fecha\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '# casos\t%s\n' "$n_casos"
  printf '# fallos inyectados\t%s\n' "$((n_casos - n_negativos))"
  printf '# controles negativos\t%s\n' "$n_negativos"
  printf 'caso\tcomprobacion\tdescripcion\tesperado\tfallos_esperados\tok_esperadas\tmax_segundos\tobtenido\tfallos_informados\tok_informadas\tsegundos\tresultado\n'
} > "$archivo"

# ---------- Ejecución ----------
lista() { grep -oE "^$1 +\[[0-9]+\]" "$T/informe" | grep -oE '[0-9]+' | sort -un | paste -sd, -; }
aciertos=0
for fila in "${CASOS[@]}"; do
  IFS='|' read -r n comprobacion esperado esperadas correctas maximo descripcion linea <<<"$fila"
  MODO=ok; HTTPS=0; INSEGURO=0; REFERENCIA="$RAIZ/$CONTEOS"; SUFIJO=/; URL=""; RUTA=$PATH
  NOMBRE=""; CERTIFICADO=""; OPCIONES=()
  ENTORNO=(REINTENTOS=0 ESPERA_REINTENTO=1 TIEMPO_MAXIMO=5)
  ARGUMENTOS=(url referencia)
  "preparar_$n"
  base="http://127.0.0.1:1"   # sin servidor: el puerto 1 rechaza la conexión
  if [ "$MODO" != ninguno ] && ! arrancar "$MODO"; then
    echo "Caso $n: la API simulada no arrancó" >&2; cat "$T/api.log" >&2; exit 2
  fi
  argumentos=()
  if [ "$INSEGURO" = 1 ]; then argumentos+=(--inseguro); fi
  argumentos+=("${OPCIONES[@]}")
  destino=${URL:-$base$SUFIJO}
  if [ -n "$NOMBRE" ]; then destino=${destino/127.0.0.1/$NOMBRE}; fi
  if [ "${#ARGUMENTOS[@]}" -gt 0 ]; then argumentos+=("$destino" "$REFERENCIA"); fi
  inicio=$(date +%s%N)
  (cd "$RAIZ" && env "${ENTORNO[@]}" PATH="$RUTA" "$BASH" "$SCRIPT" "${argumentos[@]}") > "$T/informe" 2>&1
  obtenido=$?
  ms=$(( ($(date +%s%N) - inicio) / 1000000 ))
  parar
  segundos=$(awk -v ms="$ms" 'BEGIN { printf "%.1f", ms / 1000 }')
  informados=$(lista FALLO)
  correctas_informadas=$(lista OK)
  bien=1
  [ "$obtenido" = "$esperado" ] || bien=0
  for c in ${esperadas//,/ }; do grep -q "^FALLO \[$c\]" "$T/informe" || bien=0; done
  for c in ${correctas//,/ }; do grep -qE "^OK +\[$c\]" "$T/informe" || bien=0; done
  if [ "$esperado" = 0 ] && [ -n "$informados" ]; then bien=0; fi
  if [ "$esperado" = 4 ] && [ -n "$informados$correctas_informadas" ]; then bien=0; fi
  if [ -n "$maximo" ] && [ "$ms" -gt $((maximo * 1000)) ]; then bien=0; fi
  if [ -n "$linea" ] && ! grep -qE -- "$linea" "$T/informe"; then bien=0; fi
  if [ "$bien" = 1 ]; then resultado=OK; aciertos=$((aciertos + 1)); else resultado=FALLO; fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$n" "$comprobacion" "$descripcion" "$esperado" "${esperadas:--}" \
    "${correctas:--}" "${maximo:--}" "$obtenido" "${informados:--}" "${correctas_informadas:--}" "$segundos" "$resultado" >> "$archivo"
  printf '%-5s [%2s] %s (esperado %s, obtenido %s, FALLO: %s, OK: %s, %s s)\n' "$resultado" "$n" "$descripcion" \
    "$esperado" "$obtenido" "${informados:-ninguna}" "${correctas_informadas:-ninguna}" "$segundos"
  if [ "$resultado" = FALLO ]; then sed 's/^/        /' "$T/informe" >&2; fi
done

echo
echo "Registro en $archivo"
echo "RESULTADO: casos con lo esperado: $aciertos de $n_casos (fallos inyectados: $((n_casos - n_negativos)), controles negativos: $n_negativos)."
[ "$aciertos" -eq "$n_casos" ]
