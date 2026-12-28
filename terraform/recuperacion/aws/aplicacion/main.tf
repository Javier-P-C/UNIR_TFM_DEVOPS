# Aplicación de la recuperación en AWS: controladores del clúster, emisores DNS-01, manifiestos de
# la aplicación y certificado. Lee la infraestructura de la recuperación y la capa base de AWS con
# terraform_remote_state; ninguna de las dos lee esta. Se destruye antes que la infraestructura.
#
# Diferencias con la aplicación de Azure, por la recuperación:
#   - no crea el registro DNS: la conmutación del tráfico es un paso aparte, fuera de Terraform;
#   - no lleva el criterio de respuesta por HTTP, que necesitaría el nombre apuntando aquí. La
#     verificación es scripts/verificar-funcional.sh --resolver, contra el balanceador (salidas url,
#     balanceador y conteos);
#   - no restaura los datos: la restauración es un paso propio antes de este apply.
#
# Archivos: controladores.tf, aplicacion.tf y outputs.tf.

provider "aws" {
  region = var.region
}

# Los tres proveedores del clúster piden un token con aws eks get-token en cada llamada, así que no
# caduca en un apply largo. Necesitan la CLI de AWS con sesión en quien ejecuta.
provider "kubernetes" {
  host                   = local.infra.cluster_endpoint
  cluster_ca_certificate = base64decode(local.infra.cluster_certificado_ca)
  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = local.argumentos_token
  }
}

provider "helm" {
  kubernetes = {
    host                   = local.infra.cluster_endpoint
    cluster_ca_certificate = base64decode(local.infra.cluster_certificado_ca)
    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = local.argumentos_token
    }
  }
}

provider "kubectl" {
  host                   = local.infra.cluster_endpoint
  cluster_ca_certificate = base64decode(local.infra.cluster_certificado_ca)
  load_config_file       = false
  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = local.argumentos_token
  }
  # Reintenta si el webhook de cert-manager todavía no responde al crear los emisores
  apply_retry_count = 5
}

# ---- Estados remotos ----
data "terraform_remote_state" "infraestructura" {
  backend = "s3"
  config = {
    bucket = var.bucket_estado_aws
    key    = var.clave_estado_infraestructura
    region = var.region
  }
}

data "terraform_remote_state" "base_aws" {
  backend = "s3"
  config = {
    bucket = var.bucket_estado_aws
    key    = var.clave_estado_base_aws
    region = var.region
  }
}

locals {
  infra = data.terraform_remote_state.infraestructura.outputs
  base  = data.terraform_remote_state.base_aws.outputs

  argumentos_token = ["eks", "get-token", "--cluster-name", local.infra.cluster_nombre, "--region", local.infra.region]

  # Raíz del repositorio: los manifiestos de k8s/
  raiz_repositorio  = abspath("${path.root}/../../../..")
  ruta_recuperacion = abspath("${path.root}/..")

  # CORS_ALLOWED_ORIGINS sin el esquema: el nombre de prod, con el que responde la recuperación
  host_publico = trimprefix(data.aws_ssm_parameter.cors.insecure_value, "https://")
}

# ---- Nombre de host público ----
data "aws_ssm_parameter" "cors" {
  name = "${local.base.prefijo_parametros}/CORS_ALLOWED_ORIGINS"
}

# ---- Conteos de referencia de la verificación funcional ----
# Los que se guardaron en S3 junto al respaldo que se restauró, fijados por su VersionId
data "aws_s3_object" "conteos" {
  bucket     = local.base.bucket_respaldos
  key        = var.conteos_clave
  version_id = var.conteos_version
}
