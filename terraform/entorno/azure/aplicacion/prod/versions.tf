terraform {
  required_version = "~> 1.17"

  required_providers {
    # Solo lectura: nombre de host público (CORS_ALLOWED_ORIGINS en App Configuration)
    azurerm = { source = "hashicorp/azurerm", version = "~> 5.0" }
    # Registro A en Route 53 y lectura de los conteos de referencia en S3
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
    # Controladores del clúster (Envoy Gateway y cert-manager)
    helm = { source = "hashicorp/helm", version = "~> 3.3" }
    # Lectura del estado del Gateway (su IP) y Job de carga del catálogo
    kubernetes = { source = "hashicorp/kubernetes", version = "~> 3.5" }
    # Manifiestos de k8s/: no necesita las CRD al hacer el plan, así que los controladores y los
    # recursos que usan sus CRD se crean en el mismo apply
    kubectl = { source = "alekc/kubectl", version = "~> 3.0" }
    # Renderizado del overlay de k8s/ con kubectl kustomize
    external = { source = "hashicorp/external", version = "~> 2.4" }
    # Comprobación del criterio de respuesta al final del apply
    http = { source = "hashicorp/http", version = "~> 3.6" }
  }

  # El bloque backend está en backend.tf
}
