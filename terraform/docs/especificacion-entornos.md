# Especificación de los entornos: formato

`terraform/entorno/especificacion.json` dice qué tiene que ser igual en todos los entornos de la capa de entorno, qué puede variar y dentro de qué margen, y qué no se compara. Es un archivo de datos que leen los scripts con `jq`. Este documento describe su formato y cómo mantenerlo.

Terraform no lo lee. Solo carga archivos `.tf` y `.tf.json` del directorio de una raíz (`terraform/entorno/azure/<configuración>/<entorno>/`) o de un módulo (`terraform/entorno/azure/<configuración>/modulos/<módulo>/`), y este archivo es `.json` y está en `terraform/entorno/`, que no es ninguna de las dos cosas. Lo lee `scripts/comprobar-entornos.sh`, que compara cada entorno con él (sección «Comprobación» de `terraform/README.md`). Sus valores no cuentan como valores de un entorno en el código: la comprobación 5 no busca en archivos `.json`.

## Estructura
```json
{
  "formato": 1,
  "descripcion": "...",
  "configuraciones": ["azure/infraestructura", "azure/aplicacion"],
  "registros": { "hoja": "...", "carpeta": "...", "codigo": [ ... ] },
  "invariantes":           { "descripcion": "...", "entradas": [ ... ] },
  "parametros_permitidos": { "descripcion": "...", "entradas": [ ... ] },
  "fuera_de_alcance":      { "descripcion": "...", "entradas": [ ... ] }
}
```

| Campo | Contenido |
|---|---|
| `formato` | Versión del formato. Un script que no la conoce no lee el archivo |
| `configuraciones` | Configuraciones de `terraform/entorno/`, como rutas relativas. Cada una tiene un directorio por entorno |
| `registros` | Dónde están los registros con que se comparan las entradas `recursos_terraform` e `inventario`. `hoja` es la hoja de la serie, de la que se toma el último ciclo correcto de cada entorno. `carpeta` es donde está la carpeta de cada ejecución, con el nombre de su `ejecucion`. `codigo` son las rutas que se comparan con la etiqueta de la serie del registro, para avisar si el código ha cambiado desde entonces. Rutas relativas a la raíz del repositorio |
| `invariantes` | Lo que es idéntico en todos los entornos de una configuración |
| `parametros_permitidos` | Lo que puede variar entre entornos, cada entrada con su margen |
| `fuera_de_alcance` | Lo que no se compara, cada entrada con el motivo |

Cada categoría tiene una `descripcion` y una lista de `entradas`. Toda entrada tiene:

| Campo | Contenido |
|---|---|
| `id` | Identificador único en todo el archivo, en minúsculas con guiones. Los scripts lo citan en sus líneas `OK` y `FALLO` |
| `tipo` | Qué describe la entrada (tabla siguiente) |
| `motivo` | Por qué la entrada está en su categoría. Obligatorio |

## Tipos de entrada
| `tipo` | Categorías | Campos propios | Qué se compara |
|---|---|---|---|
| `variable` | Las tres | `configuracion`; `variable`, un nombre o una lista; `campo`, opcional, para un atributo de una variable de tipo objeto | En invariantes, que el valor sea el mismo en todos los entornos, o que no esté asignado en ninguno y valga su `default`. En parámetros permitidos, que cumpla `margen` en cada entorno |
| `codigo` | `invariantes` | `comprobacion` y sus parámetros (tabla «Comprobaciones de código») | Una de las comprobaciones de código de `scripts/comprobar-entornos.sh` |
| `modulos` | `invariantes` | `configuracion`; `modulos`, un objeto nombre de la llamada → `source` | Que el `main.tf` de cada entorno llama exactamente a esos módulos con esos `source` |
| `control` | `invariantes` | `archivo`; `contiene` y `no_contiene`, listas de expresiones regulares extendidas (`grep -E`) | Que el archivo contiene todas las de `contiene` y ninguna de `no_contiene`. Son los controles de seguridad que fija el código, sin variable que los gobierne |
| `recursos_terraform` | `invariantes` | `configuracion`; `registro`, el log de apply; `comunes`, las direcciones de todos los entornos; `segun`, opcional: `variable` y, por cada valor, las direcciones que añade | Que las direcciones con `Creation complete` del log, enmascaradas, son las `comunes` más las de `segun` para el valor del entorno |
| `inventario` | `invariantes` | `registro`, el inventario; `etiqueta`, el valor de la etiqueta `entorno`; `excluir_etiqueta`, el valor de esa etiqueta en las filas que no se comparan (las de la capa base); `recursos`, lista de `tipo`, `nombre` y `grupo` | Que las filas restantes llevan `etiqueta` y son exactamente esas, una por recurso, con los nombres enmascarados |
| `generado` | `fuera_de_alcance` | `mascara`: `tipo`, opcional, un tipo de recurso o una lista; `patron`, una expresión regular; `token` | Nada: el `patron` se sustituye por el `token` antes de comparar nombres y direcciones. Sin `tipo`, la máscara se aplica a todo |
| `nota` | `fuera_de_alcance` | — | Nada: deja escrito lo que no se compara y no es una variable ni un nombre generado |

Una variable de tipo objeto puede repartirse entre categorías por atributos. Por ejemplo, `subred_cluster` tiene `nombre` en invariantes y `prefijo` en parámetros permitidos. En ese caso cada atributo lleva su propia entrada con `campo`.

## Comprobaciones de código
| `comprobacion` | Parámetros |
|---|---|
| `estructura` | `excluir`: archivos y directorios que no se comparan entre los directorios de entorno. `overlays`: `ruta` y `cantidad` de overlays de Kubernetes |
| `bloqueo` | `archivo`: el lock que tiene que ser idéntico byte a byte |
| `estado` | `clave`: la clave del estado en `backend.tf`, con los marcadores `{entorno}` y `{configuracion}` (el nombre del directorio de la configuración) |
| `valores_en_codigo` | `rutas` donde no puede aparecer ningún valor propio de un entorno, y `extensiones` de los archivos que se revisan |
| `catalogo` | `sql` y `conteos`: el catálogo y la referencia que tienen que concordar |

## Márgenes
`margen.tipo` dice qué se comprueba en cada entorno:

| `margen.tipo` | Campos | Se cumple si |
|---|---|---|
| `directorio` | — | El valor es el nombre del directorio del entorno |
| `enumeracion` | `valores` | El valor es uno de `valores` |
| `patron` | `regex` | El valor cumple la expresión regular, con `{entorno}` sustituido |
| `cidr` | `longitud`; `elementos`, opcional, para listas; `dentro_de` y `no_solapa`, opcionales, con referencias `variable` o `variable.campo` del mismo entorno | Cada rango tiene esa longitud de prefijo, la lista tiene esos elementos, cada rango está dentro de los de `dentro_de` y no se solapa con los de `no_solapa`. Una referencia a una lista usa su primer elemento |
| `nulo_si` | `variable`, `valor` | El valor es `null` si, y solo si, la variable vale `valor` en ese entorno |

## Marcadores y tokens
- **Marcadores** entre llaves: se sustituyen por el valor del entorno antes de comparar. Son `{entorno}`, `{etiqueta_entorno}` y `{ubicacion}`, de `terraform.tfvars` de la infraestructura, y `{configuracion}` en la comprobación `estado`.
- **Tokens** entre ángulos (`<hash>`, `<sufijo>`, `<id>`, `<guid>`): ocupan el sitio de una parte generada. El valor real se sustituye por el token con las máscaras de las entradas `generado` antes de comparar.

## Mantenimiento
La especificación es exhaustiva: cada variable declarada en los `variables.tf` de una configuración aparece en exactamente una entrada, en una de las tres categorías. Las variables de tipo objeto repartidas por atributos aparecen una vez por atributo.

| Cambio en el código | Cambio en la especificación |
|---|---|
| Variable nueva | Una entrada en su categoría, con su `motivo`. Si puede variar, con su `margen` |
| Un invariante pasa a variar entre entornos | Se mueve a `parametros_permitidos`, con un `margen` que lo acote |
| Recurso de Terraform nuevo o retirado | La lista `comunes` de su `recursos_terraform`, o la de `segun` si depende de una variable |
| Recurso nuevo en la nube con la infraestructura en pie | La lista `recursos` de `inventario`. Si su nombre tiene una parte generada, también una entrada `generado` |
| Módulo nuevo o renombrado | Su entrada `modulos` |
| Control de seguridad nuevo o movido | Una entrada `control`, o el `archivo` y las expresiones de la existente |

Comprobación del archivo: `jq -e . terraform/entorno/especificacion.json` termina con código `0`, y `jq -r '[.invariantes, .parametros_permitidos, .fuera_de_alcance | .entradas[].id] | group_by(.) | map(select(length > 1)) | .[][0]' terraform/entorno/especificacion.json` no devuelve nada (ningún `id` repetido).
