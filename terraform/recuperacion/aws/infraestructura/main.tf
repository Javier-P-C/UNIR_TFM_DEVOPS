# Infraestructura de la recuperación en AWS: red, clúster EKS, base de datos RDS e identidades de
# pod. Se crea y se destruye entera en cada recuperación; no lleva prevent_destroy.
#
# Lee la capa base de AWS con terraform_remote_state y no la modifica: solo escribe el parámetro
# DB_HOST bajo su prefijo, que se destruye con este estado. No lee nada de Azure: la recuperación
# no puede depender de él.
#
# Archivos: red.tf, cluster.tf, base-datos.tf, identidades.tf y outputs.tf.

provider "aws" {
  region = var.region
  default_tags {
    tags = local.etiquetas
  }
}

# ---- Capa base ----
data "terraform_remote_state" "base_aws" {
  backend = "s3"
  config = {
    bucket = var.bucket_estado_aws
    key    = var.clave_estado_base_aws
    region = var.region
  }
}

# Quien aplica, como ARN de usuario o de rol (no de sesión): administrador del clúster
data "aws_caller_identity" "actual" {}
data "aws_iam_session_context" "actual" {
  arn = data.aws_caller_identity.actual.arn
}

data "aws_availability_zones" "disponibles" {
  state            = "available"
  exclude_zone_ids = var.zonas_excluidas
}

locals {
  base   = data.terraform_remote_state.base_aws.outputs
  nombre = "${var.proyecto}-${var.entorno}"
  etiquetas = {
    proyecto  = var.proyecto
    entorno   = var.etiqueta_entorno
    ejecucion = var.ejecucion
  }

  # Las dos primeras zonas por orden alfabético, sin las excluidas
  zonas = slice(sort(data.aws_availability_zones.disponibles.names), 0, 2)

  # Administradores del clúster: quien aplica y la identidad de GitHub Actions de la capa base, para
  # que el workflow y la terminal puedan seguir con la aplicación aunque el otro haya creado el clúster
  administradores = toset([data.aws_iam_session_context.actual.issuer_arn, local.base.rol_github_arn])
}
