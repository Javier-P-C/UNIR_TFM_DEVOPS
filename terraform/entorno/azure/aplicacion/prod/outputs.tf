output "url" {
  description = "URL pública de la aplicación"
  value       = module.publicacion.url
}

output "gateway_ip" {
  description = "IP pública del Gateway a la que apunta el registro A"
  value       = module.aplicacion.gateway_ip
}

output "conteos" {
  description = "exercise_count por grupo muscular que devolvió la API al terminar el apply"
  value       = module.publicacion.conteos
}
