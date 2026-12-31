# Runbook: workflows de GitHub Actions

Este documento explica cómo se lanzan los workflows de `.github/workflows/`, qué entradas admiten, qué producen y cómo se recogen sus registros para las mediciones. Los pasos que ejecutan son los de `terraform/docs/runbook-capa-entorno.md`. Este documento no los repite: indica qué paso de ese runbook corresponde a cada parte del workflow.

| Workflow | Archivo | Cuándo se ejecuta | Qué hace |
|---|---|---|---|
| Prueba de autenticación | `prueba-autenticacion.yml` | A demanda | Inicia sesión en Azure y en AWS con OIDC (paso 8 de `terraform/docs/runbook-arranque-capa-base.md`) |
| Comprobar entornos | `comprobar-entornos.yml` | Pull request y push a `master` o a la rama `dev` que tocan `terraform/entorno/`, `k8s/`, `db/`, `mediciones/automatizado/`, `scripts/comprobar-entornos.sh` o el propio workflow; a demanda | `scripts/comprobar-entornos.sh`, sin credenciales |
| Infraestructura | `infraestructura.yml` | Pull request que toca `terraform/`, `k8s/` o `db/`; a demanda | En pull request: formato, validación y plan. A demanda: crear o destruir un entorno |
| Despliegues | `despliegues.yml` | Push a la rama `dev` o a `master` que toca el contenido desplegable | Comprobaciones, construcción, publicación, despliegue y verificación: la rama `dev` llega al entorno `dev` y `master` a `prod` |
| Réplica de imágenes | `replicar-imagenes.yml` | Al terminar bien Despliegues en la rama `dev`; a demanda, con una etiqueta | Copia a ECR las imágenes de esa etiqueta, con el mismo digest que en el ACR |
| Recuperación | `recuperacion.yml` | A demanda: lo lanza `scripts/recuperacion/desastre.sh` o, para destruir, quien opera | Recuperar en AWS, del paso 2 al 10 de `terraform/docs/runbook-recuperacion.md`, o destruir la recuperación (apartado 9) |

En este documento, una ejecución **automatizada** es un ciclo completo hecho con el workflow. El mismo ciclo ejecutado con Terraform desde la terminal (`terraform/docs/runbook-capa-entorno.md`) se llama ejecución **desde la terminal**.

**Versiones fijas.** Los workflows usan Terraform 1.17.1 y kubectl v1.35.10, con kustomize v5.7.1, las mismas que la terminal. kubectl se descarga de `dl.k8s.io` y se comprueba su SHA256 (`KUBECTL_SHA256`). Está fijado porque Terraform renderiza el overlay de `k8s/` con `kubectl kustomize`: otra versión podría generar otros manifiestos y otro plan, y la ejecución ya no se compararía con la de la terminal.

## 0. Configuración previa (una vez)
1. Variables de repositorio del paso 7 de `terraform/docs/runbook-arranque-capa-base.md`: `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID`, `AWS_ROLE_ARN`, `AWS_REGION` y `ACR_SERVIDOR`.
2. Variables del entorno de GitHub `prod`, solo para entornos con `datos = "respaldo"`: los `VersionId` del respaldo y de los conteos que anota el paso 14 de `k8s/docs/runbook-linea-base-produccion.md` en la hoja de registro. Son los mismos `TF_VAR_respaldo_version` y `TF_VAR_conteos_version` del paso 6.2 del runbook de la capa de entorno.
   ```bash
   gh variable set RESPALDO_VERSION --env prod --body <version-id-del-respaldo>
   gh variable set CONTEOS_VERSION  --env prod --body <version-id-de-los-conteos>
   ```
3. Rama `dev`, creada desde `master`. Sus commits se despliegan en el entorno `dev`; los de `master`, en `prod`.
4. Verificación:
   - `gh variable list` muestra las variables del punto 1;
   - `git ls-remote --heads origin dev` devuelve la rama;
   - `gh variable list --env prod` muestra `RESPALDO_VERSION` y `CONTEOS_VERSION`;
   - el workflow «Prueba de autenticación» termina bien con `dev` y con `prod`.

## 1. Pull request
Se ejecuta solo, en cada pull request que toca `terraform/`, `k8s/`, `db/` o el propio workflow. Ningún job modifica recursos ni estados.

| Job | Credenciales | Qué hace |
|---|---|---|
| Directorios afectados | No | Lista los directorios raíz de Terraform que toca el cambio. Un cambio en un módulo afecta a todos los entornos de su configuración. Uno en `k8s/` o `db/`, a todos los de la aplicación |
| Formato y validación | No | Para cada directorio: `terraform fmt -check -diff`, también sobre `modulos/`, y `terraform init -backend=false -lockfile=readonly` seguido de `terraform validate` |
| Plan | OIDC del entorno | Para cada directorio de entorno: `terraform init` con el estado remoto y `terraform plan -lock=false` |

- La comprobación de paridad entre entornos la hace «Comprobar entornos» en el mismo pull request.
- La capa base solo pasa formato y validación: sus `terraform.tfvars` no están en el repositorio.
- El plan de aplicación solo se calcula si la infraestructura del mismo entorno está aplicada. Si no lo está, el job lo indica con un aviso y no hace el plan.
- El plan de aplicación usa los valores de sesión con que se aplicó la aplicación por última vez (salida `valores_sesion`). Si la aplicación no está aplicada, usa la etiqueta del commit del pull request, `letsencrypt-staging` y las variables del punto 0.2.
- `-lock=false`: el plan no espera ni bloquea a una creación o destrucción en curso del mismo entorno.
- Cada job de plan usa el entorno de GitHub de su directorio, porque el rol de AWS solo admite ese subject. Por eso aparece como despliegue en ese entorno.

Resultado: el resumen de cada job de plan muestra la línea `Plan:` o `No changes`.

## 2. Crear un entorno
Un entorno cada vez, igual que desde la terminal (cuota de la región). Requisitos: los del paso 0 y los requisitos de la aplicación del paso 6 del runbook de la capa de entorno. Las herramientas y la sesión de `az` y de AWS las pone el workflow; las imágenes tienen que estar ya en el ACR.

```bash
gh workflow run infraestructura.yml -f accion=crear -f entorno=dev \
  -f ejecucion=DD-MM-AAAA-x -f tag_imagenes=<etiqueta-de-las-imagenes> -f emisor_certificado=letsencrypt-prod
gh run watch
```

| Entrada | Valor |
|---|---|
| `accion` | `crear` |
| `entorno` | `dev` o `prod`: el directorio del entorno y el entorno de GitHub |
| `ejecucion` | Identificador de la ejecución con la forma `DD-MM-AAAA-x`, uno por ciclo. Es la etiqueta `ejecucion` de los recursos y el nombre de la carpeta del registro |
| `tag_imagenes` | Etiqueta de las imágenes en el ACR (`TF_VAR_tag_imagenes` del paso 6.2) |
| `emisor_certificado` | `letsencrypt-prod` (por defecto) o `letsencrypt-staging` (paso 6.2) |

El job «Crear» ejecuta, en este orden:

| Parte del job | Paso del runbook | Marcas |
|---|---|---|
| Hora de inicio, repositorio, congelación del instrumento (apartado 8), registro, Terraform 1.17.1, sesiones de Azure y AWS, herramientas | Requisitos del paso 0 | `requisitos inicio`, con la hora del primer paso del job, y `requisitos fin` |
| Paridad entre entornos | 0.2 y 0.3 | `0 inicio`, `0 fin` |
| Infraestructura | 1 a 5 | `1 inicio` a `5 fin` |
| Aplicación | 6 a 8 | `6 inicio` a `8 fin` |
| Verificación de la aplicación | 9 | Ninguna, como en el runbook |

- Las verificaciones de los pasos 1, 3, 5, 6 y 9 se comprueban en el job. Cada una escribe una línea `OK` o `FALLO`, y un `FALLO` detiene el job al final de su paso.
- En los pasos 3 y 7, el plan solo puede crear recursos: si cambia o destruye alguno, el job se detiene antes del apply.
- En el paso 5.7, el inventario tiene que terminar con código `1` y todos los recursos del entorno tienen que llevar la `ejecucion` de la entrada.
- Si falla un paso medido, se añade la marca `abortada <paso>` y el artefacto se sube igualmente. El entorno queda a medias, y se destruye con el apartado 3. Las definiciones de «Error» y «Repetición que no llega al criterio» son las del runbook de la línea base.

Resultado: el resumen del job muestra el commit, la etiqueta, el emisor y `marcas.tsv`. La salida de la aplicación (`url`, `gateway_ip`, `conteos`) está en el registro del paso 9.

## 3. Destruir un entorno
```bash
gh workflow run infraestructura.yml -f accion=destruir -f entorno=dev -f ejecucion=<el-de-la-creacion>
gh run watch
```

| Entrada | Valor |
|---|---|
| `accion` | `destruir` |
| `entorno` | `dev` o `prod` |
| `ejecucion` | El mismo identificador que la creación. La destrucción continúa su registro |
| `sin_refresco` | `true` solo si la aplicación está caída o a medias: destruye la aplicación con `-refresh=false` (paso 10.2). Por defecto `false` |

El job «Destruir» ejecuta, en este orden:

| Parte del job | Paso del runbook | Marcas |
|---|---|---|
| Hora de inicio, repositorio, congelación del instrumento (apartado 8), registro (recupera el artefacto `mediciones-<ejecucion>` más reciente), Terraform, sesiones, `terraform init` de las dos configuraciones y variables de los pasos 1, 6 y 9.3 | Lo que la terminal ya tiene de la creación | `requisitos inicio`, con la hora del primer paso del job, y `requisitos fin` |
| Destrucción de la aplicación | 10.1 | `10 inicio`, `10 fin` |
| Verificación de la aplicación e `inventario-10` | 10.4 | Ninguna |
| Destrucción de la infraestructura | 11.1 | `11 inicio`, `11 fin` |
| Inventario final: `inventario-11`, hasta código `0` | 11.3 | `11 inventario inicio`, `11 inventario fin` |
| Resto de la verificación de la infraestructura | 11.3 | Ninguna |

- La destrucción termina cuando `scripts/inventario-recursos.sh` termina con código `0`. Lo que Azure borra de forma asíncrona tarda en desaparecer, así que el inventario se repite hasta 10 veces, cada 30 segundos, y `inventario-11.tsv` es el de la última consulta. Si ninguna termina con `0`, el job falla y la marca es `abortada 11 inventario`.
- El código `0` exige que no quede ningún recurso fuera de la capa base, tampoco de otro entorno.
- Los valores de la aplicación (`tag_imagenes`, emisor y `VersionId`) salen de la salida `valores_sesion` de su estado. Si el estado de la aplicación tiene recursos pero no esa salida, se aplicó con una versión anterior del código: el job se detiene sin destruir nada, y la aplicación se destruye desde la terminal (paso 10 del runbook de la capa de entorno).
- Si la aplicación no está aplicada, el job empieza en el paso 11. Si tampoco lo está la infraestructura, solo hace el inventario final.
- Un fallo de la verificación del paso 10 no detiene la destrucción de la infraestructura. El job falla al final.
- **Respaldo:** este workflow no hace el respaldo a S3 antes de destruir. El aviso del paso 10 del runbook de la capa de entorno se aplica igual, y el job lo repite cuando el entorno tiene `datos = "respaldo"`.

Resultado: el resumen del job muestra `marcas.tsv` completo, con la creación y la destrucción.

## 4. Despliegues
Se ejecuta solo, con cada push a la rama `dev` o a `master` que toca el contenido desplegable o el propio workflow. No tiene entradas: la rama decide el entorno. El contenido desplegable es lo que entra en las imágenes y lo que lee la configuración de aplicación: `backend/`, `frontend/`, `docker/`, `k8s/`, `db/` y `terraform/entorno/azure/aplicacion/`.

| Rama | Entorno | Imágenes |
|---|---|---|
| `dev` | `dev` | Se construyen y se publican en el ACR con la etiqueta del commit corto, de 7 caracteres |
| `master` | `prod` | No se construyen: se despliega la etiqueta que se validó en `dev` |

Requisito: el entorno creado, con el apartado 2 o desde la terminal con el código actual. El estado de la aplicación tiene que tener la salida `valores_sesion`. Sin entorno, el despliegue falla y la ejecución no queda validada.

| Job | Rama | Qué hace | Marcas |
|---|---|---|---|
| Contexto | Las dos | Comprueba la congelación del instrumento (apartado 8): si falla, no se lanza ningún otro job. Elige el entorno y el identificador de la ejecución, `DD-MM-AAAA-<entorno>-<commit corto>` | `commit` y `push`, con la hora del commit y la del push |
| Comprobaciones | Las dos | `manage.py check`, `makemigrations --check --dry-run`, `npm ci`, `npm run lint` (oxlint), `npm run build` (tsc y vite) y `kubectl kustomize` del overlay | `comprobaciones inicio`, `comprobaciones fin` |
| Construcción y publicación | `dev` | Construye las imágenes que todavía no están en el ACR con esa etiqueta, con los comandos del requisito P3 del runbook de la línea base, y las sube. Una etiqueta que ya existe no se sobrescribe. Guarda la etiqueta y el digest de cada imagen en el artefacto `imagenes-<etiqueta>` | `construccion inicio`, `construccion fin`, `publicacion inicio`, `publicacion fin` |
| Promoción | `master` | Recorre las ejecuciones correctas de este workflow en la rama `dev`, de la más reciente a la más antigua, y elige la primera cuyo commit tiene el mismo contenido desplegable que el commit de `master`. Toma su etiqueta y sus digests del artefacto `imagenes-<etiqueta>` de esa ejecución | `promocion inicio`, `promocion fin` |
| Despliegue | Las dos | Comprueba que la etiqueta apunta en el ACR a esos digests. Vuelve a aplicar la configuración de aplicación del entorno con `TF_VAR_tag_imagenes` igual a la etiqueta, y con el resto de valores de sesión tomados de `valores_sesion`. Después verifica el resultado | `requisitos inicio`, `requisitos fin`, `despliegue inicio`, `despliegue fin`, `verificacion inicio`, `verificacion fin` |
| Registro | Las dos | Junta las marcas de todos los jobs y sube `mediciones-<ejecucion>` | — |

- **Plan del despliegue:** antes del apply, el job lista los cambios del plan y se detiene si destruye algo que no sea el Job `migrate`. La plantilla de un Job no admite cambios, así que una etiqueta nueva lo recrea.
- **Verificación:**
  - `valores_sesion` del estado tiene la etiqueta nueva;
  - cada Deployment de `gymscreen` termina su rollout;
  - todas las imágenes de los Deployments y del Job llevan la etiqueta;
  - los pods en marcha ejecutan los digests validados;
  - `GET <url>api/v1/muscle-groups/` responde `200`;
  - `terraform plan -detailed-exitcode` termina con código `0`.
- **Fallos:** si una etapa falla, las siguientes no se ejecutan y se añade la marca `abortada <etapa>`. Una ejecución de la rama `dev` que no termina bien no se puede promocionar.
- **Promoción rechazada:** si ninguna ejecución correcta de la rama `dev` tiene el mismo contenido desplegable que `master`, la promoción falla y `prod` no cambia. El cambio tiene que pasar antes por la rama `dev`.
- **Limitación conocida: caducidad de `imagenes-<etiqueta>`.** Los digests validados en `dev` solo están en ese artefacto, que caduca con el plazo de retención del repositorio. Pasado ese plazo, la promoción de esa etiqueta falla aunque la ejecución de `dev` fuera correcta. Se repite la ejecución de la rama `dev` con «Re-run all jobs»: no reconstruye, porque la etiqueta ya existe, y vuelve a guardar los digests.
- **Concurrencia:** los despliegues comparten grupo con crear y destruir de `infraestructura.yml`, así que se espera a la operación en curso sobre el mismo entorno. GitHub solo deja una ejecución esperando por grupo: si llega otra, la que esperaba se cancela.
- **Cambiar la etiqueta desplegada:** fuera de este workflow, solo con `terraform apply` de la configuración de aplicación (paso 8 del runbook de la capa de entorno). Cambiar las imágenes con `kubectl` deja el estado sin reflejar lo desplegado.

Resultado: el resumen del job Registro muestra el commit y `marcas.tsv`.

### Réplica de imágenes en ECR
La recuperación en AWS despliega desde ECR, porque sin Azure tampoco está el ACR. `replicar-imagenes.yml` copia a ECR las imágenes de una etiqueta del ACR, con la misma etiqueta y el mismo digest. No forma parte de la serie del ciclo de Azure, sino de la de recuperación (`--serie recuperacion` del apartado 8).
- **Cuándo se ejecuta:**
  - solo, al terminar bien una ejecución de Despliegues en la rama `dev`. La etiqueta sale de su artefacto `imagenes-<etiqueta>`. Solo una ejecución correcta se puede promocionar a `prod`, así que se replica todo lo que puede llegar a correr allí;
  - a demanda, con la etiqueta de una imagen que ya esté en el ACR, por ejemplo la que corre en `prod` desde antes de que existiera este workflow:
    ```bash
    gh workflow run replicar-imagenes.yml --ref dev -f etiqueta=<etiqueta>
    ```
- **Requisitos:**
  - el workflow en la rama por defecto del repositorio, porque `workflow_run` solo se dispara así;
  - las variables `ACR_SERVIDOR`, `AZURE_*`, `AWS_ROLE_ARN` y `AWS_REGION`, con la credencial OIDC del entorno `dev`;
  - los repositorios `tfm-unir/backend` y `tfm-unir/frontend` de la capa base de AWS.
- **Qué hace:**
  - copia cada imagen con `crane`, de versión y suma fijas, que copia el manifiesto tal cual;
  - una etiqueta de ECR no se sobrescribe: si ya existe con el mismo digest, queda como `ya estaba`, y si existe con otro, el workflow falla;
  - al final comprueba que el digest en ECR es el del ACR.
- **Resultado:**
  - el resumen y el artefacto `replica-<etiqueta>` llevan una línea por imagen: repositorio en el ACR y en ECR, etiqueta, digest y `copiada` o `ya estaba`;
  - si una etiqueta no está en el ACR, o en ECR tiene otro digest, el workflow falla.

## 5. Registro de la ejecución
Cada ejecución sube el artefacto `mediciones-<ejecucion>`, también cuando falla. La excepción es `recuperacion.yml`, que sube `recuperacion-<ejecucion>` (apartado 9): la destrucción de `infraestructura.yml` recupera el artefacto `mediciones-<ejecucion>` más reciente, de cualquier workflow, y una sesión de recuperación comparte la ejecución con el origen en Azure.

Las de `infraestructura.yml` (crear y destruir) contienen una carpeta `<ejecucion>/` con los archivos de la sección «Hoja de registro» del runbook de la capa de entorno:

| Archivo | Contenido |
|---|---|
| `marcas.tsv` | Una línea por marca: hora UTC, `ejecucion`, entorno y nombre de la marca. Mismo formato que la función `marca` del paso 0.1 |
| `<entorno>-infraestructura-apply.log`, `<entorno>-aplicacion-apply.log` | Salida completa de cada apply (pasos 4 y 8), con `-no-color` |
| `<entorno>-aplicacion-destroy.log`, `<entorno>-infraestructura-destroy.log` | Salida completa de cada destroy (pasos 10 y 11), con `-no-color` |
| `inventario-5.tsv`, `inventario-10.tsv`, `inventario-11.tsv` | Salida de `scripts/inventario-recursos.sh` en los pasos 5, 10 y 11 |
| `verificacion-funcional.txt` | Salida de `scripts/verificar-funcional.sh` en el paso 9: una línea por comprobación con sus intentos o reintentos, y la línea `RESULTADO` con los reintentos usados |
| `equivalencia-9.tsv`, `equivalencia-9-inventario.tsv` | Registro de `scripts/verificar-equivalencia.sh` en el paso 9 (punto 10 del runbook): una fila por comprobación o dato de las cinco dimensiones y una de resultado por dimensión; y el inventario que consultó, con el formato de `inventario-N.tsv` |

El artefacto de la destrucción contiene también los archivos de la creación, porque parte del de la creación y le añade los suyos. Si se repite una destrucción con el mismo `ejecucion`, parte del artefacto de la destrucción anterior: las marcas y las salidas se añaden al final, igual que con `tee -a` en la terminal.

Las de `despliegues.yml` contienen una carpeta `<ejecucion>/` con:

| Archivo | Contenido |
|---|---|
| `marcas.tsv` | Las marcas de todos los jobs en orden de hora, con el mismo formato. Empieza con `commit` y `push`, y en una ejecución completa termina con `verificacion fin` |
| `<entorno>-aplicacion-apply.log` | Salida completa del apply del despliegue, con `-no-color` |
| `verificacion-funcional.txt` | Salida de `scripts/verificar-funcional.sh` en la verificación: una línea por comprobación con sus intentos o reintentos, y la línea `RESULTADO` con los reintentos usados. El resumen de la ejecución repite esa línea |

Los artefactos se conservan el plazo de retención del repositorio (Settings → Actions → General). Los artefactos intermedios `parte-<job>` de los despliegues solo sirven para componer el registro y se borran al día siguiente.

## 6. Recoger el registro para las mediciones
1. Identificador de la ejecución de GitHub: la de la destrucción en un ciclo de `infraestructura.yml`, o la del despliegue:
   ```bash
   gh run list --workflow infraestructura.yml --limit 10
   gh run list --workflow despliegues.yml --limit 10
   ```
2. Descargar el artefacto en la carpeta de las ejecuciones automatizadas:
   ```bash
   gh run download <id-de-la-ejecucion> -n mediciones-<ejecucion> -D mediciones/automatizado
   ```
   Queda `mediciones/automatizado/<ejecucion>/`. Desde la web: en la página de la ejecución, «Artifacts», descargar el zip y descomprimirlo en `mediciones/automatizado/`.
3. Verificación:
   - `ls mediciones/automatizado/<ejecucion>/` muestra `marcas.tsv`, las cuatro salidas de Terraform, los tres inventarios, `verificacion-funcional.txt` y los dos archivos `equivalencia-9` en un ciclo, o `marcas.tsv`, la salida del apply y `verificacion-funcional.txt` en un despliegue;
   - `cut -f2 mediciones/automatizado/<ejecucion>/marcas.tsv | sort -u` devuelve solo `<ejecucion>`;
   - `grep -c abortada mediciones/automatizado/<ejecucion>/marcas.tsv` devuelve `0` en una ejecución completa.

## 7. Serie completa
Procedimiento para ejecutar, desde la congelación hasta el último registro, la serie del apartado 8: ocho ciclos de infraestructura y diez despliegues.

### Entradas
| Entrada | Valor |
|---|---|
| Etiqueta de la serie | `ciclo-automatizado-<n>`, creada con el apartado 8 |
| Ciclos por entorno | Cuántos de los ocho ciclos son de `dev` y cuántos de `prod`, y en qué orden |
| Despliegues por entorno | Cuántos de los diez despliegues van a `dev` y cuántos a `prod`, y en qué ciclo se hace cada uno |

### Dependencias
- **Un entorno cada vez.** La cuota de la región no admite dos entornos a la vez. Un ciclo empieza cuando la destrucción del anterior ha terminado con el inventario final en código `0`, sea del entorno que sea.
- **Un despliegue necesita su entorno en pie.** Se hace dentro de un ciclo de su entorno, entre el final de «Crear» y el lanzamiento de «Destruir». La destrucción de ese ciclo destruye la aplicación con la última etiqueta desplegada, que toma de `valores_sesion`.
- **Un despliegue a `prod` necesita un despliegue correcto previo en la rama `dev` con el mismo contenido desplegable** (apartado 4, «Promoción»). Ese despliegue en la rama `dev` necesitó el entorno `dev` en pie cuando se hizo, así que cae dentro de un ciclo de `dev` anterior. Al promocionar, el entorno `dev` ya no tiene que existir: la promoción lee el historial de ejecuciones de la rama `dev` y el artefacto `imagenes-<etiqueta>`, y las imágenes siguen en el ACR. El despliegue a `prod` se hace antes de que caduque ese artefacto (apartado 4, «Limitación conocida»).
- **Un despliegue a `dev` que falla cuenta en la serie y no se puede promocionar.** El despliegue a `prod` que dependía de él necesita antes otro despliegue correcto en la rama `dev` con ese contenido.

### Orden
1. Congelación (apartado 8) y hoja de la serie creada (abajo, «Hoja de la serie»).
2. Para cada ciclo, en el orden de las entradas:
   1. **Crear** el entorno (apartado 2):
      - `ejecucion`: un identificador que no se haya usado antes, tampoco en una ejecución de ajuste, porque la destrucción recupera el artefacto más reciente con ese nombre;
      - `tag_imagenes`: una etiqueta que esté en el ACR; en `prod`, una que ya se haya desplegado bien en la rama `dev`.
   2. **Despliegues** de ese entorno que tocan en este ciclo, de uno en uno:
      - a `dev`: un push a la rama `dev` con el commit del despliegue. Un push por despliegue: un push con varios commits lanza una sola ejecución, la del último;
      - a `prod`: se lleva a `master` el commit cuyo despliegue en la rama `dev` fue correcto, por avance rápido (`git push origin <commit>:master`) o con un merge de ese commit. `master` no puede quedar con contenido desplegable que no estuviera en ese commit.
   3. **Destruir** el entorno (apartado 3) con el mismo `ejecucion`, cuando el último despliegue del ciclo ha terminado.
3. Después de cada ejecución, y antes de lanzar la siguiente: recoger su artefacto (apartado 6) y anotarla en la hoja de la serie.

Mientras dura la serie, solo se hacen push a la rama `dev` o a `master` con contenido desplegable los previstos en el orden. Cualquier otro lanza un despliegue que cuenta en la serie, y falla si su entorno no está en pie. Los commits que solo tocan documentación no lanzan despliegues.

### Concurrencia: una ejecución en vuelo por entorno
Crear, destruir y los despliegues de un mismo entorno comparten el grupo de concurrencia `entorno-<entorno>`. GitHub ejecuta una ejecución del grupo y deja otra esperando. Si llega una tercera, cancela la que esperaba.

Por eso cada ejecución se lanza, o cada push se hace, cuando la anterior del mismo entorno ha terminado: `gh run watch` sobre la anterior, o `gh run list --limit 5` sin ninguna en `queued` ni `in_progress`. Una ejecución cancelada después de la congelación se anota en la hoja como `cancelada`.

### Artefacto de un ciclo: el de la destrucción
Crear y destruir suben un artefacto con el mismo nombre, `mediciones-<ejecucion>`:
- el de la creación llega hasta el paso 9;
- el de la destrucción parte del de la creación y le añade sus marcas, las salidas de los dos destroy y los inventarios 10 y 11 (apartado 5).

El de la destrucción es el registro completo del ciclo, y es el que se descarga, con el identificador de la ejecución de destruir. Si se descargaran los dos en `mediciones/automatizado/`, uno sobrescribiría al otro. Si la destrucción se repitió, se descarga el de la última. Una creación que falla también se destruye con el apartado 3, y se descarga el artefacto de esa destrucción.

### Hoja de la serie
Cada ejecución se anota al terminar, en `mediciones/automatizado/serie.tsv`. Tiene una línea por ejecución de la serie: un ciclo ocupa una línea, aunque sean dos ejecuciones de GitHub. Se crea con la cabecera:

```bash
printf 'serie\torden\ttipo\tentorno\tejecucion\tids_github\tcommit\tetiqueta\torigen\tresultado\tincidencia\n' \
  > mediciones/automatizado/serie.tsv
```

| Columna | Contenido |
|---|---|
| `serie` | Etiqueta de congelación de la serie a la que pertenece la fila, `ciclo-automatizado-<n>` (apartado 8) |
| `orden` | Posición en la serie, de `1` a `18`. Junto con `serie`, identifica la fila |
| `tipo` | `ciclo` o `despliegue` |
| `entorno` | `dev` o `prod` |
| `ejecucion` | El identificador de la ejecución, que es también el nombre de su carpeta en `mediciones/automatizado/` |
| `ids_github` | Identificadores de las ejecuciones de GitHub (`gh run list`): en un ciclo, el de crear y el de destruir separados por una coma; en un despliegue, el suyo |
| `commit` | Commit corto ejecutado |
| `etiqueta` | Etiqueta de las imágenes: `tag_imagenes` en un ciclo, la desplegada en un despliegue |
| `origen` | En un despliegue a `prod`, el `ejecucion` del despliegue de la rama `dev` que promociona. Vacío en el resto |
| `resultado` | `correcta`, `fallida <paso>` con el paso de la marca `abortada`, o `cancelada` |
| `incidencia` | Qué pasó y qué se hizo, si algo se salió del procedimiento. Vacío si nada |

Un despliegue cuya verificación funcional usó reintentos se anota en `incidencia` con cuántos y en qué comprobación, aunque haya terminado bien. Los dice la línea `RESULTADO` de `verificacion-funcional.txt`, que repite el resumen de la ejecución. El tramo de verificación lleva dentro las esperas de esos reintentos, y sin la anotación no se distingue de uno que no los necesitó.

Si la serie se descarta, se añade una última línea con su etiqueta en `serie`, `resultado` igual a `serie descartada` y el motivo en `incidencia`. Es la anotación del motivo del descarte del apartado 8. La serie siguiente continúa en el mismo archivo, después de esa línea, con su propia etiqueta en `serie` y `orden` desde `1`.

## 8. Ejecuciones de ajuste y congelación
Es la regla «Congelación» de `k8s/docs/runbook-linea-base-produccion.md`, aplicada a los workflows. La serie automatizada son **ocho ciclos de infraestructura** (crear y destruir) y **diez despliegues**. Como una serie larga es cara de repetir, los workflows se ponen a punto con ejecuciones de ajuste antes de congelar.

### Qué participa en el ciclo medido
- los workflows `infraestructura.yml` y `despliegues.yml`;
- los scripts que ejecutan: `scripts/comprobar-congelacion.sh`, `scripts/comprobar-entornos.sh`, `scripts/inventario-recursos.sh`, `scripts/verificar-funcional.sh` y `scripts/verificar-equivalencia.sh`;
- los artefactos que despliegan: `terraform/entorno/`, `k8s/`, `docker/` y `db/`.

No participan la documentación, los demás workflows (incluido el de recuperación) ni la capa base, que no cambia en las sesiones.

`backend/` y `frontend/` tampoco, a diferencia del runbook de la línea base, que los congela. La diferencia es deliberada: aquí sus commits son el objeto de la medición (lo que se despliega), no el instrumento que mide.

### Ejecuciones de ajuste
Son las anteriores a la congelación. No cuentan para los indicadores, terminen bien o mal, y su artefacto se descarta: no se guarda en `mediciones/`. Si una ejecución de ajuste obliga a cambiar algo de lo que participa en el ciclo, se anota como incidencia, con su causa y su corrección.

### Congelación
Antes de la primera ejecución de la serie:
1. Todo lo que participa en el ciclo medido está confirmado en `master` y en la rama `dev`, sin cambios locales: `git status --short` sale vacío.
2. Se marca el commit con una etiqueta anotada `ciclo-automatizado-<n>`, numerada desde `1`, y se publica. La primera serie usa `ciclo-automatizado-1`:
   ```bash
   git tag -a ciclo-automatizado-1 -m "Ciclo automatizado, serie 1: workflows y artefactos con los que se midió" <commit>
   git push origin ciclo-automatizado-1
   ```
3. Verificación: `git ls-remote --tags origin ciclo-automatizado-1` devuelve la etiqueta.

La serie se cita por su etiqueta. Mientras dura, lo que participa en el ciclo medido es idéntico a lo de la etiqueta, aunque los despliegues salgan de commits posteriores con cambios en `backend/` y `frontend/`.

Lo comprueban los propios workflows, como primer paso, con `scripts/comprobar-congelacion.sh`. Esa comprobación es el paso «Congelación del instrumento» de crear, destruir y del job Contexto de los despliegues:
- **Sin ninguna etiqueta `ciclo-automatizado-<n>`:** escribe que es una ejecución de ajuste y no bloquea.
- **Con etiqueta:** compara las rutas de «Qué participa en el ciclo medido» entre la etiqueta de número más alto y el commit que se ejecuta.
  - Si son idénticas, el workflow sigue.
  - Si difieren, el workflow falla antes de escribir ninguna marca y lista los archivos cambiados. Esa ejecución no es de la serie y no deja artefacto de mediciones.
  - Para seguir con un cambio legítimo hay que crear antes la etiqueta siguiente.
- **Sin acceso al repositorio:** fuera de un repositorio git, o en un clon superficial sin etiquetas, como el checkout por defecto de GitHub Actions, termina con `2` y el workflow falla. No se puede saber si hay congelación, así que no pasa como ajuste. Los workflows hacen el checkout con `fetch-depth: 0`. Límite: un clon completo sin etiquetas (`git clone --no-tags`) no se distingue de un repositorio sin congelación y pasa como ajuste.
- **Registro:** el resultado queda en el registro y en el resumen de la ejecución, con la etiqueta y el commit comparados.

Para comprobarlo antes de lanzar una ejecución: `bash scripts/comprobar-congelacion.sh <commit>` desde la raíz del repositorio, con las etiquetas descargadas (`git fetch --tags`).

El mismo script comprueba la serie de la recuperación en AWS con `--serie recuperacion`, contra sus etiquetas `recuperacion-<n>` y sus propias rutas, que están en el script: `bash scripts/comprobar-congelacion.sh --serie recuperacion [<commit>]`. Sin `--serie`, la serie es `ciclo-automatizado`. Códigos de salida: `0` sin etiqueta de la serie o sin diferencias; `1` con diferencias; `2` si la serie o el commit no son válidos, la etiqueta no se puede leer o no hay acceso al repositorio.

**Validación de la congelación.** `scripts/validar-comprobar-congelacion.sh` ejecuta el script en repositorios git temporales, con etiquetas y cambios en las rutas de las dos series. Se lanza sin red ni credenciales, y por defecto deja el registro en `/tmp`:
```bash
bash scripts/validar-comprobar-congelacion.sh
SALIDA=mediciones/evidencias/validacion-comprobar-congelacion-<épica> bash scripts/validar-comprobar-congelacion.sh   # para registrar una evidencia
```
- **Requisitos:** bash y git.
- **Casos:** 29, todos en el propio script:
  - 3 de ajuste;
  - 6 controles negativos: cambios fuera de las rutas o solo en las de la otra serie;
  - 11 diferencias, también de modo, de archivos nuevos o borrados y de las rutas de las dos series;
  - 3 de la etiqueta de referencia: orden numérico, etiqueta ligera y commit explícito;
  - 4 entradas no válidas, entre ellas un commit que no existe cuando no hay etiquetas: el commit se valida antes de buscarla;
  - 2 sin acceso al repositorio.
- **Acierto:** el código de salida es el esperado y la salida tiene la línea esperada del caso.
- **Registro:** `${SALIDA}.tsv`, con una línea por caso. La cabecera lleva los blobs del script y del arnés, el commit del repositorio, la versión de git, la fecha y los recuentos por clase. Si el registro ya existe, el arnés no lo sobrescribe y termina con `2`.
- **Código de salida:** `0` si todos los casos dan lo esperado, `1` si alguno no, y `2` si falta una herramienta, no se pudo preparar un caso o el registro ya existe.

### Después de la congelación
- **Toda ejecución cuenta, también las que fallan.** Una ejecución con la marca `abortada <paso>` se recoge con el apartado 6 y entra en los indicadores como fallida. No se descarta ni se sustituye por una repetición.
- **Commits de la serie de despliegues.** Los commits de `backend/` y `frontend/` que entran por la rama `dev` son los diez despliegues de la serie, no cambios del procedimiento.
- **Cambios en el procedimiento.** Si hay que cambiar algo de lo que participa en el ciclo medido, la serie vuelve a empezar desde la primera ejecución, con una congelación nueva:
  - se crea la etiqueta siguiente (`ciclo-automatizado-2`, `ciclo-automatizado-3`…) sobre el commit con el cambio;
  - la anterior se queda donde está, y el motivo del descarte se anota en la tabla «Etiquetas del instrumento» de `mediciones/README.md`;
  - ninguna etiqueta se mueve ni se reescribe: nunca `git tag -f` ni `git push -f`.

  Un cambio en la documentación o en un workflow que no participa no invalida la serie.

### Ejecuciones de validación
Son ejecuciones con el instrumento ya congelado que no miden: validan el instrumento. Son la única excepción a «toda ejecución cuenta», y solo si se declaran antes de lanzarlas.
- **Declaración:** una fila en la tabla «Ejecuciones de validación» de `mediciones/README.md`, con el workflow, el entorno, la etiqueta y lo que comprueba. Va en un commit publicado antes de la primera de esas ejecuciones. Una ejecución que no estaba declarada antes es de la serie.
- **Identificador:** un ciclo de validación lleva `ejecucion` con el sufijo `-validacion`, por ejemplo `28-12-2026-validacion`. Un despliegue lleva el identificador que le da el workflow.
- **Registro:**
  - el artefacto se recoge con el apartado 6, pero en `mediciones/validacion/` en lugar de `mediciones/automatizado/`;
  - no se anotan en `serie.tsv` ni entran en los indicadores, terminen bien o mal, y `scripts/comprobar-entornos.sh` no las lee;
  - su resultado se anota en la misma fila de la declaración.
- **Cambios que obligan a hacer:** si una ejecución de validación obliga a cambiar algo de lo que participa en el ciclo medido, se crea la etiqueta siguiente, como en «Cambios en el procedimiento», y el motivo del descarte se anota en la tabla «Etiquetas del instrumento» de `mediciones/README.md`.

## 9. Recuperación en AWS
`recuperacion.yml` hace con código los pasos 2 a 10 de `terraform/docs/runbook-recuperacion.md` y la destrucción, el paso D. Este apartado dice cómo se lanza y qué deja; el procedimiento entero, con lo que va en la terminal, está en ese runbook.
- **Sin Azure:** no inicia sesión en Azure ni lee nada de él. Las imágenes salen de ECR, el respaldo de S3 y los secretos de Secrets Manager. El inventario del paso D consulta también Azure, sin sesión, y esas consultas no cuentan.
- **Entorno de GitHub `prod`:** la confianza del rol de AWS de la capa base solo acepta los entornos `dev` y `prod`, y `prod` no tiene reglas de protección, así que no añade ninguna aprobación entre t1 y t4.
- **Requisitos:** el workflow en la rama por defecto, porque solo así se puede lanzar a demanda; las variables `AWS_ROLE_ARN`, `AWS_REGION`, `ECR_URL_BACKEND` y `ECR_URL_FRONTEND`; y, para recuperar, las imágenes de la etiqueta en ECR (réplica del apartado 4) y el respaldo de la ejecución en S3.
- **Congelación:** su primer paso es `scripts/comprobar-congelacion.sh --serie recuperacion`, contra las etiquetas `recuperacion-<n>` (apartado 8).
- **Concurrencia:** recuperar y destruir comparten el grupo `recuperacion`: una operación a la vez sobre el entorno de recuperación.

| Entrada | Recuperar | Destruir |
|---|---|---|
| `accion` | `recuperar` | `destruir` |
| `ejecucion` | La de la sesión, la misma del respaldo: `DD-MM-AAAA-x` | La misma que al recuperar |
| `t1` | La hora UTC con que `desastre.sh` marcó «1 fin», `AAAA-MM-DDTHH:MM:SSZ`. No puede ser posterior al comienzo del job ni de más de 30 min antes | — |
| `tag_imagenes` | La etiqueta que corría en el origen, replicada en ECR | — |
| `emisor_certificado` | `letsencrypt-prod` (por defecto) o `letsencrypt-staging` | — |
| `sin_refresco` | — | `true` solo con un clúster que no responde: destruye la aplicación con `-refresh=false` |

En una medición, recuperar lo lanza `desastre.sh` con `gh workflow run`, sin que nadie teclee nada entre t1 y t4. A mano, para destruir:
```bash
gh workflow run recuperacion.yml -f accion=destruir -f ejecucion=<la-de-la-recuperacion>
gh run watch
```

El job «Recuperar en AWS» ejecuta, en este orden:

| Parte del job | Paso del runbook | Marcas |
|---|---|---|
| t1 de la entrada, hora de inicio, repositorio, congelación, registro, Terraform, sesión de AWS, kubectl, herramientas e imágenes en ECR | Entre t1 y el paso 2 | `1 fin`, con la hora de `t1`; `requisitos inicio`, con la hora del primer paso del job; `requisitos fin` |
| Infraestructura: `init`, estado vacío, plan que solo crea, el manifiesto del respaldo y `apply` | 2 a 5 | `2 inicio`, `5 fin` |
| Verificación de la infraestructura: nodos `Ready`, RDS disponible, `DB_HOST`, agente y asociaciones de Pod Identity | 6 | `6 inicio`, `6 fin` (t2) |
| Restauración con `scripts/recuperacion/restaurar.sh` | 7 | `7 inicio`, `7 fin` (t3) |
| Aplicación: `init`, estado vacío, plan que solo crea y `apply` | 8 y 9 | `8 inicio`, `9 fin` |
| Verificación funcional con `--resolver` contra una IPv4 del NLB que responde `200` por el nombre de prod | 10 | `10 inicio`, `10 fin` (t4) |
| Planes limpios, Deployments, certificado, listener del Gateway y salidas | Después de t4 | Ninguna |

- **El manifiesto:** el job lo busca en `prod/recuperacion/<ejecucion>/manifiesto.json`, en el bucket de respaldos, que da el plan guardado. Exige una sola versión y ninguna marca de borrado, porque `respaldo.sh` nunca sobrescribe el prefijo, y que sea de la ejecución. De él salen los conteos de la aplicación.
- **El balanceador:** el nombre del NLB tarda en resolver y sus destinos en estar sanos. El paso 10 espera hasta 10 min a que alguna de sus IPv4 responda `200`, y esa espera queda dentro de t4 − t3.
- **Fallos:** si falla un paso medido, se añade la marca `abortada <paso>` y el artefacto se sube igualmente. Las comprobaciones de después de t4 no tocan t4: si fallan, la ejecución termina en fallo con t4 ya escrito.

El job «Destruir en AWS» ejecuta, en este orden, todo fuera de la medición:

| Parte del job | Marcas |
|---|---|
| Hora de inicio, repositorio, congelación, registro (recupera el artefacto `recuperacion-<ejecucion>` más reciente), Terraform, sesión de AWS, kubectl, herramientas y preparación | `requisitos inicio`, `requisitos fin` |
| Destrucción de la aplicación, y su verificación: estado vacío y ningún Service LoadBalancer | `D1 inicio`, `D1 fin` |
| Destrucción de la infraestructura, con los dos barridos de `cluster.tf` | `D2 inicio`, `D2 fin` |
| `scripts/recuperacion/comprobar-residuos.sh`, hasta que confirma que no queda nada | `D3 inicio`, `D3 fin` |
| Estados de las dos configuraciones vacíos | Ninguna |

- **Preparación:**
  - **De dónde salen el prefijo y el nombre del clúster:** el prefijo de Parameter Store para los residuos y el nombre del clúster salen siempre de un plan sin refresco. Solo dependen de la capa base y de las variables, no de lo que quede en el estado.
  - **La guarda de la ejecución:** si queda algo de la infraestructura, la etiqueta `ejecucion` de todos los recursos que la llevan tiene que ser la de la entrada. Hay un solo entorno de recuperación, y sin esa guarda el registro podría quedar con otra ejecución. Se miran todos porque, después de una destrucción a medias, puede no quedar la VPC.
  - **El kubeconfig:** se monta solo si el clúster sigue en el estado. Si ya no está, el job sigue en D2, y si la aplicación tiene estado sin clúster se para.
  - **Sin infraestructura:** el job no destruye nada y solo comprueba los residuos.
  - **Las causas y lo que se hace en cada una:** en «Si la destrucción de AWS se atasca», en `runbook-recuperacion.md`.
- **Barridos:** lo que EKS y el CNI crean en la VPC sin Terraform, y que a veces dejan.
  - **Las interfaces huérfanas del CNI** se barren después de los nodos y antes del clúster.
  - **El grupo de seguridad del clúster** se barre después del clúster y antes de la VPC.
  - **Si queda algo al acabar,** el barrido falla con lo que queda y con lo que lo retiene, y D2 se para ahí.
- **Residuos:** el criterio se repite hasta 20 veces, cada 30 s, mientras queda algo (`1`) o algo no se pudo comprobar (`3`). Cada intento deja `residuos-<ejecución de GitHub>-<intento>.tsv`, `.txt` y `-residuos.tsv`; con el número de la ejecución, una destrucción repetida no choca con los archivos de la anterior.
- **Fallos:** un fallo de la verificación de D1 no detiene la destrucción de la infraestructura: el job falla al final.

**Artefacto `recuperacion-<ejecucion>`:** la carpeta `<ejecucion>/` con `marcas.tsv`; `recuperacion-infraestructura-` y `recuperacion-aplicacion-` `plan.log`, `apply.log`, `plan-limpio.log`, `salidas.txt` y `destroy.log`; `restaurar.txt` y `restauracion/`; `ips-nlb.txt`; `verificacion-funcional.txt`; y los archivos de los residuos. El de la destrucción contiene también los de la recuperación, porque parte de su artefacto.
