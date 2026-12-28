# Aplicación en el clúster: renderiza el overlay común con la capa de AWS (../kustomize/) y aplica
# cada objeto con su propio recurso, en el orden de Azure:
#   1. namespace y el resto de objetos (ServiceAccount, ConfigMap, Services, Gateway, HTTPRoutes);
#   2. Job de migraciones, y Terraform espera a que termine. Los datos ya están restaurados en RDS:
#      la restauración es un paso propio antes de este apply;
#   3. Deployments, cuando el Job ya terminó.
# El certificado se pide en cuanto existen los emisores: con DNS-01 no espera al registro DNS.

# ---- Renderizado ----
# Se ejecuta en cada plan; si cambia un valor, cambia el objeto que lo usa.
data "external" "manifiestos" {
  program = ["bash", "${local.ruta_recuperacion}/kustomize/renderizar.sh"]
  query = {
    ruta_k8s  = "${local.raiz_repositorio}/k8s"
    ruta_capa = "${local.ruta_recuperacion}/kustomize"
    marcadores = jsonencode({
      # Marcadores del overlay común. Los de Azure no tienen valor en AWS: la rama recuperacion de
      # config.py no los lee, y la capa de AWS sustituye las imágenes del ACR por las de ECR
      "<entorno>"                    = var.entorno
      "<acr_servidor>"               = "registro-de-azure"
      "<sha-del-commit>"             = var.tag_imagenes
      "<key_vault_uri>"              = "no-aplica-en-aws"
      "<app_configuration_endpoint>" = "no-aplica-en-aws"
      "<client-id>"                  = "no-aplica-en-aws"
      "<host>"                       = local.host_publico
      "<emisor>"                     = var.emisor_certificado
      # Marcadores de la capa de AWS
      "<ecr_backend>"        = local.base.ecr_repositorios["backend"]
      "<ecr_frontend>"       = local.base.ecr_repositorios["frontend"]
      "<region>"             = local.infra.region
      "<prefijo_secretos>"   = "${var.proyecto}/${var.entorno}"
      "<prefijo_parametros>" = local.base.prefijo_parametros
    })
  }
}

data "kubectl_file_documents" "manifiestos" {
  content = data.external.manifiestos.result.manifiestos
}

locals {
  # Un documento por objeto, con clave <tipo>/<nombre> (todos están en el namespace del overlay)
  documentos = {
    for d in data.kubectl_file_documents.manifiestos.documents :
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

# ---- 1. Namespace y objetos sin orden propio ----
# Todos dependen del namespace, y con él de la GatewayClass y de los emisores
resource "kubectl_manifest" "namespace" {
  for_each  = local.namespaces
  yaml_body = each.value
  # Al destruir, espera a que el namespace y todo su contenido desaparezcan
  wait = true

  depends_on = [kubectl_manifest.gatewayclass, kubectl_manifest.emisor]
}

resource "kubectl_manifest" "objeto" {
  for_each  = local.resto
  yaml_body = each.value

  depends_on = [kubectl_manifest.namespace]
}

# Envoy Gateway crea el proxy y su Service LoadBalancer, y el controlador de servicios de EKS el NLB.
# En AWS la dirección del Gateway es el nombre del NLB, no una IP.
resource "kubectl_manifest" "gateway" {
  for_each  = local.gateways
  yaml_body = each.value
  # Al destruir, espera a que el objeto desaparezca (el controlador borra entonces el proxy)
  wait = true

  wait_for {
    field {
      key        = "status.addresses.0.value"
      value      = "^[a-z0-9.-]+\\.amazonaws\\.com$"
      value_type = "regex"
    }
  }

  timeouts {
    create = "10m"
  }

  depends_on = [kubectl_manifest.namespace, terraform_data.espera_balanceador]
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

# ---- 2. Job de migraciones ----
# La plantilla de un Job no admite cambios: force_new lo borra y lo vuelve a crear. Con los datos
# restaurados, las migraciones ya están aplicadas y el Job termina sin cambiar nada.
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

  depends_on = [kubectl_manifest.objeto]
}

# ---- 3. Deployments ----
# Después del Job: con un esquema incompleto los pods estarían Ready y la API devolvería errores 500
resource "kubectl_manifest" "deployment" {
  for_each  = local.deployments
  yaml_body = each.value

  timeouts {
    create = "10m"
    update = "10m"
  }

  depends_on = [kubectl_manifest.job]
}

# ---- Certificado ----
# cert-manager resuelve el desafío DNS-01 en Route 53 con su identidad de pod y guarda el certificado
# en el Secret que usa el listener https del Gateway. Ready: emitido.
resource "kubectl_manifest" "certificado" {
  yaml_body = data.external.manifiestos.result.certificado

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

  depends_on = [kubectl_manifest.namespace, kubectl_manifest.emisor]
}
