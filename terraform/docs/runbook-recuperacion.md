# Runbook: recuperación en AWS (código)

Recuperación de prod en AWS, con la infraestructura y la aplicación definidas en código. Dentro de la medición, el paso 1, el desastre, lo hace `scripts/recuperacion/desastre.sh` desde la terminal, y lanza `.github/workflows/recuperacion.yml`, que hace los pasos 2 a 10. La preparación, el contraste y la destrucción van fuera de la medición, en la terminal y en los workflows. Cómo se lanza cada workflow y qué deja: apartados 2, 3 y 9 de `terraform/docs/runbook-workflows.md`. Los scripts y su validación: «Recuperación en AWS» en `terraform/README.md`.

El paso 11, la conmutación del tráfico, todavía no está escrito. Hasta entonces la recuperación termina en t4, con la aplicación verificada en AWS por el nombre de prod contra su balanceador.

## Medición

| Marca | En `marcas.tsv` | La escribe | Qué marca |
|---|---|---|---|
| | `sondeo inicio` | `sondeo.sh iniciar` | El sondeo escribe en la base de origen |
| | `respaldo inicio`, `respaldo fin` | `respaldo.sh` | La instantánea del respaldo, que es la frontera de los datos, y el final del respaldo |
| t0 | `t0` | `sondeo.sh parar`, llamado por `desastre.sh` | El origen deja de escribir: la otra frontera de los datos |
| t1 | `1 fin` | `desastre.sh`; el workflow repite la misma línea | Se confirma la caída del origen. Empieza la medición |
| t2 | `6 fin` | El workflow | La infraestructura de AWS, lista y verificada |
| t3 | `7 fin` | El workflow | Los datos restaurados en RDS y comprobados contra el manifiesto del respaldo |
| t4 | `10 fin` | El workflow | La aplicación disponible en AWS y verificada por el nombre de prod, antes de conmutar |
| t5 | `11 fin` | La conmutación, sin escribir todavía | El tráfico conmutado y verificado |

- **Tramos:**
  - el tiempo de recuperación es t5 − t1;
  - infraestructura, t2 − t1: incluye el lanzamiento del workflow, su espera en cola y los requisitos del ejecutor;
  - datos, t3 − t2;
  - aplicación, t4 − t3: incluye la espera a que el balanceador responda;
  - conmutación, t5 − t4.
- **Relojes:** t1 y t5 los escribe la terminal, y t2 a t4 el ejecutor de GitHub.
- **t1:** lo confirma un bucle automático, segundos después de t0. No hay un tiempo de detección.
- **Pérdida de datos:** la mide el contraste del paso R, con las fronteras `respaldo inicio` y t0.

### Certificado
- **El emisor de AWS es `EMISOR_RECUPERACION`:**
  - `letsencrypt-staging` en los ajustes, en los ensayos y en las dos series medidas, la del workflow y la manual;
  - `letsencrypt-prod` solo en la ejecución de validación declarada después de la etiqueta;
  - el origen va siempre con `letsencrypt-staging` (P1) y no gasta cupo.
- **Por qué la serie no usa `letsencrypt-prod`:**
  - su límite es de cinco certificados por conjunto exacto de nombres, y se recupera a razón de uno cada 34 h. Es global, lo comparten todas las cuentas ACME, y no admite excepciones («Rate Limits», https://letsencrypt.org/docs/rate-limits/, consultada el 02-01-2027);
  - el certificado de AWS es para el nombre de prod, el mismo del origen, así que ese cupo es el mismo que necesitaría una recuperación real. Una serie con `letsencrypt-prod` dejaría una recuperación real sin certificado durante días, y fallaría en el paso 9, que espera al certificado;
  - ninguna medida depende del emisor: el certificado se emite antes de t4.
- **Lo que añade la ejecución de validación:** la única verificación sin `--inseguro`, la de que un cliente que confía solo en las raíces públicas es servido, y un punto de comparación de la emisión de `letsencrypt-prod` dentro de t4 − t3.

## 0. Requisitos (fuera de la medición)
**0.1 Variables de la sesión:**
```bash
export RAIZ=$(git rev-parse --show-toplevel)
export EJECUCION=DD-MM-AAAA-x                     # nueva: es el prefijo del respaldo, que no se reutiliza
export TRABAJO=~/mediciones/$EJECUCION; mkdir -p $TRABAJO
set -o pipefail
export AWS_REGION=us-east-1 AWS_PAGER=""
export TAG_IMAGENES=<etiqueta>                    # la que se despliega en el origen, replicada en ECR
export EMISOR_CERTIFICADO=letsencrypt-staging     # el del origen
export EMISOR_RECUPERACION=letsencrypt-staging    # el de AWS: letsencrypt-prod solo en la ejecución de validación («Certificado»)
export BUCKET=$(terraform -chdir=$RAIZ/terraform/base/aws output -raw bucket_respaldos)
export PREFIJO_PARAMETROS=$(terraform -chdir=$RAIZ/terraform/base/aws output -raw prefijo_parametros)
export PREFIJO_SECRETOS=tfm-unir/recuperacion
export CLUSTER_AWS=eks-tfm-unir-recuperacion NAMESPACE_AWS=default
export IMAGEN=$(sed -n 's/^imagen_cliente_postgresql *= *"\([^"]*\)".*/\1/p' $RAIZ/terraform/entorno/azure/aplicacion/prod/terraform.tfvars)
```
- **Comprobar:**
  - ninguna de esas variables está vacía, y ninguna termina en `\r`;
  - `aws ecr describe-images --repository-name tfm-unir/backend --image-ids imageTag=$TAG_IMAGENES` responde, y lo mismo con `tfm-unir/frontend`. Si no, se replica con `replicar-imagenes.yml` (apartado 4 de `runbook-workflows.md`);
  - `gh workflow view recuperacion.yml` responde: el workflow está en la rama por defecto;
  - `bash $RAIZ/scripts/comprobar-congelacion.sh --serie recuperacion $(git rev-parse origin/master)` termina con `0`;
  - `az account show`, `aws sts get-caller-identity` y `gh auth status` responden.

**0.2 Línea de partida:**
```bash
SALIDA=$TRABAJO/inventario-antes bash $RAIZ/scripts/inventario-recursos.sh; echo "código $?"
```
- **Comprobar:** código `0`.

## P1. Origen en Azure (fuera de la medición)
El origen va con `letsencrypt-staging`: los certificados de producción se reservan para la recuperación.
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
export APPCS=$(terraform -chdir=$RAIZ/terraform/base/azure output -json app_configuration | jq -r .nombre)
valor_prod() { az appconfig kv show -n $APPCS --key $1 --label prod --auth-mode login --query value -o tsv; }
export PG_PUERTO=$(valor_prod DB_PORT) DB_USUARIO=$(valor_prod DB_USER) DB_NOMBRE=$(valor_prod DB_NAME)
export HOST_PUBLICO=$(valor_prod CORS_ALLOWED_ORIGINS | sed 's|^https://||; s|/$||')
git -C $RAIZ status --short terraform/entorno                            # vacío
curl -sk https://$HOST_PUBLICO/api/v1/muscle-groups/ | jq length
```
- **Comprobar:**
  - el workflow termina en `success`;
  - las once variables del origen tienen valor, con `NAMESPACE=default`;
  - la API del origen devuelve más de 0 grupos.

## P2. Sondeo (fuera de la medición)
```bash
bash $RAIZ/scripts/recuperacion/sondeo.sh iniciar 2>&1 | tee $TRABAJO/sondeo-iniciar.txt; echo "código $?"
```
- **Comprobar:** código `0`, una marca `sondeo inicio` y el periodo con un margen positivo hasta la tolerancia.
- **Si sale `AVISO`:** el periodo del bucle llega a la tolerancia de 2 s, y la frontera del respaldo o la parada la incumplirían por poco. No se sigue.

## P3. Respaldo (fuera de la medición)
```bash
bash $RAIZ/scripts/recuperacion/respaldo.sh 2>&1 | tee $TRABAJO/respaldo.txt; echo "código $?"
. $TRABAJO/respaldo/respaldo.env
```
- **Comprobar:** código `0`, una marca de cada, `respaldo inicio` y `respaldo fin`, y tres objetos en `s3://$BUCKET/prod/recuperacion/$EJECUCION/`.
- **Si falla después de subir algo,** el prefijo de la ejecución queda usado: no se repite. La sesión sigue con otra ejecución.

## P4. Ventana (fuera de la medición)
El sondeo sigue escribiendo, y todo lo que escriba a partir de la instantánea se pierde con el desastre. En una medición, la ventana es el intervalo de la política de respaldo, una hora desde `respaldo inicio`.
```bash
sleep 3600
```

## 1. Desastre (t0, t1)
```bash
bash $RAIZ/scripts/recuperacion/desastre.sh 2>&1 | tee $TRABAJO/desastre.txt; echo "código $?"
export RUN=$(jq -r .workflow.ejecucion_github.databaseId $TRABAJO/desastre.json)
```
- `desastre.sh`:
  - llama a `sondeo.sh parar`, que escribe t0, y comprueba que la marca está escrita;
  - escala a 0 la aplicación del origen;
  - consulta el nombre público cada segundo hasta tres respuestas seguidas distintas de `200`, y escribe t1;
  - lanza el workflow.
- **Comprobar:**
  - código `0`;
  - una sola marca `t0` y una sola `1 fin`;
  - `$RUN` es el número de una ejecución de `recuperacion.yml`.
- **Si sale con `2`:** no tocó nada. El mensaje dice qué falta.
- **Si sale con `1`:** el mensaje dice qué quedó hecho.
  - Si falló antes de escalar, la aplicación del origen sigue en pie, pero t0 puede estar marcada: la ejecución no vale, y la sesión sigue con otra.
  - Si falló el lanzamiento, t1 está marcada y el mensaje trae la orden para lanzar el workflow a mano. Tiene que ser antes de 30 min desde t1, que es la guarda del workflow.

**Consecuencia del desastre:** con la aplicación del origen a 0 réplicas, la destrucción del origen (paso D.2) se lanza siempre con `sin_refresco`. No es una opción.

## 2 a 10. Recuperación con el workflow
```bash
gh run watch $RUN --exit-status
```
El job «Recuperar en AWS» (apartado 9 de `runbook-workflows.md`):
1. escribe t1 con la hora de la entrada y comprueba la congelación, las entradas, la región y las imágenes en ECR;
2. hace los pasos 2 a 5: estado vacío, plan que solo crea, el manifiesto del respaldo y `apply` de la infraestructura;
3. verifica la infraestructura en el paso 6, que termina en t2;
4. restaura con `restaurar.sh` en el paso 7, que termina en t3;
5. hace los pasos 8 y 9: estado vacío, plan que solo crea y `apply` de la aplicación;
6. hace la verificación funcional con `--resolver` en el paso 10, que termina en t4;
7. después de t4 y fuera de la medición, comprueba los planes limpios, los Deployments, el certificado y el Gateway.

- **Comprobar:** la ejecución termina en `success`, con las marcas `6 fin`, `7 fin` y `10 fin` en su resumen.
- **Si falla un paso medido:** su marca es `abortada <paso>`. El entorno de AWS queda a medias, y se destruye con el paso D.1.

## 11. Conmutación del tráfico
Sin escribir todavía. Decisiones ya fijadas:
- **Qué conmuta:** el registro A del nombre de prod, que es el vértice de la zona de la capa base. Lo crea la aplicación de Azure (`modulos/publicacion`), con la IP de su Gateway y un TTL de 60 s.
- **Cómo:** un solo lote de Route 53, que se aplica entero o nada. Hace DELETE del A exacto que hay y CREATE de un ALIAS al NLB de AWS.
  - El DELETE exacto es también una guarda: si el registro no es el leído, el lote falla y no cambia nada.
  - ALIAS, porque en el vértice no cabe un CNAME, y porque el nombre del NLB solo publica los nodos con destinos sanos: una sola IP en los dos ajustes. Un A con esa IP copiada se rompería si el pod de Envoy cambiara de zona.
- **`EvaluateTargetHealth` en `false`, como decisión:**
  - con un registro de política simple no tiene efecto: Route 53 responde con el registro esté sano o no su destino («Values specific for simple alias records», guía de Route 53);
  - en `true` sugeriría una conmutación por salud que no existe. Solo actúa cuando hay otro registro al que desviar: políticas failover, weighted, latency o geolocation;
  - la salud ya la filtra el NLB, con el nombre que publica;
  - `true` tendría sentido en una conmutación automática: un par failover, con Azure de primario y una comprobación de salud, y el ALIAS de secundario. Es otro diseño. Quita al operador de t5, y obliga a cambiar el registro de Azure, que está en la congelación de `ciclo-automatizado`.

## R. Contraste (fuera de la medición)
Con los dos entornos en pie: lee todas las filas del sondeo en la base de origen y en RDS.
```bash
bash $RAIZ/scripts/recuperacion/contrastar-sondeo.sh 2>&1 | tee $TRABAJO/contraste.txt; echo "código $?"
```
- **Comprobar:** código `0` y `CONTRASTE: válido`, con las filas no recuperadas, las dos pérdidas y su diferencia desglosada.
- **Si falla,** cada línea dice qué exigencia no se cumple, por ejemplo la parada o la frontera.

## D. Destrucción (fuera de la medición)
**D.1 AWS:**
```bash
gh workflow run recuperacion.yml -f accion=destruir -f ejecucion=$EJECUCION
sleep 10; export RUN_DESTRUIR=$(gh run list --workflow recuperacion.yml -L 1 --json databaseId -q '.[0].databaseId')
gh run watch $RUN_DESTRUIR --exit-status
```
- **Comprobar:** termina en `success`, con `D3 fin`. Es el criterio de «no queda nada» de `scripts/recuperacion/comprobar-residuos.sh`: ningún servicio de AWS en la parte 3 del inventario, cada fila de AWS de la parte 2 confirmada como inexistente en su API y DB_HOST borrado.
- **Si D3 no lo confirma** tras sus 20 intentos, el último `residuos-<ejecución>-<intento>-residuos.tsv` del artefacto dice qué queda o qué no se pudo comprobar.
- **Si falla antes, en D2 o en «Preparar la destrucción»,** ver el apartado siguiente.

### Si la destrucción de AWS se atasca
Tres causas, en este orden. Las dos primeras las resuelven solos los dos barridos de `cluster.tf` (`barrido.sh`). Este apartado es para cuando un barrido falla, o para una destrucción sin ellos. El log de D2 dice en cuál se paró: el último recurso con `Still destroying…`, o la línea `BARRIDO (…): ERROR` del barrido.
```bash
export VPC=$(aws ec2 describe-vpcs --filters Name=tag:entorno,Values=recuperacion Name=tag:ejecucion,Values=$EJECUCION \
  --query 'Vpcs[0].VpcId' --output text)
```

**1. Interfaces de red huérfanas.**
- **Síntoma:** la subred no se borra. D2 sigue en `aws_subnet.cluster[…]: Still destroying…` hasta que, a los 20 min, `DeleteSubnet` da `DependencyViolation`. O el barrido de interfaces falla con «quedan interfaces del CNI».
- **Qué mirar:** las interfaces de la VPC, con su estado, su descripción y su instancia.
  ```bash
  aws ec2 describe-network-interfaces --filters Name=vpc-id,Values=$VPC \
    --query 'NetworkInterfaces[].[NetworkInterfaceId,Status,Description,Attachment.InstanceId]' --output text
  ```
- **Qué hacer:**
  - `available` con la descripción `aws-K8S-<instancia>`: la dejó el CNI de los nodos y no tiene dueño. Se borra con `aws ec2 delete-network-interface --network-interface-id <id>`. El CNI crea varias por nodo, así que puede haber más de una.
  - `in-use`: tiene dueño y no se borra. Hay que buscarlo por la descripción:
    - `aws-K8S-…`: es de un nodo que está terminando, y EC2 la borra con él;
    - `ELB net/…`: es el NLB del proxy, que se quedó porque el clúster se borró con el Service todavía en pie. Se borra el balanceador; sus interfaces se van con él:
      ```bash
      aws elbv2 describe-load-balancers --query "LoadBalancers[?VpcId=='$VPC'].LoadBalancerArn" --output text
      aws elbv2 delete-load-balancer --load-balancer-arn <arn>
      ```
    - `Amazon EKS …`: son las del plano de control, y las borra EKS con el clúster.

**2. Grupos de seguridad.**
- **Síntoma:** la VPC no se borra aunque ya no queden subredes ni interfaces. D2 sigue en `aws_vpc.entorno: Still destroying…` y `DeleteVpc` da `DependencyViolation`. O el barrido del grupo falla con «quedan grupos de seguridad de EKS», y debajo lo que lo retiene.
- **Qué mirar:** los grupos de la VPC distintos del predeterminado y, para cada uno, quién lo usa y quién lo nombra en sus reglas.
  ```bash
  aws ec2 describe-security-groups --filters Name=vpc-id,Values=$VPC \
    --query "SecurityGroups[?GroupName!='default'].[GroupId,GroupName]" --output text
  aws ec2 describe-network-interfaces --filters Name=group-id,Values=<grupo> --query 'NetworkInterfaces[].NetworkInterfaceId' --output text
  aws ec2 describe-security-groups --filters Name=ip-permission.group-id,Values=<grupo> --query 'SecurityGroups[].GroupId' --output text
  ```
- **Qué hacer:**
  - **`eks-cluster-sg-eks-tfm-unir-recuperacion-<número>`** lo crea EKS con el clúster y lo borra al borrarlo, pero solo lo intenta unos minutos. Si en ese rato lo retenía una interfaz huérfana, lo deja.
  - **Un grupo sin nada que lo use ni lo nombre** puede haberlo retenido una interfaz que ya no existe, porque EKS no vuelve a intentarlo. Se borra con `aws ec2 delete-security-group --group-id <grupo>`.
  - **Si lo usa una interfaz,** primero la causa 1. **Si lo nombra otro grupo,** primero ese.

**3. Relanzar después de una destrucción a medias.**
- **Lo normal:** con lo anterior resuelto, se relanza D.1 con la misma orden.
  - «Preparar la destrucción» acepta un estado a medias. Comprueba la etiqueta `ejecucion` de cualquier recurso que quede, no solo la de la VPC. Si el clúster ya no está, no monta el kubeconfig y avisa: «El clúster ya no está en el estado (destrucción a medias): se sigue en D2».
  - Las marcas `D2` y `D3` del relanzamiento quedan en el mismo artefacto, junto a las de la destrucción anterior.
- **Se termina desde la terminal** si «Preparar» se para con «ninguno lleva la etiqueta ejecucion», o con «La aplicación tiene estado y el clúster ya no está»:
  - **Con la aplicación sin clúster:** sus objetos desaparecieron con el clúster. Si no queda el NLB (causa 1), se quita su estado:
    ```bash
    cd $RAIZ/terraform/recuperacion/aws/aplicacion && terraform init -reconfigure -backend-config=backend.hcl
    terraform state list | xargs -r terraform state rm
    ```
  - **La infraestructura,** con las variables de la sesión de la ejecución:
    ```bash
    cd $RAIZ/terraform/recuperacion/aws/infraestructura && terraform init -reconfigure -backend-config=backend.hcl
    export TF_VAR_bucket_estado_aws=$(sed -n 's/^bucket *= *"\([^"]*\)".*/\1/p' backend.hcl) TF_VAR_ejecucion=$EJECUCION
    terraform destroy
    ```
- **Al final, siempre:** la comprobación de residuos, que es el criterio de D3.
  ```bash
  SALIDA=$TRABAJO/residuos-final bash $RAIZ/scripts/recuperacion/comprobar-residuos.sh
  ```
  Termina con `0`.

**D.2 Origen,** siempre con `sin_refresco`, por la consecuencia del paso 1:
```bash
gh workflow run infraestructura.yml -f accion=destruir -f entorno=prod -f ejecucion=$EJECUCION -f sin_refresco=true
sleep 10; export RUN_ORIGEN_D=$(gh run list --workflow infraestructura.yml -L 1 --json databaseId -q '.[0].databaseId')
gh run watch $RUN_ORIGEN_D
```
- **Resultado esperado: termina en fallo, en «11. Inventario final» (`abortada 11 inventario`).** Su inventario exige que no quede ningún recurso fuera de la capa base en ninguna de las dos nubes, y la API de etiquetado de AWS conserva durante horas entradas de la recuperación ya borradas. Las dos destrucciones de Azure sí terminan; lo que se salta es la verificación de su paso 11, que se hace a mano:
  ```bash
  az group exists -n rg-tfm-unir-prod                                                          # false
  az appconfig kv list -n $APPCS --key DB_HOST --label prod --auth-mode login --query '[].key' -o tsv   # vacío
  terraform -chdir=$RAIZ/terraform/entorno/azure/infraestructura/prod state list               # vacío
  aws route53 list-resource-record-sets --hosted-zone-id $(terraform -chdir=$RAIZ/terraform/base/aws output -raw zona_dns_id) --output json \
    | jq -r --arg n "${HOST_PUBLICO,,}." '.ResourceRecordSets[] | select(.Name == $n and .Type == "A") | "A \(.AliasTarget.DNSName // (.ResourceRecords | map(.Value) | join(",")))"'   # vacío
  ```
- **El registro A del nombre de prod:**
  - lo borra la destrucción de la aplicación del origen, y `inventario-recursos.sh` no mira los registros de Route 53;
  - si Route 53 rechaza ese borrado con `InvalidChangeBatch`, el proveedor de AWS da el destroy por bueno (`internal/service/route53/record.go:784-786`, en la versión 6.74.0 de `terraform/entorno/azure/aplicacion/prod/.terraform.lock.hcl`). El destroy termina sin error y el registro queda. Por eso se comprueba aquí;
  - el nombre de prod es el vértice de la zona, donde siempre están `NS` y `SOA`: la consulta filtra por el tipo `A`.
- **Si sale una línea `A …`:** el registro quedó. Se borra con sus valores actuales, como lo haría el proveedor, y se repite la comprobación:
  ```bash
  Z=$(terraform -chdir=$RAIZ/terraform/base/aws output -raw zona_dns_id)
  aws route53 list-resource-record-sets --hosted-zone-id $Z --output json \
    | jq --arg n "${HOST_PUBLICO,,}." '{Changes: [.ResourceRecordSets[] | select(.Name == $n and .Type == "A") | {Action: "DELETE", ResourceRecordSet: .}]}' > $TRABAJO/borrar-registro.json
  aws route53 change-resource-record-sets --hosted-zone-id $Z --change-batch file://$TRABAJO/borrar-registro.json
  ```
- **Si falla en otro paso,** no es el resultado esperado: el log del job dice cuál.

## Registro de la sesión
```bash
gh run download $RUN_DESTRUIR -n recuperacion-$EJECUCION -D $TRABAJO/recuperacion
gh run download $RUN_ORIGEN_D -n mediciones-$EJECUCION -D $TRABAJO/origen
sort -u $TRABAJO/marcas.tsv $TRABAJO/recuperacion/$EJECUCION/marcas.tsv > $TRABAJO/marcas-sesion.tsv
```
- El artefacto de cada destrucción contiene también el de su creación o su recuperación.
- **`marcas-sesion.tsv`** junta las marcas de la terminal y las del workflow en orden de hora. La línea `1 fin` está en las dos, idéntica, y queda una.
- **Comprobar:** en `marcas-sesion.tsv` hay una sola línea de cada una de `t0`, `1 fin`, `6 fin`, `7 fin` y `10 fin`, y ninguna `abortada`.
