# Los valores del entorno están en terraform.tfvars. Los de la sesión se pasan aparte, con
# TF_VAR_<nombre>: bucket_estado_aws y ejecucion.

# ---- Sesión ----
variable "bucket_estado_aws" {
  type        = string
  description = "Bucket del estado remoto de la capa base de AWS; el mismo de backend.hcl"
}

variable "ejecucion" {
  type        = string
  description = "Identificador de la ejecución: etiqueta ejecucion de todos los recursos"
}

# ---- Estado remoto de la capa base ----
variable "clave_estado_base_aws" {
  type    = string
  default = "base-aws.tfstate"
}

# ---- Entorno ----
variable "proyecto" {
  type    = string
  default = "tfm-unir"
}

variable "entorno" {
  type        = string
  description = "Clave del entorno: parte de los nombres de los recursos"
}

variable "etiqueta_entorno" {
  type        = string
  description = "Etiqueta entorno de todos los recursos, la que busca el inventario"
}

variable "region" {
  type        = string
  description = "Región de la recuperación, la de la capa base de AWS"
}

# ---- Red ----
variable "espacio_direcciones" {
  type        = string
  description = "Rango de la VPC"
}

variable "subredes" {
  type = object({
    cluster    = list(string)
    base_datos = list(string)
    publicas   = list(string)
  })
  description = "Prefijos de las subredes, uno por zona: las del clúster (con salida por NAT), las de la base (sin salida) y las públicas (balanceador y NAT)"
  validation {
    condition     = length(var.subredes.cluster) == 2 && length(var.subredes.base_datos) == 2 && length(var.subredes.publicas) == 2
    error_message = "Cada tipo de subred necesita dos prefijos, uno por zona."
  }
}

variable "zonas_excluidas" {
  type        = list(string)
  default     = []
  description = "Ids de zona (no nombres) en que EKS no puede crear el plano de control"
}

# ---- Clúster ----
variable "version_kubernetes" {
  type        = string
  description = "Versión menor de Kubernetes del clúster, con soporte estándar en EKS"
}

variable "nodos" {
  type = object({
    cantidad = number
    tipo     = string
    disco_gb = number
  })
  description = "Grupo de nodos administrado: cantidad fija, tipo de instancia y disco de cada nodo"
}

variable "red_servicios" {
  type        = string
  description = "Rango de los Service de Kubernetes, fuera de la VPC"
}

# ---- Base de datos ----
variable "version_postgresql" {
  type        = string
  description = "Versión mayor de PostgreSQL. RDS elige la menor y queda en la salida versiones"
}

variable "clase_postgresql" {
  type = string
}

variable "almacenamiento_postgresql_gb" {
  type = number
}

variable "retencion_respaldos_dias" {
  type = number
}

# ---- Identidades de pod (EKS Pod Identity) ----
variable "service_account_backend" {
  type        = object({ namespace = string, nombre = string })
  description = "ServiceAccount del backend y del Job de migraciones: lee los secretos y los parámetros de la recuperación"
}

variable "service_account_cert_manager" {
  type        = object({ namespace = string, nombre = string })
  description = "ServiceAccount de cert-manager: crea el TXT del desafío DNS-01 en Route 53"
}
