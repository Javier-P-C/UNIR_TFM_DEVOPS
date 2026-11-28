# Datos de la base: restauración del respaldo (datos = "respaldo") o carga del catálogo
# (datos = "catalogo"). Usan mecanismos distintos a propósito:
#   - El respaldo es binario y grande, y está en S3. Lo descarga quien ejecuta y entra en el clúster
#     por kubectl exec: el clúster no recibe credenciales de AWS y el volcado
#     no pasa por el estado de Terraform. Es la parte menos declarativa de la configuración.
#   - El catálogo es texto pequeño (db/seed_data.sql) y está en el repositorio. Cabe en un
#     ConfigMap y lo ejecuta un Job normal, que Terraform espera.
# Los dos tienen una guarda explícita que decide en la base si hay que cargar o no.
#
# Los pods van en el namespace del Secret de la base (default), que crea la configuración de
# infraestructura: la imagen postgres no cumple la política restricted del namespace de la aplicación.

# ---- Restauración del respaldo ----
resource "terraform_data" "restauracion" {
  count = var.datos == "respaldo" ? 1 : 0

  # Se vuelve a ejecutar si cambia el servidor (entorno recreado) o la versión del respaldo.
  # El disparador no basta: la guarda de restaurar-respaldo.sh comprueba en la base si ya tiene
  # esquema, y en ese caso no restaura.
  triggers_replace = [var.base_datos.host, try(var.respaldo.version, null)]

  provisioner "local-exec" {
    interpreter = ["bash"]
    command     = "${path.module}/restaurar-respaldo.sh"
    # Ningún valor sensible: el script obtiene su kubeconfig con az aks get-credentials a partir
    # del grupo y el nombre del clúster. Con un valor sensible, Terraform ocultaría toda la salida
    # del comando, y con ella el resultado de la guarda.
    environment = {
      SUSCRIPCION      = var.cluster.suscripcion
      GRUPO_RECURSOS   = var.cluster.grupo_recursos
      CLUSTER          = var.cluster.nombre
      NAMESPACE        = var.secreto_base_datos.namespace
      IMAGEN           = var.imagen_cliente_postgresql
      SECRETO_NOMBRE   = var.secreto_base_datos.nombre
      SECRETO_CLAVE    = var.secreto_base_datos.clave
      PG_HOST          = var.base_datos.host
      PG_PUERTO        = var.base_datos.puerto
      DB_USUARIO       = var.base_datos.usuario
      DB_NOMBRE        = var.base_datos.nombre
      BUCKET           = try(var.respaldo.bucket, "")
      CLAVE            = try(var.respaldo.clave, "")
      VERSION_RESPALDO = try(var.respaldo.version, "")
    }
  }
}

# ---- Carga del catálogo ----
resource "kubernetes_config_map_v1" "catalogo" {
  count = var.datos == "catalogo" ? 1 : 0

  metadata {
    name      = "carga-catalogo"
    namespace = var.secreto_base_datos.namespace
  }

  data = {
    "cargar-catalogo.sql" = file("${path.module}/cargar-catalogo.sql")
    "seed_data.sql"       = file(var.ruta_catalogo)
  }
}

# Después del Job de migraciones (crea las tablas) y antes de los Deployments (paso 9A del runbook).
# Sin ttlSecondsAfterFinished, como el Job de migraciones: se conserva mientras exista el entorno.
resource "kubernetes_job_v1" "catalogo" {
  count = var.datos == "catalogo" ? 1 : 0

  metadata {
    name      = "carga-catalogo"
    namespace = var.secreto_base_datos.namespace
  }

  spec {
    backoff_limit           = 2
    active_deadline_seconds = 600

    template {
      metadata {}
      spec {
        restart_policy = "Never"

        security_context {
          run_as_non_root = true
          run_as_user     = 999 # usuario postgres de la imagen
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        container {
          name    = "psql"
          image   = var.imagen_cliente_postgresql
          command = ["psql", "-v", "ON_ERROR_STOP=1", "-f", "/catalogo/cargar-catalogo.sql"]

          security_context {
            allow_privilege_escalation = false
            capabilities {
              drop = ["ALL"]
            }
          }

          env {
            name  = "PGHOST"
            value = var.base_datos.host
          }
          env {
            name  = "PGPORT"
            value = var.base_datos.puerto
          }
          env {
            name  = "PGUSER"
            value = var.base_datos.usuario
          }
          env {
            name  = "PGDATABASE"
            value = var.base_datos.nombre
          }
          env {
            name  = "PGSSLMODE"
            value = "require"
          }
          env {
            name = "PGPASSWORD"
            value_from {
              secret_key_ref {
                name = var.secreto_base_datos.nombre
                key  = var.secreto_base_datos.clave
              }
            }
          }

          volume_mount {
            name       = "catalogo"
            mount_path = "/catalogo"
            read_only  = true
          }
        }

        volume {
          name = "catalogo"
          config_map {
            name = kubernetes_config_map_v1.catalogo[0].metadata[0].name
          }
        }
      }
    }
  }

  wait_for_completion = true
  timeouts {
    create = "10m"
  }

  depends_on = [kubectl_manifest.job]
}
