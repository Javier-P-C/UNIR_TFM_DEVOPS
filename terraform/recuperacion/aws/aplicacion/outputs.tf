# Contrato con la verificación funcional (scripts/verificar-funcional.sh --resolver), con la
# conmutación del tráfico y con el registro de la ejecución.

output "url" {
  description = "URL pública de la aplicación: el nombre de prod, con el que responde también la recuperación"
  value       = "https://${local.host_publico}/"
}

output "balanceador" {
  description = "Nombre del NLB del Gateway: la dirección de --resolver (resuelto a una IPv4) y el destino de la conmutación"
  value       = one([for g in data.kubernetes_resource.gateway : g.object.status.addresses[0].value])
}

output "conteos" {
  description = "exercise_count por grupo muscular guardado con el respaldo restaurado: la referencia de la verificación funcional"
  value       = { for g in jsondecode(data.aws_s3_object.conteos.body) : g.name => g.exercise_count }
}

# Valores de sesión (TF_VAR_*) con que se aplicó por última vez, como en Azure: para destruir y
# volver a aplicar con los mismos, sin emitir otro certificado
output "valores_sesion" {
  description = "Etiqueta de las imágenes, emisor y conteos con que se aplicó la configuración"
  value = {
    tag_imagenes       = var.tag_imagenes
    emisor_certificado = var.emisor_certificado
    conteos_clave      = var.conteos_clave
    conteos_version    = var.conteos_version
  }
}
