# Estado de la infraestructura de la recuperación, en el bucket del estado de la capa base de AWS:
# fuera de Azure, para que la recuperación no dependa de él. La clave escrita aquí ata el estado a
# este directorio. El resto del backend (bucket, región, cifrado y bloqueo) se pasa al ejecutar:
#   terraform init -backend-config=backend.hcl
# backend.hcl no lleva clave: si la llevara, -backend-config la sustituiría.
terraform {
  backend "s3" {
    key = "recuperacion-infraestructura.tfstate"
  }
}
