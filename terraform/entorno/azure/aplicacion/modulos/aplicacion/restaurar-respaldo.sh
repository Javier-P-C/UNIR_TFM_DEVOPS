#!/usr/bin/env bash
# Restaura el respaldo de S3 en la base del entorno:
# el volcado se descarga en quien ejecuta y entra en el clúster por la entrada estándar de
# kubectl exec, así que el clúster no necesita credenciales de AWS.
#
# Guarda de idempotencia: solo restaura si la base todavía no tiene el esquema de Django (tabla
# django_migrations). Si ya lo tiene, no descarga ni restaura nada y lo escribe en la salida.
#
# Lo ejecuta Terraform (local-exec) con estas variables de entorno, ninguna sensible: SUSCRIPCION,
# GRUPO_RECURSOS, CLUSTER, NAMESPACE, IMAGEN, SECRETO_NOMBRE, SECRETO_CLAVE, PG_HOST, PG_PUERTO,
# DB_USUARIO, DB_NOMBRE, BUCKET, CLAVE y VERSION_RESPALDO. Requiere bash, kubectl, az (con sesión
# iniciada) y aws (con la sesión de AWS) en quien ejecuta.
set -euo pipefail

pod=restauracion-respaldo
trabajo=$(mktemp -d)
export KUBECONFIG="$trabajo/kubeconfig"

limpiar() {
  kubectl delete pod "$pod" -n "$NAMESPACE" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  # El volcado contiene los datos de la aplicación y el hash de la contraseña del superusuario
  rm -rf "$trabajo"
}
trap limpiar EXIT

# kubeconfig propio en el directorio temporal, como en el paso 5.2 del runbook de la línea base.
# No toca ~/.kube/config de quien ejecuta.
az aks get-credentials --subscription "$SUSCRIPCION" -g "$GRUPO_RECURSOS" -n "$CLUSTER" \
  --file "$KUBECONFIG" --only-show-errors

# Pod de herramientas en el namespace del Secret de la base (default): la imagen postgres no cumple
# la política restricted del namespace de la aplicación. La contraseña llega desde el Secret, no
# desde la definición del pod.
kubectl delete pod "$pod" -n "$NAMESPACE" --ignore-not-found --wait=true
kubectl apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  namespace: $NAMESPACE
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 999
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: postgres
      image: $IMAGEN
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: ["ALL"]
      env:
        - name: PGHOST
          value: "$PG_HOST"
        - name: PGPORT
          value: "$PG_PUERTO"
        - name: PGUSER
          value: "$DB_USUARIO"
        - name: PGDATABASE
          value: "$DB_NOMBRE"
        - name: PGSSLMODE
          value: require
        - name: PGPASSWORD
          valueFrom:
            secretKeyRef:
              name: "$SECRETO_NOMBRE"
              key: "$SECRETO_CLAVE"
EOF
kubectl wait "pod/$pod" -n "$NAMESPACE" --for=condition=Ready --timeout=2m

# ---- Guarda ----
esquema=$(kubectl exec "$pod" -n "$NAMESPACE" -- \
  psql -v ON_ERROR_STOP=1 -tAc "SELECT to_regclass('public.django_migrations') IS NOT NULL")
if [ "$esquema" = "t" ]; then
  echo "GUARDA: la base $DB_NOMBRE ya tiene el esquema de Django (django_migrations). No se restaura."
  exit 0
fi

# ---- Restauración ----
echo "Base $DB_NOMBRE sin esquema: se restaura s3://$BUCKET/$CLAVE (versión $VERSION_RESPALDO)"
aws s3api get-object --bucket "$BUCKET" --key "$CLAVE" --version-id "$VERSION_RESPALDO" \
  "$trabajo/respaldo.dump" >/dev/null
# --no-owner --no-acl: los objetos quedan a nombre del usuario que restaura.
# --single-transaction: si algo falla, no queda una restauración a medias.
kubectl exec -i "$pod" -n "$NAMESPACE" -- \
  pg_restore --no-owner --no-acl --single-transaction --exit-on-error -d "$DB_NOMBRE" \
  < "$trabajo/respaldo.dump"
echo "RESTAURADO: s3://$BUCKET/$CLAVE (versión $VERSION_RESPALDO) en $DB_NOMBRE"
