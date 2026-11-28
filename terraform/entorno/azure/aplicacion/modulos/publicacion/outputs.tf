output "url" {
  description = "URL pública de la aplicación"
  value       = "https://${aws_route53_record.host.fqdn}/"
}

output "conteos" {
  description = "exercise_count por grupo muscular que devolvió la API al terminar el apply"
  value       = { for g in jsondecode(data.http.criterio.response_body) : g.name => g.exercise_count }
}
