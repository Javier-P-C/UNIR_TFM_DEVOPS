# Runbook: capa de entorno (Azure)

Este procedimiento crea y destruye con Terraform un entorno en Azure, con sus dos configuraciones. Es el mismo para todos los entornos: cada uno es un directorio (`dev/`, `prod/`) con el mismo código, y lo único que cambia entre ellos es `terraform.tfvars` (sus valores) y `backend.tf` (la clave de su estado). Los comandos no cambian: el entorno se elige una vez con `ENTORNO` en el paso 0 y cada configuración se ejecuta desde su directorio `$ENTORNO/`.

| Configuración | Directorio | Pasos | Qué deja |
|---|---|---|---|
| Infraestructura | `terraform/entorno/azure/infraestructura/$ENTORNO/` | 0 a 5; destrucción en el 11 | Red, clúster AKS, PostgreSQL Flexible Server con la base de la aplicación preparada, e identidad del backend. Un clúster vacío y una base lista, sin nada desplegado |
| Aplicación | `terraform/entorno/azure/aplicacion/$ENTORNO/` | 6 a 9; destrucción en el 10 | Controladores del clúster, datos, aplicación, registro DNS y certificado. La aplicación responde al terminar el apply |

Se crea primero la infraestructura y se destruye primero la aplicación. **Un entorno cada vez**: la cuota de la región es de 10 vCPU, y dos entornos de dos nodos de 2 vCPU dejan sin margen las actualizaciones de nodos.

Lo que se comporta distinto entre entornos lo deciden variables declaradas en `terraform.tfvars`, no el nombre del entorno. La principal es `datos`:
- `respaldo`: restaura el respaldo de S3 y compara la API con los conteos guardados junto a él;
- `catalogo`: carga `db/seed_data.sql` en la base vacía y compara la API con `db/conteos.json`.

La descripción del código (módulos, excepción del proveedor de Kubernetes, controles de seguridad, notas de seguridad) está en `terraform/README.md`, secciones «Capa de entorno: infraestructura» y «Capa de entorno: aplicación». Estados finales:
- infraestructura: el mismo que dejan los pasos 2 a 5 de `k8s/docs/runbook-linea-base-produccion.md`, más el NSG de la subred de la base;
- aplicación: el de los pasos 6 a 13 de ese runbook, con las diferencias de la sección «Diferencias con el runbook de la línea base» del README.

`k8s/docs/runbook-linea-base-produccion.md` es un documento histórico, válido en su commit (etiqueta `linea-base-manual`): este runbook cita sus pasos para comparar, no para ejecutarlos en HEAD.

## Medición
Se mide con el método de la sección «Medición» del runbook de la línea base, para que los tiempos sean comparables con los suyos.
- **Marcas:** cada paso medido empieza con `marca "<paso> inicio"` y termina con `marca "<paso> fin"`. La marca de inicio va antes de la descripción del paso, porque leerlo es parte del trabajo. La función `marca` se define en el paso 0.1 y escribe la hora UTC en `$TRABAJO/marcas.tsv`.
- **Creación:** de «0 inicio» a «8 fin».
  - Incluye el paso 0. La comprobación de paridad entre entornos no existía en la línea base, pero este procedimiento la exige, así que cuenta.
  - Incluye la verificación de la infraestructura (paso 5), igual que la línea base contaba las verificaciones dentro de sus pasos.
  - Termina cuando el apply del paso 8 acaba bien. En ese momento el criterio de respuesta se ha cumplido: es el «13 fin» de la línea base. La verificación del paso 9 queda fuera, como las comprobaciones posteriores del paso 13.5 de la línea base.
- **Destrucción:** la suma de «10 inicio» a «10 fin» y de «11 inicio» a «11 fin».
  - En el paso 16 de la línea base, el tramo terminaba al acabar el borrado del grupo de recursos. La limpieza local y la verificación, inventario incluido, quedaban fuera.
  - Aquí queda fuera lo mismo: la limpieza y la verificación de los pasos 10 y 11.
  - Las del paso 10 se hacen entre las dos destrucciones porque necesitan el clúster en pie. Por eso el tramo se mide en dos partes.
- **Salida de Terraform:** cada apply y cada destroy guarda su salida completa en `$TRABAJO` con `tee -a`.
  - Las líneas `Creation complete after` y `Destruction complete after` dan la duración de cada recurso, y las `Still creating... [... elapsed]` muestran la espera.
  - Con ellas se separa la espera del proveedor (por ejemplo, el clúster y el servidor PostgreSQL) del resto del procedimiento.
  - `-no-color` deja el archivo sin códigos de color, y `-a` añade al final, así que un apply repetido tras un fallo no borra la salida del anterior.
- **Criterio de respuesta:** es la fuente de datos `data.http.criterio`. Como depende del Certificate, que se crea en el mismo apply, se lee durante el apply y deja en la salida `Reading...`, `Still reading...` y `Read complete after`. La duración incluye los reintentos, así que mide cuánto tarda el nombre en resolver y responder desde quien ejecuta.
- **Confirmación de los destroy:** siempre con `-auto-approve`, en todas las ejecuciones, para que el tiempo de teclear la confirmación no varíe entre repeticiones. Es el mismo trato que en el paso 16 de la línea base, donde los borrados llevaban `--yes`. Cada destroy va precedido de un `cd` al directorio y de `grep -q` sobre la clave de `backend.tf`: si el directorio no es el de la configuración y el entorno esperados, el destroy no se ejecuta.
- **Errores y repeticiones:** se aplican las definiciones de la línea base («Error» y «Repetición que no llega al criterio»). El tiempo de un apply fallido y de su repetición queda dentro del tramo.

## 0. Requisitos, registro y paridad
- Capa base de Azure aplicada, con el entorno en `host_por_entorno` (`terraform/docs/runbook-arranque-capa-base.md`, paso 6). La capa base crea así su Key Vault y sus claves en App Configuration con la etiqueta del entorno.
- Terminal bash de WSL con `az`, `terraform` 1.17, `kubectl` y `jq` instalados dentro de Ubuntu, y `az login` hecho sobre la suscripción del proyecto. Los problemas conocidos de WSL están en el paso 0 de `k8s/docs/runbook-linea-base-produccion.md`.
- Permisos de quien aplica:
  - crear recursos en la suscripción (Contributor);
  - crear y borrar asignaciones de `AcrPull`, `Network Contributor`, `Key Vault Secrets User` y `App Configuration Data Reader` (RBAC Administrator). La identidad de GitHub lo tiene restringido a esos roles por una condición en `terraform/base/azure/main.tf`;
  - leer el estado de la capa base (`Storage Blob Data Contributor` en la cuenta del estado);
  - leer `DB-PASSWORD` del Key Vault del entorno, y leer y escribir claves en App Configuration. La capa base da estos permisos a quien la aplica y a la identidad de GitHub.

Los requisitos anteriores y el punto 1 quedan fuera de la medición, como el paso 0 de la línea base.

1. Elegir el entorno y preparar el registro de la ejecución. Todo el procedimiento se hace en una sola terminal: las variables y la función `marca` no pasan a otras.
   ```bash
   export ENTORNO=prod                       # o dev: el nombre del directorio del entorno
   export EJECUCION=DD-MM-AAAA-a             # id de la ejecución, uno por ciclo; por ejemplo 28-11-2026-a
   export TRABAJO=~/mediciones/$EJECUCION    # archivos de la ejecución, fuera del repositorio
   mkdir -p $TRABAJO
   set -o pipefail                           # terraform ... | tee devuelve el código de terraform, no el de tee
   marca() { printf '%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$EJECUCION" "$ENTORNO" "$*" | tee -a $TRABAJO/marcas.tsv; }
   ```
   Verificación: `marca prueba` imprime una línea con la hora UTC y la añade a `$TRABAJO/marcas.tsv`. Anotar en la hoja de registro `git rev-parse --short HEAD`.

```bash
marca "0 inicio"
```
2. Raíz del repositorio:
   ```bash
   export RAIZ=$(git rev-parse --show-toplevel)
   ```
3. Paridad entre entornos: desde la raíz del repositorio, `bash scripts/comprobar-entornos.sh` termina con código `0`. Si falla, no seguir: el entorno no cumple `terraform/entorno/especificacion.json` y el resultado no sería comparable entre entornos. El código de salida dice qué falla:
   - `1` a `6`, el código: los directorios de entorno difieren en algo más que sus valores declarados;
   - `9`, las variables: una variable sin clasificar en la especificación, un invariante distinto entre entornos o un parámetro fuera de su margen;
   - `10`, los módulos; `11`, los controles de seguridad del código;
   - `12` y `13`, los registros del último ciclo correcto de cada entorno: sus recursos de Terraform o su inventario no son los de la especificación;
   - `7`, falta una herramienta, y `8`, la especificación falta o no es válida.

   Las líneas `AVISO` no impiden seguir. Dicen que un registro es de una etiqueta de serie anterior al código actual o que no se pudo comparar.

```bash
marca "0 fin"
```

## 1. Infraestructura: variables y backend
```bash
marca "1 inicio"
cd $RAIZ/terraform/entorno/azure/infraestructura/$ENTORNO
```
1. Si no existe `backend.hcl`, copiarlo del ejemplo y rellenar `storage_account_name` con la cuenta del estado (la misma que en `terraform/base/azure/backend.hcl`). Es igual en todos los entornos: la clave del estado está en `backend.tf`.
   ```bash
   cp backend.hcl.example backend.hcl
   ```
2. Definir los valores de la sesión y de la cuenta. Los del entorno están en `terraform.tfvars`, que Terraform carga solo:
   ```bash
   export TF_VAR_suscripcion_id=$(terraform -chdir=../../../../base/azure output -raw suscripcion_id)
   export TF_VAR_cuenta_estado=$(sed -n 's/^storage_account_name *= *"\([^"]*\)".*/\1/p' backend.hcl)
   export TF_VAR_ejecucion=$EJECUCION                 # etiqueta ejecucion de los recursos: el id del paso 0.1
   ```
3. Verificación:
   - `env | grep TF_VAR_` muestra los tres valores, sin vacíos;
   - `grep -E '^entorno|key' terraform.tfvars backend.tf` muestra `entorno = "<ENTORNO>"` y la clave `entorno-<ENTORNO>-infraestructura.tfstate`.

```bash
marca "1 fin"
```

## 2. Infraestructura: inicializar
```bash
marca "2 inicio"
```
1. Inicializar con el estado remoto del entorno:
   ```bash
   terraform init -reconfigure -backend-config=backend.hcl
   ```
   `-reconfigure` toma la configuración del backend de `backend.tf` y `backend.hcl` sin intentar migrar un estado anterior; hace falta en un directorio que se inicializó con otra configuración del backend.
2. Verificación:
   - termina con `Terraform has been successfully initialized!`;
   - `git diff --exit-code .terraform.lock.hcl` termina con código `0`: `init` usó las versiones del lock y no lo cambió. Si lo cambió, no seguir: los entornos dejarían de usar los mismos proveedores (comprobación 2 de `scripts/comprobar-entornos.sh`).

```bash
marca "2 fin"
```

## 3. Infraestructura: plan
```bash
marca "3 inicio"
```
1. Generar el plan:
   ```bash
   terraform plan -out=plan.tfplan
   ```
2. Verificación: `Plan: 21 to add, 0 to change, 0 to destroy`. Son:
   - red: grupo de recursos, VNet, dos subredes, NSG y su asociación;
   - clúster: AKS y dos asignaciones de rol (`AcrPull` sobre el ACR, `Network Contributor` sobre la subred);
   - base de datos: sufijo del nombre, contraseña del administrador, zona DNS privada, enlace a la VNet, servidor PostgreSQL y clave `DB_HOST`;
   - identidad: identidad del backend, credencial federada y dos asignaciones de rol (Key Vault y App Configuration);
   - preparación de la base: Secret y Job de Kubernetes.

   Los nombres llevan el entorno (`rg-tfm-unir-<ENTORNO>`, `aks-tfm-unir-<ENTORNO>`…). Ningún recurso de la capa base aparece como modificado o destruido.

```bash
marca "3 fin"
```

## 4. Infraestructura: aplicar
```bash
marca "4 inicio"
```
1. Aplicar el plan, guardando la salida completa:
   ```bash
   terraform apply -no-color plan.tfplan 2>&1 | tee -a $TRABAJO/$ENTORNO-infraestructura-apply.log
   ```
   El clúster y el servidor PostgreSQL se crean en paralelo. El Job de preparación de la base empieza cuando existen los dos, y el apply espera a que termine. Al terminar, `grep 'complete after' $TRABAJO/$ENTORNO-infraestructura-apply.log` lista lo que tardó cada recurso.
2. Si falla:
   - **Job que no termina** (`timeout while waiting for resource to be complete`): ver sus registros con el paso 5.3 y revisar:
     - `could not translate host name`: el enlace de la zona DNS privada no está activo;
     - `timeout` o `connection refused` en el 5432: la regla del NSG no admite el origen del pod;
     - `password authentication failed`: la contraseña de `pgadmin` no llegó al servidor.
     Corregida la causa, borrar el Job a mano (`kubectl delete job arranque-base-datos -n default`) y repetir `terraform apply`.
   - **403 al crear una asignación de rol**: el rol no está en la condición de la capa base. Añadirlo allí y aplicar la capa base antes de repetir.
   - **Tamaño o SKU no disponible** (`SkuNotAvailable`, tamaño de nodo rechazado): la suscripción no puede usarlo en la región. Igual que en el runbook de la línea base, elegir otro y anotarlo. Los entornos usan los mismos tamaños, así que se cambia en el `terraform.tfvars` de todos; es un cambio de artefacto.

```bash
marca "4 fin"
```

## 5. Infraestructura: verificación
```bash
marca "5 inicio"
```
1. Plan limpio:
   ```bash
   terraform plan -detailed-exitcode
   ```
   Termina con código `0` (sin cambios).
2. Variables para las verificaciones. Los valores esperados se leen de `terraform.tfvars`, no se escriben aquí:
   ```bash
   export RG=$(terraform output -raw grupo_recursos)
   export AKS=$(terraform output -raw cluster_nombre)
   export PG_HOST=$(terraform output -raw postgresql_fqdn)
   export PG=${PG_HOST%%.*}
   export IDENTIDAD=id-tfm-unir-$ENTORNO-backend
   export ETIQUETA=$(sed -n 's/^etiqueta_entorno *= *"\([^"]*\)".*/\1/p' terraform.tfvars)
   export SUBRED_AKS=$(sed -n 's/^subred_cluster.*prefijo *= *"\([^"]*\)".*/\1/p' terraform.tfvars)
   export ZONA_PG=$(sed -n 's/^zona_dns_postgresql *= *"\([^"]*\)".*/\1/p' terraform.tfvars)
   export APPCS_NOMBRE=$(terraform -chdir=../../../../base/azure output -json app_configuration | jq -r .nombre)
   az aks get-credentials -g $RG -n $AKS --overwrite-existing
   ```
3. Base de datos preparada: `kubectl logs job/arranque-base-datos -n default` muestra `CREATE ROLE`, `GRANT ROLE`, `CREATE DATABASE` y `GRANT`.
4. `DB_HOST`: `az appconfig kv show -n $APPCS_NOMBRE --key DB_HOST --label $ENTORNO --auth-mode login --query value -o tsv` devuelve `$PG_HOST`.
5. Nodos: `kubectl get nodes -o wide` muestra 2 nodos `Ready` con IP de `$SUBRED_AKS`.
6. Controles de seguridad:
   - Base de datos sin acceso público: `az postgres flexible-server show -g $RG -n $PG --query network.publicNetworkAccess -o tsv` devuelve `Disabled`.
   - Solo el 5432 desde la subred del clúster: `az network nsg rule list -g $RG --nsg-name nsg-snet-postgres -o table` muestra la regla que permite TCP 5432 desde `$SUBRED_AKS` y la que deniega el resto del tráfico de la VNet.
   - Zona DNS privada: `az network private-dns link vnet list -g $RG -z $ZONA_PG -o table` muestra el enlace a la VNet.
   - Workload Identity sin credenciales estáticas: `az identity federated-credential list -g $RG --identity-name $IDENTIDAD --query "[].subject" -o tsv` devuelve `system:serviceaccount:gymscreen:backend`.
   - OIDC issuer habilitado: `az aks show -g $RG -n $AKS --query "[oidcIssuerProfile.enabled, securityProfile.workloadIdentity.enabled]" -o tsv` devuelve `true` dos veces.
   - Clúster sin claves SSH: `az aks show -g $RG -n $AKS --query linuxProfile` no devuelve nada.
7. Inventario: `SALIDA=$TRABAJO/inventario-5 $RAIZ/scripts/inventario-recursos.sh`. `SALIDA` deja el detalle con la ejecución. Sin ella, el script lo escribe en el directorio actual, que es el del entorno, y la comprobación 1 de `scripts/comprobar-entornos.sh` lo ve como una diferencia entre entornos.
   - La parte 1 cuenta 13 recursos con entorno `$ETIQUETA`, y la parte 2 los lista, todos con la `ejecucion` de la sesión:
     - 7 de esta configuración: el grupo de recursos, la VNet, el NSG de la subred de la base, el clúster, la zona DNS privada, el servidor PostgreSQL y la identidad del backend;
     - 5 que crea AKS con las etiquetas del clúster: el grupo de nodos `MC_...` y, dentro, la identidad del kubelet (`aks-...-agentpool`), el balanceador `kubernetes`, su IP pública de salida y el NSG `aks-agentpool-...`;
     - 1 que crea AKS con las etiquetas del grupo de nodos: el conjunto de escalado `aks-nodepool1-...-vmss`.

     Las subredes, el enlace DNS, la credencial federada y las asignaciones de rol no aparecen porque no son recursos etiquetables o no llevan etiquetas.
   - La parte 3 lista los servicios de costo: el clúster, el servidor PostgreSQL, el balanceador, la IP pública, la VNet y el conjunto de escalado de los nodos (`aks-nodepool1-...-vmss`).
   - Con el entorno en pie, el script termina con código `1`. Es lo esperado.

```bash
marca "5 fin"
```

## 6. Aplicación: requisitos y variables
```bash
marca "6 inicio"
```
Requisitos, además de los del paso 0:
- Infraestructura del mismo entorno aplicada y verificada (pasos 4 y 5), con todas las salidas que lee esta configuración. La configuración de aplicación lee el estado `entorno-<entorno>-infraestructura.tfstate`, con el `entorno` de su `terraform.tfvars`. Si a la infraestructura le falta una salida porque se aplicó con una versión anterior del código (por ejemplo, `secreto_base_datos`), el plan de aplicación falla con `Unsupported attribute`. Se corrige repitiendo los pasos 3 y 4 de la infraestructura: el plan solo muestra `Changes to Outputs` y ningún recurso.
- Imágenes del backend y del frontend en el ACR, con la etiqueta del commit (requisito P3 de `k8s/docs/runbook-linea-base-produccion.md`). Las mismas imágenes sirven a todos los entornos.
- Si el entorno tiene `datos = "respaldo"`: el respaldo y los conteos de referencia en S3, con sus `VersionId` (paso 14 del runbook de la línea base). Terraform solo lee el contenido de un objeto de S3 si es de texto, así que `aws s3api head-object --bucket <bucket-de-respaldos> --key <conteos_clave> --version-id <version> --query ContentType --output text` tiene que devolver `application/json`. Con `datos = "catalogo"` no hace falta nada: la referencia es `db/conteos.json`.
- En la terminal de WSL:
  - AWS CLI v2 con sesión en la cuenta del proyecto: `aws sts get-caller-identity` la muestra. El proveedor de AWS de Terraform usa la misma sesión.
  - `kubectl`, `jq` y `bash`. Terraform los ejecuta en el equipo de quien aplica para renderizar el overlay (`kubectl kustomize`), restaurar el respaldo y, al destruir, esperar al balanceador.
  - La sesión de `az` del paso 0, también para destruir. La restauración y la espera del balanceador obtienen su kubeconfig con `az aks get-credentials`. Sin sesión de `az`, por ejemplo si `azurerm` se autentica con variables `ARM_*`, el plan funciona pero esos dos pasos fallan.
- Salida a internet por el 443 hacia el nombre de host: el criterio de respuesta se comprueba desde quien ejecuta.
- No consultar el nombre de host antes del apply (paso 0.5 del runbook de la línea base). Una respuesta negativa en caché retrasa el criterio de respuesta.
- Permisos de quien aplica:
  - en Azure, los de la infraestructura para leer los estados y App Configuration. Además, obtener las credenciales de usuario del clúster (`az aks get-credentials`, incluido en Contributor), igual que en el paso 5.2;
  - en AWS, leer el estado de la capa base de AWS, leer los objetos del bucket de respaldos y cambiar registros de la zona de Route 53.

```bash
cd $RAIZ/terraform/entorno/azure/aplicacion/$ENTORNO
```
1. Si no existe `backend.hcl`, copiarlo del ejemplo y rellenar `storage_account_name` con la misma cuenta del paso 1:
   ```bash
   cp backend.hcl.example backend.hcl
   ```
2. Definir los valores de la sesión y de la cuenta. Los del entorno están en `terraform.tfvars`:
   ```bash
   export TF_VAR_suscripcion_id=$(terraform -chdir=../../../../base/azure output -raw suscripcion_id)
   # Solo el valor entre comillas: base/aws/backend.hcl puede tener finales de línea CRLF
   export TF_VAR_cuenta_estado=$(sed -n 's/^storage_account_name *= *"\([^"]*\)".*/\1/p' backend.hcl)
   export TF_VAR_bucket_estado_aws=$(sed -n 's/^bucket *= *"\([^"]*\)".*/\1/p' ../../../../base/aws/backend.hcl)
   export TF_VAR_tag_imagenes=<etiqueta-de-las-imagenes>
   export TF_VAR_emisor_certificado=letsencrypt-staging       # letsencrypt-prod: certificado de confianza
   # Solo con datos = "respaldo"
   export DATOS=$(sed -n 's/^datos *= *"\([^"]*\)".*/\1/p' terraform.tfvars)
   if [ "$DATOS" = respaldo ]; then
     export TF_VAR_respaldo_version=<version-id-del-paso-14>
     export TF_VAR_conteos_version=<version-id-del-paso-14>
   fi
   ```
   - `<etiqueta-de-las-imagenes>` es la etiqueta con la que se subieron las imágenes al ACR. Es el commit corto (`git rev-parse --short HEAD`) del que se construyeron, según el requisito previo «P3. Imágenes» del runbook de la línea base. Sustituye el marcador `<sha-del-commit>` del overlay.
   - La etiqueta tiene que existir en el ACR: `az acr repository show-tags -n $(terraform -chdir=../../../../base/azure output -raw acr_nombre) --repository gymscreen-backend -o tsv` la lista, y lo mismo con `gymscreen-frontend`. Si no existe, los pods quedan en `ImagePullBackOff` y el apply se detiene en el Job `migrate`.
   - `<version-id-del-paso-14>`: los `VersionId` que anota el paso 14 del runbook de la línea base, en la hoja de registro.
   - Emisor: `letsencrypt-staging` para depurar; `letsencrypt-prod` cuando se necesita un certificado de confianza, como en las repeticiones medidas. El límite de 5 certificados duplicados por semana cuenta por nombre de host, así que cada entorno tiene el suyo («Límite de Let's Encrypt» en el runbook de la línea base).
3. Verificación:
   - `env | grep TF_VAR_` muestra cinco valores, o siete con `datos = "respaldo"`, sin vacíos;
   - `env | grep TF_VAR_ | grep -c $'\r'` devuelve `0`, es decir, ningún valor termina en retorno de carro (ver el paso 0.3 del runbook de la línea base);
   - `grep -E '^entorno|key' terraform.tfvars backend.tf` muestra `entorno = "<ENTORNO>"` y la clave `entorno-<ENTORNO>-aplicacion.tfstate`.

```bash
marca "6 fin"
```

## 7. Aplicación: inicializar y plan
```bash
marca "7 inicio"
```
1. Inicializar con el estado remoto de la aplicación del entorno:
   ```bash
   terraform init -reconfigure -backend-config=backend.hcl
   ```
   Verificación: termina con `Terraform has been successfully initialized!`, y `git diff --exit-code .terraform.lock.hcl` termina con código `0` (paso 2.2).
2. Generar el plan:
   ```bash
   terraform plan -out=plan.tfplan
   ```
3. Verificación: `Plan: 21 to add` con `datos = "respaldo"` y `Plan: 22 to add` con `datos = "catalogo"`, siempre con `0 to change, 0 to destroy`. Son:
   - controladores (6): Envoy Gateway y cert-manager (`helm_release`), la GatewayClass, los dos ClusterIssuer y la espera del balanceador (`terraform_data`);
   - aplicación (13 o 14):
     - un `kubectl_manifest` por documento del overlay renderizado (11): Namespace, ServiceAccount, ConfigMap, dos Service, Gateway, dos HTTPRoute, Job `migrate` y dos Deployments;
     - la marca de los controladores (`terraform_data`);
     - los datos: con `respaldo`, la restauración del respaldo (`terraform_data`); con `catalogo`, el ConfigMap y el Job `carga-catalogo`;
   - publicación (2): el registro A y el Certificate.

   La comprobación del criterio aparece como lectura pendiente para el apply. Ningún recurso de la capa base ni de la infraestructura aparece.
4. Si falla:
   - **`Marcadores sin valor en k8s/overlays/entorno`**: el overlay tiene un marcador que la composición no rellena; el mensaje lista el archivo y la línea. Añadirlo al mapa `marcadores` de `main.tf` es un cambio de artefacto, y se hace en todos los entornos (`scripts/comprobar-entornos.sh` lo comprueba).
   - **Error al leer un estado remoto**: la configuración de origen no está aplicada, o falta `TF_VAR_cuenta_estado` o `TF_VAR_bucket_estado_aws`.

```bash
marca "7 fin"
```

## 8. Aplicación: aplicar
```bash
marca "8 inicio"
```
1. Aplicar el plan, guardando la salida completa:
   ```bash
   terraform apply -no-color plan.tfplan 2>&1 | tee -a $TRABAJO/$ENTORNO-aplicacion-apply.log
   ```
   Al terminar, `grep 'complete after' $TRABAJO/$ENTORNO-aplicacion-apply.log` lista lo que tardó cada recurso. El orden es el de los pasos 6 a 13 del runbook de la línea base:
   1. Envoy Gateway y la GatewayClass; después cert-manager y los emisores.
   2. El overlay salvo el Job y los Deployments. El Gateway espera a tener IP.
   3. Los datos, según `datos`:
      - `respaldo`: la restauración, desde el pod `restauracion-respaldo` del namespace `default` y antes del Job `migrate`. La salida del apply muestra `RESTAURADO: ...` o, si la base ya tiene el esquema de Django, `GUARDA: ... No se restaura.`;
      - `catalogo`: el Job `carga-catalogo` del namespace `default`, después del Job `migrate`, que crea las tablas.
   4. El Job `migrate`, hasta `Complete`, y después los Deployments.
   5. El registro A, hasta que Route 53 confirma el cambio, y el Certificate, hasta `Ready` (15 minutos como máximo).
   6. `GET https://<host>/api/v1/muscle-groups/` con reintentos. El apply falla si no devuelve `200` o si los `exercise_count` no coinciden con la referencia: los conteos del respaldo en S3, o `db/conteos.json` con el catálogo.
2. Si falla:
   - **Emisores** (error del webhook de cert-manager): el proveedor ya reintenta cinco veces. Si persiste, repetir el apply como en el caso siguiente.
   - **`watch error: too old resource version`** en un emisor o en otro `kubectl_manifest` con espera: el objeto se creó, pero cert-manager cambió su estado entre la lectura del proveedor y el comienzo de su espera, y el proveedor no reintenta la espera. Pasó en un emisor con cert-manager recién instalado. El plan guardado ya no sirve porque parte del apply se hizo, así que se genera otro:
     ```bash
     terraform plan -no-color -out=plan.tfplan 2>&1 | tee -a $TRABAJO/$ENTORNO-aplicacion-apply.log
     terraform apply -no-color plan.tfplan 2>&1 | tee -a $TRABAJO/$ENTORNO-aplicacion-apply.log
     ```
     El plan solo añade lo que falta (`0 to change, 0 to destroy`), o recrea el objeto que falló si quedó marcado como `tainted`. Nada de lo ya creado aparece como cambiado o destruido.
   - **Restauración**: `pg_restore` trabaja en una sola transacción, así que un fallo deja la base sin cambios. Corregida la causa, repetir el apply. La guarda impide restaurar sobre una base que ya tiene datos: para repetir una restauración completa, la base tiene que volver a estar vacía, es decir, hay que recrear la infraestructura.
   - **Carga del catálogo**: `kubectl logs job/carga-catalogo -n default` muestra el error de `psql`. El script se ejecuta en una sola transacción, así que un fallo no deja el catálogo a medias.
   - **Job `migrate` que no termina**: las causas de «Si el Job no termina» del runbook de la línea base. Corregida la causa, repetir el apply. Si el plan no vuelve a crear el Job, forzarlo con `terraform apply -replace='module.aplicacion.kubectl_manifest.job["Job/migrate"]'`.
   - **Certificado que no pasa a `Ready`**: el diagnóstico del paso 12.4 del runbook de la línea base.
   - **Criterio** (`no devolvió 200` o `no coinciden`):
     - comprobar que el nombre resuelve con `dig +short @$NS_ZONA $HOST_PUBLICO A` (variables del paso 9.3) y el estado de los pods;
     - si son los conteos con `respaldo`, revisar que los `VersionId` sean los del paso 14 y que la restauración no saliera por la guarda; con `catalogo`, que el Job `carga-catalogo` muestre `CARGA:` y no `GUARDA:`.

     Corregida la causa, `terraform apply` vuelve a hacer la comprobación sin cambiar recursos.

Cuando el apply termina bien, el criterio de respuesta se ha cumplido y termina la medición de la creación:
```bash
marca "8 fin"
```

## 9. Aplicación: verificación (fuera de la medición)
1. Salidas: `terraform output` muestra `url`, `gateway_ip` y `conteos`. Se anotan en la hoja de registro, con la línea `RESTAURADO` del apply si el entorno restaura un respaldo.
2. Plan limpio:
   ```bash
   terraform plan -detailed-exitcode
   ```
   Termina con código `0` (sin cambios). Cada plan repite el `GET` del criterio. Si la aplicación deja de responder, el plan falla.
3. Variables para las verificaciones:
   ```bash
   export RG=$(terraform -chdir=../../infraestructura/$ENTORNO output -raw grupo_recursos)
   export AKS=$(terraform -chdir=../../infraestructura/$ENTORNO output -raw cluster_nombre)
   export MC_RG=$(az aks show -g $RG -n $AKS --query nodeResourceGroup -o tsv)
   export GATEWAY_IP=$(terraform output -raw gateway_ip)
   export HOST_PUBLICO=$(terraform output -raw url | sed 's|^https://||; s|/$||')
   export NS_ZONA=$(aws route53 get-hosted-zone --id $(terraform -chdir=../../../../base/aws output -raw zona_dns_id) --query 'DelegationSet.NameServers[0]' --output text)
   az aks get-credentials -g $RG -n $AKS --overwrite-existing
   ```
4. Pods y datos:
   - `kubectl get pods -n gymscreen` muestra 2 pods `backend` y 2 `frontend` en `Running` y `READY 1/1`, y el del Job en `Completed`;
   - con `respaldo`, `kubectl logs job/migrate -n gymscreen` muestra `No migrations to apply` o solo las migraciones posteriores al respaldo;
   - con `catalogo`, `kubectl logs job/migrate -n gymscreen` muestra todas las migraciones aplicadas (`Applying ... OK`), y `kubectl logs job/carga-catalogo -n default` muestra `CARGA: catálogo vacío, se ejecuta db/seed_data.sql` y termina con `COMMIT`.
5. Certificado y Gateway:
   - `kubectl get certificate gymscreen-tls -n gymscreen` muestra `READY True`;
   - `kubectl get gateway gymscreen -n gymscreen -o json | jq -r '.status.listeners[] | select(.name=="https") | .conditions[] | select(.type=="Programmed") | .status'` devuelve `True`. Se usa `jq` porque, con el `jsonpath` del paso 12.3 del runbook de la línea base, que anida un filtro dentro de otro, la salida fue vacía aunque el listener funcionaba. Si el `jq` no devuelve nada, `kubectl get gateway gymscreen -n gymscreen -o jsonpath='{.status.listeners}'` muestra los nombres y las condiciones reales de los listeners.
6. Balanceador del Gateway. Estas dos comprobaciones se repiten después de destruir (paso 10.4):
   - `kubectl get svc -n envoy-gateway-system --field-selector spec.type=LoadBalancer` muestra un Service con `EXTERNAL-IP` igual a `$GATEWAY_IP`;
   - `az network public-ip list -g $MC_RG --query "[?ipAddress=='$GATEWAY_IP'].name" -o tsv` devuelve un nombre: la IP del Gateway está en el grupo de nodos.
7. DNS: `dig +short @$NS_ZONA $HOST_PUBLICO A` devuelve `$GATEWAY_IP`.
8. Opcional: las comprobaciones posteriores del paso 13.5 del runbook de la línea base (redirección `301` y admin no publicado).
9. Verificación funcional: disponibilidad, consulta filtrada y datos persistidos. La referencia es la salida `conteos`, que el criterio del apply comprobó:
   ```bash
   terraform output -json conteos > $TRABAJO/conteos.json
   INSEGURO=$([ "$TF_VAR_emisor_certificado" = letsencrypt-prod ] || echo --inseguro)
   bash $RAIZ/scripts/verificar-funcional.sh $INSEGURO $(terraform output -raw url) $TRABAJO/conteos.json \
     | tee $TRABAJO/verificacion-funcional.txt
   ```
   Termina con código `0` y tres líneas `OK`. Cada línea dice los intentos o reintentos que usó, y la línea `RESULTADO` los resume. Si algo falla, el código es el de la primera comprobación que falla: `1` disponibilidad, `2` consulta filtrada, `3` datos persistidos. `4` es una entrada no válida (`terraform/README.md`, «Verificación funcional»).

   El script y el criterio de respuesta del paso 8 comprueban la misma condición a propósito, no por descuido. Son dos papeles distintos: el criterio, dentro del apply, forma parte del instrumento de medida y está congelado; el script es la verificación operativa, fuera de la medición.
10. Equivalencia del entorno con su declaración, en cinco dimensiones: recursos, configuración efectiva, versiones, conectividad y funcionamiento. Desde cualquier directorio, en la misma terminal, con las variables de sesión de los pasos 1 y 6 y kubectl en el clúster del paso 9.3:
    ```bash
    SALIDA=$TRABAJO/equivalencia-9 bash $RAIZ/scripts/verificar-equivalencia.sh $ENTORNO
    ```
    - Repite comprobaciones de los pasos 5 y 9 y añade las versiones efectivas, el `dig` del punto 7, la redirección `301` y el admin no publicado.
    - Deja el resultado en `$TRABAJO/equivalencia-9.tsv`, una fila por comprobación, y el inventario que consulta en `$TRABAJO/equivalencia-9-inventario.tsv`. Lo que la declaración no fija (parche de Kubernetes, imagen y canales de actualización de los nodos, versiones del servidor PostgreSQL, digests) aparece como `DATO`, sin compararlo.
    - Termina con código `0`. Si algo falla, el código es el de la primera dimensión que falla, de `1` a `5` en ese orden. `6`: ninguna falla, pero alguna consulta no se pudo hacer (`NO VERIFICADO`). `7`: entrada no válida, incluidos unos valores de sesión distintos de los aplicados o kubectl en otro clúster. Con `7` no se comprueba nada (`terraform/README.md`, «Verificación de equivalencia»).

## 10. Destrucción de la aplicación
```bash
marca "10 inicio"
```
Va antes que la de infraestructura (paso 11). Terraform la hace en este orden:
1. Publicación: el Certificate y el registro A.
2. Aplicación: los Deployments, el Job, el Gateway, el resto del overlay y el Namespace; con `catalogo`, también el Job y el ConfigMap de la carga.
3. Controladores: los emisores y cert-manager. Después, la espera del balanceador, la GatewayClass y por último Envoy Gateway.

Al borrarse el Gateway, Envoy Gateway borra el Service `LoadBalancer` de su proxy. Kubernetes no termina de borrar ese Service hasta que el controlador de Azure quita del balanceador `kubernetes` la regla y la IP pública del Gateway. La espera mantiene Envoy Gateway instalado hasta que el Service desaparece: si se desinstalara antes, nada borraría el Service y la IP quedaría asignada hasta que AKS borrase el grupo de nodos.

**Respaldo antes de destruir (trabajo futuro).** Esta configuración no hace el respaldo a S3. Su sitio es el workflow de destrucción del entorno, como paso previo al `terraform destroy`.

> **Aviso:** mientras ese workflow no exista, destruir un entorno con `datos = "respaldo"` pierde los datos escritos desde la última restauración. El siguiente apply restaura el respaldo fijado por `TF_VAR_respaldo_version`. En la serie de la línea base es lo esperado: el recorrido B restaura siempre el mismo respaldo y no escribe en `prod/linea-base/` («Mismo respaldo en las tres repeticiones» del runbook de la línea base). Fuera de la serie, si hay datos que conservar, hay que hacer el respaldo a mano antes de destruir, con los pasos 14.2 y 14.3 del runbook de la línea base, y subirlo a una clave fuera de `prod/linea-base/`. Un entorno con `datos = "catalogo"` se recrea siempre desde `db/seed_data.sql`.

1. Destruir, guardando la salida completa, con las variables del paso 6 (también los `VersionId` si el entorno restaura un respaldo: la validación los exige aunque el destroy no los use) y las del paso 9.3:
   ```bash
   cd $RAIZ/terraform/entorno/azure/aplicacion/$ENTORNO
   grep -q "entorno-$ENTORNO-aplicacion.tfstate" backend.tf \
     && terraform destroy -auto-approve -no-color 2>&1 | tee -a $TRABAJO/$ENTORNO-aplicacion-destroy.log
   ```
   - `-auto-approve` en todas las ejecuciones («Confirmación de los destroy» en «Medición»).
   - Si el comando termina sin salida y con código `1`, el `grep` no encontró la clave: el directorio no es el de la aplicación del entorno, y no se destruyó nada.
   - En la salida, `espera_balanceador (local-exec)` muestra `Esperando a que Envoy Gateway borre: envoy-gymscreen-...` hasta `Sin Service LoadBalancer en envoy-gateway-system`. Después, `module.controladores.terraform_data.espera_balanceador: Destruction complete` aparece antes de `module.controladores.helm_release.envoy_gateway: Destroying...`.
   - El aviso `Helm uninstall returned an information message` con las 6 CRD de cert-manager es lo esperado: el chart las conserva a propósito. El destroy termina con `Resources: 21 destroyed`, o `22` con `catalogo`.
   - Antes de planificar la destrucción, `terraform destroy` refresca el estado y vuelve a leer todas las fuentes de datos, también la comprobación del criterio. Con la aplicación en pie no cambia nada. Si no responde, el `GET` agota sus reintentos, lo que tarda varios minutos, y el destroy falla en la `postcondition` sin borrar nada. En ese caso, usar la variante del punto 2.
2. Si falla:
   - **`no devolvió 200` o `no coinciden`**: la aplicación está caída o a medias. Pasa, por ejemplo, al destruir una repetición abortada («Repetición que no llega al criterio» del runbook de la línea base). Destruir sin refrescar:
     ```bash
     terraform destroy -refresh=false -auto-approve -no-color 2>&1 | tee -a $TRABAJO/$ENTORNO-aplicacion-destroy.log
     ```
     - Terraform planifica con el estado guardado y no lee ninguna fuente de datos, así que no hace el `GET`.
     - Los proveedores del clúster siguen configurándose con las salidas de infraestructura guardadas en el estado, así que el clúster tiene que estar en pie.
     - Solo para este caso. Sin refresco, Terraform no ve los cambios hechos fuera de él. Un objeto que ya no exista hace fallar su borrado: se saca del estado con `terraform state rm '<dirección>'` y se repite el comando.
   - **`Tiempo agotado: siguen los Service LoadBalancer <nombre>`** (5 minutos de espera): los eventos de `kubectl describe svc -n envoy-gateway-system` muestran por qué el controlador de Azure no lo borra. Cuando el Service desaparezca, repetir el destroy.

Cuando el destroy termina bien, se detiene la medición de la destrucción hasta el paso 11. La limpieza y la verificación quedan fuera, como en el paso 16 de la línea base:
```bash
marca "10 fin"
```
3. Limpieza local: `rm -f plan.tfplan`.
4. Verificación:
   - `terraform state list` no devuelve nada.
   - `kubectl get svc -A --field-selector spec.type=LoadBalancer` devuelve `No resources found`.
   - `az network public-ip list -g $MC_RG --query "[?ipAddress=='$GATEWAY_IP'].name" -o tsv` no devuelve nada: la IP del Gateway ya no existe. En `$MC_RG` queda solo la IP de salida del clúster.
   - `dig +short @$NS_ZONA $HOST_PUBLICO A` no devuelve nada.
   - `SALIDA=$TRABAJO/inventario-10 $RAIZ/scripts/inventario-recursos.sh` cuenta los 13 recursos del paso 5.7 y termina con código `1`, porque la infraestructura sigue en pie.
   - En el clúster quedan:
     - los namespaces `envoy-gateway-system` y `cert-manager`, porque Helm no borra el namespace que crea;
     - las CRD de Gateway API, que instala el chart de Envoy Gateway desde su carpeta `crds/`, y las 6 de cert-manager, que el chart marca para conservar.

     `kubectl get crd | grep -cE 'gateway.networking.k8s.io|cert-manager.io'` devuelve `16`. Todo se elimina con el clúster en el paso 11.

## 11. Destrucción de la infraestructura
```bash
marca "11 inicio"
```
**Primero la configuración de aplicación (paso 10), después esta.** Si la de aplicación no está aplicada, empezar en el punto 1. El orden importa por lo que queda fuera de Azure y por el estado de aplicación:
- **Registro DNS**: el registro de Route 53 apunta a la IP del Gateway. Lo borra la configuración de aplicación; si el clúster desaparece antes, queda apuntando a una IP que ya no existe.
- **Respaldo**: el respaldo a S3 de un entorno con `datos = "respaldo"` se hace con el servidor en pie, antes de destruir. Todavía no está automatizado: ver el aviso del paso 10.
- **Estado de aplicación**: sus recursos viven dentro del clúster. Sin el clúster, su `destroy` no puede conectarse y hay que sacarlos del estado a mano.

El balanceador y la IP pública del Gateway no necesitan un paso propio. La regla y la IP del Gateway las borra la destrucción de la aplicación (verificado en el paso 10.4), y el resto del grupo de nodos `MC_...` lo borra AKS con el clúster en el punto 1. La verificación del punto 3 comprueba que no quede nada.

1. Destruir, guardando la salida completa, con las variables del paso 1 definidas (`TF_VAR_ejecucion` tiene que existir, aunque su valor no se use al destruir):
   ```bash
   cd $RAIZ/terraform/entorno/azure/infraestructura/$ENTORNO
   grep -q "entorno-$ENTORNO-infraestructura.tfstate" backend.tf \
     && terraform destroy -auto-approve -no-color 2>&1 | tee -a $TRABAJO/$ENTORNO-infraestructura-destroy.log
   ```
   - El `cd` es necesario porque el paso 10 termina en el directorio de la aplicación. Si el comando termina sin salida y con código `1`, el `grep` no encontró la clave y no se destruyó nada.
   - El destroy termina con `Resources: 21 destroyed`. Las asignaciones de rol se borran antes que las identidades, así que no quedan principales huérfanos en la capa base.

Cuando el destroy termina bien, termina la medición de la destrucción. Lo que sigue queda fuera, como en el paso 16 de la línea base:
```bash
marca "11 fin"
```
2. Limpieza local:
   ```bash
   kubectl config delete-context $AKS
   kubectl config delete-cluster $AKS
   rm -f plan.tfplan
   ```
3. Verificación:
   - `az group exists -n $RG` devuelve `false`.
   - `SALIDA=$TRABAJO/inventario-11 $RAIZ/scripts/inventario-recursos.sh` termina con código `0`.
   - `az appconfig kv list -n $APPCS_NOMBRE --key DB_HOST --label $ENTORNO --auth-mode login -o tsv` no devuelve nada.
   - `terraform state list` no devuelve nada.

## Actualización de la aplicación
Cambia la etiqueta de las imágenes en un entorno que ya está en pie. Es un procedimiento propio, con su propia medición, y se puede seguir sin el resto del runbook. Sus comandos son los de los pasos 6.2, 7 y 8, con las mismas marcas, para que los tiempos sean comparables con los de la creación.

### Requisitos (fuera de la medición)
- Entorno con la configuración de aplicación aplicada y sin destruir. Da igual si se levantó con los pasos 0 a 8 o con el workflow de infraestructura: los dos caminos escriben en el mismo estado y el plan de la actualización es el mismo. En la serie de mediciones se ejecuta sobre un entorno de producción levantado por el workflow, que es el mismo tipo de entorno al que despliega el workflow de despliegues.
- Terminal bash de WSL con `az`, `aws`, `docker`, `jq`, Terraform y kubectl. Todo el procedimiento se hace en una sola terminal: las variables y la función `marca` no pasan a otras.
  - `az account show` muestra la suscripción del proyecto, y `aws sts get-caller-identity` la cuenta del proyecto.
  - Terraform 1.17.1 y kubectl v1.35.10 con kustomize v5.7.1, las mismas versiones que fijan los workflows (párrafo «Versiones fijas» de `terraform/docs/runbook-workflows.md`). `terraform version | head -1` devuelve `Terraform v1.17.1`, y `kubectl version --client` devuelve `Client Version: v1.35.10` y `Kustomize Version: v5.7.1`. Si no coinciden, el plan saldrá distinto de `1 to add, 2 to change, 1 to destroy`, y la medición no sirve como referencia.

### Preparación (fuera de la medición)
1. Registro de la ejecución, desde cualquier directorio del repositorio:
   ```bash
   export ENTORNO=prod                          # o dev
   export EJECUCION=actualizacion-<n>           # 1, 2, 3…
   export TRABAJO=~/mediciones/$EJECUCION       # archivos de la ejecución, fuera del repositorio
   mkdir -p $TRABAJO
   set -o pipefail                              # terraform ... | tee devuelve el código de terraform
   marca() { printf '%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$EJECUCION" "$ENTORNO" "$*" | tee -a $TRABAJO/marcas.tsv; }
   export RAIZ=$(git rev-parse --show-toplevel)
   ```
   Verificación: `marca prueba` imprime una línea con la hora UTC. Después, `rm $TRABAJO/marcas.tsv` para que el registro empiece vacío.
2. Imágenes con la etiqueta nueva. Se construyen desde la raíz del repositorio, sin cambios locales en lo que entra en la imagen, para que la etiqueta corresponda exactamente al código de la imagen. Hace falta `docker` con BuildKit:
   ```bash
   cd $RAIZ
   git status --short -- backend frontend docker k8s db terraform   # debe salir vacío
   export TAG=$(git rev-parse --short=7 HEAD)
   export ACR_NOMBRE=$(terraform -chdir=terraform/base/azure output -raw acr_nombre)
   export ACR_SERVIDOR=$(terraform -chdir=terraform/base/azure output -raw acr_servidor)
   az acr login -n $ACR_NOMBRE --expose-token --query accessToken -o tsv \
     | docker login $ACR_SERVIDOR -u 00000000-0000-0000-0000-000000000000 --password-stdin
   docker build -f docker/backend/Dockerfile  -t $ACR_SERVIDOR/gymscreen-backend:$TAG .
   docker build -f docker/frontend/Dockerfile -t $ACR_SERVIDOR/gymscreen-frontend:$TAG .
   docker push $ACR_SERVIDOR/gymscreen-backend:$TAG
   docker push $ACR_SERVIDOR/gymscreen-frontend:$TAG
   ```
   Verificación: `az acr repository show-tags -n $ACR_NOMBRE --repository gymscreen-backend -o tsv` incluye `$TAG`, y lo mismo con `gymscreen-frontend`.
3. Directorio de la aplicación y valores con que se aplicó:
   ```bash
   cd $RAIZ/terraform/entorno/azure/aplicacion/$ENTORNO
   test -f backend.hcl
   terraform init -reconfigure -backend-config=backend.hcl
   export VALORES=$(terraform output -json valores_sesion)
   echo "$VALORES"
   ```
   Verificación:
   - `echo "$VALORES"` muestra `tag_imagenes`, `emisor_certificado`, `respaldo_version` y `conteos_version`;
   - `[ "$(jq -r .tag_imagenes <<<"$VALORES")" != "$TAG" ] && echo nueva` imprime `nueva`.

   Si no imprime `nueva`, `$TAG` es la etiqueta ya desplegada. Desplegar la misma etiqueta no es una actualización medible: el plan termina con `No changes`, no hay nada que aplicar y la ejecución no se registra.

### Variables
```bash
marca "6 inicio"
```
Los valores de la sesión y de la cuenta. Todos, salvo la etiqueta, son los mismos con que se aplicó:
```bash
export TF_VAR_suscripcion_id=$(terraform -chdir=../../../../base/azure output -raw suscripcion_id)
# Solo el valor entre comillas: base/aws/backend.hcl puede tener finales de línea CRLF
export TF_VAR_cuenta_estado=$(sed -n 's/^storage_account_name *= *"\([^"]*\)".*/\1/p' backend.hcl)
export TF_VAR_bucket_estado_aws=$(sed -n 's/^bucket *= *"\([^"]*\)".*/\1/p' ../../../../base/aws/backend.hcl)
export TF_VAR_tag_imagenes=$TAG
export TF_VAR_emisor_certificado=$(jq -r .emisor_certificado <<<"$VALORES")
# Solo con datos = "respaldo"
export DATOS=$(sed -n 's/^datos *= *"\([^"]*\)".*/\1/p' terraform.tfvars)
if [ "$DATOS" = respaldo ]; then
  export TF_VAR_respaldo_version=$(jq -r .respaldo_version <<<"$VALORES")
  export TF_VAR_conteos_version=$(jq -r .conteos_version <<<"$VALORES")
fi
```
Verificación:
- `env | grep TF_VAR_` muestra cinco valores, o siete con `datos = "respaldo"`, sin vacíos ni `null`;
- `env | grep TF_VAR_ | grep -c $'\r'` devuelve `0`.

```bash
marca "6 fin"
```

### Inicializar y plan
```bash
marca "7 inicio"
terraform init -reconfigure -backend-config=backend.hcl
terraform plan -out=plan.tfplan
```
Verificación:
- el init termina con `Terraform has been successfully initialized!`, y `git diff --exit-code .terraform.lock.hcl` termina con código `0`;
- el plan termina con `Plan: 1 to add, 2 to change, 1 to destroy`. Los dos Deployments cambian de imagen, y el Job `migrate` se destruye y se vuelve a crear porque su plantilla no admite cambios. Ningún otro recurso aparece.

Si el plan no da exactamente eso, no se aplica: la ejecución no sirve como referencia.

```bash
marca "7 fin"
```

### Aplicar
```bash
marca "8 inicio"
terraform apply -no-color plan.tfplan 2>&1 | tee -a $TRABAJO/$ENTORNO-aplicacion-apply.log
```
El apply termina con `Apply complete! Resources: 1 added, 2 changed, 1 destroyed.`. Antes de terminar repite el `GET https://<host>/api/v1/muscle-groups/` del criterio de respuesta. Si falla, el error y su corrección se anotan en la hoja de registro. Corregida la causa, se genera otro plan y se vuelve a aplicar, guardando las dos salidas en el mismo archivo. El tiempo de la repetición queda dentro del tramo.
```bash
terraform plan -no-color -out=plan.tfplan 2>&1 | tee -a $TRABAJO/$ENTORNO-aplicacion-apply.log
terraform apply -no-color plan.tfplan 2>&1 | tee -a $TRABAJO/$ENTORNO-aplicacion-apply.log
```

Cuando el apply termina bien:
```bash
marca "8 fin"
```

Medición: de «6 inicio» a «8 fin».

### Registro (fuera de la medición)
Los archivos de `$TRABAJO` van a `mediciones/codigo/actualizacion-<n>/`. Son `marcas.tsv`, la salida del apply (`<entorno>-aplicacion-apply.log`) y el inventario, si se genera. La carpeta `codigo/` corresponde al instrumento, que es la terminal, y no al origen del entorno.
```bash
rm -f plan.tfplan
mkdir -p $RAIZ/mediciones/codigo/$EJECUCION && cp $TRABAJO/* $RAIZ/mediciones/codigo/$EJECUCION/
```
En la hoja de registro, una fila con la ejecución, el commit (`$TAG`), la etiqueta anterior (`tag_imagenes` de `$VALORES`) y la nueva, y el tiempo de «6 inicio» a «8 fin».

La actualización no interviene en la medición de creación ni en la de destrucción del ciclo en el que se ejecuta, y tampoco hace falta para medirlas. No cambia el número de recursos del estado: los Deployments solo cambian de atributo y el Job se reemplaza. Por eso el inventario previo a la destrucción sigue dando los mismos recursos.

## Hoja de registro
Una fila por ejecución, con el resumen. El detalle está en `$TRABAJO`: `marcas.tsv`, las cuatro salidas de Terraform (`<entorno>-<configuración>-apply.log` y `-destroy.log`) y los tres inventarios (`inventario-5.tsv`, `inventario-10.tsv` e `inventario-11.tsv`). Se conservan junto a la hoja, y la fila solo las referencia.

| Campo | Contenido |
|---|---|
| Ejecución | `EJECUCION` y entorno |
| Estado | Completa o abortada («Repetición que no llega al criterio» del runbook de la línea base) |
| Commit | `git rev-parse --short HEAD` del paso 0.1 |
| Imágenes | `TF_VAR_tag_imagenes` |
| Versiones | Kubernetes, Envoy Gateway, cert-manager y PostgreSQL, de los `terraform.tfvars` del entorno |
| Emisor | `TF_VAR_emisor_certificado` |
| Datos | `datos` del entorno y, con `respaldo`, `TF_VAR_respaldo_version` y `TF_VAR_conteos_version` |
| Archivos | Ruta de `$TRABAJO` |
| Esperas del proveedor | `Creation complete after` del clúster (`azurerm_kubernetes_cluster`) y del servidor (`azurerm_postgresql_flexible_server`), de la salida del paso 4 |
| Esperas externas | `Creation complete after` del registro A (`aws_route53_record`) y del Certificate (`kubectl_manifest.certificado`), y `Read complete after` del criterio (`data.http.criterio`), de la salida del paso 8. Son los equivalentes de `espera-dns` y `espera-certificado` de la línea base |
| Tiempo de creación | De «0 inicio» a «8 fin», y el de cada paso |
| Tiempo de destrucción | De «10 inicio» a «10 fin» más de «11 inicio» a «11 fin» |
| Errores | Paso, mensaje y acción tomada (definición en «Medición» del runbook de la línea base) |
| Criterio | Salidas `url` y `conteos` del paso 9.1 y, con `respaldo`, la línea `RESTAURADO` |
