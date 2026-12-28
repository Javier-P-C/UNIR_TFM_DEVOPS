# Red: una VPC en dos zonas, con tres tipos de subred por zona.
#   publicas    el balanceador del Gateway y el NAT. Etiqueta kubernetes.io/role/elb para que el
#               controlador de AWS coloque ahí el balanceador público.
#   cluster     los nodos y los pods (VPC CNI). Sin IP pública; salen a internet por el NAT.
#   base_datos  RDS. Sin ninguna ruta fuera de la VPC.
# Un solo NAT, en la primera zona: si esa zona cae, los nodos se quedan sin salida, que es
# aceptable para una recuperación que se crea y se destruye en cada prueba.

resource "aws_vpc" "entorno" {
  cidr_block           = var.espacio_direcciones
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = "vpc-${local.nombre}" }
}

resource "aws_internet_gateway" "entorno" {
  vpc_id = aws_vpc.entorno.id
  tags   = { Name = "igw-${local.nombre}" }
}

resource "aws_subnet" "publica" {
  count             = length(local.zonas)
  vpc_id            = aws_vpc.entorno.id
  cidr_block        = var.subredes.publicas[count.index]
  availability_zone = local.zonas[count.index]
  tags = {
    Name                     = "snet-publica-${local.zonas[count.index]}"
    "kubernetes.io/role/elb" = "1"
  }
}

resource "aws_subnet" "cluster" {
  count             = length(local.zonas)
  vpc_id            = aws_vpc.entorno.id
  cidr_block        = var.subredes.cluster[count.index]
  availability_zone = local.zonas[count.index]
  tags = {
    Name                              = "snet-cluster-${local.zonas[count.index]}"
    "kubernetes.io/role/internal-elb" = "1"
  }
}

resource "aws_subnet" "base_datos" {
  count             = length(local.zonas)
  vpc_id            = aws_vpc.entorno.id
  cidr_block        = var.subredes.base_datos[count.index]
  availability_zone = local.zonas[count.index]
  tags              = { Name = "snet-base-datos-${local.zonas[count.index]}" }
}

# ---- Salida a internet ----
resource "aws_eip" "nat" {
  domain     = "vpc"
  tags       = { Name = "eip-nat-${local.nombre}" }
  depends_on = [aws_internet_gateway.entorno]
}

resource "aws_nat_gateway" "entorno" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.publica[0].id
  tags          = { Name = "nat-${local.nombre}" }
  depends_on    = [aws_internet_gateway.entorno]
}

# ---- Rutas ----
resource "aws_route_table" "publica" {
  vpc_id = aws_vpc.entorno.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.entorno.id
  }
  tags = { Name = "rt-publica-${local.nombre}" }
}

resource "aws_route_table_association" "publica" {
  count          = length(local.zonas)
  subnet_id      = aws_subnet.publica[count.index].id
  route_table_id = aws_route_table.publica.id
}

resource "aws_route_table" "cluster" {
  vpc_id = aws_vpc.entorno.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.entorno.id
  }
  tags = { Name = "rt-cluster-${local.nombre}" }
}

resource "aws_route_table_association" "cluster" {
  count          = length(local.zonas)
  subnet_id      = aws_subnet.cluster[count.index].id
  route_table_id = aws_route_table.cluster.id
}

# Sin rutas propias: solo la local de la VPC
resource "aws_route_table" "base_datos" {
  vpc_id = aws_vpc.entorno.id
  tags   = { Name = "rt-base-datos-${local.nombre}" }
}

resource "aws_route_table_association" "base_datos" {
  count          = length(local.zonas)
  subnet_id      = aws_subnet.base_datos[count.index].id
  route_table_id = aws_route_table.base_datos.id
}
