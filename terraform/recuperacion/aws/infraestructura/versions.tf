terraform {
  # 1.11 o posterior para los argumentos de solo escritura (password_wo): la contraseña de la base
  # no llega al estado
  required_version = "~> 1.17"

  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }

  # El bloque backend está en backend.tf
}
