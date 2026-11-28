# Estado de esta configuración en este entorno. Es, junto con terraform.tfvars, el único archivo
# que difiere entre entornos: la clave escrita aquí ata el estado al directorio. El resto del
# backend (cuenta, contenedor y autenticación), común a todos, se pasa al ejecutar:
#   terraform init -backend-config=backend.hcl
terraform {
  backend "azurerm" {
    key = "entorno-prod-infraestructura.tfstate"
  }
}
