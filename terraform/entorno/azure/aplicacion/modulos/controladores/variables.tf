variable "version_envoy_gateway" {
  type        = string
  description = "Versión del chart de Envoy Gateway (oci://docker.io/envoyproxy/gateway-helm)"
}

variable "version_cert_manager" {
  type        = string
  description = "Versión del chart de cert-manager (oci://quay.io/jetstack/charts/cert-manager)"
}

variable "ruta_manifiestos_cluster" {
  type        = string
  description = "Carpeta con gatewayclass.yaml y clusterissuer-letsencrypt.yaml (k8s/cluster)"
}

variable "cluster" {
  type = object({
    suscripcion    = string
    grupo_recursos = string
    nombre         = string
  })
  description = "Clúster del entorno. La espera al destruir obtiene su kubeconfig con az aks get-credentials"
}
