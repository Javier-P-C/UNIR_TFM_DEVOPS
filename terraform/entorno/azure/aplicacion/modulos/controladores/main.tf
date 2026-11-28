# Controladores del clúster: Envoy Gateway con su GatewayClass y cert-manager con sus emisores.
# Los manifiestos de ámbito de clúster se leen de k8s/cluster/ sin modificarlos.

terraform {
  required_providers {
    helm    = { source = "hashicorp/helm" }
    kubectl = { source = "alekc/kubectl" }
  }
}

locals {
  namespace_envoy = "envoy-gateway-system"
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

resource "kubectl_manifest" "gatewayclass" {
  yaml_body = file("${var.ruta_manifiestos_cluster}/gatewayclass.yaml")

  wait_for {
    condition {
      type   = "Accepted"
      status = "True"
    }
  }

  depends_on = [helm_release.envoy_gateway]
}

# Al destruir: espera a que Envoy Gateway borre el Service LoadBalancer del proxy (y con él la IP
# pública del Gateway) antes de desinstalarlo. Los manifiestos de la aplicación, incluido el
# Gateway, se destruyen antes que este módulo; si el controlador se desinstalara sin terminar de
# borrar el proxy, el Service quedaría en el clúster hasta destruir la infraestructura.
#
# Un provisioner de destrucción solo puede usar self, así que la entrada guarda el clúster (no
# sensible) y el comando obtiene el kubeconfig con az aks get-credentials en un temporal propio.
resource "terraform_data" "espera_balanceador" {
  input = {
    suscripcion    = var.cluster.suscripcion
    grupo_recursos = var.cluster.grupo_recursos
    cluster        = var.cluster.nombre
    namespace      = local.namespace_envoy
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["bash", "-c"]
    environment = {
      SUSCRIPCION    = self.input.suscripcion
      GRUPO_RECURSOS = self.input.grupo_recursos
      CLUSTER        = self.input.cluster
      NAMESPACE      = self.input.namespace
    }
    command = <<-EOT
      set -eu
      trabajo=$(mktemp -d)
      trap 'rm -rf "$trabajo"' EXIT
      kubeconfig="$trabajo/kubeconfig"
      az aks get-credentials --subscription "$SUSCRIPCION" -g "$GRUPO_RECURSOS" -n "$CLUSTER" \
        --file "$kubeconfig" --only-show-errors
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
# Después de Envoy Gateway: con config.gatewayAPI.enabled tiene que arrancar cuando ya existen
# las CRD de Gateway API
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
  content = file("${var.ruta_manifiestos_cluster}/clusterissuer-letsencrypt.yaml")
}

# Un recurso por emisor (letsencrypt-staging y letsencrypt-prod). Ready confirma que la cuenta
# ACME quedó registrada en el servidor de Let's Encrypt.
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
