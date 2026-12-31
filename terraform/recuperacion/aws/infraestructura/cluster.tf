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
# - Dos barridos al destruir (barrido.sh), para lo que EKS y el CNI crean en la VPC sin Terraform y a
#   veces dejan: las interfaces huérfanas del CNI, después de los nodos y antes del clúster, y el
#   grupo de seguridad del clúster, después del clúster y antes de la VPC. Al crear no hacen nada.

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
  name     = local.cluster_nombre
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

  # El barrido del grupo de seguridad va después del clúster al destruir
  depends_on = [aws_iam_role_policy_attachment.cluster, terraform_data.grupo_seguridad_eks]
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

  # Los nodos necesitan salida (NAT) para unirse al clúster y descargar imágenes. El barrido de las
  # interfaces del CNI va después de los nodos al destruir
  depends_on = [
    aws_iam_role_policy_attachment.nodos,
    aws_route_table_association.cluster,
    aws_nat_gateway.entorno,
    terraform_data.interfaces_cni,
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

# ---- Barridos de la destrucción (barrido.sh) ----
# Solo actúan al destruirse. Al crear no hacen nada, pero ocupan su sitio en el orden: el de las
# interfaces se crea entre el clúster y los nodos, y el del grupo, con la VPC.

# Interfaces huérfanas del CNI. Toma el nombre del clúster del propio clúster, y el grupo de nodos
# depende de él: al destruir, corre con los nodos ya terminados y antes de que EKS borre el clúster
# y su grupo de seguridad, que una interfaz huérfana dejaría retenido.
resource "terraform_data" "interfaces_cni" {
  input = {
    region  = var.region
    vpc     = aws_vpc.entorno.id
    cluster = aws_eks_cluster.entorno.name
  }

  provisioner "local-exec" {
    when    = destroy
    command = "bash ${path.module}/barrido.sh interfaces"
    environment = {
      REGION  = self.input.region
      VPC     = self.input.vpc
      CLUSTER = self.input.cluster
    }
  }
}

# Grupo de seguridad del clúster, si EKS no pudo borrarlo. El clúster depende de él: al destruir,
# corre después del clúster y antes de la VPC. El nombre va como texto, del local: tomarlo del
# clúster invertiría el orden.
resource "terraform_data" "grupo_seguridad_eks" {
  input = {
    region  = var.region
    vpc     = aws_vpc.entorno.id
    cluster = local.cluster_nombre
  }

  provisioner "local-exec" {
    when    = destroy
    command = "bash ${path.module}/barrido.sh grupo"
    environment = {
      REGION  = self.input.region
      VPC     = self.input.vpc
      CLUSTER = self.input.cluster
    }
  }
}
