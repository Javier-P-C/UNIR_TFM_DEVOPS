terraform {
  required_version = "~> 1.17"

  required_providers {
    # Estados remotos, parámetros de la capa base y conteos de referencia en S3
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
    # Controladores del clúster (Envoy Gateway y cert-manager)
    helm = { source = "hashicorp/helm", version = "~> 3.3" }
    # Lectura del estado del Gateway (el nombre de su balanceador)
    kubernetes = { source = "hashicorp/kubernetes", version = "~> 3.5" }
    # Manifiestos: no necesita las CRD al hacer el plan, así que los controladores y los recursos
    # que usan sus CRD se crean en el mismo apply
    kubectl = { source = "alekc/kubectl", version = "~> 3.0" }
    # Renderizado del overlay común con la capa de AWS (kustomize/renderizar.sh)
    external = { source = "hashicorp/external", version = "~> 2.4" }
  }

  # El bloque backend está en backend.tf
}
