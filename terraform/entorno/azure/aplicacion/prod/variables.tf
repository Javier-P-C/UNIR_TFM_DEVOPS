# Los valores del entorno están en terraform.tfvars; el código de este directorio es el mismo en
# todos los entornos. Los de la sesión y la cuenta se pasan aparte, con TF_VAR_<nombre>:
# suscripcion_id, cuenta_estado, bucket_estado_aws, tag_imagenes, emisor_certificado y, al
# restaurar, respaldo_version y conteos_version.

# ---- Sesión y cuenta (fuera de terraform.tfvars) ----
variable "suscripcion_id" {
  type = string
}

variable "cuenta_estado" {
  type        = string
  description = "Cuenta de almacenamiento del estado remoto en Azure (creada en el arranque); la misma de backend.hcl"
}

variable "bucket_estado_aws" {
  type        = string
  description = "Bucket del estado remoto de la capa base de AWS; el mismo de terraform/base/aws/backend.hcl"
}

variable "tag_imagenes" {
  type        = string
  description = "Etiqueta de las imágenes del ACR: commit corto del que salen (requisito P3 del runbook de la línea base)"
}

variable "emisor_certificado" {
  type        = string
  description = "ClusterIssuer del certificado: letsencrypt-staging para depurar, letsencrypt-prod en las repeticiones medidas"
  validation {
    condition     = contains(["letsencrypt-staging", "letsencrypt-prod"], var.emisor_certificado)
    error_message = "emisor_certificado debe ser letsencrypt-staging o letsencrypt-prod."
  }
}

variable "respaldo_version" {
  type        = string
  default     = null
  description = "VersionId en S3 del respaldo que se restaura. Obligatorio si datos = \"respaldo\""
  validation {
    condition     = var.datos != "respaldo" || var.respaldo_version != null
    error_message = "Con datos = \"respaldo\" hay que indicar respaldo_version."
  }
}

variable "conteos_version" {
  type        = string
  default     = null
  description = "VersionId en S3 de los conteos de referencia del criterio de respuesta. Obligatorio si datos = \"respaldo\""
  validation {
    condition     = var.datos != "respaldo" || var.conteos_version != null
    error_message = "Con datos = \"respaldo\" hay que indicar conteos_version."
  }
}

# ---- Estados remotos ----
variable "rg_estado" {
  type    = string
  default = "rg-tfm-unir-estado"
}

variable "contenedor_estado" {
  type    = string
  default = "tfstate"
}

variable "clave_estado_base" {
  type    = string
  default = "base-azure.tfstate"
}

variable "clave_estado_base_aws" {
  type    = string
  default = "base-aws.tfstate"
}

variable "region_aws" {
  type        = string
  default     = "us-east-1"
  description = "Región del estado de la capa base de AWS y del bucket de respaldos"
}

# ---- Entorno ----
variable "proyecto" {
  type    = string
  default = "tfm-unir"
}

# Sin lista de valores válidos: el código no contiene los nombres de los entornos. Elige el estado
# de infraestructura que se lee (entorno-<entorno>-infraestructura.tfstate), la etiqueta de App
# Configuration y el marcador <entorno> del overlay.
variable "entorno" {
  type        = string
  description = "Clave del entorno: estado de infraestructura, etiqueta en App Configuration y ENV del backend"
}

# ---- Controladores del clúster ----
variable "version_envoy_gateway" {
  type = string
}

variable "version_cert_manager" {
  type = string
}

# ---- Datos ----
variable "datos" {
  type        = string
  description = "respaldo: restaura el respaldo de S3 y lo compara con sus conteos. catalogo: carga db/seed_data.sql en la base vacía y lo compara con db/conteos.json"
  validation {
    condition     = contains(["respaldo", "catalogo"], var.datos)
    error_message = "datos debe ser respaldo o catalogo."
  }
}

variable "respaldo_clave" {
  type        = string
  default     = null
  description = "Clave en S3 del respaldo (datos = \"respaldo\")"
}

variable "conteos_clave" {
  type        = string
  default     = null
  description = "Clave en S3 de los conteos de referencia (datos = \"respaldo\")"
}

variable "imagen_cliente_postgresql" {
  type        = string
  description = "Imagen de los pods que restauran el respaldo o cargan el catálogo; misma versión mayor que el servidor"
}

# ---- Publicación ----
variable "ttl_dns" {
  type        = number
  description = "TTL del registro A, en segundos: corto, para que la IP de la repetición anterior caduque pronto"
}
