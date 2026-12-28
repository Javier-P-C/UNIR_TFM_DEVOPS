# Controladores del clúster: Envoy Gateway con su GatewayClass y cert-manager con sus emisores, con
# las mismas versiones y valores que en Azure. Los manifiestos propios de AWS (la GatewayClass con
# los parámetros del balanceador y los emisores DNS-01) están en ../manifiestos/, y sus marcadores se
# sustituyen aquí igual que en el runbook manual.

locals {
  namespace_envoy = "envoy-gateway-system"

  proxy_y_clase = replace(replace(replace(
    file("${local.ruta_recuperacion}/manifiestos/gatewayclass-envoyproxy.yaml"),
    "<proyecto>", var.proyecto),
    "<etiqueta_entorno>", var.etiqueta_entorno),
  "<ejecucion>", var.ejecucion)

  emisores = replace(
    file("${local.ruta_recuperacion}/manifiestos/clusterissuer-letsencrypt-dns01.yaml"),
    "<zona-dns-id>", local.base.zona_dns_id
  )
}

# ---- Envoy Gateway ----
# El chart instala también las CRD de Gateway API, que cert-manager necesita al arrancar
resource "helm_release" "envoy_gateway" {
  name             = "eg"
  chart            = "oci://docker.io/envoyproxy/gateway-helm"
  version          = var.version_envoy_gateway
  namespace        = local.namespace_envoy
  create_namespace = true
  wait             = true
  timeout          = 300
}

data "kubectl_file_documents" "proxy_y_clase" {
  content = local.proxy_y_clase
}

locals {
  documentos_proxy_y_clase = { for d in data.kubectl_file_documents.proxy_y_clase.documents : yamldecode(d).kind => d }
}

resource "kubectl_manifest" "proxy" {
  yaml_body  = local.documentos_proxy_y_clase["EnvoyProxy"]
  depends_on = [helm_release.envoy_gateway]
}

resource "kubectl_manifest" "gatewayclass" {
  yaml_body = local.documentos_proxy_y_clase["GatewayClass"]

  wait_for {
    condition {
      type   = "Accepted"
      status = "True"
    }
  }

  depends_on = [kubectl_manifest.proxy]
}

# Al destruir: espera a que Envoy Gateway borre el Service LoadBalancer del proxy, y con él el NLB,
# antes de desinstalarlo. Si el controlador se desinstalara antes, el Service quedaría en el clúster
# y su NLB en la VPC, que entonces no se podría borrar con la infraestructura.
#
# Un provisioner de destrucción solo puede usar self, así que la entrada guarda el clúster y el
# comando obtiene el kubeconfig con aws eks update-kubeconfig en un temporal propio.
resource "terraform_data" "espera_balanceador" {
  input = {
    region    = local.infra.region
    cluster   = local.infra.cluster_nombre
    namespace = local.namespace_envoy
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["bash", "-c"]
    environment = {
      REGION    = self.input.region
      CLUSTER   = self.input.cluster
      NAMESPACE = self.input.namespace
    }
    command = <<-EOT
      set -eu
      trabajo=$(mktemp -d)
      trap 'rm -rf "$trabajo"' EXIT
      kubeconfig="$trabajo/kubeconfig"
      aws eks update-kubeconfig --region "$REGION" --name "$CLUSTER" --kubeconfig "$kubeconfig" >/dev/null
      for intento in $(seq 1 60); do
        restantes=$(kubectl --kubeconfig "$kubeconfig" get service -n "$NAMESPACE" \
          -o jsonpath='{.items[?(@.spec.type=="LoadBalancer")].metadata.name}')
        if [ -z "$restantes" ]; then
          echo "Sin Service LoadBalancer en $NAMESPACE"
          exit 0
        fi
        echo "Esperando a que Envoy Gateway borre: $restantes"
        sleep 5
      done
      echo "Tiempo agotado: siguen los Service LoadBalancer $restantes" >&2
      exit 1
    EOT
  }

  depends_on = [helm_release.envoy_gateway]
}

# ---- cert-manager ----
# Mismos valores que en Azure. Su ServiceAccount, cert-manager/cert-manager, tiene la asociación de
# Pod Identity de la infraestructura: los emisores DNS-01 usan esas credenciales.
resource "helm_release" "cert_manager" {
  name             = "cert-manager"
  chart            = "oci://quay.io/jetstack/charts/cert-manager"
  version          = var.version_cert_manager
  namespace        = "cert-manager"
  create_namespace = true
  wait             = true
  timeout          = 300

  set = [
    { name = "crds.enabled", value = "true" },
    { name = "config.gatewayAPI.enabled", value = "true" },
  ]

  depends_on = [helm_release.envoy_gateway]
}

data "kubectl_file_documents" "emisores" {
  content = local.emisores
}

# Un recurso por emisor (letsencrypt-staging y letsencrypt-prod). Ready confirma que la cuenta ACME
# quedó registrada en el servidor de Let's Encrypt.
resource "kubectl_manifest" "emisor" {
  for_each  = { for d in data.kubectl_file_documents.emisores.documents : yamldecode(d).metadata.name => d }
  yaml_body = each.value

  wait_for {
    condition {
      type   = "Ready"
      status = "True"
    }
  }

  depends_on = [helm_release.cert_manager]
}
