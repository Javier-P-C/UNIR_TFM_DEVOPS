# Identidades de pod con EKS Pod Identity: un rol por ServiceAccount y su asociación. El agente
# (complemento eks-pod-identity-agent, cluster.tf) da a cada pod las credenciales de su rol, sin
# claves en el clúster. Las asociaciones no necesitan que el namespace ni el ServiceAccount existan
# todavía: se aplican cuando la configuración de aplicación los crea.
#
#   backend       lee los secretos y los parámetros de la recuperación (capa base)
#   cert-manager  crea y borra el TXT del desafío DNS-01 en la zona de Route 53

data "aws_iam_policy_document" "confianza_pod_identity" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

# ---- Backend ----
resource "aws_iam_role" "backend" {
  name               = "${local.nombre}-backend"
  assume_role_policy = data.aws_iam_policy_document.confianza_pod_identity.json
}

# Solo los dos secretos de la recuperación y los parámetros de su prefijo
data "aws_iam_policy_document" "backend" {
  statement {
    sid       = "SecretosDeLaRecuperacion"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = values(local.base.secretos_arn)
  }
  statement {
    sid       = "ParametrosDeLaRecuperacion"
    actions   = ["ssm:GetParametersByPath"]
    resources = ["arn:aws:ssm:${var.region}:${local.base.cuenta_aws}:parameter${local.base.prefijo_parametros}"]
  }
}

resource "aws_iam_role_policy" "backend" {
  name   = "configuracion-recuperacion"
  role   = aws_iam_role.backend.id
  policy = data.aws_iam_policy_document.backend.json
}

resource "aws_eks_pod_identity_association" "backend" {
  cluster_name    = aws_eks_cluster.entorno.name
  namespace       = var.service_account_backend.namespace
  service_account = var.service_account_backend.nombre
  role_arn        = aws_iam_role.backend.arn
}

# ---- cert-manager ----
resource "aws_iam_role" "cert_manager" {
  name               = "${local.nombre}-cert-manager"
  assume_role_policy = data.aws_iam_policy_document.confianza_pod_identity.json
}

# El mismo documento que usa el runbook manual, con el id de la zona en lugar del marcador
resource "aws_iam_role_policy" "cert_manager" {
  name   = "desafio-dns01"
  role   = aws_iam_role.cert_manager.id
  policy = replace(file("${path.module}/../politicas/cert-manager-route53.json"), "<zona-dns-id>", local.base.zona_dns_id)
}

resource "aws_eks_pod_identity_association" "cert_manager" {
  cluster_name    = aws_eks_cluster.entorno.name
  namespace       = var.service_account_cert_manager.namespace
  service_account = var.service_account_cert_manager.nombre
  role_arn        = aws_iam_role.cert_manager.arn
}
