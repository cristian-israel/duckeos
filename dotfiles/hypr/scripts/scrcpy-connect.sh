#!/usr/bin/env bash
# ==============================================================================
# Universal Android Mirroring Launcher (scrcpy + USB / Tailscale Auto-Discovery)
#
# Descobre automaticamente dispositivos Android conectados via USB ou presentes
# na rede Tailscale (qualquer aparelho Android da tailnet), localiza a porta
# dinâmica da Depuração por Wi-Fi (Android 11+) ou 5555 e inicia o scrcpy.
# ==============================================================================

set -uo pipefail

export PATH="$PATH:/run/current-system/sw/bin:$HOME/.nix-profile/bin:/etc/profiles/per-user/$USER/bin"

SC_CLASS_REGEX='^(\.scrcpy-wrapped|scrcpy)$'

notify_user() {
    local urgency="$1"
    local title="$2"
    local body="$3"
    if command -v notify-send >/dev/null 2>&1; then
        notify-send -u "$urgency" -a "Android (scrcpy)" -i "phone" "$title" "$body" 2>/dev/null || true
    fi
}

run_scrcpy() {
    local serial="$1"
    shift || true

    local win_args=()
    local mon_h=""
    if command -v hyprctl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
        mon_h=$(hyprctl -j monitors 2>/dev/null | jq -r '[.[] | select(.focused == true)][0] | ((.height / (.scale // 1)) * 0.82 | floor) // empty' 2>/dev/null || true)
    fi
    if [[ "$mon_h" =~ ^[0-9]+$ ]] && [ "$mon_h" -ge 480 ]; then
        win_args+=(--window-height "$mon_h")
    fi

    if command -v uwsm >/dev/null 2>&1; then
        exec uwsm app -- scrcpy -s "$serial" "${win_args[@]}" "$@"
    else
        exec scrcpy -s "$serial" "${win_args[@]}" "$@"
    fi
}

# 1. Alterna visibilidade (minimizar / restaurar) se já existir uma janela do scrcpy aberta
HIDDEN_WS="special:android"
if [ "${1:-}" != "--new" ] && command -v hyprctl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    active_ws=$(hyprctl -j activeworkspace 2>/dev/null | jq -r '.id // empty')
    win_info=$(hyprctl -j clients 2>/dev/null | jq -r --arg pat "$SC_CLASS_REGEX" '
        [.[] | select(.class | test($pat; "i"))][0]
        | select(. != null)
        | [.address, (.workspace.id | tostring), .workspace.name, (if .pinned then "1" else "0" end)]
        | @tsv
    ')

    if [ -n "$win_info" ]; then
        IFS=$'\t' read -r existing_addr win_ws_id win_ws_name win_pinned <<< "$win_info"

        if [ "$win_ws_name" != "$HIDDEN_WS" ] && [ "$win_ws_id" = "$active_ws" ]; then
            # Está visível no workspace atual -> minimiza (oculta em special:android mantendo conexão ativa)
            if [ "$win_pinned" = "1" ]; then
                hyprctl dispatch pin "address:$existing_addr" >/dev/null 2>&1 || true
            fi
            hyprctl dispatch movetoworkspacesilent "${HIDDEN_WS},address:${existing_addr}" >/dev/null 2>&1 || true
        else
            # Está minimizado (ou em outro workspace) -> traz para o workspace atual e foca
            if [ -n "$active_ws" ]; then
                hyprctl dispatch movetoworkspacesilent "${active_ws},address:${existing_addr}" >/dev/null 2>&1 || true
            fi
            hyprctl dispatch alterzorder "top,address:${existing_addr}" >/dev/null 2>&1 || true
            hyprctl dispatch focuswindow "address:${existing_addr}" >/dev/null 2>&1 || true
        fi
        exit 0
    fi
fi
[ "${1:-}" = "--new" ] && shift

# Evita múltiplas varreduras simultâneas caso o atalho seja pressionado repetidamente
LOCK_FILE="${XDG_RUNTIME_DIR:-/tmp}/scrcpy-connect.lock"
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    exit 0
fi

# Garante o daemon do ADB ativo
adb start-server >/dev/null 2>&1 || true

# ------------------------------------------------------------------------------
# 2. Coleta candidatos: USB físico + dispositivos Android da tailnet (Tailscale)
# Formato interno de cada item: TIPO|IDENTIFICADOR|NOME_EXIBICAO
# ------------------------------------------------------------------------------
declare -a CANDIDATES=()

# 2a. Dispositivos Android conectados via cabo USB (serial sem ':' e sem 'emulator-')
while IFS= read -r line; do
    [ -z "$line" ] && continue
    serial=$(echo "$line" | awk '{print $1}')
    if [[ "$serial" != *:* ]] && [[ "$serial" != emulator-* ]]; then
        model=$(echo "$line" | sed -n 's/.*model:\([^ ]*\).*/\1/p' | tr '_' ' ')
        [ -z "$model" ] && model="$serial"
        CANDIDATES+=("usb|${serial}|USB • ${model} (${serial})")
    fi
done < <(adb devices -l 2>/dev/null | awk 'NR>1 && $2 == "device" {print $0}')

# 2b. Dispositivos Android na conta Tailscale
if command -v tailscale >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    ts_json=$(tailscale status --json 2>/dev/null || true)
    if [ -n "$ts_json" ]; then
        # Prioriza aparelhos marcados como Online; se nenhum estiver Online, lista todos os Android da tailnet (caso em Doze/idle profundo)
        ts_peers=$(echo "$ts_json" | jq -r '
            [ (.Peer // {})[] | select((.OS // "" | ascii_downcase) == "android") ] as $all
            | ([$all[] | select(.Online == true)] | if length > 0 then . else $all end)
            | .[]
            | ([.TailscaleIPs[]? | select(contains(":") | not)][0] // empty) as $ip
            | select($ip != "")
            | "\($ip)\t\(.HostName // .DNSName // $ip)"
        ' 2>/dev/null || true)

        while IFS=$'\t' read -r ip host; do
            [ -z "$ip" ] && continue
            CANDIDATES+=("tailscale|${ip}|Tailscale • ${host} (${ip})")
        done <<< "$ts_peers"
    fi
fi

# 2c. Fallback: sessão ADB TCP/IP já ativa fora do Tailscale (ex: LAN local)
if [ "${#CANDIDATES[@]}" -eq 0 ]; then
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        serial=$(echo "$line" | awk '{print $1}')
        model=$(echo "$line" | sed -n 's/.*model:\([^ ]*\).*/\1/p' | tr '_' ' ')
        [ -z "$model" ] && model="$serial"
        CANDIDATES+=("adb-tcp|${serial}|Rede • ${model} (${serial})")
    done < <(adb devices -l 2>/dev/null | awk 'NR>1 && $2 == "device" && $1 ~ /:/ {print $0}')
fi

if [ "${#CANDIDATES[@]}" -eq 0 ]; then
    notify_user "normal" "Nenhum Android encontrado" "Conecte um aparelho via USB ou ative o Tailscale no celular e neste PC."
    exit 1
fi

# ------------------------------------------------------------------------------
# 3. Seleção do dispositivo (automática se houver 1; menu Fuzzel se houver 2+)
# ------------------------------------------------------------------------------
CHOSEN="${CANDIDATES[0]}"

if [ "${#CANDIDATES[@]}" -gt 1 ]; then
    if command -v fuzzel >/dev/null 2>&1; then
        menu_input=""
        for item in "${CANDIDATES[@]}"; do
            label="${item#*|*|}"
            menu_input+="${label}"$'\n'
        done
        selected_label=$(printf "%s" "$menu_input" | sed '/^$/d' | fuzzel --dmenu --prompt "Android ❯ " 2>/dev/null || true)
        [ -z "$selected_label" ] && exit 0

        for item in "${CANDIDATES[@]}"; do
            label="${item#*|*|}"
            if [ "$label" = "$selected_label" ]; then
                CHOSEN="$item"
                break
            fi
        done
    fi
fi

KIND="${CHOSEN%%|*}"
REST="${CHOSEN#*|}"
TARGET_ID="${REST%%|*}"
DISPLAY_LABEL="${REST#*|}"

# Se for USB ou sessão TCP já pronta, abre direto
if [ "$KIND" = "usb" ] || [ "$KIND" = "adb-tcp" ]; then
    flock -u 9
    run_scrcpy "$TARGET_ID" "$@"
fi

# ------------------------------------------------------------------------------
# 4. Conexão via Tailscale: reaproveita sessão ativa ou descobre porta via nmap
# ------------------------------------------------------------------------------
TS_IP="$TARGET_ID"

# 4a. Verifica se já existe conexão ADB saudável para este IP (instantâneo)
existing_serial=$(adb devices 2>/dev/null | awk -v ip="$TS_IP" 'NR>1 && index($1, ip ":") == 1 {print $1; exit}')
if [ -n "$existing_serial" ]; then
    if timeout 2 adb -s "$existing_serial" get-state >/dev/null 2>&1; then
        flock -u 9
        run_scrcpy "$existing_serial" "$@"
    else
        adb disconnect "$existing_serial" >/dev/null 2>&1 || true
    fi
fi

# 4b. Escaneia porta 5555 e faixa dinâmica da Depuração por Wi-Fi (30000-49999)
notify_user "low" "Conectando ao Android..." "Localizando porta ADB em ${DISPLAY_LABEL#Tailscale • }..."

if ! command -v nmap >/dev/null 2>&1; then
    notify_user "critical" "nmap não encontrado" "O pacote nmap é necessário para descobrir a porta dinâmica da Depuração por Wi-Fi."
    exit 1
fi

OPEN_PORTS=$(nmap -Pn -T4 --min-rate 1500 --max-retries 2 -p 5555,30000-49999 --open -oG - "$TS_IP" 2>/dev/null \
    | grep -oE '[0-9]+/open' \
    | cut -d/ -f1 || true)

if [ -z "$OPEN_PORTS" ]; then
    notify_user "normal" "Porta ADB não encontrada" "Nenhuma porta aberta em ${DISPLAY_LABEL#Tailscale • }. Verifique se a Depuração por Wi-Fi está ativa no celular."
    exit 1
fi

CONNECTED_SERIAL=""
for port in $OPEN_PORTS; do
    endpoint="${TS_IP}:${port}"
    adb connect "$endpoint" >/dev/null 2>&1 || true
    if timeout 3 adb -s "$endpoint" get-state >/dev/null 2>&1; then
        CONNECTED_SERIAL="$endpoint"
        break
    fi
    adb disconnect "$endpoint" >/dev/null 2>&1 || true
done

if [ -z "$CONNECTED_SERIAL" ]; then
    ports_inline=$(echo "$OPEN_PORTS" | tr '\n' ' ' | xargs)
    notify_user "normal" "Pareamento ADB necessário" "Porta(s) aberta(s) (${ports_inline}), mas conexão recusada. Pareie antes com: adb pair ${TS_IP}:<PORTA_PAREAMENTO>"
    exit 1
fi

flock -u 9
run_scrcpy "$CONNECTED_SERIAL" "$@"
