variable "controladores" {
  type        = any
  description = "Salida listo del módulo de controladores: los manifiestos se aplican después de ella y se destruyen antes"
}

variable "ruta_k8s" {
  type        = string
  description = "Carpeta k8s/ del repositorio (base y overlays)"
}

variable "overlay" {
  type        = string
  description = "Overlay de k8s/overlays que se renderiza"
}

variable "marcadores" {
  type        = map(string)
  description = "Valor de cada marcador <...> del overlay"
}

variable "datos" {
  type        = string
  description = "respaldo o catalogo (ver datos.tf)"
  validation {
    condition     = contains(["respaldo", "catalogo"], var.datos)
    error_message = "datos debe ser respaldo o catalogo."
  }
}

variable "respaldo" {
  type = object({
    bucket  = string
    clave   = string
    version = string
  })
  default     = null
  description = "Objeto de S3 que se restaura, fijado por su VersionId (datos = \"respaldo\")"
}

variable "ruta_catalogo" {
  type        = string
  description = "Script del catálogo (db/seed_data.sql), datos = \"catalogo\""
}

variable "base_datos" {
  type = object({
    host    = string
    puerto  = string
    usuario = string
    nombre  = string
  })
  description = "Servidor, usuario y base de la aplicación"
}

variable "secreto_base_datos" {
  type = object({
    namespace = string
    nombre    = string
    clave     = string
  })
  description = "Secret con la contraseña del usuario de la aplicación (lo crea la configuración de infraestructura)"
}

variable "imagen_cliente_postgresql" {
  type = string
}

variable "cluster" {
  type = object({
    suscripcion    = string
    grupo_recursos = string
    nombre         = string
  })
  description = "Clúster del entorno. La restauración obtiene su kubeconfig con az aks get-credentials"
}
