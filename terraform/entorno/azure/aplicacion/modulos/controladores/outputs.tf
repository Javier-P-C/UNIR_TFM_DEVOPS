# Marca de que los controladores están listos. El módulo de aplicación hace depender de ella sus
# manifiestos, en lugar de un depends_on de módulo: ese aplazaría al apply todas sus fuentes de
# datos, incluido el renderizado del overlay, y las claves de sus for_each serían desconocidas en
# el plan. Al destruir, el mismo orden deja la espera del balanceador después del Gateway.
output "listo" {
  description = "Ids de la GatewayClass, los emisores y la espera del balanceador"
  value = {
    gatewayclass       = kubectl_manifest.gatewayclass.id
    emisores           = [for e in kubectl_manifest.emisor : e.id]
    espera_balanceador = terraform_data.espera_balanceador.id
  }
}
