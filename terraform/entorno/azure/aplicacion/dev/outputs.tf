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

# Valores de sesión (TF_VAR_*) con que se aplicó por última vez. Los workflows los leen para
# destruir y para desplegar otra etiqueta sin cambiar el resto: un emisor o unos VersionId
# distintos de los aplicados volverían a emitir el certificado o a crear la restauración.
output "valores_sesion" {
  description = "Etiqueta de las imágenes, emisor y VersionId con que se aplicó la configuración"
  value = {
    tag_imagenes       = var.tag_imagenes
    emisor_certificado = var.emisor_certificado
    respaldo_version   = var.respaldo_version
    conteos_version    = var.conteos_version
  }
}
