# Clúster EKS con un grupo de nodos administrado y el agente de EKS Pod Identity.
#
# - Versión con soporte estándar (upgrade_policy STANDARD): la tarifa normal del plano de control.
#   Al acabar el soporte estándar, EKS actualiza el clúster en lugar de pasarlo a soporte extendido.
# - Acceso por entradas de acceso (authentication_mode API), sin el ConfigMap aws-auth: el usuario
#   de la terminal y la identidad de GitHub Actions, los dos de la capa base, son administradores
#   del clúster, aplique quien aplique.
# - API server público y privado, como en Azure.
# - Los complementos vpc-cni, kube-proxy y coredns los instala EKS con la versión de cada versión
#   de Kubernetes. Solo el agente de Pod Identity es un complemento administrado aquí.

# ---- Rol del clúster ----
data "aws_iam_policy_document" "confianza_eks" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "cluster" {
  name               = "${local.nombre}-cluster"
  assume_role_policy = data.aws_iam_policy_document.confianza_eks.json
}

resource "aws_iam_role_policy_attachment" "cluster" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

# ---- Clúster ----
resource "aws_eks_cluster" "entorno" {
  name     = "eks-${local.nombre}"
  version  = var.version_kubernetes
  role_arn = aws_iam_role.cluster.arn

  vpc_config {
    subnet_ids              = aws_subnet.cluster[*].id
    endpoint_private_access = true
    endpoint_public_access  = true
  }

  kubernetes_network_config {
    service_ipv4_cidr = var.red_servicios
  }

  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = false
  }

  upgrade_policy {
    support_type = "STANDARD"
  }

  depends_on = [aws_iam_role_policy_attachment.cluster]
}

resource "aws_eks_access_entry" "administrador" {
  for_each      = local.administradores
  cluster_name  = aws_eks_cluster.entorno.name
  principal_arn = each.value
}

resource "aws_eks_access_policy_association" "administrador" {
  for_each      = local.administradores
  cluster_name  = aws_eks_cluster.entorno.name
  principal_arn = each.value
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
  access_scope {
    type = "cluster"
  }
  depends_on = [aws_eks_access_entry.administrador]
}

# ---- Nodos ----
data "aws_iam_policy_document" "confianza_nodos" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "nodos" {
  name               = "${local.nombre}-nodos"
  assume_role_policy = data.aws_iam_policy_document.confianza_nodos.json
}

# Nodo de EKS, red de los pods (VPC CNI) y descarga de imágenes de ECR
resource "aws_iam_role_policy_attachment" "nodos" {
  for_each = toset([
    "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy",
    "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy",
    "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly",
  ])
  role       = aws_iam_role.nodos.name
  policy_arn = each.value
}

resource "aws_eks_node_group" "nodos" {
  cluster_name    = aws_eks_cluster.entorno.name
  node_group_name = "nodos"
  node_role_arn   = aws_iam_role.nodos.arn
  subnet_ids      = aws_subnet.cluster[*].id
  # Amazon Linux 2023: la única imagen de nodos de EKS en las versiones actuales de Kubernetes
  ami_type       = "AL2023_x86_64_STANDARD"
  instance_types = [var.nodos.tipo]
  capacity_type  = "ON_DEMAND"
  disk_size      = var.nodos.disco_gb

  scaling_config {
    desired_size = var.nodos.cantidad
    min_size     = var.nodos.cantidad
    max_size     = var.nodos.cantidad
  }

  update_config {
    max_unavailable = 1
  }

  # Los nodos necesitan salida (NAT) para unirse al clúster y descargar imágenes
  depends_on = [
    aws_iam_role_policy_attachment.nodos,
    aws_route_table_association.cluster,
    aws_nat_gateway.entorno,
  ]
}

# ---- Agente de EKS Pod Identity ----
# DaemonSet que da a los pods las credenciales de su asociación (identidades.tf). Sin versión: la
# predeterminada de la versión de Kubernetes, que queda en la salida versiones. Después de los
# nodos: un DaemonSet sin nodos no queda activo.
resource "aws_eks_addon" "pod_identity" {
  cluster_name = aws_eks_cluster.entorno.name
  addon_name   = "eks-pod-identity-agent"
  depends_on   = [aws_eks_node_group.nodos]
}
