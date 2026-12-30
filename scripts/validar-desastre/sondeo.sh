#!/usr/bin/env bash
# sondeo.sh falso para scripts/validar-desastre.sh: se copia junto a desastre.sh en el directorio
# temporal. Solo atiende parar, como el de verdad: con FALSO_PARAR distinto de 2 escribe la marca t0
# en $TRABAJO/marcas.tsv, con la hora de quien ejecuta truncada al segundo, y $TRABAJO/sondeo-parada.json
# con marca_t0 y t0_ejecutor_us; después sale con FALSO_PARAR (0 si falta). Con FALSO_PARAR=2 no
# escribe nada, como el de verdad cuando se niega. FALSO_PARAR_MARCA cambia la marca y no el registro:
# no la escribe; desplazada la escribe 1 s después de la hora registrada; doble la escribe dos veces.
# La llamada queda en $LLAMADAS: hora en microsegundos, herramienta, KUBECONFIG y argumentos.
printf '%s\tsondeo.sh\t%s\t%s\n' "$(date +%s%6N)" "${KUBECONFIG:-}" "$*" >>"$LLAMADAS"
codigo=${FALSO_PARAR:-0}
if [ "${1:-}" = parar ] && [ "$codigo" != 2 ]; then
  t0_us=$(date +%s%6N)
  marca=$(date -u -d "@$((t0_us / 1000000))" +%Y-%m-%dT%H:%M:%SZ)
  case "${FALSO_PARAR_MARCA:-si}" in
    si) printf '%s\t%s\trecuperacion\tt0\n' "$marca" "$EJECUCION" >>"$TRABAJO/marcas.tsv" ;;
    desplazada)
      printf '%s\t%s\trecuperacion\tt0\n' "$(date -u -d "@$((t0_us / 1000000 + 1))" +%Y-%m-%dT%H:%M:%SZ)" "$EJECUCION" \
        >>"$TRABAJO/marcas.tsv"
      ;;
    doble) printf '%s\t%s\trecuperacion\tt0\n' "$marca" "$EJECUCION" "$marca" "$EJECUCION" >>"$TRABAJO/marcas.tsv" ;;
  esac
  printf '{"ejecucion": "%s", "marca_t0": "%s", "t0_ejecutor_us": %s}\n' "$EJECUCION" "$marca" "$t0_us" \
    >"$TRABAJO/sondeo-parada.json"
fi
exit "$codigo"
