#!/usr/bin/env bash
###############################################################################
# clone-user-setup.sh
#
# Cria o usuário "claude-user" (ou outro, via argumento) e replica:
#   1. Chaves SSH (detecta automaticamente: ed25519, rsa, ecdsa, etc.)
#   2. SSH config, known_hosts, authorized_keys
#   3. Git config global (~/.gitconfig)
#   4. GitHub CLI auth (~/.config/gh)
#   5. Git credential store (~/.git-credentials)
#
# Uso:
#   sudo bash clone-user-setup.sh                  # cria "claude-user"
#   sudo bash clone-user-setup.sh meu-usuario      # cria "meu-usuario"
#   sudo bash clone-user-setup.sh --dry-run         # mostra o que faria
#
# Requisitos: rodar como root (ou com sudo)
###############################################################################
set -euo pipefail

# ─── Cores ───────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

# ─── Helpers ─────────────────────────────────────────────────────────────────
info()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
success() { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
fail()    { echo -e "${RED}[ERRO]${NC}  $*"; exit 1; }

DRY_RUN=false
TARGET_USER="claude-user"

# ─── Parse args ──────────────────────────────────────────────────────────────
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=true ;;
        --help|-h)
            echo "Uso: sudo bash $0 [nome-usuario] [--dry-run]"
            echo "  nome-usuario  Nome do usuário a criar (default: claude-user)"
            echo "  --dry-run     Apenas mostra o que seria feito"
            exit 0
            ;;
        *) TARGET_USER="$arg" ;;
    esac
done

# ─── Validações ──────────────────────────────────────────────────────────────
[[ $EUID -ne 0 ]] && fail "Este script deve ser executado como root (sudo)."

SOURCE_USER="${SUDO_USER:-root}"
SOURCE_HOME=$(eval echo "~${SOURCE_USER}")
[[ ! -d "$SOURCE_HOME" ]] && SOURCE_HOME="/root"

TARGET_HOME="/home/${TARGET_USER}"

echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║       Clone User Setup - Replicação de Acesso       ║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════════════════════╝${NC}"
echo ""
info "Usuário fonte:   ${BOLD}${SOURCE_USER}${NC} (${SOURCE_HOME})"
info "Usuário destino: ${BOLD}${TARGET_USER}${NC} (${TARGET_HOME})"
$DRY_RUN && warn "Modo DRY-RUN ativo — nenhuma alteração será feita."
echo ""

# ─── Funções utilitárias ─────────────────────────────────────────────────────
run() {
    if $DRY_RUN; then
        echo -e "  ${YELLOW}[dry-run]${NC} $*"
    else
        eval "$@"
    fi
}

safe_copy() {
    local src="$1" dst="$2"
    if [[ -f "$src" ]]; then
        run "cp '$src' '$dst'"
        return 0
    fi
    return 1
}

###############################################################################
# ETAPA 1: Criar usuário
###############################################################################
echo -e "${BOLD}── Etapa 1: Criação do usuário ──${NC}"

if id "$TARGET_USER" &>/dev/null; then
    warn "Usuário '${TARGET_USER}' já existe. Pulando criação."
else
    info "Criando usuário '${TARGET_USER}'..."
    run "useradd -m -s /bin/bash '${TARGET_USER}'"
    success "Usuário criado."
fi

# Sudo sem senha
if [[ -f "/etc/sudoers.d/${TARGET_USER}" ]]; then
    warn "Sudoers já configurado. Pulando."
else
    info "Configurando sudo sem senha..."
    run "echo '${TARGET_USER} ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/${TARGET_USER}"
    run "chmod 440 /etc/sudoers.d/${TARGET_USER}"
    success "Sudo configurado."
fi
echo ""

###############################################################################
# ETAPA 2: SSH
###############################################################################
echo -e "${BOLD}── Etapa 2: Chaves e configuração SSH ──${NC}"

SOURCE_SSH="${SOURCE_HOME}/.ssh"
TARGET_SSH="${TARGET_HOME}/.ssh"

if [[ ! -d "$SOURCE_SSH" ]]; then
    warn "Diretório ${SOURCE_SSH} não encontrado. Pulando SSH."
else
    run "mkdir -p '${TARGET_SSH}'"

    # 2a. Detectar e copiar TODAS as chaves privadas + públicas
    KEY_COUNT=0
    info "Procurando chaves SSH em ${SOURCE_SSH}..."

    # Método 1: Procurar por padrão de nome
    for key_file in "${SOURCE_SSH}"/id_*; do
        [[ ! -f "$key_file" ]] && continue
        fname=$(basename "$key_file")
        if safe_copy "$key_file" "${TARGET_SSH}/${fname}"; then
            if [[ "$fname" == *.pub ]]; then
                run "chmod 644 '${TARGET_SSH}/${fname}'"
            else
                run "chmod 600 '${TARGET_SSH}/${fname}'"
                KEY_COUNT=$((KEY_COUNT + 1))
            fi
            success "  Copiada: ${fname}"
        fi
    done

    # Método 2: Detectar chaves por conteúdo (header) caso tenham nomes não-padrão
    while IFS= read -r -d '' candidate; do
        fname=$(basename "$candidate")
        [[ "$fname" == id_* ]] && continue  # já copiou acima
        [[ "$fname" == *.pub ]] && continue
        [[ "$fname" == known_hosts* ]] && continue
        [[ "$fname" == authorized_keys ]] && continue
        [[ "$fname" == config ]] && continue

        # Verificar se é chave privada pelo header
        if head -1 "$candidate" 2>/dev/null | grep -q "PRIVATE KEY"; then
            if safe_copy "$candidate" "${TARGET_SSH}/${fname}"; then
                run "chmod 600 '${TARGET_SSH}/${fname}'"
                KEY_COUNT=$((KEY_COUNT + 1))
                success "  Copiada (detectada por conteúdo): ${fname}"
                # Copiar .pub correspondente se existir
                [[ -f "${candidate}.pub" ]] && safe_copy "${candidate}.pub" "${TARGET_SSH}/${fname}.pub" && run "chmod 644 '${TARGET_SSH}/${fname}.pub'"
            fi
        fi
    done < <(find "$SOURCE_SSH" -maxdepth 1 -type f -print0)

    if [[ $KEY_COUNT -eq 0 ]]; then
        warn "Nenhuma chave privada encontrada em ${SOURCE_SSH}."
    else
        success "${KEY_COUNT} chave(s) privada(s) encontrada(s) e copiada(s)."
    fi

    # 2b. authorized_keys
    if safe_copy "${SOURCE_SSH}/authorized_keys" "${TARGET_SSH}/authorized_keys"; then
        run "chmod 600 '${TARGET_SSH}/authorized_keys'"
        success "authorized_keys copiado."
    else
        warn "authorized_keys não encontrado."
    fi

    # 2c. SSH config
    if safe_copy "${SOURCE_SSH}/config" "${TARGET_SSH}/config"; then
        run "chmod 600 '${TARGET_SSH}/config'"
        success "SSH config copiado."
    else
        warn "SSH config não encontrado."
    fi

    # 2d. known_hosts
    if safe_copy "${SOURCE_SSH}/known_hosts" "${TARGET_SSH}/known_hosts"; then
        run "chmod 644 '${TARGET_SSH}/known_hosts'"
        success "known_hosts copiado."
    else
        warn "known_hosts não encontrado."
    fi

    # 2e. Permissões do diretório
    run "chown -R '${TARGET_USER}:${TARGET_USER}' '${TARGET_SSH}'"
    run "chmod 700 '${TARGET_SSH}'"
fi
echo ""

###############################################################################
# ETAPA 3: Git config
###############################################################################
echo -e "${BOLD}── Etapa 3: Configuração Git ──${NC}"

if safe_copy "${SOURCE_HOME}/.gitconfig" "${TARGET_HOME}/.gitconfig"; then
    run "chown '${TARGET_USER}:${TARGET_USER}' '${TARGET_HOME}/.gitconfig'"
    success ".gitconfig copiado."
else
    warn ".gitconfig não encontrado."
fi

if safe_copy "${SOURCE_HOME}/.git-credentials" "${TARGET_HOME}/.git-credentials"; then
    run "chown '${TARGET_USER}:${TARGET_USER}' '${TARGET_HOME}/.git-credentials'"
    run "chmod 600 '${TARGET_HOME}/.git-credentials'"
    success ".git-credentials copiado."
else
    info ".git-credentials não encontrado (normal se usa gh CLI ou SSH)."
fi
echo ""

###############################################################################
# ETAPA 4: GitHub CLI (gh)
###############################################################################
echo -e "${BOLD}── Etapa 4: GitHub CLI (gh auth) ──${NC}"

SOURCE_GH="${SOURCE_HOME}/.config/gh"
TARGET_GH="${TARGET_HOME}/.config/gh"

if [[ -d "$SOURCE_GH" ]]; then
    run "mkdir -p '${TARGET_GH}'"
    run "cp -r '${SOURCE_GH}/'* '${TARGET_GH}/'"
    run "chown -R '${TARGET_USER}:${TARGET_USER}' '${TARGET_HOME}/.config'"
    run "find '${TARGET_GH}' -type f -exec chmod 600 {} \;"
    success "GitHub CLI config copiado."
elif command -v gh &>/dev/null; then
    warn "gh está instalado mas ${SOURCE_GH} não existe."
else
    info "gh CLI não instalado. Pulando."
fi
echo ""

###############################################################################
# ETAPA 5: Testes
###############################################################################
echo -e "${BOLD}── Etapa 5: Verificação ──${NC}"

if $DRY_RUN; then
    warn "Dry-run: testes pulados."
else
    # Teste SSH GitHub
    info "Testando SSH → GitHub..."
    if su - "$TARGET_USER" -c "ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 -T git@github.com 2>&1" | grep -qi "success\|welcome\|authenticated"; then
        success "SSH GitHub funcionando!"
    else
        warn "SSH GitHub não respondeu com sucesso (pode estar usando HTTPS)."
    fi

    # Teste gh CLI
    if command -v gh &>/dev/null; then
        info "Testando gh auth..."
        GH_STATUS=$(su - "$TARGET_USER" -c "gh auth status 2>&1" || true)
        if echo "$GH_STATUS" | grep -q "Logged in"; then
            GH_ACCOUNT=$(echo "$GH_STATUS" | grep -oP 'account \K\S+' | head -1)
            success "gh CLI autenticado como: ${GH_ACCOUNT}"
        else
            warn "gh CLI não está autenticado para ${TARGET_USER}."
        fi
    fi

    # Teste git config
    info "Testando git config..."
    GIT_USER=$(su - "$TARGET_USER" -c "git config --global user.name 2>/dev/null" || echo "não definido")
    GIT_EMAIL=$(su - "$TARGET_USER" -c "git config --global user.email 2>/dev/null" || echo "não definido")
    info "  git user.name:  ${GIT_USER}"
    info "  git user.email: ${GIT_EMAIL}"

    # Listar chaves copiadas
    info "Chaves SSH do ${TARGET_USER}:"
    su - "$TARGET_USER" -c "ls -la ~/.ssh/ 2>/dev/null" || warn "  Nenhuma."
fi

echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║                    Setup completo!                   ║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "Para usar:  ${CYAN}su - ${TARGET_USER}${NC}"
echo -e "Ou via SSH: ${CYAN}ssh ${TARGET_USER}@$(hostname)${NC}"
echo ""
