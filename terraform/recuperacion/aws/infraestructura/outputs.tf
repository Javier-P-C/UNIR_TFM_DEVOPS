# Contrato con la configuración de aplicación de la recuperación, que lee estas salidas con
# terraform_remote_state, y con los scripts y el runbook. Cambiar el nombre o el significado de una
# salida obliga a cambiarlos también.

# ---- Conexión al clúster ----
output "region" {
  description = "Región de la recuperación"
  value       = var.region
}

output "cluster_nombre" {
  description = "Nombre del clúster, para aws eks update-kubeconfig y el token de los proveedores"
  value       = aws_eks_cluster.entorno.name
}

output "cluster_endpoint" {
  description = "URL del API server del clúster (argumento host de los proveedores)"
  value       = aws_eks_cluster.entorno.endpoint
}

output "cluster_certificado_ca" {
  description = "Certificado de la autoridad del clúster en base64 (cluster_ca_certificate, con base64decode)"
  value       = aws_eks_cluster.entorno.certificate_authority[0].data
}

# ---- Base de datos ----
output "base_datos" {
  description = "Servidor PostgreSQL: host (el mismo valor que DB_HOST en Parameter Store), puerto, base y usuario"
  value = {
    host    = aws_db_instance.base_datos.address
    puerto  = aws_db_instance.base_datos.port
    nombre  = aws_db_instance.base_datos.db_name
    usuario = aws_db_instance.base_datos.username
  }
}

output "db_host_parametro" {
  description = "Parámetro de Parameter Store con DB_HOST, que escribe esta configuración"
  value       = aws_ssm_parameter.db_host.name
}

# ---- Respaldo y configuración del backend ----
# Para scripts/recuperacion/restaurar.sh, que va antes que la aplicación. Solo dependen de la capa
# base y de las variables, así que ya se conocen en el plan: el workflow las lee del plan guardado
# para comprobar el respaldo antes de crear nada
output "bucket_respaldos" {
  description = "Bucket de respaldos de la capa base, con el volcado, los conteos y el manifiesto de cada ejecución"
  value       = local.base.bucket_respaldos
}

output "prefijo_parametros" {
  description = "Prefijo de Parameter Store del que lee el backend (AWS_PARAMETERS_PREFIX), de la capa base"
  value       = local.base.prefijo_parametros
}

output "prefijo_secretos" {
  description = "Prefijo de Secrets Manager del que lee el backend (AWS_SECRETS_PREFIX): el mismo valor que pone aplicacion.tf en la capa de kustomize"
  value       = "${var.proyecto}/${var.entorno}"
}

# ---- Identidades de pod ----
output "roles_pod_identity" {
  description = "Rol de cada ServiceAccount asociado con EKS Pod Identity"
  value = {
    backend      = aws_iam_role.backend.arn
    cert_manager = aws_iam_role.cert_manager.arn
  }
}

# ---- Valores efectivos que la declaración no fija ----
# Se registran como dato, sin compararlos: la versión de parche de Kubernetes, la de la plataforma
# de EKS, la de la imagen de los nodos, la del agente de Pod Identity y la menor de PostgreSQL
output "versiones" {
  description = "Versiones efectivas que no fija la declaración: se registran como dato"
  value = {
    kubernetes          = aws_eks_cluster.entorno.version
    plataforma_eks      = aws_eks_cluster.entorno.platform_version
    imagen_nodos        = aws_eks_node_group.nodos.release_version
    agente_pod_identity = aws_eks_addon.pod_identity.addon_version
    postgresql          = aws_db_instance.base_datos.engine_version_actual
  }
}
