# Aplicación en el clúster: renderiza el overlay de k8s/ y aplica cada objeto con su propio recurso:
#   1. namespace y el resto de objetos (ServiceAccount, ConfigMap, Services, Gateway, HTTPRoutes);
#   2. datos: restauración del respaldo (antes de migrar) o catálogo (después de migrar), datos.tf;
#   3. Job de migraciones, y Terraform espera a que termine;
#   4. Deployments, cuando el Job ya terminó.
#
# certificado.yaml no se aplica aquí: lo aplica el módulo de publicación después del registro DNS.

terraform {
  required_providers {
    external   = { source = "hashicorp/external" }
    kubectl    = { source = "alekc/kubectl" }
    kubernetes = { source = "hashicorp/kubernetes" }
  }
}

# ---- Renderizado ----
# Se ejecuta en cada plan; si cambia un valor, cambia el objeto que lo usa.
data "external" "overlay" {
  program = ["bash", "${path.module}/renderizar-overlay.sh"]
  query = {
    ruta_k8s   = var.ruta_k8s
    overlay    = var.overlay
    marcadores = jsonencode(var.marcadores)
  }
}

data "kubectl_file_documents" "overlay" {
  content = data.external.overlay.result.manifiestos
}

locals {
  # Un documento por objeto, con clave <tipo>/<nombre> (todos están en el namespace del overlay)
  documentos = {
    for d in data.kubectl_file_documents.overlay.documents :
    "${yamldecode(d).kind}/${yamldecode(d).metadata.name}" => d
  }
  tipo = { for k, d in local.documentos : k => split("/", k)[0] }

  namespaces  = { for k, d in local.documentos : k => d if local.tipo[k] == "Namespace" }
  gateways    = { for k, d in local.documentos : k => d if local.tipo[k] == "Gateway" }
  jobs        = { for k, d in local.documentos : k => d if local.tipo[k] == "Job" }
  deployments = { for k, d in local.documentos : k => d if local.tipo[k] == "Deployment" }
  resto = {
    for k, d in local.documentos : k => d
    if !contains(["Namespace", "Gateway", "Job", "Deployment"], local.tipo[k])
  }
}

# ---- 0. Controladores listos ----
# Dependencia con el módulo de controladores (CRD, GatewayClass y emisores). Va en un recurso, no
# en un depends_on del módulo, para que el renderizado de arriba se lea en el plan.
resource "terraform_data" "controladores" {
  input = var.controladores
}

# ---- 1. Namespace y objetos sin orden propio ----
# Todos los manifiestos dependen del namespace, y con él de los controladores
resource "kubectl_manifest" "namespace" {
  for_each  = local.namespaces
  yaml_body = each.value
  # Al destruir, espera a que el namespace y todo su contenido desaparezcan
  wait = true

  depends_on = [terraform_data.controladores]
}

resource "kubectl_manifest" "objeto" {
  for_each  = local.resto
  yaml_body = each.value

  depends_on = [kubectl_manifest.namespace]
}

# Envoy Gateway crea el proxy y su Service LoadBalancer; se espera a que el Gateway tenga IP
resource "kubectl_manifest" "gateway" {
  for_each  = local.gateways
  yaml_body = each.value
  # Al destruir, espera a que el objeto desaparezca (el controlador borra entonces el proxy)
  wait = true

  wait_for {
    field {
      key        = "status.addresses.0.value"
      value      = "^[0-9a-fA-F.:]+$"
      value_type = "regex"
    }
  }

  timeouts {
    create = "10m"
  }

  depends_on = [kubectl_manifest.namespace]
}

data "kubernetes_resource" "gateway" {
  for_each    = local.gateways
  api_version = yamldecode(each.value).apiVersion
  kind        = "Gateway"
  metadata {
    name      = yamldecode(each.value).metadata.name
    namespace = yamldecode(each.value).metadata.namespace
  }

  depends_on = [kubectl_manifest.gateway]
}

# ---- 3. Job de migraciones ----
# La plantilla de un Job no admite cambios: force_new lo borra y lo vuelve a crear, como el
# kubectl delete job del runbook. Si el Job falla, Terraform espera hasta el tiempo límite.
resource "kubectl_manifest" "job" {
  for_each  = local.jobs
  yaml_body = each.value
  force_new = true

  wait_for {
    condition {
      type   = "Complete"
      status = "True"
    }
  }

  timeouts {
    create = "15m"
    update = "15m"
  }

  depends_on = [kubectl_manifest.objeto, terraform_data.restauracion]
}

# ---- 4. Deployments ----
# Esperar al Job antes de desplegar: con un esquema incompleto los pods estarían Ready y la API
# devolvería errores 500. wait_for_rollout espera a que estén disponibles.
resource "kubectl_manifest" "deployment" {
  for_each  = local.deployments
  yaml_body = each.value

  timeouts {
    create = "10m"
    update = "10m"
  }

  depends_on = [kubectl_manifest.job, kubernetes_job_v1.catalogo]
}
