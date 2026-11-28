# Publicación de la aplicación: registro A en Route 53, certificado y criterio de respuesta.
#   registro A -> certificado -> GET https://<host>/api/v1/muscle-groups/
#
# No hay una espera activa de DNS. aws_route53_record no termina hasta que
# Route 53 confirma el cambio en sus servidores (INSYNC), y el certificado se pide después: nadie
# consulta el nombre antes de que exista el registro. Lo que queda de propagación lo cubre la
# comprobación previa de cert-manager, que no pide la validación a Let's Encrypt hasta que la URL
# del desafío responde desde el clúster.

terraform {
  required_providers {
    aws     = { source = "hashicorp/aws" }
    kubectl = { source = "alekc/kubectl" }
    http    = { source = "hashicorp/http" }
  }
}

# ---- Registro A ----
# allow_overwrite: sustituye un registro que haya quedado de una
# ejecución anterior. A partir de aquí el registro está en el estado y lo borra el destroy.
resource "aws_route53_record" "host" {
  zone_id         = var.zona_dns_id
  name            = var.host
  type            = "A"
  ttl             = var.ttl
  records         = [var.ip]
  allow_overwrite = true
}

# ---- Certificado ----
# cert-manager resuelve el desafío HTTP-01 en el listener http del Gateway y guarda el certificado
# en el Secret que usa el listener https. 
resource "kubectl_manifest" "certificado" {
  yaml_body = var.certificado

  wait_for {
    condition {
      type   = "Ready"
      status = "True"
    }
  }

  timeouts {
    create = "15m"
    update = "15m"
  }

  depends_on = [aws_route53_record.host]
}

# ---- Criterio de respuesta ----
locals {
  # Mismo criterio que el jq del runbook: exercise_count por nombre de grupo muscular. La
  # referencia la elige la composición (respaldo de S3 o db/conteos.json); aquí siempre se compara.
  conteos_referencia = { for g in jsondecode(var.conteos_referencia) : g.name => g.exercise_count }
}

# Se lee desde quien ejecuta. La primera consulta del nombre ocurre
# aquí, con el registro ya creado; los reintentos cubren lo que tarde en resolver en local.
# En los planes posteriores también se consulta, sin cambiar nada.
data "http" "criterio" {
  url = "https://${var.host}/api/v1/muscle-groups/"
  # Con letsencrypt-staging el certificado no es de confianza (el -k del recorrido A)
  insecure = !var.verificar_certificado

  request_headers = {
    Accept = "application/json"
  }

  retry {
    attempts     = 20
    min_delay_ms = 5000
    max_delay_ms = 30000
  }

  lifecycle {
    postcondition {
      condition     = self.status_code == 200
      error_message = "GET https://${var.host}/api/v1/muscle-groups/ no devolvió 200."
    }
    postcondition {
      condition = try(
        { for g in jsondecode(self.response_body) : g.name => g.exercise_count } == local.conteos_referencia,
        false
      )
      error_message = "Los exercise_count no coinciden con los conteos de referencia."
    }
  }

  depends_on = [kubectl_manifest.certificado]
}
