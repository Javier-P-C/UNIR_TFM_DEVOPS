output "gateway_ip" {
  description = "IP pública del Gateway (Service LoadBalancer de Envoy Gateway): valor del registro A"
  value       = one([for g in data.kubernetes_resource.gateway : g.object.status.addresses[0].value])
}

output "certificado" {
  description = "certificado.yaml del overlay con los marcadores sustituidos; vacío si no tiene"
  value       = data.external.overlay.result.certificado
}
