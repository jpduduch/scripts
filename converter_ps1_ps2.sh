#!/usr/bin/env bash
#
# Converte jogos de PS1/PS2 para .chd.
#
# Procura recursivamente, a partir da pasta indicada (ou a do script):
#   Fase 1: cada compactado (.zip, .7z, .rar) é extraído numa pasta
#           temporária, seus .iso/.cue viram .chd NA MESMA PASTA do
#           compactado, e então o compactado e a pasta temporária (com
#           todas as subpastas) são apagados. Se algo falhar, o compactado
#           é mantido e os .chd daquele compactado são descartados.
#   Fase 2: .iso/.cue soltos viram .chd na pasta onde estão.
#   Fase 3: apaga as pastas que ficaram vazias por causa do processo.
#
# Se já existir um .chd com o mesmo nome, os dois são mantidos e o novo
# recebe um número: "Jogo (1).chd", "Jogo (2).chd"...

# Uso: converter_ps1_ps2.sh [PASTA | ARQUIVO]
# PASTA: trabalha nela, recursivamente. ARQUIVO (.zip/.7z/.rar/.iso/.cue):
# converte só esse arquivo, na pasta dele. Sem argumento, usa a pasta onde
# este script está.
alvo=""   # arquivo único, se foi dado um
if [ $# -gt 1 ] || [ "$1" = "-h" ] || [ "$1" = "--help" ]; then
    echo "Uso: $(basename -- "$0") [PASTA | ARQUIVO]"
    exit 1
fi
if [ $# -eq 1 ] && [ -f "$1" ]; then
    case "${1,,}" in
        *.zip|*.7z|*.rar|*.iso|*.cue) ;;
        *) echo "Erro: tipo de arquivo não suportado: $1"; exit 1 ;;
    esac
    alvo="$(readlink -f -- "$1")"
    pasta_script="$(dirname -- "$alvo")"
elif [ $# -eq 1 ]; then
    pasta_script="$(cd -- "$1" 2>/dev/null && pwd)" || { echo "Erro: pasta ou arquivo não encontrado: $1"; exit 1; }
else
    pasta_script="$(cd -- "$(dirname -- "$(readlink -f -- "$0")")" && pwd)"
fi
cd -- "$pasta_script" || { echo "Erro: não consegui entrar em $pasta_script"; exit 1; }

falhas=()
pastas_tocadas=()   # pastas de onde algo foi removido
criados=()          # .chd criados na conversão em andamento
erros=0             # falhas da conversão em andamento

linha() { echo "================================================="; }

# Lista recursivamente arquivos com as extensões dadas (sem diferenciar
# maiúsculas), ignorando .git. Uso: achar_arquivos ARRAY PASTA ext1 ext2 ...
achar_arquivos() {
    local -n destino=$1; local raiz=$2; shift 2
    local args=() ext
    for ext in "$@"; do
        [ ${#args[@]} -gt 0 ] && args+=(-o)
        args+=(-iname "*.$ext")
    done
    mapfile -d '' -t destino < <(
        find "$raiz" -path "$raiz/.git" -prune -o -type f \( "${args[@]}" \) -print0 | sort -z
    )
}

# Mantém em ARRAY só o item que corresponde ao arquivo ARQ (caminho absoluto).
filtrar_unico() {
    local -n arr=$1; local arq="$2" item novo=()
    for item in "${arr[@]}"; do
        [ "$(readlink -f -- "$item")" = "$arq" ] && novo+=("$item")
    done
    arr=("${novo[@]}")
}

# Dependências
if ! command -v chdman >/dev/null 2>&1; then
    echo "Erro: 'chdman' não foi encontrado no PATH."
    exit 1
fi

sete_zip=""
for cmd in 7zz 7z 7za; do
    if command -v "$cmd" >/dev/null 2>&1; then sete_zip="$cmd"; break; fi
done

# Extrai o compactado ARQ para a pasta DESTINO.
extrair() {
    local arq="$1" destino="$2"
    case "${arq,,}" in
        *.zip)
            if command -v unzip >/dev/null 2>&1; then
                unzip -o -q -d "$destino" -- "$arq"
            elif [ -n "$sete_zip" ]; then
                "$sete_zip" x -y -bd -o"$destino" -- "$arq" >/dev/null
            else
                echo "  'unzip' e '7z' não encontrados."; return 1
            fi ;;
        *)
            if [ -n "$sete_zip" ]; then
                "$sete_zip" x -y -bd -o"$destino" -- "$arq" >/dev/null
            else
                echo "  '7z' não encontrado (instale p7zip ou 7zip)."; return 1
            fi ;;
    esac
}

# Devolve um caminho .chd livre em PASTA; se o nome já existe, enumera.
nome_livre() {
    local pasta="$1" base="$2" n=1 cand="$1/$2.chd"
    while [ -e "$cand" ]; do
        cand="$pasta/$base ($n).chd"
        n=$((n + 1))
    done
    echo "$cand"
}

# Converte todo .iso/.cue dentro de ORIGEM (recursivo).
# Os .chd vão para DESTINO, ou, se DESTINO for vazio, para a pasta de cada
# original. Se APAGAR=1, apaga os originais convertidos com sucesso.
# Atualiza as globais: criados, erros, falhas, pastas_tocadas.
converter_arvore() {
    local origem="$1" destino="$2" apagar="$3" unico="$4"
    local isos cues iso cue nome base dir_cue saida pasta_saida
    local faixas faixa faltando

    achar_arquivos isos "$origem" iso
    [ -n "$unico" ] && filtrar_unico isos "$unico"
    for iso in "${isos[@]}"; do
        nome="$(basename -- "$iso")"; base="${nome%.*}"
        pasta_saida="${destino:-$(dirname -- "$iso")}"
        saida="$(nome_livre "$pasta_saida" "$base")"

        echo "Convertendo (DVD): $iso"
        echo "  -> $saida"
        if chdman createdvd -i "$iso" -o "$saida"; then
            criados+=("$saida")
            if [ "$apagar" = 1 ]; then
                rm -f -- "$iso"
                pastas_tocadas+=("$(dirname -- "$iso")")
            fi
        else
            rm -f -- "$saida"
            erros=$((erros + 1))
            falhas+=("conversão falhou: $iso")
            echo "  FALHOU."
        fi
    done

    achar_arquivos cues "$origem" cue
    [ -n "$unico" ] && filtrar_unico cues "$unico"
    for cue in "${cues[@]}"; do
        nome="$(basename -- "$cue")"; base="${nome%.*}"
        dir_cue="$(dirname -- "$cue")"
        pasta_saida="${destino:-$dir_cue}"

        # Lê os nomes de arquivo declarados no .cue, com ou sem aspas
        mapfile -t faixas < <(
            tr -d '\r' < "$cue" | grep -iE '^[[:space:]]*FILE' |
            sed -E 's/^[[:space:]]*FILE[[:space:]]+"([^"]+)".*/\1/I; t
                    s/^[[:space:]]*FILE[[:space:]]+([^[:space:]]+).*/\1/I'
        )
        if [ ${#faixas[@]} -eq 0 ]; then
            erros=$((erros + 1))
            falhas+=("nenhuma faixa listada em: $cue")
            echo "Pulando $cue: não consegui ler nenhuma linha FILE."
            continue
        fi

        # As faixas são relativas à pasta do .cue
        faltando=0
        for faixa in "${faixas[@]}"; do
            if [ ! -f "$dir_cue/$faixa" ]; then
                echo "  Faixa ausente: $dir_cue/$faixa"
                faltando=1
            fi
        done
        if [ "$faltando" -eq 1 ]; then
            erros=$((erros + 1))
            falhas+=("faixas ausentes: $cue")
            echo "Pulando $cue: arquivos de faixa faltando."
            continue
        fi

        saida="$(nome_livre "$pasta_saida" "$base")"
        echo "Convertendo (CD): $cue"
        echo "  -> $saida"
        if chdman createcd -i "$cue" -o "$saida"; then
            criados+=("$saida")
            if [ "$apagar" = 1 ]; then
                for faixa in "${faixas[@]}"; do
                    rm -f -- "$dir_cue/$faixa"
                    pastas_tocadas+=("$(dirname -- "$dir_cue/$faixa")")
                done
                rm -f -- "$cue"
                pastas_tocadas+=("$dir_cue")
            fi
        else
            rm -f -- "$saida"
            erros=$((erros + 1))
            falhas+=("conversão falhou: $cue")
            echo "  FALHOU."
        fi
    done
}

# ---------------------------------------------------------------
# Fase 1: compactados
# ---------------------------------------------------------------
linha
echo "Pasta de trabalho: $pasta_script"
linha
echo "FASE 1: compactados (.zip, .7z, .rar)"

if [ -z "$alvo" ]; then
    achar_arquivos compactados . zip 7z rar
else
    case "${alvo,,}" in
        *.zip|*.7z|*.rar) compactados=("$alvo") ;;
        *) compactados=() ;;
    esac
fi

if [ ${#compactados[@]} -eq 0 ]; then
    echo "Nenhum compactado encontrado."
fi

for arq in "${compactados[@]}"; do
    arq_abs="$(readlink -f -- "$arq")"
    dir_arq="$(dirname -- "$arq_abs")"
    echo "Processando: $arq"

    tmp="$(mktemp -d "$dir_arq/.extraindo.XXXXXX")" || {
        falhas+=("não consegui criar pasta temporária em: $dir_arq")
        continue
    }

    criados=(); erros=0
    if ! extrair "$arq_abs" "$tmp"; then
        falhas+=("extração falhou: $arq")
        echo "  Extração FALHOU. Compactado mantido."
        rm -rf -- "$tmp"
        continue
    fi

    antes=${#falhas[@]}
    converter_arvore "$tmp" "$dir_arq" 0

    if [ "$erros" -eq 0 ] && [ ${#criados[@]} -gt 0 ]; then
        rm -f -- "$arq_abs"
        echo "  OK. Compactado removido."
    else
        # Desfaz: descarta os .chd deste compactado para não duplicar
        # na próxima execução.
        [ ${#criados[@]} -gt 0 ] && rm -f -- "${criados[@]}"
        if [ "$erros" -eq 0 ]; then
            falhas+=("nenhum .iso/.cue em: $arq")
            echo "  Nenhum .iso/.cue dentro. Compactado mantido."
        else
            echo "  Houve falhas. Compactado mantido."
        fi
    fi
    rm -rf -- "$tmp"
done

# ---------------------------------------------------------------
# Fase 2: .iso / .cue soltos
# ---------------------------------------------------------------
linha
echo "FASE 2: convertendo arquivos soltos (.chd fica ao lado do original)"
criados=(); erros=0
case "${alvo,,}" in
    *.zip|*.7z|*.rar) echo "(pulada: arquivo único é um compactado)" ;;
    *) converter_arvore . "" 1 "$alvo" ;;
esac

# ---------------------------------------------------------------
# Fase 3: limpeza de pastas vazias
# ---------------------------------------------------------------
# Só mexe nas pastas onde algo foi extraído/removido (e nos pais delas,
# subindo até a pasta do script), então nada fora do processo é tocado.
linha
echo "FASE 3: removendo pastas vazias"

for dir in "${pastas_tocadas[@]}"; do
    dir="$(cd -- "$dir" 2>/dev/null && pwd)" || continue
    while [ "$dir" != "$pasta_script" ] && [[ "$dir" == "$pasta_script"/* ]]; do
        if [ -z "$(find "$dir" -mindepth 1 -print -quit 2>/dev/null)" ]; then
            rmdir -- "$dir" && echo "  Removida: ${dir#"$pasta_script"/}"
            dir="$(dirname -- "$dir")"
        else
            break
        fi
    done
done

# ---------------------------------------------------------------
# Resumo
# ---------------------------------------------------------------
linha

achar_arquivos bins_restantes . bin
if [ ${#bins_restantes[@]} -gt 0 ]; then
    echo "Aviso: ainda há ${#bins_restantes[@]} arquivo(s) .bin restante(s)."
    echo "Provavelmente falta o .cue correspondente ou a conversão falhou."
fi

if [ ${#falhas[@]} -eq 0 ]; then
    echo "Tudo processado com sucesso."
    exit 0
else
    echo "Concluído com ${#falhas[@]} problema(s):"
    printf '  - %s\n' "${falhas[@]}"
    exit 1
fi
