# Valores de la aplicación de la recuperación en AWS. Versiones fijadas: las mismas que en Azure
# (terraform/entorno/azure/aplicacion/prod/terraform.tfvars). No cambiarlas entre mediciones.
#
# Se pasan aparte, con TF_VAR_<nombre>: bucket_estado_aws, ejecucion, tag_imagenes,
# emisor_certificado, conteos_clave y conteos_version.

entorno          = "recuperacion"
etiqueta_entorno = "recuperacion"
region           = "us-east-1"

# ---- Controladores del clúster ----
version_envoy_gateway = "v1.9.3"
version_cert_manager  = "v1.21.3"
