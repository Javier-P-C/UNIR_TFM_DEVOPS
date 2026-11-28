# Valores del entorno de producción. Es el único archivo, junto con backend.tf, en que este
# directorio difiere de los demás entornos.
#
# No contiene secretos ni valores de sesión: la suscripción, la cuenta del estado, el bucket del
# estado de AWS, la etiqueta de las imágenes, el emisor y los VersionId del respaldo y de los
# conteos se pasan con TF_VAR_<nombre>.

entorno = "prod"

# Controladores del clúster
version_envoy_gateway = "v1.9.3"
version_cert_manager  = "v1.21.3"

# Producción nace con el respaldo de S3
datos                     = "respaldo"
respaldo_clave            = "prod/linea-base/tfm.dump"
conteos_clave             = "prod/linea-base/conteos.json"
imagen_cliente_postgresql = "postgres:18"

ttl_dns = 60
