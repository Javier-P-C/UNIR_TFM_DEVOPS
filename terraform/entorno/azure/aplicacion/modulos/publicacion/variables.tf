variable "zona_dns_id" {
  type        = string
  description = "Zona de Route 53 del dominio (capa base de AWS)"
}

variable "host" {
  type        = string
  description = "Nombre de host público, sin esquema"
}

variable "ip" {
  type        = string
  description = "IP pública del Gateway"
}

variable "ttl" {
  type        = number
  description = "TTL del registro A, en segundos"
}

variable "certificado" {
  type        = string
  description = "Manifiesto del Certificate (certificado.yaml del overlay con los marcadores sustituidos)"
}

variable "verificar_certificado" {
  type        = bool
  description = "false con letsencrypt-staging, cuyo certificado no es de confianza"
}

variable "conteos_referencia" {
  type        = string
  description = "Conteos de referencia en JSON, con el formato de conteos.json: lista de {name, exercise_count}. El criterio los compara siempre"
}
