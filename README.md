# GymScreen

GymScreen es una aplicación web para entrenar en un gimnasio en casa. Hoy ofrece un catálogo de ejercicios que se puede explorar por grupo muscular, con la imagen, la descripción y videos de ejemplo de cada ejercicio. Las secciones de Rutinas, A entrenar e Historial están reservadas en la interfaz para próximas versiones.

La aplicación está pensada para desplegarse en Azure, sobre AKS, con un entorno local (`local`) y dos entornos en la nube (`dev` y `prod`).

## Descripción técnica

### Componentes

La aplicación tiene tres capas y depende de dos servicios gestionados de Azure para su configuración.

```
 Navegador
    │  HTML/JS estático
    ▼
┌──────────────────┐   HTTP/JSON    ┌───────────────────────┐   SQL    ┌──────────────┐
│ Frontend (SPA)   │ ─────────────► │ Backend API           │ ───────► │ PostgreSQL   │
│ React + Vite     │   /api/v1/     │ Django + DRF          │          │ (única capa  │
│ sin estado       │                │ sin estado            │          │  con estado) │
└──────────────────┘                └───────────────────────┘          └──────────────┘
                                         │ al arrancar
                                         ▼
                             Azure Key Vault (secretos)
                             Azure App Configuration (parámetros)
```

| Componente | Tecnología | Responsabilidad | ¿Guarda estado? |
|---|---|---|---|
| Frontend | React 19, TypeScript, Vite 8, Tailwind CSS 4, React Router 7 | SPA que consume la API. Se compila a archivos estáticos (`npm run build` → `dist/`). | No |
| Backend API | Python 3.13, Django 5.2, Django REST Framework 3.18 | API REST de solo lectura en `/api/v1/` y panel de administración (`/admin`) para editar el catálogo. | No. Todo el estado vive en la base de datos. |
| Base de datos | PostgreSQL 18 (en local y en Azure Flexible Server) | Catálogo de ejercicios, usuarios del admin, sesiones y el historial de migraciones. | **Sí** |
| Configuración | Azure Key Vault y Azure App Configuration; en la recuperación, AWS Secrets Manager y Parameter Store (en local, el archivo `backend/env.local`) | Credenciales y parámetros por entorno (`ENV` = `local`, `dev`, `prod` o `recuperacion`). | Fuera de la aplicación |

Las partes que más importan para el despliegue:

- **Configuración centralizada y fail-fast** ([backend/gymscreen/gymscreen/config.py](backend/gymscreen/gymscreen/config.py)):
  - Al arrancar, el backend carga una sola vez toda su configuración en un diccionario de solo lectura (`CONFIG`).
  - Los secretos (`DJANGO_SECRET_KEY`, `DB_PASSWORD`) vienen de Key Vault. Key Vault no admite guion bajo en los nombres, así que se guardan como `DJANGO-SECRET-KEY` y `DB-PASSWORD`.
  - Los parámetros (`ALLOWED_HOSTS`, `DB_NAME`, `DB_HOST`, `DB_PORT`, `DB_USER`, `CORS_ALLOWED_ORIGINS`) vienen de App Configuration, filtrados por la etiqueta del entorno.
  - Una variable de entorno con el nombre de un parámetro lo sustituye; por ejemplo, `ALLOWED_HOSTS` en el ConfigMap de Kubernetes. Los secretos no se pueden sustituir así.
  - Si falta un valor o un servicio no responde, el proceso termina al iniciar en lugar de fallar más tarde en una petición. Así, un contenedor mal configurado no llega a quedar listo.
  - `ENV` decide la fuente, y solo él: `dev` y `prod` leen siempre de Azure, y `recuperacion`, siempre de AWS. Con `recuperacion`:
    - los secretos vienen de Secrets Manager, con el nombre `<AWS_SECRETS_PREFIX>/<NOMBRE>`;
    - los parámetros vienen de Parameter Store, con un parámetro por nombre bajo `AWS_PARAMETERS_PREFIX`;
    - la región es `AWS_REGION`, y las tres variables son obligatorias.
- **Autenticación hacia Azure sin credenciales en el código:**
  - El backend usa `DefaultAzureCredential`.
  - En AKS usa Workload Identity: los pods del backend y el Job de migraciones corren con la ServiceAccount `backend`, vinculada a una identidad administrada con permisos de lectura sobre Key Vault y App Configuration. En el clúster no se guarda ninguna credencial.
  - En local se usa la sesión de Azure CLI, si hace falta.
- **Autenticación hacia AWS, igual sin credenciales:** el backend usa la cadena de credenciales por defecto de boto3. En EKS es la identidad de pod (EKS Pod Identity) de la ServiceAccount `backend`.
- **Comprobación de la configuración:** [backend/gymscreen/gymscreen/test_config.py](backend/gymscreen/gymscreen/test_config.py) comprueba de qué fuente lee cada `ENV` y cómo informa la rama de AWS de un valor que falta o de un servicio que falla. Usa dobles de los SDK de las dos nubes, sin red. No está en CI. Se lanza desde `backend/gymscreen`, con las dependencias del backend instaladas:
  ```bash
  python -m unittest -v gymscreen.test_config
  ```
  El registro de su ejecución está en `mediciones/evidencias/validacion-config-ep6.txt`.
- **Esquema versionado:**
  - El esquema de la base lo definen los modelos de Django ([backend/gymscreen/exercises/models.py](backend/gymscreen/exercises/models.py)).
  - Se aplica con las migraciones versionadas en [backend/gymscreen/exercises/migrations/](backend/gymscreen/exercises/migrations/).
  - No se edita SQL a mano.
- **Frontend estático:**
  - Se compila a archivos estáticos que sirve nginx en su contenedor.
  - En el clúster, el frontend y la API comparten origen: el Gateway envía `/api/v1` al backend y el resto al frontend. Por eso el frontend llama a la ruta relativa `/api/v1`, no necesita CORS y la misma imagen sirve para todos los entornos.
  - En local, `VITE_API_URL` (en `.env.local`) apunta al backend en otro puerto.

### Dependencias

Las versiones están fijadas para que el entorno se pueda reconstruir de forma idéntica:

| Ámbito | Archivo | Contenido |
|---|---|---|
| Python | [backend/.python-version](backend/.python-version) | 3.13.12 |
| Paquetes Python | [backend/requirements.txt](backend/requirements.txt) | Versiones exactas (`==`) |
| Node.js | [frontend/gymscreen/.nvmrc](frontend/gymscreen/.nvmrc) | v24.21.0 |
| Paquetes npm | [frontend/gymscreen/package-lock.json](frontend/gymscreen/package-lock.json) | Árbol completo resuelto (`npm ci`) |
| Esquema de BD | `exercises/migrations/` | Historial de migraciones |
| Datos del catálogo | [db/seed_data.sql](db/seed_data.sql) | Carga de datos de referencia |
| Conteos del catálogo | [db/conteos.json](db/conteos.json) | `exercise_count` por grupo muscular que produce `seed_data.sql`; referencia del criterio de respuesta en `dev` |

Dependencias del backend:

| Paquete | Uso |
|---|---|
| `Django` | Framework web, ORM, migraciones y admin |
| `djangorestframework` | API REST |
| `psycopg[binary]` | Driver de PostgreSQL; la variante `binary` incluye `libpq`, así que la imagen no necesita paquetes del sistema |
| `django-cors-headers` | Permite que el frontend, en otro origen, llame a la API (en local; en el clúster comparten origen) |
| `python-dotenv` | Lee `env.local` en el entorno local |
| `azure-identity` | Autenticación con Azure (Workload Identity / CLI) |
| `azure-keyvault-secrets` | Lectura de secretos |
| `azure-appconfiguration` | Lectura de parámetros |
| `gunicorn` | Servidor de aplicación en el contenedor (`runserver` es solo para desarrollo) |
| `whitenoise` | Sirve los archivos estáticos del admin cuando `DEBUG` está desactivado |

Servicios externos de los que depende la aplicación en ejecución:

- Azure Key Vault y Azure App Configuration, solo en `dev` y `prod`.
- YouTube y TikTok, para reproducir los videos de ejemplo. El navegador los incrusta directamente.
- Los servidores donde estén alojadas las imágenes de los ejercicios. La base guarda URLs completas.

### Recursos necesarios

| Recurso | Local | Nube (`dev` / `prod`) |
|---|---|---|
| Cómputo backend | Proceso `manage.py runserver` | Contenedor con Gunicorn en AKS (imagen `docker/backend`) |
| Frontend | Servidor de desarrollo de Vite (puerto 5173) | Contenedor con nginx en AKS (imagen `docker/frontend`), detrás del Gateway |
| Base de datos | PostgreSQL en WSL | PostgreSQL gestionado (p. ej. Azure Database for PostgreSQL) |
| Secretos | `backend/env.local` (no se sube al repositorio) | Azure Key Vault |
| Parámetros | `backend/env.local` | Azure App Configuration, con una etiqueta por entorno |
| Identidad | — | Identidad gestionada con acceso de lectura a Key Vault y App Configuration |
| Red | `localhost` | Acceso privado del backend a PostgreSQL (VNet) y a los servicios de Azure; entrada HTTP por un Gateway (Envoy) que reparte entre frontend y API |

La carga es ligera. El backend no guarda archivos en disco ni sesiones en memoria, así que puede escalar horizontalmente o reemplazarse sin perder información.

### Capa de datos: qué persiste

PostgreSQL es el **único componente con estado**. Todo lo demás se puede destruir y volver a crear a partir del repositorio y de la configuración en Azure.

Esta es la base, con los volúmenes actuales del entorno local:

| Tabla | Filas | Tipo de dato | Contenido |
|---|---|---|---|
| `muscle_group` | 10 | Referencia | Grupos musculares |
| `equipment` | 11 | Referencia | Aparatos y material (nombre, descripción, URL de imagen) |
| `exercise` | 79 | Referencia | Ejercicios (nombre, descripción, URL de imagen) |
| `exercise_video` | 86 | Referencia | URLs de videos de ejemplo por ejercicio |
| `exercise_musclegroup` | 87 | Referencia | Relación N:M ejercicio ↔ grupo muscular |
| `exercise_equipment` | 134 | Referencia | Relación N:M ejercicio ↔ equipo |
| `auth_user`, `auth_group`, `auth_permission` y sus tablas de relación | — | Operacional | Usuarios y permisos del panel de administración (contraseñas con hash) |
| `django_session` | — | Operacional | Sesiones abiertas en el admin |
| `django_admin_log` | — | Operacional | Bitácora de cambios hechos desde el admin |
| `django_content_type` | — | Sistema | Catálogo interno de modelos de Django |
| `django_migrations` | — | Sistema | Migraciones aplicadas; indica en qué versión está el esquema |

La integridad la garantiza la propia base:

- Claves foráneas con borrado en cascada desde `exercise` hacia sus videos y relaciones.
- Restricciones de unicidad en los nombres y en cada par de las tablas de relación.

Los datos son de dos tipos, y cada uno se recupera de forma distinta:

- **Datos de referencia (catálogo):**
  - Se pueden regenerar desde el repositorio: migraciones más `seed_data.sql`.
  - En `dev` y `prod` el catálogo se edita desde `/admin`. A partir de ese momento la fuente de verdad es la base de datos y no el script, por lo que también necesitan respaldo.
- **Datos operacionales:**
  - Hoy son los usuarios del admin, las sesiones y la bitácora.
  - No se pueden regenerar; solo se recuperan desde un respaldo.
  - Las secciones previstas (Rutinas, A entrenar, Historial) añadirán datos generados por los usuarios, como rutinas y entrenamientos realizados, que también son de este tipo. Con ellas crecerán el volumen y la importancia de la recuperación.

**Qué no está en la base de datos:**

| Elemento | Dónde está | Implicación para la recuperación |
|---|---|---|
| Secretos y parámetros | Key Vault y App Configuration | Al restaurar la base, las credenciales de Key Vault deben coincidir con las del servidor restaurado. |
| Imágenes de ejercicios y videos | Servicios externos; la base solo guarda la URL | No forman parte del respaldo. Si un enlace externo deja de existir, la interfaz muestra un placeholder o el botón "Ver video". |
| Imágenes de grupos musculares, logo y placeholder | Repositorio (`frontend/gymscreen/src/assets/`), incluidas en la compilación | Se recuperan al volver a compilar el frontend. |
| Código, esquema y datos iniciales | Repositorio Git | Se recuperan clonando el repositorio. |

### Reproducibilidad y recuperación

- **Arquitectura de tres capas en contenedores:** frontend estático, API sin estado y base relacional, más servicios gestionados de configuración. Tiene dependencias reales entre componentes (orden de arranque, conectividad, identidad, secretos) y, a la vez, es lo bastante acotada para desplegarla, destruirla y volver a crearla con facilidad.
- **El estado está concentrado en un solo punto.** Recuperar la aplicación se reduce a dos pasos:
  1. volver a desplegar los componentes sin estado desde el repositorio;
  2. restaurar PostgreSQL.

  El tiempo de reconstrucción de la infraestructura y el de restauración de datos se pueden medir por separado; juntos dan el tiempo total de recuperación (RTO). La pérdida de datos máxima (RPO) depende solo de la frecuencia de respaldo de PostgreSQL.
- **Todo lo necesario para reconstruir está versionado:** versiones del lenguaje, dependencias exactas, esquema como migraciones y datos iniciales como script. Dos despliegues desde el mismo commit deberían producir el mismo resultado.
- **Los errores de configuración se detectan al arrancar.** La carga fail-fast hace visible un despliegue incompleto (un secreto que falta, un servicio inaccesible) en el momento del arranque, y la plataforma puede reflejarlo como un contenedor que no queda listo.
- **La recuperación se puede verificar con criterios objetivos tras restaurar:**
  - las migraciones aplicadas en `django_migrations` coinciden con las del repositorio;
  - el número de filas por tabla coincide con el respaldo;
  - los endpoints responden con los mismos datos (por ejemplo, `exercise_count` de cada grupo muscular).
- **Hay dos estrategias de recuperación posibles,** porque conviven datos regenerables con datos que solo existen en la base:
  - volver a cargar el catálogo desde el script;
  - restaurar desde un respaldo, que es la única opción para los datos operacionales.

### Estado actual y pendientes para el despliegue en la nube

Implementado:

- API de solo lectura del catálogo.
- Panel de administración, accesible en el clúster solo mediante `kubectl port-forward`.
- Carga de configuración por entorno con Key Vault y App Configuration, con sustitución de parámetros por variables de entorno.
- CORS (solo necesario en local).
- Frontend con la sección de Ejercicios completa: grupos, lista por grupo y detalle con videos.
- Imágenes de contenedor del backend (Gunicorn, estáticos del admin con WhiteNoise) y del frontend (nginx), con usuario sin privilegios.
- Endpoints de salud para las sondas de Kubernetes: `/healthz` (proceso vivo) y `/readyz` (base de datos accesible).
- Logs a la salida estándar.
- Manifiestos de Kubernetes con Kustomize: una base común y un solo overlay para todos los entornos (`k8s/overlays/entorno/`), con Gateway API (Envoy Gateway), dominio y HTTPS (cert-manager y Let's Encrypt) y Job de migraciones.
- Capa de entorno en Terraform para `dev` y `prod`, con el mismo código en los dos: infraestructura (red, AKS, PostgreSQL, identidad) y aplicación (controladores, datos, despliegue, registro DNS y certificado). El apply termina cuando la API responde con los datos esperados. Ver [terraform/README.md](terraform/README.md).
- Datos al crear un entorno: `prod` restaura un respaldo de S3; `dev` nace sin datos operacionales y carga el catálogo desde `db/seed_data.sql`, con una guarda que no lo ejecuta sobre un catálogo con datos (el script vacía las tablas antes de insertar).
- Comprobación automática, en cada pull request, de que `dev` y `prod` solo difieren en valores declarados ([scripts/comprobar-entornos.sh](scripts/comprobar-entornos.sh)).

Pendiente:

- Pipeline de CI/CD: construir y subir las imágenes, y crear y destruir los entornos desde GitHub Actions.
- Respaldo de producción a S3 antes de destruir el entorno, como paso del workflow de destrucción. Mientras no exista, destruir `prod` pierde los datos escritos desde la última restauración.
- Recuperación en AWS. El entorno de recuperación (EKS y RDS, en `terraform/recuperacion/aws/`) y la capa de datos (sondeo, respaldo, restauración y contraste, en `scripts/recuperacion/`) están construidos y validados. Queda pendiente el procedimiento de recuperación: el workflow, el runbook manual y la conmutación del tráfico.
- Arnés del paso «Preparar la destrucción» de `.github/workflows/recuperacion.yml`.
  - **No lo tiene a propósito.** El paso está fuera de la medición, porque se mide de t1 a t4 y la preparación de la destrucción ocurre después. `scripts/recuperacion/desastre.sh` lleva arnés porque marca t1, y `scripts/recuperacion/comprobar-residuos.sh` porque acredita que no queda nada. Este paso no mide ni acredita nada, así que la asimetría es deliberada y no un olvido.
  - **El final limpio:** sacar su bloque `run` a un script bajo `scripts/recuperacion/` y ponerle arnés, para que la prueba corra contra el artefacto real y no contra una copia que puede divergir.
  - **Cuándo se decide:** al cerrar el sprint de la recuperación en AWS.

## Puesta en marcha local

Requisitos: WSL Ubuntu con PostgreSQL, pyenv (Python 3.13.12) y nvm (Node v24.21.0).

**Backend** (`backend/`):

1. Crear `backend/env.local` con `DJANGO_SECRET_KEY`, `DB_USER`, `DB_PASSWORD`, `ALLOWED_HOSTS`, `DB_NAME`, `DB_HOST`, `DB_PORT` y `CORS_ALLOWED_ORIGINS` (p. ej. `http://localhost:5173`).
2. `python -m venv venv && source venv/bin/activate && pip install -r requirements.txt`
3. `cd gymscreen && python manage.py migrate`
4. Cargar el catálogo (ver [Base de datos](#base-de-datos)).
5. `python manage.py createsuperuser` (opcional, para `/admin`)
6. `python manage.py runserver`

Después de actualizar el repositorio, volver a ejecutar `pip install -r requirements.txt` con el entorno virtual activo: las dependencias cambian (por ejemplo, `gunicorn` y `whitenoise`).

**Frontend** (`frontend/gymscreen/`):

1. Crear `.env.local` con `VITE_API_URL=http://localhost:8000/api/v1`.
2. `npm ci`
3. `npm run dev`. La aplicación queda en `http://localhost:5173`.

## Backend

### Base de datos

El esquema lo manejan las migraciones de Django; los datos del catálogo están en `db/seed_data.sql`.

Base nueva:
1. `python manage.py migrate`
2. `psql -h localhost -U <usuario> -d <base> -f db/seed_data.sql`

Recargar el catálogo (solo local): vuelve a correr el paso 2. Vacía y recarga las tablas de ejercicios sin tocar usuarios ni migraciones.

Cambios de esquema: edita `models.py`, luego `python manage.py makemigrations exercises` y `python manage.py migrate`. No se edita SQL a mano.

### Endpoints

Base: `/api/v1/`. Todos son de solo lectura (`GET`) y públicos.

| Método | Ruta | Descripción |
|---|---|---|
| GET | `/api/v1/equipment/` | Lista del equipo: `id`, `name`, `description`, `image`, `exercise_count` |
| GET | `/api/v1/equipment/{id}/` | Detalle de un aparato |
| GET | `/api/v1/muscle-groups/` | Lista de grupos musculares: `id`, `name`, `exercise_count` |
| GET | `/api/v1/muscle-groups/{id}/` | Detalle de un grupo muscular |
| GET | `/api/v1/exercises/` | Lista de ejercicios: `id`, `name`, `image`, `muscle_groups`, `equipment` |
| GET | `/api/v1/exercises/{id}/` | Detalle de un ejercicio; agrega `description` y `videos` |

Filtros de `/api/v1/exercises/` (combinables):

| Parámetro | Ejemplo | Descripción |
|---|---|---|
| `equipment` | `?equipment=3,5` | Ejercicios que usan cualquiera de esos aparatos |
| `muscle_group` | `?muscle_group=2,7` | Ejercicios que trabajan cualquiera de esos grupos |
| `search` | `?search=press` | Nombre contiene el texto (sin distinguir mayúsculas) |

Un id no numérico en `equipment` o `muscle_group` responde `400`.

## Frontend

| Ruta | Pantalla |
|---|---|
| `/ejercicios` | Catálogo con dos vistas: grupos musculares (`?vista=grupos`) o todos los ejercicios (`?vista=ejercicios`) |
| `/ejercicios/grupos/:id` | Ejercicios de un grupo muscular |
| `/ejercicios/:id` | Detalle del ejercicio: imagen, grupos, descripción y videos |
| `/rutinas`, `/entrenar`, `/historial` | Próximamente |

Videos: los enlaces de YouTube (`watch`, `shorts`, `youtu.be`) y los de TikTok con formato completo (`tiktok.com/@usuario/video/<id>`) se incrustan en la página. Cualquier otro enlace se muestra como un botón "Ver video" que abre una pestaña nueva.

## Contenedores y Kubernetes

| Carpeta | Contenido |
|---|---|
| [docker/backend/](docker/backend/) | `Dockerfile` (etapas: dependencias, `collectstatic`, imagen final con Gunicorn) y `Dockerfile.dockerignore` |
| [docker/frontend/](docker/frontend/) | `Dockerfile` (compilación con Node e imagen final con nginx sin privilegios), `nginx.conf` y `Dockerfile.dockerignore` |
| [k8s/cluster/](k8s/cluster/) | `GatewayClass` de Envoy Gateway y emisores de Let's Encrypt; se aplican una vez por clúster |
| [k8s/base/](k8s/base/) | Namespace, backend, frontend, Gateway, HTTPRoute y Job de migraciones, comunes a todos los entornos |
| [k8s/overlays/entorno/](k8s/overlays/entorno/) | El único overlay, el mismo para todos los entornos: imágenes, ConfigMap del backend, identidad, nombre de host, HTTPS, redirección y certificado. Los valores de cada entorno entran por marcadores `<...>` que rellena Terraform |

Las imágenes se construyen desde la raíz del repositorio. Cada `Dockerfile.dockerignore` deja pasar solo lo necesario: `env.local`, `creds.txt` y cualquier `.env*` quedan fuera.

```bash
docker build -f docker/backend/Dockerfile  -t gymscreen-backend .
docker build -f docker/frontend/Dockerfile -t gymscreen-frontend .
```

La imagen del backend no fija `ENV`: lo pone el overlay (`ENV=<entorno>`), con el valor del entorno. Sin configuración real, el contenedor falla al arrancar.

El overlay tiene marcadores sin rellenar, así que `kubectl kustomize k8s/overlays/entorno` no da manifiestos aplicables. Los renderiza la configuración de aplicación de Terraform con los valores de cada entorno (`terraform/entorno/azure/aplicacion/modulos/aplicacion/renderizar-overlay.sh`).

Rutas en el clúster: el Gateway envía `/api/v1` al backend y el resto al frontend. El admin no se publica; se accede con `kubectl port-forward svc/backend 8000:8000 -n gymscreen` y `http://localhost:8000/admin/`.

El procedimiento para crear, verificar y destruir un entorno con Terraform está en [terraform/docs/runbook-capa-entorno.md](terraform/docs/runbook-capa-entorno.md).

Documentos históricos, válidos en su commit y no en HEAD:
- [k8s/docs/runbook-despliegue-prueba-aks.md](k8s/docs/runbook-despliegue-prueba-aks.md): despliegue manual de prueba en AKS (sprint 1), commit `038a836`;
- [k8s/docs/runbook-linea-base-produccion.md](k8s/docs/runbook-linea-base-produccion.md): línea base manual del entorno de producción, con la que se midió el ciclo manual, etiqueta `linea-base-manual`.

## Infraestructura
La carpeta `terraform/` contiene la infraestructura como código: una capa base persistente en Azure y AWS, y una capa de entorno que crea y destruye cada entorno (`dev` y `prod` en Azure, con el mismo código y distintos valores, y el de recuperación en AWS, en `terraform/recuperacion/aws/`). La zona DNS está en AWS Route 53. Estructura, decisiones y notas de seguridad: [terraform/README.md](terraform/README.md).

## Scripts
Scripts auxiliares del proyecto, en `scripts/`:
- `inventario-recursos.sh`: lista los recursos del proyecto en Azure y AWS, y los que quedan fuera de la capa base al terminar una sesión.
- `comprobar-entornos.sh`: compara cada entorno con `terraform/entorno/especificacion.json`: el código (mismo código, mismos proveedores, estado atado a cada directorio y catálogo de referencia al día), las variables, los módulos, los controles de seguridad y los registros del último ciclo de cada entorno. Lo ejecuta en cada pull request el workflow `.github/workflows/comprobar-entornos.yml`.
- `validar-comprobar-entornos.sh`: valida `comprobar-entornos.sh` inyectando fallos controlados en copias temporales del repositorio.
- `verificar-funcional.sh`: comprueba la aplicación publicada: disponibilidad, consulta filtrada a la API y datos persistidos frente a una referencia. Lo ejecutan la verificación del workflow de despliegues y el paso 9 de un ciclo.
- `validar-verificar-funcional.sh`: valida `verificar-funcional.sh` contra una API simulada en local. Necesita `openssl`, como `validar-recuperacion-datos.sh`.
- `verificar-equivalencia.sh`: comprueba que un entorno en pie es el que declara, en cinco dimensiones: recursos, configuración efectiva, versiones, conectividad y funcionamiento. Deja un registro con una fila por comprobación. Lo ejecuta el paso 9 de un ciclo.
- `validar-verificar-equivalencia.sh`: valida `verificar-equivalencia.sh` con sustitutos de las herramientas de la nube y datos de ejemplo de un entorno correcto.
- `comprobar-congelacion.sh`: comprueba que lo que participa en una serie medida es idéntico a lo de su última etiqueta de congelación: el ciclo de Azure (`ciclo-automatizado-<n>`) o la recuperación en AWS (`recuperacion-<n>`, con `--serie recuperacion`). Es el primer paso de los workflows de la serie.
- `validar-comprobar-congelacion.sh`: valida `comprobar-congelacion.sh` en repositorios git temporales, con etiquetas y cambios controlados.
- `recuperacion/`: la recuperación en AWS fuera de Terraform.
  - Datos: el sondeo de pérdida de datos en el origen (`sondeo.sh`), el respaldo a S3 con instantánea exportada y manifiesto (`respaldo.sh`), la restauración en RDS comparada con el manifiesto (`restaurar.sh`) y el contraste del sondeo entre las dos bases (`contrastar-sondeo.sh`).
  - El desastre, que marca t0 y t1 y lanza el workflow de recuperación (`desastre.sh`).
  - El criterio de «no queda nada» después de destruirla (`comprobar-residuos.sh`).

  Ver «Recuperación en AWS» en [terraform/README.md](terraform/README.md) y el procedimiento en [terraform/docs/runbook-recuperacion.md](terraform/docs/runbook-recuperacion.md).
- `validar-recuperacion-datos.sh`: valida los scripts de datos de `recuperacion/` sin ninguna nube, contra dos PostgreSQL 18 en Docker y con dobles de las herramientas de la nube en `validar-recuperacion-datos/`. Tiene una pasada previa, `--permisiva`, contra una copia de los scripts que lo acepta todo: todos los casos de fallo tienen que fallar.
- `validar-desastre.sh`: valida `recuperacion/desastre.sh` con dobles de `az`, `kubectl`, `curl` y `gh` y un `sondeo.sh` falso, en `validar-desastre/`. Con la misma pasada previa.
- `validar-comprobar-residuos.sh`: valida `recuperacion/comprobar-residuos.sh` contra el `inventario-recursos.sh` de verdad, sin cambios, con dobles de `aws` y `az` en `validar-comprobar-residuos/`. Con la misma pasada previa.
- `validar-barrido.sh`: valida `terraform/recuperacion/aws/infraestructura/barrido.sh`, los barridos de la destrucción de la recuperación, con un doble de `aws` en `validar-barrido/`. Con la misma pasada previa.

## Conexión nube - github
### Entornos y variables en GitHub
Se crearon dos entornos en GitHub Actions, dev y prod. A partir de las salidas de la capa base se crearon variables de repositorio, que contienen identificadores y no secretos:
• Azure: AZURE_CLIENT_ID, AZURE_TENANT_ID, AZURE_SUBSCRIPTION_ID y ACR_SERVIDOR.
• AWS: AWS_ROLE_ARN, AWS_REGION, ECR_URL_BACKEND y ECR_URL_FRONTEND.

La autenticación de GitHub Actions frente a Azure y AWS se configuró con OIDC, de modo que cada ejecución recibe un token temporal y no se guardan credenciales fijas en el repositorio. En Azure se creó una aplicación con una entidad de servicio y credenciales federadas para los entornos dev y prod y para los pull requests. En AWS se creó el proveedor OIDC de GitHub y un rol cuya política de confianza limita el acceso al repositorio y a esos mismos entornos.

## Mejoras futuras
- Implementar una fecha de creacion y última actualización en las tablas de equipo y ejercicios
- Hacer que los ejercicios tengan su nombre en inglés y en españo dentro de la base de datos
- Se puede plantear la idea de filtrar los ejercicios por equipo en la sección de Ejercicios
- Usar un proveedor externo de DNS que no dependa de AWS o Azure
- Añadir workflow para apagar la base de datos

