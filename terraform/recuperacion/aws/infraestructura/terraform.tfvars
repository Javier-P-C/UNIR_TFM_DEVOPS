# Valores del entorno de recuperación en AWS. Versiones y tamaños fijados: no cambiarlos entre
# mediciones. Los tamaños son los equivalentes en AWS de los de prod en Azure
# (terraform/entorno/azure/infraestructura/prod/terraform.tfvars).
#
# Se pasan aparte, con TF_VAR_<nombre>: bucket_estado_aws y ejecucion.

entorno          = "recuperacion"
etiqueta_entorno = "recuperacion"
region           = "us-east-1"

# ---- Red ----
# La de prod en Azure (10.20.0.0/16), en dos zonas
espacio_direcciones = "10.20.0.0/16"
subredes = {
  cluster    = ["10.20.0.0/22", "10.20.8.0/22"]
  base_datos = ["10.20.4.0/24", "10.20.5.0/24"]
  publicas   = ["10.20.12.0/24", "10.20.13.0/24"]
}
# EKS no admite el plano de control en use1-az3
zonas_excluidas = ["use1-az3"]

# ---- Clúster ----
version_kubernetes = "1.36"
# Equivalente de Standard_D2als_v6: 2 vCPU AMD y 4 GiB, sin créditos de CPU
nodos = { cantidad = 2, tipo = "c7a.large", disco_gb = 20 }
# El de Azure: los Service en 10.0.0.0/16, fuera de la VPC
red_servicios = "10.0.0.0/16"

# ---- Base de datos ----
version_postgresql = "18"
# Equivalente de B_Standard_B2s: 2 vCPU y 4 GiB, con créditos de CPU
clase_postgresql             = "db.t4g.medium"
almacenamiento_postgresql_gb = 32
retencion_respaldos_dias     = 7

# ---- Identidades de pod ----
service_account_backend      = { namespace = "gymscreen", nombre = "backend" }
service_account_cert_manager = { namespace = "cert-manager", nombre = "cert-manager" }
