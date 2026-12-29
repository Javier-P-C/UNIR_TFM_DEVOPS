# PostgreSQL en RDS, privado, en las subredes de la base, y el parámetro DB_HOST que lee el backend.
#
# - El usuario maestro es el de la aplicación: DB_USER, con la contraseña DB_PASSWORD de la capa
#   base (terraform/base/aws/aws_secretos.tf, generada ya con los caracteres que admite RDS). RDS
#   crea la base DB_NAME al crear la instancia, así que no hace falta un Job que la prepare, como
#   en Azure.
# - La contraseña se lee como valor efímero y se pasa con un argumento de solo escritura: no llega
#   al estado ni al plan.
# - Solo admite conexiones al puerto de la base desde el grupo de seguridad del clúster, que EKS
#   pone también a los nodos del grupo administrado.
# - Versión mayor fijada; la menor la elige RDS y queda en la salida versiones.

data "aws_ssm_parameter" "base_datos" {
  for_each = toset(["DB_NAME", "DB_USER", "DB_PORT"])
  name     = "${local.base.prefijo_parametros}/${each.key}"
}

ephemeral "aws_secretsmanager_secret_version" "db_password" {
  secret_id = local.base.secretos_arn["DB_PASSWORD"]
}

locals {
  puerto_base_datos = tonumber(data.aws_ssm_parameter.base_datos["DB_PORT"].insecure_value)
}

# Sin el prefijo sg- en el nombre: AWS lo reserva para los identificadores de grupo
resource "aws_security_group" "base_datos" {
  name        = "${local.nombre}-base-datos"
  description = "PostgreSQL de la recuperacion: solo desde el cluster"
  vpc_id      = aws_vpc.entorno.id
  tags        = { Name = "${local.nombre}-base-datos" }
}

resource "aws_vpc_security_group_ingress_rule" "postgresql_desde_cluster" {
  security_group_id            = aws_security_group.base_datos.id
  description                  = "PostgreSQL desde el grupo de seguridad del cluster"
  referenced_security_group_id = aws_eks_cluster.entorno.vpc_config[0].cluster_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = local.puerto_base_datos
  to_port                      = local.puerto_base_datos
}

resource "aws_db_subnet_group" "base_datos" {
  name       = "${local.nombre}-base-datos"
  subnet_ids = aws_subnet.base_datos[*].id
}

resource "aws_db_instance" "base_datos" {
  identifier        = "psql-${local.nombre}"
  engine            = "postgres"
  engine_version    = var.version_postgresql
  instance_class    = var.clase_postgresql
  allocated_storage = var.almacenamiento_postgresql_gb
  storage_type      = "gp3"
  storage_encrypted = true

  db_name             = data.aws_ssm_parameter.base_datos["DB_NAME"].insecure_value
  username            = data.aws_ssm_parameter.base_datos["DB_USER"].insecure_value
  password_wo         = ephemeral.aws_secretsmanager_secret_version.db_password.secret_string
  password_wo_version = 1
  port                = local.puerto_base_datos

  db_subnet_group_name   = aws_db_subnet_group.base_datos.name
  vpc_security_group_ids = [aws_security_group.base_datos.id]
  publicly_accessible    = false
  multi_az               = false

  backup_retention_period    = var.retencion_respaldos_dias
  auto_minor_version_upgrade = true
  apply_immediately          = true

  # Se destruye entera en cada recuperación: sin instantánea final ni protección contra el borrado
  skip_final_snapshot      = true
  delete_automated_backups = true
  deletion_protection      = false
}

# Lo lee el backend con el resto de su configuración (backend/gymscreen/gymscreen/config.py)
resource "aws_ssm_parameter" "db_host" {
  name  = "${local.base.prefijo_parametros}/DB_HOST"
  type  = "String"
  value = aws_db_instance.base_datos.address
}
