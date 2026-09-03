#!/usr/bin/env bash
#
# Écrit un .env avec des secrets solides, pour un déploiement à la main.
# Refuse d'écraser un fichier existant : régénérer FERNET_KEY rendrait
# définitivement illisibles tous les identifiants déjà chiffrés.

set -euo pipefail

CIBLE="${1:-.env}"

if [ -e "$CIBLE" ]; then
    echo "$CIBLE existe déjà. Rien n'a été touché." >&2
    echo "Régénérer FERNET_KEY rendrait vos identifiants illisibles." >&2
    exit 1
fi

command -v openssl >/dev/null || { echo "openssl est requis." >&2; exit 1; }
command -v python3 >/dev/null || { echo "python3 est requis." >&2; exit 1; }

ADMIN="$(openssl rand -base64 18 | tr -d '/+=' | cut -c1-20)"

# Créé vide en 600 AVANT d'y écrire quoi que ce soit : sinon les secrets
# existent un instant en lecture pour tout le monde.
install -m 600 /dev/null "$CIBLE"
cat > "$CIBLE" <<ENV
# Engendré par generer-env.sh le $(date -Is).
# À SAUVEGARDER HORS DE CETTE MACHINE.
#
# FERNET_KEY chiffre les identifiants SNMP et WinRM. La perdre les rend
# définitivement illisibles ; la changer aussi.
# POSTGRES_PASSWORD ne peut plus changer une fois le volume créé.

POSTGRES_PASSWORD=$(openssl rand -hex 24)
JWT_SECRET=$(openssl rand -hex 32)
FERNET_KEY=$(python3 -c "import base64,secrets; print(base64.urlsafe_b64encode(secrets.token_bytes(32)).decode())")

ADMIN_USERNAME=admin
ADMIN_PASSWORD=$ADMIN

WEB_PORT=80
SONDYX_VERSION=latest
ENV

echo "$CIBLE écrit (permissions 600)."
echo
echo "  Compte initial : admin / $ADMIN"
echo
echo "  docker compose -f docker-compose.images.yml up -d"
echo
echo "Sauvegardez ce fichier hors de la machine."
