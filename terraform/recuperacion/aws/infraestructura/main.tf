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

data "aws_availability_zones" "disponibles" {
  state            = "available"
  exclude_zone_ids = var.zonas_excluidas
}

locals {
  base   = data.terraform_remote_state.base_aws.outputs
  nombre = "${var.proyecto}-${var.entorno}"
  # El clúster y el barrido de su grupo de seguridad, que no puede tomarlo del clúster (cluster.tf)
  cluster_nombre = "eks-${local.nombre}"
  etiquetas = {
    proyecto  = var.proyecto
    entorno   = var.etiqueta_entorno
    ejecucion = var.ejecucion
  }

  # Las dos primeras zonas por orden alfabético, sin las excluidas
  zonas = slice(sort(data.aws_availability_zones.disponibles.names), 0, 2)

  # Administradores del clúster, fijos y no según quién aplique: el usuario de la terminal y el rol
  # de GitHub Actions, los dos de la capa base. Cualquiera puede seguir con lo que creó el otro
  administradores = {
    terminal = local.base.administrador_cluster_arn
    github   = local.base.rol_github_arn
  }
}
