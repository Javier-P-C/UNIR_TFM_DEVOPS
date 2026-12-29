#!/usr/bin/env bash
# Sondeo de pérdida de datos en la base de origen (prod en Azure).
#
# Uso: scripts/recuperacion/sondeo.sh iniciar|parar
#   iniciar  lanza el pod «sondeo» con scripts/recuperacion/bucle-sondeo.sh, que crea la tabla
#            public.sondeo y escribe una fila por segundo. Comprueba que escribe y mide el periodo
#            real del bucle con las filas 1 a 6 (cinco intervalos): ese periodo es el mínimo de la
#            frontera del respaldo y de la parada, y las dos tienen 2 s de tolerancia. Deja la medida
#            en $TRABAJO/sondeo-inicio.json, con el margen que queda, y la marca «sondeo inicio» en
#            $TRABAJO/marcas.tsv, con la hora en que se confirmó que escribía.
#   parar    marca t0: lo llama el script del desastre, que es de donde sale t0. En una sola llamada
#            al pod crea el aviso de parada y lee la hora de la base (clock_timestamp()), con la hora
#            de quien ejecuta antes y después: de ahí salen t0 en el reloj de la base y el desfase entre
#            los dos relojes. Escribe la marca «t0» en $TRABAJO/marcas.tsv con la hora de quien ejecuta
#            justo antes de esa llamada, que es la frontera de los datos, y en cuanto la tiene: aunque
#            algo falle después, t0 queda marcado. Espera a que el bucle termine, lee la última fila
#            escrita (n), guarda la salida del pod en $TRABAJO/sondeo.log y lo borra. Si el sondeo no
#            estaba escribiendo o no para, t0 lleva la hora en que empezó parar; el pod se borra y la
#            hora de la base y n se leen desde un pod auxiliar, que llega tarde: lo dice y sale con 1.
#            El registro queda en $TRABAJO/sondeo-parada.json. El contraste exige que escrito_en(n)
#            quede a 2 s o menos de t0, los dos en el reloj de la base; parar avisa ya si no es así.
#            No se ejecuta dos veces en la misma ejecución: si ya hay registro o marca t0, se niega.
#
# Variables de entorno, ninguna sensible: las del origen, como en restaurar-respaldo.sh de la
# configuración de aplicación de Azure (SUSCRIPCION, GRUPO_RECURSOS, CLUSTER, NAMESPACE, IMAGEN,
# SECRETO_NOMBRE, SECRETO_CLAVE, PG_HOST, PG_PUERTO, DB_USUARIO y DB_NOMBRE), más EJECUCION y TRABAJO
# (carpeta de la ejecución). La contraseña llega al pod desde el Secret de la base, no desde la
# definición del pod.
#
# Requisitos: bash, az con sesión iniciada, kubectl, jq y date de GNU.
# Código de salida: 0 si el sondeo arranca escribiendo (iniciar) o escribía y paró dentro de la
# tolerancia (parar); 1 si no; 2 si los argumentos o el entorno no son válidos o falta una
# herramienta, y entonces no se toca nada.
set -uo pipefail

# La misma tolerancia que el contraste y que la frontera del respaldo
TOLERANCIA_US=2000000
pod=sondeo
auxiliar=sondeo-parada
dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

uso() { echo "ERROR: $*" >&2; exit 2; }
fallo() { echo "FALLO: $*" >&2; exit 1; }

[ $# -eq 1 ] || uso "uso: $0 iniciar|parar"
accion=$1
case "$accion" in iniciar | parar) ;; *) uso "uso: $0 iniciar|parar" ;; esac

for v in SUSCRIPCION GRUPO_RECURSOS CLUSTER NAMESPACE IMAGEN SECRETO_NOMBRE SECRETO_CLAVE \
         PG_HOST PG_PUERTO DB_USUARIO DB_NOMBRE EJECUCION TRABAJO; do
  [ -n "${!v:-}" ] || uso "falta la variable $v"
done
for h in az kubectl jq date; do
  command -v "$h" >/dev/null 2>&1 || uso "falta la herramienta $h"
done
[ -d "$TRABAJO" ] || uso "no existe la carpeta TRABAJO: $TRABAJO"
[ -f "$dir/bucle-sondeo.sh" ] || uso "no está $dir/bucle-sondeo.sh"
parada="$TRABAJO/sondeo-parada.json"
inicio="$TRABAJO/sondeo-inicio.json"
if [ "$accion" = iniciar ] && [ -e "$inicio" ]; then
  uso "ya existe $inicio: el sondeo de esta ejecución ya se inició"
fi
if [ "$accion" = parar ] && [ -e "$parada" ]; then
  uso "ya existe $parada: el sondeo de esta ejecución ya se paró"
fi
if [ "$accion" = parar ] && [ -f "$TRABAJO/marcas.tsv" ] \
   && awk -F'\t' -v ej="$EJECUCION" '$2 == ej && $4 == "t0" { hay = 1 } END { exit !hay }' "$TRABAJO/marcas.tsv"; then
  uso "$TRABAJO/marcas.tsv ya tiene la marca t0 de $EJECUCION: no se escribe otra"
fi

# Mismo formato que las marcas de los runbooks y los workflows: hora UTC, ejecución, entorno, texto.
# Con MARCA_HORA, la marca lleva esa hora en lugar de la actual.
marca() {
  printf '%s\t%s\t%s\t%s\n' "${MARCA_HORA:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}" "$EJECUCION" recuperacion "$*" \
    | tee -a "$TRABAJO/marcas.tsv"
}

tmp=$(mktemp -d)
export KUBECONFIG="$tmp/kubeconfig"
limpiar() {
  kubectl delete pod "$auxiliar" -n "$NAMESPACE" --ignore-not-found --wait=false >/dev/null 2>&1
  rm -rf "$tmp"
}
trap limpiar EXIT

# kubeconfig propio en el directorio temporal: no toca ~/.kube/config de quien ejecuta
az aks get-credentials --subscription "$SUSCRIPCION" -g "$GRUPO_RECURSOS" -n "$CLUSTER" \
  --file "$KUBECONFIG" --only-show-errors || fallo "no se pudo obtener el kubeconfig de $CLUSTER"

# Pod en el namespace del Secret de la base, como el de restaurar-respaldo.sh: la imagen postgres no
# cumple la política restricted del namespace de la aplicación. $1 = nombre, $2 = comando en JSON.
manifiesto_pod() {
  jq -n --arg nombre "$1" --argjson comando "$2" --arg ns "$NAMESPACE" --arg imagen "$IMAGEN" \
    --arg host "$PG_HOST" --arg puerto "$PG_PUERTO" --arg usuario "$DB_USUARIO" \
    --arg base "$DB_NOMBRE" --arg secreto "$SECRETO_NOMBRE" --arg clave "$SECRETO_CLAVE" '{
    apiVersion: "v1",
    kind: "Pod",
    metadata: {name: $nombre, namespace: $ns, labels: {"app.kubernetes.io/name": "sondeo"}},
    spec: {
      restartPolicy: "Never",
      automountServiceAccountToken: false,
      terminationGracePeriodSeconds: 5,
      securityContext: {runAsNonRoot: true, runAsUser: 999, seccompProfile: {type: "RuntimeDefault"}},
      containers: [{
        name: "postgres",
        image: $imagen,
        command: $comando,
        securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}},
        env: [
          {name: "PGHOST", value: $host},
          {name: "PGPORT", value: $puerto},
          {name: "PGUSER", value: $usuario},
          {name: "PGDATABASE", value: $base},
          {name: "PGSSLMODE", value: "require"},
          {name: "PGCONNECT_TIMEOUT", value: "5"},
          {name: "PGAPPNAME", value: "sondeo"},
          {name: "PGPASSWORD", valueFrom: {secretKeyRef: {name: $secreto, key: $clave}}}
        ]
      }]
    }
  }'
}
fase() { kubectl get pod "$1" -n "$NAMESPACE" -o jsonpath='{.status.phase}' 2>/dev/null; }
registro() { kubectl logs "$1" -n "$NAMESPACE" 2>/dev/null; }
# Campos separados por «|»: con un tabulador, read juntaría los campos vacíos (n sin filas)
sql_en() {
  kubectl exec "$1" -n "$NAMESPACE" -- psql -X -q -tA -F '|' -v ON_ERROR_STOP=1 -c "$2"
}
borrar_sondeo() { kubectl delete pod "$pod" -n "$NAMESPACE" --ignore-not-found --wait=true >/dev/null 2>&1; }

SQL_HORA="SELECT (extract(epoch FROM clock_timestamp()) * 1000000)::bigint"
# n, filas y escrito_en(n) en microsegundos; sin filas, n y escrito_en(n) salen vacíos
SQL_ULTIMA="SELECT max(secuencia), count(*), (SELECT (extract(epoch FROM u.escrito_en) * 1000000)::bigint FROM public.sondeo u ORDER BY u.secuencia DESC LIMIT 1) FROM public.sondeo"

iniciar() {
  local salida f linea filas edad comando
  if kubectl get pod "$pod" -n "$NAMESPACE" >/dev/null 2>&1; then
    uso "ya hay un pod $pod en $NAMESPACE: se para con «$0 parar»"
  fi
  comando=$(jq -n --rawfile bucle "$dir/bucle-sondeo.sh" '["bash", "-c", $bucle]')
  manifiesto_pod "$pod" "$comando" | kubectl apply -f - >/dev/null || fallo "no se pudo crear el pod $pod"

  # Hasta 3 min para arrancar: descarga de la imagen y comprobaciones de la tabla
  salida=""
  for _ in $(seq 1 90); do
    salida=$(registro "$pod")
    grep -q '^SONDEO ESCRIBIENDO' <<<"$salida" && break
    f=$(fase "$pod")
    if [ "$f" = Failed ] || [ "$f" = Succeeded ]; then
      printf '%s\n' "$salida" >&2
      borrar_sondeo
      fallo "el sondeo terminó sin llegar a escribir (pod $f)"
    fi
    sleep 2
  done
  if ! grep -q '^SONDEO ESCRIBIENDO' <<<"$salida"; then
    printf '%s\n' "$salida" >&2
    borrar_sondeo
    fallo "el sondeo no empezó a escribir en 3 min"
  fi

  # Escribe de verdad: al menos una fila, y la última de hace 2 s o menos
  local hora_inicio=""
  for _ in $(seq 1 10); do
    sleep 1
    linea=$(sql_en "$pod" "SELECT count(*), coalesce((extract(epoch FROM clock_timestamp() - max(escrito_en)) * 1000)::bigint, -1) FROM public.sondeo") || continue
    filas=${linea%%|*}
    edad=${linea##*|}
    if [ "$filas" -ge 1 ] && [ "$edad" -ge 0 ] && [ "$edad" -le $((TOLERANCIA_US / 1000)) ]; then
      hora_inicio=$(date -u +%Y-%m-%dT%H:%M:%SZ)
      echo "SONDEO: escribiendo en $DB_NOMBRE de $PG_HOST ($filas filas, la última hace $edad ms)"
      break
    fi
  done
  if [ -z "$hora_inicio" ]; then
    registro "$pod" >&2
    borrar_sondeo
    fallo "el sondeo arrancó pero no escribe filas"
  fi

  # Periodo real: los cinco intervalos entre las filas 1 a 6. lag() se calcula antes del OFFSET, así
  # que el intervalo de la fila 2 es respecto de la 1.
  for _ in $(seq 1 20); do
    filas=$(sql_en "$pod" "SELECT count(*) FROM public.sondeo WHERE secuencia <= 6") || filas=0
    [ "$filas" = 6 ] && break
    sleep 1
  done
  intervalos=$(sql_en "$pod" "SELECT (extract(epoch FROM escrito_en - lag(escrito_en) OVER (ORDER BY secuencia)) * 1000000)::bigint FROM public.sondeo WHERE secuencia <= 6 ORDER BY secuencia OFFSET 1") \
    || intervalos=""
  if [ "$(grep -c '^[0-9][0-9]*$' <<<"$intervalos")" != 5 ]; then
    registro "$pod" >&2
    borrar_sondeo
    fallo "no se pudo medir el periodo del sondeo con sus seis primeras filas"
  fi
  jq -n --arg ejecucion "$EJECUCION" --arg hora "$hora_inicio" --arg intervalos "$intervalos" \
    --argjson tol "$TOLERANCIA_US" '
    ($intervalos | split("\n") | map(select(length > 0) | tonumber)) as $i
    | ($i | sort) as $o
    | {
        ejecucion: $ejecucion,
        marca_sondeo_inicio: $hora,
        filas_medidas: 6,
        intervalos_us: $i,
        periodo_min_us: $o[0],
        periodo_mediano_us: $o[2],
        periodo_max_us: $o[-1],
        tolerancia_us: $tol,
        margen_us: ($tol - $o[-1])
      }' >"$inicio" || { borrar_sondeo; fallo "no se pudo escribir $inicio"; }
  MARCA_HORA=$hora_inicio marca "sondeo inicio" >/dev/null
  jq -r 'def s: (. / 1000 | round) as $ms | ($ms | fabs) as $a | (if $ms < 0 then "-" else "" end) + ($a / 1000 | floor | tostring) + "," + ((1000 + ($a % 1000)) | tostring | .[1:]);
    "SONDEO: periodo con las filas 1 a 6: mínimo \(.periodo_min_us | s) s, mediana \(.periodo_mediano_us | s) s, máximo \(.periodo_max_us | s) s; margen hasta la tolerancia de \(.tolerancia_us | s) s: \(.margen_us | s) s"' "$inicio"
  if jq -e '.margen_us <= 0' "$inicio" >/dev/null; then
    echo "AVISO: el periodo del bucle llega a la tolerancia: la frontera del respaldo o la parada pueden fallar por el periodo, no por el sondeo" >&2
  fi
  echo "SONDEO: registro del inicio en $inicio"
}

parar() {
  local estado salida escribiendo=no paro=no via=$pod hora="" antes="" despues="" linea n filas escrito
  local t0_ns marca_t0
  # Si el sondeo no estaba escribiendo, t0 es el comienzo de parar
  t0_ns=$(date +%s%N)
  estado=$(fase "$pod")
  salida=$(registro "$pod")
  if [ "$estado" = Running ] && grep -q '^SONDEO ESCRIBIENDO' <<<"$salida" \
     && ! grep -q '^SONDEO PARADO' <<<"$salida"; then
    escribiendo=si
  fi

  if [ "$escribiendo" = si ]; then
    # El aviso y la hora de la base en la misma llamada: la hora queda a una conexión del aviso, y t0
    # es la hora de quien ejecuta justo antes de esa llamada
    antes=$(date +%s%N)
    t0_ns=$antes
    hora=$(kubectl exec "$pod" -n "$NAMESPACE" -- \
      bash -c "touch /tmp/parar && psql -X -q -tA -v ON_ERROR_STOP=1 -c \"$SQL_HORA\"") || hora=""
    despues=$(date +%s%N)
  fi
  # La marca t0 se escribe ya: aunque algo falle después, el desastre queda marcado
  marca_t0=$(date -u -d "@$((t0_ns / 1000000000))" +%Y-%m-%dT%H:%M:%SZ)
  MARCA_HORA=$marca_t0 marca t0 >/dev/null || fallo "no se pudo escribir la marca t0 en $TRABAJO/marcas.tsv"

  if [ "$escribiendo" = si ]; then
    # El bucle termina como mucho una vuelta después del aviso
    for _ in $(seq 1 30); do
      if grep -q '^SONDEO PARADO' <<<"$(registro "$pod")"; then paro=si; break; fi
      sleep 0.5
    done
  fi
  registro "$pod" >"$TRABAJO/sondeo.log"

  if [ "$paro" != si ]; then
    echo "AVISO: el sondeo no estaba escribiendo o no paró con el aviso (pod: ${estado:-no existe})." \
         "Se borra y la hora y n se leen desde un pod auxiliar." >&2
    borrar_sondeo
    kubectl delete pod "$auxiliar" -n "$NAMESPACE" --ignore-not-found --wait=true >/dev/null 2>&1
    manifiesto_pod "$auxiliar" '["sleep", "600"]' | kubectl apply -f - >/dev/null \
      || fallo "no se pudo crear el pod $auxiliar: no queda registro de la parada"
    kubectl wait "pod/$auxiliar" -n "$NAMESPACE" --for=condition=Ready --timeout=2m >/dev/null \
      || fallo "el pod $auxiliar no arrancó: no queda registro de la parada"
    via=$auxiliar
    if [ -z "$hora" ]; then
      antes=$(date +%s%N)
      hora=$(sql_en "$auxiliar" "$SQL_HORA") || hora=""
      despues=$(date +%s%N)
    fi
  fi
  [[ "$hora" =~ ^[0-9]+$ ]] || { borrar_sondeo; fallo "no se pudo leer la hora de la base: no queda registro de la parada"; }

  linea=$(sql_en "$via" "$SQL_ULTIMA") || { borrar_sondeo; fallo "no se pudo leer la última fila del sondeo"; }
  IFS='|' read -r n filas escrito <<<"$linea"
  borrar_sondeo

  jq -n --arg ejecucion "$EJECUCION" --arg escribiendo "$escribiendo" --arg paro "$paro" \
    --arg estado "${estado:-no existe}" --arg via "$via" --arg marca_t0 "$marca_t0" \
    --argjson t0 "$((t0_ns / 1000))" \
    --argjson antes "$((antes / 1000))" --argjson despues "$((despues / 1000))" --argjson hora "$hora" \
    --arg n "$n" --arg filas "$filas" --arg escrito "$escrito" '
    def numero: if . == "" then null else tonumber end;
    {
      ejecucion: $ejecucion,
      sondeo_escribiendo: ($escribiendo == "si"),
      sondeo_paro_con_aviso: ($paro == "si"),
      estado_pod: $estado,
      marca_t0: $marca_t0,
      t0_ejecutor_us: $t0,
      hora_leida_desde: $via,
      hora_ejecutor_antes_us: $antes,
      hora_ejecutor_despues_us: $despues,
      t0_servidor_us: $hora,
      desfase_us: ((($antes + $despues) / 2 | floor) - $hora),
      incertidumbre_desfase_us: (($despues - $antes) / 2 | ceil),
      n: ($n | numero),
      filas: ($filas | numero),
      escrito_en_n_us: ($escrito | numero),
      diferencia_n_t0_us: (if $escrito == "" then null else ($escrito | tonumber) - $hora end)
    }' >"$parada" || fallo "no se pudo escribir $parada"

  # Resumen y el mismo criterio que aplicará el contraste
  jq -r --argjson tol "$TOLERANCIA_US" '
    def s: (. / 1000 | round) as $ms | ($ms | fabs) as $a | (if $ms < 0 then "-" else "" end) + ($a / 1000 | floor | tostring) + "," + ((1000 + ($a % 1000)) | tostring | .[1:]);
    "SONDEO: n = \(.n // "sin filas") (\(.filas) filas); escrito_en(n) a \(.diferencia_n_t0_us // "-" | if type == "number" then s else . end) s de t0 en el reloj de la base; desfase \(.desfase_us | s) s (± \(.incertidumbre_desfase_us | s) s), positivo si quien ejecuta va por delante"' "$parada"
  if ! jq -e --argjson tol "$TOLERANCIA_US" '
      .sondeo_escribiendo and .sondeo_paro_con_aviso and .n != null and .filas == .n
      and (.diferencia_n_t0_us | fabs) <= $tol' "$parada" >/dev/null; then
    fallo "el sondeo no cumple lo que exige el contraste: escribiendo hasta t0, sin huecos y con escrito_en(n) a $((TOLERANCIA_US / 1000000)) s o menos de t0 (ver $parada)"
  fi
  echo "SONDEO: parado; registro en $parada"
}

"$accion"
