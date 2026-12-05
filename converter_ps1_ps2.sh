#!/usr/bin/env bash
#
# Converte jogos de PS1/PS2 para .chd.
#
# Procura recursivamente, a partir da pasta do script:
#   Fase 1: extrai arquivos compactados (.zip, .7z, .rar), cada um na
#           própria pasta, e apaga o compactado se a extração der certo.
#   Fase 2: converte todo .iso (createdvd) e todo .cue (createcd) em .chd.
#           O .chd é gravado na pasta do script, não importa onde o
#           original estava.
#   Fase 3: apaga as pastas que ficaram vazias por causa do processo.
#
# Os arquivos originais só são apagados depois que a etapa correspondente
# termina com sucesso.

# Trabalha sempre na pasta onde este script está, não importa de onde
# ele foi chamado.
pasta_script="$(cd -- "$(dirname -- "$(readlink -f -- "$0")")" && pwd)"
cd -- "$pasta_script" || { echo "Erro: não consegui entrar em $pasta_script"; exit 1; }

falhas=()
pastas_tocadas=()   # pastas de onde algo foi extraído ou removido

linha() { echo "================================================="; }

# Lista recursivamente arquivos com as extensões dadas (sem diferenciar
# maiúsculas), ignorando .git. Uso: achar_arquivos ARRAY ext1 ext2 ...
achar_arquivos() {
    local -n destino=$1; shift
    local args=() ext
    for ext in "$@"; do
        [ ${#args[@]} -gt 0 ] && args+=(-o)
        args+=(-iname "*.$ext")
    done
    mapfile -d '' -t destino < <(
        find . -path ./.git -prune -o -type f \( "${args[@]}" \) -print0 | sort -z
    )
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

# Extrai um arquivo compactado dentro da pasta onde ele está.
extrair() {
    local arq="$1" dir nome
    dir="$(dirname -- "$arq")"
    nome="$(basename -- "$arq")"
    case "${nome,,}" in
        *.zip)
            if command -v unzip >/dev/null 2>&1; then
                (cd -- "$dir" && unzip -o -q -- "$nome")
            elif [ -n "$sete_zip" ]; then
                (cd -- "$dir" && "$sete_zip" x -y -bd -o. -- "$nome" >/dev/null)
            else
                echo "  'unzip' e '7z' não encontrados."; return 1
            fi ;;
        *)
            if [ -n "$sete_zip" ]; then
                (cd -- "$dir" && "$sete_zip" x -y -bd -o. -- "$nome" >/dev/null)
            else
                echo "  '7z' não encontrado (instale p7zip ou 7zip)."; return 1
            fi ;;
    esac
}

# ---------------------------------------------------------------
# Fase 1: extração
# ---------------------------------------------------------------
linha
echo "Pasta de trabalho: $pasta_script"
linha
echo "FASE 1: extraindo compactados (.zip, .7z, .rar)"

achar_arquivos compactados zip 7z rar

if [ ${#compactados[@]} -eq 0 ]; then
    echo "Nenhum compactado encontrado. Seguindo direto para a conversão."
else
    for arq in "${compactados[@]}"; do
        echo "Extraindo: $arq"
        if extrair "$arq"; then
            rm -f -- "$arq"
            pastas_tocadas+=("$(dirname -- "$arq")")
            echo "  OK. Compactado removido."
        else
            falhas+=("extração falhou: $arq")
            echo "  FALHOU. Compactado mantido."
        fi
    done
fi

# ---------------------------------------------------------------
# Fase 2a: imagens .iso (PS2 / DVD)
# ---------------------------------------------------------------
linha
echo "FASE 2: convertendo para .chd (saída em $pasta_script)"

achar_arquivos isos iso

for iso in "${isos[@]}"; do
    nome="$(basename -- "$iso")"
    base="${nome%.*}"
    saida="$pasta_script/$base.chd"

    if [ -f "$saida" ]; then
        echo "Pulando $iso: $base.chd já existe."
        continue
    fi

    echo "Convertendo (DVD): $iso"
    if chdman createdvd -i "$iso" -o "$saida"; then
        rm -f -- "$iso"
        pastas_tocadas+=("$(dirname -- "$iso")")
        echo "  OK. $iso removido."
    else
        rm -f -- "$saida"
        falhas+=("conversão falhou: $iso")
        echo "  FALHOU. $iso mantido."
    fi
done

# ---------------------------------------------------------------
# Fase 2b: imagens .cue + .bin (PS1 / CD)
# ---------------------------------------------------------------
achar_arquivos cues cue

for cue in "${cues[@]}"; do
    nome="$(basename -- "$cue")"
    base="${nome%.*}"
    dir_cue="$(dirname -- "$cue")"
    saida="$pasta_script/$base.chd"

    if [ -f "$saida" ]; then
        echo "Pulando $cue: $base.chd já existe."
        continue
    fi

    # Lê os nomes de arquivo declarados no .cue, com ou sem aspas
    mapfile -t faixas < <(
        tr -d '\r' < "$cue" | grep -iE '^[[:space:]]*FILE' |
        sed -E 's/^[[:space:]]*FILE[[:space:]]+"([^"]+)".*/\1/I; t
                s/^[[:space:]]*FILE[[:space:]]+([^[:space:]]+).*/\1/I'
    )

    if [ ${#faixas[@]} -eq 0 ]; then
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
        falhas+=("faixas ausentes: $cue")
        echo "Pulando $cue: arquivos de faixa faltando."
        continue
    fi

    echo "Convertendo (CD): $cue"
    if chdman createcd -i "$cue" -o "$saida"; then
        for faixa in "${faixas[@]}"; do
            echo "  Removendo: $dir_cue/$faixa"
            rm -f -- "$dir_cue/$faixa"
            pastas_tocadas+=("$(dirname -- "$dir_cue/$faixa")")
        done
        echo "  Removendo: $cue"
        rm -f -- "$cue"
        pastas_tocadas+=("$dir_cue")
        echo "  OK."
    else
        rm -f -- "$saida"
        falhas+=("conversão falhou: $cue")
        echo "  FALHOU. Originais mantidos."
    fi
done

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

achar_arquivos bins_restantes bin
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
