-- Carga del catálogo con guarda de idempotencia. db/seed_data.sql empieza con un TRUNCATE del
-- catálogo, así que solo se ejecuta si las tres tablas principales del catálogo están vacías.
-- Si alguna tiene datos (por ejemplo, editados desde el admin), no se toca nada.
--
-- Se ejecuta después del Job de migraciones, que crea las tablas.

SELECT NOT EXISTS (SELECT 1 FROM muscle_group)
   AND NOT EXISTS (SELECT 1 FROM equipment)
   AND NOT EXISTS (SELECT 1 FROM exercise) AS catalogo_vacio \gset

\if :catalogo_vacio
  \echo 'CARGA: catálogo vacío, se ejecuta db/seed_data.sql'
  \i /catalogo/seed_data.sql
\else
  \echo 'GUARDA: el catálogo ya tiene datos. No se carga.'
\endif
