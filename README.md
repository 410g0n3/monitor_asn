# monitor_asn

Monitor en Bash para vigilar los **prefijos BGP anunciados** y el **estado RPKI/ROA** de un ASN mediante la API de RIPEstat, enviando alertas a **Telegram** únicamente cuando se detectan cambios.

## Características

- **Control de cambios en prefijos:** detecta altas (`[+]`) y bajas (`[-]`) respecto a la ejecución anterior.
- **Validación RPKI/ROA con estado:** comprueba cada prefijo anunciado contra `rpki-validation` y notifica solo cambios de estado (`[ALERT]`, `[API_ERROR]`, `[FIXED]`, `[WITHDRAWN]`).
- **Aviso inicial de línea base:** si en la primera ejecución ya existen prefijos con ROA no válido o error de consulta, envía un reporte inicial.
- **Tolerante a fallos:** timeouts y reintentos en `curl`, verificación real de la respuesta de Telegram (`"ok": true`), recorte automático de mensajes por debajo del límite de 4096 caracteres y código de salida `1` ante fallos para alertar a `cron`/`systemd`.
- **Seguro para producción:** bloqueo de concurrencia con `flock`, normalización de ASN (acepta `65002` o `AS65002`) y directorio de estado independiente.

## Requisitos

Asegúrate de tener instaladas las siguientes utilidades (el script las verifica al arrancar):

- `bash`
- `curl`
- `jq`
- `diff`, `cmp`, `sort`, `sed`, `grep`, `awk`
- `flock` (incluido en `util-linux`)

En Debian/Ubuntu:

```bash
sudo apt update && sudo apt install -y curl jq diffutils util-linux gawk
```

## Instalación

1. Copia el script a `/usr/local/bin` y dale permisos de ejecución:

```bash
sudo install -m 0755 monitor_asn.sh /usr/local/bin/monitor_asn.sh
```

2. Crea los directorios de configuración y estado:

```bash
sudo mkdir -p /etc/monitor_asn /var/lib/monitor_asn
```

3. Comprueba la sintaxis del script:

```bash
bash -n /usr/local/bin/monitor_asn.sh
```

## Configuración

Crea el archivo `/etc/monitor_asn/env` (o un `.env` junto al script si prefieres ejecución local):

```bash
sudo nano /etc/monitor_asn/env
```

Contenido:

```bash
ASN="AS65002"
TELEGRAM_BOT_TOKEN="123456789:ABCdefGHIjklMNOpqrsTUVwxyz"
TELEGRAM_CHAT_ID="-1001234567890"
STATE_DIR="/var/lib/monitor_asn"
```

Protege el archivo para que solo el usuario que ejecuta el monitor pueda leer el token:

```bash
sudo chown -R "$USER":"$USER" /etc/monitor_asn /var/lib/monitor_asn
chmod 600 /etc/monitor_asn/env
```

### Variables disponibles

| Variable | Obligatoria | Descripción | Valor por defecto |
| --- | --- | --- | --- |
| `ASN` | Sí | Número de ASN a monitorizar (con o sin prefijo `AS`). | — |
| `TELEGRAM_BOT_TOKEN` | Sí | Token del bot obtenido con `@BotFather`. | — |
| `TELEGRAM_CHAT_ID` | Sí | ID del chat o grupo destino. | — |
| `STATE_DIR` | No | Directorio escribible donde se guardan los archivos de estado y el lockfile. | `/var/lib/monitor_asn` |
| `ENV_FILE` | No | Ruta al archivo de variables de entorno. | `.env` junto al script |

## Ejecución manual (primera prueba)

Ejecuta el script una primera vez para generar la línea base en `STATE_DIR`:

```bash
ENV_FILE=/etc/monitor_asn/env /usr/local/bin/monitor_asn.sh
```

En este primer arranque:
- Se crean `old_prefixes_<ASN>.txt` y `old_roas_<ASN>.txt`.
- Si ya hay prefijos con ROA no válido o error de API, recibirás una alerta inicial en Telegram.

## Automatización cada hora (`cron`)

Abre el crontab del usuario que ejecutará el monitor (`crontab -e`):

```cron
0 * * * * /usr/local/bin/monitor_asn.sh >> /var/lib/monitor_asn/monitor_asn.log 2>&1
```

## Significado de las alertas

### Prefijos anunciados
- `[+] <prefijo>`: prefijo nuevo anunciado por el ASN.
- `[-] <prefijo>`: prefijo retirado (dejó de anunciarse).

### Estado RPKI/ROA
- `[ALERT] <prefijo> (<estado>)`: el prefijo pasó a estado `invalid_asn`, `invalid_length` o `unknown`.
- `[API_ERROR] <prefijo>`: RIPEstat no devolvió una respuesta válida al comprobar ese prefijo.
- `[FIXED] <prefijo>`: el prefijo sigue anunciado y ahora su ROA es `valid`.
- `[WITHDRAWN] <prefijo>`: el prefijo tenía una incidencia ROA y dejó de anunciarse.

## Códigos de salida

- `0`: ejecución completada correctamente (con o sin cambios).
- `1`: error de dependencias, configuración inválida, fallo consultando RIPEstat, instancia ya en ejecución (`flock`) o error al enviar una alerta a Telegram (en cuyo caso no se actualiza el estado para reintentar en la siguiente ejecución).

## Recomendations
For a more professional tool, check out: https://github.com/nttgin/BGPalerter
