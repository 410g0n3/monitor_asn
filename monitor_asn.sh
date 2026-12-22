#!/bin/bash
set -uo pipefail

# --- 0. VERIFICAR DEPENDENCIAS ---
for cmd in curl jq diff cmp sort sed grep flock awk; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "[!] Error: Falta la dependencia obligatoria '${cmd}'." >&2
        exit 1
    fi
done

# --- 1. CONFIGURACIÓN Y RUTAS ---
DIR_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ -z "${ENV_FILE:-}" ]; then
    if [ -f "${DIR_SCRIPT}/.env" ]; then
        ENV_FILE="${DIR_SCRIPT}/.env"
    elif [ -f "/etc/monitor_asn/env" ]; then
        ENV_FILE="/etc/monitor_asn/env"
    fi
fi

if [ -n "${ENV_FILE:-}" ]; then
    if [ ! -r "$ENV_FILE" ]; then
        echo "[!] Error: No hay permisos de lectura sobre '${ENV_FILE}'." >&2
        exit 1
    fi
    # shellcheck disable=SC1090
    source "$ENV_FILE"
fi

ASN="${ASN:-}"
TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-}"
TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID:-}"
STATE_DIR="${STATE_DIR:-/var/lib/monitor_asn}"

# Quitar prefijo AS/as si viene incluido y validar que sea numérico
ASN="${ASN#[Aa][Ss]}"
if ! [[ "$ASN" =~ ^[0-9]+$ ]]; then
    echo "[!] Error: ASN inválido ('${ASN}'). Debe ser numérico (ej. 65002 o AS65002)." >&2
    exit 1
fi

if [ -z "$TELEGRAM_BOT_TOKEN" ] || [ -z "$TELEGRAM_CHAT_ID" ]; then
    echo "[!] Error: Faltan TELEGRAM_BOT_TOKEN o TELEGRAM_CHAT_ID." >&2
    exit 1
fi

# Preparar directorio de estado escribible
if ! mkdir -p "$STATE_DIR" 2>/dev/null || [ ! -w "$STATE_DIR" ]; then
    echo "[!] Error: STATE_DIR ('${STATE_DIR}') no existe o no tiene permisos de escritura." >&2
    exit 1
fi

# --- 2. BLOQUEO DE CONCURRENCIA ---
LOCK_FILE="${STATE_DIR}/monitor_asn_${ASN}.lock"
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    echo "[!] Otra instancia ya está en ejecución para AS${ASN}. Saliendo." >&2
    exit 1
fi

ARCHIVO_ACTUAL="${STATE_DIR}/new_prefixes_${ASN}.txt"
ARCHIVO_ANTERIOR="${STATE_DIR}/old_prefixes_${ASN}.txt"
ARCHIVO_ROA_ACTUAL="${STATE_DIR}/new_roas_${ASN}.txt"
ARCHIVO_ROA_ANTERIOR="${STATE_DIR}/old_roas_${ASN}.txt"

CURL_OPTS=(--silent --show-error --fail --connect-timeout 10 --max-time 20 --retry 2 --retry-delay 2)
EXIT_CODE=0

# --- FUNCIÓN DE ENVÍO A TELEGRAM ---
send_telegram() {
    local text="$1"
    local max_len=3900

    if [ "${#text}" -gt "$max_len" ]; then
        text="${text:0:$max_len}"$'\n\n'"... [Mensaje recortado por límite de Telegram]"
    fi

    local resp rc ok_status err_desc
    resp=$(curl "${CURL_OPTS[@]}" \
        "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
        --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
        --data-urlencode "text=${text}")
    rc=$?

    if [ $rc -ne 0 ]; then
        echo "[!] Error HTTP/red enviando a Telegram (código curl: ${rc})." >&2
        return 1
    fi

    ok_status=$(echo "$resp" | jq -r '.ok // false' 2>/dev/null)
    if [ "$ok_status" != "true" ]; then
        err_desc=$(echo "$resp" | jq -r '.description // "Respuesta inválida"' 2>/dev/null)
        echo "[!] Telegram rechazó el mensaje: ${err_desc}" >&2
        return 1
    fi

    return 0
}

# --- 3. OBTENER PREFIJOS ANUNCIADOS ---
echo "[*] Consultando prefijos anunciados para AS${ASN}..."

contenido_api=$(curl "${CURL_OPTS[@]}" "https://stat.ripe.net/data/announced-prefixes/data.json?resource=AS${ASN}")
rc_api=$?

if [ $rc_api -ne 0 ] || [ -z "$contenido_api" ]; then
    echo "[!] Error crítico: fallo consultando RIPEstat (código curl: ${rc_api})." >&2
    exit 1
fi

estado_api=$(echo "$contenido_api" | jq -r '.status // "error"' 2>/dev/null)
if [ "$estado_api" != "ok" ]; then
    codigo_error=$(echo "$contenido_api" | jq -r '.status_code // "N/A"' 2>/dev/null)
    echo "[!] Error en la API de RIPEstat (status: ${estado_api}, code: ${codigo_error})." >&2
    exit 1
fi

echo "$contenido_api" | jq -r '.data.prefixes[].prefix' | sort -u > "$ARCHIVO_ACTUAL"

if [ ! -s "$ARCHIVO_ACTUAL" ]; then
    echo "[!] Error: La lista de prefijos está vacía." >&2
    exit 1
fi

# --- 4. COMPARAR PREFIJOS (ALTAS Y BAJAS) ---
if [ ! -f "$ARCHIVO_ANTERIOR" ]; then
    echo "[*] Primera ejecución (prefijos). Inicializando ${ARCHIVO_ANTERIOR}..."
    cp "$ARCHIVO_ACTUAL" "$ARCHIVO_ANTERIOR"
else
    if cmp -s "$ARCHIVO_ACTUAL" "$ARCHIVO_ANTERIOR"; then
        echo "[=] Sin cambios en los prefijos anunciados."
    else
        echo "[!] Cambio de prefijos detectado en AS${ASN}."
        diferencias=$(diff "$ARCHIVO_ANTERIOR" "$ARCHIVO_ACTUAL" | grep -E '^[<>]' | sed 's/^< /[-] /;s/^> /[+] /')
        msg_prefijos="🔄 Cambio de prefijos en AS${ASN}:"$'\n\n'"${diferencias}"

        if send_telegram "$msg_prefijos"; then
            echo "[*] Alerta de prefijos enviada a Telegram."
            cp "$ARCHIVO_ACTUAL" "$ARCHIVO_ANTERIOR"
        else
            echo "[!] No se actualiza ${ARCHIVO_ANTERIOR} para reintentar el aviso." >&2
            EXIT_CODE=1
        fi
    fi
fi

# --- 5. COMPROBAR ROAs (RPKI) CON CONTROL DE ESTADO ---
echo "[*] Comprobando estado RPKI/ROA de los prefijos anunciados..."
> "$ARCHIVO_ROA_ACTUAL"

while IFS= read -r prefix; do
    [ -z "$prefix" ] && continue

    rpki_resp=$(curl "${CURL_OPTS[@]}" "https://stat.ripe.net/data/rpki-validation/data.json?resource=${ASN}&prefix=${prefix}" 2>/dev/null)
    rc_rpki=$?

    if [ $rc_rpki -ne 0 ] || [ -z "$rpki_resp" ]; then
        echo "${prefix} api_error" >> "$ARCHIVO_ROA_ACTUAL"
        continue
    fi

    roa_status=$(echo "$rpki_resp" | jq -r '.data.status // "api_error"' 2>/dev/null)
    case "$roa_status" in
        valid)
            ;;
        invalid_asn|invalid_length|unknown)
            echo "${prefix} ${roa_status}" >> "$ARCHIVO_ROA_ACTUAL"
            ;;
        *)
            echo "${prefix} api_error" >> "$ARCHIVO_ROA_ACTUAL"
            ;;
    esac
done < "$ARCHIVO_ACTUAL"

sort -u -o "$ARCHIVO_ROA_ACTUAL" "$ARCHIVO_ROA_ACTUAL"

if [ ! -f "$ARCHIVO_ROA_ANTERIOR" ]; then
    echo "[*] Primera ejecución (ROAs). Evaluando línea base..."
    if [ -s "$ARCHIVO_ROA_ACTUAL" ]; then
        baseline_roas=""
        while IFS=' ' read -r p st; do
            if [ "$st" = "api_error" ]; then
                baseline_roas+="[API_ERROR] ${p} (no se pudo validar)"$'\n'
            else
                baseline_roas+="[ALERT] ${p} (${st})"$'\n'
            fi
        done < "$ARCHIVO_ROA_ACTUAL"

        msg_base="⚠️ Estado inicial RPKI/ROA en AS${ASN} (incidencias detectadas):"$'\n\n'"${baseline_roas}"
        if send_telegram "$msg_base"; then
            echo "[*] Aviso inicial de ROAs enviado a Telegram."
            cp "$ARCHIVO_ROA_ACTUAL" "$ARCHIVO_ROA_ANTERIOR"
        else
            echo "[!] No se inicializa ${ARCHIVO_ROA_ANTERIOR} para reintentar el aviso inicial." >&2
            EXIT_CODE=1
        fi
    else
        echo "[=] Todos los ROAs iniciales son válidos."
        cp "$ARCHIVO_ROA_ACTUAL" "$ARCHIVO_ROA_ANTERIOR"
    fi
else
    if cmp -s "$ARCHIVO_ROA_ACTUAL" "$ARCHIVO_ROA_ANTERIOR"; then
        echo "[=] Sin cambios en el estado de los ROAs."
    else
        echo "[!] Cambio de estado ROA detectado en AS${ASN}."
        roa_changes=""

        while IFS= read -r line; do
            sign="${line:0:1}"
            entry="${line:2}"
            p="${entry%% *}"
            st="${entry#* }"

            if [ "$sign" = ">" ]; then
                if [ "$st" = "api_error" ]; then
                    roa_changes+="[API_ERROR] ${p} (no se pudo validar)"$'\n'
                else
                    roa_changes+="[ALERT] ${p} (${st})"$'\n'
                fi
            elif [ "$sign" = "<" ]; then
                # Comprobación exacta de prefijo (sin regex)
                if awk -v p="$p" '$1 == p { found=1; exit } END { exit !found }' "$ARCHIVO_ROA_ACTUAL"; then
                    continue
                elif grep -qxF -- "$p" "$ARCHIVO_ACTUAL"; then
                    roa_changes+="[FIXED] ${p} (antes: ${st})"$'\n'
                else
                    roa_changes+="[WITHDRAWN] ${p} (dejó de anunciarse; antes: ${st})"$'\n'
                fi
            fi
        done < <(diff "$ARCHIVO_ROA_ANTERIOR" "$ARCHIVO_ROA_ACTUAL" | grep -E '^[<>]')

        if [ -n "$roa_changes" ]; then
            msg_roa="⚠️ Cambios RPKI/ROA en AS${ASN}:"$'\n\n'"${roa_changes}"

            if send_telegram "$msg_roa"; then
                echo "[*] Alerta de ROAs enviada a Telegram."
                cp "$ARCHIVO_ROA_ACTUAL" "$ARCHIVO_ROA_ANTERIOR"
            else
                echo "[!] No se actualiza ${ARCHIVO_ROA_ANTERIOR} para reintentar el aviso." >&2
                EXIT_CODE=1
            fi
        else
            cp "$ARCHIVO_ROA_ACTUAL" "$ARCHIVO_ROA_ANTERIOR"
        fi
    fi
fi

exit "$EXIT_CODE"#!/bin/bash

## Var declarations
ASN=?
## Your telegram bot information
bot_key=?
chatid=?

# Files
file_base="new_prefixes.txt"
file_back="old_prefixes.txt"


## Defining time interval to check
interval_time=8
end_time=$(date -u +"%Y-%m-%dT%H:%M")
start_time=$(date -u -d "$interval hours ago" +"%Y-%m-%dT%H:%M")

## Obtaining information through RIPE
echo "[?] Checking prefixes AS$ASN..."

content_api=$(curl -s "https://stat.ripe.net/data/announced-prefixes/data.json?resource=AS$ASN&starttime=$start_time&endtime=$end_time")

## checking that there is content in the response
if [ -z "$content_api" ]
then
	echo "[-] There is no data in answer"
	exit 1
fi

## checking that there is errors in the response
response_state=$(echo "$content_api" | jq -r '.status')

if [ "$response_state" == "error" ]
then
	error_status=$(echo "$content_api" | jq -r '.status_code')
	error_msg=$(echo "$content_api" | jq -r '.messages[][]' 2>/dev/null)

	echo "[!] Error. Status: $error_status"
	echo "[!] Message: $error_msg"
	exit 1
fi

## extract prefixes from content response and save into file
prefixes_asn=$(echo "$content_api" | jq -r  '.data.prefixes[].prefix' | tr ' ' '\n' | sort )

echo "$prefixes_asn" > $file_base

echo "Prefixes obtained and saved in $file_base"

## conditional to compare files
if cmp -s "$file_base" "$file_back"; then
	# if there is no changes
	message="[=] There is no changes on prefixes announcements."
	echo $message
else
	# Changes detected
	# echo "[!] Changes detected"
	# Check difference with diff
	message=$(diff "$file_back" "$file_base" | grep -E '^[<>]' | sed 's/^< /[-] /;s/^> /[+] /')
	message_2="[!] Changes detected on prefixes announcements. $message"

	echo $message_2

	curl -s "https://api.telegram.org/$bot_key/sendMessage?chat_id=$chatid" --data-urlencode "text=$message_2"
	echo "[!] Notification sended"
	cp "$file_base" "$file_back"
fi
