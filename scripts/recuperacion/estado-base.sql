-- Estado de la base: la referencia del manifiesto del respaldo y lo que se comprueba al restaurar.
-- Lo usan scripts/recuperacion/respaldo.sh, dentro de la transacción de la instantánea exportada, y
-- la restauración en RDS, después de restaurar: los dos lados se calculan con la misma consulta.
--
-- Devuelve un solo documento JSON, en una línea:
--   migraciones  lista de [app, name] de django_migrations, ordenada;
--   tablas       conteo exacto, con count(*), de cada tabla del esquema public;
--   sondeo       filas, secuencia mínima y máxima, y escrito_en de la fila con la secuencia máxima:
--                en microsegundos desde 1970 en UTC, que no dependen de la zona horaria de la sesión,
--                y en texto ISO 8601 en UTC, para leerlo.
-- Falla si no existe django_migrations o sondeo: un estado sin ellas no sirve de referencia.
-- Sin metacomandos de psql, para que se pueda incluir dentro de otro guion.
SELECT json_build_object(
  'migraciones', (
    SELECT coalesce(json_agg(json_build_array(m.app, m.name) ORDER BY m.app, m.name), '[]'::json)
    FROM public.django_migrations m
  ),
  'tablas', (
    -- query_to_xml ejecuta el count(*) de cada tabla en la misma sentencia, y por tanto en la misma
    -- instantánea que el resto del documento
    SELECT coalesce(json_object_agg(
             format('%s.%s', n.nspname, c.relname),
             (xpath('/row/n/text()',
                    query_to_xml(format('SELECT count(*) AS n FROM %I.%I', n.nspname, c.relname),
                                 false, true, '')))[1]::text::bigint
             ORDER BY c.relname), '{}'::json)
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public'
      AND c.relkind IN ('r', 'p')
      AND NOT c.relispartition
  ),
  'sondeo', (
    SELECT json_build_object(
      'filas', count(*),
      'min', min(s.secuencia),
      'max', max(s.secuencia),
      'escrito_en_max_us', (
        SELECT (extract(epoch FROM u.escrito_en) * 1000000)::bigint
        FROM public.sondeo u ORDER BY u.secuencia DESC LIMIT 1
      ),
      'escrito_en_max', (
        SELECT to_char(u.escrito_en AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
        FROM public.sondeo u ORDER BY u.secuencia DESC LIMIT 1
      )
    )
    FROM public.sondeo s
  )
);
