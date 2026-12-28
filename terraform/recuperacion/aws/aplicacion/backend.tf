# Estado de la aplicación de la recuperación, en el mismo bucket que el de su infraestructura. La
# clave escrita aquí ata el estado a este directorio. El resto del backend se pasa al ejecutar:
#   terraform init -backend-config=backend.hcl
# backend.hcl no lleva clave: si la llevara, -backend-config la sustituiría.
terraform {
  backend "s3" {
    key = "recuperacion-aplicacion.tfstate"
  }
}
