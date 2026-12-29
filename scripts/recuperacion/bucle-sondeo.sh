#!/usr/bin/env bash
# Bucle del sondeo de pérdida de datos. Corre dentro del pod «sondeo» (imagen postgres) que lanza
# scripts/recuperacion/sondeo.sh iniciar, con la conexión en las variables PG* del pod.
#
# 1. Crea la tabla public.sondeo si no existe, y no sigue si ya tiene filas: cada ejecución numera
#    desde 1, así que lo escrito es siempre el tramo 1..n.
# 2. Inserta (secuencia, clock_timestamp()) una vez por segundo: después de cada intento duerme solo
#    lo que falte para completar el segundo desde que empezó la vuelta. Si el intento tarda más de un
#    segundo, la vuelta siguiente empieza en el acto. secuencia es el contador del bucle, no una
#    secuencia de la base, para que no haya huecos. Si un INSERT falla, el siguiente intento lleva el
#    mismo número. ON CONFLICT DO NOTHING cubre el INSERT que se confirmó aunque psql informara de un
#    error: repetirlo no duplica ni falla.
#    Cada fila abre su propia conexión, aunque casi todo el coste por fila sea arrancar psql y
#    autenticarse: una conexión persistente que se cae dejaría el sondeo mudo sin aviso. Con una
#    conexión nueva por fila, un corte de red solo cuesta los intentos que dure.
# 3. Termina cuando existe el archivo de aviso /tmp/parar, que crea sondeo.sh parar: como mucho, una
#    vuelta más. La parada no depende de la señal que llega al borrar el pod: bash como PID 1 solo
#    atiende las señales con trap, y la imagen postgres declara SIGINT como señal de parada (STOPSIGNAL),
#    no SIGTERM. Con trap para las dos, borrar el pod también lo termina en el acto.
# 4. Después escribe «SONDEO PARADO <n>» y espera sin escribir, para que sondeo.sh parar pueda
#    consultar la base desde el pod antes de borrarlo.
#
# Líneas de la salida que lee sondeo.sh: «SONDEO ESCRIBIENDO», «SONDEO PARADO <n>» y, en el error
# estándar, «SONDEO ERROR …» y «SONDEO REINTENTO …».
set -u
# Borrar el pod sin pasar por parar lo termina en el acto: las esperas son interrumpibles
trap 'exit 143' TERM
trap 'exit 130' INT

aviso=/tmp/parar
# Cada llamada abre su conexión; timeout corta una conexión colgada para que el bucle reintente
psql_corto() { timeout 10 psql -X -q -v ON_ERROR_STOP=1 "$@"; }

if ! psql_corto -c "SET client_min_messages TO warning" \
     -c "CREATE TABLE IF NOT EXISTS public.sondeo (secuencia integer PRIMARY KEY, escrito_en timestamptz NOT NULL)" >/dev/null; then
  echo "SONDEO ERROR no se pudo crear la tabla public.sondeo" >&2
  exit 1
fi
if ! filas=$(psql_corto -tAc "SELECT count(*) FROM public.sondeo"); then
  echo "SONDEO ERROR no se pudo contar public.sondeo" >&2
  exit 1
fi
if [ "$filas" != 0 ]; then
  echo "SONDEO ERROR public.sondeo ya tiene $filas filas: cada ejecución empieza con la tabla vacía" >&2
  exit 1
fi

echo "SONDEO ESCRIBIENDO"
i=1
fallos=0
while [ ! -e "$aviso" ]; do
  # EPOCHREALTIME (bash 5): segundos y microsegundos; sin el separador, microsegundos enteros
  vuelta=${EPOCHREALTIME//[!0-9]/}
  if psql_corto -c "INSERT INTO public.sondeo VALUES ($i, clock_timestamp()) ON CONFLICT (secuencia) DO NOTHING" >/dev/null; then
    i=$((i + 1))
  else
    fallos=$((fallos + 1))
    echo "SONDEO REINTENTO $i (fallos: $fallos)" >&2
  fi
  resto=$((1000000 - (${EPOCHREALTIME//[!0-9]/} - vuelta)))
  if [ "$resto" -gt 0 ]; then
    sleep "$(printf '0.%06d' "$resto")" &
    wait $!
  fi
done
echo "SONDEO PARADO $((i - 1)) (fallos: $fallos)"
sleep infinity &
wait $!
