# Registros de las mediciones

Esta carpeta contiene los registros completos de las ejecuciones medidas del trabajo. El documento cita de aquí las evidencias seleccionadas, y estos archivos son su respaldo íntegro.

Los dos procedimientos están documentados en la memoria: el manual en el Anexo B y el definido en código en el Anexo D. Los runbooks completos están en `k8s/docs/runbook-linea-base-produccion.md` y `terraform/docs/runbook-capa-entorno.md`. Las ejecuciones automatizadas se hacen con los workflows de GitHub Actions que describe `terraform/docs/runbook-workflows.md`.

## Organización

Hay una carpeta por ejecución, y su nombre es el identificador que la propia ejecución registra en cada línea de `marcas.tsv`. Las ejecuciones se agrupan por procedimiento.

| Carpeta | Procedimiento | Entorno | Papel en las mediciones |
|---|---|---|---|
| `manual/21-11-2026-a` | Manual | producción | Recorrido A, preparación. Deja el respaldo de referencia en S3 y no cuenta para la media |
| `manual/21-11-2026-b1` | Manual | producción | Recorrido B, repetición 1 |
| `manual/22-11-2026-b1` | Manual | producción | Recorrido B, repetición 2 |
| `manual/22-11-2026-b2` | Manual | producción | Recorrido B, repetición 3 |
| `codigo/28-11-2026-dev` | Código | desarrollo | Ciclo completo en el entorno de desarrollo |
| `codigo/30-11-2026-a` | Código | producción | Repetición 1 |
| `codigo/30-11-2026-b` | Código | producción | Repetición 2 |
| `codigo/30-11-2026-c` | Código | producción | Repetición 3 |
| `automatizado/<ejecucion>` | Automatizado | desarrollo o producción | Una carpeta por ejecución de un workflow, con el artefacto `mediciones-<ejecucion>` descargado tal cual (apartado 6 de `terraform/docs/runbook-workflows.md`). Un ciclo de creación y destrucción con `infraestructura.yml` lleva un identificador `DD-MM-AAAA-x`, y un despliegue con `despliegues.yml` uno `DD-MM-AAAA-<entorno>-<commit corto>` |

La carpeta de una ejecución corresponde al instrumento con que se hizo, no al origen del entorno. Una ejecución desde la terminal va en `codigo/` aunque el entorno lo levantara un workflow.

`automatizado/serie.tsv` es la hoja de la serie automatizada. Tiene una línea por ejecución, con la etiqueta de la serie a la que pertenece, su identificador, los de GitHub, el commit, la etiqueta, el resultado y las incidencias (apartado 7 de `terraform/docs/runbook-workflows.md`).

Junto a las tres carpetas de procedimiento hay otras dos que no contienen ejecuciones medidas:
- `validacion`: las ejecuciones de validación del instrumento, declaradas antes de lanzarlas (apartado «Ejecuciones de validación»);
- `evidencias`: las salidas que respaldan las comprobaciones que cita el Anexo E.

| Archivo | Qué demuestra |
|---|---|
| `evidencias/paso-5-controles-prod.txt` | Salida del paso 5.6 del runbook de la capa de entorno sobre el entorno de producción: credencial federada del backend, emisor OIDC e identidad de carga de trabajo del clúster, acceso público de PostgreSQL deshabilitado, reglas del grupo de seguridad de la subred de la base y enlace de la zona DNS privada |
| `evidencias/validacion-comprobar-entornos-ep3.tsv` | Registro de `scripts/validar-comprobar-entornos.sh` sobre el script del cierre de EP3: `scripts/comprobar-entornos.sh` detecta cada fallo inyectado con el código de salida de su comprobación y no da falsos positivos en los controles negativos. La cabecera lleva el blob y el último commit del script validado, el commit del repositorio, la fecha de ejecución y cuántos casos son fallos inyectados y cuántos controles negativos |
| `evidencias/validacion-comprobar-entornos-ep5.tsv` | Registro de `scripts/validar-comprobar-entornos.sh` sobre el script que compara cada entorno con `terraform/entorno/especificacion.json`. Repite los casos de la evidencia anterior y añade los de la especificación, los avisos de los registros y los controles negativos de un parámetro permitido dentro de su margen y de una variable fuera de alcance. El caso 81 cubre el hallazgo de esta validación, descrito en `terraform/README.md`: el aviso de código distinto de la etiqueta no contaba los archivos nuevos sin versionar. Los casos 82 a 85 cubren el motivo del descarte de `ciclo-automatizado-2` («Etiquetas del instrumento»): tipos, nombres y grupos de Azure con otra caja en el inventario, y un grupo distinto que sigue fallando. La cabecera lleva además los blobs de la especificación y del arnés, los registros de dev y de prod que tocan los casos, y cuántos casos son avisos |
| `evidencias/hallazgo-aviso-sin-versionar.tsv` | Registro original del ensayo de `scripts/validar-comprobar-entornos.sh` en el que apareció el hallazgo descrito en `terraform/README.md`. Con el script sin corregir, los casos 2, 3, 4 y 13 añaden archivos sin versionar y terminan con 0 avisos. Las líneas de nota del principio dicen que ese script (blob `2b709648d93e`) y ese arnés no están en el historial. El resto del registro va sin cambios |
| `evidencias/validacion-verificar-funcional-ep5.tsv` | Registro de `scripts/validar-verificar-funcional.sh`: `scripts/verificar-funcional.sh` contra una API simulada, con un fallo inyectado por caso, y controles negativos entre los que están los reintentos que acaban bien. Cada caso registra cuántos segundos tardó, y los que fijan un máximo lo cumplen: acreditan el tiempo acotado de los intentos fallidos. La cabecera lleva el blob y el último commit del script, el blob del arnés, el commit del repositorio, las versiones de las herramientas, la fecha y cuántos casos son fallos inyectados y cuántos controles negativos |
| `evidencias/validacion-verificar-funcional-ep6.tsv` | El mismo registro sobre el script con `--resolver`. Los casos 1 a 35 son los de la evidencia anterior y dan lo mismo. Los casos 36 a 43 cubren la opción con un nombre que no resuelve nunca: solo se llega a la API con ella, y el certificado se verifica contra el nombre. El 38 pasa con un certificado de una CA de prueba para ese nombre; el 39, con el de otro nombre, falla, así que la opción no desactiva la verificación |
| `evidencias/validacion-comprobar-congelacion-ep6.tsv` | Registro de `scripts/validar-comprobar-congelacion.sh`: `scripts/comprobar-congelacion.sh` en repositorios git temporales con etiquetas y cambios en las rutas de las dos series (`ciclo-automatizado` y `recuperacion`). Incluye los tres casos en que no puede saber si hay congelación y termina con 2: fuera de un repositorio git, en un clon superficial sin etiquetas, como el checkout por defecto de GitHub Actions, y con un commit que no existe aunque no haya etiquetas. Antes, los tres salían con 0, como ajuste. La cabecera lleva los blobs del script y del arnés, el commit del repositorio, la versión de git, la fecha y los recuentos por clase de caso |
| `evidencias/validacion-verificar-equivalencia-ep5.tsv` | Registro de `scripts/validar-verificar-equivalencia.sh`: `scripts/verificar-equivalencia.sh` contra un entorno simulado, con un fallo inyectado por caso en cada comprobación de las cinco dimensiones, consultas que no se pueden hacer, entradas no válidas y controles negativos. Uno de ellos cambia todo lo que la declaración no fija, y el script sigue en 0 y lo registra como dato. Los casos 76 a 79 cubren el motivo del descarte de `ciclo-automatizado-2`: el 76 repite lo que devolvió Azure en la ejecución de validación, el 77 y el 78 ponen tipos y nombres con otra caja, y el 79 un grupo distinto que sigue fallando. La cabecera lleva el blob y el último commit del script, los blobs de la especificación y del arnés, el commit del repositorio, los inventarios de los que salen los datos de ejemplo, las versiones de las herramientas, la fecha y los recuentos por clase de caso |
| `evidencias/oidc-github-prod.txt` | Registro completo del workflow de prueba de autenticación lanzado sobre el entorno `prod`. Muestra el token federado que emite GitHub, el inicio de sesión en Azure y en AWS por OIDC, y que las credenciales de AWS son temporales y quedan enmascaradas |

## Etiquetas del instrumento

Cada serie automatizada se cita por la etiqueta con que se congeló el instrumento (apartado 8 de `terraform/docs/runbook-workflows.md`). Una etiqueta no se mueve: cuando el instrumento cambia, se crea la siguiente y aquí se anota el motivo.

| Etiqueta | Commit | Estado | Motivo |
|---|---|---|---|
| `ciclo-automatizado-1` | `d1e7fab` | Serie completa: 8 ciclos y 10 despliegues, en `automatizado/serie.tsv` | — |
| `ciclo-automatizado-2` | `45bef56` | Descartada sin ninguna serie, tras la ejecución de validación `27-12-2026-validacion` | Después de la serie 1 cambió el instrumento: `scripts/comprobar-entornos.sh` lee `terraform/entorno/especificacion.json`; el paso 9 de `infraestructura.yml` ejecuta la verificación funcional y la de equivalencia; la verificación de `despliegues.yml` usa `scripts/verificar-funcional.sh`; lo congelado incluye los dos scripts de verificación, y los scripts tienen el modo ejecutable. **Descarte:** la ejecución de validación dio un FALLO falso en el paso 9.10. `scripts/verificar-equivalencia.sh` y la comprobación 13 de `scripts/comprobar-entornos.sh` comparaban distinguiendo mayúsculas los tipos, nombres y grupos de Azure, que Azure devuelve con la caja de cada llamada: el inventario trajo el grupo de nodos como `mc_rg-…` y la especificación lo escribe `MC_rg-…`. Los dos scripts están congelados, así que corregirlos cambia el instrumento |
| `ciclo-automatizado-3` | `0329fdc` | Sin ninguna serie: la sustituye `ciclo-automatizado-4` por un cambio del instrumento, no por un fallo | El de `ciclo-automatizado-2` con esa comparación sin distinguir mayúsculas en los dos scripts, y sus validaciones con los casos que la cubren |
| `ciclo-automatizado-4` | [COMPLETAR: commit al crearla] | Vigente | El de `ciclo-automatizado-3` con dos cambios para la recuperación en AWS. `scripts/verificar-funcional.sh` admite `--resolver`, para verificar un entorno antes de que el nombre apunte a él. `scripts/comprobar-congelacion.sh` comprueba también la serie `recuperacion`, y termina con 2 fuera de un repositorio git, en un clon superficial sin etiquetas o con un commit que no existe, donde antes pasaba como ajuste. Las dos validaciones tienen sus casos y su evidencia |

## Ejecuciones de validación

Validan el instrumento: no miden, no se anotan en `automatizado/serie.tsv` y su registro va en `validacion/<ejecucion>/`. Se declaran aquí antes de lanzarlas («Ejecuciones de validación», apartado 8 de `terraform/docs/runbook-workflows.md`).

Declaradas el 27-12-2026. Hay un solo ciclo con el sufijo `-validacion` y un solo despliegue: el primero de dev con ese entorno en pie. La fecha de cada identificador es la del día en que se lanza.

| Ejecución | Workflow | Entorno | Etiqueta | Qué comprueba | Resultado |
|---|---|---|---|---|---|
| `<DD-MM-AAAA>-validacion` | `infraestructura.yml`, crear y destruir | dev | `ciclo-automatizado-2` | La primera ejecución real de los pasos 9.9 y 9.10. En un entorno real: la forma de las salidas que lee `scripts/verificar-equivalencia.sh` (`az aks show`, el servidor PostgreSQL, las imágenes de los controladores, el servidor del kubeconfig y el recurso Gateway), `dig` en el ejecutor de GitHub, si la IP del Gateway lleva etiquetas, el canal de actualización efectivo de los nodos, el plan de la infraestructura con la aplicación en pie y la duración del paso 9 | `27-12-2026-validacion`, en `validacion/27-12-2026-validacion/`. Crear (GitHub 52168057803, commit `45bef56`) terminó con fallo en el paso 9, fuera de la medición: todas sus comprobaciones dan OK salvo «recursos etiquetados» del 9.10, un FALLO falso. El inventario devuelve el grupo de nodos como `mc_rg-…` en el NSG de los nodos y en la IP del Gateway, la especificación lo escribe `MC_rg-…` y la comparación distinguía mayúsculas. Es el motivo del descarte de `ciclo-automatizado-2` («Etiquetas del instrumento»). Lo declarado: ninguna comprobación queda sin verificar, así que las salidas tienen la forma que lee el script y el kubeconfig apunta al clúster; `dig` responde desde el ejecutor; la IP del Gateway lleva etiquetas y está en el inventario; el canal de los nodos es `NodeImage` (`upgradeChannel` `none`); el plan de la infraestructura con la aplicación en pie no tiene cambios; el paso 9 duró 1 min 13 s (20:48:57 a 20:50:10 en GitHub, porque no tiene marcas). Destruir se lanzó dos veces. La primera (52173378063) destruyó el entorno. La segunda (52174525385) no encontró nada que destruir: omitió los pasos 10 y 11, y su inventario final dio sin residuales. `marcas.tsv` es el del artefacto de la segunda, con sus cuatro marcas de más. Es el criterio contrario al del orden 16 de la serie: allí se tomó el registro de la primera destrucción porque el ciclo se medía y las marcas duplicadas estropean el tramo. Aquí no se mide nada, las cuatro marcas de más no entran en ningún cálculo y que la segunda destrucción no encontrara nada acredita que la primera terminó |
| `<DD-MM-AAAA>-dev-<commit>` | `despliegues.yml` | dev | `ciclo-automatizado-2` | La verificación del despliegue con `scripts/verificar-funcional.sh`, el archivo `verificacion-funcional.txt` del artefacto y su línea en el resumen de la ejecución | `27-12-2026-dev-5c57e27` (GitHub 52170312720, commit `5c57e27`, «frontend: color de validación»), correcta, en `validacion/27-12-2026-dev-5c57e27/`. `verificacion-funcional.txt` tiene las tres comprobaciones en OK y 0 reintentos, y la verificación duró 23 s. La línea `RESULTADO` de ese archivo aparece en el resumen de la ejecución, con los reintentos. Los digests de la etiqueta `5c57e27` están en `validacion/imagenes-5c57e27/imagenes.tsv`, el artefacto `imagenes-5c57e27` |

## Archivos

- `marcas.tsv`: una línea por marca de tiempo, con la hora UTC, el identificador de la ejecución, el recorrido o el entorno, y el nombre de la marca. Lo escribe la función `marca` que define el paso 0 de cada runbook. De aquí salen todos los tiempos que reporta la memoria.
- `inventario-N.tsv`: salida de `scripts/inventario-recursos.sh` en el paso N del runbook correspondiente. Lista cada recurso con su nube, su entorno, la ejecución que lo creó, su tipo, su nombre y su grupo. En el ciclo definido en código, el paso 5 es posterior a crear la infraestructura, el 10 posterior a destruir la aplicación y el 11 posterior a destruir la infraestructura. En el ciclo manual, el paso 16 es el de la destrucción.
- `<entorno>-<configuración>-apply.log` y `<entorno>-<configuración>-destroy.log`: salida íntegra de cada `terraform apply` y `terraform destroy`, redirigida al archivo mientras el comando corría y sin edición posterior. Se generó con `-no-color`, de modo que no lleva códigos de color, y cada ejecución se añade al final en lugar de sobrescribir, así que un apply repetido tras un fallo deja las dos salidas en el mismo archivo. Las líneas `Creation complete after` y `Destruction complete after` dan la duración de cada recurso, y las `Still creating` la espera del proveedor.

En las carpetas de `automatizado/` los archivos tienen el mismo formato y los mismos nombres. Además:

- **Marcas del arranque.** `marcas.tsv` incluye `requisitos inicio` y `requisitos fin`. Delimitan el tramo en que el ejecutor obtiene el repositorio, instala Terraform e inicia sesión en las nubes; en la destrucción, también los `terraform init` que la terminal ya tenía hechos. Ese tramo no pertenece a ningún paso numerado.
- **Inventario final de la destrucción.** Después de `11 fin`, en el mismo sitio que en el runbook, vienen `11 inventario inicio` y `11 inventario fin`: la segunda se escribe cuando `scripts/inventario-recursos.sh` confirma, con código 0, que no queda ningún recurso del entorno. `inventario-11.tsv` es el de esa consulta.
- **Verificación del paso 9.** Los ciclos posteriores a la serie `ciclo-automatizado-1` traen además `verificacion-funcional.txt`, la salida de `scripts/verificar-funcional.sh`, y `equivalencia-9.tsv`, el registro de `scripts/verificar-equivalencia.sh`, con el inventario que consultó en `equivalencia-9-inventario.tsv`. Los de la serie no los tienen.
- **Ejecuciones fallidas.** Una ejecución que falla añade `abortada <paso>` y conserva lo registrado hasta el fallo.
- **Carpetas de despliegue.** Las de `despliegues.yml` tienen solo `marcas.tsv` y `<entorno>-aplicacion-apply.log`, la salida del apply que despliega la etiqueta nueva:
  - las marcas empiezan con `commit` y `push`, que llevan la hora del commit y la del push, no la de la ejecución;
  - siguen las de cada etapa: `comprobaciones`, `construccion` y `publicacion` en desarrollo o `promocion` en producción, `requisitos`, `despliegue` y `verificacion`, cada una con `inicio` y `fin`;
  - en una ejecución completa, la última es `verificacion fin`.

## Lo que no está

- `manual/22-11-2026-b2` no conserva su inventario. En el procedimiento manual la comprobación del inventario es una verificación posterior al tramo medido, en el paso 16.6, y esa salida no se guardó.
- Solo `codigo/30-11-2026-b` conserva el `inventario-10`, el intermedio entre las dos destrucciones. Es también una verificación fuera del tramo medido, en el paso 10.4, y se ejecutó una sola vez. El que sí existe cuenta los mismos trece recursos que el `inventario-5`, que es lo que el runbook predice mientras la infraestructura sigue en pie.
- La ejecución de desarrollo es anterior a la convención de nombrar el inventario por su paso, así que sus archivos conservan la marca de tiempo local. El de las 17:23 es posterior a crear la infraestructura y el de las 18:30 posterior a destruirla. Los tres intermedios son comprobaciones repetidas durante la destrucción.
- Las ejecuciones manuales no tienen registros de Terraform porque el procedimiento no lo usa.
- Las evidencias se tomaron después de las series medidas. Comprueban controles que no cambian entre ejecuciones, de modo que no forman parte de ninguna medición y no aparecen en la tabla de ejecuciones.

## Contenido sensible

Ningún archivo contiene secretos. Los inventarios listan tipos y nombres de recursos, incluidos los nombres de los secretos de Secrets Manager pero no sus valores. Las salidas de Terraform se generaron con `-no-color` y no incluyen valores marcados como sensibles.

El registro del workflow contiene identificadores de suscripción, de tenant y de cuenta de AWS, además del ARN del rol que asume GitHub. No son secretos y sin credenciales no dan acceso a nada. El identificador de cliente de la aplicación de Azure y las credenciales temporales de AWS aparecen enmascarados, porque GitHub los trata como valores sensibles.
