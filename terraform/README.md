# Terraform

La infraestructura se divide en dos capas, cada una con sus propias configuraciones y estados remotos:

| Capa | Ciclo de vida | Configuraciones |
|---|---|---|
| Base | Se crea una sola vez y no se destruye con los entornos | `base/azure/`, `base/aws/` |
| Entorno | Se crea y se destruye en cada ciclo | `entorno/azure/infraestructura/`, `entorno/azure/aplicacion/` |
| Entorno, recuperación en AWS | Se crea y se destruye en cada recuperación | `recuperacion/aws/infraestructura/`, `recuperacion/aws/aplicacion/` |

La capa de entorno lee las salidas de la capa base con `terraform_remote_state` y no modifica sus recursos: solo añade asignaciones de rol y claves que se destruyen con el entorno, de modo que destruirlo no afecta a la capa base.

## Estructura
- `bootstrap/`: scripts del arranque manual (estado remoto).
- `base/azure/` y `base/aws/`: capa base, una configuración por nube.
- `entorno/`: capa de entorno en Azure (`azure/`) y, dentro, una carpeta por configuración (`infraestructura/` y `aplicacion/`). Cada configuración tiene sus `modulos/` y un directorio por entorno (`dev/`, `prod/`) con el mismo código; ver «Capa de entorno: entornos».
- `recuperacion/aws/`: el entorno de recuperación en AWS. Es un solo entorno, así que cada configuración es un directorio sin módulos. Va fuera de `entorno/` para que no cambie el instrumento congelado del ciclo de Azure, que incluye `entorno/` entero, ni lo que compara `scripts/comprobar-entornos.sh`. Ver «Recuperación en AWS: infraestructura». Contiene:
  - `manifiestos/`: manifiestos propios de AWS, la GatewayClass con el balanceador y los emisores DNS-01;
  - `kustomize/`: la capa de AWS sobre el overlay común y el script que renderiza las dos;
  - `politicas/`: documentos de permisos;
  - las dos configuraciones, `infraestructura/` y `aplicacion/`, que los usan igual que el runbook manual.
- `docs/`:
  - `runbook-arranque-capa-base.md`: arranque y aplicación de la capa base, paso a paso;
  - `runbook-capa-entorno.md`: crear, verificar y destruir un entorno, con sus dos configuraciones (infraestructura y aplicación);
  - `runbook-recuperacion.md`: la recuperación de prod en AWS con código, del desastre a la destrucción, con sus marcas;
  - `runbook-recuperacion-manual.md`: la misma recuperación a mano, sin IaC, que es su línea base. Empieza por la frontera entre procedimiento e instrumento;
  - `convencion-etiquetas.md`: etiquetas de todos los recursos.

## Capa base
Recursos persistentes: estado remoto, identidad OIDC de GitHub Actions, registros de contenedores (ACR y ECR), almacenamiento de respaldos (S3), zona DNS (Route 53), Key Vault por entorno y un App Configuration único con etiquetas por entorno (Azure), y Secrets Manager y Parameter Store para la recuperación (AWS). El presupuesto y las alertas se configuran a mano fuera de este código.

- Estados: `base-azure.tfstate` y el de `base/aws/`, creados en el arranque (`bootstrap/`).
- Los recursos con datos o nombres difíciles de recrear (ACR, Key Vault, App Configuration…) llevan `prevent_destroy`.
- **No cambia durante las sesiones.** Ningún runbook ni workflow de entorno crea, modifica o borra recursos de la capa base fuera de su código. Su código solo cambia por decisión explícita, en su propia rama y con el plan revisado.
- Permisos de la identidad de GitHub en Azure: Contributor sobre la suscripción, y RBAC Administrator restringido por una condición a los roles que asigna la capa de entorno (`base/azure/main.tf`, plantilla `condicion-roles.tftpl`). Si la capa de entorno asigna un rol nuevo, hay que añadirlo a esa lista y aplicar la capa base antes.

## Capa de entorno: entornos
Cada configuración de la capa de entorno tiene un directorio por entorno, hoy `dev/` y `prod/`. **El código de los directorios es idéntico, archivo por archivo.** Lo que difiere entre entornos vive solo en dos archivos:

| Archivo | Contenido |
|---|---|
| `terraform.tfvars` | Los valores del entorno. Terraform lo carga solo, así que los comandos son los mismos en todos los entornos. Está confirmado en git y no contiene secretos ni valores de sesión |
| `backend.tf` | Solo el bloque `backend`, con la clave del estado escrita: `entorno-<entorno>-<configuración>.tfstate`. Ata el estado al directorio. La parte común del backend (cuenta, contenedor y autenticación) está en `backend.hcl`, igual en todos |

- **El lock se comparte de hecho.** `.terraform.lock.hcl` es idéntico byte a byte en todos los directorios de una configuración. Con dos raíces, un `init` en una sola podría resolver otras versiones de los proveedores, y los entornos divergirían sin que se notara.
- **Los nombres de los entornos no están en el código.** Entran por `entorno` y `etiqueta_entorno` en `terraform.tfvars`. Las variables no tienen una lista de entornos válidos; un entorno que no exista en la capa base falla al leer su Key Vault.
- **Lo que se comporta distinto lo gobiernan variables declaradas.** Por ejemplo, `datos = "respaldo"` restaura un respaldo de S3 y `datos = "catalogo"` carga `db/seed_data.sql`; las dos ramas comprueban el criterio de respuesta contra una referencia (los conteos del respaldo o `db/conteos.json`).
- **Un solo overlay de Kubernetes**, `k8s/overlays/entorno/`, para todos los entornos: cambian los valores de sus marcadores, no los manifiestos.
- **Diferencias de valores entre `dev` y `prod`** en la infraestructura: `entorno`, `etiqueta_entorno`, los rangos de red (10.10.0.0/16 y 10.20.0.0/16) y la zona DNS privada de PostgreSQL. Los tamaños, las versiones y la retención son los mismos: desarrollo anticipa lo que hará producción, también la disponibilidad de tamaños en la región. En la aplicación, `entorno`, `datos` y las claves del respaldo.

**Comprobación.** `scripts/comprobar-entornos.sh` compara cada entorno con la especificación `entorno/especificacion.json`, que dice qué es invariante, qué puede variar y dentro de qué margen, y qué no se compara (formato en `docs/especificacion-entornos.md`). Si todos los entornos la cumplen, solo difieren en lo que ella permite.

Lo ejecutan el workflow `.github/workflows/comprobar-entornos.yml`, en cada pull request y en cada push a `master` o a la rama `dev` que toque estas rutas o `mediciones/automatizado/`, y el paso 0 del runbook antes de crear un entorno. No necesita nube ni credenciales: solo bash, jq y las herramientas básicas de texto, y git para comparar los registros con su etiqueta. Se lanza con `bash scripts/comprobar-entornos.sh`, sin entradas.

Comprueba, con un código de salida para cada una:
1. que las configuraciones son las de la especificación, que sus directorios de entorno tienen los mismos archivos con el mismo contenido, salvo `terraform.tfvars` y `backend.tf`, y que `k8s/overlays/` tiene un solo overlay;
2. que los `.terraform.lock.hcl` son idénticos byte a byte;
3. que los `terraform.tfvars` asignan las mismas variables, todas declaradas;
4. que el nombre del directorio, el `entorno` de `terraform.tfvars` y la clave de `backend.tf` coinciden. Así, por ejemplo, la aplicación de un entorno no puede leer el estado de infraestructura de otro;
5. que ningún valor propio de un entorno aparece en el código;
6. que `db/conteos.json` concuerda con `db/seed_data.sql`.

Contra el resto de la especificación, con los códigos 9 a 13:

9. que cada variable declarada está en una sola entrada de la especificación, que los invariantes valen lo mismo en todos los entornos y que los parámetros permitidos cumplen su margen en cada uno;
10. que cada entorno llama a los módulos de la especificación con sus `source`;
11. que los archivos de los controles de seguridad contienen lo que la especificación exige;
12. que el log de apply del último ciclo correcto de cada entorno tiene los recursos de Terraform de la especificación;
13. que el `inventario-5.tsv` de ese ciclo tiene los recursos en la nube de la especificación, con la etiqueta `entorno` del entorno. El tipo, el nombre y el grupo se comparan sin distinguir mayúsculas, porque Azure los devuelve con la caja de cada llamada: el grupo de nodos sale como `MC_…` o como `mc_…`.

Las comprobaciones 12 y 13 leen el último ciclo correcto de cada entorno en la hoja `mediciones/automatizado/serie.tsv`. Cada línea dice de qué ejecución y de qué etiqueta de serie sale el registro. Con una línea `AVISO`, que no cambia el código de salida, el script informa de que:
- el código actual de `entorno/azure/`, `k8s/` o `db/` difiere de esa etiqueta, también por un archivo nuevo sin versionar que git no ignora, y por tanto el registro describe una versión anterior del código;
- no pudo hacer esa comparación, porque falta git o la etiqueta;
- falta la hoja, un ciclo correcto del entorno o un archivo del registro.

**Códigos de salida:** `0` si todo pasa. Si algo falla, el número de la primera comprobación que falla, después de informar de todas. `7` si falta una herramienta o no hay configuraciones, y `8` si la especificación falta o no es válida: en esos dos casos no se comprueba nada más.

**Validación de la comprobación.** `scripts/validar-comprobar-entornos.sh` inyecta fallos controlados en copias temporales del repositorio y comprueba que `scripts/comprobar-entornos.sh` los detecta. El repositorio no se modifica. Se lanza sin nube ni credenciales, y por defecto deja el registro en `/tmp`:
```bash
bash scripts/validar-comprobar-entornos.sh
```
Para registrar una evidencia, `SALIDA` se pone a mano, desde la raíz del repositorio y con un nombre que no exista. Así un lanzamiento descuidado no pisa ninguna:
```bash
SALIDA=mediciones/evidencias/validacion-comprobar-entornos-<épica> bash scripts/validar-comprobar-entornos.sh
```
- **Copia:** el script, `terraform/entorno/`, `k8s/`, `db/`, `mediciones/automatizado/` y la `.gitignore`, con los archivos versionados y los nuevos que git no ignora, en su estado actual. La copia es un repositorio git de un solo commit con las etiquetas de la hoja de la serie, así que el código copiado hace de código de la serie. No usa la configuración git del usuario.
- **Casos:** 85, todos en el propio script:
  - 67 fallos inyectados, al menos uno por cada camino de las comprobaciones 1 a 6 y 9 a 13 y de los códigos 7 y 8. Los casos 1 a 27 son los anteriores a la especificación y se repiten tal cual.
  - 8 avisos, que tienen que terminar con `0` y con su línea `AVISO`.
  - 10 controles negativos, que tienen que terminar con `0`. Uno es una copia sin cambios. Otro mueve un parámetro permitido dentro de su margen, y otro cambia entre entornos una variable fuera de alcance.

  Los casos 82 a 84 ponen en el inventario el grupo, el tipo o el nombre con otra caja: el 82, el grupo de nodos con `mc_` en las filas del NSG de los nodos y del balanceador, como sale en los `inventario-10.tsv` de la serie. Son controles negativos. El 85, un grupo que difiere en algo más que la caja, tiene que seguir fallando.
- **Acierto:** un caso acierta si cumple todo esto:
  - el código de salida es el esperado;
  - el informe tiene la línea `FALLO [n]` de cada comprobación esperada, y ninguna si se espera `0`;
  - si el caso indica un aviso, alguna línea `AVISO` coincide con él, o no hay ninguna si indica `!`;
  - si indica comprobaciones correctas, el informe tiene una línea `OK [n]` de cada una.
- **Registro:** `${SALIDA}.tsv`, por defecto `/tmp/validacion-comprobar-entornos-<fecha>.tsv`. Si ya existe, el arnés no lo sobrescribe y termina con `2`. La cabecera lleva:
  - el blob y el último commit del script validado;
  - los blobs de la especificación y del arnés;
  - el commit del repositorio y los cambios locales en lo copiado;
  - los registros de dev y de prod que tocan los casos;
  - la fecha de ejecución;
  - el número de casos, de fallos inyectados, de avisos y de controles negativos.

  Después viene una línea por caso, con estos campos:
  - caso, comprobación y descripción;
  - lo esperado: código de salida, comprobaciones con `FALLO`, aviso y comprobaciones con `OK`;
  - lo obtenido: código de salida, comprobaciones que informaron de un fallo y número de avisos;
  - resultado.
- **Código de salida:** `0` si todos los casos dan lo esperado, `1` si alguno no, y `2` si falta una herramienta, el registro ya existe o no se pudo preparar una copia. Una inyección que no cambia nada también da `2`, porque no probaría nada.

**Hallazgo de la validación.** Sobre el script que lee la especificación, la validación encontró que el aviso de código distinto de la etiqueta contaba solo los archivos versionados. Un archivo nuevo sin versionar no avisaba: los casos 2, 3, 4 y 13, que añaden archivos, terminaban sin avisos. El script cuenta ahora también los archivos nuevos que git no ignora (`git ls-files --others --exclude-standard`), y el caso 81 lo cubre.

Afecta a un árbol de trabajo con archivos aún sin añadir, como al lanzar el script en el paso 0.3 del runbook de la capa de entorno. Un checkout limpio, como el del workflow, no los tiene.

Evidencias:
- `mediciones/evidencias/validacion-comprobar-entornos-ep5.tsv`, con el script corregido;
- `mediciones/evidencias/hallazgo-aviso-sin-versionar.tsv`, el registro del ensayo con el script sin corregir, en el que los casos 2, 3, 4 y 13 terminan sin avisos. Ese script (blob `2b709648d93e`) no está en el historial: se corrigió antes de commitearlo.

`.gitattributes` fija los finales de línea en LF, para que las comparaciones byte a byte den lo mismo en una copia de trabajo de Windows y en el runner.

**Un entorno nuevo** es un directorio nuevo copiado de uno existente, con su `terraform.tfvars` y su `backend.tf`, y el entorno en `host_por_entorno` de la capa base. El `.terraform.lock.hcl` se copia tal cual, sin regenerarlo.

## Capa de entorno: infraestructura (Azure)
`entorno/azure/infraestructura/`. Crea la infraestructura de un entorno: red, clúster AKS, PostgreSQL Flexible Server con la base de la aplicación preparada, e identidad del backend. Termina con un clúster vacío y una base lista, sin nada desplegado. Cómo aplicarla, verificarla y destruirla: pasos 0 a 5 y 11 de `docs/runbook-capa-entorno.md`.

Es la primera de las dos configuraciones de la capa de entorno, cada una con su estado:

| Configuración | Estado remoto | Lee |
|---|---|---|
| Infraestructura | `entorno-<entorno>-infraestructura.tfstate` | La capa base (`base-azure.tfstate`) |
| Aplicación | `entorno-<entorno>-aplicacion.tfstate` | La de infraestructura y la capa base |

La dependencia va en un solo sentido: la de infraestructura no lee nada de la de aplicación.

El entorno es desechable: ningún recurso lleva `prevent_destroy`.

### Módulos y composición
- `modulos/red/`: grupo de recursos, VNet, subred del clúster, subred delegada a PostgreSQL y su NSG.
- `modulos/cluster/`: AKS, `AcrPull` del kubelet sobre el ACR y `Network Contributor` de la identidad del clúster sobre su subred.
- `modulos/base-datos/`: zona DNS privada con su enlace, servidor PostgreSQL y `DB_HOST` en App Configuration.
- `modulos/identidad/`: identidad administrada del backend, credencial federada y lectura de Key Vault y App Configuration.
- `dev/` y `prod/`: la composición, idéntica en los dos, con `arranque-base-datos.tf`, que prepara la base. Sus valores están en `terraform.tfvars` y su estado en `backend.tf` (ver «Capa de entorno: entornos»).

Los módulos no contienen valores de ningún entorno.

Las salidas de `outputs.tf` son el contrato con la configuración de aplicación: cambiar su nombre o su significado obliga a cambiar también esa configuración.

### Orden de destrucción
**Primero la configuración de aplicación, después la de infraestructura.**
- La de aplicación borra el registro de Route 53, que está fuera de Azure.
- El respaldo a S3 de un entorno con `datos = "respaldo"` se hace con el servidor en pie, antes de destruir. Todavía no está implementado (ver «Destrucción y balanceador del Gateway» en «Capa de entorno: aplicación»).
- Los recursos de la aplicación viven dentro del clúster: sin él, su `destroy` no puede conectarse.

El balanceador y la IP pública del Gateway están en el grupo de nodos `MC_...`, así que no quedarían huérfanos aunque el orden fallara: AKS borra ese grupo con el clúster. De todos modos, la destrucción de la aplicación ya quita la regla y la IP del Gateway (ver «Capa de entorno: aplicación»).

### Controles de seguridad
Son criterio de aceptación de esta capa. Cómo verificarlos: paso 5 del runbook.

| Control | Dónde |
|---|---|
| Base de datos sin acceso público | `modulos/base-datos`: subred delegada y `public_network_access_enabled = false` |
| Solo el 5432 desde la subred del clúster | `modulos/red`: NSG de la subred de la base. Permite TCP 5432 desde la subred del clúster y deniega el resto del tráfico de la VNet |
| Zona DNS privada | `modulos/base-datos`: zona enlazada a la VNet; el nombre del servidor solo resuelve desde dentro |
| Workload Identity sin credenciales estáticas | `modulos/identidad`: credencial federada para el ServiceAccount del backend. Sin secretos de cliente ni claves |
| OIDC issuer habilitado | `modulos/cluster`: `oidc_issuer_enabled` y `workload_identity_enabled` |
| Clúster sin claves SSH | `modulos/cluster`: sin `linux_profile` |

Además, el clúster descarga imágenes del ACR con `AcrPull` en la identidad del kubelet, sin secretos de registro. Las asignaciones de rol tienen como ámbito cada recurso, no la suscripción.

### Excepción: proveedor de Kubernetes
La configuración de infraestructura usa el proveedor de Kubernetes **solo** para el Job que prepara la base de datos (`arranque-base-datos.tf` de la composición). Es una excepción deliberada a la separación entre infraestructura y aplicación:
- El rol de la aplicación, su base y el permiso en el esquema `public` forman parte de una base funcional, así que pertenecen a esta configuración.
- El servidor es privado y no se alcanza desde quien ejecuta Terraform. El SQL se ejecuta desde un pod dentro de la VNet, como en el paso 4 del runbook de la línea base (`k8s/docs/runbook-linea-base-produccion.md`).

Consecuencias:
- El proveedor se configura con las salidas de un clúster creado en la misma configuración. Funciona al crear y al destruir, pero si un cambio obliga a reemplazar el clúster, aplicar en dos pasos: primero `-target=module.cluster`, después el resto.
- El Job y su Secret quedan en el namespace `default` mientras exista el entorno. El Job no lleva TTL: si Kubernetes lo borrara, el siguiente plan lo volvería a crear.

### Etiquetas y nombres
- Etiquetas de `docs/convencion-etiquetas.md`. `ejecucion` registra la sesión que creó cada recurso: todos los recursos etiquetados llevan `ignore_changes = [tags["ejecucion"]]`, para que un plan de otra sesión no muestre diferencias y la detección de deriva siga siendo útil.
- El servidor PostgreSQL se llama `psql-<proyecto>-<entorno>-<sufijo>`, con un sufijo aleatorio que vive en el estado. Azure reserva durante un tiempo el nombre de un servidor borrado, así que un nombre fijo haría fallar la recreación. La sesión se identifica por la etiqueta `ejecucion`, no por el nombre.

### Notas de seguridad
- **Contraseñas en el estado.** El estado de la configuración de infraestructura contiene:
  - la contraseña de `tfm_app`, leída del Key Vault;
  - la del administrador `pgadmin`, generada en esa configuración;
  - las credenciales de cliente del clúster.

  El estado está en la cuenta de almacenamiento del arranque, con acceso por Azure AD y sin claves de la cuenta.
- **Contraseña de `tfm_app` en un Secret.** Pasa también por el Secret `arranque-base-datos` del namespace `default`. Es visible para quien administre el clúster mientras exista el entorno.
- **Contraseña de `pgadmin`.** Solo se usa en el Job. El servidor la recibe con `administrator_password_wo`, así que no queda en el recurso del servidor, pero sí en `random_password`.
- **La configuración de aplicación lee el estado de infraestructura completo** con `terraform_remote_state`, incluidos los valores sensibles: contraseñas y credenciales del clúster. Quien pueda ejecutar esa configuración puede leerlos.
- **Alcance de la lectura de App Configuration.** El almacén es único para `dev` y `prod`, y `App Configuration Data Reader` permite leer todas las etiquetas.

## Capa de entorno: aplicación (Azure)
`entorno/azure/aplicacion/`. Despliega la aplicación en el clúster que deja la infraestructura: controladores del clúster (Envoy Gateway, cert-manager y emisores), datos, manifiestos de `k8s/`, registro DNS y certificado. El apply termina cuando se cumple el criterio de respuesta: `GET https://<host>/api/v1/muscle-groups/` devuelve `200` y los `exercise_count` coinciden con los de referencia: los del respaldo, o los de `db/conteos.json` con el catálogo. Equivale a los pasos 6 a 13 de `k8s/docs/runbook-linea-base-produccion.md`. Cómo aplicarla, verificarla y destruirla: pasos 6 a 10 de `docs/runbook-capa-entorno.md`.

- Estado: `entorno-<entorno>-aplicacion.tfstate`.
- Lee con `terraform_remote_state` el estado de infraestructura, el de la capa base de Azure y el de la capa base de AWS (`base-aws.tfstate`, en S3). Ninguno de ellos lee este.
- Lee de App Configuration, con la etiqueta del entorno, el nombre de host (`CORS_ALLOWED_ORIGINS`) y los datos de conexión de la aplicación (`DB_USER`, `DB_NAME`, `DB_PORT`). No escribe nada fuera del clúster salvo el registro A.

### Módulos y composición
- `modulos/controladores/`:
  - Envoy Gateway y cert-manager con Helm;
  - la GatewayClass y los ClusterIssuer de `k8s/cluster/`;
  - al destruir, la espera a que desaparezca el balanceador del Gateway.
- `modulos/aplicacion/`:
  - renderiza el overlay del entorno y aplica cada documento;
  - carga los datos (respaldo o catálogo);
  - aplica los Deployments después del Job `migrate`.

  Publica la IP del Gateway y el manifiesto del Certificate.
- `modulos/publicacion/`: el registro A en Route 53, el Certificate y la comprobación del criterio de respuesta.
- `dev/` y `prod/`: la composición, idéntica en los dos. Sus valores están en `terraform.tfvars` y su estado en `backend.tf` (ver «Capa de entorno: entornos»). Lee el estado de infraestructura del mismo entorno, `entorno-${var.entorno}-infraestructura.tfstate`. Los valores de la sesión (etiqueta de las imágenes, emisor y, con respaldo, los `VersionId` del respaldo y de los conteos) se pasan con `TF_VAR_<nombre>`.

Los módulos van en el orden del runbook de la línea base, `controladores` → `aplicacion` → `publicacion`. La destrucción va en el orden inverso.
- **Entre `controladores` y `aplicacion` no hay `depends_on` de módulo.** Haría que Terraform dejara para el apply todas las fuentes de datos de `aplicacion`, también el renderizado del overlay, y las claves de sus `for_each` serían desconocidas en el plan. En su lugar, `controladores` publica la salida `listo`, y los manifiestos dependen de un `terraform_data` que la recibe.
- **`publicacion` sí depende de `aplicacion` con `depends_on`.** Sus fuentes de datos (la comprobación del criterio) se leen en el apply.

### Proveedores
| Proveedor | Uso |
|---|---|
| `hashicorp/azurerm` | Solo lectura de App Configuration |
| `hashicorp/aws` | Registro A en Route 53; lectura de los conteos de referencia en S3 |
| `hashicorp/helm` | Envoy Gateway y cert-manager |
| `hashicorp/kubernetes` | Lectura del estado del Gateway; ConfigMap y Job del catálogo |
| `alekc/kubectl` | Manifiestos de `k8s/` (`kubectl_manifest`) |
| `hashicorp/external` | Renderizado del overlay |
| `hashicorp/http` | Comprobación del criterio de respuesta |

Las versiones están fijadas por rango en `versions.tf` y exactas en `.terraform.lock.hcl`, el mismo en todos los entornos.

- **Por qué `kubectl_manifest`.** `kubernetes_manifest` necesita que las CRD existan al hacer el plan, y aquí la GatewayClass, el Gateway, las HTTPRoute, los ClusterIssuer y el Certificate usan CRD que instala Helm en el mismo apply. `kubectl_manifest` las resuelve al aplicar.
- **Reintentos.** Reintenta hasta cinco veces si el webhook de cert-manager todavía no responde al crear los emisores. Sustituye a la repetición manual del paso 7.2 del runbook de la línea base.
- **Acceso al clúster.**
  - Los proveedores de Kubernetes, Helm y kubectl usan el certificado de cliente que publica la infraestructura.
  - Los comandos locales que hablan con el clúster (la restauración y la espera del balanceador) solo reciben la suscripción, el grupo de recursos y el nombre del clúster, que no son sensibles. Cada uno obtiene su kubeconfig con `az aks get-credentials --file` en un directorio temporal propio y lo borra al terminar, con el mismo mecanismo que el paso 5.2 del runbook de la línea base.
  - Así no hay valores sensibles en los provisioners, y Terraform muestra la salida de la guarda. Tampoco hay un recurso de archivo en el estado, que haría que un plan en otra máquina propusiera volver a crearlo.

### Credenciales de AWS
- **De dónde salen.** El proveedor de AWS y la AWS CLI usan la cadena estándar de credenciales:
  - en local, la sesión de la AWS CLI (`aws sts get-caller-identity`);
  - en GitHub Actions, el rol de la capa base de AWS (`rol_github_arn`) asumido por OIDC.

  No hay credenciales en el código ni en variables. La restauración del respaldo (`aws s3api get-object`) usa la misma identidad que el proveedor.
- **Por qué AWS está aquí y no en la infraestructura.**
  - El registro A apunta a la IP del Gateway, que solo existe después de aplicar los manifiestos.
  - El respaldo y los conteos de referencia son datos de la aplicación.

  Así, la infraestructura solo usa Azure y se aplica con una sesión de Azure.

### Requisitos de quien ejecuta
El apply no es autocontenido. El equipo que ejecuta Terraform necesita:
- `bash`, `kubectl` (con `kustomize` integrado), `jq`, la Azure CLI y la AWS CLI;
- **sesión de `az` iniciada** sobre la suscripción del proyecto. El proveedor `azurerm` puede autenticarse con variables de entorno (`ARM_*`) sin sesión de `az`. En ese caso el plan funciona, pero la restauración y la espera del balanceador fallan en `az aks get-credentials`, sin un motivo aparente. En el workflow, la sesión la dará `azure/login`;
- salida por el 443 hacia el nombre de host, porque la comprobación del criterio se hace desde ese equipo.

Las herramientas se usan en tres puntos:
- el renderizado del overlay (`modulos/aplicacion/renderizar-overlay.sh`);
- la restauración del respaldo (`modulos/aplicacion/restaurar-respaldo.sh`);
- la espera del balanceador al destruir.

Un runner de CI necesitará lo mismo.

### Manifiestos
- El renderizado trabaja sobre una copia temporal de `k8s/` y usa el overlay único `k8s/overlays/entorno/`:
  1. sustituye los marcadores `<...>` del overlay por los valores de la composición: `<entorno>`, `<host>`, `<key_vault_uri>`, `<client-id>`, `<acr_servidor>`, `<sha-del-commit>`, `<app_configuration_endpoint>` y `<emisor>`;
  2. falla si queda alguno fuera de los comentarios;
  3. ejecuta `kubectl kustomize`.

  `k8s/overlays/` no se modifica nunca, así que no hay valores de sesión que puedan acabar en git ni hace falta `git restore`. Con los valores de prod, el overlay único produce los mismos manifiestos, byte a byte, que el overlay de producción con el que se midió la línea base, incluido el hash del ConfigMap generado.
- **Un `kubectl_manifest` por documento**, con clave `<Kind>/<nombre>`. `certificado.yaml` sigue fuera de la `kustomization` y lo aplica `publicacion` después del registro A.
- **Las dos fases del runbook son dependencias explícitas.** Los Deployments dependen del Job `migrate` en `Complete` y, con `datos = "catalogo"`, de la carga del catálogo. Con `datos = "respaldo"`, el Job espera a la restauración.
- **El Job `migrate` no lleva `ttlSecondsAfterFinished`** (`k8s/base/job-migrate.yaml`). Terraform lo tiene en su estado: si Kubernetes lo borrara, el siguiente plan lo volvería a crear.

### Datos: dos mecanismos a propósito
| `datos` | Origen | Mecanismo | Orden |
|---|---|---|---|
| `respaldo` (hoy, `prod`) | Volcado `pg_dump -Fc` en S3, fijado por su `VersionId` | `terraform_data` con `local-exec` (`restaurar-respaldo.sh`), réplica del paso 9B: descarga en quien ejecuta, pod de herramientas en `default` y `pg_restore` por la entrada estándar de `kubectl exec` | Restauración → `migrate` → Deployments |
| `catalogo` (hoy, `dev`) | `db/seed_data.sql`, sin cambios | ConfigMap con el SQL y Job `carga-catalogo` en `default` que ejecuta `cargar-catalogo.sql` | `migrate` → catálogo → Deployments |

**Por qué son distintos.**
- El volcado es binario y grande, y un ConfigMap está pensado para texto pequeño, con un límite de 1 MiB. Leerlo desde un pod exigiría una identidad de AWS dentro del clúster de Azure, que no existe.
- El SQL del catálogo es texto pequeño (26 KB), está versionado en el repositorio y cabe en un ConfigMap. Por eso entra al clúster con recursos declarativos.

**La restauración es la parte menos declarativa de la configuración.**
- Terraform solo registra que se ejecutó: `terraform_data` cambia si cambian el servidor o el `VersionId`.
- No conoce el contenido de la base. El plan no detecta deriva en los datos, y el destroy no deshace la restauración.

Se eligió así porque:
- reproduce los comandos del paso 9B, así que el tiempo es comparable con el de la línea base;
- el servidor es privado y solo se alcanza desde el clúster;
- las alternativas exigían una identidad de AWS en el clúster (un Job que lee de S3) o acceso de red desde quien ejecuta (un proveedor de PostgreSQL).

**Guardas.** Son explícitas, se comprueban contra la base y escriben su decisión: la del respaldo en la salida del apply, y la del catálogo en los registros del Job `carga-catalogo`:
- **Respaldo:** si existe `public.django_migrations`, la base ya tiene el esquema y no se restaura (`GUARDA: ...`). Si no existe, se restaura (`RESTAURADO: ...`). Evita restaurar sobre datos cuando `terraform_data` se reemplaza.
- **Catálogo:** solo se ejecuta `db/seed_data.sql` si `muscle_group`, `equipment` y `exercise` están vacías (`CARGA: ...`); si no, `GUARDA: ...`. `seed_data.sql` empieza con un `TRUNCATE` del catálogo, y la guarda impide que borre datos existentes.

### Publicación y criterio de respuesta
- **Registro A.**
  - Lleva `allow_overwrite`, equivalente al `UPSERT` del runbook: adopta un registro que haya quedado de una ejecución anterior. Desde ahí está en el estado y lo borra el destroy.
  - `aws_route53_record` no termina hasta que Route 53 confirma el cambio en sus servidores (`INSYNC`).
- **Certificate.**
  - Se aplica después del registro y espera a `Ready` hasta 15 minutos.
  - El emisor es una variable: `letsencrypt-staging` o `letsencrypt-prod`.
  - No hay una espera activa de DNS. La comprobación previa de cert-manager no pide la validación a Let's Encrypt hasta que la URL del desafío responde.
- **Criterio.**
  - Lo comprueba un `data "http"` con reintentos y dos `postcondition`: el `200`, y los `exercise_count` por grupo muscular comparados con una referencia. Las dos se comprueban siempre, en todos los entornos.
  - La referencia la elige la composición según `datos`: con `respaldo`, los conteos guardados junto al volcado en S3, leídos por su `VersionId`; con `catalogo`, `db/conteos.json`, versionado junto a `db/seed_data.sql`. `scripts/comprobar-entornos.sh` comprueba que el JSON y el SQL concuerdan.
  - Con `letsencrypt-staging` no verifica el certificado, como el `-k` del recorrido A.
  - Cada plan posterior repite el `GET`: si la aplicación deja de responder, el plan falla. Lo mismo pasa con `terraform destroy`, que refresca antes de destruir. Con la aplicación caída se destruye con `-refresh=false` (paso 10.2 del runbook).

### Verificación funcional
`scripts/verificar-funcional.sh` comprueba la aplicación publicada desde quien ejecuta. Lo llaman:
- el paso de verificación de `.github/workflows/despliegues.yml`;
- el paso 9 de `.github/workflows/infraestructura.yml`;
- el paso 9.9 del runbook;
- la dimensión de funcionamiento de `scripts/verificar-equivalencia.sh` (paso 9.10).

No sustituye al criterio de respuesta (paso 9.9 del runbook). Se lanza así:
```bash
bash scripts/verificar-funcional.sh [--inseguro] [--resolver <ipv4>] <url> <referencia>
```
- **Entradas:**
  - `url`: la URL pública, `terraform output -raw url`.
  - `referencia`: el `exercise_count` de cada grupo muscular. Es la salida `conteos` (`terraform output -json conteos`) o una lista con el formato de `db/conteos.json`.
  - `--inseguro`: no verifica el certificado, para el emisor `letsencrypt-staging`.
  - `--resolver <ipv4>`: conecta a esa dirección en lugar de la que da el DNS para el nombre de la URL (`curl --resolve`). El nombre sigue en el SNI y en la cabecera `Host`, así que el certificado y el host permitido se comprueban contra él. Sirve para verificar un entorno antes de que el nombre apunte a él. Si el balanceador tiene nombre, se resuelve antes a una IPv4.
  - Las opciones van en cualquier orden, antes de la URL.
  - Variables opcionales:
    - `TIEMPO_MAXIMO`: 10 s por intento;
    - `REINTENTOS`: 5, de la disponibilidad;
    - `ESPERA_REINTENTO`: 10 s.

    Las consultas filtradas comparten 2 reintentos. `despliegues.yml` fija las tres variables a esos mismos valores.
- **Comprobaciones:**
  1. Disponibilidad: `GET /api/v1/muscle-groups/` responde `200` con la lista de grupos musculares.
  2. Consulta filtrada: `GET /api/v1/exercises/?muscle_group=<id>` devuelve, para cada grupo, tantos ejercicios como su `exercise_count`, todos con ese grupo.
  3. Datos persistidos: el `exercise_count` de cada grupo es el de la referencia.
- **Salida:**
  - con `--resolver`, primero una línea `Resolución: <nombre>:<puerto> → <ip> (--resolver), sin DNS`;
  - una línea `OK` o `FALLO` por comprobación, con los intentos o reintentos que usó;
  - una línea `RESULTADO` con los reintentos usados.

  Los workflows la guardan en `verificacion-funcional.txt`, en el artefacto de la ejecución.
- **Tiempo de los intentos fallidos, como mucho:**
  - en la disponibilidad, `(REINTENTOS + 1) × TIEMPO_MAXIMO + REINTENTOS × ESPERA_REINTENTO`;
  - en las consultas filtradas, `3 × TIEMPO_MAXIMO + 2 × ESPERA_REINTENTO`.

  Con errores inmediatos solo cuentan las esperas. Con los valores de `despliegues.yml` son 50 s y 20 s con errores inmediatos, y 110 s y 50 s si la API no contesta.
- **Requisitos:** bash, curl y jq.
- **Código de salida:**
  - `0` si pasan las tres;
  - si alguna falla, el número de la primera que falla, después de informar de las tres. Si falla la 1, la 2 y la 3 salen como fallidas sin comprobar;
  - `4` si una entrada no es válida o falta una herramienta. En ese caso no se comprueba nada.

**Validación de la verificación.** `scripts/validar-verificar-funcional.sh` ejecuta el script contra una API simulada en `127.0.0.1`, que en cada caso rompe una sola cosa. Se lanza sin nube ni credenciales, y por defecto deja el registro en `/tmp`:
```bash
bash scripts/validar-verificar-funcional.sh
```
Para registrar una evidencia, `SALIDA` se pone a mano, desde la raíz del repositorio y con un nombre que no exista:
```bash
SALIDA=mediciones/evidencias/validacion-verificar-funcional-<épica> bash scripts/validar-verificar-funcional.sh
```
- **Requisitos:** bash, git, curl y jq, más `python3` para la API simulada y `openssl` para los certificados de los casos HTTPS: uno autofirmado y una CA de prueba con certificados para `funcional.invalid` y `otro.invalid`. Con `validar-recuperacion-datos.sh`, son los dos scripts del repositorio que necesitan `openssl`.
- **Casos:** 43, todos en el propio script:
  - 34 fallos inyectados: entradas no válidas, cada camino de las tres comprobaciones, reintentos agotados e intentos que no contestan;
  - 9 controles negativos, entre ellos los reintentos que acaban bien.

  Los casos 36 a 43 cubren `--resolver`, con el nombre `funcional.invalid`, que no resuelve nunca:
  - **llega a la API solo con la opción:** casos 36 y 37;
  - **el certificado se verifica contra el nombre:** el 38 pasa con un certificado de la CA para ese nombre; el 39, con el de otro nombre, falla (`curl: (60)`), así que `--resolver` no desactiva la verificación;
  - **las opciones van en cualquier orden:** caso 40;
  - **sin puerto, se usa el 443:** caso 41;
  - **entradas no válidas:** casos 42 y 43.
- **Acierto:** un caso acierta si cumple todo esto:
  - el código de salida es el esperado;
  - el informe tiene la línea `FALLO [n]` de cada comprobación esperada y la línea `OK [n]` de cada una que debe pasar;
  - con `0`, no hay ninguna línea `FALLO`; con `4`, ninguna `OK` ni `FALLO`;
  - si el caso fija un máximo de segundos, el script termina antes;
  - si el caso fija una línea esperada, el informe la tiene.
- **Registro:** `${SALIDA}.tsv`. Si ya existe, el arnés no lo sobrescribe y termina con `2`. La cabecera lleva:
  - el blob y el último commit del script, y el blob del arnés;
  - el commit del repositorio y los cambios locales;
  - las versiones de las herramientas, la fecha y los recuentos.

  Después viene una línea por caso, con lo esperado, lo obtenido, los segundos que tardó y el resultado.
- **Código de salida:** `0` si todos los casos dan lo esperado, `1` si alguno no, y `2` si falta una herramienta, el registro ya existe o la API simulada no arranca.

### Verificación de equivalencia
`scripts/verificar-equivalencia.sh` comprueba que un entorno en pie es el que declara: su código, sus `terraform.tfvars`, los valores de sesión con que se aplicó (salida `valores_sesion`) y `terraform/entorno/especificacion.json`. Lo llaman el paso 9 de `.github/workflows/infraestructura.yml` y el punto 10 del paso 9 del runbook. Se lanza así:
```bash
SALIDA=<prefijo> bash scripts/verificar-equivalencia.sh <entorno>
```
- **Entradas:**
  - `entorno`: el directorio del entorno, `dev` o `prod`.
  - `EJECUCION`: la ejecución que creó el entorno.
  - Las variables `TF_VAR_` de sesión de los pasos 1 y 6 del runbook.
  - `SALIDA`, opcional: prefijo del registro. Por defecto, `/tmp/equivalencia-<entorno>-<fecha>`.
- **Antes de comprobar nada**, el script exige lo siguiente, y si falta algo termina con `7`:
  - las dos configuraciones inicializadas y con sus salidas en el estado;
  - las variables de sesión iguales a las de `valores_sesion`. Con otras, el plan mostraría cambios que no son del entorno;
  - kubectl apuntando al servidor de la salida `cluster_host`;
  - que el registro no exista.
- **Comprobaciones**, por dimensión:
  1. Recursos:
     - los recursos de Terraform de las dos configuraciones son los de las entradas `recursos_terraform` de la especificación;
     - los recursos con la etiqueta del entorno en el inventario son los de la entrada `inventario`, todos de la ejecución. Se admite una fila más: la IP pública del Gateway, identificada por su dirección. El tipo, el nombre y el grupo se comparan sin distinguir mayúsculas, como en la comprobación 13 de `scripts/comprobar-entornos.sh`.

     Si falla una consulta por etiquetas del inventario, el inventario no se compara.
  2. Configuración efectiva:
     - plan sin cambios en las dos configuraciones;
     - el Job `arranque-base-datos` con sus cuatro mensajes, y `DB_HOST`;
     - nodos `Ready`, en la cantidad declarada;
     - emisor OIDC y Workload Identity; una sola credencial federada, la del ServiceAccount; clúster sin `linuxProfile`;
     - Deployments disponibles y Jobs completos: los que nombra la especificación y los de la base;
     - certificados `Ready` y del emisor de la sesión, y listener `https` del Gateway `Programmed`.
  3. Versiones:
     - Kubernetes en la versión menor declarada, la misma en el plano de control, el grupo de nodos y cada nodo;
     - PostgreSQL en la versión mayor declarada;
     - el controlador de Envoy Gateway y cert-manager con la etiqueta declarada;
     - los Jobs de la base con `imagen_cliente_postgresql`;
     - las imágenes de la aplicación con la etiqueta de la sesión, y sus pods con los digests que esa etiqueta tiene en el ACR.
  4. Conectividad:
     - el registro A en la zona autoritativa apunta a `gateway_ip`. El id de la zona sale del estado de la aplicación;
     - el Service LoadBalancer y una IP pública del grupo de nodos tienen esa dirección;
     - `http://` responde `301` a `https://`, y `/admin/` no sirve el admin de Django;
     - PostgreSQL sin acceso público, las dos reglas del NSG de la base y el enlace de la zona DNS privada;
     - la IP de los nodos, dentro de su subred.
  5. Funcionamiento: `scripts/verificar-funcional.sh` con la salida `conteos`, y `--inseguro` si el emisor no es `letsencrypt-prod`.
- **Salida:**
  - una línea por comprobación: `OK`, `FALLO`, `NO VERIFICADO` si la consulta no se pudo hacer, o `DATO`;
  - una línea `RESULTADO` por dimensión, y una final.

  Las líneas `DATO` registran, sin compararlo, lo que la declaración no fija: el parche de Kubernetes, la imagen y los canales de actualización de los nodos, las versiones del servidor PostgreSQL, los digests y si la IP del Gateway lleva etiquetas.
- **Registro:** `<SALIDA>.tsv`, con las columnas `ejecucion`, `entorno`, `dimension`, `comprobacion`, `resultado`, `esperado` y `observado`. Tiene una fila por línea de comprobación y una de resultado por dimensión. El inventario que consulta queda en `<SALIDA>-inventario.tsv`. El workflow usa `SALIDA=$TRABAJO/equivalencia-9`, así que los dos archivos van en el artefacto del ciclo.
- **Requisitos:** bash, az, aws, kubectl, terraform, jq, curl, dig y python3, con sesión en las dos nubes.
- **Código de salida:**
  - `0` si pasan las cinco;
  - si alguna falla, el número de la primera que falla, de `1` a `5` en el orden de arriba, después de comprobarlas todas;
  - `6` si ninguna falla, pero alguna comprobación quedó `NO VERIFICADO`;
  - `7` si la entrada no es válida o falta una herramienta. En ese caso no se comprueba nada ni queda registro.

**Validación de la equivalencia.** `scripts/validar-verificar-equivalencia.sh` ejecuta el script en directorios temporales. Cada uno tiene una copia mínima del repositorio y sustitutos de `az`, `aws`, `kubectl`, `terraform`, `dig`, `curl`, `inventario-recursos.sh` y `verificar-funcional.sh`. Los datos de ejemplo son los de un entorno correcto, con las filas de `inventario-5.tsv` de un ciclo de cada entorno de la serie, y cada caso rompe una sola cosa. Se lanza sin nube ni credenciales, y por defecto deja el registro en `/tmp`:
```bash
bash scripts/validar-verificar-equivalencia.sh
```
Para registrar una evidencia, `SALIDA` se pone a mano, desde la raíz del repositorio y con un nombre que no exista:
```bash
SALIDA=mediciones/evidencias/validacion-verificar-equivalencia-<épica> bash scripts/validar-verificar-equivalencia.sh
```
- **Requisitos:** bash, git, jq y python3.
- **Casos:** 79, todos en el propio script:
  - 49 fallos inyectados: al menos uno por comprobación de las cinco dimensiones, y dos que combinan dimensiones para comprobar qué código sale;
  - 8 consultas que no se pueden hacer, que terminan con `6`;
  - 12 entradas no válidas;
  - 10 controles negativos. En uno de ellos cambia todo lo no declarado y solo cambian las líneas `DATO`.

  Los casos 76 a 78 ponen en el inventario el grupo, el tipo o el nombre con otra caja: el 76 es lo que devolvió Azure en la ejecución de validación, con el grupo de nodos como `mc_` en el NSG de los nodos, el balanceador y la IP del Gateway. Son controles negativos. El 79, un grupo que difiere en algo más que la caja, tiene que seguir fallando.
- **Acierto:** un caso acierta si cumple todo esto:
  - el código de salida es el esperado y el informe tiene la línea esperada;
  - con `0`, no hay ninguna línea `FALLO` ni `NO VERIFICADO`; con `6`, ninguna `FALLO`;
  - con `7`, no hay ninguna línea de comprobación ni queda registro, o el que había sigue intacto;
  - en los demás, el registro tiene una fila por línea de comprobación más una de resultado por dimensión;
  - ningún valor secreto de las salidas de Terraform aparece en el informe ni en el registro.
- **Registro:** `${SALIDA}.tsv`. Si ya existe, el arnés no lo sobrescribe y termina con `2`. La cabecera lleva:
  - el blob y el último commit del script, y los blobs de la especificación y del arnés;
  - el commit del repositorio y los cambios locales;
  - los inventarios de los que salen los datos, las versiones de las herramientas, la fecha y los recuentos.

  Después viene una línea por caso, con lo esperado, lo obtenido, cuántas líneas de cada clase dio y el resultado.
- **Código de salida:** `0` si todos los casos dan lo esperado, `1` si alguno no, y `2` si falta una herramienta, un archivo del repositorio o el registro ya existe.

### Destrucción y balanceador del Gateway
Se destruye antes que la infraestructura (ver «Orden de destrucción»). Al borrarse el Gateway, Envoy Gateway borra el Service `LoadBalancer` de su proxy, y Kubernetes no lo da por borrado hasta que el controlador de Azure quita la regla y la IP pública del Gateway del balanceador. Por eso `modulos/controladores` espera, al destruir, a que no quede ningún Service `LoadBalancer` en `envoy-gateway-system`, y solo después desinstala Envoy Gateway. Si se desinstalara antes, nada borraría el Service.

**Respaldo antes de destruir (trabajo futuro).** Esta configuración no hace el respaldo a S3. Su sitio es el workflow de destrucción del entorno, como paso previo al `terraform destroy`, con el servidor todavía en pie.

> **Aviso:** mientras ese workflow no exista, destruir un entorno con `datos = "respaldo"` (hoy, `prod`) pierde los datos escritos desde la última restauración. El siguiente apply restaura el respaldo fijado por `respaldo_version`, no el estado de la base antes de destruir. En la serie de la línea base es lo esperado, porque cada repetición restaura el mismo respaldo.

### Diferencias con el runbook de la línea base
- **Sin TTL en el Job `migrate`.** Es un cambio de artefacto. No afecta a la ventana medida, porque el TTL solo actuaba una hora después de terminar el Job.
- **Espera de DNS.** Solo se espera la confirmación de Route 53. No hay una espera del servidor de la zona ni del resolutor local, así que el tiempo hasta el certificado no se compara con la marca `espera-dns` del runbook.
- **Emisores.** Los reintentos del proveedor sustituyen a la repetición manual del paso 7.2.
- **Overlay.** Se renderiza en una copia temporal, en lugar de editar `k8s/overlays/prod/` con `sed` y restaurarlo después con `git restore`. Ese overlay ya no existe: lo sustituye el overlay único `k8s/overlays/entorno/`, con marcadores sin nombre de entorno (`<host>` en lugar de `<host-prod>`, `<key_vault_uri>` en lugar de `<key_vault_prod_uri>` y `ENV=<entorno>` en lugar de `ENV=prod`). Con los valores de prod produce los mismos manifiestos.
- **Pod de herramientas.** Toma la contraseña de `tfm_app` del Secret `arranque-base-datos` que deja la infraestructura, no de una variable de la terminal. Se llama `restauracion-respaldo`.
- **Criterio.** Se comprueba con el proveedor `http` en lugar de `curl` y `jq`, con la misma comparación: `exercise_count` por nombre de grupo muscular.
- **Fuera de esta configuración:** las comprobaciones posteriores del paso 13.5, el paso 14 (superusuario y respaldo de referencia, solo en el recorrido A) y el acceso al admin del paso 15.

### Notas de seguridad
- **Credenciales en el estado.** El estado de la aplicación contiene las salidas de la infraestructura que lee, incluidas las credenciales de cliente del clúster. Está en la misma cuenta de almacenamiento, con acceso por Azure AD. Los provisioners no añaden credenciales: solo guardan el grupo y el nombre del clúster.
- **kubeconfig de los comandos locales.** Lo escribe `az aks get-credentials` con las credenciales de usuario del clúster, en un directorio temporal que el comando borra al terminar. No pasa por el estado ni por la salida de Terraform.
- **Contraseña de los pods de herramientas.** Los pods de la restauración y del catálogo leen la contraseña de `tfm_app` con `secretKeyRef` del Secret que crea la infraestructura. Su namespace, nombre y clave llegan por la salida `secreto_base_datos` de la infraestructura, no la contraseña. Esta configuración no guarda otra copia.
- **Respaldo en el disco de quien ejecuta.** El volcado pasa por un directorio temporal de quien ejecuta, y el script lo borra al terminar. Contiene los datos y el hash de la contraseña del superusuario.

## Recuperación en AWS: infraestructura
`recuperacion/aws/infraestructura/` crea el entorno de recuperación en `us-east-1`. Es un solo directorio, sin módulos ni directorios por entorno. Lee la capa base de AWS con `terraform_remote_state` y no lee nada de Azure. Su estado está en el bucket del estado de la capa base de AWS, con la clave `recuperacion-infraestructura.tfstate`.

| Archivo | Qué crea |
|---|---|
| `red.tf` | VPC `10.20.0.0/16` en dos zonas (sin `use1-az3`), con subredes públicas (balanceador y un NAT), del clúster (salida por el NAT) y de la base (sin salida fuera de la VPC) |
| `cluster.tf` | Clúster EKS 1.36 con soporte estándar, acceso por entradas de acceso, grupo de nodos administrado (2 × `c7a.large`, Amazon Linux 2023), el complemento del agente de EKS Pod Identity y los dos barridos de la destrucción (`barrido.sh`) |
| `base-datos.tf` | PostgreSQL 18 en RDS (`db.t4g.medium`, 32 GiB), privado, con acceso al puerto solo desde el grupo de seguridad del clúster, y el parámetro `DB_HOST` en Parameter Store |
| `identidades.tf` | Un rol y una asociación de Pod Identity para el backend (`gymscreen/backend`) y para cert-manager (`cert-manager/cert-manager`) |

- **Entradas:**
  - `terraform.tfvars`: los valores del entorno, versiones y tamaños, fijados entre mediciones;
  - con `TF_VAR_`: `bucket_estado_aws` y `ejecucion`, como en Azure.
- **Backend:** `backend.hcl` se copia de `backend.hcl.example` con el bucket de `base/aws/backend.hcl`, **sin la clave**. Si llevara la clave, `-backend-config` sustituiría la de `backend.tf`.
- **Comandos,** desde el directorio:
  ```bash
  terraform init -backend-config=backend.hcl
  terraform plan -out=recuperacion.tfplan
  terraform apply recuperacion.tfplan
  aws eks update-kubeconfig --region us-east-1 --name "$(terraform output -raw cluster_nombre)"
  ```
- **Recursos que crea el plan:** 45; el workflow escribe la cifra en su registro. Hasta el ajuste `30-12-2026-c` incluido eran 43: los dos `terraform_data` de los barridos llegaron después, y los registros de antes dicen 43.
- **Barridos de la destrucción** (`barrido.sh`): lo que EKS y el CNI de los nodos crean en la VPC sin Terraform, y que a veces dejan. Lo llaman dos `terraform_data` de `cluster.tf` al destruirse:
  - el de las **interfaces huérfanas del CNI**, después de los nodos y antes del clúster. Una que quede `available` impide borrar su subred y retiene el grupo de seguridad del clúster;
  - el del **grupo de seguridad que EKS crea con el clúster**, después del clúster y antes de la VPC, por si EKS no pudo borrarlo.
  - Solo tocan lo que lleva las marcas del CNI o de EKS, comprobadas en cada respuesta. Si queda algo al acabar, unos 5 minutos, fallan con lo que queda y con lo que lo retiene.
  - Al crear no hacen nada. Quien destruye necesita `bash`, la CLI de AWS v2 y `jq`, desde la terminal o desde el workflow.
  - Si un barrido falla: «Si la destrucción de AWS se atasca», en `docs/runbook-recuperacion.md`.
- **Quién puede aplicarla:** cualquier identidad con los permisos de la identidad de GitHub de la capa base. Son `PowerUserAccess`, más IAM limitado a roles y políticas con el prefijo `tfm-unir-` y a la lectura del rol vinculado de los grupos de nodos de EKS, que EKS comprueba con la identidad que llama.
- **Administradores del clúster:** son fijos, los dos de la capa base: el usuario de la terminal (`administrador_cluster_arn`) y esa identidad de GitHub.
  - El plan es el mismo lo lance quien lo lance, y la terminal y el workflow pueden seguir el uno con lo que creó el otro.
  - Para seguir con la aplicación, quien aplica tiene que ser uno de los dos.
  - La capa base se niega a publicar el usuario si coincide con la identidad de GitHub: el clúster tendría un solo administrador.
  - **`aws eks list-access-entries` da cuatro entradas, no dos.** Las dos de Terraform, que son las de estos administradores, con `AmazonEKSClusterAdminPolicy`. Y dos que añade EKS por su cuenta, que no están en el estado ni cuentan en el plan, y se borran con el clúster:
    - la del rol de los nodos, que EKS crea con el grupo de nodos para que se unan al clúster;
    - la de su propio rol vinculado, `AWSServiceRoleForAmazonEKS`, al que el servicio de eventos de EKS asocia `AmazonEKSEventPolicy`. Así consta en CloudTrail, a los 4 minutos de empezar a crear el clúster, en la recuperación del ajuste `30-12-2026-c`.
- **Salidas:**
  - `region`, `cluster_nombre`, `cluster_endpoint` y `cluster_certificado_ca`: la conexión al clúster;
  - `base_datos`, con host, puerto, base y usuario, y `db_host_parametro`;
  - `bucket_respaldos`, `prefijo_parametros` y `prefijo_secretos`: lo que necesita la restauración, que va antes que la aplicación. Solo dependen de la capa base y de las variables, así que ya se conocen en el plan: el workflow de recuperación los lee del plan guardado para comprobar el respaldo antes de crear nada;
  - `roles_pod_identity`;
  - `versiones`: los valores efectivos que la declaración no fija y que se registran como dato. Son la versión de Kubernetes y la de la plataforma de EKS, la imagen de los nodos, el agente de Pod Identity y la versión menor de PostgreSQL.
- **Diferencia declarada con el entorno de Azure:** en AWS, la aplicación usa el usuario maestro de RDS. En Azure tiene su propio usuario, `tfm_app`, que crea el Job de preparación de la base con los permisos que le da (`arranque-base-datos.sql`), distinto del administrador del servidor.
- **Base de datos:**
  - el usuario maestro es el de la aplicación (`DB_USER`), con la contraseña `DB_PASSWORD` de Secrets Manager. RDS crea la base `DB_NAME` al crear la instancia;
  - la contraseña se lee como valor efímero y se pasa con un argumento de solo escritura, así que no llega al estado ni al plan;
  - no lleva instantánea final ni protección contra el borrado.
- **Identidades de pod:**
  - el backend solo puede leer los dos secretos de la recuperación y los parámetros de su prefijo;
  - cert-manager solo puede crear y borrar registros TXT `_acme-challenge` en la zona (`politicas/cert-manager-route53.json`), no el registro del nombre de prod;
  - las asociaciones no necesitan que existan todavía el namespace ni el ServiceAccount.
- **Residuos:** la parte 3 de `scripts/inventario-recursos.sh` detecta en AWS un clúster EKS, una instancia RDS, un NAT, una IP elástica, un balanceador o una VPC que queden en pie. El criterio de «no queda nada» después de destruir es el de `scripts/recuperacion/comprobar-residuos.sh` («Recuperación en AWS: desastre y residuos»): el código del inventario no basta, porque la API de etiquetado conserva durante horas entradas de recursos ya borrados.

## Recuperación en AWS: aplicación
`recuperacion/aws/aplicacion/` despliega la aplicación en el clúster de la recuperación. Lee las salidas de su infraestructura y las de la capa base de AWS con `terraform_remote_state`, y su estado tiene la clave `recuperacion-aplicacion.tfstate`. Se aplica después de crear la infraestructura y de restaurar los datos, y se destruye antes que la infraestructura.

| Archivo | Qué hace |
|---|---|
| `controladores.tf` | Envoy Gateway y cert-manager, con las mismas versiones y valores que en Azure. La GatewayClass `envoy` y su `EnvoyProxy` (`manifiestos/gatewayclass-envoyproxy.yaml`) piden al controlador de servicios de EKS un NLB con las etiquetas del proyecto. Los emisores `letsencrypt-staging` y `letsencrypt-prod` resuelven el desafío DNS-01 en Route 53 (`manifiestos/clusterissuer-letsencrypt-dns01.yaml`) |
| `aplicacion.tf` | Los manifiestos de `k8s/overlays/entorno` con la capa de `kustomize/` encima, en el orden de Azure: objetos, Job de migraciones y Deployments. También el certificado del nombre de prod |
| `outputs.tf` | `url`, `balanceador`, `conteos` y `valores_sesion` |

- **Capa de AWS** (`kustomize/kustomization.yaml`):
  - sustituye las imágenes del ACR por las de ECR, con la misma etiqueta;
  - añade al ConfigMap `backend-config` la región y los prefijos que lee la rama `recuperacion` de `config.py`. `ENV=recuperacion` llega por el marcador `<entorno>` del overlay común;
  - el overlay común no cambia. Sus marcadores de Azure reciben valores que la rama de AWS no lee.
- **Renderizado:**
  - `kustomize/renderizar.sh` copia `k8s/` en un temporal, sustituye los marcadores de las dos capas y ejecuta `kubectl kustomize`. Si queda un marcador sin valor, termina con un error;
  - lo usan igual Terraform (fuente de datos `external`) y el runbook manual, con un JSON por la entrada estándar: `ruta_k8s`, `ruta_capa` y `marcadores`.
- **Entradas:**
  - `terraform.tfvars`: `entorno`, `etiqueta_entorno`, `region` y las versiones de los controladores;
  - con `TF_VAR_`: `bucket_estado_aws`, `ejecucion` (la etiqueta del NLB), `tag_imagenes` (una etiqueta replicada en ECR), `emisor_certificado`, y `conteos_clave` y `conteos_version` (los conteos guardados con el respaldo restaurado).
- **Backend:** como el de la infraestructura, `backend.hcl` sin la clave.
- **Clúster:** los proveedores piden un token con `aws eks get-token` en cada llamada, así que necesitan la CLI de AWS con sesión, y el token no caduca en un apply largo.
- **Lo que no hace, a diferencia de la aplicación de Azure:**
  - no crea el registro DNS: la conmutación del tráfico es un paso aparte;
  - no lleva el criterio de respuesta por HTTP, que necesitaría el nombre ya apuntando aquí. La verificación es `scripts/verificar-funcional.sh --resolver <ipv4 del balanceador> <url> <conteos>`;
  - no restaura los datos: la restauración es un paso propio antes de este apply. El Job de migraciones encuentra el esquema ya aplicado.
- **Certificado:** con DNS-01 se pide en cuanto existen los emisores, sin esperar a ningún registro DNS, y el apply espera a que esté `Ready`.
- **Destrucción:** antes de desinstalar Envoy Gateway, espera a que desaparezca el Service LoadBalancer del proxy, y con él el NLB. Si quedara el NLB, la VPC no se podría borrar con la infraestructura.

## Recuperación en AWS: datos
Los scripts de `scripts/recuperacion/` toman el respaldo de la base de origen, que es la de prod en Azure, lo restauran en RDS y miden cuántos datos se pierden. Se ejecutan desde la terminal, con sesión en las dos nubes, y no usan Terraform. La restauración va antes del apply de la aplicación de AWS.

| Script | Qué hace |
|---|---|
| `sondeo.sh iniciar` | Lanza en el clúster de origen el pod `sondeo`, que ejecuta `bucle-sondeo.sh`: crea `public.sondeo` y escribe una fila por segundo, numerada y con la hora de la base. Mide el periodo real con las filas 1 a 6 y deja la marca «sondeo inicio» |
| `respaldo.sh` | Pide los conteos a la API del origen, exporta una instantánea, calcula con ella el estado de la base (`estado-base.sql`) y lanza `pg_dump --snapshot`. Sube a S3 el volcado, los conteos y el manifiesto, y deja las marcas «respaldo inicio» y «respaldo fin» |
| `sondeo.sh parar` | Marca t0, para el sondeo y registra la última fila escrita (n) y el desfase entre el reloj de quien ejecuta y el de la base |
| `restaurar.sh` | Restaura en RDS el volcado del manifiesto y compara el resultado con el estado del manifiesto (`comparar-estado.sh`) |
| `contrastar-sondeo.sh` | Lee el sondeo en las dos bases y decide con `contrastar-filas.sh` qué filas se recuperaron, cuáles no y cuánto se perdió |

`bucle-sondeo.sh`, `estado-base.sql`, `comparar-estado.sh` y `contrastar-filas.sh` son piezas de los otros. Las dos últimas solo leen archivos, para poder comprobarlas sin nubes.

- **Orden de una ejecución:** `sondeo.sh iniciar`, `respaldo.sh`, `sondeo.sh parar`, `restaurar.sh`, el apply de la aplicación de AWS con los conteos del respaldo, la verificación funcional con `--resolver` y `contrastar-sondeo.sh`. El contraste va al final, con el origen todavía en pie, porque lee de él todas las filas escritas.
- **Entradas:** variables de entorno, ninguna sensible. Cada script lista las suyas en la cabecera:
  - origen: `SUSCRIPCION`, `GRUPO_RECURSOS`, `CLUSTER`, `NAMESPACE`, `IMAGEN`, `SECRETO_NOMBRE`, `SECRETO_CLAVE`, `PG_HOST`, `PG_PUERTO`, `DB_USUARIO` y `DB_NOMBRE`, con los mismos valores que recibe `restaurar-respaldo.sh` en la aplicación de Azure;
  - destino: `CLUSTER_AWS`, `NAMESPACE_AWS`, `PREFIJO_PARAMETROS` y `PREFIJO_SECRETOS` (los `AWS_PARAMETERS_PREFIX` y `AWS_SECRETS_PREFIX` del backend) y `AWS_REGION`. Las dos primeras llevan el sufijo `_AWS` para convivir en la misma sesión con las del origen;
  - respaldo: `BUCKET`, el de respaldos de la capa base de AWS, `HOST_PUBLICO` y `EMISOR_CERTIFICADO`. `restaurar.sh` toma las `RESPALDO_*` de `respaldo.env`;
  - ejecución: `EJECUCION` y `TRABAJO`, la carpeta de la ejecución, con su `marcas.tsv`.
- **Marcas,** en `$TRABAJO/marcas.tsv`, con `recuperacion` en la tercera columna:
  - «sondeo inicio», cuando se confirma que el sondeo escribe;
  - «respaldo inicio», la hora de quien ejecuta en el instante en que se exporta la instantánea. Es la frontera de los datos, no el comienzo del script;
  - «respaldo fin». `respaldo.sh` escribe sus dos marcas solo si termina bien: un intento fallido no deja marcas;
  - «t0», la hora de quien ejecuta justo antes del aviso de parada. `sondeo.sh parar` la escribe en cuanto la tiene, aunque algo falle después, y no escribe otra si ya hay una.
- **Respaldo en S3:**
  - prefijo `prod/recuperacion/<EJECUCION>/`, con `respaldo.dump`, `conteos.json` y `manifiesto.json`;
  - el prefijo tiene que estar sin usar, sin objetos, versiones ni marcas de borrado, y nada se sobrescribe (`--if-none-match '*'`). Si falla después de subir algo, la ejecución se repite con otro identificador;
  - el manifiesto lleva la clave, el `VersionId`, el sha256 y el tamaño de los otros dos, así que para restaurar basta con el manifiesto y su `VersionId`;
  - `$TRABAJO/respaldo/respaldo.env`, para cargar con `.`, deja las `RESPALDO_*` de `restaurar.sh` y `CONTEOS_CLAVE` y `CONTEOS_VERSION`, que son `TF_VAR_conteos_clave` y `TF_VAR_conteos_version` de la aplicación.
- **Instantánea:** una sola sesión de `psql`, en un pod del clúster de origen, abre una transacción `REPEATABLE READ` de solo lectura y exporta su instantánea. En esa transacción calcula el estado y lanza `pg_dump --snapshot`. El volcado y el estado ven los mismos datos, así que el manifiesto sabe hasta qué fila del sondeo entra en el volcado (k). Lo que se escribe mientras dura el volcado no entra.
- **Dos fuentes de conteos:** `conteos.json` sale de la API del origen, y el conteo de cada tabla del manifiesto sale de la instantánea. Son dos caminos distintos, así que una divergencia queda a la vista: la restauración compara RDS con el estado del manifiesto, y la verificación funcional compara la API restaurada con `conteos.json`. Los conteos se piden antes de la instantánea: sin conteos no hay respaldo.
- **Restauración:**
  - lee la conexión de donde la lee el backend: `DB_HOST`, `DB_PORT`, `DB_USER` y `DB_NAME` en Parameter Store, y `DB_PASSWORD` en Secrets Manager;
  - **guarda:** si RDS ya tiene `django_migrations`, no restaura, lo dice y pasa a comparar;
  - sin esquema, comprueba el sha256 y el tamaño del volcado antes de `pg_restore`, que va en una sola transacción, como en Azure;
  - termina con `0` solo si la base coincide con el manifiesto: las mismas migraciones, las mismas tablas con los mismos conteos (una tabla que falta no cuenta como vacía) y el sondeo de 1 a k.
- **Sondeo:**
  - escribe al ritmo de 1 s con una conexión nueva por fila. Si la base no responde, reintenta la misma fila, y `ON CONFLICT DO NOTHING` evita duplicados;
  - se para con un archivo de aviso que `parar` crea dentro del pod, y el bucle termina en la vuelta siguiente;
  - la tabla queda en el origen y entra en el volcado: la base restaurada la tiene con las filas 1 a k. La aplicación no la usa;
  - `iniciar` se niega si la tabla ya tiene filas: cada ejecución empieza con ella vacía.
- **Tolerancia de 2 s,** la misma en los dos bordes:
  - **frontera:** la fila k queda a 2 s o menos antes de la instantánea. Si no, el sondeo no escribía cuando se tomó el respaldo y el límite inferior de la pérdida sería falso. Lo comprueban `respaldo.sh` y el contraste;
  - **parada:** la fila n queda a 2 s o menos de t0, las dos en el reloj de la base. Si no, el sondeo dejó de escribir antes y la pérdida observada saldría menor que la real. `sondeo.sh parar` avisa y el contraste falla;
  - el periodo del bucle es el mínimo de los dos bordes. `iniciar` lo mide y deja en `$TRABAJO/sondeo-inicio.json` el margen hasta la tolerancia, con un `AVISO` si se agota.
- **Contraste:**
  - exige que lo escrito vaya de 1 a n sin huecos, que lo recuperado sea exactamente el tramo de 1 a k con los mismos `escrito_en`, las dos guardas, y que cada marca sea la hora que registró su script;
  - da dos pérdidas: la observada, `escrito_en(n) − escrito_en(k)` en el reloj de la base, y la de las marcas, `t0 − «respaldo inicio»` en el de quien ejecuta;
  - desglosa su diferencia sin resto: `marcas − observada = resolución − latencias + bordes`. La resolución es el truncamiento de las marcas al segundo; las latencias, lo que va de cada frontera a su marca; los bordes, la parada y la frontera. El desfase de los relojes no interviene, porque cada pérdida es una resta dentro de un solo reloj;
  - **la precisión se mide en cada ejecución:** el desglose y su cota, `1 s + |bordes| + latencias`, salen de las horas de esa ejecución. Las latencias dependen de lo que tarda `kubectl exec` hasta el clúster de origen, así que la terminal y un ejecutor de GitHub dan valores distintos;
  - deja en `$TRABAJO/contraste/` las filas leídas, `contraste.json` y `contraste.txt`.
- **Secretos:**
  - en el origen, la contraseña llega a los pods desde el Secret de la base, no desde la definición del pod;
  - en EKS no hay Secret de la base. `restaurar.sh` y `contrastar-sondeo.sh` crean uno temporal con `kubectl create`, que no copia la contraseña en la anotación last-applied, y lo borran al salir, también si algo falla. La contraseña pasa por la entrada estándar de los comandos, nunca por sus argumentos;
  - el volcado contiene los datos y el hash de la contraseña del superusuario. En el pod va en un volumen en memoria y en quien ejecuta, en un directorio temporal que se borra al salir: no se guarda en `$TRABAJO`.
- **Requisitos:** bash, `az` con sesión, la CLI de AWS v2 con sesión, kubectl, jq, curl y las coreutils de GNU.
- **Código de salida:** `0` si el script hace lo suyo y lo comprueba; `1` si no; `2` si una entrada no es válida o falta una herramienta, y entonces no toca nada.

**Validación de los datos.** `scripts/validar-recuperacion-datos.sh` ejecuta los scripts sin ninguna nube: los que deciden, sobre archivos preparados, y los demás contra dos PostgreSQL 18 en Docker, origen y destino. Los dobles de `az`, `aws`, `kubectl` y `curl` están en `scripts/validar-recuperacion-datos/`: el de `kubectl` convierte cada pod en un contenedor, y el de `aws` simula S3 con versiones, Parameter Store y Secrets Manager. Tarda unos 10 minutos. Se lanza desde la raíz del repositorio, primero la pasada previa y después la buena:
```bash
bash scripts/validar-recuperacion-datos.sh --permisiva mediciones/evidencias/validacion-recuperacion-datos-<épica>-previa.tsv
bash scripts/validar-recuperacion-datos.sh mediciones/evidencias/validacion-recuperacion-datos-<épica>.tsv
```
- **Requisitos:** bash, git, jq, docker con la imagen `postgres:18`, openssl, timeout, base64 y las coreutils de GNU.
- **Casos:** 64, todos en el propio script, en cuatro grupos:
  - A, la comparación con el manifiesto (casos 1 a 19);
  - B, el contraste, con los dos relojes desfasados 0,3 s: el desfase no debe aparecer en ningún resultado (20 a 41, 63 y 64);
  - C, los scripts enteros contra los dos servidores, con SSL, un usuario que no es superusuario y el destino en otra zona horaria (42 a 54 y 60 a 62);
  - D, lo que los scripts hacen con la nube, sobre los registros de los dobles (55 a 59).

  Son 47 fallos inyectados y 17 controles negativos. El 42 fuerza escrituras durante el volcado con un bloqueo de 12 s; si aun así no las hubiera, el caso no es concluyente.
- **Pasada previa:** con `--permisiva`, los mismos casos contra una copia de los scripts que lo acepta todo. Tienen que fallar todos los casos de fallo inyectado: el que pasara no probaría nada. Su registro va junto al de la pasada buena.
- **Registro:** el archivo del argumento; sin él, solo el resumen en la salida. **Si ya existe, se sobrescribe**, así que el nombre tiene que ser nuevo. La cabecera lleva:
  - el blob de cada archivo de `scripts/recuperacion/`, el del arnés y los de sus dobles;
  - el commit del repositorio y los cambios locales;
  - las herramientas, el digest de la imagen, el modo, la fecha y los recuentos.

  Después viene una línea por caso, con lo esperado, lo obtenido y el resultado. Con `CONSERVAR_TEMPORAL=1` se conservan los registros de cada caso en el directorio temporal.
- **Código de salida:** `0` si todos los casos dan lo esperado (con `--permisiva`, si fallan todos los de fallo); `1` si alguno no; `3` si ninguno falla pero alguno no es concluyente; `2` si falta algo para empezar.

## Recuperación en AWS: desastre y residuos
Dos scripts de `scripts/recuperacion/` abren y cierran una recuperación. `desastre.sh` es el paso del desastre: marca t0 y t1 y lanza el workflow. `comprobar-residuos.sh` es el criterio de «no queda nada» después de destruirla. El procedimiento completo está en `terraform/docs/runbook-recuperacion.md`.

**Desastre (`desastre.sh`).**
- **Orden:**
  1. comprobaciones previas, sin tocar nada: el sondeo iniciado y el respaldo de la ejecución; la sesión de `gh` y `recuperacion.yml` en GitHub; los Deployments `backend` y `frontend` del origen con réplicas listas y la etiqueta `TAG_IMAGENES`; y el origen respondiendo `200` por su nombre público;
  2. t0: `sondeo.sh parar`. El código de salida no basta: después se comprueba que la marca t0 está escrita, una sola de la ejecución y con la hora que registró `parar`. Si `parar` falla o la marca no está, no se sigue y la aplicación del origen queda en pie;
  3. la aplicación del origen a 0 réplicas. El clúster y la base siguen en pie, porque el contraste lee después la base de origen desde un pod del clúster;
  4. t1: una consulta por segundo a `https://<HOST_PUBLICO>/api/v1/muscle-groups/` hasta tres respuestas seguidas distintas de `200`, como mucho `ESPERA_CAIDA` segundos. La hora de la tercera es la marca «1 fin»;
  5. `gh workflow run recuperacion.yml`, con la ejecución, t1, la etiqueta y el emisor de AWS. Con `RECUPERACION=manual` no lanza nada: la recuperación sigue a mano.
- **Los dos modos:** `RECUPERACION=workflow`, por defecto, o `manual`. Los pasos 2 a 4 son las mismas líneas en los dos, así que t0 y t1 se marcan con el mismo código. El modo manual solo se salta lo de GitHub: la comprobación de `gh` y de `recuperacion.yml` en el paso 1, y el lanzamiento.
- **Consecuencia del paso 3:** la destrucción del origen se lanza siempre con `sin_refresco`. No es una opción: el destroy de la aplicación de Azure refresca su criterio de respuesta contra el nombre de prod, que con el origen a 0 réplicas falla sin motivo aparente después de agotar sus reintentos.
- **Entradas:** las del origen de `sondeo.sh`, `HOST_PUBLICO` y `EMISOR_CERTIFICADO` (el del origen, como en `respaldo.sh`); `TAG_IMAGENES` y `EMISOR_RECUPERACION` (el del certificado en AWS); `EJECUCION` y `TRABAJO`; y, opcionales, `RECUPERACION` (`workflow` o `manual`), `RAMA` (la del workflow; sin ella, la rama por defecto; con `manual` no vale) y `ESPERA_CAIDA` (120 s).
- **Registro:** `$TRABAJO/desastre.json`, con el modo, cada consulta del paso 4 (hora y código), t0, el escalado, la caída observada, t1 y, en el modo workflow, la ejecución de GitHub. También se escribe cuando algo falla después de t0.
- **Requisitos:** bash, `az` con sesión, kubectl, jq, curl y `date` de GNU; en el modo workflow, también `gh` con sesión.
- **Código de salida:** `0` si t1 queda marcado y, en el modo workflow, el workflow lanzado; `1` si algo falla después de empezar, y entonces dice qué quedó hecho y qué falta; `2` si la entrada no es válida, y entonces no toca nada.

**Validación del desastre.** `scripts/validar-desastre.sh` ejecuta una copia del script junto a un `sondeo.sh` falso, con dobles de `az`, `kubectl`, `curl` y `gh` en `scripts/validar-desastre/` que registran cada llamada con su hora. No usa ninguna nube ni Docker, y tarda unos dos minutos. Primero la pasada previa y después la buena:
```bash
bash scripts/validar-desastre.sh --permisiva mediciones/evidencias/validacion-desastre-<épica>-previa.tsv
bash scripts/validar-desastre.sh mediciones/evidencias/validacion-desastre-<épica>.tsv
```
- **Requisitos:** bash, jq, git y las coreutils de GNU.
- **Casos:** 49, todos en el propio script: 37 fallos inyectados y 12 controles negativos, en cuatro grupos:
  - A, las comprobaciones previas, que salen con 2 sin parar el sondeo ni tocar el origen. Incluyen un modo desconocido y `RAMA` con `RECUPERACION=manual`. Son los casos 1 a 22, 44 y 45, más los controles 9 y 46; el 46 es el modo manual sin `gh` en el PATH, que no lo exige;
  - B, los fallos a mitad, también una marca t0 ausente, desplazada o repetida con `parar` en 0 (23 a 27 y 41 a 43);
  - C, la caída y t1 (28 a 34 y 48):
    - el orden de t0, el escalado y las consultas;
    - la racha que se reinicia con un `200`;
    - el ritmo de una consulta por segundo;
    - el certificado verificado con `letsencrypt-prod`;
    - el kubeconfig temporal;
    - y, en el 48, la misma secuencia de respuestas en los dos modos, que da la misma forma: los mismos códigos, t1 en la misma consulta y la misma caída;
  - D, el lanzamiento y el registro (35 a 40, 47 y 49):
    - las entradas del workflow y `--ref` con `RAMA`;
    - la ejecución de GitHub, que no puede ser una anterior al lanzamiento;
    - el modo manual, con t1 marcada, ninguna llamada a `gh` y el registro sin lanzamiento;
    - el modo por defecto, que es `workflow`.
- **Criterio de los casos:**
  - **Fallo:** el caso es de fallo solo si la versión permisiva lo tumba porque una desactivación le quita la guarda que prueba. Por eso su caída es evidencia.
  - **Control:** si la pasa, es un control.
  - **Control que también cae:** cuando la desactivación rompe la premisa del caso y no la propiedad que mide. Entonces no prueba nada en ninguna dirección. Son tres, todos por la desactivación 2:
    - 29: la respuesta `000` sigue contando como caída, pero el caso necesita tres consultas y hay una;
    - 31: los intervalos siguen entre 0,9 y 1,2 s, pero el caso necesita cuatro y hay dos;
    - 48: los dos modos siguen dando la misma forma, pero ya no es la del caso 30.
- **Pasada previa:** con `--permisiva`, sobre una copia con cinco desactivaciones:
  1. `uso()` y `fallo()` no salen;
  2. basta una respuesta distinta de `200` para t1;
  3. las consultas al origen no verifican el certificado, tampoco con `letsencrypt-prod`;
  4. la ejecución de GitHub se toma sin mirar su hora;
  5. la recuperación manual lanza el workflow igual: su bloque no salta.

  Tienen que fallar todos los casos de fallo inyectado. Sin la quinta, el caso 47 pasaría la previa sin probar nada.
- **Registro:** el archivo del argumento; sin él, solo el resumen. Si ya existe, no se sobrescribe y el arnés termina con `2`. La cabecera lleva los blobs del script, del arnés y de sus dobles, el commit y los cambios locales, las herramientas, el modo, la fecha y los recuentos.
- **Código de salida:** `0` si todos los casos dan lo esperado (con `--permisiva`, si fallan todos los de fallo); `1` si alguno no; `2` si falta algo para empezar o el registro ya existe.

**Residuos (`comprobar-residuos.sh`).** Es el criterio de la sesión, «la parte 3 vacía, y cualquier fila de la parte 2 confirmada como inexistente en la API de su propia nube», limitado a AWS: lo de Azure es de la destrucción del origen. El código del inventario no basta: la API de etiquetado conserva durante horas entradas de recursos ya borrados y de llamadas `CreateSubnet` rechazadas (`mediciones/evidencias/hallazgo-subredes-rechazadas.tsv`), y sin sesión de Azure, como en el workflow, el inventario termina con `3` aunque AWS esté limpio.
- **Orden:**
  1. ejecuta `scripts/inventario-recursos.sh`, congelado, con `SALIDA`. Su código no decide nada;
  2. guardas sobre lo que devolvió: el TSV con su cabecera, ningún aviso de la consulta de AWS de la parte 1 y alguna fila de AWS, aunque sea de la capa base, que siempre tiene recursos de AWS etiquetados. Sin filas de AWS, sea cual sea la causa, no se puede confirmar nada;
  3. la parte 3: cada línea de AWS es un servicio activo, y cada aviso de AWS, una consulta que no se pudo hacer. Sin la parte 3 no se puede confirmar nada;
  4. la parte 2: cada fila de AWS fuera de la capa base, de cualquier ejecución, se consulta en su API: subredes, NAT, reglas de grupo de seguridad y parámetros de Parameter Store. Solo un error `NotFound` cuenta como inexistente, y un NAT en `deleted` también. Otro tipo sale como `OTRO TIPO`;
  5. DB_HOST, directamente en Parameter Store.
- **Entradas:** `SALIDA` (prefijo de los tres archivos, que no pueden existir), `PREFIJO_PARAMETROS` y `AWS_REGION` (`us-east-1` si falta).
- **Registro:** `<SALIDA>.tsv` es el inventario; `<SALIDA>.txt`, su salida, sus avisos, su código y cada comprobación, con el resultado en la última línea; y `<SALIDA>-residuos.tsv`, una línea por comprobación, con origen, tipo, nombre, resultado y detalle.
- **Una sola pasada:** los reintentos, mientras algo se está borrando, los pone quien lo llama.
- **Requisitos:** bash, la CLI de AWS v2 con sesión, `az` (el inventario lo exige, aunque sea sin sesión) y jq.
- **Código de salida:** `0` si se cumple el criterio; `1` si queda algo, aunque haya además cosas sin confirmar; `3` si no queda nada confirmado pero algo no se pudo comprobar; `2` si la entrada no es válida, y entonces no se consulta nada.

**Validación de los residuos.** `scripts/validar-comprobar-residuos.sh` ejecuta el script contra el `scripts/inventario-recursos.sh` de verdad, sin cambios, con dobles de `aws` y `az` en `scripts/validar-comprobar-residuos/`: el inventario y las comprobaciones consultan los mismos dobles. El de `aws` imita los errores de la CLI v2 («An error occurred (<código>) when calling the <operación> operation»), contrastados con los errores reales de los cuatro tipos. No usa ninguna nube ni Docker, y tarda menos de un minuto:
```bash
bash scripts/validar-comprobar-residuos.sh --permisiva mediciones/evidencias/validacion-comprobar-residuos-<épica>-previa.tsv
bash scripts/validar-comprobar-residuos.sh mediciones/evidencias/validacion-comprobar-residuos-<épica>.tsv
```
- **Requisitos:** bash, jq, git y las coreutils de GNU.
- **Casos:** 31, todos en el propio script: 26 fallos inyectados y 5 controles negativos, en cinco grupos:
  - A, la entrada, que sale con 2 sin consultar ni escribir nada (casos 1 a 5);
  - B, el criterio cumplido: las seis filas reales del 29-12-2026, Azure sin sesión, Azure con prod en pie y filas de otras ejecuciones (6 a 11);
  - C, lo que queda: filas que existen, DB_HOST vivo y servicios de la parte 3 (12 a 21);
  - D, lo que no se pudo comprobar: la consulta de AWS de la parte 1, una de la parte 3, un tipo sin comprobación, otros errores de la API, la parte 3 ausente y un inventario sin ninguna fila de AWS (22 a 28 y 31);
  - E, el registro (29 y 30).

  Solo dos casos cambian el inventario: el 28 usa una copia con la cabecera de la parte 3 renombrada, y el 31, uno falso con solo filas de Azure y un código que el de verdad no usa.
- **Criterio de los casos:**
  - **Fallo:** el caso es de fallo solo si la versión permisiva lo tumba porque una desactivación le quita la guarda que prueba. Por eso su caída es evidencia. El 6, el 7 y el 10, del grupo B, son de fallo: además de salir con 0, comprueban DB_HOST directamente, y la copia no lo hace.
  - **Control:** si la pasa, es un control.
  - **Control que también cae:** cuando la desactivación rompe la premisa del caso y no la propiedad que mide. Entonces no prueba nada en ninguna dirección. Es uno:
    - 29: el registro sigue teniendo cinco campos por línea, pero sus cuatro líneas exactas salen de las comprobaciones de las filas, de la parte 3 y de DB_HOST, que la copia cambia o no hace. Cae con cualquiera de esas tres desactivaciones, y con ninguna por el formato.
- **Pasada previa:** con `--permisiva`, sobre una copia en la que `uso()` no sale, toda fila sale como «no existe», no se lee la parte 3, no se miran ni el aviso de AWS de la parte 1 ni la falta de filas de AWS, y no se comprueba DB_HOST directamente. Las dos guardas de la parte 1 se desactivan juntas: con solo una, el caso 22 seguiría pasando por la otra. Tienen que fallar todos los casos de fallo inyectado. De los controles cae solo el 29, por su premisa.
- **Registro:** como el del desastre, con el blob del inventario además. Si ya existe, no se sobrescribe.
- **Código de salida:** `0` si todos los casos dan lo esperado (con `--permisiva`, si fallan todos los de fallo); `1` si alguno no; `2` si falta algo para empezar o el registro ya existe.

## Recuperación en AWS: validación de los barridos
`terraform/recuperacion/aws/infraestructura/barrido.sh` hace los dos barridos de la destrucción (apartado «Recuperación en AWS: infraestructura»). `scripts/validar-barrido.sh` ejecuta una copia del script con un doble de `aws`, en `scripts/validar-barrido/`, que responde con los archivos de cada caso y registra cada llamada con su hora.
- **El doble:** imita los errores de la CLI 2.44.9, contrastados con la real, y los mensajes de CloudTrail de la destrucción de la sesión `30-12-2026-c`.
- **La ejecución:** con tres vueltas y sin espera. No usa ninguna nube ni Docker, y tarda unos segundos:
  ```bash
  bash scripts/validar-barrido.sh --permisiva mediciones/evidencias/validacion-barrido-<épica>-previa.tsv
  bash scripts/validar-barrido.sh mediciones/evidencias/validacion-barrido-<épica>.tsv
  ```
- **Requisitos:** bash, jq, git y las coreutils de GNU.
- **Casos:** 18, todos en el propio script: 9 de fallo y 9 controles, en tres grupos:
  - A, la entrada: un modo desconocido y una variable vacía, que salen con 2 sin llamar a `aws` (casos 14 y 18);
  - B, las interfaces del CNI (1 a 7, 15 y 16):
    - ninguna, una, o varias de dos nodos a la vez;
    - un borrado que falla una vez;
    - una `in-use` que desaparece y otra que no;
    - la consulta que falla y el filtro de la consulta;
    - una `available` de la VPC sin las etiquetas del CNI, que la consulta devuelve de más;
  - C, el grupo de seguridad del clúster (8 a 13 y 17):
    - ninguno o uno;
    - `DependencyViolation` pasajera o permanente. En la permanente, con lo que lo retiene: los identificadores de la destrucción de la sesión `30-12-2026-c`;
    - `NotFound` porque EKS lo borró a la vez, y el filtro de la consulta;
    - el grupo de la base de datos, en la misma VPC y con las etiquetas del proyecto, devuelto de más.
- **Criterio de los casos:**
  - **Fallo:** el caso es de fallo solo si la versión permisiva lo tumba porque una desactivación le quita la guarda que prueba. Por eso su caída es evidencia.
  - **Control:** si la pasa, es un control, aunque compruebe el trabajo normal del barrido, como borrar una interfaz huérfana.
  - **Control que también cae:** cuando la desactivación rompe la premisa del caso y no la propiedad que mide. Aquí no cae ninguno.
  - **El caso 15:** es de fallo. La copia borra también la interfaz `in-use`, que es justo lo que el caso comprueba que no se borra.
- **Pasada previa:** con `--permisiva`, sobre una copia en la que:
  - `uso()` no sale;
  - todo lo que devuelve la consulta lleva las marcas;
  - toda interfaz se puede borrar, esté como esté;
  - una consulta fallida no para nada;
  - que quede algo al final no es un fallo.

  Tienen que fallar los 9 casos de fallo, y ningún control cae.
- **Registro:** como el del desastre. No se sobrescribe si ya existe al empezar, ni si aparece mientras corren los casos.
- **Código de salida:** `0` si todos los casos dan lo esperado (con `--permisiva`, si fallan todos los de fallo); `1` si alguno no; `2` si falta algo para empezar o el registro ya existe.
