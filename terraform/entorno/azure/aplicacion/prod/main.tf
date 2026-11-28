# Aplicación de un entorno en Azure: controladores del clúster, datos, manifiestos de k8s/,
# registro DNS, certificado y comprobación del criterio de respuesta.
#
# Lee la configuración de infraestructura y la capa base con terraform_remote_state; ninguna de
# las dos lee esta. Se destruye antes que la de infraestructura.

provider "azurerm" {
  features {}
  subscription_id = var.suscripcion_id
}

provider "aws" {
  region = var.region_aws
}

# Los tres proveedores del clúster usan el certificado de cliente que publica la configuración
# de infraestructura, sin kubeconfig local
provider "kubernetes" {
  host                   = local.infra.cluster_host
  client_certificate     = base64decode(local.infra.cluster_certificado_cliente)
  client_key             = base64decode(local.infra.cluster_clave_cliente)
  cluster_ca_certificate = base64decode(local.infra.cluster_certificado_ca)
}

provider "helm" {
  kubernetes = {
    host                   = local.infra.cluster_host
    client_certificate     = base64decode(local.infra.cluster_certificado_cliente)
    client_key             = base64decode(local.infra.cluster_clave_cliente)
    cluster_ca_certificate = base64decode(local.infra.cluster_certificado_ca)
  }
}

provider "kubectl" {
  host                   = local.infra.cluster_host
  client_certificate     = base64decode(local.infra.cluster_certificado_cliente)
  client_key             = base64decode(local.infra.cluster_clave_cliente)
  cluster_ca_certificate = base64decode(local.infra.cluster_certificado_ca)
  load_config_file       = false
  # Reintenta si el webhook de cert-manager todavía no responde al crear los emisores
  apply_retry_count = 5
}

# ---- Estados remotos ----
data "terraform_remote_state" "infraestructura" {
  backend = "azurerm"
  config = {
    resource_group_name  = var.rg_estado
    storage_account_name = var.cuenta_estado
    container_name       = var.contenedor_estado
    key                  = "entorno-${var.entorno}-infraestructura.tfstate"
    use_azuread_auth     = true
  }
}

data "terraform_remote_state" "base" {
  backend = "azurerm"
  config = {
    resource_group_name  = var.rg_estado
    storage_account_name = var.cuenta_estado
    container_name       = var.contenedor_estado
    key                  = var.clave_estado_base
    use_azuread_auth     = true
  }
}

data "terraform_remote_state" "base_aws" {
  backend = "s3"
  config = {
    bucket = var.bucket_estado_aws
    key    = var.clave_estado_base_aws
    region = var.region_aws
  }
}

locals {
  infra    = data.terraform_remote_state.infraestructura.outputs
  base     = data.terraform_remote_state.base.outputs
  base_aws = data.terraform_remote_state.base_aws.outputs

  # Grupo de la capa base: sus salidas dan los nombres de los recursos, no el grupo
  rg_base = "rg-${var.proyecto}-base"

  # Raíz del repositorio: los manifiestos (k8s/) y el catálogo (db/)
  raiz_repositorio = abspath("${path.root}/../../../../..")

  # CORS_ALLOWED_ORIGINS sin el esquema
  host_publico = trimprefix(data.azurerm_app_configuration_key.cors.value, "https://")

  # Clúster para los comandos locales (restauración del respaldo y espera al destruir). Con estos
  # valores, no sensibles, cada comando obtiene su kubeconfig con az aks get-credentials.
  cluster = {
    suscripcion    = var.suscripcion_id
    grupo_recursos = local.infra.grupo_recursos
    nombre         = local.infra.cluster_nombre
  }
}

# ---- Nombre de host público ----
data "azurerm_app_configuration" "base" {
  name                = local.base.app_configuration.nombre
  resource_group_name = local.rg_base
}

data "azurerm_app_configuration_key" "cors" {
  configuration_store_id = data.azurerm_app_configuration.base.id
  key                    = "CORS_ALLOWED_ORIGINS"
  label                  = var.entorno
}

# Usuario, base y puerto de la aplicación: los mismos que lee el backend (capa base)
data "azurerm_app_configuration_key" "db_user" {
  configuration_store_id = data.azurerm_app_configuration.base.id
  key                    = "DB_USER"
  label                  = var.entorno
}

data "azurerm_app_configuration_key" "db_name" {
  configuration_store_id = data.azurerm_app_configuration.base.id
  key                    = "DB_NAME"
  label                  = var.entorno
}

data "azurerm_app_configuration_key" "db_port" {
  configuration_store_id = data.azurerm_app_configuration.base.id
  key                    = "DB_PORT"
  label                  = var.entorno
}

# ---- Conteos de referencia del criterio de respuesta ----
# Los dos orígenes de datos se comprueban igual: exercise_count por grupo muscular frente a una
# referencia fija. Con respaldo, la que se guardó junto al volcado en S3, fijada por su VersionId.
# Con catálogo, db/conteos.json, versionado junto a db/seed_data.sql (scripts/comprobar-entornos.sh
# comprueba que concuerdan).
data "aws_s3_object" "conteos_respaldo" {
  count      = var.datos == "respaldo" ? 1 : 0
  bucket     = local.base_aws.bucket_respaldos
  key        = var.conteos_clave
  version_id = var.conteos_version
}

locals {
  conteos_referencia = (
    var.datos == "respaldo"
    ? one(data.aws_s3_object.conteos_respaldo[*].body)
    : file("${local.raiz_repositorio}/db/conteos.json")
  )
}

# ---- Módulos ----
module "controladores" {
  source = "../modulos/controladores"

  version_envoy_gateway    = var.version_envoy_gateway
  version_cert_manager     = var.version_cert_manager
  ruta_manifiestos_cluster = "${local.raiz_repositorio}/k8s/cluster"
  cluster                  = local.cluster
}

module "aplicacion" {
  source = "../modulos/aplicacion"

  ruta_k8s = "${local.raiz_repositorio}/k8s"
  # El mismo overlay en todos los entornos: lo que cambia son los valores de los marcadores
  overlay = "entorno"
  # Los marcadores del overlay y su origen
  marcadores = {
    "<entorno>"                    = var.entorno
    "<acr_servidor>"               = local.infra.acr_servidor
    "<sha-del-commit>"             = var.tag_imagenes
    "<key_vault_uri>"              = local.infra.key_vault_uri
    "<app_configuration_endpoint>" = local.infra.app_configuration_endpoint
    "<client-id>"                  = local.infra.backend_client_id
    "<host>"                       = local.host_publico
    "<emisor>"                     = var.emisor_certificado
  }

  datos = var.datos
  respaldo = var.datos == "respaldo" ? {
    bucket  = local.base_aws.bucket_respaldos
    clave   = var.respaldo_clave
    version = var.respaldo_version
  } : null
  ruta_catalogo = "${local.raiz_repositorio}/db/seed_data.sql"

  base_datos = {
    host    = local.infra.postgresql_fqdn
    puerto  = data.azurerm_app_configuration_key.db_port.value
    usuario = data.azurerm_app_configuration_key.db_user.value
    nombre  = data.azurerm_app_configuration_key.db_name.value
  }
  # Secret con la contraseña de la aplicación, que crea la configuración de infraestructura
  secreto_base_datos        = local.infra.secreto_base_datos
  imagen_cliente_postgresql = var.imagen_cliente_postgresql
  cluster                   = local.cluster

  # Los manifiestos usan las CRD y los emisores de los controladores.
  # Sin depends_on de módulo: aplazaría el renderizado al apply (ver controladores/outputs.tf).
  controladores = module.controladores.listo
}

module "publicacion" {
  source = "../modulos/publicacion"

  zona_dns_id           = local.base_aws.zona_dns_id
  host                  = local.host_publico
  ip                    = module.aplicacion.gateway_ip
  ttl                   = var.ttl_dns
  certificado           = module.aplicacion.certificado
  verificar_certificado = var.emisor_certificado == "letsencrypt-prod"
  conteos_referencia    = local.conteos_referencia

  # El registro y el certificado van después del despliegue, y el criterio necesita los
  # Deployments disponibles
  depends_on = [module.aplicacion]
}
