# Los valores del entorno están en terraform.tfvars. Los de la sesión se pasan aparte, con
# TF_VAR_<nombre>: bucket_estado_aws, ejecucion, tag_imagenes, emisor_certificado, conteos_clave
# y conteos_version.

# ---- Sesión ----
variable "bucket_estado_aws" {
  type        = string
  description = "Bucket de los estados remotos de AWS: la capa base y la infraestructura de la recuperación"
}

variable "ejecucion" {
  type        = string
  description = "Identificador de la ejecución: etiqueta ejecucion del balanceador del Gateway"
}

variable "tag_imagenes" {
  type        = string
  description = "Etiqueta de las imágenes en ECR (replicadas del ACR con el mismo digest)"
}

variable "emisor_certificado" {
  type        = string
  description = "ClusterIssuer del certificado: letsencrypt-staging en los ajustes, letsencrypt-prod en las ejecuciones medidas"
  validation {
    condition     = contains(["letsencrypt-staging", "letsencrypt-prod"], var.emisor_certificado)
    error_message = "emisor_certificado debe ser letsencrypt-staging o letsencrypt-prod."
  }
}

variable "conteos_clave" {
  type        = string
  description = "Clave en el bucket de respaldos de los conteos guardados con el respaldo que se restauró"
}

variable "conteos_version" {
  type        = string
  description = "VersionId en S3 de esos conteos: la referencia de la verificación funcional"
}

# ---- Estados remotos ----
variable "clave_estado_base_aws" {
  type    = string
  default = "base-aws.tfstate"
}

variable "clave_estado_infraestructura" {
  type    = string
  default = "recuperacion-infraestructura.tfstate"
}

# ---- Entorno ----
variable "proyecto" {
  type    = string
  default = "tfm-unir"
}

variable "entorno" {
  type        = string
  description = "Clave del entorno: ENV del backend y prefijo de sus secretos"
}

variable "etiqueta_entorno" {
  type        = string
  description = "Etiqueta entorno del balanceador del Gateway, la de la infraestructura"
}

variable "region" {
  type        = string
  description = "Región de la recuperación y de los estados remotos"
}

# ---- Controladores del clúster ----
variable "version_envoy_gateway" {
  type = string
}

variable "version_cert_manager" {
  type = string
}
