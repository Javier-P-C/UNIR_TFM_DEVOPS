# Valores del entorno de desarrollo. Es el único archivo, junto con backend.tf, en que este
# directorio difiere de los demás entornos.
#
# No contiene secretos ni valores de sesión: la suscripción, la cuenta del estado, el bucket del
# estado de AWS, la etiqueta de las imágenes y el emisor se pasan con TF_VAR_<nombre>.

entorno = "dev"

# Controladores del clúster
version_envoy_gateway = "v1.9.3"
version_cert_manager  = "v1.21.3"

# Desarrollo nace vacío: carga db/seed_data.sql y lo compara con db/conteos.json
datos                     = "catalogo"
respaldo_clave            = null
conteos_clave             = null
imagen_cliente_postgresql = "postgres:18"

ttl_dns = 60
