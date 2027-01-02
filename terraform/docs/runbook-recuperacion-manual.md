# Runbook: recuperación en AWS (manual)

Recuperación de prod en AWS a mano, sin IaC. Es la línea base con la que se compara la recuperación con el workflow, `terraform/docs/runbook-recuperacion.md`:
- **Lo que comparten:** los mismos pasos previos, el mismo desastre, los mismos hitos y las mismas comprobaciones de aceptación.
- **Lo que cambia:** el procedimiento de los pasos 2 a 10.

Se ejecuta comando a comando, en una sola terminal de WSL, y cada paso dice qué comprobar.

## Frontera: procedimiento e instrumento

La comparación con el workflow cambia una sola variable: el procedimiento.

- **Criterio:**
  - **Instrumento** es lo que marca un hito o decide si se cumple: escribe una marca, o termina con 0 solo si el hito es bueno. Es el mismo código en los dos runbooks.
  - **Procedimiento** es lo que construye el entorno: Terraform y el workflow en uno, la CLI a mano en este.
  - Así, una diferencia de tiempo entre los dos solo puede venir del procedimiento, y los dos entornos se dan por buenos con la misma exigencia.

**Instrumentos: el mismo código en los dos runbooks**

| Instrumento | Dónde | Qué decide |
|---|---|---|
| `marca` | Todos los pasos | La línea de cada hito en `marcas.tsv`, con el mismo formato que el workflow |
| `scripts/recuperacion/sondeo.sh` | P2 y t0 | Las filas que se escriben en el origen, de las que sale la pérdida de datos |
| `scripts/recuperacion/respaldo.sh` | P3 | El respaldo de la ejecución y su manifiesto |
| `scripts/recuperacion/desastre.sh` | Paso 1 | t0 y t1. Con `RECUPERACION=manual`, el mismo bucle de t1 línea a línea, sin lanzar el workflow |
| Las cinco comprobaciones del paso 6 | t2 | La infraestructura lista. Son las mismas consultas que el paso 6 del workflow, escritas aquí |
| `scripts/recuperacion/restaurar.sh`, por su guarda | t3 | Con la base ya restaurada, no restaura: la compara con el manifiesto, con el mismo criterio de salida que en el workflow |
| El bucle del balanceador y `scripts/verificar-funcional.sh --resolver` | t4 | La aplicación disponible por el nombre de prod. El bucle está copiado línea a línea del paso 10 del workflow («Congelación») |
| `scripts/recuperacion/contrastar-sondeo.sh` | R | La pérdida contrastada |
| `scripts/recuperacion/comprobar-residuos.sh` y `scripts/inventario-recursos.sh` | D3 y paso 0 | Que no queda nada, y la línea de partida |

**Procedimiento: lo que cambia**

| Procedimiento | Con el workflow | Aquí |
|---|---|---|
| Red, IAM, clúster, nodos, agente, identidades de pod, RDS y `DB_HOST` | `terraform apply` de `infraestructura/` | La CLI de AWS (pasos 2 a 5) |
| Controladores y aplicación | `terraform apply` de `aplicacion/` | `helm` y `kubectl` (pasos 8 y 9) |
| Datos | `restaurar.sh`: descarga, comprobación y `pg_restore` | `pg_restore` a mano, como el paso 9B de la línea base de Azure (paso 7) |
| Destrucción | Job destruir, con los dos barridos | La CLI, con `barrido.sh` (fuera de la medición) |

- **Entradas comunes:** los dos procedimientos parten de lo mismo:
  - los valores de los `terraform.tfvars` de `terraform/recuperacion/aws/`: rangos, zonas, versiones y tamaños;
  - los nombres y las etiquetas de esa configuración;
  - `manifiestos/` y `politicas/`;
  - `kustomize/renderizar.sh`, que renderiza los mismos manifiestos para Terraform y para este runbook.
- **Qué va dentro de la medición:** lo que Terraform hace dentro de su apply, aquí también: leer la capa base, escribir las políticas, sustituir los marcadores y renderizar. Antes de t0 solo va lo que el workflow también tiene antes de t1: el repositorio, la sesión y las funciones del paso 0.

## Medición

| Hito | En `marcas.tsv` | La escribe | Qué marca |
|---|---|---|---|
| | `sondeo inicio` | `sondeo.sh iniciar` | El sondeo escribe en la base de origen |
| | `respaldo inicio`, `respaldo fin` | `respaldo.sh` | La instantánea del respaldo, que es la frontera de los datos, y el final del respaldo |
| t0 | `t0` | `sondeo.sh parar`, llamado por `desastre.sh` | El origen deja de escribir: la otra frontera de los datos |
| t1 | `1 fin` | `desastre.sh` | Se confirma la caída del origen. Empieza la medición |
| t2 | `6 fin` | Este runbook | La infraestructura de AWS, lista y verificada |
| t3 | `7 fin` | Este runbook | Los datos restaurados en RDS y comprobados contra el manifiesto |
| t4 | `10 fin` | Este runbook | La aplicación disponible en AWS y verificada por el nombre de prod, antes de conmutar |
| t5 | `11 fin` | La conmutación, sin escribir todavía | El tráfico conmutado y verificado |

- **Tramos:** los mismos que con el workflow. El tiempo de recuperación es t5 − t1; infraestructura, t2 − t1; datos, t3 − t2; aplicación, t4 − t3, con la espera del balanceador dentro; conmutación, t5 − t4.
- **Pasos y marcas:** cada paso empieza con `marca "<paso> inicio"` y termina con `marca "<paso> fin"`. La marca de inicio va antes de leer el paso, porque leerlo es parte del trabajo. Las fronteras del workflow (`2 inicio`, `5 fin`, `6`, `7`, `8 inicio`, `9 fin` y `10`) están aquí también; los pasos 3, 4 y 8 desglosan lo que en el workflow es un solo apply.
- **Un solo reloj:** todas las marcas las escribe la terminal. Ningún tramo mezcla relojes.
- **Las cuatro marcas medidas no dependen de que el operador pegue bien los comandos:**
  - t1 la escribe `desastre.sh`;
  - t2, t3 y t4 van atadas a su instrumento con `&&`, así que solo se escriben si las comprobaciones del paso 6, `restaurar.sh` o `verificar-funcional.sh` terminan con 0 («Cómo se ejecuta»).

  Del operador dependen solo las subdivisiones: las marcas de inicio de los pasos y las de fin de los pasos 2 a 5, 8 y 9.
- **t1:** lo confirma el bucle de `desastre.sh`, segundos después de t0. No hay un tiempo de detección, como con el workflow.

### Diferencias declaradas con el workflow
1. **La CLI de AWS es asíncrona.** `create-cluster` y `create-db-instance` vuelven al momento, y el runbook lanza cada creación en cuanto existe lo que necesita. Solo espera donde hay una dependencia: los nodos necesitan el clúster y el NAT, y `DB_HOST` necesita RDS. Así RDS y el clúster se crean a la vez, como hace un operador con esta CLI.
   - **En serie costaría unos 9 min más:** lo que tarda RDS en crearse, 8 min 41 s el 28-12, iría detrás del clúster en vez de solaparse con él.
   - **En la línea base de Azure era distinto:** `az` espera por defecto, y AKS y PostgreSQL se crearon en serie.
2. **`guardar` es un sesgo conservador.** Deja cada identificador en una variable y en `$TRABAJO/ids.env`, así que nadie copia identificadores a mano. En una recuperación real ese es trabajo del operador, y es lento. Con `guardar`, la línea base manual es más rápida de lo que sería de verdad, y cualquier ventaja del workflow queda subestimada.
3. **No hay planes limpios.** El workflow comprueba después de t4 que los dos planes no tienen cambios, y aquí no hay estado de Terraform. La equivalencia del entorno la acreditan tres cosas: los mismos valores de entrada, las mismas comprobaciones de aceptación y las mismas versiones efectivas, que se registran después de t4.
4. **Sin requisitos del ejecutor dentro de t2 − t1.** El workflow hace dentro de ese tramo su cola, el checkout y la instalación de Terraform. Aquí la sesión está abierta desde el paso 0, como la tendría un operador.
5. **Helm 4, con `--wait=legacy`.** El proveedor de Terraform usa Helm 3. Con `--wait=legacy`, Helm 4 espera lo mismo que Helm 3; `--wait` sola usaría otra estrategia.
6. **La descripción del grupo de subredes de RDS.** Terraform pone la suya por defecto; aquí lleva una propia. No cambia nada más.
7. **La aceptación de la restauración crea un segundo pod.** `restaurar.sh`, por su guarda, crea su propio pod para comparar, además del de la restauración a mano.

### Paso manual, error y repetición que no llega
Son las definiciones de la línea base de Azure, para que las dos líneas base se cuenten igual:
- **Cómo se ejecuta:** los comandos de cada bloque se pegan de uno en uno, y si uno falla no se sigue con el siguiente. Un paso puede tener varios bloques, cada uno con su «Comprobar», y un bloque se empieza solo si se cumple el del anterior. La marca `fin` de cada paso se pega solo si se cumple su «Comprobar». Los tres hitos con instrumento la llevan atada: en el paso 6, en el 7 y en el 10, `marca "N fin"` va detrás de `&&`, y solo se escribe si el instrumento termina con 0, como en el workflow.
- **Paso manual:** cada comando tecleado o pegado y ejecutado, incluidos los de comprobación. Un comando partido en varias líneas con `\`, una tubería o un bucle cuentan como uno. Las llamadas a `marca` no cuentan.
- **Error:** un comando que falla, o una comprobación que no pasa, y que obliga a una acción no prevista. Se anotan el paso, el mensaje y la acción. Un fallo que el runbook prevé y resuelve con su instrucción también se anota como error, porque obligó a hacer algo que el camino normal no incluye.
- **Repetición que no llega a t4:**
  1. se marca `marca "abortada <paso>"` y se anotan el error, el paso y la causa;
  2. el entorno a medias se destruye con el paso D, aunque algunos objetos no existan: ese comando falla y se sigue con el siguiente. Esa destrucción no cuenta como medición;
  3. la ejecución se descarta y la serie sigue con una nueva, con otra `EJECUCION`;
  4. si corregir la causa obliga a cambiar este runbook o un instrumento, la serie vuelve a empezar («Congelación»). Si dos ejecuciones se abortan por la misma causa, es un defecto del procedimiento: se corrige, y la serie vuelve a empezar.

### Congelación
- **La etiqueta:** `recuperacion-<n>` congela este runbook junto con el workflow y los instrumentos (apartado 8 de `terraform/docs/runbook-workflows.md`). Sin etiqueta, la ejecución es de ajuste.
- **El bucle del balanceador:** tiene que ser idéntico al del workflow, porque es lo único que acredita que t4 se espera igual en los dos procedimientos. Lo compara una de las comprobaciones de 0.3, en cada ejecución; no hay otra copia de esa orden.

### Certificado
El emisor de AWS es `EMISOR_RECUPERACION`: `letsencrypt-staging` en los ensayos y en la serie manual, y `letsencrypt-prod` solo en la ejecución de validación declarada. El origen va siempre con `letsencrypt-staging` (P1). El criterio y su razón, que el cupo de `letsencrypt-prod` es el mismo que necesitaría una recuperación real, están en «Certificado» de `terraform/docs/runbook-recuperacion.md`.

## 0. Preparación (fuera de la medición)
**0.0 Grabación de la terminal.** Es el equivalente manual del registro que GitHub le da al workflow: cada orden y su salida, también los comandos de la CLI, que si no solo quedarían en la pantalla. `script` abre un shell nuevo. A él pasan las variables exportadas, pero no las funciones ni `pipefail`: por eso va antes de 0.1 y 0.2.
```bash
export EJECUCION=DD-MM-AAAA-x                     # nueva: es el prefijo del respaldo, que no se reutiliza
export TRABAJO=~/mediciones/$EJECUCION; mkdir -p $TRABAJO
script -q -f $TRABAJO/sesion.log                  # abre el shell de la sesión: todo lo demás va dentro
```
- **Se cierra con `exit`** en «Registro de la sesión». Si la ejecución se aborta, también, después de D: la siguiente, con otra `EJECUCION`, empieza otra vez aquí.

**0.1 Variables de la sesión:**
```bash
export RAIZ=$(git rev-parse --show-toplevel)
set -o pipefail
export AWS_REGION=us-east-1 AWS_PAGER=""
export TAG_IMAGENES=<etiqueta>                    # la que se despliega en el origen, replicada en ECR
export EMISOR_CERTIFICADO=letsencrypt-staging     # el del origen
export EMISOR_RECUPERACION=letsencrypt-staging    # el de AWS
export BUCKET=$(terraform -chdir=$RAIZ/terraform/base/aws output -raw bucket_respaldos)        # lo lee respaldo.sh
export PREFIJO_PARAMETROS=$(terraform -chdir=$RAIZ/terraform/base/aws output -raw prefijo_parametros)
export PREFIJO_SECRETOS=tfm-unir/recuperacion
export CLUSTER_AWS=eks-tfm-unir-recuperacion NAMESPACE_AWS=default NOMBRE=tfm-unir-recuperacion
export IMAGEN=$(sed -n 's/^imagen_cliente_postgresql *= *"\([^"]*\)".*/\1/p' $RAIZ/terraform/entorno/azure/aplicacion/prod/terraform.tfvars)
export ESPERA_BALANCEADOR_S=600                   # la del workflow
# Los nodos del grupo, de terraform.tfvars: los usa la comprobación del paso 6, que así no lee nada en t2
export NODOS=$(sed -n 's/^nodos.*cantidad *= *\([0-9]*\).*/\1/p' $RAIZ/terraform/recuperacion/aws/infraestructura/terraform.tfvars)
```

**0.2 Funciones de la sesión.** Son herramientas, no pasos: el workflow tiene las suyas en `funciones.sh`.
```bash
# La misma línea que la función marca del workflow
marca() { printf '%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$EJECUCION" recuperacion "$*" | tee -a $TRABAJO/marcas.tsv; }
# Exporta un valor y lo deja en ids.env, lo que necesita la destrucción: los identificadores, KUBECONFIG y, de P1, APPCS y HOST_PUBLICO.
# Lo carga la terminal nueva de D. Falla fuerte si viene vacío
guardar() { if [ -z "$2" ] || [ "$2" = None ]; then echo "FALLO: $1 sin valor"; return 1; fi
            export "$1=$2"; echo "export $1=$2" >> $TRABAJO/ids.env; }
# La misma función comprobar del workflow (funciones.sh): cuenta los fallos en $fallos
fallos=0
comprobar() { local d=$1; shift; if "$@"; then echo "OK    $d"; else echo "FALLO $d"; fallos=$((fallos + 1)); fi; }
# Cada variable nombrada, con valor y sin retorno de carro; al final, cuántas fallan
comprobar_variables() {
  local v malas=0
  for v in "$@"; do
    if [ -z "${!v:-}" ]; then echo "FALTA  $v"; malas=$((malas + 1))
    elif [[ "${!v}" == *$'\r'* ]]; then echo "CR     $v"; malas=$((malas + 1))
    else echo "OK     $v"; fi
  done
  if [ "$malas" -eq 0 ]; then echo "VARIABLES: las $# tienen valor"; else echo "VARIABLES: $malas sin valor o con retorno de carro: no se sigue"; return 1; fi
}
# Etiquetas de la recuperación para --tag-specifications: tipo, Name (opcional) y una etiqueta más (opcional)
etiquetas() { local t="{Key=proyecto,Value=tfm-unir},{Key=entorno,Value=recuperacion},{Key=ejecucion,Value=$EJECUCION}"
              [ -n "${2:-}" ] && t="{Key=Name,Value=$2},$t"; [ -n "${3:-}" ] && t="$t,$3"; echo "ResourceType=$1,Tags=[$t]"; }
export ETIQUETAS_LISTA="Key=proyecto,Value=tfm-unir Key=entorno,Value=recuperacion Key=ejecucion,Value=$EJECUCION"   # sin comillas al usarla
export ETIQUETAS_MAPA="proyecto=tfm-unir,entorno=recuperacion,ejecucion=$EJECUCION"
# Aplica los objetos de los tipos dados, o todos los demás, desde la aplicación renderizada (paso 9)
aplicar() { jq -c --args '{apiVersion: "v1", kind: "List", items: [.items[] | select(.kind as $k | $ARGS.positional | index($k))]}' "$@" \
              < $TRABAJO/aplicacion.json | kubectl apply -f -; }
aplicar_resto() { jq -c '{apiVersion: "v1", kind: "List", items: [.items[] | select(.kind | IN("Namespace", "Gateway", "Job", "Deployment") | not)]}' \
                    $TRABAJO/aplicacion.json | kubectl apply -f -; }
```

**0.3 Comprobaciones.** La sesión:
```bash
comprobar_variables RAIZ EJECUCION TRABAJO AWS_REGION TAG_IMAGENES EMISOR_CERTIFICADO EMISOR_RECUPERACION BUCKET \
  PREFIJO_PARAMETROS PREFIJO_SECRETOS CLUSTER_AWS NAMESPACE_AWS NOMBRE IMAGEN ESPERA_BALANCEADOR_S NODOS ETIQUETAS_LISTA ETIQUETAS_MAPA
echo "NODOS=$NODOS"
# EJECUCION tiene que estar sustituida: con el marcador, la sesión quemaría el prefijo del respaldo, que no se reutiliza
[[ $EJECUCION =~ ^[0-9]{2}-[0-9]{2}-[0-9]{4}-[a-z]$ ]] && echo "EJECUCION con formato"
# La terminal se graba: el shell de la sesión es el que abrió script en 0.0
[ "$(ps -o comm= -p $PPID)" = script ] && echo "dentro de script"
# El bucle del balanceador del paso 10, idéntico al del workflow: es lo que acredita que t4 se espera igual
diff <(sed -n '/^          ip=""$/,/^          cat "\$TRABAJO\/ips-nlb.txt"$/p' $RAIZ/.github/workflows/recuperacion.yml | sed 's/^          //') \
     <(sed -n '/^ip=""$/,/^cat "\$TRABAJO\/ips-nlb.txt"$/p' $RAIZ/terraform/docs/runbook-recuperacion-manual.md) && echo "bucle idéntico"
```
- **Comprobar:**
  - `VARIABLES: las 18 tienen valor`, y `NODOS=2`;
  - `EJECUCION con formato`. Si no sale, `EJECUCION` sigue con el marcador o está mal escrita: no se sigue. Se sale con `exit` y se vuelve a 0.0;
  - `dentro de script`. Si no sale, la terminal no se está grabando: se vuelve a 0.0;
  - `bucle idéntico`. Si sale una diferencia, el bucle de t4 no es el del workflow y la medición no sería comparable: no se sigue.

El repositorio, las imágenes, las herramientas y las sesiones:
```bash
for r in backend frontend; do aws ecr describe-images --repository-name tfm-unir/$r --image-ids imageTag=$TAG_IMAGENES --query 'imageDetails[0].imageDigest' --output text; done
git -C $RAIZ fetch -q && [ "$(git -C $RAIZ rev-parse HEAD)" = "$(git -C $RAIZ rev-parse origin/master)" ] && echo "HEAD = origin/master"
git -C $RAIZ status --short                                                          # vacío
bash $RAIZ/scripts/comprobar-congelacion.sh --serie recuperacion $(git -C $RAIZ rev-parse HEAD); echo "código $?"
{ aws --version; kubectl version --client | head -n 1; helm version --short; jq --version; } | tee $TRABAJO/herramientas.txt
az account show --query name -o tsv; aws sts get-caller-identity --query Arn --output text; gh auth status 2>&1 | head -n 2
[ ! -e $TRABAJO/ids.env ] && echo "ids.env nuevo"
```
- **Comprobar:**
  - dos digests;
  - `HEAD = origin/master` y nada en `git status`;
  - la congelación termina con `0`: con etiqueta, «idéntico»; sin ella, ajuste;
  - las tres sesiones responden;
  - `ids.env nuevo`.

**0.4 Línea de partida:**
```bash
SALIDA=$TRABAJO/inventario-antes bash $RAIZ/scripts/inventario-recursos.sh; echo "código $?"
```
- **Comprobar:** código `0`.

## P1. Origen en Azure (fuera de la medición)
El origen va con `letsencrypt-staging`.
```bash
gh workflow run infraestructura.yml -f accion=crear -f entorno=prod -f ejecucion=$EJECUCION \
  -f tag_imagenes=$TAG_IMAGENES -f emisor_certificado=letsencrypt-staging
sleep 10; export RUN_ORIGEN=$(gh run list --workflow infraestructura.yml -L 1 --json databaseId -q '.[0].databaseId')
gh run watch $RUN_ORIGEN --exit-status
```
Después, los valores del origen, que leen `sondeo.sh`, `respaldo.sh`, `desastre.sh` y `contrastar-sondeo.sh`:
```bash
cd $RAIZ/terraform/entorno/azure/infraestructura/prod
terraform init -reconfigure -backend-config=backend.hcl >/dev/null      # solo para leer las salidas
export SUSCRIPCION=$(terraform -chdir=$RAIZ/terraform/base/azure output -raw suscripcion_id)
export GRUPO_RECURSOS=$(terraform output -raw grupo_recursos)
export CLUSTER=$(terraform output -raw cluster_nombre)
export PG_HOST=$(terraform output -raw postgresql_fqdn)
SECRETO=$(terraform output -json secreto_base_datos)
export NAMESPACE=$(jq -r .namespace <<<"$SECRETO") SECRETO_NOMBRE=$(jq -r .nombre <<<"$SECRETO") SECRETO_CLAVE=$(jq -r .clave <<<"$SECRETO")
guardar APPCS "$(terraform -chdir=$RAIZ/terraform/base/azure output -json app_configuration | jq -r .nombre)"          # lo lee D.4
valor_prod() { az appconfig kv show -n $APPCS --key $1 --label prod --auth-mode login --query value -o tsv; }
export PG_PUERTO=$(valor_prod DB_PORT) DB_USUARIO=$(valor_prod DB_USER) DB_NOMBRE=$(valor_prod DB_NAME)
guardar HOST_PUBLICO "$(valor_prod CORS_ALLOWED_ORIGINS | sed 's|^https://||; s|/$||')"                             # lo lee D.4
cd $RAIZ
git -C $RAIZ status --short terraform/entorno                            # vacío
comprobar_variables SUSCRIPCION GRUPO_RECURSOS CLUSTER PG_HOST NAMESPACE SECRETO_NOMBRE SECRETO_CLAVE APPCS PG_PUERTO DB_USUARIO DB_NOMBRE HOST_PUBLICO
echo "NAMESPACE=$NAMESPACE"
curl -sk https://$HOST_PUBLICO/api/v1/muscle-groups/ | jq length
```
- **Comprobar:**
  - el workflow termina en `success`;
  - `VARIABLES: las 12 tienen valor`, con `NAMESPACE=default`;
  - la API del origen devuelve más de 0 grupos.

## P2. Sondeo (fuera de la medición)
```bash
bash $RAIZ/scripts/recuperacion/sondeo.sh iniciar 2>&1 | tee $TRABAJO/sondeo-iniciar.txt; echo "código $?"
```
- **Comprobar:** código `0`, una marca `sondeo inicio` y el periodo con un margen positivo hasta la tolerancia.
- **Si sale `AVISO`:** el periodo del bucle llega a la tolerancia de 2 s. No se sigue.

## P3. Respaldo (fuera de la medición)
```bash
bash $RAIZ/scripts/recuperacion/respaldo.sh 2>&1 | tee $TRABAJO/respaldo.txt; echo "código $?"
. $TRABAJO/respaldo/respaldo.env
```
- **Comprobar:** código `0`, una marca de cada, `respaldo inicio` y `respaldo fin`, y `RESPALDO_BUCKET`, `RESPALDO_MANIFIESTO_CLAVE` y `RESPALDO_MANIFIESTO_VERSION` con valor. `RESPALDO_BUCKET` es el mismo valor que `BUCKET`, con el nombre que lee `restaurar.sh`: desde aquí, los comandos de este runbook usan `RESPALDO_BUCKET`.
- **Si falla después de subir algo,** el prefijo de la ejecución queda usado: no se repite. La sesión sigue con otra ejecución.

## P4. Ventana (fuera de la medición)
El sondeo sigue escribiendo, y todo lo que escriba a partir de la instantánea se pierde con el desastre. En una medición, la ventana es el intervalo de la política de respaldo, una hora desde `respaldo inicio`; en un ensayo, cinco minutos.
```bash
sleep 3600                                         # sleep 300 en un ensayo
```
**El intervalo, el RPO:**
- Para un catálogo que casi solo se lee bastaría un respaldo diario.
- Se elige una hora porque un `pg_dump` programado a S3 es lo bastante barato para permitírselo.
- No se baja de ahí porque el `schedule` de GitHub no garantiza la hora de inicio: sus retrasos, de minutos cuando hay carga, son una fracción pequeña de una hora pero grande de un intervalo menor.
- El respaldo se programa en un minuto distinto del 0, que es cuando hay más carga.
- La hora es un valor nominal, no garantizado: cada ejecución programada que GitHub descarte añade una hora a la pérdida máxima.

## 1. Desastre (t0, t1)
```bash
RECUPERACION=manual bash $RAIZ/scripts/recuperacion/desastre.sh 2>&1 | tee $TRABAJO/desastre.txt; echo "código $?"
```
- `desastre.sh` con `RECUPERACION=manual`:
  - llama a `sondeo.sh parar`, que escribe t0, y comprueba que la marca está escrita;
  - escala a 0 la aplicación del origen;
  - consulta el nombre público cada segundo hasta tres respuestas seguidas distintas de `200`, y escribe t1;
  - no lanza ningún workflow.
- **Comprobar:**
  - código `0`;
  - una sola marca `t0` y una sola `1 fin`;
  - `jq -r .recuperacion $TRABAJO/desastre.json` da `manual`.
- **Sin esperar, el paso 2:** lo que tarde en empezar cuenta en t2 − t1.
- **Si sale con `2`:** no tocó nada. El mensaje dice qué falta.
- **Si sale con `1`:** el mensaje dice qué quedó hecho. Si falló antes de escalar, la aplicación del origen sigue en pie, pero t0 puede estar marcada: la ejecución no vale, y la sesión sigue con otra.

**Consecuencia del desastre:** con la aplicación del origen a 0 réplicas, la destrucción del origen (paso D.4) se lanza siempre con `sin_refresco`. No es una opción.

## 2. Valores y red
**Los valores**, los que Terraform lee de la capa base y de Parameter Store:
```bash
marca "2 inicio"
B=$RAIZ/terraform/base/aws
export CUENTA=$(terraform -chdir=$B output -raw cuenta_aws) ZONA_DNS_ID=$(terraform -chdir=$B output -raw zona_dns_id)
export ROL_GITHUB_ARN=$(terraform -chdir=$B output -raw rol_github_arn) ADMINISTRADOR_ARN=$(terraform -chdir=$B output -raw administrador_cluster_arn)
export SECRETOS_ARN=$(terraform -chdir=$B output -json secretos_arn | jq -c '[.[]]')
export ECR_BACKEND=$(terraform -chdir=$B output -json ecr_repositorios | jq -r .backend) ECR_FRONTEND=$(terraform -chdir=$B output -json ecr_repositorios | jq -r .frontend)
valor_aws() { aws ssm get-parameter --name $PREFIJO_PARAMETROS/$1 --query Parameter.Value --output text; }
export RDS_BASE=$(valor_aws DB_NAME) RDS_USUARIO=$(valor_aws DB_USER) RDS_PUERTO=$(valor_aws DB_PORT)
export HOST_AWS=$(valor_aws CORS_ALLOWED_ORIGINS | sed 's|^https://||; s|/$||')
read ZONA_A ZONA_B < <(aws ec2 describe-availability-zones --filters Name=state,Values=available \
  --query "AvailabilityZones[?ZoneId!='use1-az3'].ZoneName" --output text | tr '\t' '\n' | sort | head -n 2 | xargs); export ZONA_A ZONA_B
comprobar_variables CUENTA ZONA_DNS_ID ROL_GITHUB_ARN ADMINISTRADOR_ARN SECRETOS_ARN ECR_BACKEND ECR_FRONTEND RDS_BASE RDS_USUARIO RDS_PUERTO HOST_AWS ZONA_A ZONA_B
echo "zonas: $ZONA_A $ZONA_B"
[ "$HOST_AWS" = "$HOST_PUBLICO" ] && echo "HOST_AWS = HOST_PUBLICO"
```
- **Comprobar:** `VARIABLES: las 13 tienen valor`, `zonas: us-east-1a us-east-1b` y `HOST_AWS = HOST_PUBLICO`.

**El respaldo**, como el workflow al empezar su paso 2: una sola versión del manifiesto, de esta ejecución:
```bash
aws s3api list-object-versions --bucket $RESPALDO_BUCKET --prefix $RESPALDO_MANIFIESTO_CLAVE --output json \
  | jq -c --arg k $RESPALDO_MANIFIESTO_CLAVE '[([.Versions[]? | select(.Key == $k)] | length), ([.DeleteMarkers[]? | select(.Key == $k)] | length)]'
aws s3api get-object --bucket $RESPALDO_BUCKET --key $RESPALDO_MANIFIESTO_CLAVE --version-id $RESPALDO_MANIFIESTO_VERSION $TRABAJO/manifiesto.json >/dev/null
jq -r '[.ejecucion, .conteos.bucket] | @tsv' $TRABAJO/manifiesto.json
guardar CONTEOS_CLAVE "$(jq -r .conteos.clave $TRABAJO/manifiesto.json)"; guardar CONTEOS_VERSION "$(jq -r .conteos.version $TRABAJO/manifiesto.json)"
comprobar_variables RESPALDO_BUCKET RESPALDO_MANIFIESTO_CLAVE RESPALDO_MANIFIESTO_VERSION CONTEOS_CLAVE CONTEOS_VERSION
[ "$RESPALDO_BUCKET" = "$BUCKET" ] && echo "RESPALDO_BUCKET = BUCKET"
```
- **Comprobar:**
  - `[1,0]`: una versión del manifiesto y ninguna marca de borrado;
  - la ejecución es `$EJECUCION`, y el bucket de los conteos es `$RESPALDO_BUCKET`;
  - `VARIABLES: las 5 tienen valor` y `RESPALDO_BUCKET = BUCKET`.

**La red**, con los valores de `terraform.tfvars` y `red.tf`:
```bash
guardar VPC $(aws ec2 create-vpc --cidr-block 10.20.0.0/16 --tag-specifications "$(etiquetas vpc vpc-$NOMBRE)" --query Vpc.VpcId --output text)
aws ec2 modify-vpc-attribute --vpc-id $VPC --enable-dns-hostnames '{"Value":true}'
guardar IGW $(aws ec2 create-internet-gateway --tag-specifications "$(etiquetas internet-gateway igw-$NOMBRE)" --query InternetGateway.InternetGatewayId --output text)
aws ec2 attach-internet-gateway --internet-gateway-id $IGW --vpc-id $VPC
guardar SUB_PUB_A $(aws ec2 create-subnet --vpc-id $VPC --cidr-block 10.20.12.0/24 --availability-zone $ZONA_A --tag-specifications "$(etiquetas subnet snet-publica-$ZONA_A '{Key=kubernetes.io/role/elb,Value=1}')" --query Subnet.SubnetId --output text)
guardar SUB_PUB_B $(aws ec2 create-subnet --vpc-id $VPC --cidr-block 10.20.13.0/24 --availability-zone $ZONA_B --tag-specifications "$(etiquetas subnet snet-publica-$ZONA_B '{Key=kubernetes.io/role/elb,Value=1}')" --query Subnet.SubnetId --output text)
guardar SUB_CL_A $(aws ec2 create-subnet --vpc-id $VPC --cidr-block 10.20.0.0/22 --availability-zone $ZONA_A --tag-specifications "$(etiquetas subnet snet-cluster-$ZONA_A '{Key=kubernetes.io/role/internal-elb,Value=1}')" --query Subnet.SubnetId --output text)
guardar SUB_CL_B $(aws ec2 create-subnet --vpc-id $VPC --cidr-block 10.20.8.0/22 --availability-zone $ZONA_B --tag-specifications "$(etiquetas subnet snet-cluster-$ZONA_B '{Key=kubernetes.io/role/internal-elb,Value=1}')" --query Subnet.SubnetId --output text)
guardar SUB_BD_A $(aws ec2 create-subnet --vpc-id $VPC --cidr-block 10.20.4.0/24 --availability-zone $ZONA_A --tag-specifications "$(etiquetas subnet snet-base-datos-$ZONA_A)" --query Subnet.SubnetId --output text)
guardar SUB_BD_B $(aws ec2 create-subnet --vpc-id $VPC --cidr-block 10.20.5.0/24 --availability-zone $ZONA_B --tag-specifications "$(etiquetas subnet snet-base-datos-$ZONA_B)" --query Subnet.SubnetId --output text)
guardar EIP $(aws ec2 allocate-address --domain vpc --tag-specifications "$(etiquetas elastic-ip eip-nat-$NOMBRE)" --query AllocationId --output text)
guardar NAT $(aws ec2 create-nat-gateway --subnet-id $SUB_PUB_A --allocation-id $EIP --tag-specifications "$(etiquetas natgateway nat-$NOMBRE)" --query NatGateway.NatGatewayId --output text)
guardar RT_PUB $(aws ec2 create-route-table --vpc-id $VPC --tag-specifications "$(etiquetas route-table rt-publica-$NOMBRE)" --query RouteTable.RouteTableId --output text)
aws ec2 create-route --route-table-id $RT_PUB --destination-cidr-block 0.0.0.0/0 --gateway-id $IGW >/dev/null
guardar RT_CL $(aws ec2 create-route-table --vpc-id $VPC --tag-specifications "$(etiquetas route-table rt-cluster-$NOMBRE)" --query RouteTable.RouteTableId --output text)
guardar RT_BD $(aws ec2 create-route-table --vpc-id $VPC --tag-specifications "$(etiquetas route-table rt-base-datos-$NOMBRE)" --query RouteTable.RouteTableId --output text)
while read -r tabla subred; do aws ec2 associate-route-table --route-table-id $tabla --subnet-id $subred >/dev/null; done <<EOF
$RT_PUB $SUB_PUB_A
$RT_PUB $SUB_PUB_B
$RT_CL $SUB_CL_A
$RT_CL $SUB_CL_B
$RT_BD $SUB_BD_A
$RT_BD $SUB_BD_B
EOF
comprobar_variables VPC IGW SUB_PUB_A SUB_PUB_B SUB_CL_A SUB_CL_B SUB_BD_A SUB_BD_B EIP NAT RT_PUB RT_CL RT_BD
marca "2 fin"
```
- **Comprobar:** `VARIABLES: las 13 tienen valor`, y ningún error en los `modify-vpc-attribute`, `attach-internet-gateway` y `create-route` ni en el bucle de las asociaciones.
- **Si un `guardar` dice `FALLO … sin valor`:** el comando anterior falló. El mensaje de la CLI dice por qué; se corrige y se repite ese comando (error).

## 3. Identidades de IAM
Los mismos roles, políticas y confianzas que `cluster.tf` e `identidades.tf`.
```bash
marca "3 inicio"
mkdir -p $TRABAJO/iam && cd $TRABAJO/iam
confianza() { jq -n --arg s "$1" --argjson a "$2" '{Version: "2012-10-17", Statement: [{Effect: "Allow", Principal: {Service: $s}, Action: $a}]}'; }
confianza eks.amazonaws.com '"sts:AssumeRole"' > confianza-eks.json
confianza ec2.amazonaws.com '"sts:AssumeRole"' > confianza-ec2.json
confianza pods.eks.amazonaws.com '["sts:AssumeRole","sts:TagSession"]' > confianza-pods.json
jq -n --argjson s "$SECRETOS_ARN" --arg p "arn:aws:ssm:$AWS_REGION:$CUENTA:parameter$PREFIJO_PARAMETROS" '{Version: "2012-10-17", Statement: [
  {Sid: "SecretosDeLaRecuperacion", Effect: "Allow", Action: "secretsmanager:GetSecretValue", Resource: $s},
  {Sid: "ParametrosDeLaRecuperacion", Effect: "Allow", Action: "ssm:GetParametersByPath", Resource: $p}]}' > backend.json
sed "s/<zona-dns-id>/$ZONA_DNS_ID/g" $RAIZ/terraform/recuperacion/aws/politicas/cert-manager-route53.json > cert-manager.json
guardar ROL_CLUSTER $(aws iam create-role --role-name $NOMBRE-cluster --assume-role-policy-document file://confianza-eks.json --tags $ETIQUETAS_LISTA --query Role.Arn --output text)
aws iam attach-role-policy --role-name $NOMBRE-cluster --policy-arn arn:aws:iam::aws:policy/AmazonEKSClusterPolicy
guardar ROL_NODOS $(aws iam create-role --role-name $NOMBRE-nodos --assume-role-policy-document file://confianza-ec2.json --tags $ETIQUETAS_LISTA --query Role.Arn --output text)
for p in AmazonEKSWorkerNodePolicy AmazonEKS_CNI_Policy AmazonEC2ContainerRegistryReadOnly; do aws iam attach-role-policy --role-name $NOMBRE-nodos --policy-arn arn:aws:iam::aws:policy/$p; done
guardar ROL_BACKEND $(aws iam create-role --role-name $NOMBRE-backend --assume-role-policy-document file://confianza-pods.json --tags $ETIQUETAS_LISTA --query Role.Arn --output text)
aws iam put-role-policy --role-name $NOMBRE-backend --policy-name configuracion-recuperacion --policy-document file://backend.json
guardar ROL_CERT $(aws iam create-role --role-name $NOMBRE-cert-manager --assume-role-policy-document file://confianza-pods.json --tags $ETIQUETAS_LISTA --query Role.Arn --output text)
aws iam put-role-policy --role-name $NOMBRE-cert-manager --policy-name desafio-dns01 --policy-document file://cert-manager.json
cd $RAIZ
marca "3 fin"
```
- **Comprobar:** cuatro `guardar` sin `FALLO`, y ningún error en los `attach-role-policy` ni en los `put-role-policy`.

## 4. Clúster y base de datos, lanzados
El clúster y RDS se crean a la vez (diferencia declarada 1). Este paso termina con el grupo de nodos lanzado.

**El clúster y RDS, lanzados:**
```bash
marca "4 inicio"
aws eks create-cluster --name $CLUSTER_AWS --kubernetes-version 1.36 --role-arn $ROL_CLUSTER \
  --resources-vpc-config subnetIds=$SUB_CL_A,$SUB_CL_B,endpointPublicAccess=true,endpointPrivateAccess=true \
  --kubernetes-network-config serviceIpv4Cidr=10.0.0.0/16 --access-config authenticationMode=API,bootstrapClusterCreatorAdminPermissions=false \
  --upgrade-policy supportType=STANDARD --tags $ETIQUETAS_MAPA --query cluster.status --output text
guardar SG_BD $(aws ec2 create-security-group --group-name $NOMBRE-base-datos --description "PostgreSQL de la recuperacion: solo desde el cluster" \
  --vpc-id $VPC --tag-specifications "$(etiquetas security-group $NOMBRE-base-datos)" --query GroupId --output text)
aws rds create-db-subnet-group --db-subnet-group-name $NOMBRE-base-datos --db-subnet-group-description "Subredes de la base de la recuperacion" \
  --subnet-ids $SUB_BD_A $SUB_BD_B --tags $ETIQUETAS_LISTA >/dev/null
F=$(mktemp)   # fuera de $TRABAJO: lleva la contraseña y se borra al momento
aws secretsmanager get-secret-value --secret-id $PREFIJO_SECRETOS/DB_PASSWORD --query SecretString --output json \
  | jq --arg n psql-$NOMBRE --arg b "$RDS_BASE" --arg u "$RDS_USUARIO" --argjson p $RDS_PUERTO --arg g $NOMBRE-base-datos --arg sg $SG_BD --arg x $EJECUCION \
    '{DBInstanceIdentifier: $n, Engine: "postgres", EngineVersion: "18", DBInstanceClass: "db.t4g.medium", AllocatedStorage: 32, StorageType: "gp3",
      StorageEncrypted: true, DBName: $b, MasterUsername: $u, MasterUserPassword: ., Port: $p, DBSubnetGroupName: $g, VpcSecurityGroupIds: [$sg],
      PubliclyAccessible: false, MultiAZ: false, BackupRetentionPeriod: 7, AutoMinorVersionUpgrade: true,
      Tags: [{Key: "proyecto", Value: "tfm-unir"}, {Key: "entorno", Value: "recuperacion"}, {Key: "ejecucion", Value: $x}]}' > $F
aws rds create-db-instance --cli-input-json file://$F --query DBInstance.DBInstanceStatus --output text; rm -f $F
```
- **Comprobar:** `CREATING` (clúster), `guardar` sin `FALLO` para `SG_BD`, ningún error en `create-db-subnet-group`, y `creating` (RDS).
- **Si `create-cluster` falla con «role … cannot be assumed»:** es la propagación de IAM. Se repite a los 10 s (error).

**Las esperas, los administradores y los nodos:**
```bash
aws ec2 wait nat-gateway-available --nat-gateway-ids $NAT
aws ec2 create-route --route-table-id $RT_CL --destination-cidr-block 0.0.0.0/0 --nat-gateway-id $NAT >/dev/null
aws eks wait cluster-active --name $CLUSTER_AWS
# Los dos administradores fijos de la capa base
for p in $ADMINISTRADOR_ARN $ROL_GITHUB_ARN; do
  aws eks create-access-entry --cluster-name $CLUSTER_AWS --principal-arn $p --tags $ETIQUETAS_MAPA >/dev/null
  aws eks associate-access-policy --cluster-name $CLUSTER_AWS --principal-arn $p --access-scope type=cluster \
    --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy >/dev/null; done
aws eks create-nodegroup --cluster-name $CLUSTER_AWS --nodegroup-name nodos --node-role $ROL_NODOS --subnets $SUB_CL_A $SUB_CL_B \
  --ami-type AL2023_x86_64_STANDARD --instance-types c7a.large --capacity-type ON_DEMAND --disk-size 20 \
  --scaling-config minSize=2,maxSize=2,desiredSize=2 --update-config maxUnavailable=1 --tags $ETIQUETAS_MAPA --query nodegroup.status --output text
aws eks create-pod-identity-association --cluster-name $CLUSTER_AWS --namespace gymscreen --service-account backend --role-arn $ROL_BACKEND --tags $ETIQUETAS_MAPA --query association.associationId --output text
aws eks create-pod-identity-association --cluster-name $CLUSTER_AWS --namespace cert-manager --service-account cert-manager --role-arn $ROL_CERT --tags $ETIQUETAS_MAPA --query association.associationId --output text
guardar SG_CLUSTER $(aws eks describe-cluster --name $CLUSTER_AWS --query cluster.resourcesVpcConfig.clusterSecurityGroupId --output text)
guardar REGLA_BD $(aws ec2 authorize-security-group-ingress --group-id $SG_BD --tag-specifications "$(etiquetas security-group-rule)" \
  --ip-permissions "$(jq -nc --arg g $SG_CLUSTER --argjson p $RDS_PUERTO '[{IpProtocol: "tcp", FromPort: $p, ToPort: $p,
     UserIdGroupPairs: [{GroupId: $g, Description: "PostgreSQL desde el grupo de seguridad del cluster"}]}]')" \
  --query 'SecurityGroupRules[0].SecurityGroupRuleId' --output text)
marca "4 fin"
```
- **Comprobar:**
  - los dos `wait` terminan sin error, y ningún error en las entradas de acceso;
  - `CREATING` (nodos);
  - dos identificadores de asociación;
  - `guardar` sin `FALLO` para `SG_CLUSTER` y `REGLA_BD`.

## 5. Nodos, agente y `DB_HOST`
```bash
marca "5 inicio"
aws eks wait nodegroup-active --cluster-name $CLUSTER_AWS --nodegroup-name nodos
aws eks create-addon --cluster-name $CLUSTER_AWS --addon-name eks-pod-identity-agent --tags $ETIQUETAS_MAPA --query addon.status --output text
aws eks wait addon-active --cluster-name $CLUSTER_AWS --addon-name eks-pod-identity-agent
aws rds wait db-instance-available --db-instance-identifier psql-$NOMBRE
guardar RDS_HOST $(aws rds describe-db-instances --db-instance-identifier psql-$NOMBRE --query 'DBInstances[0].Endpoint.Address' --output text)
aws ssm put-parameter --name $PREFIJO_PARAMETROS/DB_HOST --type String --value $RDS_HOST --tags $ETIQUETAS_LISTA >/dev/null
marca "5 fin"
```
- **Comprobar:** los tres `wait` terminan sin error, y `RDS_HOST` tiene valor.

## 6. Verificación de la infraestructura (t2)
Las mismas comprobaciones que el paso 6 del workflow, con su misma función `comprobar`. `6 fin` solo se escribe si ninguna falla.
```bash
marca "6 inicio"
fallos=0
guardar KUBECONFIG $TRABAJO/kubeconfig                 # sin credenciales: pide el token con aws eks get-token; lo lee D1
aws eks update-kubeconfig --region $AWS_REGION --name $CLUSTER_AWS --kubeconfig $KUBECONFIG >/dev/null
listos=$(kubectl get nodes -o json | jq '[.items[] | select(any(.status.conditions[]; .type == "Ready" and .status == "True"))] | length')
comprobar "$NODOS nodos Ready" [ "$listos" = "$NODOS" ]
comprobar "RDS psql-$NOMBRE disponible" [ "$(aws rds describe-db-instances --db-instance-identifier psql-$NOMBRE \
  --query 'DBInstances[0].DBInstanceStatus' --output text)" = available ]
comprobar "DB_HOST = $RDS_HOST" [ "$(aws ssm get-parameter --name $PREFIJO_PARAMETROS/DB_HOST --query Parameter.Value --output text)" = "$RDS_HOST" ]
comprobar "agente de EKS Pod Identity activo" [ "$(aws eks describe-addon --cluster-name $CLUSTER_AWS \
  --addon-name eks-pod-identity-agent --query addon.status --output text)" = ACTIVE ]
asociaciones=$(aws eks list-pod-identity-associations --cluster-name $CLUSTER_AWS --output json)
for cuenta in gymscreen:backend cert-manager:cert-manager; do
  comprobar "asociación de Pod Identity para $cuenta" jq -e --arg n "${cuenta%%:*}" --arg s "${cuenta#*:}" \
    'any(.associations[]; .namespace == $n and .serviceAccount == $s)' <<<"$asociaciones"
done
[ "$fallos" -eq 0 ] && marca "6 fin"
```
- **Comprobar:** seis líneas `OK`: los nodos, RDS, `DB_HOST`, el agente y las dos asociaciones. Después, la marca `6 fin`.
- **Si alguna sale `FALLO`:** no hay `6 fin`. Se resuelve lo que dice, y se repiten esa comprobación y el `[ "$fallos" -eq 0 ] && marca "6 fin"` con `fallos=0` delante (error).

## 7. Restauración a mano y su aceptación (t3)
La restauración es la del paso 9B de la línea base de Azure, con las comprobaciones de `restaurar.sh`: el volcado por su versión, y su sha256 y su tamaño contra el manifiesto. La aceptación es `restaurar.sh`, que ve el esquema, no restaura y compara.
**El volcado, descargado y comprobado:**
```bash
marca "7 inicio"
read V_CLAVE V_VERSION V_SHA V_BYTES < <(jq -r '.volcado | [.clave, .version, .sha256, .bytes] | @tsv' $TRABAJO/manifiesto.json)
D=$(mktemp -d)   # fuera de $TRABAJO: el volcado lleva el hash de la contraseña del superusuario
aws s3api get-object --bucket $RESPALDO_BUCKET --key $V_CLAVE --version-id $V_VERSION $D/respaldo.dump >/dev/null
echo "$(sha256sum < $D/respaldo.dump | cut -d' ' -f1) $(stat -c %s $D/respaldo.dump)"; echo "$V_SHA $V_BYTES"
```
- **Comprobar:** las dos líneas del sha256 y del tamaño son iguales.
- **Si el sha256 no coincide:** no se restaura. Es un error del respaldo, y la ejecución se aborta.

**La restauración a mano:**
```bash
aws secretsmanager get-secret-value --secret-id $PREFIJO_SECRETOS/DB_PASSWORD --query SecretString --output json | jq -j . \
  | kubectl create secret generic pg-herramientas -n default --from-file=PGPASSWORD=/dev/stdin
kubectl apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata: {name: pg-herramientas, namespace: default}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  containers:
    - name: postgres
      image: $IMAGEN
      command: ["sleep", "3600"]
      env:
        - {name: PGHOST, value: "$RDS_HOST"}
        - {name: PGPORT, value: "$RDS_PUERTO"}
        - {name: PGUSER, value: "$RDS_USUARIO"}
        - {name: PGDATABASE, value: "$RDS_BASE"}
        - {name: PGSSLMODE, value: require}
        - name: PGPASSWORD
          valueFrom: {secretKeyRef: {name: pg-herramientas, key: PGPASSWORD}}
EOF
kubectl wait pod/pg-herramientas -n default --for=condition=Ready --timeout=3m
kubectl exec -i pg-herramientas -n default -- pg_restore --no-owner --no-acl --single-transaction --exit-on-error -d $RDS_BASE < $D/respaldo.dump
kubectl delete pod pg-herramientas -n default --wait=false; kubectl delete secret pg-herramientas -n default; rm -rf $D
```
- **Comprobar:** el pod `condition met`, `pg_restore` termina sin errores, y el pod y el Secret borrados.
- **Si `pg_restore` falla:**
  - va en una sola transacción, así que la base queda vacía, igual que estaba, y el reintento arranca limpio;
  - se borran igualmente el pod y el Secret, que llevan la contraseña;
  - no se sigue con la aceptación: sin el esquema, `restaurar.sh` restaura él, por el camino del workflow, y t3 ya no mediría este procedimiento;
  - se repite la restauración a mano entera, no solo el `kubectl exec`: el pod, el Secret y también el volcado ya están borrados, por el `rm -rf $D`. Se empieza en `D=$(mktemp -d)`, en el bloque del volcado, con su descarga y su comprobación, y sin volver a marcar `7 inicio`. Cuenta como error;
  - si el segundo intento también falla, la ejecución se aborta: un fallo que se reproduce ya no es un tropiezo.

**La aceptación (t3):**
```bash
bash $RAIZ/scripts/recuperacion/restaurar.sh 2>&1 | tee $TRABAJO/restaurar.txt && marca "7 fin"
```
- **Comprobar:** `restaurar.sh` dice «GUARDA: … se compara con el manifiesto», «COINCIDE» y «RESTAURACIÓN: la base coincide con el manifiesto», y le sigue la marca `7 fin`. Con `pipefail`, la marca depende del código de `restaurar.sh`, no del de `tee`.

## 8. Controladores
Las mismas versiones y valores que `controladores.tf`, y los mismos manifiestos de `manifiestos/`.
**Envoy Gateway:**
```bash
marca "8 inicio"
helm install eg oci://docker.io/envoyproxy/gateway-helm --version v1.9.3 -n envoy-gateway-system --create-namespace --wait=legacy --timeout 5m
sed -e "s/<proyecto>/tfm-unir/g; s/<etiqueta_entorno>/recuperacion/g; s/<ejecucion>/$EJECUCION/g" \
  $RAIZ/terraform/recuperacion/aws/manifiestos/gatewayclass-envoyproxy.yaml | kubectl apply -f -
kubectl wait gatewayclass/envoy --for=condition=Accepted --timeout=5m
```
- **Comprobar:** `helm install` termina con `STATUS: deployed`, y el `wait` con `condition met`.

**cert-manager y los emisores:**
```bash
helm install cert-manager oci://quay.io/jetstack/charts/cert-manager --version v1.21.3 -n cert-manager --create-namespace \
  --set crds.enabled=true --set config.gatewayAPI.enabled=true --wait=legacy --timeout 5m
sed "s/<zona-dns-id>/$ZONA_DNS_ID/g" $RAIZ/terraform/recuperacion/aws/manifiestos/clusterissuer-letsencrypt-dns01.yaml | kubectl apply -f -
kubectl wait clusterissuer/letsencrypt-staging clusterissuer/letsencrypt-prod --for=condition=Ready --timeout=5m
marca "8 fin"
```
- **Comprobar:** `helm install` termina con `STATUS: deployed`, y el `wait` de los dos emisores con `condition met`.
- **Si el `apply` de los emisores falla porque el webhook de cert-manager no responde:** se repite a los pocos segundos (error). Terraform lo reintenta por sí solo.

## 9. Aplicación
Los mismos marcadores que `aplicacion.tf`, y el mismo orden:
1. el namespace;
2. el certificado, que solo necesita el namespace y los emisores;
3. el resto de objetos;
4. el Gateway, hasta que tiene la dirección del NLB;
5. el Job de migraciones, hasta que termina;
6. los Deployments.

El paso termina con el certificado emitido, como el apply de Terraform.

**El render:**
```bash
marca "9 inicio"
jq -n --arg k8s $RAIZ/k8s --arg capa $RAIZ/terraform/recuperacion/aws/kustomize --arg tag $TAG_IMAGENES --arg host $HOST_AWS \
  --arg emisor $EMISOR_RECUPERACION --arg eb $ECR_BACKEND --arg ef $ECR_FRONTEND --arg region $AWS_REGION --arg ps $PREFIJO_SECRETOS --arg pp $PREFIJO_PARAMETROS \
  '{ruta_k8s: $k8s, ruta_capa: $capa, marcadores: ({"<entorno>": "recuperacion", "<acr_servidor>": "registro-de-azure", "<sha-del-commit>": $tag,
    "<key_vault_uri>": "no-aplica-en-aws", "<app_configuration_endpoint>": "no-aplica-en-aws", "<client-id>": "no-aplica-en-aws", "<host>": $host,
    "<emisor>": $emisor, "<ecr_backend>": $eb, "<ecr_frontend>": $ef, "<region>": $region, "<prefijo_secretos>": $ps, "<prefijo_parametros>": $pp} | tojson)}' \
  | bash $RAIZ/terraform/recuperacion/aws/kustomize/renderizar.sh > $TRABAJO/aplicacion-render.json
jq -r .manifiestos $TRABAJO/aplicacion-render.json | kubectl create --dry-run=client -o json -f - > $TRABAJO/aplicacion.json
jq -r .kind $TRABAJO/aplicacion.json
```
- **Comprobar:** `renderizar.sh` no se queja de marcadores sin valor, y `aplicacion.json` es una `List`.

**Los objetos, en el orden de `aplicacion.tf`:**
```bash
aplicar Namespace
jq -r .certificado $TRABAJO/aplicacion-render.json | kubectl apply -f -
aplicar_resto
aplicar Gateway
kubectl wait gateway/gymscreen -n gymscreen --for=jsonpath='{.status.addresses[0].type}'=Hostname --timeout=10m
aplicar Job
kubectl wait job/migrate -n gymscreen --for=condition=complete --timeout=15m
aplicar Deployment
kubectl wait certificate/gymscreen-tls -n gymscreen --for=condition=Ready --timeout=15m
marca "9 fin"
```
- **Comprobar:** los tres `wait` terminan con `condition met`.

## 10. Verificación funcional (t4)
La de `recuperacion.yml`: el bucle del balanceador, copiado línea a línea, y `verificar-funcional.sh --resolver` con los conteos del manifiesto.
```bash
marca "10 inicio"
balanceador=$(kubectl get gateway gymscreen -n gymscreen -o jsonpath='{.status.addresses[0].value}')
nombre=$HOST_AWS
url="https://$HOST_AWS/"
aws s3api get-object --bucket $RESPALDO_BUCKET --key $CONTEOS_CLAVE --version-id $CONTEOS_VERSION $TRABAJO/conteos-s3.json >/dev/null
jq 'map({(.name): .exercise_count}) | add' $TRABAJO/conteos-s3.json > $TRABAJO/conteos.json
opciones=(); inseguro=(); if [ "$EMISOR_RECUPERACION" != letsencrypt-prod ]; then opciones+=(--inseguro); inseguro+=(-k); fi
ip=""
limite=$((SECONDS + ESPERA_BALANCEADOR_S))
while [ -z "$ip" ] && [ "$SECONDS" -lt "$limite" ]; do
  : > "$TRABAJO/ips-nlb.txt"
  for i in $(getent ahostsv4 "$balanceador" | awk '{ print $1 }' | sort -u); do
    codigo=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "${inseguro[@]}" \
      --resolve "$nombre:443:$i" "https://$nombre/api/v1/muscle-groups/" || true)
    echo "$i $codigo" >> "$TRABAJO/ips-nlb.txt"
    if [ "$codigo" = 200 ] && [ -z "$ip" ]; then ip=$i; fi
  done
  if [ -z "$ip" ]; then sleep 10; fi
done
cat "$TRABAJO/ips-nlb.txt"
bash $RAIZ/scripts/verificar-funcional.sh "${opciones[@]}" --resolver "$ip" "$url" $TRABAJO/conteos.json | tee $TRABAJO/verificacion-funcional.txt \
  && marca "10 fin"
```
- **Comprobar:**
  - alguna IPv4 con `200` en `ips-nlb.txt`;
  - `verificar-funcional.sh` con las tres comprobaciones en `OK` y su línea `RESULTADO`, y detrás la marca `10 fin`.
- **Si ninguna IPv4 responde `200` en 10 min:** `verificar-funcional.sh` falla sin IP y no hay `10 fin`. Se marca `abortada 10`, y la ejecución se aborta.

## Después de t4 (fuera de la medición)
Las comprobaciones posteriores del workflow, y las versiones efectivas, que equivalen a la salida `versiones` de Terraform.
```bash
kubectl get deployments -n gymscreen -o json | jq -e 'all(.items[]; .status.readyReplicas == .spec.replicas)'
kubectl get certificate gymscreen-tls -n gymscreen -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'; echo
kubectl get gateway gymscreen -n gymscreen -o json | jq -r '.status.listeners[] | select(.name == "https") | .conditions[] | select(.type == "Programmed") | .status'
{ aws eks describe-cluster --name $CLUSTER_AWS --query 'cluster.[version,platformVersion]' --output text
  aws eks describe-nodegroup --cluster-name $CLUSTER_AWS --nodegroup-name nodos --query nodegroup.releaseVersion --output text
  aws eks describe-addon --cluster-name $CLUSTER_AWS --addon-name eks-pod-identity-agent --query addon.addonVersion --output text
  aws rds describe-db-instances --db-instance-identifier psql-$NOMBRE --query 'DBInstances[0].EngineVersion' --output text; } | tee $TRABAJO/versiones.txt
aws eks list-access-entries --cluster-name $CLUSTER_AWS --query accessEntries --output text
```
- **Comprobar:**
  - `true`, `True` y `True`;
  - las versiones;
  - cuatro entradas de acceso: las dos de los administradores, la del rol de los nodos y la de `AWSServiceRoleForAmazonEKS`, que añade EKS («Administradores del clúster» en `terraform/README.md`).

## 11. Conmutación del tráfico
Sin escribir todavía. Hasta entonces la recuperación termina en t4.

## R. Contraste (fuera de la medición)
Con los dos entornos en pie: lee todas las filas del sondeo en la base de origen y en RDS.
```bash
bash $RAIZ/scripts/recuperacion/contrastar-sondeo.sh 2>&1 | tee $TRABAJO/contraste.txt; echo "código $?"
```
- **Comprobar:** código `0` y `CONTRASTE: válido`, con las filas no recuperadas, las dos pérdidas y su diferencia desglosada.

## D. Destrucción (fuera de la medición)
En el orden inverso, con los dos barridos donde los pone `cluster.tf`:
- **El barrido de interfaces** va después de los nodos y antes del clúster.
- **El del grupo de seguridad** va después del clúster y antes de la VPC.
- **La regla de RDS que nombra el grupo del clúster** se revoca antes de borrar el clúster: si no, EKS no puede borrar su grupo.

Si la terminal es otra, antes de nada:
1. 0.0 con la misma `EJECUCION`, y `script -a -q -f $TRABAJO/sesion.log`: con `-a`, la grabación sigue en el mismo archivo;
2. las variables de 0.1 y las funciones de 0.2;
3. `. $TRABAJO/ids.env`.

**D1. Aplicación**
```bash
marca "D1 inicio"
kubectl delete namespace gymscreen --timeout=10m
for i in $(seq 1 60); do s=$(kubectl get svc -n envoy-gateway-system -o jsonpath='{.items[?(@.spec.type=="LoadBalancer")].metadata.name}')
  [ -z "$s" ] && break; sleep 5; done; echo "Service LoadBalancer: ${s:-ninguno}"
kubectl delete clusterissuer letsencrypt-staging letsencrypt-prod
helm uninstall cert-manager -n cert-manager --wait
kubectl delete gatewayclass envoy; kubectl delete envoyproxy proxy-aws -n envoy-gateway-system
helm uninstall eg -n envoy-gateway-system --wait
aws elbv2 describe-load-balancers --query "LoadBalancers[?VpcId=='$VPC'].LoadBalancerName" --output text
marca "D1 fin"
```
- **Comprobar:** `Service LoadBalancer: ninguno`, y la consulta de los balanceadores de la VPC no devuelve nada.

**D2. Infraestructura.** Hasta el barrido de las interfaces:
```bash
marca "D2 inicio"
aws rds delete-db-instance --db-instance-identifier psql-$NOMBRE --skip-final-snapshot --delete-automated-backups --query DBInstance.DBInstanceStatus --output text
aws ssm delete-parameter --name $PREFIJO_PARAMETROS/DB_HOST
for a in $(aws eks list-pod-identity-associations --cluster-name $CLUSTER_AWS --query 'associations[].associationId' --output text); do
  aws eks delete-pod-identity-association --cluster-name $CLUSTER_AWS --association-id $a >/dev/null; done
aws eks delete-addon --cluster-name $CLUSTER_AWS --addon-name eks-pod-identity-agent >/dev/null
aws eks delete-nodegroup --cluster-name $CLUSTER_AWS --nodegroup-name nodos >/dev/null && aws eks wait nodegroup-deleted --cluster-name $CLUSTER_AWS --nodegroup-name nodos
REGION=$AWS_REGION VPC=$VPC CLUSTER=$CLUSTER_AWS bash $RAIZ/terraform/recuperacion/aws/infraestructura/barrido.sh interfaces
```
- **Comprobar:** `deleting` (RDS), ningún `delete` ni `wait` falla, y el barrido termina con «no queda ninguna interfaz del CNI …».

Hasta el barrido del grupo de seguridad:
```bash
aws ec2 revoke-security-group-ingress --group-id $SG_BD --security-group-rule-ids $REGLA_BD >/dev/null
aws eks delete-cluster --name $CLUSTER_AWS >/dev/null && aws eks wait cluster-deleted --name $CLUSTER_AWS
REGION=$AWS_REGION VPC=$VPC CLUSTER=$CLUSTER_AWS bash $RAIZ/terraform/recuperacion/aws/infraestructura/barrido.sh grupo
```
- **Comprobar:** la revocación y el borrado del clúster sin error, y el barrido termina con «no queda el grupo de seguridad de EKS …».

El resto: RDS, la red y las identidades:
```bash
aws rds wait db-instance-deleted --db-instance-identifier psql-$NOMBRE
aws rds delete-db-subnet-group --db-subnet-group-name $NOMBRE-base-datos
aws ec2 delete-security-group --group-id $SG_BD
aws ec2 delete-nat-gateway --nat-gateway-id $NAT >/dev/null && aws ec2 wait nat-gateway-deleted --nat-gateway-ids $NAT
aws ec2 release-address --allocation-id $EIP
for s in $SUB_PUB_A $SUB_PUB_B $SUB_CL_A $SUB_CL_B $SUB_BD_A $SUB_BD_B; do aws ec2 delete-subnet --subnet-id $s; done
for t in $RT_PUB $RT_CL $RT_BD; do aws ec2 delete-route-table --route-table-id $t; done
aws ec2 detach-internet-gateway --internet-gateway-id $IGW --vpc-id $VPC && aws ec2 delete-internet-gateway --internet-gateway-id $IGW
aws ec2 delete-vpc --vpc-id $VPC
aws iam detach-role-policy --role-name $NOMBRE-cluster --policy-arn arn:aws:iam::aws:policy/AmazonEKSClusterPolicy && aws iam delete-role --role-name $NOMBRE-cluster
for p in AmazonEKSWorkerNodePolicy AmazonEKS_CNI_Policy AmazonEC2ContainerRegistryReadOnly; do aws iam detach-role-policy --role-name $NOMBRE-nodos --policy-arn arn:aws:iam::aws:policy/$p; done
aws iam delete-role --role-name $NOMBRE-nodos
aws iam delete-role-policy --role-name $NOMBRE-backend --policy-name configuracion-recuperacion && aws iam delete-role --role-name $NOMBRE-backend
aws iam delete-role-policy --role-name $NOMBRE-cert-manager --policy-name desafio-dns01 && aws iam delete-role --role-name $NOMBRE-cert-manager
marca "D2 fin"
```
- **Comprobar:** ningún `delete`, `release`, `detach` ni `wait` falla.
- **Si un barrido falla, o un borrado da `DependencyViolation`:** «Si la destrucción de AWS se atasca», en `terraform/docs/runbook-recuperacion.md`. Las causas son las mismas.

**D3. Residuos**, el criterio de «no queda nada», con los reintentos del workflow:
```bash
marca "D3 inicio"
for i in $(seq 1 20); do SALIDA=$TRABAJO/residuos-$i bash $RAIZ/scripts/recuperacion/comprobar-residuos.sh; c=$?
  if [ $c -eq 0 ] || [ $c -eq 2 ]; then break; fi; sleep 30; done; echo "código $c"
[ $c -eq 0 ] && marca "D3 fin"
```
- **Comprobar:** código `0` y la marca `D3 fin`.
- **Si sale con `1` o `3` tras los 20 intentos:** el último `residuos-<n>-residuos.tsv` dice qué queda o qué no se pudo comprobar.

**D.4 Origen,** siempre con `sin_refresco`, por la consecuencia del paso 1:
```bash
gh workflow run infraestructura.yml -f accion=destruir -f entorno=prod -f ejecucion=$EJECUCION -f sin_refresco=true
sleep 10; export RUN_ORIGEN_D=$(gh run list --workflow infraestructura.yml -L 1 --json databaseId -q '.[0].databaseId')
gh run watch $RUN_ORIGEN_D
```
- **Resultado esperado:** puede terminar en fallo en «11. Inventario final» (`abortada 11 inventario`). Su inventario abarca las dos nubes, y la API de etiquetado de AWS conserva durante horas entradas de la recuperación ya borradas. Las dos destrucciones de Azure sí terminan; lo que se salta es la verificación de su paso 11, que se hace a mano:
  ```bash
  az group exists -n rg-tfm-unir-prod                                                          # false
  az appconfig kv list -n $APPCS --key DB_HOST --label prod --auth-mode login --query '[].key' -o tsv   # vacío
  terraform -chdir=$RAIZ/terraform/entorno/azure/infraestructura/prod state list               # vacío
  aws route53 list-resource-record-sets --hosted-zone-id $(terraform -chdir=$RAIZ/terraform/base/aws output -raw zona_dns_id) --output json \
    | jq -r --arg n "${HOST_PUBLICO,,}." '.ResourceRecordSets[] | select(.Name == $n and .Type == "A") | "A \(.AliasTarget.DNSName // (.ResourceRecords | map(.Value) | join(",")))"'   # vacío
  ```
- **El registro A del nombre de prod** se comprueba aquí porque el destroy puede terminar sin error y dejarlo, y ningún inventario lo mira. Si sale una línea `A …`, quedó: se borra como dice «D.2 Origen» en `terraform/docs/runbook-recuperacion.md`, que explica también la causa.

## Registro de la sesión
```bash
gh run download $RUN_ORIGEN_D -n mediciones-$EJECUCION -D $TRABAJO/origen
cut -f1,4 $TRABAJO/marcas.tsv
exit                                               # cierra la grabación de 0.0
# La copia legible: col -b sola deja restos de las secuencias de escape de la terminal, y los superpone a la salida
sed -E 's/\x1b\][^\x07]*\x07//g; s/\x1b\[[0-?]*[ -/]*[@-~]//g; s/\x1b[()][0-9A-Za-z]//g; s/\x1b[=>78]//g' $TRABAJO/sesion.log | col -bx > $TRABAJO/sesion.txt
```
- **El registro, entero en `$TRABAJO`:**
  - `marcas.tsv`, el único, con un solo reloj;
  - `sesion.log`, la grabación de la terminal desde 0.0: el equivalente manual del registro que GitHub le da al workflow. `sesion.txt` es su copia legible. La cabecera y el cierre que escribe `script` llevan la hora local con su desfase; las horas de la medición son las de `marcas.tsv`;
  - `ids.env`;
  - `desastre.txt` y `desastre.json`;
  - `restaurar.txt` y `restauracion/`;
  - `ips-nlb.txt` y `verificacion-funcional.txt`;
  - `versiones.txt`, `herramientas.txt` y `contraste.txt`;
  - los `residuos-<n>`, `aplicacion-render.json`, `aplicacion.json`, `iam/` y `manifiesto.json`;
  - el artefacto del origen, en `origen/`.
- **Lo que no hay:** ningún archivo lleva contraseñas, tampoco `sesion.log`: las dos lecturas del secreto, en los pasos 4 y 7, van por tubería a un temporal o a `kubectl`, sin pasar por la pantalla. El volcado y el archivo de RDS van a temporales que se borran.
- **Comprobar:**
  - una sola línea de cada una de `t0`, `1 fin`, `6 fin`, `7 fin` y `10 fin`;
  - ninguna `abortada`;
  - las marcas de los pasos 2 a 10 en orden.
- **Hoja de registro:** cada error, con su paso, el mensaje y la acción.
